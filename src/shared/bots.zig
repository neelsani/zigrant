//! Bot AI. Bots produce the same `Cmd` a human produces, so they obey
//! exactly the same movement, accuracy and economy rules.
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

pub const Role = enum { site_a, site_b, mid, attacker };

pub const Bot = struct {
    role: Role = .attacker,
    path: [192]Cell = undefined,
    path_len: usize = 0,
    path_i: usize = 0,
    goal: Cell = .{ .c = -1, .r = -1 },
    hold: Cell = .{ .c = 0, .r = 0 },
    watch: Vec3 = .zero,
    plant: Cell = .{ .c = 0, .r = 0 },
    depart_t: f32 = 0,
    rotated: bool = false,
    will_rotate: bool = false,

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

    noise_pos: Vec3 = .zero,
    noise_t: f32 = 0,

    stuck_t: f32 = 0,
    stuck_pos: Vec3 = .zero,
    bought: bool = false,
    look_phase: f32 = 0,
};

const Skill = struct {
    react_min: f32,
    react_max: f32,
    turn_rate: f32,
    aim_err: f32,
    head_chance: f32,
    recoil_comp: f32,
    burst: f32,
};

fn skill(d: game.Difficulty) Skill {
    return switch (d) {
        .easy => .{ .react_min = 0.55, .react_max = 0.85, .turn_rate = 3.5, .aim_err = 0.07, .head_chance = 0.1, .recoil_comp = 0.2, .burst = 3 },
        .normal => .{ .react_min = 0.32, .react_max = 0.5, .turn_rate = 6, .aim_err = 0.04, .head_chance = 0.3, .recoil_comp = 0.5, .burst = 4 },
        .hard => .{ .react_min = 0.18, .react_max = 0.3, .turn_rate = 10, .aim_err = 0.02, .head_chance = 0.55, .recoil_comp = 0.8, .burst = 6 },
    };
}

pub fn resetForRound(g: *Game, i: u8) void {
    const a = &g.agents[i];
    const keep_role = a.bot.role;
    a.bot = .{ .role = keep_role, .look_phase = g.random().float(f32) * 6.28 };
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

fn siteChar(s: Site) u8 {
    return if (s == .a) 'A' else 'B';
}

fn siteEntrance(s: Site) Vec3 {
    return mapmod.cellCenter(if (s == .a) .{ .c = 5, .r = 13 } else .{ .c = 34, .r = 13 });
}

fn siteDefenderSide(g: *Game, s: Site) Vec3 {
    const pick = g.random().boolean();
    return mapmod.cellCenter(switch (s) {
        .a => if (pick) Cell{ .c = 13, .r = 3 } else Cell{ .c = 10, .r = 15 },
        .b => if (pick) Cell{ .c = 26, .r = 3 } else Cell{ .c = 30, .r = 19 },
    });
}

pub fn assignRoles(g: *Game) void {
    const roles = [_]Role{ .site_a, .site_a, .site_b, .site_b, .mid };
    var defenders: [game.TEAM_SIZE]u8 = undefined;
    var nd: usize = 0;
    for (g.agents[0..g.num_agents], 0..) |a, i| {
        if (a.team == .defend and nd < defenders.len) {
            defenders[nd] = @intCast(i);
            nd += 1;
        }
    }
    g.random().shuffle(u8, defenders[0..nd]);
    for (defenders[0..nd], 0..) |di, k| {
        const b = &g.agents[di].bot;
        b.role = roles[k % roles.len];
        b.will_rotate = g.random().float(f32) < 0.6;
        switch (b.role) {
            .site_a => {
                b.hold = randomCellOf(g, 'A');
                b.watch = siteEntrance(.a);
            },
            .site_b => {
                b.hold = randomCellOf(g, 'B');
                b.watch = siteEntrance(.b);
            },
            else => {
                b.hold = .{ .c = 18 + @as(i32, @intCast(g.random().uintLessThan(u32, 4))), .r = 8 };
                b.watch = mapmod.cellCenter(.{ .c = 20, .r = 22 });
            },
        }
    }
    for (g.agents[0..g.num_agents]) |*a| {
        if (a.team != .attack) continue;
        const b = &a.bot;
        b.role = .attacker;
        b.hold = randomCellOf(g, siteChar(g.attack_site));
        b.plant = randomCellOf(g, siteChar(g.attack_site));
        b.watch = siteDefenderSide(g, g.attack_site);
        b.depart_t = g.random().float(f32) * 5;
    }
}

pub fn onPlanted(g: *Game) void {
    const p = g.chargePos() orelse return;
    const pc = mapmod.cellAt(p);
    for (g.agents[0..g.num_agents]) |*a| {
        if (a.controller == .human) continue;
        const b = &a.bot;
        b.goal = .{ .c = -1, .r = -1 };
        if (a.team == .attack) {
            var tries: usize = 0;
            b.hold = pc;
            while (tries < 30) : (tries += 1) {
                const c: Cell = .{
                    .c = pc.c + @as(i32, @intCast(g.random().uintLessThan(u32, 9))) - 4,
                    .r = pc.r + @as(i32, @intCast(g.random().uintLessThan(u32, 9))) - 4,
                };
                if (mapmod.walkable(c) and !g.map.segmentBlocked(mapmod.cellCenter(c).add(.{ .y = 1.5 }), p.add(.{ .y = 0.5 }))) {
                    b.hold = c;
                    break;
                }
            }
            b.watch = siteDefenderSide(g, mapmod.siteAt(p) orelse .a);
        }
    }
}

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

fn engage(g: *Game, i: u8, ti: u8, react_mult: f32) void {
    const b = &g.agents[i].bot;
    const s = skill(g.difficulty);
    const r = g.random();
    b.target = ti;
    b.react_t = (s.react_min + (s.react_max - s.react_min) * r.float(f32)) * react_mult;
    b.engage_t = 0;
    b.err_yaw = (r.float(f32) * 2 - 1) * s.aim_err;
    b.err_pitch = (r.float(f32) * 2 - 1) * s.aim_err * 0.7;
    b.aim_head = r.float(f32) < s.head_chance;
    b.crouch_spray = r.float(f32) < 0.25;
    b.last_seen = g.agents[ti].pos;
    b.last_seen_t = g.time;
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
        engage(g, i, ti, if (b.noise_t > 0) 0.75 else 1.0);
        // defenders call out where attackers are hitting
        if (a.team == .defend and g.rotate_to == null and g.phase == .action) {
            const tp = g.agents[ti].pos;
            if (mapmod.cellAt(tp).r < 20) {
                g.rotate_to = if (tp.x < 0) .a else .b;
                g.rotate_t = g.time + 3;
            }
        }
    }
}

fn turnToward(cur_yaw: f32, cur_pitch: f32, yaw: f32, pitch: f32, rate: f32, dt: f32, cmd: *Cmd) void {
    const dy = m.wrapAngle(yaw - cur_yaw);
    const dp = pitch - cur_pitch;
    const step = rate * dt;
    // ease in when close for smoother aim
    const k = m.clamp(@sqrt(dy * dy + dp * dp) * 4, 0.25, 1.0);
    cmd.yaw = cur_yaw + m.clamp(dy, -step * k, step * k);
    cmd.pitch = cur_pitch + m.clamp(dp, -step * k, step * k);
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

const Goal = struct {
    cell: Cell,
    use: bool = false, // plant / defuse once there
};

fn chooseGoal(g: *Game, i: u8) Goal {
    const a = &g.agents[i];
    const b = &a.bot;
    const here = mapmod.cellAt(a.pos);
    switch (a.team) {
        .attack => {
            if (g.phase == .planted) return .{ .cell = b.hold };
            switch (g.charge) {
                .dropped => |p| if (closestAttackerTo(g, p) == i) return .{ .cell = mapmod.cellAt(p) },
                .carried => |c| if (c == i) {
                    if (g.phase_t > game.ROUND_TIME - b.depart_t) return .{ .cell = here };
                    return .{ .cell = b.plant, .use = true };
                },
                else => {},
            }
            if (g.phase_t > game.ROUND_TIME - b.depart_t) return .{ .cell = here };
            return .{ .cell = b.hold };
        },
        .defend => {
            if (g.phase == .planted) {
                if (g.chargePos()) |p| return .{ .cell = mapmod.cellAt(p), .use = true };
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
                        b.hold = randomCellOf(g, siteChar(s));
                        b.watch = siteEntrance(s);
                    }
                }
            }
            return .{ .cell = b.hold };
        },
    }
}

fn botBuy(g: *Game, i: u8) void {
    const a = &g.agents[i];
    const r = g.random();
    if (a.primary == null) {
        const c = a.credits;
        const roll = r.float(f32);
        if (c >= 4700 + 1000 and roll < 0.15) {
            _ = g.buy(i, .{ .weapon = .longshot });
        } else if (c >= 2900 + 400) {
            _ = g.buy(i, .{ .weapon = if (roll < 0.5) .halberd else .mistral });
        } else if (c >= 2050 + 400) {
            _ = g.buy(i, .{ .weapon = if (roll < 0.5) .mason else .sentry });
        } else if (c >= 1600 + 400) {
            _ = g.buy(i, .{ .weapon = .vesper });
        } else if (c >= 800 and roll < 0.4) {
            _ = g.buy(i, .{ .weapon = .brawler });
        } else if (c >= 500 and roll < 0.6) {
            _ = g.buy(i, .{ .weapon = .whisper });
        }
    }
    if (a.credits >= 1000) {
        _ = g.buy(i, .heavy_armor);
    } else if (a.credits >= 400 and a.armor < wpn.LIGHT_ARMOR) {
        _ = g.buy(i, .light_armor);
    }
}

pub fn think(g: *Game, i: u8, dt: f32) Cmd {
    const a = &g.agents[i];
    const b = &a.bot;
    const s = skill(g.difficulty);
    var cmd: Cmd = .{ .yaw = a.yaw, .pitch = a.pitch, .seq = g.tick };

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
    }
    if (b.noise_t > 0) b.noise_t -= dt;
    if (a.blind_t > 0.3) {
        b.target = null;
    }

    if (a.primary != null and a.slot != .primary) cmd.switch_slot = .primary;
    const w = wpn.get(a.weapon());
    const si = a.slotIndex();

    if (b.target) |ti| {
        const t = &g.agents[ti];
        b.engage_t += dt;
        const aim_pt = if (b.aim_head) t.headBox().center() else t.bodyBox().center();
        const to = aim_pt.sub(a.eye());
        const dist = to.len();
        const decay = @exp(-b.engage_t * 1.5) * 0.75 + 0.25;
        const want_yaw = m.yawFromDir(to) + b.err_yaw * decay;
        const want_pitch = m.pitchFromDir(to) + b.err_pitch * decay - a.recoil * s.recoil_comp;
        turnToward(a.yaw, a.pitch, want_yaw, want_pitch, s.turn_rate, dt, &cmd);
        cmd.crouch = b.crouch_spray and a.spray > 2;
        if (w.hasScope()) cmd.scope = a.zoom_level == 0 and !a.prev_alt;
        // like players, wait until stopped (inside the accuracy deadzone)
        const settled = a.vel.lenXZ() <= w.deadzone * w.run_speed or !a.on_ground;

        b.react_t -= dt;
        const dy = @abs(m.wrapAngle(want_yaw - cmd.yaw));
        const dp = @abs(want_pitch - cmd.pitch);
        const tol = m.clamp(0.3 / @max(dist, 0.1), 0.012, 0.12);
        if (a.mag[si] == 0) {
            cmd.reload = true;
        } else if (b.react_t <= 0 and dy < tol and dp < tol and settled) {
            if (w.automatic) {
                if (b.burst_pause > 0) {
                    b.burst_pause -= dt;
                } else if (a.spray >= s.burst and dist > 8) {
                    b.burst_pause = 0.22 + g.random().float(f32) * 0.2;
                } else cmd.fire = true;
            } else {
                cmd.fire = !a.prev_fire;
            }
        }
        return cmd;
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
        const wp = mapmod.cellCenter(b.path[b.path_i]);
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

    if (moving) {
        const fwd = m.dirFromAngles(a.yaw, 0);
        const right = m.rightFromYaw(a.yaw);
        cmd.forward = move_dir.dot(fwd);
        cmd.right = move_dir.dot(right);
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

    // --- look
    const turn = s.turn_rate * 0.6;
    if (b.noise_t > 0) {
        const to = b.noise_pos.sub(a.eye());
        turnToward(a.yaw, a.pitch, m.yawFromDir(to), m.pitchFromDir(to), turn * 1.5, dt, &cmd);
    } else if (moving) {
        turnToward(a.yaw, a.pitch, m.yawFromDir(move_dir), 0, turn, dt, &cmd);
    } else {
        const to = b.watch.add(.{ .y = 1.5 }).sub(a.eye());
        const sweep = @sin(g.time * 0.6 + b.look_phase) * 0.35;
        turnToward(a.yaw, a.pitch, m.yawFromDir(to) + sweep, m.pitchFromDir(to), turn, dt, &cmd);
    }
    // keep yaw consistent with the move direction computed above
    if (moving) {
        const fwd = m.dirFromAngles(cmd.yaw, 0);
        const right = m.rightFromYaw(cmd.yaw);
        cmd.forward = move_dir.dot(fwd);
        cmd.right = move_dir.dot(right);
    }

    if (a.mag[si] < w.mag / 3 and a.reserve[si] > 0) cmd.reload = true;
    return cmd;
}
