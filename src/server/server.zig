//! Authoritative game server. Runs the simulation at a fixed 128 Hz tick,
//! consumes client cmds, and sends per-client snapshots at 64 Hz.
//! Bots occupy every agent slot that no human controls.
const std = @import("std");
const shared = @import("shared");
const game = shared.game;
const udp = shared.net.udp;
const proto = shared.net.protocol;
const wire = shared.net.wire;

const Cmd = game.Cmd;
const log = std.log.scoped(.server);

pub const MAX_CLIENTS = game.MAX_AGENTS;
const CMD_QUEUE = 64;
const MAX_QUEUED_BEFORE_DROP = 12;

const ClientSlot = struct {
    active: bool = false,
    addr: udp.Address = undefined,
    nonce: u32 = 0,
    agent: u8 = 0,
    autopilot: bool = false,
    last_recv_ns: i96 = 0,

    queue: [CMD_QUEUE]Cmd = undefined,
    q_head: usize = 0,
    q_len: usize = 0,
    last_received_seq: u32 = 0,
    has_received: bool = false,
    last_processed_seq: u32 = 0,
    last_cmd: Cmd = .{},
    ack_event: u16 = 0,
    echo_time: u32 = 0,
    echo_recv_ns: i96 = 0,

    fn push(c: *ClientSlot, cmd: Cmd) void {
        if (c.q_len == CMD_QUEUE) {
            c.q_head = (c.q_head + 1) % CMD_QUEUE;
            c.q_len -= 1;
        }
        c.queue[(c.q_head + c.q_len) % CMD_QUEUE] = cmd;
        c.q_len += 1;
    }

    fn pop(c: *ClientSlot) ?Cmd {
        if (c.q_len == 0) return null;
        const cmd = c.queue[c.q_head];
        c.q_head = (c.q_head + 1) % CMD_QUEUE;
        c.q_len -= 1;
        return cmd;
    }
};

pub const Options = struct {
    port: u16 = proto.DEFAULT_PORT,
    /// bind to 127.0.0.1 only (local practice)
    local_only: bool = false,
    difficulty: game.Difficulty = .normal,
    seed: u64 = 0,
    /// practice rules (instant restarts, max credits); local practice only
    practice: bool = false,
    /// everyone gets max credits each round (demo recording)
    rich: bool = false,
};

pub const Server = struct {
    io: std.Io,
    sock: udp.Socket,
    g: game.Game,
    clients: [MAX_CLIENTS]ClientSlot = @splat(.{}),
    default_names: [game.MAX_AGENTS][16]u8 = undefined,
    default_name_lens: [game.MAX_AGENTS]u8 = undefined,
    recv_buf: [proto.MAX_PACKET]u8 = undefined,
    send_buf: [proto.MAX_PACKET]u8 = undefined,

    pub fn init(s: *Server, io: std.Io, opts: Options) !void {
        const addr = if (opts.local_only) udp.loopback(opts.port) else udp.any(opts.port);
        s.* = .{
            .io = io,
            .sock = try udp.Socket.open(io, addr),
            .g = game.Game.init(opts.seed, opts.difficulty),
        };
        s.g.rich = opts.rich;
        if (opts.practice) {
            s.g.practice = true;
            s.g.restartMatch(); // re-run round setup with practice rules
        }
        for (s.g.agents[0..s.g.num_agents], 0..) |a, i| {
            s.default_names[i] = a.name_buf;
            s.default_name_lens[i] = a.name_len;
        }
    }

    pub fn deinit(s: *Server) void {
        s.sock.close();
    }

    pub fn port(s: *const Server) u16 {
        return s.sock.localPort();
    }

    /// Run until `stop` becomes true.
    pub fn run(s: *Server, stop: *const std.atomic.Value(bool)) void {
        const tick_ns: i96 = std.time.ns_per_s / game.TICK_RATE;
        var next = udp.nowNs(s.io);
        while (!stop.load(.acquire)) {
            // wait for packets until the next tick is due
            while (true) {
                const now = udp.nowNs(s.io);
                if (now >= next) break;
                if (s.sock.pollTimeout(&s.recv_buf, next - now)) |pkt| s.handlePacket(pkt.from, pkt.data);
            }
            s.tick();
            next += tick_ns;
            // if we fell far behind (debugger, sleep), don't spiral
            const now = udp.nowNs(s.io);
            if (now - next > tick_ns * 16) next = now;
        }
    }

    /// Drain pending packets without blocking (used by tests).
    pub fn pumpPackets(s: *Server) void {
        while (s.sock.poll(&s.recv_buf)) |pkt| s.handlePacket(pkt.from, pkt.data);
    }

    pub fn tick(s: *Server) void {
        const now = udp.nowNs(s.io);
        var cmds: [game.MAX_AGENTS]Cmd = @splat(.{});
        for (&s.clients) |*c| {
            if (!c.active) continue;
            if (now - c.last_recv_ns > proto.TIMEOUT_NS) {
                log.info("client on agent {d} timed out", .{c.agent});
                s.dropClient(c);
                continue;
            }
            // keep the jitter buffer short so input latency stays low
            while (c.q_len > MAX_QUEUED_BEFORE_DROP) _ = c.pop();
            if (c.pop()) |cmd| {
                c.last_cmd = cmd;
                c.last_processed_seq = cmd.seq;
                cmds[c.agent] = cmd;
            } else {
                // starved: repeat held inputs, but not one-shot actions
                var rep = c.last_cmd;
                rep.jump = false;
                rep.reload = false;
                rep.drop_charge = false;
                rep.smoke = false;
                rep.flash = false;
                rep.dash = false;
                rep.switch_slot = null;
                rep.buy = null;
                cmds[c.agent] = rep;
            }
        }
        s.g.update(game.TICK_DT, &cmds);
        if (s.g.tick % proto.SNAPSHOT_INTERVAL == 0) s.sendSnapshots();
    }

    fn sendSnapshots(s: *Server) void {
        for (&s.clients) |*c| {
            if (!c.active) continue;
            var w = wire.Writer.init(&s.send_buf);
            const now = udp.nowNs(s.io);
            const hold = @divTrunc(now - c.echo_recv_ns, 100 * std.time.ns_per_us);
            proto.writeSnapshot(&w, &s.g, c.agent, .{
                .ack_seq = c.last_processed_seq,
                .ack_event = c.ack_event,
                .queue_depth = @intCast(@min(c.q_len, 255)),
                .echo_time = c.echo_time,
                .echo_hold = @intCast(@min(@max(hold, 0), 65535)),
            });
            if (w.overflow) {
                log.warn("snapshot overflow for agent {d}", .{c.agent});
                continue;
            }
            s.sock.send(&c.addr, w.written());
        }
    }

    fn findClient(s: *Server, addr: *const udp.Address) ?*ClientSlot {
        for (&s.clients) |*c| {
            if (c.active and c.addr.eql(addr)) return c;
        }
        return null;
    }

    fn handlePacket(s: *Server, from: udp.Address, data: []const u8) void {
        var r = wire.Reader.init(data);
        const t = proto.readHeader(&r) orelse return;
        switch (t) {
            .connect => {
                const req = proto.readConnect(&r) orelse return;
                s.handleConnect(from, req);
            },
            .input => {
                const c = s.findClient(&from) orelse return;
                var buf: [64]Cmd = undefined;
                const in = proto.readInput(&r, &buf) orelse return;
                c.last_recv_ns = udp.nowNs(s.io);
                c.echo_time = in.hdr.client_time;
                c.echo_recv_ns = c.last_recv_ns;
                if (in.hdr.ack_event != 0 and seqNewer(in.hdr.ack_event, c.ack_event)) c.ack_event = in.hdr.ack_event;
                for (in.cmds) |cmd| {
                    if (!c.has_received or seqNewer32(cmd.seq, c.last_received_seq)) {
                        c.push(cmd);
                        c.last_received_seq = cmd.seq;
                        c.has_received = true;
                    }
                }
            },
            .disconnect => {
                if (s.findClient(&from)) |c| {
                    log.info("client on agent {d} disconnected", .{c.agent});
                    s.dropClient(c);
                }
            },
            else => {},
        }
    }

    fn handleConnect(s: *Server, from: udp.Address, req: proto.Connect) void {
        var w = wire.Writer.init(&s.send_buf);
        // duplicate connect (accept was lost): resend accept
        if (s.findClient(&from)) |c| {
            if (c.nonce == req.nonce) {
                proto.writeAccept(&w, .{ .nonce = c.nonce, .agent = c.agent, .tick = s.g.tick });
                s.sock.send(&from, w.written());
                return;
            }
            s.dropClient(c);
        }
        const slot = for (&s.clients) |*c| {
            if (!c.active) break c;
        } else null;
        const agent = s.pickAgent();
        if (slot == null or agent == null) {
            proto.writeHeader(&w, .reject);
            w.u8_(@intFromEnum(proto.RejectReason.full));
            s.sock.send(&from, w.written());
            return;
        }
        const c = slot.?;
        c.* = .{
            .active = true,
            .addr = from,
            .nonce = req.nonce,
            .agent = agent.?,
            .autopilot = req.autopilot,
            .last_recv_ns = udp.nowNs(s.io),
            .ack_event = s.g.next_event_id -% 1,
        };
        const a = &s.g.agents[c.agent];
        a.controller = if (req.autopilot) .bot else .human;
        if (req.name.len > 0) a.setName(req.name);
        if (s.g.practice and a.controller == .human) {
            // practice: you start with a clean loadout and unlimited money
            a.credits = game.MAX_CREDITS;
            a.primary = null;
            a.secondary = .sting;
            a.armor = 0;
            a.slot = .secondary;
            game.refillAmmo(a);
        }
        log.info("'{s}' joined as agent {d} ({s})", .{ a.name(), c.agent, @tagName(a.team) });
        proto.writeAccept(&w, .{ .nonce = c.nonce, .agent = c.agent, .tick = s.g.tick });
        s.sock.send(&from, w.written());
    }

    /// First bot-controlled agent on the team with fewer connected clients.
    fn pickAgent(s: *Server) ?u8 {
        var taken: [game.MAX_AGENTS]bool = @splat(false);
        var per_squad: [2]u32 = .{ 0, 0 };
        for (s.clients) |c| {
            if (!c.active) continue;
            taken[c.agent] = true;
            per_squad[s.g.agents[c.agent].squad] += 1;
        }
        const pref: u1 = if (per_squad[0] <= per_squad[1]) 0 else 1;
        for ([_]u1{ pref, ~pref }) |sq| {
            for (s.g.agents[0..s.g.num_agents], 0..) |a, i| {
                if (a.squad == sq and !taken[i]) return @intCast(i);
            }
        }
        return null;
    }

    fn dropClient(s: *Server, c: *ClientSlot) void {
        const a = &s.g.agents[c.agent];
        a.controller = .bot;
        a.name_buf = s.default_names[c.agent];
        a.name_len = s.default_name_lens[c.agent];
        c.active = false;
    }
};

/// a is newer than b with u16 wraparound
pub fn seqNewer(a: u16, b: u16) bool {
    return a != b and (a -% b) < 0x8000;
}

pub fn seqNewer32(a: u32, b: u32) bool {
    return a != b and (a -% b) < 0x8000_0000;
}

/// Local practice server for the client: its own thread natively; in the
/// browser (no threads without special page headers) the client calls
/// `pump` every frame instead.
pub const LocalServer = if (udp.is_web) WebLocalServer else ThreadLocalServer;

const WebLocalServer = struct {
    server: Server,
    next: i96 = 0,
    running: bool = false,

    pub fn start(self: *WebLocalServer, opts: Options) !void {
        var o = opts;
        o.local_only = true;
        try self.server.init(undefined, o);
        self.next = udp.nowNs(undefined);
        self.running = true;
    }

    /// Handle queued packets and run every tick that's due.
    pub fn pump(self: *WebLocalServer) void {
        if (!self.running) return;
        const s = &self.server;
        const tick_ns: i96 = std.time.ns_per_s / game.TICK_RATE;
        const now = udp.nowNs(undefined);
        if (now - self.next > tick_ns * 16) self.next = now - tick_ns; // tab was hidden
        while (self.next <= now) {
            s.pumpPackets();
            s.tick();
            self.next += tick_ns;
        }
        s.pumpPackets();
    }

    pub fn shutdown(self: *WebLocalServer) void {
        if (!self.running) return;
        self.server.deinit();
        self.running = false;
    }
};

const ThreadLocalServer = struct {
    threaded: std.Io.Threaded,
    server: Server,
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn pump(_: *ThreadLocalServer) void {}

    /// `self` must stay at a fixed address while running.
    pub fn start(self: *ThreadLocalServer, opts: Options) !void {
        self.threaded = .init(std.heap.page_allocator, .{});
        self.stop = .init(false);
        var o = opts;
        o.local_only = true;
        try self.server.init(self.threaded.io(), o);
        self.thread = try std.Thread.spawn(.{}, Server.run, .{ &self.server, &self.stop });
    }

    pub fn shutdown(self: *ThreadLocalServer) void {
        if (self.thread) |t| {
            self.stop.store(true, .release);
            t.join();
            self.server.deinit();
            self.threaded.deinit();
            self.thread = null;
        }
    }
};
