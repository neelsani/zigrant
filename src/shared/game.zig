//! Authoritative, platform-independent game simulation: rounds, economy,
//! movement, shooting, abilities and the charge. No rendering, windowing or
//! networking here. The server runs this; the client reuses `stepAgent` for
//! prediction and the `Game` struct as a mirror of replicated state.
const std = @import("std");
const m = @import("math.zig");
const mapmod = @import("map.zig");
const wpn = @import("weapons.zig");
const bots = @import("bots.zig");
const trainermod = @import("trainer.zig");

const Vec3 = m.Vec3;
const Aabb = m.Aabb;
const Map = mapmod.Map;
const Cell = mapmod.Cell;
const WeaponId = wpn.WeaponId;
const Slot = wpn.Slot;
const skinsmod = @import("skins.zig");

pub const TICK_RATE = 128;
pub const TICK_DT: f32 = 1.0 / @as(f32, TICK_RATE);

pub const Team = enum(u1) {
    attack,
    defend,
    pub fn other(t: Team) Team {
        return if (t == .attack) .defend else .attack;
    }
    pub fn spawnChar(t: Team) u8 {
        return if (t == .attack) 'a' else 'd';
    }
};

pub const Difficulty = enum(u8) { easy, normal, hard };

pub const Controller = enum(u8) { bot, human };

pub const MAX_AGENTS = 10;
pub const TEAM_SIZE = 5;
pub const ROUNDS_TO_WIN = 7;
pub const HALF_ROUNDS = 6;
pub const BUY_TIME: f32 = 15;
pub const ROUND_TIME: f32 = 100;
pub const CHARGE_TIME: f32 = 40;
pub const PLANT_TIME: f32 = 4;
pub const DEFUSE_TIME: f32 = 7;
pub const END_TIME: f32 = 5;
pub const PRACTICE_BUY_TIME: f32 = 8;
pub const PRACTICE_END_TIME: f32 = 1.5;
/// time to see what killed you before the practice round restarts
pub const PRACTICE_RESPAWN_DELAY: f32 = 1.2;
pub const MAX_CREDITS: u32 = 9000;

// Movement. Speeds scale with the held weapon's run speed (6.75 m/s with
// the blade). See docs/WEAPONS.md for where these numbers come from.
pub const RUN_SPEED: f32 = 6.75;
pub const WALK_MULT: f32 = 0.61;
/// crouch speed is not published; estimate
pub const CROUCH_MULT: f32 = 0.5;
pub const CROUCH_TRANSITION: f32 = 0.17;
/// fitted to Riot's measured stop times (rifle out, 5.4 m/s): full stop in
/// 0.17 s on release and 0.16 s counter-strafing; acceleration assumed equal
pub const GROUND_ACCEL: f32 = 33.75;
pub const GROUND_DECEL: f32 = 31.8;
pub const AIR_ACCEL: f32 = 6;
pub const AIR_DECEL: f32 = 0.5;
pub const GRAVITY: f32 = 23.5;
pub const JUMP_VEL: f32 = 6.9;
/// hit slow ("tagging")
pub const TAG_TIME: f32 = 0.4;
/// bullets slow the target by 72.5%
pub const TAG_SPEED_MULT: f32 = 0.275;
/// landing from a jump adds flat error for a moment
pub const LAND_PENALTY_DEG: f32 = 7;
pub const LAND_PENALTY_TIME: f32 = 0.225;
pub const MELEE_RANGE: f32 = 2.2;
pub const HALF_W: f32 = 0.3;
pub const STAND_H: f32 = 1.8;
pub const CROUCH_H: f32 = 1.2;
pub const SMOKE_RADIUS: f32 = 3.6;
pub const SMOKE_DURATION: f32 = 14;
pub const EXPLOSION_RADIUS: f32 = 14;
/// Maximum lag compensation window.
pub const MAX_REWIND_TICKS = 32;
pub const HISTORY_LEN = 64;

/// Input for one agent for one tick. Produced by local input or bot AI;
/// network clients send these to the server.
pub const Cmd = struct {
    seq: u32 = 0,
    forward: f32 = 0,
    right: f32 = 0,
    yaw: f32 = 0,
    pitch: f32 = 0,
    jump: bool = false,
    crouch: bool = false,
    walk: bool = false,
    fire: bool = false,
    scope: bool = false,
    reload: bool = false,
    use: bool = false,
    drop_charge: bool = false,
    smoke: bool = false,
    flash: bool = false,
    dash: bool = false,
    /// practice only: skip the buy phase, or restart the round
    restart: bool = false,
    /// practice / aim trainer only: the magazine never runs down
    infinite_ammo: bool = false,
    /// cosmetic: equip skin [1] on weapon [0]
    equip: ?[2]u8 = null,
    switch_slot: ?Slot = null,
    /// index into `weapons.shop`
    buy: ?u8 = null,
    /// server tick (fractional) the client was rendering when this cmd was
    /// generated; used for lag compensation. 0 = none.
    view_tick: f32 = 0,
};

pub const Agent = struct {
    name_buf: [16]u8 = @splat(0),
    name_len: u8 = 0,
    squad: u1 = 0,
    team: Team = .attack,
    controller: Controller = .bot,
    alive: bool = false,

    pos: Vec3 = .zero,
    vel: Vec3 = .zero,
    yaw: f32 = 0,
    pitch: f32 = 0,
    on_ground: bool = true,
    crouch: f32 = 0,

    hp: f32 = 100,
    armor: f32 = 0,
    credits: u32 = 800,

    primary: ?WeaponId = null,
    secondary: WeaponId = .sting,
    slot: Slot = .secondary,
    mag: [3]u16 = .{ 0, 0, 1 },
    reserve: [3]u16 = .{ 0, 0, 0 },

    /// rounds left in the current burst
    burst_left: u8 = 0,
    /// burst came from the alt (hip) trigger
    burst_alt: bool = false,
    /// spin-up progress 0..1 (heavies)
    spin: f32 = 0,
    /// seconds since the last shot (accuracy recovery)
    since_shot: f32 = 10,
    /// seconds of hit slow ("tagging") left, and its speed multiplier
    tag_t: f32 = 0,
    tag_mult: f32 = 1,
    /// landing inaccuracy timer
    land_t: f32 = 0,
    /// 0 = hip, 1 = first zoom, 2 = second zoom (snipers)
    zoom_level: u8 = 0,
    prev_alt: bool = false,
    /// equipped skin per weapon (cosmetic)
    skins: [wpn.COUNT]u8 = @splat(0),

    fire_cd: f32 = 0,
    reload_t: f32 = 0,
    switch_t: f32 = 0,
    spray: f32 = 0,
    recoil: f32 = 0,
    recoil_yaw: f32 = 0,
    scoped: bool = false,
    prev_fire: bool = false,
    muzzle_t: f32 = 0,

    smokes: u8 = 0,
    flashes: u8 = 0,
    dash: u8 = 1,
    dash_t: f32 = 0,
    blind_t: f32 = 0,

    kills: u32 = 0,
    deaths: u32 = 0,
    assists: u32 = 0,
    /// match stats: health + shield taken off enemies, and shots that hit
    /// an enemy (any part / the head)
    damage_dealt: u32 = 0,
    hits: u32 = 0,
    headshots: u32 = 0,
    /// who has damaged this agent since it spawned (for assists)
    hurt_by: [MAX_AGENTS]bool = @splat(false),
    death_t: f32 = 0,

    use_t: f32 = 0,
    step_t: f32 = 0,
    /// seconds left that this agent is visible to each team (index by Team)
    spotted: [2]f32 = .{ 0, 0 },

    bot: bots.Bot = .{},

    pub fn name(a: *const Agent) []const u8 {
        return a.name_buf[0..a.name_len];
    }
    pub fn setName(a: *Agent, n: []const u8) void {
        const l = @min(n.len, a.name_buf.len);
        @memcpy(a.name_buf[0..l], n[0..l]);
        a.name_len = @intCast(l);
    }
    pub fn height(a: *const Agent) f32 {
        return STAND_H + (CROUCH_H - STAND_H) * a.crouch;
    }
    pub fn eye(a: *const Agent) Vec3 {
        return a.pos.add(.{ .y = a.height() - 0.12 });
    }
    pub fn weapon(a: *const Agent) WeaponId {
        return switch (a.slot) {
            .primary => a.primary orelse a.secondary,
            .secondary => a.secondary,
            .melee => .blade,
        };
    }
    pub fn aimDir(a: *const Agent) Vec3 {
        return m.dirFromAngles(a.yaw + a.recoil_yaw, a.pitch + a.recoil);
    }
    pub fn slotIndex(a: *const Agent) usize {
        return @intFromEnum(a.slot);
    }
    pub fn headBox(a: *const Agent) Aabb {
        const h = a.height();
        const c = a.pos.add(.{ .y = h - 0.16 });
        return .{ .min = c.sub(.{ .x = 0.15, .y = 0.15, .z = 0.15 }), .max = c.add(.{ .x = 0.15, .y = 0.15, .z = 0.15 }) };
    }
    pub fn bodyBox(a: *const Agent) Aabb {
        const h = a.height();
        return .{
            .min = a.pos.add(.{ .x = -0.27, .y = h * 0.47, .z = -0.27 }),
            .max = a.pos.add(.{ .x = 0.27, .y = h - 0.31, .z = 0.27 }),
        };
    }
    pub fn legBox(a: *const Agent) Aabb {
        const h = a.height();
        return .{
            .min = a.pos.add(.{ .x = -0.22, .y = 0, .z = -0.22 }),
            .max = a.pos.add(.{ .x = 0.22, .y = h * 0.47, .z = 0.22 }),
        };
    }
};

// ---------------------------------------------------------------------------
// Pure per-agent step (movement + weapon handling). Shared by the server
// simulation and client-side prediction, so both must stay deterministic.

pub const StepCtx = struct {
    idx: u8,
    buy_phase: bool,
    fire_allowed: bool,
    rooted: bool,
    /// shots don't use ammo and nothing reloads (practice setting)
    infinite_ammo: bool = false,
};

pub const Shot = struct {
    origin: Vec3,
    dir: Vec3,
    weapon: WeaponId,
    /// alt-fire shot (slug, heavy melee)
    alt: bool = false,
    /// pellet-spread seed (per command)
    seed: u64 = 0,
    /// cone (rad) pellets are scattered over
    spread: f32 = 0,
};

pub const StepOut = struct {
    shot: ?Shot = null,
    footstep: bool = false,
    dashed: bool = false,
    reload_started: bool = false,
};

/// Movement error (deg) for a weapon at a horizontal speed. Standing still is
/// anything under `deadzone` x max speed; above that, error ramps to the walk
/// value at walk speed and to the run value at full run speed.
pub fn moveError(w: *const wpn.Weapon, hspeed: f32, crouched: bool) f32 {
    const dz = w.deadzone * w.run_speed;
    if (hspeed <= dz) return 0;
    if (crouched) return w.cwalk_error;
    const walk_v = w.run_speed * WALK_MULT;
    if (hspeed <= walk_v) return w.walk_error * (hspeed - dz) / @max(walk_v - dz, 0.01);
    return w.walk_error + (w.run_error - w.walk_error) * m.clamp((hspeed - walk_v) / (w.run_speed - walk_v), 0, 1);
}

/// Deterministic per-shot spread: client and server agree on the direction.
fn shotRng(idx: u8, seq: u32) std.Random.DefaultPrng {
    return .init((@as(u64, seq) << 8) ^ (@as(u64, idx) *% 0x9E3779B97F4A7C15) ^ 0xA5A5_1234);
}

pub fn stepAgent(map: *const Map, a: *Agent, cmd_in: Cmd, dt: f32, ctx: StepCtx) StepOut {
    var out: StepOut = .{};
    var cmd = cmd_in;
    a.yaw = m.wrapAngle(cmd.yaw);
    a.pitch = m.clamp(cmd.pitch, -1.5, 1.5);
    if (a.blind_t > 0) a.blind_t = @max(0, a.blind_t - dt);
    if (a.muzzle_t > 0) a.muzzle_t = @max(0, a.muzzle_t - dt);

    if (ctx.rooted) {
        cmd.forward = 0;
        cmd.right = 0;
        cmd.jump = false;
        cmd.fire = false;
    }

    // --- movement
    a.crouch = m.approach(a.crouch, if (cmd.crouch) 1.0 else 0.0, dt / CROUCH_TRANSITION);
    if (a.tag_t > 0) a.tag_t = @max(0, a.tag_t - dt);
    const w = wpn.get(a.weapon());
    var max_speed: f32 = w.run_speed;
    if (cmd.walk) max_speed = w.run_speed * WALK_MULT;
    if (a.crouch > 0.5) max_speed = w.run_speed * CROUCH_MULT;
    if (a.zoom_level > 0) max_speed *= w.ads_move_mult;
    if (a.tag_t > 0 and a.on_ground) max_speed *= a.tag_mult;
    if (a.land_t > 0) a.land_t = @max(0, a.land_t - dt);

    const fwd = m.dirFromAngles(a.yaw, 0);
    const right = m.rightFromYaw(a.yaw);
    var wish = fwd.scale(cmd.forward).add(right.scale(cmd.right));
    if (wish.len() > 1) wish = wish.norm();
    const target_vel = wish.scale(max_speed);

    if (a.dash_t > 0) {
        a.dash_t = @max(0, a.dash_t - dt);
    } else {
        // ground: constant accel toward the wish velocity, so a counter-strafe
        // (opposite key) stops you in STOP_TIME; air: weak steering only.
        const accel: f32 = if (a.on_ground) GROUND_ACCEL else AIR_ACCEL;
        const decel: f32 = if (a.on_ground) GROUND_DECEL else AIR_DECEL;
        const rate = if (wish.len() > 0.01) accel else decel;
        var hv = Vec3{ .x = a.vel.x, .z = a.vel.z };
        const diff = target_vel.sub(hv);
        const dl = diff.len();
        const step = rate * dt;
        if (dl <= step) hv = target_vel else hv = hv.add(diff.scale(step / dl));
        a.vel.x = hv.x;
        a.vel.z = hv.z;
    }

    if (cmd.dash and a.dash > 0 and !ctx.buy_phase and !ctx.rooted) {
        a.dash -= 1;
        a.dash_t = 0.17;
        const d = if (wish.len() > 0.01) wish.norm() else fwd;
        a.vel = d.scale(17);
        a.vel.y = 0.5;
        out.dashed = true;
    }

    if (cmd.jump and a.on_ground and a.crouch < 0.5) {
        a.vel.y = JUMP_VEL;
        a.on_ground = false;
    }
    if (a.dash_t <= 0) a.vel.y -= GRAVITY * dt;

    const old_pos = a.pos;
    const was_air = !a.on_ground;
    const res = map.moveBody(&a.pos, &a.vel, HALF_W, a.height(), dt);
    a.on_ground = res.on_ground;
    if (was_air and a.on_ground) a.land_t = LAND_PENALTY_TIME;

    if (ctx.buy_phase and !insideSpawn(a.pos, a.team)) {
        a.pos.x = old_pos.x;
        a.pos.z = old_pos.z;
        a.vel.x = 0;
        a.vel.z = 0;
    }

    const hspeed = a.vel.lenXZ();
    if (a.on_ground and hspeed > w.run_speed * WALK_MULT + 0.3 and a.crouch < 0.5) {
        a.step_t -= dt;
        if (a.step_t <= 0) {
            a.step_t = 0.36;
            out.footstep = true;
        }
    } else a.step_t = @min(a.step_t, 0.1);

    // --- weapon
    if (a.fire_cd > 0) a.fire_cd = @max(0, a.fire_cd - dt);
    a.since_shot += dt;
    if (cmd.switch_slot) |sl| {
        const ok = switch (sl) {
            .primary => a.primary != null,
            .secondary, .melee => true,
        };
        if (sl != a.slot and ok) {
            a.slot = sl;
            a.switch_t = wpn.get(a.weapon()).equip_time;
            a.reload_t = 0;
            a.zoom_level = 0;
            a.burst_left = 0;
            a.spray = 0;
            a.spin = 0;
        }
    }
    if (a.switch_t > 0) a.switch_t = @max(0, a.switch_t - dt);

    const wid = a.weapon();
    const cw = wpn.get(wid);
    const si = a.slotIndex();
    const melee = cw.category == .melee;

    if (ctx.infinite_ammo and !melee) {
        // practice: a full magazine, always; no reloading
        a.mag[si] = cw.mag;
        a.reload_t = 0;
    } else if (!melee) {
        if (a.reload_t > 0) {
            a.reload_t -= dt;
            if (a.reload_t <= 0) {
                const need = cw.mag - a.mag[si];
                const take = @min(need, a.reserve[si]);
                a.mag[si] += take;
                a.reserve[si] -= take;
                a.reload_t = 0;
            }
        } else if ((cmd.reload or (a.mag[si] == 0 and cmd.fire)) and a.mag[si] < cw.mag and a.reserve[si] > 0 and a.switch_t <= 0 and a.burst_left == 0) {
            a.reload_t = cw.reload_time;
            a.zoom_level = 0;
            out.reload_started = true;
        }
    }

    // right mouse: zoom (hold; snipers toggle through their zoom levels),
    // or an alternate trigger (hip burst, slug, heavy melee)
    const alt_edge = cmd.scope and !a.prev_alt;
    a.prev_alt = cmd.scope;
    const busy = a.reload_t > 0 or a.switch_t > 0;
    if (cw.aimable()) {
        if (busy) {
            a.zoom_level = 0;
        } else if (cw.hasScope()) {
            if (alt_edge) {
                const levels: u8 = if (cw.zoom2 > 0) 2 else 1;
                a.zoom_level = if (a.zoom_level >= levels) 0 else a.zoom_level + 1;
            }
        } else a.zoom_level = @intFromBool(cmd.scope);
    } else a.zoom_level = 0;
    a.scoped = a.zoom_level > 0;
    const aimed = a.scoped;

    // spin-up (heavies): builds while the trigger is held
    if (cw.spin_time > 0) {
        if (cmd.fire and !busy) {
            a.spin = @min(1, a.spin + dt / cw.spin_time);
        } else a.spin = @max(0, a.spin - dt * 2 / cw.spin_time);
    }

    // which trigger fires this tick
    var fire_alt = false;
    var trigger = false;
    if (a.burst_left > 0) {
        trigger = true;
        fire_alt = a.burst_alt;
    } else if (cw.alt == .pellets or cw.alt == .heavy_melee) {
        if (alt_edge or (cw.alt == .heavy_melee and cmd.scope)) {
            trigger = true;
            fire_alt = true;
        }
    }
    if (!trigger) trigger = if (cw.automatic) cmd.fire else (cmd.fire and !a.prev_fire);
    a.prev_fire = cmd.fire;

    const has_ammo = melee or a.mag[si] > 0;
    const can_fire = a.fire_cd <= 0 and !busy and has_ammo and ctx.fire_allowed and a.blind_t < 1.5;

    if (trigger and can_fire) {
        // start a burst?
        if (a.burst_left == 0) {
            if (aimed and cw.alt == .zoom_burst) {
                a.burst_left = cw.burst;
                a.burst_alt = false;
            }
        }
        // cooldown until the next shot
        if (a.burst_left > 1) {
            a.fire_cd = 1.0 / cw.burst_rate;
        } else if (a.burst_left == 1) {
            // last round of a burst: wait out the burst cycle
            const cycle = if (cw.ads_rate > 0) cw.ads_rate else cw.rate;
            a.fire_cd = 1.0 / cycle - @as(f32, @floatFromInt(cw.burst -| 1)) / cw.burst_rate;
            a.fire_cd = @max(a.fire_cd, 1.0 / cw.burst_rate);
        } else if (fire_alt and cw.alt == .heavy_melee) {
            a.fire_cd = 1.0;
        } else if (fire_alt and cw.alt == .pellets) {
            a.fire_cd = 1.0 / cw.alt_rate;
        } else if (cw.spin_time > 0 and !aimed) {
            a.fire_cd = 1.0 / (cw.spin_min_rate + (cw.rate - cw.spin_min_rate) * a.spin);
        } else {
            a.fire_cd = cw.interval(aimed);
        }
        if (a.burst_left > 0) a.burst_left -= 1;
        if (!melee and !ctx.infinite_ammo) a.mag[si] -= 1;
        if (a.mag[si] == 0 and !melee) a.burst_left = 0;
        a.muzzle_t = if (melee) 0 else 0.05;

        // spread (deg): first-shot, growing toward the cap over a spray,
        // times the crouch bonus, plus movement / air / landing error
        const first = if (fire_alt and cw.alt_spread > 0) cw.alt_spread else if (aimed) cw.ads_spread else cw.hip_spread;
        const cap = @max(first, if (aimed) cw.ads_max_spread else cw.max_spread);
        const grow = m.clamp(a.spray / @as(f32, @floatFromInt(@max(cw.spray_shots, 1))), 0, 1);
        var err = first + (cap - first) * grow;
        if (a.crouch > 0.5) err *= cw.crouch_mult;
        err += moveError(cw, hspeed, a.crouch > 0.5);
        if (!a.on_ground) err += cw.air_error else if (a.land_t > 0) err += LAND_PENALTY_DEG;
        const spread = wpn.rad(err);

        var prng = shotRng(ctx.idx, cmd.seq);
        const r = prng.random();
        const base = a.aimDir();
        const rt = m.rightFromYaw(a.yaw);
        const up = rt.cross(base).norm();
        const phi = r.float(f32) * std.math.tau;
        const rad = @tan(spread) * @sqrt(r.float(f32));
        const dir = base.add(rt.scale(@cos(phi) * rad)).add(up.scale(@sin(phi) * rad)).norm();
        out.shot = .{ .origin = a.eye(), .dir = dir, .weapon = wid, .alt = fire_alt, .seed = r.int(u64), .spread = spread };

        // recoil: vertical climb for the first shots, then horizontal sway
        if (!melee) {
            const n: u32 = @intFromFloat(@max(0, a.spray));
            const k = wpn.rad(cw.kick) * (0.9 + 0.2 * r.float(f32));
            const climb_cap = wpn.rad(cw.max_climb);
            if (n < cw.climb_shots) {
                a.recoil = @min(a.recoil + k, climb_cap);
            } else {
                a.recoil = @min(a.recoil + k * 0.15, climb_cap);
                const phase = @as(f32, @floatFromInt(n - cw.climb_shots));
                // deterministic left-right pattern, direction picked per spray
                const side: f32 = if ((ctx.idx +% @as(u8, @truncate(cmd.seq >> 6))) & 1 == 0) 1 else -1;
                const target = side * wpn.rad(cw.sway) * @sin(phase * 0.55 + 0.6);
                a.recoil_yaw += (target - a.recoil_yaw) * 0.5;
            }
            a.spray += 1;
        }
        a.since_shot = 0;
    } else if (a.burst_left == 0 and (!cmd.fire or !has_ammo or busy)) {
        // recover toward first-shot accuracy: fully reset after `recovery`
        if (a.since_shot >= cw.recovery) {
            a.recoil = 0;
            a.recoil_yaw = 0;
            a.spray = 0;
        } else if (cw.recovery > 0) {
            const k = @exp(-dt * 4.0 / cw.recovery);
            a.recoil *= k;
            a.recoil_yaw *= k;
            a.spray *= k;
        }
    }
    return out;
}

// ---------------------------------------------------------------------------

pub const Phase = enum(u8) { warmup, buy, action, planted, round_end, match_end };

pub const ChargeState = union(enum) {
    carried: u8,
    dropped: Vec3,
    planted: Vec3,
    gone,
};

pub const Smoke = struct {
    pos: Vec3,
    t: f32,
    pub fn radius(s: Smoke) f32 {
        const age = SMOKE_DURATION - s.t;
        const grow = m.clamp(age / 0.6, 0.2, 1.0);
        const shrink = m.clamp(s.t / 0.8, 0.0, 1.0);
        return SMOKE_RADIUS * @min(grow, shrink);
    }
};

pub const ProjectileKind = enum(u8) { smoke, flash };

pub const Projectile = struct {
    kind: ProjectileKind,
    pos: Vec3,
    vel: Vec3,
    t: f32,
    owner: u8,
};

pub const EventKind = enum(u8) {
    shot,
    impact,
    hit,
    kill,
    footstep,
    reload,
    plant_beep,
    planted,
    defused,
    explosion,
    flash_pop,
    smoke_pop,
    round_start,
    round_end,
    match_end,
    buy,
    deny,
    dash,
    throw,
    charge_pickup,
};

pub const RoundEndReason = enum(u8) { elimination, time, detonated, defused };

pub const Event = struct {
    id: u16 = 0,
    kind: EventKind,
    pos: Vec3 = .zero,
    end: Vec3 = .zero,
    normal: Vec3 = .zero,
    agent: u8 = 0,
    other: u8 = 0,
    weapon: WeaponId = .sting,
    head: bool = false,
    /// kind-specific: site for planted, winner team for round_end, ...
    extra: u8 = 0,
    extra2: u8 = 0,
};

const HistFrame = struct {
    tick: u32 = 0,
    pos: [MAX_AGENTS]Vec3 = @splat(.zero),
    crouch: [MAX_AGENTS]f32 = @splat(0),
    alive: [MAX_AGENTS]bool = @splat(false),
};

pub const EVENT_LOG_LEN = 1024;

pub const Game = struct {
    map: Map,
    agents: [MAX_AGENTS]Agent = @splat(.{}),
    num_agents: usize = 0,
    difficulty: Difficulty = .normal,

    phase: Phase = .buy,
    phase_t: f32 = BUY_TIME,
    tick: u32 = 0,
    time: f32 = 0,
    round: u32 = 1,
    score: [2]u32 = .{ 0, 0 },
    loss_streak: [2]u32 = .{ 0, 0 },
    planted_this_round: bool = false,
    last_winner: u1 = 0,

    charge: ChargeState = .gone,
    beep_t: f32 = 0,
    attack_site: mapmod.Site = .a,
    rotate_to: ?mapmod.Site = null,
    rotate_t: f32 = 0,
    /// the bots' plan for the round, per team (index by Team)
    bot_plan: [2]bots.TeamPlan = .{ .{}, .{} },

    smokes: [16]Smoke = undefined,
    num_smokes: usize = 0,
    projectiles: [16]Projectile = undefined,
    num_projectiles: usize = 0,

    /// Ring of recent events; ids increase monotonically (wrapping u16).
    event_log: [EVENT_LOG_LEN]Event = undefined,
    next_event_id: u16 = 1,

    history: [HISTORY_LEN]HistFrame = @splat(.{}),

    rng: std.Random.DefaultPrng,

    /// Practice rules: humans have max credits and keep their loadout, the
    /// round restarts shortly after a human dies, short end/buy phases, and
    /// a human can skip the buy phase or restart the round at will.
    practice: bool = false,
    /// demo footage: everyone can afford a full buy every round
    rich: bool = false,
    practice_restart_t: f32 = 0,
    /// aim trainer session (trainer.zig), in place of rounds
    trainer: ?trainermod.Trainer = null,

    pub fn init(seed: u64, difficulty: Difficulty) Game {
        var g: Game = .{ .map = Map.init(), .rng = .init(seed), .difficulty = difficulty };
        const names = [_][]const u8{ "Kestrel", "Moth", "Basalt", "Juniper", "Wren", "Vex", "Cinder", "Halcyon", "Rook", "Sable" };
        g.num_agents = MAX_AGENTS;
        for (0..MAX_AGENTS) |i| {
            const a = &g.agents[i];
            a.* = .{};
            a.setName(names[i]);
            a.bot.mmr = bots.difficultyMmr(difficulty);
            a.squad = if (i < TEAM_SIZE) 0 else 1;
            a.team = if (i < TEAM_SIZE) .attack else .defend;
            a.credits = 800;
            // bots show off a few cosmetic skins (half keep the factory look)
            const r = g.random();
            for (&a.skins) |*sk| sk.* = if (r.boolean()) 0 else r.uintLessThan(u8, skinsmod.skins.len);
        }
        g.startRound(true);
        return g;
    }

    pub fn random(g: *Game) std.Random {
        return g.rng.random();
    }

    pub fn emit(g: *Game, e_in: Event) void {
        var e = e_in;
        e.id = g.next_event_id;
        g.event_log[g.next_event_id % EVENT_LOG_LEN] = e;
        g.next_event_id +%= 1;
        if (g.next_event_id == 0) g.next_event_id = 1;
    }

    /// Events with id in (after, next_event_id). Calls `f(ctx, event)`.
    pub fn eventsSince(g: *const Game, after: u16, ctx: anytype, comptime f: anytype) void {
        var id = after +% 1;
        if (id == 0) id = 1;
        var count: usize = 0;
        while (id != g.next_event_id and count < EVENT_LOG_LEN) : (count += 1) {
            if (!f(ctx, &g.event_log[id % EVENT_LOG_LEN])) return;
            id +%= 1;
            if (id == 0) id = 1;
        }
    }

    pub fn teamAlive(g: *const Game, t: Team) u32 {
        var n: u32 = 0;
        for (g.agents[0..g.num_agents]) |a| {
            if (a.alive and a.team == t) n += 1;
        }
        return n;
    }

    pub fn squadOf(g: *const Game, t: Team) u1 {
        for (g.agents[0..g.num_agents]) |a| if (a.team == t) return a.squad;
        return 0;
    }

    // ------------------------------------------------------------------
    // Round flow

    fn startRound(g: *Game, reset_loadout: bool) void {
        g.phase = .buy;
        g.phase_t = if (g.practice) PRACTICE_BUY_TIME else BUY_TIME;
        g.practice_restart_t = 0;
        // practice: humans keep their loadout through deaths and restarts
        const Loadout = struct { primary: ?WeaponId, secondary: WeaponId, armor: f32, smokes: u8, flashes: u8 };
        var keep: [MAX_AGENTS]?Loadout = @splat(null);
        if (g.practice) for (g.agents[0..g.num_agents], 0..) |*a, i| {
            if (a.controller == .human) {
                keep[i] = .{ .primary = a.primary, .secondary = a.secondary, .armor = a.armor, .smokes = a.smokes, .flashes = a.flashes };
                a.alive = true; // avoids the dead-agent loadout reset below
                a.credits = MAX_CREDITS;
            }
        };
        if (g.rich) for (g.agents[0..g.num_agents]) |*a| {
            a.credits = MAX_CREDITS;
        };
        g.num_smokes = 0;
        g.num_projectiles = 0;
        g.planted_this_round = false;
        g.rotate_to = null;
        g.attack_site = if (g.random().boolean()) .a else .b;

        var spawn_cells: [2][256]Cell = undefined;
        var spawn_n: [2]usize = undefined;
        spawn_n[0] = mapmod.cellsOf('a', &spawn_cells[0]);
        spawn_n[1] = mapmod.cellsOf('d', &spawn_cells[1]);
        const r = g.random();
        r.shuffle(Cell, spawn_cells[0][0..spawn_n[0]]);
        r.shuffle(Cell, spawn_cells[1][0..spawn_n[1]]);
        var used: [2]usize = .{ 0, 0 };

        for (g.agents[0..g.num_agents], 0..) |*a, i| {
            if (reset_loadout or !a.alive) {
                a.primary = null;
                a.secondary = .sting;
                a.armor = 0;
                a.smokes = 0;
                a.flashes = 0;
            }
            if (keep[i]) |k| {
                a.primary = k.primary;
                a.secondary = k.secondary;
                a.armor = k.armor;
                a.smokes = k.smokes;
                a.flashes = k.flashes;
            }
            a.alive = true;
            a.hp = 100;
            a.hurt_by = @splat(false);
            a.slot = if (a.primary != null) .primary else .secondary;
            refillAmmo(a);
            a.vel = .zero;
            a.crouch = 0;
            a.fire_cd = 0;
            a.reload_t = 0;
            a.switch_t = 0;
            a.spray = 0;
            a.recoil = 0;
            a.recoil_yaw = 0;
            a.scoped = false;
            a.dash = 1;
            a.dash_t = 0;
            a.blind_t = 0;
            a.use_t = 0;
            a.spotted = .{ 0, 0 };
            a.death_t = 0;
            const ti: usize = @intFromEnum(a.team);
            var cell = spawn_cells[ti][used[ti] % spawn_n[ti]];
            used[ti] += 1;
            while (!mapmod.walkable(cell)) {
                cell = spawn_cells[ti][used[ti] % spawn_n[ti]];
                used[ti] += 1;
            }
            a.pos = mapmod.cellCenter(cell);
            a.yaw = if (a.team == .attack) 0 else std.math.pi;
            a.pitch = 0;
            bots.resetForRound(g, @intCast(i));
        }

        // Prefer a human attacker as the charge carrier.
        var cands: [TEAM_SIZE]u8 = undefined;
        var humans: [TEAM_SIZE]u8 = undefined;
        var n: usize = 0;
        var nh: usize = 0;
        for (g.agents[0..g.num_agents], 0..) |a, i| {
            if (a.team != .attack) continue;
            if (n < cands.len) {
                cands[n] = @intCast(i);
                n += 1;
            }
            if (a.controller == .human and nh < humans.len) {
                humans[nh] = @intCast(i);
                nh += 1;
            }
        }
        const carrier = if (nh > 0) humans[r.uintLessThan(usize, nh)] else cands[r.uintLessThan(usize, n)];
        g.charge = .{ .carried = carrier };
        bots.assignRoles(g);
        g.emit(.{ .kind = .round_start, .extra = @intCast(@min(g.round, 255)), .extra2 = @intFromBool(reset_loadout) });
    }

    fn endRound(g: *Game, winner: Team, reason: RoundEndReason) void {
        if (g.phase == .round_end or g.phase == .match_end) return;
        const ws = g.squadOf(winner);
        const ls: u1 = ~ws;
        g.score[ws] += 1;
        g.loss_streak[ws] = 0;
        g.loss_streak[ls] += 1;
        const loss_bonus: u32 = 1900 + 500 * @as(u32, @min(g.loss_streak[ls] - 1, 2));
        for (g.agents[0..g.num_agents]) |*a| {
            var gain: u32 = if (a.squad == ws) 3000 else loss_bonus;
            if (a.team == .attack and g.planted_this_round) gain += 300;
            a.credits = @min(MAX_CREDITS, a.credits + gain);
        }
        g.last_winner = ws;
        g.phase = .round_end;
        g.phase_t = if (g.practice) PRACTICE_END_TIME else END_TIME;
        g.emit(.{ .kind = .round_end, .extra = @intFromEnum(winner), .extra2 = @intFromEnum(reason) });
    }

    fn nextRound(g: *Game) void {
        if (g.score[0] >= ROUNDS_TO_WIN or g.score[1] >= ROUNDS_TO_WIN) {
            g.phase = .match_end;
            g.phase_t = 15;
            g.emit(.{ .kind = .match_end, .extra = if (g.score[0] >= ROUNDS_TO_WIN) 0 else 1 });
            return;
        }
        var reset = false;
        if (g.round == HALF_ROUNDS) {
            for (g.agents[0..g.num_agents]) |*a| {
                a.team = a.team.other();
                a.credits = 800;
            }
            g.loss_streak = .{ 0, 0 };
            reset = true;
        }
        g.round += 1;
        g.startRound(reset);
    }

    /// Practice: restart the current round immediately (score unchanged).
    pub fn practiceRestart(g: *Game) void {
        g.startRound(false);
    }

    /// Restart the whole match (keeps controllers and names).
    pub fn restartMatch(g: *Game) void {
        g.round = 1;
        g.score = .{ 0, 0 };
        g.loss_streak = .{ 0, 0 };
        for (g.agents[0..g.num_agents], 0..) |*a, i| {
            a.team = if (i < TEAM_SIZE) .attack else .defend;
            a.squad = if (i < TEAM_SIZE) 0 else 1;
            a.credits = 800;
            a.kills = 0;
            a.deaths = 0;
            a.assists = 0;
            a.damage_dealt = 0;
            a.hits = 0;
            a.headshots = 0;
        }
        g.startRound(true);
    }

    // ------------------------------------------------------------------
    // Main update: one fixed tick. `cmds[i]` drives human agents; bots think.

    pub fn update(g: *Game, dt: f32, cmds: *const [MAX_AGENTS]Cmd) void {
        g.tick +%= 1;
        g.time += dt;

        if (g.trainer != null) {
            trainermod.tick(g, dt, cmds);
        } else if (g.practice) {
            for (g.agents[0..g.num_agents], 0..) |a, i| {
                if (a.controller != .human or !cmds[i].restart) continue;
                if (g.phase == .buy) {
                    g.phase_t = 0; // start the action now
                } else if (g.phase != .match_end) {
                    g.practiceRestart();
                    return;
                }
            }
            // a dead human restarts the round shortly instead of spectating
            const live_round = g.phase == .action or g.phase == .planted;
            var human_dead = false;
            for (g.agents[0..g.num_agents]) |a| {
                if (a.controller == .human and !a.alive) human_dead = true;
            }
            if (live_round and human_dead) {
                g.practice_restart_t += dt;
                if (g.practice_restart_t >= PRACTICE_RESPAWN_DELAY) {
                    g.practiceRestart();
                    return;
                }
            }
        }

        if (g.trainer == null) g.phase_t -= dt;
        if (g.trainer == null) switch (g.phase) {
            .warmup => {},
            .buy => if (g.phase_t <= 0) {
                g.phase = .action;
                g.phase_t = ROUND_TIME;
            },
            .action => if (g.phase_t <= 0) g.endRound(.defend, .time),
            .planted => {
                g.beep_t -= dt;
                if (g.beep_t <= 0) {
                    g.beep_t = if (g.phase_t < 5) 0.2 else if (g.phase_t < 15) 0.5 else 1.0;
                    g.emit(.{ .kind = .plant_beep, .pos = g.chargePos() orelse .zero });
                }
                if (g.phase_t <= 0) g.detonate();
            },
            .round_end => if (g.phase_t <= 0) g.nextRound(),
            .match_end => if (g.phase_t <= 0) g.restartMatch(),
        };

        for (0..g.num_agents) |i| {
            const a = &g.agents[i];
            // skins apply for autopilot clients too (their other input is ignored)
            if (a.controller != .human) if (cmds[i].equip) |eq| {
                if (eq[0] < wpn.COUNT and eq[1] < skinsmod.skins.len) a.skins[eq[0]] = eq[1];
            };
            if (!a.alive) {
                a.death_t += dt;
                continue;
            }
            const cmd = if (a.controller == .human)
                cmds[i]
            else if (g.trainer != null)
                trainermod.think(g, @intCast(i), dt)
            else
                bots.think(g, @intCast(i), dt);
            g.simulateAgent(@intCast(i), cmd, dt);
        }

        g.updateProjectiles(dt);
        g.updateSmokes(dt);
        g.updateSpotting(dt);
        g.checkWin();
        g.recordHistory();
    }

    fn checkWin(g: *Game) void {
        if (g.trainer != null) return;
        if (g.phase != .action and g.phase != .planted) return;
        const att = g.teamAlive(.attack);
        const def = g.teamAlive(.defend);
        if (def == 0) {
            g.endRound(.attack, .elimination);
        } else if (att == 0 and g.phase == .action) {
            g.endRound(.defend, .elimination);
        }
    }

    pub fn chargePos(g: *const Game) ?Vec3 {
        return switch (g.charge) {
            .carried => |i| g.agents[i].pos,
            .dropped, .planted => |p| p,
            .gone => null,
        };
    }

    fn detonate(g: *Game) void {
        const p = g.chargePos() orelse return;
        g.emit(.{ .kind = .explosion, .pos = p });
        g.charge = .gone;
        for (g.agents[0..g.num_agents], 0..) |*a, i| {
            if (a.alive and a.pos.dist(p) < EXPLOSION_RADIUS) {
                a.hp = 0;
                g.killAgent(@intCast(i), null, .sting, false);
            }
        }
        g.endRound(.attack, .detonated);
    }

    // ------------------------------------------------------------------
    // Economy

    pub fn buy(g: *Game, idx: u8, item: wpn.ShopItem) bool {
        // the aim trainer: try any gun, any time
        if (g.phase != .buy and g.trainer == null) return false;
        const a = &g.agents[idx];
        const price = wpn.shopPrice(item);
        if (a.credits < price) {
            g.emit(.{ .kind = .deny, .agent = idx });
            return false;
        }
        switch (item) {
            .weapon => |w| {
                const def = wpn.get(w);
                switch (def.slot) {
                    .primary => {
                        if (a.primary == w) return false;
                        a.primary = w;
                        a.slot = .primary;
                    },
                    .secondary => {
                        if (a.secondary == w and w != .sting) return false;
                        a.secondary = w;
                        if (a.primary == null) a.slot = .secondary;
                    },
                    .melee => return false,
                }
                a.mag[@intFromEnum(def.slot)] = def.mag;
                a.reserve[@intFromEnum(def.slot)] = def.reserve;
            },
            .light_armor => {
                if (a.armor >= wpn.LIGHT_ARMOR) return false;
                a.armor = wpn.LIGHT_ARMOR;
            },
            .heavy_armor => {
                if (a.armor >= wpn.HEAVY_ARMOR) return false;
                a.armor = wpn.HEAVY_ARMOR;
            },
            .smoke => {
                if (a.smokes >= wpn.MAX_SMOKES) return false;
                a.smokes += 1;
            },
            .flash => {
                if (a.flashes >= wpn.MAX_FLASHES) return false;
                a.flashes += 1;
            },
        }
        a.credits -= price;
        g.emit(.{ .kind = .buy, .agent = idx });
        return true;
    }

    // ------------------------------------------------------------------
    // Agent simulation (server side)

    fn simulateAgent(g: *Game, idx: u8, cmd: Cmd, dt: f32) void {
        const a = &g.agents[idx];
        if (cmd.equip) |eq| {
            if (eq[0] < wpn.COUNT and eq[1] < skinsmod.skins.len) a.skins[eq[0]] = eq[1];
        }
        if (cmd.buy) |bi| {
            if (bi < wpn.shop.len) _ = g.buy(idx, wpn.shop[bi]);
        }
        const rooted = g.updateUse(idx, cmd, dt);
        const out = stepAgent(&g.map, a, cmd, dt, .{
            .idx = idx,
            .buy_phase = g.phase == .buy,
            .fire_allowed = g.phase != .buy,
            .rooted = rooted,
            // only where it's yours to set: practice and the aim trainer
            .infinite_ammo = cmd.infinite_ammo and a.controller == .human and (g.practice or g.trainer != null),
        });
        if (out.footstep) {
            g.emit(.{ .kind = .footstep, .pos = a.pos, .agent = idx });
            bots.hearNoise(g, idx, a.pos, 20);
        }
        if (out.dashed) g.emit(.{ .kind = .dash, .pos = a.pos, .agent = idx });
        if (out.reload_started) g.emit(.{ .kind = .reload, .pos = a.pos, .agent = idx });
        if (out.shot) |s| {
            const vt: ?f32 = if (a.controller == .human and cmd.view_tick > 0) cmd.view_tick else null;
            g.fireHitscan(idx, s, vt);
        }

        // charge pickup / drop
        if (a.team == .attack) switch (g.charge) {
            .dropped => |p| if (a.pos.dist(p) < 1.3) {
                g.charge = .{ .carried = idx };
                g.emit(.{ .kind = .charge_pickup, .agent = idx });
            },
            .carried => |c| if (c == idx and cmd.drop_charge and g.phase != .planted) {
                g.charge = .{ .dropped = a.pos };
            },
            else => {},
        };

        g.updateAbilities(idx, cmd);
    }

    /// Returns true while the agent is rooted planting or defusing.
    fn updateUse(g: *Game, idx: u8, cmd: Cmd, dt: f32) bool {
        const a = &g.agents[idx];
        if (!cmd.use or !a.on_ground) {
            a.use_t = 0;
            return false;
        }
        switch (g.phase) {
            .action => {
                const carrying = switch (g.charge) {
                    .carried => |c| c == idx,
                    else => false,
                };
                if (carrying and mapmod.siteAt(a.pos) != null) {
                    a.use_t += dt;
                    if (a.use_t >= PLANT_TIME) {
                        a.use_t = 0;
                        g.charge = .{ .planted = a.pos };
                        g.phase = .planted;
                        g.phase_t = CHARGE_TIME;
                        g.planted_this_round = true;
                        g.beep_t = 0;
                        a.credits = @min(MAX_CREDITS, a.credits + 300);
                        g.emit(.{ .kind = .planted, .pos = a.pos, .agent = idx, .extra = @intFromEnum(mapmod.siteAt(a.pos).?) });
                        bots.onPlanted(g);
                    }
                    return true;
                }
            },
            .planted => {
                if (a.team == .defend) {
                    const p = g.chargePos().?;
                    if (a.pos.dist(p) < 1.6) {
                        a.use_t += dt;
                        if (a.use_t >= DEFUSE_TIME) {
                            a.use_t = 0;
                            g.charge = .gone;
                            g.emit(.{ .kind = .defused, .pos = p, .agent = idx });
                            g.endRound(.defend, .defused);
                        }
                        return true;
                    }
                }
            },
            else => {},
        }
        a.use_t = 0;
        return false;
    }

    /// Hitboxes of `v` as seen at (fractional) `view_tick`, for lag compensation.
    fn rewoundAgent(g: *const Game, vi: usize, view_tick: f32) Agent {
        var copy = g.agents[vi];
        const now: f32 = @floatFromInt(g.tick);
        const t = m.clamp(view_tick, now - MAX_REWIND_TICKS, now);
        const t0: u32 = @intFromFloat(@floor(t));
        const frac = t - @floor(t);
        const f0 = &g.history[t0 % HISTORY_LEN];
        const f1 = &g.history[(t0 + 1) % HISTORY_LEN];
        if (f0.tick != t0) return copy;
        if (f1.tick == t0 + 1) {
            copy.pos = f0.pos[vi].lerp(f1.pos[vi], frac);
            copy.crouch = f0.crouch[vi] + (f1.crouch[vi] - f0.crouch[vi]) * frac;
            copy.alive = f0.alive[vi] or f1.alive[vi];
        } else {
            copy.pos = f0.pos[vi];
            copy.crouch = f0.crouch[vi];
            copy.alive = f0.alive[vi];
        }
        // never hit someone who is dead now
        copy.alive = copy.alive and g.agents[vi].alive;
        return copy;
    }

    fn recordHistory(g: *Game) void {
        const f = &g.history[g.tick % HISTORY_LEN];
        f.tick = g.tick;
        for (g.agents[0..g.num_agents], 0..) |a, i| {
            f.pos[i] = a.pos;
            f.crouch[i] = a.crouch;
            f.alive[i] = a.alive;
        }
    }

    fn fireHitscan(g: *Game, idx: u8, shot: Shot, view_tick: ?f32) void {
        const w = wpn.get(shot.weapon);
        const melee = w.category == .melee;
        const n_pellets: u8 = if (melee) 1 else if (shot.alt and w.alt == .pellets) w.alt_pellets else w.pellets;
        var prng = std.Random.DefaultPrng.init(shot.seed);
        const r = prng.random();
        const shooter = &g.agents[idx];
        const rt = m.rightFromYaw(shooter.yaw);
        const up = rt.cross(shot.dir).norm();
        // pellets scatter over the shot's spread cone around the aim point
        const cone = shot.spread;

        // accumulate per-victim damage so shotgun pellets apply as one hit
        var dmg_acc: [MAX_AGENTS]f32 = @splat(0);
        var head_acc: [MAX_AGENTS]bool = @splat(false);
        var hit_pos: [MAX_AGENTS]Vec3 = @splat(.zero);
        var tracer_end = shot.origin.add(shot.dir.scale(150));

        for (0..n_pellets) |pi| {
            var dir = shot.dir;
            if (n_pellets > 1 and pi > 0) {
                const phi = r.float(f32) * std.math.tau;
                const rad = @tan(cone) * @sqrt(r.float(f32));
                dir = dir.add(rt.scale(@cos(phi) * rad)).add(up.scale(@sin(phi) * rad)).norm();
            }
            const max_range: f32 = if (melee) MELEE_RANGE else 150;
            var origin = shot.origin;
            var travelled: f32 = 0;
            var mult: f32 = 1;
            var walls: u8 = 0;
            while (true) {
                const left = max_range - travelled;
                if (left <= 0) break;
                const world = g.map.raycast(origin, dir, left);
                var best_t: f32 = if (world) |h| h.t else left;
                var hit_agent: ?u8 = null;
                var hit_part: u2 = 0; // 0 head, 1 body, 2 leg
                for (0..g.num_agents) |vi| {
                    if (vi == idx or g.agents[vi].team == shooter.team) continue;
                    const v = if (view_tick) |vt| g.rewoundAgent(vi, vt) else g.agents[vi];
                    if (!v.alive) continue;
                    const boxes = [3]Aabb{ v.headBox(), v.bodyBox(), v.legBox() };
                    for (boxes, 0..) |b, part| {
                        if (b.raycast(origin, dir, best_t)) |h| {
                            if (h.t < best_t) {
                                best_t = h.t;
                                hit_agent = @intCast(vi);
                                hit_part = @intCast(part);
                            }
                        }
                    }
                }
                const end = origin.add(dir.scale(best_t));
                if (pi == 0) tracer_end = end;
                if (hit_agent) |vi| {
                    var d = w.damageAt(travelled + best_t, hit_part) * mult;
                    if (melee) {
                        d = if (shot.alt) 75 else 50;
                        // from behind: double
                        const vf = m.dirFromAngles(g.agents[vi].yaw, 0);
                        if (vf.dot(dir) > 0.5) d *= 2;
                    }
                    dmg_acc[vi] += d;
                    head_acc[vi] = head_acc[vi] or hit_part == 0;
                    hit_pos[vi] = end;
                    break;
                }
                const h = world orelse break;
                // try to punch through the wall
                const depth = w.pen.depth();
                if (walls > 0 or depth <= 0) {
                    if (pi == 0) g.emit(.{ .kind = .impact, .pos = end, .normal = h.normal, .agent = idx });
                    break;
                }
                var exit_d: ?f32 = null;
                var t: f32 = 0.04;
                while (t <= depth) : (t += 0.04) {
                    const p = end.add(dir.scale(t));
                    const probe: Aabb = .{ .min = p.sub(.{ .x = 0.005, .y = 0.005, .z = 0.005 }), .max = p.add(.{ .x = 0.005, .y = 0.005, .z = 0.005 }) };
                    if (!g.map.overlapsAny(probe)) {
                        exit_d = t;
                        break;
                    }
                }
                if (pi == 0) g.emit(.{ .kind = .impact, .pos = end, .normal = h.normal, .agent = idx });
                const ed = exit_d orelse break;
                travelled += best_t + ed;
                origin = end.add(dir.scale(ed + 0.01));
                mult *= w.pen.dmgMult();
                walls += 1;
            }
        }

        g.emit(.{ .kind = .shot, .pos = shot.origin, .end = tracer_end, .agent = idx, .weapon = shot.weapon, .extra2 = shooter.skins[@intFromEnum(shot.weapon)] });
        if (!melee) bots.hearNoise(g, idx, shot.origin, 45);
        for (0..g.num_agents) |vi| {
            if (dmg_acc[vi] <= 0) continue;
            g.emit(.{ .kind = .hit, .pos = hit_pos[vi], .agent = idx, .other = @intCast(vi), .head = head_acc[vi] });
            g.damage(@intCast(vi), idx, dmg_acc[vi], shot.weapon, head_acc[vi]);
        }
    }

    pub fn damage(g: *Game, victim: u8, attacker: u8, amount: f32, wid: WeaponId, head: bool) void {
        const v = &g.agents[victim];
        if (!v.alive) return;
        // warmup (waiting for a ranked match to fill): nobody gets hurt
        if (g.phase == .warmup) return;
        const absorbed = @min(v.armor, amount * wpn.ARMOR_ABSORB);
        const before = v.hp + v.armor;
        v.armor -= absorbed;
        v.hp -= amount - absorbed;
        const at = &g.agents[attacker];
        if (attacker != victim and at.team != v.team) {
            at.damage_dealt += @intFromFloat(@max(0, before - @max(v.hp, 0) - v.armor));
            at.hits += 1;
            if (head) at.headshots += 1;
            v.hurt_by[attacker] = true;
        }
        v.tag_t = TAG_TIME;
        v.tag_mult = TAG_SPEED_MULT;
        bots.onDamaged(g, victim, attacker);
        if (v.hp <= 0) g.killAgent(victim, attacker, wid, head);
    }

    fn killAgent(g: *Game, victim: u8, killer: ?u8, wid: WeaponId, head: bool) void {
        const v = &g.agents[victim];
        if (!v.alive) return;
        v.alive = false;
        v.hp = 0;
        v.deaths += 1;
        v.death_t = 0;
        v.use_t = 0;
        switch (g.charge) {
            .carried => |c| if (c == victim) {
                g.charge = .{ .dropped = v.pos };
            },
            else => {},
        }
        if (killer) |k| {
            const ka = &g.agents[k];
            bots.onKill(g, victim, k);
            if (ka.team != v.team) {
                ka.kills += 1;
                ka.credits = @min(MAX_CREDITS, ka.credits + 200);
                for (g.agents[0..g.num_agents], 0..) |*o, oi| {
                    if (oi != k and v.hurt_by[oi] and o.team == ka.team) o.assists += 1;
                }
            }
        }
        g.emit(.{
            .kind = .kill,
            .pos = v.pos,
            .agent = killer orelse victim,
            .other = victim,
            .head = head,
            .weapon = wid,
            .extra = @intFromBool(killer == null),
            .extra2 = if (killer) |k| g.agents[k].skins[@intFromEnum(wid)] else 0,
        });
    }

    // ------------------------------------------------------------------
    // Abilities

    fn updateAbilities(g: *Game, idx: u8, cmd: Cmd) void {
        const a = &g.agents[idx];
        if (g.phase == .buy or g.phase == .round_end) return;
        if (cmd.smoke and a.smokes > 0) {
            a.smokes -= 1;
            g.throwProjectile(idx, .smoke, 17);
        }
        if (cmd.flash and a.flashes > 0) {
            a.flashes -= 1;
            g.throwProjectile(idx, .flash, 15);
        }
    }

    pub fn throwProjectile(g: *Game, idx: u8, kind: ProjectileKind, speed: f32) void {
        if (g.num_projectiles >= g.projectiles.len) return;
        const a = &g.agents[idx];
        const d = m.dirFromAngles(a.yaw, a.pitch);
        g.projectiles[g.num_projectiles] = .{
            .kind = kind,
            .pos = a.eye().add(d.scale(0.4)),
            .vel = d.scale(speed).add(.{ .y = 2.5 }).add(.{ .x = a.vel.x * 0.5, .z = a.vel.z * 0.5 }),
            .t = 0,
            .owner = idx,
        };
        g.num_projectiles += 1;
        g.emit(.{ .kind = .throw, .pos = a.pos, .agent = idx });
    }

    fn updateProjectiles(g: *Game, dt: f32) void {
        var i: usize = 0;
        while (i < g.num_projectiles) {
            const p = &g.projectiles[i];
            p.t += dt;
            p.vel.y -= GRAVITY * 0.8 * dt;
            const step = p.vel.scale(dt);
            const l = step.len();
            var settled = false;
            if (l > 1e-5) {
                const d = step.scale(1.0 / l);
                if (g.map.raycast(p.pos, d, l + 0.05)) |h| {
                    p.pos = p.pos.add(d.scale(@max(h.t - 0.05, 0))).add(h.normal.scale(0.05));
                    const vn = h.normal.scale(p.vel.dot(h.normal));
                    p.vel = p.vel.sub(vn.scale(2)).scale(0.4);
                    if (h.normal.y > 0.7 and p.vel.len() < 2.5) settled = true;
                } else p.pos = p.pos.add(step);
            }
            const pop = switch (p.kind) {
                .flash => p.t >= 0.55,
                .smoke => settled or p.t >= 2.2,
            };
            if (pop) {
                switch (p.kind) {
                    .flash => g.popFlash(p.pos),
                    .smoke => g.popSmoke(p.pos),
                }
                g.projectiles[i] = g.projectiles[g.num_projectiles - 1];
                g.num_projectiles -= 1;
                continue;
            }
            i += 1;
        }
    }

    fn popSmoke(g: *Game, p: Vec3) void {
        if (g.num_smokes >= g.smokes.len) return;
        g.smokes[g.num_smokes] = .{ .pos = .{ .x = p.x, .y = @max(p.y, 0) + 1.2, .z = p.z }, .t = SMOKE_DURATION };
        g.num_smokes += 1;
        g.emit(.{ .kind = .smoke_pop, .pos = p });
    }

    fn popFlash(g: *Game, p: Vec3) void {
        g.emit(.{ .kind = .flash_pop, .pos = p });
        for (g.agents[0..g.num_agents]) |*a| {
            if (!a.alive) continue;
            const e = a.eye();
            const to = p.sub(e);
            const dist = to.len();
            if (dist > 35) continue;
            if (g.map.segmentBlocked(e, p) or g.smokeBlocks(e, p)) continue;
            const facing = m.dirFromAngles(a.yaw, a.pitch).dot(to.scale(1.0 / @max(dist, 0.01)));
            const blind: f32 = if (facing > 0.55) 2.25 else if (facing > 0.0) 0.7 else 0;
            a.blind_t = @max(a.blind_t, blind);
        }
    }

    fn updateSmokes(g: *Game, dt: f32) void {
        var i: usize = 0;
        while (i < g.num_smokes) {
            g.smokes[i].t -= dt;
            if (g.smokes[i].t <= 0) {
                g.smokes[i] = g.smokes[g.num_smokes - 1];
                g.num_smokes -= 1;
                continue;
            }
            i += 1;
        }
    }

    pub fn smokeBlocks(g: *const Game, a: Vec3, b: Vec3) bool {
        for (g.smokes[0..g.num_smokes]) |s| {
            if (m.segmentHitsSphere(a, b, s.pos, s.radius())) return true;
        }
        return false;
    }

    // ------------------------------------------------------------------
    // Visibility

    /// Can `viewer` currently see `target`? Considers FOV, walls, smokes, blindness.
    pub fn canSee(g: *const Game, viewer: u8, target: u8, use_fov: bool) bool {
        const v = &g.agents[viewer];
        const t = &g.agents[target];
        if (!v.alive or !t.alive) return false;
        if (v.blind_t > 0.3) return false;
        const e = v.eye();
        const points = [_]Vec3{ t.headBox().center(), t.bodyBox().center(), t.legBox().center() };
        for (points) |p| {
            const to = p.sub(e);
            const d = to.len();
            if (d > 80) continue;
            if (use_fov) {
                const f = m.dirFromAngles(v.yaw, v.pitch);
                if (f.dot(to.scale(1.0 / d)) < 0.5) continue;
            }
            if (g.map.segmentBlocked(e, p)) continue;
            if (g.smokeBlocks(e, p)) continue;
            return true;
        }
        return false;
    }

    fn updateSpotting(g: *Game, dt: f32) void {
        // Every 8 ticks: which agents are visible to each team (minimap reveal).
        for (g.agents[0..g.num_agents]) |*a| {
            a.spotted[0] = @max(0, a.spotted[0] - dt);
            a.spotted[1] = @max(0, a.spotted[1] - dt);
        }
        if (g.tick % 8 != 0) return;
        for (0..g.num_agents) |ti| {
            const t = &g.agents[ti];
            if (!t.alive) continue;
            const vt = t.team.other();
            for (0..g.num_agents) |vi| {
                const v = &g.agents[vi];
                if (!v.alive or v.team != vt) continue;
                if (g.canSee(@intCast(vi), @intCast(ti), true)) {
                    t.spotted[@intFromEnum(vt)] = 0.5;
                    break;
                }
            }
        }
    }
};

pub fn refillAmmo(a: *Agent) void {
    if (a.primary) |p| {
        const w = wpn.get(p);
        a.mag[0] = w.mag;
        a.reserve[0] = w.reserve;
    }
    const s = wpn.get(a.secondary);
    a.mag[1] = s.mag;
    a.reserve[1] = s.reserve;
    a.mag[2] = 1;
}

pub fn insideSpawn(pos: Vec3, team: Team) bool {
    const ch = team.spawnChar();
    const corners = [_]Vec3{
        pos.add(.{ .x = -HALF_W, .z = -HALF_W }), pos.add(.{ .x = HALF_W, .z = -HALF_W }),
        pos.add(.{ .x = -HALF_W, .z = HALF_W }),  pos.add(.{ .x = HALF_W, .z = HALF_W }),
    };
    for (corners) |c| {
        const cc = mapmod.charAt(mapmod.cellAt(c));
        if (cc != ch and cc != 'c' and cc != 'C') return false;
    }
    return true;
}

test "bots play a full match" {
    var g = Game.init(42, .hard);
    const cmds: [MAX_AGENTS]Cmd = @splat(.{});
    var ticks: u32 = 0;
    var ended = false;
    var last_id: u16 = 0;
    while (ticks < TICK_RATE * 60 * 25 and !ended) : (ticks += 1) {
        g.update(TICK_DT, &cmds);
        const Ctx = struct { ended: *bool, last: *u16 };
        g.eventsSince(last_id, Ctx{ .ended = &ended, .last = &last_id }, struct {
            fn f(c: Ctx, e: *const Event) bool {
                if (e.kind == .match_end) c.ended.* = true;
                c.last.* = e.id;
                return true;
            }
        }.f);
    }
    try std.testing.expect(ended);
    try std.testing.expect(g.score[0] == ROUNDS_TO_WIN or g.score[1] == ROUNDS_TO_WIN);
}

test "stepAgent is deterministic" {
    const map = Map.init();
    var a: Agent = .{ .alive = true, .pos = mapmod.cellCenter(.{ .c = 20, .r = 32 }) };
    var b = a;
    var cmd: Cmd = .{ .forward = 1, .yaw = 0.3, .fire = true };
    a.mag = .{ 10, 12, 1 };
    b.mag = .{ 10, 12, 1 };
    for (0..200) |i| {
        cmd.seq = @intCast(i);
        cmd.jump = i % 50 == 0;
        const oa = stepAgent(&map, &a, cmd, TICK_DT, .{ .idx = 3, .buy_phase = false, .fire_allowed = true, .rooted = false });
        const ob = stepAgent(&map, &b, cmd, TICK_DT, .{ .idx = 3, .buy_phase = false, .fire_allowed = true, .rooted = false });
        try std.testing.expectEqual(oa.shot != null, ob.shot != null);
    }
    try std.testing.expectEqual(a.pos, b.pos);
}

test "practice: death restarts the round, loadout kept, restart cmd" {
    var g = Game.init(7, .normal);
    g.practice = true;
    g.agents[0].controller = .human;
    g.restartMatch();
    try std.testing.expectEqual(MAX_CREDITS, g.agents[0].credits);
    var cmds: [MAX_AGENTS]Cmd = @splat(.{});

    // restart during buy skips straight to action
    cmds[0].restart = true;
    g.update(TICK_DT, &cmds);
    cmds[0].restart = false;
    g.update(TICK_DT, &cmds);
    try std.testing.expectEqual(Phase.action, g.phase);

    // die with a bought rifle: comes back quickly with it, round number unchanged
    g.agents[0].primary = .halberd;
    const round = g.round;
    g.killAgent(0, 5, .halberd, false);
    var t: u32 = 0;
    while (!g.agents[0].alive and t < TICK_RATE * 3) : (t += 1) g.update(TICK_DT, &cmds);
    try std.testing.expect(g.agents[0].alive);
    try std.testing.expect(t < TICK_RATE * 2);
    try std.testing.expectEqual(round, g.round);
    try std.testing.expectEqual(@as(?wpn.WeaponId, .halberd), g.agents[0].primary);
}

fn testAgent(w: WeaponId) Agent {
    var a: Agent = .{ .alive = true, .on_ground = true };
    a.primary = w;
    a.slot = .primary;
    refillAmmo(&a);
    a.pos = mapmod.cellCenter(mapmod.cellAt(.{ .x = 0, .z = 0 }));
    return a;
}

/// Ticks to reach a stop (or the accuracy deadzone) from full rifle run speed.
fn ticksToSlow(counter: bool, threshold: f32) u32 {
    const map = Map.init();
    var a = testAgent(.halberd);
    // find an open spot: walk along x on an empty floor
    a.pos = .{ .x = 0, .y = 0, .z = 0 };
    a.vel = .{ .x = wpn.get(.halberd).run_speed };
    var ticks: u32 = 0;
    // signed: a counter-strafe crosses zero and starts moving the other way
    while (a.vel.x > threshold and ticks < 200) : (ticks += 1) {
        // yaw 0: "right" is +x, the direction of travel; counter-strafe
        // presses the opposite (left) key
        const cmd: Cmd = .{ .seq = ticks, .yaw = 0, .forward = 0, .right = if (counter) -1 else 0 };
        _ = stepAgent(&map, &a, cmd, TICK_DT, .{ .idx = 0, .buy_phase = false, .fire_allowed = true, .rooted = false });
        a.pos = .zero; // ignore collisions
        a.on_ground = true;
        a.vel.y = 0;
    }
    return ticks;
}

test "movement: stop times match the measured values" {
    const w = wpn.get(.halberd);
    // releasing the key: full stop ~0.17 s
    const release = @as(f32, @floatFromInt(ticksToSlow(false, 0.001))) * TICK_DT;
    try std.testing.expect(release > 0.15 and release < 0.19);
    // counter-strafe: full stop ~0.16 s
    const counter = @as(f32, @floatFromInt(ticksToSlow(true, 0.001))) * TICK_DT;
    try std.testing.expect(counter > 0.14 and counter < 0.18);
    // inside the accuracy deadzone (27.5% of max) after ~0.11 s
    const dz = @as(f32, @floatFromInt(ticksToSlow(true, w.deadzone * w.run_speed))) * TICK_DT;
    try std.testing.expect(dz > 0.08 and dz < 0.13);
}

test "weapons: falloff, speeds, move error" {
    try std.testing.expectApproxEqAbs(@as(f32, 5.4), wpn.get(.halberd).run_speed, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 5.7375), wpn.get(.vesper).run_speed, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 6.75), wpn.get(.blade).run_speed, 0.001);
    // standing inside the deadzone: no movement error
    try std.testing.expectEqual(@as(f32, 0), moveError(wpn.get(.halberd), 1.4, false));
    // full run with a rifle: full run error
    try std.testing.expectApproxEqAbs(@as(f32, 6), moveError(wpn.get(.halberd), 5.4, false), 0.001);
    try std.testing.expectEqual(@as(f32, 33.15), wpn.get(.mistral).damageAt(10, 2));
}

test "weapons: aimed burst fires exactly 3 rounds per click" {
    const map = Map.init();
    var a = testAgent(.mason);
    var shots: u32 = 0;
    var t: u32 = 0;
    while (t < TICK_RATE / 3) : (t += 1) {
        const cmd: Cmd = .{ .seq = t, .fire = t == 0, .scope = true };
        const out = stepAgent(&map, &a, cmd, TICK_DT, .{ .idx = 0, .buy_phase = false, .fire_allowed = true, .rooted = false });
        if (out.shot != null) shots += 1;
        a.pos = .zero;
        a.on_ground = true;
    }
    try std.testing.expectEqual(@as(u32, 3), shots);
}

test "weapons: heavy MG fire rate ramps up" {
    const map = Map.init();
    var a = testAgent(.torrent);
    var first_half: u32 = 0;
    var later: u32 = 0;
    var t: u32 = 0;
    while (t < TICK_RATE * 2) : (t += 1) {
        const out = stepAgent(&map, &a, .{ .seq = t, .fire = true }, TICK_DT, .{ .idx = 0, .buy_phase = false, .fire_allowed = true, .rooted = false });
        a.pos = .zero;
        a.on_ground = true;
        if (out.shot != null) {
            if (t < TICK_RATE / 2) first_half += 1 else if (t >= TICK_RATE * 3 / 2) later += 1;
        }
    }
    // 0.5 s at ~12-13.8 rps vs 0.5 s at 15.6 rps
    try std.testing.expect(first_half >= 5 and first_half <= 7);
    try std.testing.expect(later >= 7 and later <= 8);
}

test "practice: unlimited ammo keeps the magazine full; online it's ignored" {
    for ([_]bool{ true, false }) |practice| {
        const g = try std.testing.allocator.create(Game);
        defer std.testing.allocator.destroy(g);
        g.* = Game.init(3, .normal);
        g.practice = practice;
        g.agents[0].controller = .human;
        g.phase = .action;
        g.phase_t = ROUND_TIME;
        const a = &g.agents[0];
        const si = a.slotIndex();
        const full = a.mag[si];
        var cmds: [MAX_AGENTS]Cmd = @splat(.{});
        for (0..TICK_RATE * 2) |t| {
            cmds[0] = .{ .seq = @intCast(t + 1), .fire = t % 2 == 0, .infinite_ammo = true, .yaw = a.yaw, .pitch = 0.6 };
            g.update(TICK_DT, &cmds);
            if (!a.alive) break;
        }
        if (practice) {
            try std.testing.expectEqual(full, a.mag[si]);
            try std.testing.expectEqual(@as(f32, 0), a.reload_t);
        } else try std.testing.expect(a.mag[si] < full or a.reload_t > 0);
    }
}
