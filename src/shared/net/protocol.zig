//! Wire protocol shared by client and server.
//!
//!  client -> server: connect, input (redundant recent cmds + acks), disconnect
//!  server -> client: accept / reject, snapshot (world state + private state
//!                    + reliable events the client hasn't acked yet)
const std = @import("std");
const wire = @import("wire.zig");
const game = @import("../game.zig");
const wpn = @import("../weapons.zig");
const m = @import("../math.zig");

const Writer = wire.Writer;
const Reader = wire.Reader;
const Game = game.Game;
const Cmd = game.Cmd;
const Vec3 = m.Vec3;

pub const MAGIC: u32 = 0x5A47_5254; // "ZGRT"
pub const VERSION: u8 = 3;
pub const DEFAULT_PORT: u16 = 27015;
pub const MAX_PACKET = 1400;
/// Snapshots go out every N ticks (128 / 2 = 64 Hz).
pub const SNAPSHOT_INTERVAL = 2;
/// Each input packet repeats this many recent cmds to survive loss.
pub const INPUT_REDUNDANCY = 8;
pub const TIMEOUT_NS: i96 = 5 * std.time.ns_per_s;
pub const MAX_SNAPSHOT_EVENTS = 48;

pub const MsgType = enum(u8) {
    connect,
    accept,
    reject,
    input,
    snapshot,
    disconnect,
};

pub const RejectReason = enum(u8) {
    /// the room's human slots are taken
    full,
    version,
    /// no room has that code
    no_room,
    /// the server can't open another room
    busy,
    /// ranked needs an account
    sign_in,

    pub fn text(r: RejectReason) []const u8 {
        return switch (r) {
            .full => "ROOM IS FULL",
            .version => "SERVER RUNS ANOTHER VERSION",
            .no_room => "NO ROOM WITH THAT CODE",
            .busy => "SERVER IS FULL",
            .sign_in => "SIGN IN (N) TO PLAY RANKED",
        };
    }
};

/// Room codes: 5 characters from an alphabet without look-alikes.
pub const ROOM_CODE_LEN = 5;
pub const ROOM_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

/// What a connecting client asks for (ignored by a single-room server).
pub const RoomRequest = enum(u8) {
    /// any open public match (made if there's none)
    quick,
    /// a new private room, joined by its code
    create,
    /// the room with `Connect.room`
    join,
    /// a rated match: waits briefly for players near your rank, then
    /// starts with bots in the empty slots (needs an account)
    ranked,
};

pub fn writeHeader(w: *Writer, t: MsgType) void {
    w.u32_(MAGIC);
    w.u8_(VERSION);
    w.u8_(@intFromEnum(t));
}

pub fn readHeader(r: *Reader) ?MsgType {
    if (r.u32_() != MAGIC) return null;
    if (r.u8_() != VERSION) return null;
    const t = r.u8_();
    if (r.err or t > @intFromEnum(MsgType.disconnect)) return null;
    return @enumFromInt(t);
}

// ---------------------------------------------------------------------------
// connect / accept

pub const Connect = struct {
    nonce: u32,
    name: []const u8,
    /// debug: let the bot AI drive this client's agent
    autopilot: bool,
    request: RoomRequest = .quick,
    /// the code, for `.join`
    room: []const u8 = "",
};

pub fn writeConnect(w: *Writer, c: Connect) void {
    writeHeader(w, .connect);
    w.u32_(c.nonce);
    w.bool_(c.autopilot);
    const n = @min(c.name.len, 15);
    w.u8_(@intCast(n));
    w.bytes(c.name[0..n]);
    w.u8_(@intFromEnum(c.request));
    const rn = @min(c.room.len, ROOM_CODE_LEN);
    w.u8_(@intCast(rn));
    w.bytes(c.room[0..rn]);
}

pub fn readConnect(r: *Reader) ?Connect {
    const nonce = r.u32_();
    const ap = r.bool_();
    const n = r.u8_();
    const name = r.bytes(@min(n, 15));
    const req = r.u8_();
    const rn = r.u8_();
    const room = r.bytes(@min(rn, ROOM_CODE_LEN));
    if (r.err or req > @intFromEnum(RoomRequest.ranked)) return null;
    return .{ .nonce = nonce, .name = name, .autopilot = ap, .request = @enumFromInt(req), .room = room };
}

pub const Accept = struct {
    nonce: u32,
    agent: u8,
    tick: u32,
    /// the room's code ("" on a single-room server)
    room: [ROOM_CODE_LEN]u8 = @splat(' '),
    room_len: u8 = 0,
    private: bool = false,
    /// results count towards rank (public matches with a signed-in player)
    ranked: bool = false,

    pub fn roomCode(a: *const Accept) []const u8 {
        return a.room[0..a.room_len];
    }
};

pub fn writeAccept(w: *Writer, a: Accept) void {
    writeHeader(w, .accept);
    w.u32_(a.nonce);
    w.u8_(a.agent);
    w.u32_(a.tick);
    w.u8_(a.room_len);
    w.bytes(a.room[0..a.room_len]);
    w.u8_(@as(u8, @intFromBool(a.private)) | @as(u8, @intFromBool(a.ranked)) << 1);
}

pub fn readAccept(r: *Reader) ?Accept {
    var a: Accept = .{ .nonce = r.u32_(), .agent = r.u8_(), .tick = r.u32_() };
    a.room_len = @min(r.u8_(), ROOM_CODE_LEN);
    const code = r.bytes(a.room_len);
    if (code.len == a.room_len) @memcpy(a.room[0..a.room_len], code);
    const f = r.u8_();
    a.private = f & 1 != 0;
    a.ranked = f & 2 != 0;
    return if (r.err) null else a;
}

// ---------------------------------------------------------------------------
// input

const Btn = struct {
    const jump: u16 = 1 << 0;
    const crouch: u16 = 1 << 1;
    const walk: u16 = 1 << 2;
    const fire: u16 = 1 << 3;
    const scope: u16 = 1 << 4;
    const reload: u16 = 1 << 5;
    const use: u16 = 1 << 6;
    const drop: u16 = 1 << 7;
    const smoke: u16 = 1 << 8;
    const flash: u16 = 1 << 9;
    const dash: u16 = 1 << 10;
    const restart: u16 = 1 << 11;
    const infinite_ammo: u16 = 1 << 12;
};

fn writeCmd(w: *Writer, c: Cmd) void {
    w.int(i8, @intFromFloat(@round(std.math.clamp(c.forward, -1, 1) * 127)));
    w.int(i8, @intFromFloat(@round(std.math.clamp(c.right, -1, 1) * 127)));
    w.f32_(c.yaw);
    w.f32_(c.pitch);
    var b: u16 = 0;
    if (c.jump) b |= Btn.jump;
    if (c.crouch) b |= Btn.crouch;
    if (c.walk) b |= Btn.walk;
    if (c.fire) b |= Btn.fire;
    if (c.scope) b |= Btn.scope;
    if (c.reload) b |= Btn.reload;
    if (c.use) b |= Btn.use;
    if (c.drop_charge) b |= Btn.drop;
    if (c.smoke) b |= Btn.smoke;
    if (c.flash) b |= Btn.flash;
    if (c.dash) b |= Btn.dash;
    if (c.restart) b |= Btn.restart;
    if (c.infinite_ammo) b |= Btn.infinite_ammo;
    w.u16_(b);
    w.u8_(if (c.switch_slot) |s| @as(u8, @intFromEnum(s)) + 1 else 0);
    w.u8_(if (c.buy) |i| i + 1 else 0);
    w.u8_(if (c.equip) |e| e[0] +% 1 else 0);
    w.u8_(if (c.equip) |e| e[1] else 0);
    w.f32_(c.view_tick);
}

fn readCmd(r: *Reader, seq: u32) Cmd {
    var c: Cmd = .{ .seq = seq };
    c.forward = @as(f32, @floatFromInt(r.int(i8))) / 127.0;
    c.right = @as(f32, @floatFromInt(r.int(i8))) / 127.0;
    c.yaw = r.f32_();
    c.pitch = r.f32_();
    const b = r.u16_();
    c.jump = b & Btn.jump != 0;
    c.crouch = b & Btn.crouch != 0;
    c.walk = b & Btn.walk != 0;
    c.fire = b & Btn.fire != 0;
    c.scope = b & Btn.scope != 0;
    c.reload = b & Btn.reload != 0;
    c.use = b & Btn.use != 0;
    c.drop_charge = b & Btn.drop != 0;
    c.smoke = b & Btn.smoke != 0;
    c.flash = b & Btn.flash != 0;
    c.dash = b & Btn.dash != 0;
    c.restart = b & Btn.restart != 0;
    c.infinite_ammo = b & Btn.infinite_ammo != 0;
    const s = r.u8_();
    c.switch_slot = switch (s) {
        1 => .primary,
        2 => .secondary,
        3 => .melee,
        else => null,
    };
    const buy = r.u8_();
    c.buy = if (buy > 0 and buy <= wpn.shop.len) buy - 1 else null;
    const ew = r.u8_();
    const es = r.u8_();
    c.equip = if (ew > 0) .{ ew - 1, es } else null;
    c.view_tick = r.f32_();
    return c;
}

/// Apply the same quantization the wire does, so client prediction uses
/// exactly what the server will see.
pub fn quantizeCmd(c: Cmd) Cmd {
    var buf: [64]u8 = undefined;
    var w = Writer.init(&buf);
    writeCmd(&w, c);
    var r = Reader.init(w.written());
    return readCmd(&r, c.seq);
}

pub const InputHeader = struct {
    /// client clock in 100us units, echoed back for RTT measurement
    client_time: u32,
    ack_snapshot: u32,
    ack_event: u16,
    first_seq: u32,
    count: u8,
};

/// `cmds` are consecutive, oldest first; cmds[0].seq is the first seq.
pub fn writeInput(w: *Writer, client_time: u32, ack_snapshot: u32, ack_event: u16, cmds: []const Cmd) void {
    writeHeader(w, .input);
    w.u32_(client_time);
    w.u32_(ack_snapshot);
    w.u16_(ack_event);
    w.u32_(if (cmds.len > 0) cmds[0].seq else 0);
    w.u8_(@intCast(cmds.len));
    for (cmds) |c| writeCmd(w, c);
}

pub fn readInput(r: *Reader, out: []Cmd) ?struct { hdr: InputHeader, cmds: []Cmd } {
    const hdr: InputHeader = .{ .client_time = r.u32_(), .ack_snapshot = r.u32_(), .ack_event = r.u16_(), .first_seq = r.u32_(), .count = r.u8_() };
    const n = @min(hdr.count, out.len);
    for (0..n) |i| out[i] = readCmd(r, hdr.first_seq +% @as(u32, @intCast(i)));
    if (r.err) return null;
    return .{ .hdr = hdr, .cmds = out[0..n] };
}

// ---------------------------------------------------------------------------
// snapshot

pub const AgentState = struct {
    alive: bool = false,
    on_ground: bool = true,
    scoped: bool = false,
    human: bool = false,
    reloading: bool = false,
    spotted: bool = false,
    team: game.Team = .attack,
    squad: u1 = 0,
    pos: Vec3 = .zero,
    vel: Vec3 = .zero,
    yaw: f32 = 0,
    pitch: f32 = 0,
    crouch: f32 = 0,
    hp: f32 = 0,
    armor: f32 = 0,
    primary: ?wpn.WeaponId = null,
    secondary: wpn.WeaponId = .sting,
    slot: wpn.Slot = .secondary,
    /// skin of the held weapon
    skin: u8 = 0,
    death_t: f32 = 0,
    kills: u32 = 0,
    deaths: u32 = 0,
    assists: u32 = 0,
    damage_dealt: u32 = 0,
    /// headshot share of hits, 0..100
    hs_pct: u8 = 0,
    credits: u32 = 0,
    name_buf: [16]u8 = @splat(0),
    name_len: u8 = 0,
};

/// Full-precision state of the receiving client's own agent, used to
/// reconcile client-side prediction.
pub const PrivateState = struct {
    pos: Vec3 = .zero,
    vel: Vec3 = .zero,
    crouch: f32 = 0,
    on_ground: bool = true,
    dash_t: f32 = 0,
    dash: u8 = 0,
    mag: [3]u16 = .{ 0, 0, 1 },
    reserve: [3]u16 = .{ 0, 0, 0 },
    burst_left: u8 = 0,
    burst_alt: bool = false,
    spin: f32 = 0,
    since_shot: f32 = 0,
    tag_t: f32 = 0,
    tag_mult: f32 = 1,
    land_t: f32 = 0,
    zoom_level: u8 = 0,
    prev_alt: bool = false,
    fire_cd: f32 = 0,
    reload_t: f32 = 0,
    switch_t: f32 = 0,
    spray: f32 = 0,
    recoil: f32 = 0,
    recoil_yaw: f32 = 0,
    scoped: bool = false,
    prev_fire: bool = false,
    slot: wpn.Slot = .secondary,
    smokes: u8 = 0,
    flashes: u8 = 0,
    use_t: f32 = 0,
    blind_t: f32 = 0,
    step_t: f32 = 0,
    muzzle_t: f32 = 0,
    credits: u32 = 0,
    primary: ?wpn.WeaponId = null,
    secondary: wpn.WeaponId = .sting,
    hp: f32 = 0,
    armor: f32 = 0,
};

pub const Snapshot = struct {
    tick: u32 = 0,
    ack_seq: u32 = 0,
    /// how many of this client's cmds the server has buffered
    queue_depth: u8 = 0,
    echo_time: u32 = 0,
    echo_hold: u16 = 0,
    you: u8 = 0,
    phase: game.Phase = .buy,
    phase_t: f32 = 0,
    round: u32 = 0,
    score: [2]u32 = .{ 0, 0 },
    charge: game.ChargeState = .gone,
    num_agents: u8 = 0,
    agents: [game.MAX_AGENTS]AgentState = @splat(.{}),
    private: PrivateState = .{},
    num_smokes: u8 = 0,
    smokes: [16]game.Smoke = undefined,
    num_projectiles: u8 = 0,
    projectiles: [16]game.Projectile = undefined,
    num_events: u8 = 0,
    events: [MAX_SNAPSHOT_EVENTS]game.Event = undefined,
};

const POS_RANGE: f32 = 64;

fn writeVecQ(w: *Writer, v: Vec3, range: f32) void {
    w.qf16(v.x, range);
    w.qf16(v.y, range);
    w.qf16(v.z, range);
}

fn readVecQ(r: *Reader, range: f32) Vec3 {
    return .{ .x = r.qf16(range), .y = r.qf16(range), .z = r.qf16(range) };
}

fn writeVec(w: *Writer, v: Vec3) void {
    w.f32_(v.x);
    w.f32_(v.y);
    w.f32_(v.z);
}

fn readVec(r: *Reader) Vec3 {
    return .{ .x = r.f32_(), .y = r.f32_(), .z = r.f32_() };
}

fn slotFromByte(b: u8) wpn.Slot {
    return switch (b) {
        0 => .primary,
        2 => .melee,
        else => .secondary,
    };
}

fn weaponByte(w: ?wpn.WeaponId) u8 {
    return if (w) |x| @intFromEnum(x) else 255;
}

fn byteWeapon(b: u8) ?wpn.WeaponId {
    if (b >= wpn.weapons.len) return null;
    return @enumFromInt(b);
}

pub const SnapshotMeta = struct {
    ack_seq: u32,
    ack_event: u16,
    queue_depth: u8,
    /// latest client_time received, and how long ago (100us units)
    echo_time: u32,
    echo_hold: u16,
};

pub fn writeSnapshot(w: *Writer, g: *const Game, you: u8, meta: SnapshotMeta) void {
    const ack_event = meta.ack_event;
    writeHeader(w, .snapshot);
    w.u32_(g.tick);
    w.u32_(meta.ack_seq);
    w.u8_(meta.queue_depth);
    w.u32_(meta.echo_time);
    w.u16_(meta.echo_hold);
    w.u8_(you);
    w.u8_(@intFromEnum(g.phase));
    w.f32_(g.phase_t);
    w.u8_(@intCast(@min(g.round, 255)));
    w.u8_(@intCast(@min(g.score[0], 255)));
    w.u8_(@intCast(@min(g.score[1], 255)));
    switch (g.charge) {
        .carried => |i| {
            w.u8_(0);
            w.u8_(i);
        },
        .dropped => |p| {
            w.u8_(1);
            writeVec(w, p);
        },
        .planted => |p| {
            w.u8_(2);
            writeVec(w, p);
        },
        .gone => w.u8_(3),
    }

    const my_team = g.agents[you].team;
    w.u8_(@intCast(g.num_agents));
    for (g.agents[0..g.num_agents]) |*a| {
        var f: u8 = 0;
        if (a.alive) f |= 1;
        if (a.on_ground) f |= 2;
        if (a.scoped) f |= 4;
        if (a.controller == .human) f |= 8;
        if (a.reload_t > 0) f |= 16;
        if (a.team == my_team or a.spotted[@intFromEnum(my_team)] > 0) f |= 32;
        if (a.team == .defend) f |= 64;
        if (a.squad == 1) f |= 128;
        w.u8_(f);
        writeVec(w, a.pos);
        writeVecQ(w, a.vel, 32);
        w.angle(a.yaw);
        w.qf16(a.pitch, 2);
        w.qu8(a.crouch, 1);
        w.u8_(@intFromFloat(m.clamp(@ceil(a.hp), 0, 255)));
        w.u8_(@intFromFloat(m.clamp(@ceil(a.armor), 0, 255)));
        w.u8_(weaponByte(a.primary));
        w.u8_(@intFromEnum(a.secondary));
        w.u8_(@intFromEnum(a.slot));
        w.u8_(a.skins[@intFromEnum(a.weapon())]);
        w.qu8(a.death_t, 12);
        w.u8_(@intCast(@min(a.kills, 255)));
        w.u8_(@intCast(@min(a.deaths, 255)));
        w.u8_(@intCast(@min(a.assists, 255)));
        w.u16_(@intCast(@min(a.damage_dealt, 65535)));
        w.u8_(if (a.hits == 0) 0 else @intCast(a.headshots * 100 / a.hits));
        // only teammates' credits are revealed
        w.u16_(if (a.team == my_team) @intCast(@min(a.credits, 65535)) else 0);
        w.u8_(a.name_len);
        w.bytes(a.name());
    }

    // private
    const a = &g.agents[you];
    writeVec(w, a.pos);
    writeVec(w, a.vel);
    w.f32_(a.crouch);
    w.bool_(a.on_ground);
    w.f32_(a.dash_t);
    w.u8_(a.dash);
    w.u16_(a.mag[0]);
    w.u16_(a.mag[1]);
    w.u16_(a.reserve[0]);
    w.u16_(a.reserve[1]);
    w.u8_(a.burst_left);
    w.bool_(a.burst_alt);
    w.f32_(a.spin);
    w.f32_(a.since_shot);
    w.f32_(a.tag_t);
    w.f32_(a.tag_mult);
    w.f32_(a.land_t);
    w.u8_(a.zoom_level);
    w.bool_(a.prev_alt);
    w.f32_(a.fire_cd);
    w.f32_(a.reload_t);
    w.f32_(a.switch_t);
    w.f32_(a.spray);
    w.f32_(a.recoil);
    w.f32_(a.recoil_yaw);
    w.bool_(a.scoped);
    w.bool_(a.prev_fire);
    w.u8_(@intFromEnum(a.slot));
    w.u8_(a.smokes);
    w.u8_(a.flashes);
    w.f32_(a.use_t);
    w.f32_(a.blind_t);
    w.f32_(a.step_t);
    w.f32_(a.muzzle_t);
    w.u32_(a.credits);
    w.f32_(a.hp);
    w.f32_(a.armor);

    w.u8_(@intCast(g.num_smokes));
    for (g.smokes[0..g.num_smokes]) |s| {
        writeVecQ(w, s.pos, POS_RANGE);
        w.qu8(s.t, game.SMOKE_DURATION);
    }
    w.u8_(@intCast(g.num_projectiles));
    for (g.projectiles[0..g.num_projectiles]) |p| {
        w.u8_(@intFromEnum(p.kind));
        writeVecQ(w, p.pos, POS_RANGE);
    }

    // reliable events: everything after ack_event that still fits
    const count_pos = w.len;
    w.u8_(0);
    const Ctx = struct { w: *Writer, n: *u8 };
    var n: u8 = 0;
    g.eventsSince(ack_event, Ctx{ .w = w, .n = &n }, struct {
        fn f(c: Ctx, e: *const game.Event) bool {
            if (c.n.* >= MAX_SNAPSHOT_EVENTS or c.w.remaining() < 32) return false;
            writeEvent(c.w, e);
            c.n.* += 1;
            return true;
        }
    }.f);
    if (!w.overflow) w.buf[count_pos] = n;
}

fn writeEvent(w: *Writer, e: *const game.Event) void {
    w.u16_(e.id);
    w.u8_(@intFromEnum(e.kind));
    w.u8_(e.agent);
    w.u8_(e.other);
    w.u8_(@intFromEnum(e.weapon));
    w.u8_(@intFromBool(e.head));
    w.u8_(e.extra);
    w.u8_(e.extra2);
    writeVecQ(w, e.pos, POS_RANGE);
    switch (e.kind) {
        .shot => writeVecQ(w, e.end, POS_RANGE),
        .impact => {
            w.int(i8, @intFromFloat(@round(e.normal.x * 127)));
            w.int(i8, @intFromFloat(@round(e.normal.y * 127)));
            w.int(i8, @intFromFloat(@round(e.normal.z * 127)));
        },
        else => {},
    }
}

fn readEvent(r: *Reader) game.Event {
    var e: game.Event = .{ .kind = .shot };
    e.id = r.u16_();
    const k = r.u8_();
    e.kind = if (k <= @intFromEnum(game.EventKind.charge_pickup)) @enumFromInt(k) else .footstep;
    e.agent = r.u8_();
    e.other = r.u8_();
    e.weapon = byteWeapon(r.u8_()) orelse .sting;
    e.head = r.u8_() != 0;
    e.extra = r.u8_();
    e.extra2 = r.u8_();
    e.pos = readVecQ(r, POS_RANGE);
    switch (e.kind) {
        .shot => e.end = readVecQ(r, POS_RANGE),
        .impact => {
            e.normal.x = @as(f32, @floatFromInt(r.int(i8))) / 127.0;
            e.normal.y = @as(f32, @floatFromInt(r.int(i8))) / 127.0;
            e.normal.z = @as(f32, @floatFromInt(r.int(i8))) / 127.0;
        },
        else => {},
    }
    return e;
}

pub fn readSnapshot(r: *Reader, s: *Snapshot) bool {
    s.tick = r.u32_();
    s.ack_seq = r.u32_();
    s.queue_depth = r.u8_();
    s.echo_time = r.u32_();
    s.echo_hold = r.u16_();
    s.you = r.u8_();
    const ph = r.u8_();
    s.phase = if (ph <= @intFromEnum(game.Phase.match_end)) @enumFromInt(ph) else .buy;
    s.phase_t = r.f32_();
    s.round = r.u8_();
    s.score = .{ r.u8_(), r.u8_() };
    s.charge = switch (r.u8_()) {
        0 => .{ .carried = @min(r.u8_(), game.MAX_AGENTS - 1) },
        1 => .{ .dropped = readVec(r) },
        2 => .{ .planted = readVec(r) },
        else => .gone,
    };
    s.num_agents = @min(r.u8_(), game.MAX_AGENTS);
    if (s.you >= s.num_agents) return false;
    for (s.agents[0..s.num_agents]) |*a| {
        const f = r.u8_();
        a.alive = f & 1 != 0;
        a.on_ground = f & 2 != 0;
        a.scoped = f & 4 != 0;
        a.human = f & 8 != 0;
        a.reloading = f & 16 != 0;
        a.spotted = f & 32 != 0;
        a.team = if (f & 64 != 0) .defend else .attack;
        a.squad = if (f & 128 != 0) 1 else 0;
        a.pos = readVec(r);
        a.vel = readVecQ(r, 32);
        a.yaw = m.wrapAngle(r.angle());
        a.pitch = r.qf16(2);
        a.crouch = r.qu8(1);
        a.hp = @floatFromInt(r.u8_());
        a.armor = @floatFromInt(r.u8_());
        a.primary = byteWeapon(r.u8_());
        a.secondary = byteWeapon(r.u8_()) orelse .sting;
        a.slot = slotFromByte(r.u8_());
        a.skin = r.u8_();
        a.death_t = r.qu8(12);
        a.kills = r.u8_();
        a.deaths = r.u8_();
        a.assists = r.u8_();
        a.damage_dealt = r.u16_();
        a.hs_pct = r.u8_();
        a.credits = r.u16_();
        a.name_len = @min(r.u8_(), 16);
        const nb = r.bytes(a.name_len);
        if (nb.len == a.name_len) @memcpy(a.name_buf[0..a.name_len], nb);
    }

    const p = &s.private;
    p.pos = readVec(r);
    p.vel = readVec(r);
    p.crouch = r.f32_();
    p.on_ground = r.bool_();
    p.dash_t = r.f32_();
    p.dash = r.u8_();
    p.mag = .{ r.u16_(), r.u16_(), 1 };
    p.reserve = .{ r.u16_(), r.u16_(), 0 };
    p.burst_left = r.u8_();
    p.burst_alt = r.bool_();
    p.spin = r.f32_();
    p.since_shot = r.f32_();
    p.tag_t = r.f32_();
    p.tag_mult = r.f32_();
    p.land_t = r.f32_();
    p.zoom_level = r.u8_();
    p.prev_alt = r.bool_();
    p.fire_cd = r.f32_();
    p.reload_t = r.f32_();
    p.switch_t = r.f32_();
    p.spray = r.f32_();
    p.recoil = r.f32_();
    p.recoil_yaw = r.f32_();
    p.scoped = r.bool_();
    p.prev_fire = r.bool_();
    p.slot = slotFromByte(r.u8_());
    p.smokes = r.u8_();
    p.flashes = r.u8_();
    p.use_t = r.f32_();
    p.blind_t = r.f32_();
    p.step_t = r.f32_();
    p.muzzle_t = r.f32_();
    p.credits = r.u32_();
    p.hp = r.f32_();
    p.armor = r.f32_();
    p.primary = s.agents[s.you].primary;
    p.secondary = s.agents[s.you].secondary;

    s.num_smokes = @min(r.u8_(), 16);
    for (s.smokes[0..s.num_smokes]) |*sm| {
        sm.pos = readVecQ(r, POS_RANGE);
        sm.t = r.qu8(game.SMOKE_DURATION);
    }
    s.num_projectiles = @min(r.u8_(), 16);
    for (s.projectiles[0..s.num_projectiles]) |*pr| {
        pr.kind = if (r.u8_() == 0) .smoke else .flash;
        pr.pos = readVecQ(r, POS_RANGE);
        pr.vel = .zero;
        pr.t = 0;
        pr.owner = 0;
    }
    s.num_events = @min(r.u8_(), MAX_SNAPSHOT_EVENTS);
    for (s.events[0..s.num_events]) |*e| e.* = readEvent(r);
    return !r.err;
}

test "snapshot roundtrip" {
    var g = Game.init(5, .normal);
    for (0..300) |_| g.update(game.TICK_DT, &@as([game.MAX_AGENTS]Cmd, @splat(.{})));
    var buf: [MAX_PACKET]u8 = undefined;
    var w = Writer.init(&buf);
    writeSnapshot(&w, &g, 3, .{ .ack_seq = 77, .ack_event = 0, .queue_depth = 2, .echo_time = 0, .echo_hold = 0 });
    try std.testing.expect(!w.overflow);
    var r = Reader.init(w.written());
    try std.testing.expectEqual(MsgType.snapshot, readHeader(&r).?);
    var s: Snapshot = .{};
    try std.testing.expect(readSnapshot(&r, &s));
    try std.testing.expectEqual(g.tick, s.tick);
    try std.testing.expectEqual(@as(u32, 77), s.ack_seq);
    try std.testing.expectEqual(g.agents[3].pos, s.private.pos);
    try std.testing.expect(s.num_events > 0);
}

test "cmd quantization is idempotent" {
    const c: Cmd = .{ .seq = 9, .forward = 1, .right = -1, .yaw = 1.234, .pitch = -0.3, .fire = true, .buy = 3, .view_tick = 100.5 };
    const q = quantizeCmd(c);
    const q2 = quantizeCmd(q);
    try std.testing.expectEqual(q, q2);
    try std.testing.expectEqual(c.buy, q.buy);
}
