//! Client-side networking: connection, fixed-tick input, prediction and
//! reconciliation of the local agent, interpolation of remote agents, and
//! reliable event delivery. Independent of rendering so it can be tested.
const std = @import("std");
const shared = @import("shared");
const game = shared.game;
const m = shared.math;
const udp = shared.net.udp;
const proto = shared.net.protocol;
const wire = shared.net.wire;
const WsClient = @import("ws_client.zig").WsClient;

const Cmd = game.Cmd;
const Vec3 = m.Vec3;

const CMD_RING = 256;
const SNAP_RING = 32;
/// render remote agents this many ticks behind the newest snapshot
const INTERP_TICKS: f32 = 5;
const EVENT_QUEUE = 512;

pub const State = enum { connecting, connected, rejected, timed_out };

/// Where to connect: a UDP server (LAN, a dedicated server, local
/// practice) or a lobby over a WebSocket URL (online play).
pub const Target = union(enum) {
    udp: udp.Address,
    ws: []const u8,
};

/// Which room to ask a lobby server for.
pub const RoomChoice = struct {
    request: proto.RoomRequest = .quick,
    code: []const u8 = "",
};

/// The connection under the client: a UDP socket, or a WebSocket.
const Link = union(enum) {
    udp: struct { sock: udp.Socket, server: udp.Address },
    ws: *WsClient,

    fn send(l: *Link, data: []const u8) void {
        switch (l.*) {
            .udp => |*u| u.sock.send(&u.server, data),
            .ws => |w| w.send(data),
        }
    }

    /// The next packet from the server (text messages go to `on_text`).
    fn poll(l: *Link, buf: []u8, nc: *NetClient) ?[]u8 {
        switch (l.*) {
            .udp => |*u| {
                while (u.sock.poll(buf)) |pkt| {
                    if (pkt.from.eql(&u.server)) return pkt.data;
                }
                return null;
            },
            .ws => |w| {
                while (w.poll(buf)) |msg| switch (msg.kind) {
                    .packet => return msg.data,
                    .text => nc.onText(msg.data),
                };
                return null;
            },
        }
    }

    fn close(l: *Link) void {
        switch (l.*) {
            .udp => |*u| u.sock.close(),
            .ws => |w| {
                w.close();
                shared.heap.destroy(w);
            },
        }
    }
};

const InterpFrame = struct {
    tick: u32 = 0,
    valid: bool = false,
    pos: [game.MAX_AGENTS]Vec3 = @splat(.zero),
    yaw: [game.MAX_AGENTS]f32 = @splat(0),
    pitch: [game.MAX_AGENTS]f32 = @splat(0),
    crouch: [game.MAX_AGENTS]f32 = @splat(0),
    alive: [game.MAX_AGENTS]bool = @splat(false),
};

pub const NetClient = struct {
    io: std.Io,
    link: Link,
    state: State = .connecting,
    room: RoomChoice = .{},
    room_code_buf: [proto.ROOM_CODE_LEN]u8 = undefined,
    /// what the server said when it seated us
    accepted: proto.Accept = .{ .nonce = 0, .agent = 0, .tick = 0 },
    reject_reason: proto.RejectReason = .full,
    /// text from the server (sign-in answers, profile): the newest one,
    /// for the game to read with `takeText`
    text_buf: [4096]u8 = undefined,
    text_len: usize = 0,
    text_new: bool = false,
    /// sign-in to send before connecting (online, when signed in)
    auth_buf: [4096]u8 = undefined,
    auth_len: usize = 0,
    auth_sent: bool = false,
    nonce: u32,
    name_buf: [16]u8 = undefined,
    name_len: usize = 0,
    autopilot: bool = false,

    /// Replicated world. The renderer and HUD read this.
    world: game.Game,
    agent: u8 = 0,

    // timing
    connect_resend_ns: i96 = 0,
    connect_start_ns: i96 = 0,
    last_recv_ns: i96 = 0,
    tick_accum: f64 = 0,
    server_tick_est: f64 = 0,
    latest_tick: u32 = 0,
    have_snapshot: bool = false,

    // input + prediction
    cmds: [CMD_RING]Cmd = undefined,
    cmd_sent_ns: [CMD_RING]i96 = @splat(0),
    next_seq: u32 = 1,
    ack_seq: u32 = 0,
    pred: game.Agent = .{},
    pred_prev_pos: Vec3 = .zero,
    /// visual offset left over after a correction; decays to zero
    pred_error: Vec3 = .zero,
    rtt_ms: f32 = 0,
    /// snapshots taken in (load testing: 64 a second when all's well)
    snapshots_received: u64 = 0,
    /// smoothed server-side cmd buffer depth; we steer our tick rate to keep it small
    queue_depth: f32 = 2,

    // interpolation
    snaps: [SNAP_RING]InterpFrame = @splat(.{}),

    // reliable events
    last_event_id: u16 = 0,
    events: [EVENT_QUEUE]game.Event = undefined,
    num_events: usize = 0,

    recv_buf: [proto.MAX_PACKET]u8 = undefined,
    send_buf: [proto.MAX_PACKET]u8 = undefined,
    snap: proto.Snapshot = .{},

    pub fn init(c: *NetClient, io: std.Io, target: Target, name: []const u8, autopilot: bool) !void {
        return c.initRoom(io, target, name, autopilot, .{});
    }

    pub fn initRoom(c: *NetClient, io: std.Io, target: Target, name: []const u8, autopilot: bool, room: RoomChoice) !void {
        const link: Link = switch (target) {
            .udp => |server| .{ .udp = .{
                .sock = try udp.Socket.open(io, if (isLoopback(server)) udp.loopback(0) else udp.any(0)),
                .server = server,
            } },
            .ws => |url| blk: {
                const w = try shared.heap.create(WsClient);
                errdefer shared.heap.destroy(w);
                try w.start(io, url);
                break :blk .{ .ws = w };
            },
        };
        c.* = .{
            .io = io,
            .link = link,
            .nonce = @truncate(@as(u128, @bitCast(@as(i128, udp.nowNs(io)))) *% 2654435761),
            .world = game.Game.init(0, .normal),
            .autopilot = autopilot,
        };
        c.name_len = @min(name.len, c.name_buf.len);
        @memcpy(c.name_buf[0..c.name_len], name[0..c.name_len]);
        const cl = @min(room.code.len, c.room_code_buf.len);
        @memcpy(c.room_code_buf[0..cl], room.code[0..cl]);
        c.room = .{ .request = room.request, .code = c.room_code_buf[0..cl] };
        c.connect_start_ns = udp.nowNs(io);
    }

    /// The WebSocket connection failed or closed (null on UDP).
    pub fn linkError(c: *NetClient) ?[]const u8 {
        switch (c.link) {
            .udp => return null,
            .ws => |w| return switch (w.state()) {
                .failed => if (w.errorText().len > 0) w.errorText() else "connection failed",
                .closed => "connection closed",
                else => null,
            },
        }
    }

    /// Send a text message (sign-in) over the WebSocket; no-op on UDP.
    pub fn sendText(c: *NetClient, data: []const u8) void {
        switch (c.link) {
            .udp => {},
            .ws => |w| w.sendText(data),
        }
    }

    /// Sign in on this connection before joining (an id.neels.dev ID token).
    pub fn setAuth(c: *NetClient, id_token: []const u8) void {
        const prefix = "{\"t\":\"auth\",\"token\":\"";
        const suffix = "\"}";
        if (prefix.len + id_token.len + suffix.len > c.auth_buf.len) return;
        // a JWT is base64url and dots: nothing to escape
        for (id_token) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return;
        @memcpy(c.auth_buf[0..prefix.len], prefix);
        @memcpy(c.auth_buf[prefix.len..][0..id_token.len], id_token);
        @memcpy(c.auth_buf[prefix.len + id_token.len ..][0..suffix.len], suffix);
        c.auth_len = prefix.len + id_token.len + suffix.len;
    }

    pub fn linkOpen(c: *NetClient) bool {
        return switch (c.link) {
            .udp => true,
            .ws => |w| w.state() == .open,
        };
    }

    fn onText(c: *NetClient, data: []const u8) void {
        c.text_len = @min(data.len, c.text_buf.len);
        @memcpy(c.text_buf[0..c.text_len], data[0..c.text_len]);
        c.text_new = true;
    }

    /// The newest text message from the server, once.
    pub fn takeText(c: *NetClient) ?[]const u8 {
        if (!c.text_new) return null;
        c.text_new = false;
        return c.text_buf[0..c.text_len];
    }

    pub fn deinit(c: *NetClient) void {
        if (c.state == .connected) {
            var w = wire.Writer.init(&c.send_buf);
            proto.writeHeader(&w, .disconnect);
            for (0..3) |_| c.link.send(w.written());
        }
        c.link.close();
    }

    fn isLoopback(a: udp.Address) bool {
        return switch (a) {
            .ip4 => |v| v.bytes[0] == 127,
            .ip6 => false,
        };
    }

    // ------------------------------------------------------------------
    // per frame

    /// Receive packets and handle connection timers. Call once per frame.
    pub fn pump(c: *NetClient) void {
        const now = udp.nowNs(c.io);
        while (c.link.poll(&c.recv_buf, c)) |data| c.handlePacket(data, now);
        if (c.linkError() != null and c.state != .rejected) {
            c.state = .timed_out;
            return;
        }
        switch (c.state) {
            .connecting => {
                if (now - c.connect_start_ns > proto.TIMEOUT_NS * 2) {
                    c.state = .timed_out;
                } else if (now >= c.connect_resend_ns and c.linkOpen()) {
                    // the sign-in goes first: the server handles messages in order
                    if (!c.auth_sent and c.auth_len > 0) c.sendText(c.auth_buf[0..c.auth_len]);
                    c.auth_sent = true;
                    c.connect_resend_ns = now + 250 * std.time.ns_per_ms;
                    var w = wire.Writer.init(&c.send_buf);
                    proto.writeConnect(&w, .{
                        .nonce = c.nonce,
                        .name = c.name_buf[0..c.name_len],
                        .autopilot = c.autopilot,
                        .request = c.room.request,
                        .room = c.room.code,
                    });
                    c.link.send(w.written());
                }
            },
            .connected => if (now - c.last_recv_ns > proto.TIMEOUT_NS) {
                c.state = .timed_out;
            },
            else => {},
        }
    }

    /// How many fixed ticks to run this frame.
    pub fn ticksDue(c: *NetClient, frame_dt: f64) u32 {
        if (c.state != .connected or !c.have_snapshot) return 0;
        // Run our input clock slightly fast/slow so the server holds ~2 cmds:
        // low input latency without starving on jitter.
        const target_depth: f32 = 1;
        const rate = 1.0 + m.clamp((target_depth - c.queue_depth) * 0.02, -0.06, 0.06);
        c.tick_accum += frame_dt * game.TICK_RATE * rate;
        // advance the server clock estimate, then nudge it towards reality
        c.server_tick_est += frame_dt * game.TICK_RATE;
        const target: f64 = @as(f64, @floatFromInt(c.latest_tick)) + 1.0;
        const err = target - c.server_tick_est;
        if (@abs(err) > 16) c.server_tick_est = target else c.server_tick_est += err * 0.05;
        const n: u32 = @intFromFloat(@floor(c.tick_accum));
        c.tick_accum -= @floatFromInt(n);
        return @min(n, 8);
    }

    /// Fraction of the way to the next client tick (for smooth rendering).
    pub fn tickAlpha(c: *const NetClient) f32 {
        return @floatCast(m.clamp(@floatCast(c.tick_accum), 0, 1));
    }

    /// The (fractional) server tick remote agents are rendered at.
    pub fn renderTick(c: *const NetClient) f32 {
        return @floatCast(c.server_tick_est - INTERP_TICKS);
    }

    /// Run one fixed tick: send the cmd and predict the local agent.
    /// Returns the prediction output (for instant local shot effects).
    pub fn tick(c: *NetClient, cmd_in: Cmd) game.StepOut {
        var cmd = cmd_in;
        cmd.seq = c.next_seq;
        cmd.view_tick = c.renderTick();
        cmd = proto.quantizeCmd(cmd);
        c.cmds[cmd.seq % CMD_RING] = cmd;
        c.cmd_sent_ns[cmd.seq % CMD_RING] = udp.nowNs(c.io);
        c.next_seq +%= 1;

        // send the newest cmds (redundant)
        const n = @min(proto.INPUT_REDUNDANCY, c.next_seq - 1);
        var batch: [proto.INPUT_REDUNDANCY]Cmd = undefined;
        for (0..n) |i| batch[i] = c.cmds[(c.next_seq - @as(u32, @intCast(n)) + @as(u32, @intCast(i))) % CMD_RING];
        var w = wire.Writer.init(&c.send_buf);
        proto.writeInput(&w, clientTime(c.io), c.latest_tick, c.last_event_id, batch[0..n]);
        c.link.send(w.written());

        c.pred_prev_pos = c.pred.pos;
        if (c.autopilot or !c.pred.alive) return .{};
        return c.predictStep(cmd);
    }

    fn predictStep(c: *NetClient, cmd: Cmd) game.StepOut {
        const w = &c.world;
        const rooted = cmd.use and c.pred.use_t > 0;
        return game.stepAgent(&w.map, &c.pred, cmd, game.TICK_DT, .{
            .idx = c.agent,
            .buy_phase = w.phase == .buy,
            .fire_allowed = w.phase != .buy,
            .rooted = rooted,
            // the client only asks for this in practice, where it's honoured
            .infinite_ammo = cmd.infinite_ammo,
        });
    }

    /// Update the replicated world's agents for rendering at this moment:
    /// remote agents interpolated, local agent from prediction.
    pub fn interpolate(c: *NetClient, frame_dt: f32) void {
        const rt = c.renderTick();
        // find the two frames bracketing render time
        var a: ?*const InterpFrame = null;
        var b: ?*const InterpFrame = null;
        for (&c.snaps) |*f| {
            if (!f.valid) continue;
            const ft: f32 = @floatFromInt(f.tick);
            if (ft <= rt and (a == null or f.tick > a.?.tick)) a = f;
            if (ft > rt and (b == null or f.tick < b.?.tick)) b = f;
        }
        if (a == null and b == null) return;
        const fa = a orelse b.?;
        const fb = b orelse fa;
        const span: f32 = @floatFromInt(fb.tick -% fa.tick);
        const t = if (span > 0) m.clamp((rt - @as(f32, @floatFromInt(fa.tick))) / span, 0, 1) else 0;

        for (0..c.world.num_agents) |i| {
            if (i == c.agent and !c.autopilot) continue;
            const ag = &c.world.agents[i];
            ag.pos = fa.pos[i].lerp(fb.pos[i], t);
            ag.yaw = fa.yaw[i] + m.wrapAngle(fb.yaw[i] - fa.yaw[i]) * t;
            ag.pitch = fa.pitch[i] + (fb.pitch[i] - fa.pitch[i]) * t;
            ag.crouch = fa.crouch[i] + (fb.crouch[i] - fa.crouch[i]) * t;
        }
        if (!c.autopilot) {
            // local agent: predicted state, smoothed between ticks and corrections
            const me = &c.world.agents[c.agent];
            const alive = me.alive;
            const death_t = me.death_t;
            const kills = me.kills;
            const deaths = me.deaths;
            const stats = .{ me.assists, me.damage_dealt, me.hits, me.headshots };
            const name_buf = me.name_buf;
            const name_len = me.name_len;
            const team = me.team;
            const squad = me.squad;
            const controller = me.controller;
            me.* = c.pred;
            me.alive = alive;
            me.death_t = death_t;
            me.kills = kills;
            me.deaths = deaths;
            me.assists, me.damage_dealt, me.hits, me.headshots = stats;
            me.name_buf = name_buf;
            me.name_len = name_len;
            me.team = team;
            me.squad = squad;
            me.controller = controller;
            me.pos = c.pred_prev_pos.lerp(c.pred.pos, c.tickAlpha()).add(c.pred_error);
            c.pred_error = c.pred_error.scale(@exp(-frame_dt * 12));
        } else {
            // autopilot: not predicted, but the HUD still needs our private state
            const me = &c.world.agents[c.agent];
            const p = &c.snap.private;
            me.mag = p.mag;
            me.reserve = p.reserve;
            me.reload_t = p.reload_t;
            me.credits = p.credits;
        }
        for (c.world.agents[0..c.world.num_agents]) |*ag| {
            if (ag.muzzle_t > 0) ag.muzzle_t = @max(0, ag.muzzle_t - frame_dt);
        }
    }

    /// Pop all events received since the last call.
    pub fn takeEvents(c: *NetClient) []const game.Event {
        const n = c.num_events;
        c.num_events = 0;
        return c.events[0..n];
    }

    // ------------------------------------------------------------------

    fn handlePacket(c: *NetClient, data: []const u8, now: i96) void {
        var r = wire.Reader.init(data);
        const t = proto.readHeader(&r) orelse return;
        switch (t) {
            .accept => {
                const acc = proto.readAccept(&r) orelse return;
                if (acc.nonce != c.nonce) return;
                if (c.state == .connecting) {
                    c.state = .connected;
                    c.accepted = acc;
                    c.agent = acc.agent;
                    c.last_recv_ns = now;
                    c.server_tick_est = @floatFromInt(acc.tick);
                }
            },
            .reject => {
                if (c.state != .connecting) return;
                const why = r.u8_();
                c.reject_reason = if (why <= @intFromEnum(proto.RejectReason.sign_in)) @enumFromInt(why) else .full;
                c.state = .rejected;
            },
            .snapshot => {
                if (c.state != .connected) return;
                if (!proto.readSnapshot(&r, &c.snap)) return;
                c.snapshots_received += 1;
                c.last_recv_ns = now;
                c.applySnapshot(now);
            },
            else => {},
        }
    }

    fn applySnapshot(c: *NetClient, now: i96) void {
        const s = &c.snap;
        // events are reliable and may arrive in any snapshot; dedupe by id
        for (s.events[0..s.num_events]) |e| {
            if (c.last_event_id != 0 and !seqNewer(e.id, c.last_event_id)) continue;
            // only accept the next expected id so ordering stays intact
            if (c.last_event_id != 0 and e.id != nextId(c.last_event_id)) continue;
            c.last_event_id = e.id;
            if (c.num_events < c.events.len) {
                c.events[c.num_events] = e;
                c.num_events += 1;
            }
            c.applyEventToWorld(&e);
        }
        if (c.have_snapshot and !seqNewer32(s.tick, c.latest_tick)) return; // stale

        const first = !c.have_snapshot;
        c.have_snapshot = true;
        c.latest_tick = s.tick;
        c.agent = s.you;
        c.queue_depth = c.queue_depth * 0.9 + @as(f32, @floatFromInt(s.queue_depth)) * 0.1;
        if (first) c.server_tick_est = @floatFromInt(s.tick);

        const w = &c.world;
        w.tick = s.tick;
        w.phase = s.phase;
        w.phase_t = s.phase_t;
        w.round = s.round;
        w.score = s.score;
        w.charge = s.charge;
        w.num_agents = s.num_agents;
        for (s.agents[0..s.num_agents], 0..) |as, i| {
            const a = &w.agents[i];
            a.alive = as.alive;
            a.on_ground = as.on_ground;
            a.scoped = as.scoped;
            a.controller = if (as.human) .human else .bot;
            a.team = as.team;
            a.squad = as.squad;
            a.vel = as.vel;
            a.hp = as.hp;
            a.armor = as.armor;
            a.primary = as.primary;
            a.secondary = as.secondary;
            a.slot = as.slot;
            a.skins[@intFromEnum(a.weapon())] = as.skin;
            a.death_t = as.death_t;
            a.kills = as.kills;
            a.deaths = as.deaths;
            a.assists = as.assists;
            a.damage_dealt = as.damage_dealt;
            // only the share is sent: as hits out of 100
            a.hits = 100;
            a.headshots = as.hs_pct;
            a.credits = as.credits;
            a.reload_t = if (as.reloading) 1 else 0;
            a.name_buf = as.name_buf;
            a.name_len = as.name_len;
            const my_team = s.agents[s.you].team;
            a.spotted[@intFromEnum(my_team)] = if (as.spotted) 1 else 0;
            if (first or i != c.agent or c.autopilot) {
                a.pos = as.pos;
                a.yaw = as.yaw;
                a.pitch = as.pitch;
                a.crouch = as.crouch;
            }
        }
        w.num_smokes = s.num_smokes;
        @memcpy(w.smokes[0..s.num_smokes], s.smokes[0..s.num_smokes]);
        w.num_projectiles = s.num_projectiles;
        @memcpy(w.projectiles[0..s.num_projectiles], s.projectiles[0..s.num_projectiles]);

        // interpolation history
        const f = &c.snaps[s.tick % SNAP_RING];
        f.* = .{ .tick = s.tick, .valid = true };
        for (s.agents[0..s.num_agents], 0..) |as, i| {
            f.pos[i] = as.pos;
            f.yaw[i] = as.yaw;
            f.pitch[i] = as.pitch;
            f.crouch[i] = as.crouch;
            f.alive[i] = as.alive;
        }

        // network round trip: echoed send time minus server hold time
        _ = now;
        if (s.echo_time != 0) {
            const units = clientTime(c.io) -% s.echo_time -% s.echo_hold;
            if (units < 50_000) { // < 5 s, otherwise stale/garbage
                const ms = @as(f32, @floatFromInt(units)) / 10.0;
                c.rtt_ms = if (c.rtt_ms == 0) ms else c.rtt_ms * 0.9 + ms * 0.1;
            }
        }
        c.reconcile(first);
    }

    fn reconcile(c: *NetClient, first: bool) void {
        const s = &c.snap;
        const p = &s.private;
        const as = &s.agents[s.you];
        const before = c.pred.pos;

        var a = &c.pred;
        a.* = c.world.agents[s.you];
        a.alive = as.alive;
        a.pos = p.pos;
        a.vel = p.vel;
        a.crouch = p.crouch;
        a.on_ground = p.on_ground;
        a.dash_t = p.dash_t;
        a.dash = p.dash;
        a.mag = p.mag;
        a.reserve = p.reserve;
        a.burst_left = p.burst_left;
        a.burst_alt = p.burst_alt;
        a.spin = p.spin;
        a.since_shot = p.since_shot;
        a.tag_t = p.tag_t;
        a.tag_mult = p.tag_mult;
        a.land_t = p.land_t;
        a.zoom_level = p.zoom_level;
        a.prev_alt = p.prev_alt;
        a.fire_cd = p.fire_cd;
        a.reload_t = p.reload_t;
        a.switch_t = p.switch_t;
        a.spray = p.spray;
        a.recoil = p.recoil;
        a.recoil_yaw = p.recoil_yaw;
        a.scoped = p.scoped;
        a.prev_fire = p.prev_fire;
        a.slot = p.slot;
        a.smokes = p.smokes;
        a.flashes = p.flashes;
        a.use_t = p.use_t;
        a.blind_t = p.blind_t;
        a.step_t = p.step_t;
        a.muzzle_t = p.muzzle_t;
        a.credits = p.credits;
        a.hp = p.hp;
        a.armor = p.armor;
        a.primary = p.primary;
        a.secondary = p.secondary;
        if (s.ack_seq != 0) {
            const acked = c.cmds[s.ack_seq % CMD_RING];
            a.yaw = acked.yaw;
            a.pitch = acked.pitch;
        }

        if (c.autopilot or !a.alive) {
            c.pred_prev_pos = a.pos;
            c.pred_error = .zero;
            return;
        }
        // replay cmds the server hasn't processed yet
        var seq = s.ack_seq +% 1;
        var replayed: u32 = 0;
        while (seqNewer32(c.next_seq, seq) and replayed < CMD_RING) : (replayed += 1) {
            _ = c.predictStep(c.cmds[seq % CMD_RING]);
            seq +%= 1;
        }
        if (first) {
            c.pred_prev_pos = a.pos;
            c.pred_error = .zero;
        } else {
            const delta = before.sub(a.pos);
            // small corrections are smoothed, big ones (teleports) snap
            if (delta.len() < 1.5) c.pred_error = c.pred_error.add(delta) else {
                c.pred_error = .zero;
                c.pred_prev_pos = a.pos;
            }
        }
    }

    /// Cosmetic world state changes driven by events.
    fn applyEventToWorld(c: *NetClient, e: *const game.Event) void {
        switch (e.kind) {
            .shot => if (e.agent < game.MAX_AGENTS) {
                c.world.agents[e.agent].muzzle_t = 0.05;
            },
            else => {},
        }
    }
};

/// Client clock in 100us units (wrapping), never 0.
fn clientTime(io: std.Io) u32 {
    const t: u32 = @truncate(@as(u96, @bitCast(@divTrunc(udp.nowNs(io), 100 * std.time.ns_per_us))));
    return if (t == 0) 1 else t;
}

fn seqNewer(a: u16, b: u16) bool {
    return a != b and (a -% b) < 0x8000;
}

fn nextId(id: u16) u16 {
    const n = id +% 1;
    return if (n == 0) 1 else n;
}

fn seqNewer32(a: u32, b: u32) bool {
    return a != b and (a -% b) < 0x8000_0000;
}
