//! Bot AI. Bots produce the same `Cmd` a human produces, so they obey
//! exactly the same movement, accuracy, economy and ability rules.
//!
//! Each bot has a skill (`mmr`, on the same scale as players' rank) that
//! sets how fast it reacts, how well it aims and controls recoil, and how
//! often it uses utility. Each team plans its rounds together:
//!
//! - economy: pistol, eco, force or full buys, decided as a team
//! - attack: execute a site (gather out of sight, smoke the defenders'
//!   side, flash in, go together), rush, split through mid, or a slow
//!   default that takes information first and commits late
//! - defense: 2-1-2, or a stack on one site; anchors hold covered spots,
//!   rotators move when a site is hit; after a plant, a grouped retake
//!   with a flash, or a save when the defuse can't make it
//! - fights: reaction time, flick and correction, recoil control, bursts,
//!   strafing between bursts, trading a teammate's killer, looking away
//!   from flashes
const std = @import("std");
const m = @import("math.zig");
const mapmod = @import("map.zig");
const wpn = @import("weapons.zig");
const game = @import("game.zig");

const Vec3 = m.Vec3;
const Cell = mapmod.Cell;
const Site = mapmod.Site;
const Game = game.Game;
const Cmd = game.Cmd;
const Team = game.Team;

// ---------------------------------------------------------------------------
// Map knowledge (the one map's routes, in grid cells)

fn cc(c: i32, r: i32) Cell {
    return .{ .c = c, .r = r };
}

const SitePoints = struct {
    /// the site's mouth on the attackers' side
    entrance: Cell,
    /// out of sight of the site: where attackers gather through main
    stage_main: Cell,
    /// ... and through the link from mid
    stage_link: Cell,
    /// where defenders come from (attackers smoke and watch these)
    defender_side: [2]Cell,
    /// a flash thrown from the entrance pops over the site
    flash: Cell,
    /// defenders gather here before a retake
    retake: Cell,
};

fn points(s: Site) SitePoints {
    return switch (s) {
        .a => .{
            .entrance = cc(5, 12),
            .stage_main = cc(5, 20),
            .stage_link = cc(13, 15),
            .defender_side = .{ cc(13, 3), cc(9, 5) },
            .flash = cc(6, 8),
            .retake = cc(13, 3),
        },
        .b => .{
            .entrance = cc(34, 12),
            .stage_main = cc(35, 23),
            .stage_link = cc(27, 19),
            .defender_side = .{ cc(26, 3), cc(31, 6) },
            .flash = cc(33, 8),
            .retake = cc(26, 3),
        },
    };
}

/// Mid: where a defender watches from, and where attackers take control.
const MID_HOLD = cc(19, 9);
const MID_WATCH = cc(20, 22);
const MID_PUSH = cc(19, 17);
const A_MAIN_INFO = cc(5, 23);
const B_MAIN_INFO = cc(35, 25);
const MID_INFO = cc(20, 23);

fn siteChar(s: Site) u8 {
    return if (s == .a) 'A' else 'B';
}

fn other(s: Site) Site {
    return if (s == .a) .b else .a;
}

fn center(c: Cell) Vec3 {
    return mapmod.cellCenter(c);
}

fn eyeAt(c: Cell) Vec3 {
    return center(c).add(.{ .y = 1.55 });
}

// ---------------------------------------------------------------------------
// Skill

pub const Skill = struct {
    react_min: f32,
    react_max: f32,
    turn_rate: f32,
    /// initial aim error (rad), and how fast it's corrected
    aim_err: f32,
    settle: f32,
    head_chance: f32,
    recoil_comp: f32,
    burst: f32,
    /// moves between bursts instead of standing still
    strafes: bool,
    /// chance to use a grenade when the plan calls for one
    utility: f32,
    /// chance to turn away from a flash it sees coming
    flash_dodge: f32,
    /// how far from head height its crosshair rests (rad, downwards)
    resting_drop: f32,
};

/// Skill on the rank scale: ~500 (new) to ~1900 (top).
pub fn skillOf(mmr: f32) Skill {
    const t = m.clamp((mmr - 500) / 1400, 0, 1);
    return .{
        .react_min = lerp(0.48, 0.16, t),
        .react_max = lerp(0.8, 0.27, t),
        .turn_rate = lerp(3.2, 11, t),
        .aim_err = lerp(0.085, 0.014, t),
        .settle = lerp(1.0, 3.2, t),
        .head_chance = lerp(0.06, 0.45, t),
        .recoil_comp = lerp(0.15, 0.9, t),
        .burst = lerp(2.5, 7, t),
        .strafes = t > 0.35,
        .utility = lerp(0.35, 0.95, t),
        .flash_dodge = lerp(0.1, 0.8, t),
        .resting_drop = lerp(0.14, 0.0, t),
    };
}

/// What each practice difficulty means as a skill.
pub fn difficultyMmr(d: game.Difficulty) f32 {
    return switch (d) {
        .easy => 650,
        .normal => 1000,
        .hard => 1450,
    };
}

fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

// ---------------------------------------------------------------------------
// State

pub const Role = enum { site_a, site_b, mid, attacker };

pub const Strat = enum { execute, rush, split, default };
pub const BuyKind = enum { pistol, eco, force, full };

/// One team's plan for the round.
pub const TeamPlan = struct {
    strat: Strat = .execute,
    buy: BuyKind = .full,
    /// attack: where; defense: the site that's been hit (rotations)
    site: Site = .a,
    /// attack: the site is committed (a default picks it late)
    committed: bool = true,
    /// attack: everyone goes now
    go: bool = false,
    go_t: f32 = 0,
    /// defense: after a plant, the retake has started
    retake_go: bool = false,
    /// defense: too late to defuse, save instead
    saving: bool = false,
    /// attack: enemies seen near each site (to pick one late)
    seen: [2]u8 = .{ 0, 0 },
};

pub const Bot = struct {
    /// skill, on the rank scale (kept across rounds)
    mmr: f32 = 1000,
    /// the team's sniper, when it can afford one
    awper: bool = false,

    role: Role = .attacker,
    /// attack: goes through the link from mid instead of main
    via_link: bool = false,
    /// attack: lurks the other way (default)
    lurk: bool = false,
    path: [192]Cell = undefined,
    path_len: usize = 0,
    path_i: usize = 0,
    goal: Cell = .{ .c = -1, .r = -1 },
    hold: Cell = .{ .c = 0, .r = 0 },
    stage: Cell = .{ .c = 0, .r = 0 },
    watch: Vec3 = .zero,
    plant: Cell = .{ .c = 0, .r = 0 },
    depart_t: f32 = 0,
    /// attack: seconds in spawn before moving out (not on a rush)
    setup_t: f32 = 0,
    rotated: bool = false,
    will_rotate: bool = false,
    anchor: bool = false,

    /// a grenade to throw, and where
    smoke_at: ?Cell = null,
    flash_at: ?Cell = null,
    throw_pitch: ?f32 = null,
    throw_yaw: f32 = 0,
    throw_t: f32 = 0,
    throwing: enum { none, smoke, flash } = .none,
    /// no trajectory from here: try again after this time
    throw_retry_t: f32 = 0,
    /// turning away from a flash until this time
    look_away_t: f32 = -100,
    look_away_dir: f32 = 0,
    dodge_checked: u8 = 0,

    target: ?u8 = null,
    react_t: f32 = 0,
    engage_t: f32 = 0,
    err_yaw: f32 = 0,
    err_pitch: f32 = 0,
    aim_head: bool = false,
    last_seen: Vec3 = .zero,
    last_seen_t: f32 = -100,
    scan_t: f32 = 0,
    burst_pause: f32 = 0,
    crouch_spray: bool = false,
    strafe_dir: f32 = 1,
    strafe_t: f32 = 0,

    noise_pos: Vec3 = .zero,
    noise_t: f32 = 0,
    /// going for a teammate's killer
    trade_pos: Vec3 = .zero,
    trade_t: f32 = 0,

    stuck_t: f32 = 0,
    stuck_pos: Vec3 = .zero,
    bought: bool = false,
    look_phase: f32 = 0,
};

fn plan(g: *Game, t: Team) *TeamPlan {
    return &g.bot_plan[@intFromEnum(t)];
}

pub fn setSkill(g: *Game, i: u8, mmr: f32) void {
    g.agents[i].bot.mmr = m.clamp(mmr, 300, 2400);
}

pub fn resetForRound(g: *Game, i: u8) void {
    const a = &g.agents[i];
    const keep = a.bot;
    a.bot = .{ .mmr = keep.mmr, .awper = keep.awper, .role = keep.role, .look_phase = g.random().float(f32) * 6.28 };
}

fn randomCellOf(g: *Game, ch: u8) Cell {
    var cells: [256]Cell = undefined;
    const n = mapmod.cellsOf(ch, &cells);
    var tries: usize = 0;
    while (tries < 64) : (tries += 1) {
        const c = cells[g.random().uintLessThan(usize, n)];
        if (mapmod.walkable(c)) return c;
    }
    return cells[0];
}

/// A spot on a site to hold: sees the entrance, with cover nearby, not
/// right in the doorway.
fn holdSpot(g: *Game, s: Site, watch: Vec3) Cell {
    var best = randomCellOf(g, siteChar(s));
    var best_score: f32 = -1e9;
    for (0..24) |_| {
        const c = randomCellOf(g, siteChar(s));
        var score: f32 = g.random().float(f32) * 2;
        const e = eyeAt(c);
        if (g.map.segmentBlocked(e, watch)) score -= 20;
        const d = e.dist(watch);
        score -= @abs(d - 13) * 0.3;
        // cover: a crate or wall next to it
        var cover: f32 = 0;
        for ([_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |dd| {
            const ch = mapmod.charAt(cc(c.c + dd[0], c.r + dd[1]));
            if (ch == 'c' or ch == 'C') cover += 2 else if (ch == '#') cover += 1;
        }
        score += @min(cover, 3);
        if (score > best_score) {
            best_score = score;
            best = c;
        }
    }
    return best;
}

/// A cell near `around` that sees `look` (post-plant: watch the charge).
fn spotSeeing(g: *Game, around: Cell, look: Vec3, radius: i32) Cell {
    var best = around;
    var best_d: f32 = 1e9;
    for (0..30) |_| {
        const c = cc(
            around.c + @as(i32, @intCast(g.random().uintLessThan(u32, @intCast(radius * 2 + 1)))) - radius,
            around.r + @as(i32, @intCast(g.random().uintLessThan(u32, @intCast(radius * 2 + 1)))) - radius,
        );
        if (!mapmod.walkable(c)) continue;
        if (g.map.segmentBlocked(eyeAt(c), look)) continue;
        const d = center(c).dist(look) + g.random().float(f32) * 4;
        // not on top of it: a few metres off, behind something ideally
        const score = @abs(d - 9);
        if (score < best_d) {
            best_d = score;
            best = c;
        }
    }
    return best;
}

// ---------------------------------------------------------------------------
// Round planning

/// Called at the start of every round, after spawns and the charge.
pub fn assignRoles(g: *Game) void {
    planEconomy(g, .attack);
    planEconomy(g, .defend);
    planDefense(g);
    planAttack(g);
}

fn teamCredits(g: *Game, t: Team) f32 {
    var sum: f32 = 0;
    var n: f32 = 0;
    for (g.agents[0..g.num_agents]) |a| {
        if (a.team != t) continue;
        // a gun kept from last round counts as money
        var worth: f32 = @floatFromInt(a.credits);
        if (a.primary) |p| worth += @floatFromInt(wpn.get(p).price);
        sum += worth;
        n += 1;
    }
    return sum / @max(n, 1);
}

fn planEconomy(g: *Game, t: Team) void {
    const p = plan(g, t);
    const sq = g.squadOf(t);
    const avg = teamCredits(g, t);
    const pistol = g.round == 1 or g.round == game.HALF_ROUNDS + 1;
    const their_point = g.score[~sq] + 1 >= game.ROUNDS_TO_WIN;
    p.buy = if (g.rich or g.practice)
        .full
    else if (pistol)
        .pistol
    else if (avg >= 3900)
        .full
    else if (their_point or (avg >= 2400 and g.loss_streak[sq] == 0))
        .force
    else if (avg >= 2900 and g.random().float(f32) < 0.35)
        .force
    else
        .eco;
    // the team's sniper: the best-skilled bot, sometimes
    var best: ?u8 = null;
    for (g.agents[0..g.num_agents], 0..) |*a, i| {
        if (a.team != t) continue;
        a.bot.awper = false;
        if (best == null or a.bot.mmr > g.agents[best.?].bot.mmr) best = @intCast(i);
    }
    if (best) |b| g.agents[b].bot.awper = g.random().float(f32) < 0.5;
}

fn planDefense(g: *Game) void {
    const r = g.random();
    var defenders: [game.TEAM_SIZE]u8 = undefined;
    var nd: usize = 0;
    for (g.agents[0..g.num_agents], 0..) |a, i| {
        if (a.team == .defend and nd < defenders.len) {
            defenders[nd] = @intCast(i);
            nd += 1;
        }
    }
    r.shuffle(u8, defenders[0..nd]);
    // setups: 2-1-2 most of the time, sometimes a stack
    const roll = r.float(f32);
    const roles: [5]Role = if (roll < 0.6)
        .{ .site_a, .site_b, .mid, .site_a, .site_b }
    else if (roll < 0.8)
        .{ .site_a, .site_b, .mid, .site_a, .site_a }
    else
        .{ .site_a, .site_b, .mid, .site_b, .site_b };
    const p = plan(g, .defend);
    p.* = .{ .buy = p.buy, .site = .a, .committed = false };
    var anchored: [2]bool = .{ false, false };
    for (defenders[0..nd], 0..) |di, k| {
        const b = &g.agents[di].bot;
        b.role = roles[k % roles.len];
        switch (b.role) {
            .site_a, .site_b => {
                const s: Site = if (b.role == .site_a) .a else .b;
                b.watch = eyeAt(points(s).entrance);
                b.hold = holdSpot(g, s, b.watch);
                // one anchor per site stays when the other site is hit
                b.anchor = !anchored[@intFromEnum(s)];
                anchored[@intFromEnum(s)] = true;
                b.will_rotate = !b.anchor and r.float(f32) < 0.85;
                if (r.float(f32) < 0.5) b.smoke_at = points(s).entrance;
            },
            else => {
                b.hold = cc(MID_HOLD.c + @as(i32, @intCast(r.uintLessThan(u32, 3))) - 1, MID_HOLD.r);
                b.watch = eyeAt(MID_WATCH);
                b.will_rotate = true;
                // sometimes takes mid early for information, then falls back
                if (r.float(f32) < 0.2) b.stage = MID_PUSH else b.stage = b.hold;
            },
        }
        b.flash_at = null;
    }
}

fn planAttack(g: *Game) void {
    const r = g.random();
    const p = plan(g, .attack);
    const buy = p.buy;
    p.* = .{ .buy = buy, .site = g.attack_site };
    const roll = r.float(f32);
    p.strat = if (buy == .eco and roll < 0.5)
        .rush
    else if (roll < 0.4)
        .execute
    else if (roll < 0.55)
        .rush
    else if (roll < 0.75)
        .split
    else
        .default;
    p.committed = p.strat != .default;
    p.go = p.strat == .rush;
    var attackers: [game.TEAM_SIZE]u8 = undefined;
    var na: usize = 0;
    for (g.agents[0..g.num_agents], 0..) |a, i| {
        if (a.team == .attack and na < attackers.len) {
            attackers[na] = @intCast(i);
            na += 1;
        }
    }
    r.shuffle(u8, attackers[0..na]);
    for (attackers[0..na], 0..) |ai, k| {
        const b = &g.agents[ai].bot;
        b.role = .attacker;
        b.via_link = switch (p.strat) {
            .split => k % 2 == 1,
            .execute => k == 4,
            else => false,
        };
        b.lurk = p.strat == .default and k == 4;
        // utility: two smoke the defenders' side, one flashes the entry
        b.smoke_at = null;
        b.flash_at = null;
        if (k < 2) b.smoke_at = points(p.site).defender_side[k];
        if (k == 2) b.flash_at = points(p.site).flash;
        b.depart_t = r.float(f32) * 1.2;
        b.setup_t = if (p.strat == .rush) 0 else 1.5 + r.float(f32) * 4;
        assignAttackSpots(g, ai, p.site);
        if (p.strat == .default) {
            // spread out for information first
            b.stage = switch (k) {
                0 => A_MAIN_INFO,
                1 => B_MAIN_INFO,
                2, 3 => MID_INFO,
                else => if (g.attack_site == .a) B_MAIN_INFO else A_MAIN_INFO,
            };
        }
    }
}

fn assignAttackSpots(g: *Game, ai: u8, s: Site) void {
    const b = &g.agents[ai].bot;
    const pts = points(s);
    b.stage = if (b.via_link) pts.stage_link else pts.stage_main;
    b.hold = holdSpot(g, s, eyeAt(pts.defender_side[0]));
    b.watch = eyeAt(pts.defender_side[g.random().uintLessThan(usize, 2)]);
    // plant near the entrance side, where it's quick
    var best = randomCellOf(g, siteChar(s));
    var bd: f32 = 1e9;
    for (0..12) |_| {
        const c = randomCellOf(g, siteChar(s));
        const d = center(c).dist(center(pts.entrance)) + g.random().float(f32) * 6;
        if (d < bd) {
            bd = d;
            best = c;
        }
    }
    b.plant = best;
}

pub fn onPlanted(g: *Game) void {
    const p = g.chargePos() orelse return;
    const pc = mapmod.cellAt(p);
    const site = mapmod.siteAt(p) orelse .a;
    plan(g, .defend).site = site;
    plan(g, .defend).committed = true;
    for (g.agents[0..g.num_agents]) |*a| {
        if (a.controller == .human) continue;
        const b = &a.bot;
        b.goal = .{ .c = -1, .r = -1 };
        if (a.team == .attack) {
            // hold the charge from a few metres off, watching where the
            // retake comes from
            b.hold = spotSeeing(g, pc, p.add(.{ .y = 0.5 }), 5);
            b.watch = p.add(.{ .y = 0.6 });
            b.smoke_at = null;
            b.flash_at = null;
        } else {
            b.smoke_at = null;
            b.flash_at = if (a.flashes > 0) pc else null;
        }
    }
}

// ---------------------------------------------------------------------------
// Senses

pub fn hearNoise(g: *Game, src: u8, pos: Vec3, radius: f32) void {
    const st = g.agents[src].team;
    for (g.agents[0..g.num_agents]) |*a| {
        if (a.controller == .human or !a.alive or a.team == st) continue;
        if (a.bot.target != null) continue;
        if (a.pos.dist(pos) < radius) {
            a.bot.noise_pos = pos;
            a.bot.noise_t = 2.5;
        }
    }
}

pub fn onDamaged(g: *Game, victim: u8, attacker: u8) void {
    const v = &g.agents[victim];
    if (v.controller == .human or v.bot.target != null) return;
    v.bot.noise_pos = g.agents[attacker].eye();
    v.bot.noise_t = 2.5;
    if (g.canSee(victim, attacker, false)) engage(g, victim, attacker, 0.7);
}

/// A teammate died: those close by go for the killer (a trade).
pub fn onKill(g: *Game, victim: u8, killer: u8) void {
    const v = &g.agents[victim];
    const k = &g.agents[killer];
    if (k.team == v.team) return;
    for (g.agents[0..g.num_agents], 0..) |*a, i| {
        if (a.controller == .human or !a.alive or a.team != v.team or i == victim) continue;
        if (a.pos.dist(v.pos) > 22 or a.bot.target != null) continue;
        a.bot.trade_pos = k.pos;
        a.bot.trade_t = 3.5;
        a.bot.noise_pos = k.eye();
        a.bot.noise_t = 3;
    }
}

fn engage(g: *Game, i: u8, ti: u8, react_mult: f32) void {
    const b = &g.agents[i].bot;
    const s = skillOf(b.mmr);
    const r = g.random();
    b.target = ti;
    b.react_t = (s.react_min + (s.react_max - s.react_min) * r.float(f32)) * react_mult;
    b.engage_t = 0;
    b.err_yaw = (r.float(f32) * 2 - 1) * s.aim_err;
    b.err_pitch = (r.float(f32) * 2 - 1) * s.aim_err * 0.7 - s.resting_drop * 0.5;
    b.aim_head = r.float(f32) < s.head_chance;
    b.crouch_spray = r.float(f32) < 0.25;
    b.last_seen = g.agents[ti].pos;
    b.last_seen_t = g.time;
    b.trade_t = 0;
}

fn perceive(g: *Game, i: u8) void {
    const a = &g.agents[i];
    const b = &a.bot;
    // keep tracking the current target while visible (no FOV check: we're looking at it)
    if (b.target) |ti| {
        if (g.agents[ti].alive and g.canSee(i, ti, false)) {
            b.last_seen = g.agents[ti].pos;
            b.last_seen_t = g.time;
            return;
        }
        if (!g.agents[ti].alive or g.time - b.last_seen_t > 0.6) {
            b.target = null;
            if (g.agents[ti].alive) {
                b.noise_pos = b.last_seen.add(.{ .y = 1.5 });
                b.noise_t = 2.0;
            }
        }
        return;
    }
    var best: ?u8 = null;
    var best_d: f32 = std.math.inf(f32);
    for (g.agents[0..g.num_agents], 0..) |t, ti| {
        if (!t.alive or t.team == a.team) continue;
        const d = t.pos.dist(a.pos);
        if (d >= best_d) continue;
        if (g.canSee(i, @intCast(ti), true)) {
            best = @intCast(ti);
            best_d = d;
        }
    }
    if (best) |ti| {
        // expecting someone (heard them): quicker
        engage(g, i, ti, if (b.noise_t > 0) 0.75 else 1.0);
        const tp = g.agents[ti].pos;
        if (a.team == .defend and g.phase == .action) {
            // defenders call out where attackers are hitting
            if (g.rotate_to == null and mapmod.cellAt(tp).r < 20) {
                g.rotate_to = if (tp.x < 0) .a else .b;
                g.rotate_t = g.time + 2.5;
            }
        } else if (a.team == .attack) {
            // attackers note where defenders are (a default picks the other site)
            const s: usize = if (tp.x < 0) 0 else 1;
            const p = plan(g, .attack);
            p.seen[s] +|= 1;
            // contact: the execute goes now
            if (p.committed and !p.go and a.pos.dist(center(points(p.site).entrance)) < 20) startGo(g);
        }
    }
}

// ---------------------------------------------------------------------------
// Aim and movement helpers

fn turnToward(cur_yaw: f32, cur_pitch: f32, yaw: f32, pitch: f32, rate: f32, dt: f32, cmd: *Cmd) void {
    const dy = m.wrapAngle(yaw - cur_yaw);
    const dp = pitch - cur_pitch;
    const step = rate * dt;
    // ease in when close for smoother aim
    const k = m.clamp(@sqrt(dy * dy + dp * dp) * 4, 0.25, 1.0);
    cmd.yaw = cur_yaw + m.clamp(dy, -step * k, step * k);
    cmd.pitch = cur_pitch + m.clamp(dp, -step * k, step * k);
}

fn lookAt(a: *const game.Agent, p: Vec3, rate: f32, dt: f32, cmd: *Cmd) void {
    const to = p.sub(a.eye());
    turnToward(a.yaw, a.pitch, m.yawFromDir(to), m.pitchFromDir(to), rate, dt, cmd);
}

fn moveToward(a: *const game.Agent, dir: Vec3, cmd: *Cmd) void {
    const fwd = m.dirFromAngles(cmd.yaw, 0);
    const right = m.rightFromYaw(cmd.yaw);
    _ = a;
    cmd.forward = dir.dot(fwd);
    cmd.right = dir.dot(right);
}

fn closestAttackerTo(g: *Game, p: Vec3) ?u8 {
    var best: ?u8 = null;
    var bd: f32 = std.math.inf(f32);
    for (g.agents[0..g.num_agents], 0..) |a, i| {
        if (!a.alive or a.team != .attack or a.controller == .human) continue;
        const d = a.pos.dist(p);
        if (d < bd) {
            bd = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn closestDefenderTo(g: *Game, p: Vec3) ?u8 {
    var best: ?u8 = null;
    var bd: f32 = std.math.inf(f32);
    for (g.agents[0..g.num_agents], 0..) |a, i| {
        if (!a.alive or a.team != .defend or a.controller == .human) continue;
        const d = a.pos.dist(p);
        if (d < bd) {
            bd = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn alive(g: *const Game, t: Team) u32 {
    return g.teamAlive(t);
}

/// Alive teammates of team `t` within `r` metres of `p`.
fn near(g: *const Game, t: Team, p: Vec3, r: f32) u32 {
    var n: u32 = 0;
    for (g.agents[0..g.num_agents]) |a| {
        if (a.alive and a.team == t and a.pos.dist(p) < r) n += 1;
    }
    return n;
}

fn startGo(g: *Game) void {
    const p = plan(g, .attack);
    if (p.go) return;
    p.go = true;
    p.go_t = g.time;
}

// ---------------------------------------------------------------------------
// Grenades

/// Pitch that lands a grenade thrown from `a` near `target`, by simulating
/// the throw against the level (bounces included). Null if nothing comes
/// within reach.
fn planThrow(g: *const Game, a: *const game.Agent, target: Vec3, kind: game.ProjectileKind) ?struct { yaw: f32, pitch: f32 } {
    const eye = a.eye();
    const to = target.sub(eye);
    const yaw = m.yawFromDir(to);
    const speed: f32 = if (kind == .smoke) 17 else 15;
    const pop_t: f32 = if (kind == .smoke) 2.2 else 0.55;
    var best: ?f32 = null;
    var best_err: f32 = if (kind == .smoke) 3.5 else 6;
    var pitch: f32 = -0.25;
    while (pitch <= 1.25) : (pitch += 0.07) {
        const d = m.dirFromAngles(yaw, pitch);
        var p = eye.add(d.scale(0.4));
        var v = d.scale(speed).add(.{ .y = 2.5 });
        var t: f32 = 0;
        const dt: f32 = 1.0 / 30.0;
        while (t < pop_t) : (t += dt) {
            v.y -= game.GRAVITY * 0.8 * dt;
            const step = v.scale(dt);
            const l = step.len();
            if (l > 1e-5) {
                const dir = step.scale(1 / l);
                if (g.map.raycast(p, dir, l + 0.05)) |h| {
                    p = p.add(dir.scale(@max(h.t - 0.05, 0))).add(h.normal.scale(0.05));
                    const vn = h.normal.scale(v.dot(h.normal));
                    v = v.sub(vn.scale(2)).scale(0.4);
                    if (kind == .smoke and h.normal.y > 0.7 and v.len() < 2.5) break;
                } else p = p.add(step);
            }
        }
        const err = Vec3.dist(.{ .x = p.x, .y = 0, .z = p.z }, .{ .x = target.x, .y = 0, .z = target.z });
        if (err < best_err) {
            best_err = err;
            best = pitch;
        }
    }
    return if (best) |pt| .{ .yaw = yaw, .pitch = pt } else null;
}

/// Works through a throw: aim, release, turn away from our own flash.
/// True while busy with it.
fn doThrow(g: *Game, i: u8, kind: game.ProjectileKind, at: Cell, dt: f32, cmd: *Cmd) bool {
    const a = &g.agents[i];
    const b = &a.bot;
    const s = skillOf(b.mmr);
    if (b.throwing == .none) {
        const have = if (kind == .smoke) a.smokes > 0 else a.flashes > 0;
        if (!have) return false;
        if (g.time < b.throw_retry_t) return false;
        const t = center(at).add(.{ .y = if (kind == .flash) 2.0 else 0 });
        const sol = planThrow(g, a, t, kind) orelse {
            b.throw_retry_t = g.time + 0.4;
            return false;
        };
        b.throw_yaw = sol.yaw;
        b.throw_pitch = sol.pitch;
        b.throwing = if (kind == .smoke) .smoke else .flash;
        b.throw_t = 0;
    }
    b.throw_t += dt;
    turnToward(a.yaw, a.pitch, b.throw_yaw, b.throw_pitch.?, s.turn_rate * 1.4, dt, cmd);
    const dy = @abs(m.wrapAngle(b.throw_yaw - a.yaw));
    const dp = @abs(b.throw_pitch.? - a.pitch);
    if ((dy < 0.03 and dp < 0.03) or b.throw_t > 1.5) {
        if (kind == .smoke) cmd.smoke = true else cmd.flash = true;
        if (kind == .flash) {
            b.look_away_t = g.time + 0.75;
            b.look_away_dir = b.throw_yaw + std.math.pi;
        }
        b.throwing = .none;
        b.throw_pitch = null;
        if (kind == .smoke) b.smoke_at = null else b.flash_at = null;
    }
    return true;
}

/// Sees a flash about to pop that it's facing: turns away (by skill).
fn dodgeFlashes(g: *Game, i: u8) void {
    const a = &g.agents[i];
    const b = &a.bot;
    if (g.time < b.look_away_t) return;
    for (g.projectiles[0..g.num_projectiles], 0..) |pr, k| {
        if (pr.kind != .flash or pr.t > 0.5) continue;
        const bit: u8 = @as(u8, 1) << @intCast(k % 8);
        if (b.dodge_checked & bit != 0) continue;
        b.dodge_checked |= bit;
        const e = a.eye();
        const to = pr.pos.sub(e);
        const d = to.len();
        if (d > 30 or g.map.segmentBlocked(e, pr.pos)) continue;
        const facing = m.dirFromAngles(a.yaw, a.pitch).dot(to.scale(1 / @max(d, 0.01)));
        if (facing < 0.2) continue;
        // teammates expect their own team's flashes
        const mine = g.agents[pr.owner].team == a.team;
        const chance = if (mine) @min(skillOf(b.mmr).flash_dodge + 0.4, 0.95) else skillOf(b.mmr).flash_dodge;
        if (g.random().float(f32) < chance) {
            b.look_away_t = g.time + 0.7 - pr.t;
            b.look_away_dir = m.yawFromDir(to) + std.math.pi;
        }
    }
    if (g.num_projectiles == 0) b.dodge_checked = 0;
}

// ---------------------------------------------------------------------------
// Economy

fn botBuy(g: *Game, i: u8) void {
    const a = &g.agents[i];
    const b = &a.bot;
    const r = g.random();
    const kind = plan(g, a.team).buy;
    const roll = r.float(f32);
    switch (kind) {
        .pistol => {
            if (roll < 0.5) {
                _ = g.buy(i, .light_armor);
            } else if (roll < 0.8) {
                _ = g.buy(i, .{ .weapon = .whisper });
            } else {
                _ = g.buy(i, .{ .weapon = .talon });
            }
        },
        .eco => {
            // save; a cheap sidearm now and then
            if (a.primary == null and roll < 0.25 and a.credits >= 1500) _ = g.buy(i, .{ .weapon = .wasp });
        },
        .force => {
            if (a.primary == null) {
                const c = a.credits;
                const w: wpn.WeaponId = if (c >= 2250 + 400 and roll < 0.5) .sentry else if (c >= 2050 + 400) .mason else if (c >= 1850 + 400 and roll < 0.3) .thresher else if (c >= 1600 + 400) .vesper else if (c >= 1100 + 400) .hornet else .brawler;
                _ = g.buy(i, .{ .weapon = w });
            }
            if (a.credits >= 400) _ = g.buy(i, .light_armor);
        },
        .full => {
            if (a.primary == null) {
                const c = a.credits;
                if (b.awper and c >= 4700 + 1000) {
                    _ = g.buy(i, .{ .weapon = .longshot });
                } else if (c >= 2900 + 1000) {
                    _ = g.buy(i, .{ .weapon = if (roll < 0.45) .halberd else if (roll < 0.9) .mistral else .lancer });
                } else if (c >= 2050 + 400) {
                    _ = g.buy(i, .{ .weapon = if (roll < 0.5) .mason else .sentry });
                } else if (c >= 1600 + 400) {
                    _ = g.buy(i, .{ .weapon = .vesper });
                }
            }
            if (a.credits >= 1000) {
                _ = g.buy(i, .heavy_armor);
            } else if (a.credits >= 400 and a.armor < wpn.LIGHT_ARMOR) {
                _ = g.buy(i, .light_armor);
            }
        },
    }
    // utility for the plan, with what's left (weaker bots forget it more)
    if (b.smoke_at != null and r.float(f32) > skillOf(b.mmr).utility) b.smoke_at = null;
    if (b.flash_at != null and r.float(f32) > skillOf(b.mmr).utility) b.flash_at = null;
    if (kind != .eco) {
        if (b.smoke_at != null and a.credits >= wpn.SMOKE_PRICE) _ = g.buy(i, .smoke);
        if (a.credits >= wpn.FLASH_PRICE and (b.flash_at != null or r.float(f32) < 0.5)) _ = g.buy(i, .flash);
    }
}

// ---------------------------------------------------------------------------
// Goals

const Goal = struct {
    cell: Cell,
    /// plant / defuse once there
    use: bool = false,
    /// move quietly
    walk: bool = false,
};

fn chooseGoal(g: *Game, i: u8) Goal {
    const a = &g.agents[i];
    const b = &a.bot;
    const here = mapmod.cellAt(a.pos);
    const into = game.ROUND_TIME - g.phase_t; // seconds into the action phase
    if (b.trade_t > 0) return .{ .cell = mapmod.cellAt(b.trade_pos) };
    switch (a.team) {
        .attack => {
            const p = plan(g, .attack);
            if (g.phase == .planted) return .{ .cell = b.hold };
            switch (g.charge) {
                .dropped => |cp| if (closestAttackerTo(g, cp) == i) return .{ .cell = mapmod.cellAt(cp) },
                else => {},
            }
            // a default commits to a site late, away from where defenders showed
            if (!p.committed and (into > 35 or g.phase_t < 50)) {
                p.committed = true;
                p.site = if (p.seen[0] > p.seen[1] + 1) .b else if (p.seen[1] > p.seen[0] + 1) .a else p.site;
                for (g.agents[0..g.num_agents], 0..) |*o, oi| {
                    if (o.team != .attack) continue;
                    o.bot.via_link = o.bot.lurk;
                    assignAttackSpots(g, @intCast(oi), p.site);
                    if (o.bot.smoke_at != null) o.bot.smoke_at = points(p.site).defender_side[oi % 2];
                    if (o.bot.flash_at != null) o.bot.flash_at = points(p.site).flash;
                }
            }
            // time's running out: everyone goes
            if (p.committed and !p.go and g.phase_t < 38) startGo(g);
            if (into < b.setup_t) return .{ .cell = here };
            if (!p.committed) return .{ .cell = b.stage, .walk = a.pos.dist(center(b.stage)) < 10 };
            if (!p.go) {
                // gather out of sight; go when most of the team is there
                const st = center(b.stage);
                var ready: u32 = 0;
                var total: u32 = 0;
                for (g.agents[0..g.num_agents]) |o| {
                    if (!o.alive or o.team != .attack) continue;
                    total += 1;
                    if (o.pos.dist(center(o.bot.stage)) < 5) ready += 1;
                }
                if (total > 0 and ready + 1 >= total and into > 8) startGo(g);
                return .{ .cell = b.stage, .walk = a.pos.dist(st) < 9 };
            }
            // go: staggered a little, the carrier to the plant spot
            if (g.time - p.go_t < b.depart_t) return .{ .cell = here };
            switch (g.charge) {
                .carried => |c| if (c == i) return .{ .cell = b.plant, .use = true },
                else => {},
            }
            return .{ .cell = b.hold };
        },
        .defend => {
            const p = plan(g, .defend);
            if (g.phase == .planted) {
                const cp = g.chargePos() orelse return .{ .cell = b.hold };
                const pts = points(p.site);
                // can anyone still make it? (run there and defuse)
                if (!p.saving) {
                    if (closestDefenderTo(g, cp)) |di| {
                        const d = g.agents[di].pos.dist(cp);
                        if (d / 6.0 + game.DEFUSE_TIME + 0.5 > g.phase_t) p.saving = true;
                    }
                }
                if (p.saving) {
                    // save: stay out of the blast and keep the guns
                    return .{ .cell = if (cp.x < 0) cc(23, 3) else cc(16, 3) };
                }
                if (!p.retake_go) {
                    // gather, then retake together (or now, if time's short)
                    const gathered = near(g, .defend, center(pts.retake), 7);
                    const need = @min(alive(g, .defend), 3);
                    const dist = a.pos.dist(cp);
                    if (gathered >= need or g.phase_t < dist / 6.0 + game.DEFUSE_TIME + 8) {
                        p.retake_go = true;
                    } else return .{ .cell = pts.retake };
                }
                // the closest defuses, the others clear the site
                if (closestDefenderTo(g, cp) == i) return .{ .cell = mapmod.cellAt(cp), .use = true };
                return .{ .cell = spotSeeing(g, mapmod.cellAt(cp), cp.add(.{ .y = 0.5 }), 4) };
            }
            if (g.rotate_to) |s| {
                if (g.time > g.rotate_t and b.will_rotate and !b.rotated) {
                    const mine: ?Site = switch (b.role) {
                        .site_a => .a,
                        .site_b => .b,
                        else => null,
                    };
                    if (mine != s) {
                        b.rotated = true;
                        b.watch = eyeAt(points(s).entrance);
                        b.hold = holdSpot(g, s, b.watch);
                    }
                }
            }
            // the mid player takes early information, then falls back
            if (b.role == .mid and !b.rotated and into < 18) return .{ .cell = b.stage };
            return .{ .cell = b.hold };
        },
    }
}

// ---------------------------------------------------------------------------
// The tick

pub fn think(g: *Game, i: u8, dt: f32) Cmd {
    const a = &g.agents[i];
    const b = &a.bot;
    const s = skillOf(b.mmr);
    var cmd: Cmd = .{ .yaw = a.yaw, .pitch = a.pitch, .seq = g.tick };

    if (g.phase == .warmup) return cmd;
    if (g.phase == .buy) {
        if (!b.bought) {
            botBuy(g, i);
            b.bought = true;
        }
        return cmd;
    }
    if (g.phase == .round_end or g.phase == .match_end) return cmd;

    b.scan_t -= dt;
    if (b.scan_t <= 0) {
        b.scan_t = 0.08 + g.random().float(f32) * 0.05;
        perceive(g, i);
        dodgeFlashes(g, i);
    }
    if (b.noise_t > 0) b.noise_t -= dt;
    if (b.trade_t > 0) b.trade_t -= dt;
    if (a.blind_t > 0.3) b.target = null;

    if (a.primary != null and a.slot != .primary) cmd.switch_slot = .primary;
    const w = wpn.get(a.weapon());
    const si = a.slotIndex();

    // turning away from a flash: nothing else for a moment
    if (g.time < b.look_away_t) {
        turnToward(a.yaw, a.pitch, b.look_away_dir, -0.3, s.turn_rate * 1.5, dt, &cmd);
        return cmd;
    }

    if (b.target) |ti| return fight(g, i, ti, dt, cmd);

    // --- grenades the plan calls for
    if (b.throwing != .none) {
        if (doThrow(g, i, if (b.throwing == .smoke) .smoke else .flash, if (b.throwing == .smoke) b.smoke_at orelse b.hold else b.flash_at orelse b.hold, dt, &cmd)) return cmd;
    }
    if (wantsUtility(g, i)) |u| {
        if (doThrow(g, i, u.kind, u.at, dt, &cmd)) return cmd;
    }

    // --- navigation
    const goal = chooseGoal(g, i);
    if (goal.cell.c != b.goal.c or goal.cell.r != b.goal.r) {
        b.goal = goal.cell;
        b.path_len = g.map.findPath(mapmod.cellAt(a.pos), goal.cell, &b.path);
        b.path_i = 0;
    }

    var moving = false;
    var move_dir: Vec3 = .zero;
    if (b.path_i < b.path_len) {
        // cut corners: skip waypoints we can already walk straight to
        var look: usize = 0;
        while (look < 3 and b.path_i + 1 < b.path_len) : (look += 1) {
            const nxt = center(b.path[b.path_i + 1]);
            if (!clearWalk(g, a.pos, nxt)) break;
            b.path_i += 1;
        }
        const wp = center(b.path[b.path_i]);
        var to = wp.sub(a.pos);
        to.y = 0;
        const last = b.path_i + 1 == b.path_len;
        if (to.len() < (if (last) @as(f32, 0.35) else 0.8)) {
            b.path_i += 1;
        } else {
            move_dir = to.norm();
            moving = true;
        }
    }

    // --- look: at what was heard, ahead into danger, or the held angle
    const turn = s.turn_rate * 0.6;
    if (b.noise_t > 0) {
        lookAt(a, b.noise_pos, turn * 1.5, dt, &cmd);
    } else if (moving) {
        // near the objective, check the angles the plan expects
        if (a.pos.dist(b.watch) < 18 and a.team == .attack and plan(g, .attack).go) {
            lookAt(a, b.watch, turn, dt, &cmd);
        } else {
            turnToward(a.yaw, a.pitch, m.yawFromDir(move_dir), -s.resting_drop * 0.5, turn, dt, &cmd);
        }
    } else {
        const to = b.watch.sub(a.eye());
        const sweep = @sin(g.time * 0.6 + b.look_phase) * 0.3;
        turnToward(a.yaw, a.pitch, m.yawFromDir(to) + sweep, m.pitchFromDir(to) - s.resting_drop, turn, dt, &cmd);
        // snipers hold scoped
        if (w.hasScope() and a.zoom_level == 0 and !a.prev_alt and g.phase_t < game.ROUND_TIME - 3) cmd.scope = true;
    }
    if (moving) {
        moveToward(a, move_dir, &cmd);
        cmd.walk = goal.walk;
        b.stuck_t += dt;
        if (b.stuck_t > 0.8) {
            if (a.pos.dist(b.stuck_pos) < 0.4) {
                cmd.jump = true;
                b.path_len = g.map.findPath(mapmod.cellAt(a.pos), b.goal, &b.path);
                b.path_i = 0;
            }
            b.stuck_t = 0;
            b.stuck_pos = a.pos;
        }
    } else if (goal.use) {
        cmd.use = true;
    }
    // a scoped sniper unscopes to move
    if (moving and a.zoom_level > 0 and !a.prev_alt) cmd.scope = true;

    if (a.mag[si] < w.mag / 3 and a.reserve[si] > 0) cmd.reload = true;
    return cmd;
}

/// Straight walk from `p` to `q` without bumping into anything (a body's
/// width either side, at knee height).
fn clearWalk(g: *const Game, p: Vec3, q: Vec3) bool {
    var d = q.sub(p);
    d.y = 0;
    const l = d.len();
    if (l < 0.1) return true;
    const side = Vec3{ .x = -d.z / l * 0.4, .z = d.x / l * 0.4 };
    const lift = Vec3{ .y = 0.5 };
    for ([_]f32{ -1, 0, 1 }) |k| {
        const o = side.scale(k).add(lift);
        if (g.map.segmentBlocked(p.add(o), q.add(o))) return false;
    }
    return true;
}

const UtilityUse = struct { kind: game.ProjectileKind, at: Cell, must: bool = false };

/// A grenade the plan wants thrown now, if any.
fn wantsUtility(g: *Game, i: u8) ?UtilityUse {
    const a = &g.agents[i];
    const b = &a.bot;
    switch (a.team) {
        .attack => {
            const p = plan(g, .attack);
            if (!p.committed or g.phase != .action) return null;
            const ent = center(points(p.site).entrance);
            const d = a.pos.dist(ent);
            if (b.smoke_at) |c| {
                // smokes as the execute starts, from wherever they are
                if (p.go and a.smokes > 0 and d < 26) return .{ .kind = .smoke, .at = c };
            }
            if (b.flash_at) |c| {
                // the entry flash, from the doorway, just after the smokes
                if (p.go and a.flashes > 0 and d < 7 and g.time - p.go_t > 0.8) return .{ .kind = .flash, .at = c };
            }
        },
        .defend => {
            if (g.phase == .planted) {
                const p = plan(g, .defend);
                if (b.flash_at) |c| if (p.retake_go and a.flashes > 0 and a.pos.dist(center(c)) < 18) return .{ .kind = .flash, .at = c };
                return null;
            }
            // an anchor smokes its entrance when it's being hit
            if (b.smoke_at) |c| {
                if (g.rotate_to) |s| {
                    const mine: Site = if (b.role == .site_a) .a else .b;
                    if (s == mine and a.smokes > 0) return .{ .kind = .smoke, .at = c };
                }
            }
            // heard someone close behind cover: flash them first
            if (b.noise_t > 1.5 and a.flashes > 0 and a.pos.dist(b.noise_pos) < 14 and g.random().float(f32) < 0.02) {
                return .{ .kind = .flash, .at = mapmod.cellAt(b.noise_pos) };
            }
        },
    }
    return null;
}

fn fight(g: *Game, i: u8, ti: u8, dt: f32, cmd_in: Cmd) Cmd {
    const a = &g.agents[i];
    const b = &a.bot;
    const s = skillOf(b.mmr);
    var cmd = cmd_in;
    const w = wpn.get(a.weapon());
    const si = a.slotIndex();
    const t = &g.agents[ti];
    b.engage_t += dt;
    b.throwing = .none;
    const aim_pt = if (b.aim_head) t.headBox().center() else t.bodyBox().center();
    const to = aim_pt.sub(a.eye());
    const dist = to.len();
    // the first flick lands off target, then corrects
    const decay = @exp(-b.engage_t * s.settle) * 0.8 + 0.2;
    const want_yaw = m.yawFromDir(to) + b.err_yaw * decay;
    const want_pitch = m.pitchFromDir(to) + b.err_pitch * decay - a.recoil * s.recoil_comp;
    turnToward(a.yaw, a.pitch, want_yaw, want_pitch, s.turn_rate, dt, &cmd);
    cmd.crouch = b.crouch_spray and a.spray > 2;
    if (w.hasScope()) cmd.scope = a.zoom_level == 0 and !a.prev_alt;

    b.react_t -= dt;
    const dy = @abs(m.wrapAngle(want_yaw - cmd.yaw));
    const dp = @abs(want_pitch - cmd.pitch);
    const tol = m.clamp(0.3 / @max(dist, 0.1), 0.012, 0.12);
    // like players: only accurate when stopped (inside the deadzone)
    const settled = a.vel.lenXZ() <= w.deadzone * w.run_speed or !a.on_ground;
    var strafe = false;
    if (a.mag[si] == 0) {
        cmd.reload = true;
        strafe = s.strafes;
    } else if (b.react_t <= 0 and dy < tol and dp < tol and settled) {
        if (w.automatic) {
            if (b.burst_pause > 0) {
                b.burst_pause -= dt;
                strafe = s.strafes and dist > 6;
            } else if (a.spray >= s.burst and dist > 8) {
                b.burst_pause = 0.22 + g.random().float(f32) * 0.2;
            } else cmd.fire = true;
        } else {
            cmd.fire = !a.prev_fire;
            strafe = s.strafes and a.prev_fire and !w.hasScope();
        }
    } else if (b.react_t > 0 and s.strafes and !settled) {
        // still reacting: stop to shoot accurately (counter-strafe)
        const v = a.vel;
        const fwd = m.dirFromAngles(cmd.yaw, 0);
        const right = m.rightFromYaw(cmd.yaw);
        cmd.forward = -m.clamp(v.dot(fwd), -1, 1);
        cmd.right = -m.clamp(v.dot(right), -1, 1);
    }
    if (strafe) {
        b.strafe_t -= dt;
        if (b.strafe_t <= 0) {
            b.strafe_dir = -b.strafe_dir;
            b.strafe_t = 0.22 + g.random().float(f32) * 0.25;
        }
        cmd.right = b.strafe_dir;
    }
    return cmd;
}
