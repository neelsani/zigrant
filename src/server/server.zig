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
    addr: Peer = undefined,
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
    /// many rooms, made on demand (quick play, private rooms with codes);
    /// otherwise one room that every client joins
    lobby: bool = false,
    max_rooms: usize = 8,
    /// also accept WebSocket clients on this TCP address (lobby servers
    /// behind a TLS proxy); null: UDP only
    ws_addr: ?udp.Address = null,
    /// no UDP socket (a lobby reached only through the WebSocket proxy)
    no_udp: bool = false,
    /// sign-in and player records (lobby servers): records go here
    data_dir: ?[]const u8 = null,
};

/// Who a packet came from: a UDP address or a WebSocket connection.
pub const Peer = union(enum) {
    udp: udp.Address,
    ws: u32,

    pub fn eql(a: *const Peer, b: *const Peer) bool {
        return switch (a.*) {
            .udp => |x| b.* == .udp and x.eql(&b.udp),
            .ws => |x| b.* == .ws and x == b.ws,
        };
    }
};

const ws = if (udp.is_web) struct {
    pub const Hub = void;
    pub const MAX_CONNS = 1;
} else @import("ws.zig");
const accounts = if (udp.is_web) struct {
    pub const Accounts = void;
    pub const Player = void;
} else @import("accounts.zig");
const progress = shared.progress;

/// Seconds a lobby room lives on with no humans in it.
const EMPTY_ROOM_TTL_NS: i96 = 60 * std.time.ns_per_s;

/// One match: a game, its clients, and the bots filling the other slots.
pub const Room = struct {
    server: *Server,
    g: game.Game,
    clients: [MAX_CLIENTS]ClientSlot = @splat(.{}),
    default_names: [game.MAX_AGENTS][16]u8 = undefined,
    default_name_lens: [game.MAX_AGENTS]u8 = undefined,
    code: [proto.ROOM_CODE_LEN]u8 = @splat(' '),
    code_len: u8 = 0,
    private: bool = false,
    /// when the last human left (0: someone is here)
    empty_since: i96 = 0,
    /// the match has ended and its results were recorded
    recorded: bool = false,

    fn init(r: *Room, s: *Server, seed: u64) void {
        r.* = .{ .server = s, .g = game.Game.init(seed, s.opts.difficulty) };
        r.g.rich = s.opts.rich;
        if (s.opts.practice) {
            r.g.practice = true;
            r.g.restartMatch(); // re-run round setup with practice rules
        }
        for (r.g.agents[0..r.g.num_agents], 0..) |a, i| {
            r.default_names[i] = a.name_buf;
            r.default_name_lens[i] = a.name_len;
        }
        r.empty_since = udp.nowNs(s.io);
    }

    pub fn codeSlice(r: *const Room) []const u8 {
        return r.code[0..r.code_len];
    }

    pub fn humans(r: *const Room) usize {
        var n: usize = 0;
        for (r.clients) |c| n += @intFromBool(c.active);
        return n;
    }

    fn tick(r: *Room, now: i96) void {
        var cmds: [game.MAX_AGENTS]Cmd = @splat(.{});
        for (&r.clients) |*c| {
            if (!c.active) continue;
            if (now - c.last_recv_ns > proto.TIMEOUT_NS) {
                log.info("[{s}] client on agent {d} timed out", .{ r.codeSlice(), c.agent });
                r.server.closePeer(&c.addr);
                r.dropClient(c);
                continue;
            }
            // keep the jitter buffer short so input latency stays low
            while (c.q_len > MAX_QUEUED_BEFORE_DROP) _ = c.pop();
            if (c.pop()) |cmd_in| {
                var cmd = cmd_in;
                // online, skins must be unlocked (guests: level 1's)
                if (r.server.opts.lobby) if (cmd.equip) |eq| {
                    if (!progress.skinUnlocked(eq[1], r.server.levelOf(c))) cmd.equip = null;
                };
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
        r.g.update(game.TICK_DT, &cmds);
        if (r.g.tick % proto.SNAPSHOT_INTERVAL == 0) r.sendSnapshots(now);
        if (r.g.phase == .match_end and !r.recorded) {
            r.recorded = true;
            r.server.recordMatch(r);
        } else if (r.g.phase != .match_end) r.recorded = false;
        if (r.humans() == 0) {
            if (r.empty_since == 0) r.empty_since = now;
        } else r.empty_since = 0;
    }

    fn sendSnapshots(r: *Room, now: i96) void {
        const s = r.server;
        for (&r.clients) |*c| {
            if (!c.active) continue;
            var w = wire.Writer.init(&s.send_buf);
            const hold = @divTrunc(now - c.echo_recv_ns, 100 * std.time.ns_per_us);
            proto.writeSnapshot(&w, &r.g, c.agent, .{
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
            s.send(&c.addr, w.written());
        }
    }

    pub fn findClient(r: *Room, peer: *const Peer) ?*ClientSlot {
        for (&r.clients) |*c| {
            if (c.active and c.addr.eql(peer)) return c;
        }
        return null;
    }

    fn handleInput(r: *Room, c: *ClientSlot, rd: *wire.Reader) void {
        var buf: [64]Cmd = undefined;
        const in = proto.readInput(rd, &buf) orelse return;
        c.last_recv_ns = udp.nowNs(r.server.io);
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
    }

    /// Results count towards rank: public lobby matches.
    pub fn ranked(r: *const Room) bool {
        return r.server.opts.lobby and !r.private;
    }

    fn accept(r: *Room, c: *const ClientSlot) proto.Accept {
        var a: proto.Accept = .{
            .nonce = c.nonce,
            .agent = c.agent,
            .tick = r.g.tick,
            .private = r.private,
            .ranked = r.ranked() and r.server.playerOf(&c.addr) != null,
        };
        a.room = r.code;
        a.room_len = r.code_len;
        return a;
    }

    /// Seat a new client, or null if the room has no slot for one.
    fn join(r: *Room, from: Peer, req: proto.Connect) ?*ClientSlot {
        const slot = for (&r.clients) |*c| {
            if (!c.active) break c;
        } else return null;
        const agent = r.pickAgent() orelse return null;
        const c = slot;
        c.* = .{
            .active = true,
            .addr = from,
            .nonce = req.nonce,
            .agent = agent,
            .autopilot = req.autopilot,
            .last_recv_ns = udp.nowNs(r.server.io),
            .ack_event = r.g.next_event_id -% 1,
        };
        const a = &r.g.agents[c.agent];
        a.controller = if (req.autopilot) .bot else .human;
        if (req.name.len > 0) a.setName(req.name);
        // signed in: you play under your id.neels.dev username
        if (!udp.is_web) if (r.server.playerOf(&from)) |p| a.setName(p.name());
        if (r.g.practice and a.controller == .human) {
            // practice: you start with a clean loadout and unlimited money
            a.credits = game.MAX_CREDITS;
            a.primary = null;
            a.secondary = .sting;
            a.armor = 0;
            a.slot = .secondary;
            game.refillAmmo(a);
        }
        r.empty_since = 0;
        log.info("[{s}] '{s}' joined as agent {d} ({s})", .{ r.codeSlice(), a.name(), c.agent, @tagName(a.team) });
        return c;
    }

    /// First bot-controlled agent on the team with fewer connected clients.
    fn pickAgent(r: *Room) ?u8 {
        var taken: [game.MAX_AGENTS]bool = @splat(false);
        var per_squad: [2]u32 = .{ 0, 0 };
        for (r.clients) |c| {
            if (!c.active) continue;
            taken[c.agent] = true;
            per_squad[r.g.agents[c.agent].squad] += 1;
        }
        const pref: u1 = if (per_squad[0] <= per_squad[1]) 0 else 1;
        for ([_]u1{ pref, ~pref }) |sq| {
            for (r.g.agents[0..r.g.num_agents], 0..) |a, i| {
                if (a.squad == sq and !taken[i]) return @intCast(i);
            }
        }
        return null;
    }

    fn dropClient(r: *Room, c: *ClientSlot) void {
        const a = &r.g.agents[c.agent];
        a.controller = .bot;
        a.name_buf = r.default_names[c.agent];
        a.name_len = r.default_name_lens[c.agent];
        c.active = false;
    }
};

pub const Server = struct {
    io: std.Io,
    opts: Options,
    sock: ?udp.Socket = null,
    wsh: if (udp.is_web) void else ?*ws.Hub = if (udp.is_web) {} else null,
    accts: if (udp.is_web) void else ?*accounts.Accounts = if (udp.is_web) {} else null,
    /// who is signed in on each WebSocket connection (by slot)
    signed_in: [ws.MAX_CONNS]SignIn = @splat(.{}),
    rooms: []?*Room = &.{},
    rng: std.Random.DefaultPrng,
    recv_buf: [ws_msg_max]u8 = undefined,
    send_buf: [proto.MAX_PACKET]u8 = undefined,

    const ws_msg_max = if (udp.is_web) proto.MAX_PACKET else ws.MAX_MSG;
    const alloc = shared.heap;

    pub fn init(s: *Server, io: std.Io, opts: Options) !void {
        s.* = .{ .io = io, .opts = opts, .rng = .init(opts.seed ^ 0x9E37_79B9_7F4A_7C15) };
        errdefer s.deinit();
        if (!opts.no_udp) {
            const addr = if (opts.local_only) udp.loopback(opts.port) else udp.any(opts.port);
            s.sock = try udp.Socket.open(io, addr);
        }
        if (!udp.is_web) if (opts.data_dir) |dir| {
            const a = try alloc.create(accounts.Accounts);
            try a.init(io, alloc, dir);
            s.accts = a;
        };
        if (!udp.is_web) if (opts.ws_addr) |wa| {
            const h = try alloc.create(ws.Hub);
            try h.start(io, wa);
            s.wsh = h;
        };
        s.rooms = try alloc.alloc(?*Room, if (opts.lobby) opts.max_rooms else 1);
        @memset(s.rooms, null);
        if (!opts.lobby) _ = try s.openRoom(false);
    }

    pub fn deinit(s: *Server) void {
        if (s.sock) |*k| k.close();
        s.sock = null;
        for (s.rooms) |*r| if (r.*) |room| {
            alloc.destroy(room);
            r.* = null;
        };
        if (s.rooms.len > 0) alloc.free(s.rooms);
        s.rooms = &.{};
        // the WebSocket hub's threads live as long as the process
    }

    pub fn port(s: *const Server) u16 {
        return if (s.sock) |*k| k.localPort() else 0;
    }

    pub fn wsPort(s: *const Server) u16 {
        if (udp.is_web) return 0;
        return if (s.wsh) |h| h.port() else 0;
    }

    /// The first room (the only one on a single-room server).
    pub fn mainRoom(s: *Server) *Room {
        return s.rooms[0].?;
    }

    /// Run until `stop` becomes true.
    pub fn run(s: *Server, stop: *const std.atomic.Value(bool)) void {
        const tick_ns: i96 = std.time.ns_per_s / game.TICK_RATE;
        // with WebSocket clients, check their queue at least this often
        const ws_wait: i96 = std.time.ns_per_ms;
        var next = udp.nowNs(s.io);
        while (!stop.load(.acquire)) {
            // wait for packets until the next tick is due
            while (true) {
                const now = udp.nowNs(s.io);
                if (now >= next) break;
                s.pumpWs();
                var wait = next - now;
                if (s.hasWs()) wait = @min(wait, ws_wait);
                if (s.sock) |*k| {
                    if (k.pollTimeout(&s.recv_buf, wait)) |pkt| s.handlePacket(.{ .udp = pkt.from }, pkt.data);
                } else s.io.sleep(.fromNanoseconds(@intCast(wait)), .awake) catch {};
            }
            s.tick();
            next += tick_ns;
            // if we fell far behind (debugger, sleep), don't spiral
            const now = udp.nowNs(s.io);
            if (now - next > tick_ns * 16) next = now;
        }
    }

    fn hasWs(s: *const Server) bool {
        if (udp.is_web) return false;
        return s.wsh != null;
    }

    /// Drain pending packets without blocking.
    pub fn pumpPackets(s: *Server) void {
        if (s.sock) |*k| while (k.poll(&s.recv_buf)) |pkt| s.handlePacket(.{ .udp = pkt.from }, pkt.data);
        s.pumpWs();
    }

    fn pumpWs(s: *Server) void {
        if (udp.is_web) return;
        const h = s.wsh orelse return;
        while (h.poll(&s.recv_buf)) |msg| switch (msg.kind) {
            .packet => s.handlePacket(.{ .ws = msg.from }, msg.data),
            .text => s.handleText(msg.from, msg.data),
            .closed => {
                s.signOut(msg.from);
                const peer: Peer = .{ .ws = msg.from };
                if (s.findClient(&peer)) |f| {
                    log.info("[{s}] client on agent {d} left", .{ f.room.codeSlice(), f.client.agent });
                    f.room.dropClient(f.client);
                }
            },
        };
    }

    const SignIn = struct {
        conn: u32 = 0,
        player: if (udp.is_web) void else ?*accounts.Player = if (udp.is_web) {} else null,
    };

    /// The signed-in player on a connection, if any.
    pub fn playerOf(s: *Server, peer: *const Peer) if (udp.is_web) ?void else ?*accounts.Player {
        if (udp.is_web) return null;
        const id = switch (peer.*) {
            .ws => |id| id,
            .udp => return null,
        };
        const si = &s.signed_in[id & 0xff];
        return if (si.conn == id) si.player else null;
    }

    fn levelOf(s: *Server, c: *const ClientSlot) u32 {
        if (udp.is_web) return 1;
        return if (s.playerOf(&c.addr)) |p| p.level() else 1;
    }

    fn signOut(s: *Server, conn: u32) void {
        if (udp.is_web) return;
        const si = &s.signed_in[conn & 0xff];
        if (si.conn != conn) return;
        if (si.player) |p| s.accts.?.release(p);
        si.* = .{};
    }

    /// Text messages over the WebSocket: JSON, `{"t":"auth","token":...}`
    /// to sign in with an id.neels.dev ID token.
    fn handleText(s: *Server, from: u32, data: []const u8) void {
        if (udp.is_web) return;
        var arena_state: std.heap.ArenaAllocator = .init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Msg = struct { t: []const u8 = "", token: []const u8 = "" };
        const msg = std.json.parseFromSliceLeaky(Msg, arena, data, .{ .ignore_unknown_fields = true }) catch return;
        if (!std.mem.eql(u8, msg.t, "auth")) return;
        const a = s.accts orelse return s.sendJson(from, .{ .t = "auth_error", .why = "this server has no accounts" });
        const claims = a.verify(arena, msg.token) catch |e| {
            log.info("sign-in refused: {t}", .{e});
            return s.sendJson(from, .{ .t = "auth_error", .why = @errorName(e) });
        };
        const p = a.acquire(claims) catch |e| return s.sendJson(from, .{ .t = "auth_error", .why = @errorName(e) });
        s.signOut(from);
        s.signed_in[from & 0xff] = .{ .conn = from, .player = p };
        log.info("{s} signed in", .{p.name()});
        s.sendProfile(from, p);
    }

    fn sendJson(s: *Server, to: u32, v: anytype) void {
        if (udp.is_web) return;
        var buf: [ws.MAX_MSG]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        std.json.Stringify.value(v, .{}, &w) catch return;
        if (s.wsh) |h| h.sendText(to, w.buffered());
    }

    fn sendProfile(s: *Server, to: u32, p: *const accounts.Player) void {
        if (udp.is_web) return;
        var buf: [ws.MAX_MSG]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        p.writeProfile(&w) catch return;
        if (s.wsh) |h| h.sendText(to, w.buffered());
    }

    /// The match in `r` ended: each signed-in player's record gets it.
    fn recordMatch(s: *Server, r: *Room) void {
        if (udp.is_web) return;
        const a = s.accts orelse return;
        const g = &r.g;
        const winner: u1 = if (g.score[0] >= game.ROUNDS_TO_WIN) 0 else 1;
        // team strength: signed-in players' MMR, bots by difficulty
        var sum: [2]f32 = .{ 0, 0 };
        var n: [2]f32 = .{ 0, 0 };
        for (g.agents[0..g.num_agents], 0..) |ag, i| {
            var mmr = progress.botMmr(@intFromEnum(s.opts.difficulty));
            for (r.clients) |c| {
                if (c.active and c.agent == i) if (s.playerOf(&c.addr)) |p| {
                    mmr = @floatFromInt(p.mmr);
                };
            }
            sum[ag.squad] += mmr;
            n[ag.squad] += 1;
        }
        const now_s: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(s.io).nanoseconds, std.time.ns_per_s));
        for (r.clients) |c| {
            if (!c.active) continue;
            const p = s.playerOf(&c.addr) orelse continue;
            const ag = &g.agents[c.agent];
            const sq = ag.squad;
            const won = sq == winner;
            const ranked = r.ranked();
            const delta: i32 = if (ranked) progress.mmrDelta(sum[sq] / @max(n[sq], 1), sum[~sq] / @max(n[~sq], 1), won) else 0;
            const rec: accounts.MatchRecord = .{
                .time = now_s,
                .won = won,
                .rounds_us = @intCast(g.score[sq]),
                .rounds_them = @intCast(g.score[~sq]),
                .kills = ag.kills,
                .deaths = ag.deaths,
                .assists = ag.assists,
                .damage = ag.damage_dealt,
                .hs_pct = if (ag.hits == 0) 0 else @intCast(ag.headshots * 100 / ag.hits),
                .ranked = ranked,
                .mmr_delta = delta,
                .xp = progress.matchXp(won, g.score[sq], ag.kills, ag.assists),
            };
            const before = p.level();
            p.addMatch(rec);
            a.save(p);
            log.info("[{s}] {s}: {s}, {d} xp, mmr {d} ({d:>3})", .{ r.codeSlice(), p.name(), if (won) "win" else "loss", rec.xp, p.mmr, delta });
            const id = c.addr.ws;
            s.sendJson(id, .{ .t = "result", .won = won, .xp = rec.xp, .mmr_delta = delta, .ranked = ranked, .level_up = p.level() > before });
            s.sendProfile(id, p);
        }
    }

    pub fn tick(s: *Server) void {
        const now = udp.nowNs(s.io);
        for (s.rooms) |*slot| {
            const r = slot.* orelse continue;
            r.tick(now);
            if (s.opts.lobby and r.empty_since != 0 and now - r.empty_since > EMPTY_ROOM_TTL_NS) {
                log.info("room {s} closed (empty)", .{r.codeSlice()});
                alloc.destroy(r);
                slot.* = null;
            }
        }
    }

    pub fn send(s: *Server, to: *const Peer, data: []const u8) void {
        switch (to.*) {
            .udp => |a| if (s.sock) |*k| k.send(&a, data),
            .ws => |id| if (!udp.is_web) if (s.wsh) |h| h.send(id, data),
        }
    }

    fn closePeer(s: *Server, p: *const Peer) void {
        switch (p.*) {
            .udp => {},
            .ws => |id| if (!udp.is_web) if (s.wsh) |h| h.close(id),
        }
    }

    const Found = struct { room: *Room, client: *ClientSlot };

    fn findClient(s: *Server, peer: *const Peer) ?Found {
        for (s.rooms) |slot| {
            const r = slot orelse continue;
            if (r.findClient(peer)) |c| return .{ .room = r, .client = c };
        }
        return null;
    }

    fn handlePacket(s: *Server, from: Peer, data: []const u8) void {
        var rd = wire.Reader.init(data);
        const t = proto.readHeader(&rd) orelse {
            s.maybeRejectVersion(from, data);
            return;
        };
        switch (t) {
            .connect => {
                const req = proto.readConnect(&rd) orelse return;
                s.handleConnect(from, req);
            },
            .input => {
                const f = s.findClient(&from) orelse return;
                f.room.handleInput(f.client, &rd);
            },
            .disconnect => {
                if (s.findClient(&from)) |f| {
                    log.info("[{s}] client on agent {d} disconnected", .{ f.room.codeSlice(), f.client.agent });
                    f.room.dropClient(f.client);
                }
            },
            else => {},
        }
    }

    /// A connect from another protocol version: say so, so the client can
    /// tell its player instead of timing out.
    fn maybeRejectVersion(s: *Server, from: Peer, data: []const u8) void {
        var rd = wire.Reader.init(data);
        if (rd.u32_() != proto.MAGIC) return;
        if (rd.u8_() == proto.VERSION) return;
        if (rd.u8_() != @intFromEnum(proto.MsgType.connect)) return;
        s.reject(from, .version);
    }

    fn reject(s: *Server, to: Peer, why: proto.RejectReason) void {
        var w = wire.Writer.init(&s.send_buf);
        proto.writeHeader(&w, .reject);
        w.u8_(@intFromEnum(why));
        s.send(&to, w.written());
    }

    fn handleConnect(s: *Server, from: Peer, req: proto.Connect) void {
        // duplicate connect (accept was lost): resend accept
        if (s.findClient(&from)) |f| {
            if (f.client.nonce == req.nonce) {
                var w = wire.Writer.init(&s.send_buf);
                proto.writeAccept(&w, f.room.accept(f.client));
                s.send(&from, w.written());
                return;
            }
            f.room.dropClient(f.client);
        }
        const room = s.roomFor(req) catch |e| {
            s.reject(from, switch (e) {
                error.NoRoom => .no_room,
                error.Busy => .busy,
            });
            return;
        };
        const c = room.join(from, req) orelse {
            s.reject(from, .full);
            return;
        };
        var w = wire.Writer.init(&s.send_buf);
        proto.writeAccept(&w, room.accept(c));
        s.send(&from, w.written());
    }

    fn roomFor(s: *Server, req: proto.Connect) error{ NoRoom, Busy }!*Room {
        if (!s.opts.lobby) return s.mainRoom();
        switch (req.request) {
            .join => {
                for (s.rooms) |slot| {
                    const r = slot orelse continue;
                    if (std.ascii.eqlIgnoreCase(r.codeSlice(), req.room)) return r;
                }
                return error.NoRoom;
            },
            .create => return s.openRoom(true),
            .quick => {
                // the public match with the most players that still has room
                var best: ?*Room = null;
                for (s.rooms) |slot| {
                    const r = slot orelse continue;
                    if (r.private or r.g.phase == .match_end or r.pickAgent() == null) continue;
                    if (best == null or r.humans() > best.?.humans()) best = r;
                }
                return best orelse s.openRoom(false);
            },
        }
    }

    fn openRoom(s: *Server, private: bool) error{Busy}!*Room {
        const slot = for (s.rooms) |*r| {
            if (r.* == null) break r;
        } else return error.Busy;
        const r = alloc.create(Room) catch return error.Busy;
        r.init(s, s.rng.random().int(u64));
        r.private = private;
        if (s.opts.lobby) {
            // a code nobody else is using
            while (true) {
                for (&r.code) |*ch| ch.* = proto.ROOM_ALPHABET[s.rng.random().uintLessThan(usize, proto.ROOM_ALPHABET.len)];
                r.code_len = proto.ROOM_CODE_LEN;
                const clash = for (s.rooms) |o| {
                    if (o != null and std.mem.eql(u8, o.?.codeSlice(), r.codeSlice())) break true;
                } else false;
                if (!clash) break;
            }
            log.info("room {s} opened ({s})", .{ r.codeSlice(), if (private) "private" else "public" });
        }
        slot.* = r;
        return r;
    }
};

test {
    if (!udp.is_web) _ = accounts;
}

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
