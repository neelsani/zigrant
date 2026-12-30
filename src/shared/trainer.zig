//! Aim trainer: you against moving dummies that never shoot back, in 60 s
//! sessions. Dummies appear in front of you at a range, strafe, stop,
//! crouch and jump like players do (more, and faster, at higher
//! difficulty), and a new one appears shortly after each kill.
//!
//! Runs through the normal game: you shoot with the real weapons, recoil,
//! movement inaccuracy and hitboxes. Agent 0 is you; agents 1.. are dummies.
const std = @import("std");
const m = @import("math.zig");
const mapmod = @import("map.zig");
const wpn = @import("weapons.zig");
const game = @import("game.zig");

const Vec3 = m.Vec3;
const Game = game.Game;
const Cmd = game.Cmd;

pub const SESSION_TIME: f32 = 60;
/// after a kill, the next dummy appears this much later
const RESPAWN_DELAY: f32 = 0.35;

pub const Level = struct {
    /// dummies up at once
    count: u8,
    /// how close and far they appear (m)
    near: f32,
    far: f32,
    /// how far off your aim they appear (rad either side)
    spread: f32,
    /// time between changes of direction (s)
    change_min: f32,
    change_max: f32,
    /// moves at a walk instead of a run
    walk: bool,
    /// chance, at each change, to stand still for it
    stand: f32,
    /// chance to crouch, and to jump, at each change
    crouch: f32,
    jump: f32,
    /// how far from where it appeared it may wander (m)
    roam: f32,
};

pub fn levelOf(d: game.Difficulty) Level {
    return switch (d) {
        .easy => .{ .count = 3, .near = 8, .far = 18, .spread = 0.45, .change_min = 0.9, .change_max = 2.0, .walk = true, .stand = 0.45, .crouch = 0, .jump = 0, .roam = 2.5 },
        .normal => .{ .count = 3, .near = 9, .far = 24, .spread = 0.6, .change_min = 0.35, .change_max = 1.1, .walk = false, .stand = 0.2, .crouch = 0.12, .jump = 0.04, .roam = 3.5 },
        .hard => .{ .count = 4, .near = 10, .far = 30, .spread = 0.8, .change_min = 0.15, .change_max = 0.6, .walk = false, .stand = 0.1, .crouch = 0.22, .jump = 0.1, .roam = 4.5 },
    };
}

pub const Trainer = struct {
    level: game.Difficulty,
    left: f32 = SESSION_TIME,
    over: bool = false,
    /// where each dummy appeared (they stay near it)
    home: [game.MAX_AGENTS]Vec3 = @splat(.zero),
};

/// Turns a fresh game into an aim-trainer session.
pub fn setup(g: *Game, level: game.Difficulty) void {
    const lv = levelOf(level);
    g.trainer = .{ .level = level };
    g.practice = false;
    g.num_agents = 1 + lv.count;
    g.charge = .gone;
    g.num_smokes = 0;
    g.num_projectiles = 0;
    const you = &g.agents[0];
    you.team = .attack;
    you.squad = 0;
    for (g.agents[1..g.num_agents]) |*a| {
        a.team = .defend;
        a.squad = 1;
        a.controller = .bot;
        a.setName("Dummy");
    }
    restart(g);
}

/// A new session: you at the mouth of A site facing in, fresh dummies.
pub fn restart(g: *Game) void {
    const t = &(g.trainer orelse return);
    t.left = SESSION_TIME;
    t.over = false;
    g.phase = .action;
    g.phase_t = SESSION_TIME;
    g.round = 1;
    const you = &g.agents[0];
    you.alive = true;
    you.hp = 100;
    you.armor = 0;
    you.vel = .zero;
    you.pos = mapmod.cellCenter(.{ .c = 6, .r = 16 });
    you.yaw = 0;
    you.pitch = 0;
    you.kills = 0;
    you.deaths = 0;
    you.hits = 0;
    you.headshots = 0;
    you.damage_dealt = 0;
    you.credits = game.MAX_CREDITS;
    if (you.primary == null) {
        you.primary = .halberd;
        you.slot = .primary;
    }
    game.refillAmmo(you);
    for (1..g.num_agents) |i| spawnDummy(g, @intCast(i));
}

/// Somewhere in front of you, in sight, at the level's range, not on top
/// of another dummy.
fn spawnDummy(g: *Game, i: u8) void {
    const t = &g.trainer.?;
    const lv = levelOf(t.level);
    const you = &g.agents[0];
    const eye = you.eye();
    const r = g.random();
    var best: ?Vec3 = null;
    var best_score: f32 = -1e9;
    for (0..160) |_| {
        const c: mapmod.Cell = .{ .c = r.intRangeLessThan(i32, 0, mapmod.W), .r = r.intRangeLessThan(i32, 0, mapmod.H) };
        if (!mapmod.walkable(c)) continue;
        const p = mapmod.cellCenter(c).add(.{
            .x = (r.float(f32) - 0.5) * 1.2,
            .z = (r.float(f32) - 0.5) * 1.2,
        });
        const to = p.sub(you.pos);
        const d = @sqrt(to.x * to.x + to.z * to.z);
        if (d < lv.near or d > lv.far) continue;
        const off = @abs(m.wrapAngle(m.yawFromDir(to) - you.yaw));
        if (off > lv.spread) continue;
        if (g.map.segmentBlocked(eye, p.add(.{ .y = 1.4 }))) continue;
        var score: f32 = r.float(f32) * 3;
        for (g.agents[1..g.num_agents], 1..) |o, oi| {
            if (oi == i or !o.alive) continue;
            const dd = o.pos.dist(p);
            if (dd < 3) score -= 10 else score += @min(dd, 8) * 0.2;
        }
        if (score > best_score) {
            best_score = score;
            best = p;
        }
    }
    const a = &g.agents[i];
    // nowhere in sight in front (facing a wall): anywhere in range
    const pos = best orelse you.pos.add(m.dirFromAngles(you.yaw, 0).scale(lv.near));
    a.alive = true;
    a.hp = 100;
    a.armor = 0;
    a.pos = pos;
    a.vel = .zero;
    a.crouch = 0;
    a.death_t = 0;
    a.hurt_by = @splat(false);
    a.primary = null;
    a.slot = .secondary;
    a.bot = .{ .strafe_dir = if (r.boolean()) 1 else -1, .strafe_t = 0.2 + r.float(f32) * 0.4 };
    t.home[i] = pos;
    const to = you.pos.sub(pos);
    a.yaw = m.yawFromDir(to);
}

/// Called each tick in place of the round logic.
pub fn tick(g: *Game, dt: f32, cmds: *const [game.MAX_AGENTS]Cmd) void {
    const t = &(g.trainer orelse return);
    for (g.agents[0..g.num_agents], 0..) |a, i| {
        if (a.controller == .human and cmds[i].restart) {
            restart(g);
            return;
        }
    }
    const you = &g.agents[0];
    // you can't run out of ammo, or die
    you.hp = 100;
    you.credits = game.MAX_CREDITS;
    const si = you.slotIndex();
    you.reserve[si] = @max(you.reserve[si], wpn.get(you.weapon()).mag * 3);
    if (t.over) {
        g.phase_t = 0;
        return;
    }
    t.left -= dt;
    g.phase_t = @max(t.left, 0);
    if (t.left <= 0) {
        t.over = true;
        g.phase = .round_end;
        g.emit(.{ .kind = .round_end, .extra = 0, .extra2 = 0 });
        return;
    }
    for (g.agents[1..g.num_agents], 1..) |a, i| {
        if (!a.alive and a.death_t >= RESPAWN_DELAY) spawnDummy(g, @intCast(i));
    }
}

/// A dummy's input: faces you and moves like a player in a fight.
pub fn think(g: *Game, i: u8, dt: f32) Cmd {
    const t = &g.trainer.?;
    const lv = levelOf(t.level);
    const a = &g.agents[i];
    const b = &a.bot;
    const you = &g.agents[0];
    const to = you.eye().sub(a.eye());
    var cmd: Cmd = .{ .yaw = m.yawFromDir(to), .pitch = m.pitchFromDir(to), .seq = g.tick };
    if (t.over) return cmd;
    const r = g.random();
    b.strafe_t -= dt;
    if (b.strafe_t <= 0) {
        b.strafe_t = lv.change_min + r.float(f32) * (lv.change_max - lv.change_min);
        // 0: stand still for this stretch
        b.strafe_dir = if (r.float(f32) < lv.stand) 0 else if (r.boolean()) 1 else -1;
        b.crouch_spray = r.float(f32) < lv.crouch;
        if (r.float(f32) < lv.jump) b.burst_pause = 1; // jump now
    }
    // stay near home: head back when it wanders off, or runs into a wall
    const from_home = a.pos.sub(t.home[i]);
    const right = m.rightFromYaw(cmd.yaw);
    const side = from_home.dot(right);
    if (@abs(side) > lv.roam) b.strafe_dir = if (side > 0) -1 else 1;
    if (b.strafe_dir != 0 and a.vel.lenXZ() < 0.3 and b.strafe_t < lv.change_max - 0.15) {
        if (b.stuck_t > 0.25) {
            b.strafe_dir = -b.strafe_dir;
            b.stuck_t = 0;
        } else b.stuck_t += dt;
    } else b.stuck_t = 0;
    cmd.right = b.strafe_dir;
    // and drift back towards home along the line to you
    const fwd = m.dirFromAngles(cmd.yaw, 0);
    const along = from_home.dot(fwd);
    if (@abs(along) > 1.5) cmd.forward = if (along > 0) -0.6 else 0.6;
    cmd.walk = lv.walk;
    cmd.crouch = b.crouch_spray;
    if (b.burst_pause > 0) {
        cmd.jump = true;
        b.burst_pause = 0;
    }
    return cmd;
}

test "trainer: dummies respawn, the session ends, restart" {
    const g = try std.testing.allocator.create(Game);
    defer std.testing.allocator.destroy(g);
    g.* = Game.init(5, .normal);
    g.agents[0].controller = .human;
    setup(g, .hard);
    try std.testing.expectEqual(@as(usize, 1 + levelOf(.hard).count), g.num_agents);
    for (g.agents[1..g.num_agents]) |a| try std.testing.expect(a.alive);
    var cmds: [game.MAX_AGENTS]Cmd = @splat(.{});
    // a dummy dies: another comes
    g.damage(1, 0, 500, .halberd, true);
    try std.testing.expect(!g.agents[1].alive);
    for (0..game.TICK_RATE) |_| g.update(game.TICK_DT, &cmds);
    try std.testing.expect(g.agents[1].alive);
    try std.testing.expectEqual(game.Phase.action, g.phase);
    // they move
    const p0 = g.agents[2].pos;
    for (0..game.TICK_RATE * 2) |_| g.update(game.TICK_DT, &cmds);
    try std.testing.expect(g.agents[2].pos.dist(p0) > 0.1 or !g.agents[2].alive);
    // the session runs out
    for (0..@as(usize, @intFromFloat(SESSION_TIME)) * game.TICK_RATE) |_| g.update(game.TICK_DT, &cmds);
    try std.testing.expectEqual(game.Phase.round_end, g.phase);
    try std.testing.expect(g.trainer.?.over);
    // restart
    cmds[0].restart = true;
    g.update(game.TICK_DT, &cmds);
    try std.testing.expectEqual(game.Phase.action, g.phase);
    try std.testing.expect(!g.trainer.?.over);
}
