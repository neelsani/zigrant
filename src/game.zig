//! Platform-independent game simulation: rounds, economy, movement,
//! shooting, abilities, the charge. No rendering or windowing here, so the
//! same code can later run on a dedicated server.
const std = @import("std");
const m = @import("math.zig");
const mapmod = @import("map.zig");
const wpn = @import("weapons.zig");
const bots = @import("bots.zig");

const Vec3 = m.Vec3;
const Aabb = m.Aabb;
const Map = mapmod.Map;
const Cell = mapmod.Cell;
const WeaponId = wpn.WeaponId;
const Slot = wpn.Slot;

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

pub const Difficulty = enum { easy, normal, hard };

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
pub const MAX_CREDITS: u32 = 9000;

pub const RUN_SPEED: f32 = 6.75;
pub const WALK_SPEED: f32 = 3.6;
pub const CROUCH_SPEED: f32 = 2.6;
pub const GRAVITY: f32 = 18;
pub const JUMP_VEL: f32 = 6.6;
pub const HALF_W: f32 = 0.3;
pub const STAND_H: f32 = 1.8;
pub const CROUCH_H: f32 = 1.2;
pub const SMOKE_RADIUS: f32 = 3.6;
pub const SMOKE_DURATION: f32 = 14;
pub const EXPLOSION_RADIUS: f32 = 14;

/// Input for one agent for one tick. Produced by local input or bot AI;
/// a network client would send these to a server.
pub const Cmd = struct {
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
    switch_slot: ?Slot = null,
    smoke: bool = false,
    flash: bool = false,
    dash: bool = false,
};

pub const Agent = struct {
    name: []const u8 = "",
    squad: u1 = 0,
    team: Team = .attack,
    is_player: bool = false,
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
    mag: [2]u16 = .{ 0, 0 },
    reserve: [2]u16 = .{ 0, 0 },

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
    death_t: f32 = 0,

    use_t: f32 = 0,
    step_t: f32 = 0,
    spotted_t: f32 = 0,

    bot: bots.Bot = .{},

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

pub const Phase = enum { buy, action, planted, round_end, match_end };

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

pub const ProjectileKind = enum { smoke, flash };

pub const Projectile = struct {
    kind: ProjectileKind,
    pos: Vec3,
    vel: Vec3,
    t: f32,
    owner: u8,
};

pub const EventKind = enum {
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
    round_win,
    round_loss,
    buy,
    deny,
    dash,
    throw,
};

pub const Event = struct {
    kind: EventKind,
    pos: Vec3 = .zero,
    end: Vec3 = .zero,
    normal: Vec3 = .zero,
    agent: u8 = 0,
    other: u8 = 0,
    weapon: WeaponId = .sting,
    head: bool = false,
};

pub const KillEntry = struct {
    killer: u8,
    victim: u8,
    weapon: WeaponId,
    head: bool,
    t: f32,
};

pub const Game = struct {
    map: Map,
    agents: [MAX_AGENTS]Agent = @splat(.{}),
    num_agents: usize = 0,
    player: u8 = 0,
    difficulty: Difficulty = .normal,
    /// Debug: the player's agent is driven by the bot AI.
    autopilot: bool = false,

    phase: Phase = .buy,
    phase_t: f32 = BUY_TIME,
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

    smokes: [16]Smoke = undefined,
    num_smokes: usize = 0,
    projectiles: [16]Projectile = undefined,
    num_projectiles: usize = 0,

    events: [256]Event = undefined,
    num_events: usize = 0,
    feed: [6]KillEntry = undefined,
    num_feed: usize = 0,

    message: [64]u8 = undefined,
    message_len: usize = 0,
    message_t: f32 = 0,

    spectate: u8 = 0,
    rng: std.Random.DefaultPrng,

    pub fn init(seed: u64, difficulty: Difficulty) Game {
        var g: Game = .{ .map = Map.init(), .rng = .init(seed), .difficulty = difficulty };
        const names = [_][]const u8{ "You", "Kestrel", "Moth", "Basalt", "Juniper", "Vex", "Cinder", "Halcyon", "Rook", "Sable" };
        g.num_agents = MAX_AGENTS;
        for (0..MAX_AGENTS) |i| {
            const a = &g.agents[i];
            a.* = .{};
            a.name = names[i];
            a.squad = if (i < TEAM_SIZE) 0 else 1;
            a.team = if (i < TEAM_SIZE) .attack else .defend;
            a.is_player = i == 0;
            a.credits = 800;
        }
        g.player = 0;
        g.startRound(true);
        return g;
    }

    pub fn random(g: *Game) std.Random {
        return g.rng.random();
    }

    pub fn emit(g: *Game, e: Event) void {
        if (g.num_events < g.events.len) {
            g.events[g.num_events] = e;
            g.num_events += 1;
        }
    }

    pub fn setMessage(g: *Game, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&g.message, fmt, args) catch g.message[0..0];
        g.message_len = s.len;
        g.message_t = 3.0;
    }

    pub fn messageText(g: *const Game) []const u8 {
        return g.message[0..g.message_len];
    }

    pub fn playerAgent(g: *Game) *Agent {
        return &g.agents[g.player];
    }

    pub fn playerTeam(g: *const Game) Team {
        return g.agents[g.player].team;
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
        g.phase_t = BUY_TIME;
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
            a.alive = true;
            a.hp = 100;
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
            a.spotted_t = 0;
            const ti: usize = @intFromEnum(a.team);
            // pick a spawn cell not adjacent to a crate
            var cell = spawn_cells[ti][used[ti] % spawn_n[ti]];
            used[ti] += 1;
            while (!mapmod.walkable(cell)) {
                cell = spawn_cells[ti][used[ti] % spawn_n[ti]];
                used[ti] += 1;
            }
            a.pos = mapmod.cellCenter(cell);
            // face the enemy side
            a.yaw = if (a.team == .attack) 0 else std.math.pi;
            a.pitch = 0;
            bots.resetForRound(g, @intCast(i));
        }

        // Give the charge to the player when attacking, else a random attacker.
        var carrier: u8 = 0;
        if (g.agents[g.player].team == .attack) {
            carrier = g.player;
        } else {
            var cands: [TEAM_SIZE]u8 = undefined;
            var n: usize = 0;
            for (g.agents[0..g.num_agents], 0..) |a, i| {
                if (a.team == .attack and n < cands.len) {
                    cands[n] = @intCast(i);
                    n += 1;
                }
            }
            carrier = cands[r.uintLessThan(usize, n)];
        }
        g.charge = .{ .carried = carrier };
        bots.assignRoles(g);
        g.spectate = g.player;
        g.setMessage("ROUND {d}  -  {s}", .{ g.round, if (g.playerTeam() == .attack) "ATTACK" else "DEFEND" });
    }

    fn endRound(g: *Game, winner: Team, comptime reason: []const u8) void {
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
        g.phase_t = END_TIME;
        const pw = g.agents[g.player].squad == ws;
        g.emit(.{ .kind = if (pw) .round_win else .round_loss });
        g.setMessage("{s}  -  " ++ reason, .{if (pw) "ROUND WON" else "ROUND LOST"});
    }

    fn nextRound(g: *Game) void {
        if (g.score[0] >= ROUNDS_TO_WIN or g.score[1] >= ROUNDS_TO_WIN) {
            g.phase = .match_end;
            g.phase_t = 0;
            const won = g.score[g.agents[g.player].squad] >= ROUNDS_TO_WIN;
            g.setMessage("{s}", .{if (won) "VICTORY" else "DEFEAT"});
            g.message_t = 1e9;
            return;
        }
        var reset = false;
        if (g.round == HALF_ROUNDS) {
            // halftime: swap sides, reset economy
            for (g.agents[0..g.num_agents]) |*a| {
                a.team = a.team.other();
                a.credits = 800;
            }
            g.loss_streak = .{ 0, 0 };
            reset = true;
        }
        g.round += 1;
        g.startRound(reset);
        if (reset) g.setMessage("SWITCHING SIDES  -  ROUND {d}", .{g.round});
    }

    // ------------------------------------------------------------------
    // Main update

    pub fn update(g: *Game, dt: f32, player_cmd: Cmd) void {
        g.time += dt;
        if (g.message_t > 0) g.message_t -= dt;
        for (g.feed[0..g.num_feed]) |*f| f.t -= dt;
        while (g.num_feed > 0 and g.feed[0].t <= 0) {
            std.mem.copyForwards(KillEntry, g.feed[0 .. g.num_feed - 1], g.feed[1..g.num_feed]);
            g.num_feed -= 1;
        }
        if (g.phase == .match_end) return;

        g.phase_t -= dt;
        switch (g.phase) {
            .buy => if (g.phase_t <= 0) {
                g.phase = .action;
                g.phase_t = ROUND_TIME;
                g.setMessage("GO!", .{});
            },
            .action => if (g.phase_t <= 0) g.endRound(.defend, "TIME EXPIRED"),
            .planted => {
                g.beep_t -= dt;
                if (g.beep_t <= 0) {
                    g.beep_t = if (g.phase_t < 5) 0.2 else if (g.phase_t < 15) 0.5 else 1.0;
                    g.emit(.{ .kind = .plant_beep, .pos = g.chargePos() orelse .zero });
                }
                if (g.phase_t <= 0) g.detonate();
            },
            .round_end => if (g.phase_t <= 0) g.nextRound(),
            .match_end => {},
        }

        for (0..g.num_agents) |i| {
            const a = &g.agents[i];
            if (!a.alive) {
                a.death_t += dt;
                continue;
            }
            const cmd = if (a.is_player and !g.autopilot) player_cmd else bots.think(g, @intCast(i), dt);
            g.simulateAgent(@intCast(i), cmd, dt);
        }

        g.updateProjectiles(dt);
        g.updateSmokes(dt);
        g.updateSpotting(dt);
        g.checkWin();

        // spectate a living teammate when the player is dead
        if (!g.agents[g.player].alive) {
            const s = &g.agents[g.spectate];
            if (!s.alive or s.team != g.playerTeam()) g.cycleSpectate();
        } else g.spectate = g.player;
    }

    pub fn cycleSpectate(g: *Game) void {
        const t = g.playerTeam();
        var i: usize = 1;
        while (i <= g.num_agents) : (i += 1) {
            const k: u8 = @intCast((g.spectate + i) % g.num_agents);
            if (g.agents[k].alive and g.agents[k].team == t) {
                g.spectate = k;
                return;
            }
        }
        g.spectate = g.player;
    }

    fn checkWin(g: *Game) void {
        if (g.phase != .action and g.phase != .planted) return;
        const att = g.teamAlive(.attack);
        const def = g.teamAlive(.defend);
        if (def == 0) {
            g.endRound(.attack, "ELIMINATION");
        } else if (att == 0 and g.phase == .action) {
            g.endRound(.defend, "ELIMINATION");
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
        g.endRound(.attack, "CHARGE DETONATED");
    }

    // ------------------------------------------------------------------
    // Economy

    pub fn buy(g: *Game, idx: u8, item: wpn.ShopItem) bool {
        if (g.phase != .buy) return false;
        const a = &g.agents[idx];
        const price = wpn.shopPrice(item);
        if (a.credits < price) {
            if (a.is_player) g.emit(.{ .kind = .deny });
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
        if (a.is_player) g.emit(.{ .kind = .buy });
        return true;
    }

    // ------------------------------------------------------------------
    // Agent simulation

    fn simulateAgent(g: *Game, idx: u8, cmd_in: Cmd, dt: f32) void {
        const a = &g.agents[idx];
        var cmd = cmd_in;

        a.yaw = m.wrapAngle(cmd.yaw);
        a.pitch = m.clamp(cmd.pitch, -1.5, 1.5);
        if (a.blind_t > 0) a.blind_t -= dt;
        if (a.muzzle_t > 0) a.muzzle_t -= dt;
        if (a.spotted_t > 0) a.spotted_t -= dt;

        // planting / defusing roots the agent
        const using = g.updateUse(idx, cmd, dt);
        if (using) {
            cmd.forward = 0;
            cmd.right = 0;
            cmd.jump = false;
            cmd.fire = false;
        }

        // --- movement
        a.crouch = m.approach(a.crouch, if (cmd.crouch) 1.0 else 0.0, dt * 6);
        const w = wpn.get(a.weapon());
        var max_speed: f32 = RUN_SPEED * w.speed_mult;
        if (cmd.walk) max_speed = WALK_SPEED;
        if (a.crouch > 0.5) max_speed = CROUCH_SPEED;
        if (a.scoped and w.zoom_fov > 0) max_speed = @min(max_speed, 2.8);

        const fwd = m.dirFromAngles(a.yaw, 0);
        const right = m.rightFromYaw(a.yaw);
        var wish = fwd.scale(cmd.forward).add(right.scale(cmd.right));
        if (wish.len() > 1) wish = wish.norm();
        const target_vel = wish.scale(max_speed);

        if (a.dash_t > 0) {
            a.dash_t -= dt;
        } else {
            const accel: f32 = if (a.on_ground) 60 else 9;
            const decel: f32 = if (a.on_ground) 45 else 2;
            const rate = if (wish.len() > 0.01) accel else decel;
            var hv = Vec3{ .x = a.vel.x, .z = a.vel.z };
            const diff = target_vel.sub(hv);
            const dl = diff.len();
            const step = rate * dt;
            if (dl <= step) hv = target_vel else hv = hv.add(diff.scale(step / dl));
            a.vel.x = hv.x;
            a.vel.z = hv.z;
        }

        if (cmd.dash and a.dash > 0 and g.phase != .buy) {
            a.dash -= 1;
            a.dash_t = 0.17;
            const d = if (wish.len() > 0.01) wish.norm() else fwd;
            a.vel = d.scale(17);
            a.vel.y = 0.5;
            g.emit(.{ .kind = .dash, .pos = a.pos, .agent = idx });
        }

        if (cmd.jump and a.on_ground and a.crouch < 0.5) {
            a.vel.y = JUMP_VEL;
            a.on_ground = false;
        }
        if (a.dash_t <= 0) a.vel.y -= GRAVITY * dt;

        const old_pos = a.pos;
        const res = g.map.moveBody(&a.pos, &a.vel, HALF_W, a.height(), dt);
        a.on_ground = res.on_ground;

        // spawn barriers during the buy phase
        if (g.phase == .buy and !insideSpawn(a.pos, a.team)) {
            a.pos.x = old_pos.x;
            a.pos.z = old_pos.z;
            a.vel.x = 0;
            a.vel.z = 0;
        }

        // footsteps make noise when running
        const hspeed = a.vel.lenXZ();
        if (a.on_ground and hspeed > 4.2 and a.crouch < 0.5) {
            a.step_t -= dt;
            if (a.step_t <= 0) {
                a.step_t = 0.36;
                g.emit(.{ .kind = .footstep, .pos = a.pos, .agent = idx });
                bots.hearNoise(g, idx, a.pos, 20);
            }
        } else a.step_t = @min(a.step_t, 0.1);

        // charge pickup
        if (a.team == .attack) switch (g.charge) {
            .dropped => |p| if (a.pos.dist(p) < 1.3) {
                g.charge = .{ .carried = idx };
                if (a.is_player) g.setMessage("You picked up the charge", .{});
            },
            .carried => |c| if (c == idx and cmd.drop_charge and g.phase != .planted) {
                g.charge = .{ .dropped = a.pos };
            },
            else => {},
        };

        g.updateWeapon(idx, cmd, dt, hspeed);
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
                        g.emit(.{ .kind = .planted, .pos = a.pos, .agent = idx });
                        g.setMessage("CHARGE PLANTED AT {s}", .{if (mapmod.siteAt(a.pos).? == .a) "A" else "B"});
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
                            g.endRound(.defend, "CHARGE DEFUSED");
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

    fn updateWeapon(g: *Game, idx: u8, cmd: Cmd, dt: f32, hspeed: f32) void {
        const a = &g.agents[idx];
        if (a.fire_cd > 0) a.fire_cd -= dt;

        if (cmd.switch_slot) |s| {
            if (s != a.slot and (s == .secondary or a.primary != null)) {
                a.slot = s;
                a.switch_t = 0.6;
                a.reload_t = 0;
                a.scoped = false;
                a.spray = 0;
            }
        }
        if (a.switch_t > 0) a.switch_t -= dt;

        const wid = a.weapon();
        const w = wpn.get(wid);
        const si = a.slotIndex();

        // reload
        if (a.reload_t > 0) {
            a.reload_t -= dt;
            if (a.reload_t <= 0) {
                const need = w.mag - a.mag[si];
                const take = @min(need, a.reserve[si]);
                a.mag[si] += take;
                a.reserve[si] -= take;
                a.reload_t = 0;
            }
        } else if ((cmd.reload or (a.mag[si] == 0 and cmd.fire)) and a.mag[si] < w.mag and a.reserve[si] > 0 and a.switch_t <= 0) {
            a.reload_t = w.reload_time;
            a.scoped = false;
            g.emit(.{ .kind = .reload, .pos = a.pos, .agent = idx });
        }

        a.scoped = cmd.scope and a.reload_t <= 0 and a.switch_t <= 0;

        const trigger = if (w.automatic) cmd.fire else (cmd.fire and !a.prev_fire);
        a.prev_fire = cmd.fire;
        const can_fire = a.fire_cd <= 0 and a.reload_t <= 0 and a.switch_t <= 0 and a.mag[si] > 0 and
            g.phase != .buy and a.blind_t < 1.5;

        if (trigger and can_fire) {
            a.fire_cd = w.interval;
            a.mag[si] -= 1;
            a.muzzle_t = 0.05;

            var spread = if (w.zoom_fov > 0 and a.scoped) w.scoped_spread else w.spread;
            if (w.zoom_fov == 0 and a.scoped) spread *= 0.8;
            spread += w.move_spread * m.clamp((hspeed - 0.5) / (RUN_SPEED - 0.5), 0, 1);
            spread += @min(a.spray * w.spray_spread, w.max_spray_spread);
            if (!a.on_ground) spread += 0.12;
            if (a.crouch > 0.5) spread *= 0.85;

            const r = g.random();
            const base = a.aimDir();
            const right = m.rightFromYaw(a.yaw);
            const up = right.cross(base).norm();
            const phi = r.float(f32) * std.math.tau;
            const rad = spread * @sqrt(r.float(f32));
            const dir = base.add(right.scale(@cos(phi) * rad)).add(up.scale(@sin(phi) * rad)).norm();

            g.fireHitscan(idx, a.eye(), dir, wid);

            a.spray += 1;
            a.recoil = @min(a.recoil + w.kick * (0.8 + 0.4 * r.float(f32)), 0.3);
            if (a.spray > 6) a.recoil_yaw += (r.float(f32) - 0.5) * w.kick * 1.2;
            a.recoil_yaw = m.clamp(a.recoil_yaw, -0.08, 0.08);
        } else if (!cmd.fire or a.mag[si] == 0) {
            // recovery
            const k = @exp(-dt * 7.0);
            a.recoil *= k;
            a.recoil_yaw *= k;
            a.spray = @max(0, a.spray - dt * 12);
        }
    }

    fn fireHitscan(g: *Game, idx: u8, origin: Vec3, dir: Vec3, wid: WeaponId) void {
        const w = wpn.get(wid);
        const max_range: f32 = 150;
        const world = g.map.raycast(origin, dir, max_range);
        var best_t: f32 = if (world) |h| h.t else max_range;
        var hit_agent: ?u8 = null;
        var hit_part: u2 = 0; // 0 head, 1 body, 2 leg
        const shooter = &g.agents[idx];
        for (g.agents[0..g.num_agents], 0..) |*v, vi| {
            if (vi == idx or !v.alive or v.team == shooter.team) continue;
            const boxes = [3]Aabb{ v.headBox(), v.bodyBox(), v.legBox() };
            for (boxes, 0..) |b, pi| {
                if (b.raycast(origin, dir, best_t)) |h| {
                    if (h.t < best_t) {
                        best_t = h.t;
                        hit_agent = @intCast(vi);
                        hit_part = @intCast(pi);
                    }
                }
            }
        }
        const end = origin.add(dir.scale(best_t));
        g.emit(.{ .kind = .shot, .pos = origin, .end = end, .agent = idx, .weapon = wid });
        bots.hearNoise(g, idx, origin, 45);
        if (hit_agent) |vi| {
            const dmg = switch (hit_part) {
                0 => w.dmg_head,
                1 => w.dmg_body,
                else => w.dmg_leg,
            };
            g.emit(.{ .kind = .hit, .pos = end, .agent = idx, .other = vi, .head = hit_part == 0 });
            g.damage(vi, idx, dmg, wid, hit_part == 0);
        } else if (world) |h| {
            g.emit(.{ .kind = .impact, .pos = end, .normal = h.normal, .agent = idx });
        }
    }

    pub fn damage(g: *Game, victim: u8, attacker: u8, amount: f32, wid: WeaponId, head: bool) void {
        const v = &g.agents[victim];
        if (!v.alive) return;
        const absorbed = @min(v.armor, amount * 0.66);
        v.armor -= absorbed;
        v.hp -= amount - absorbed;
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
            if (ka.team != v.team) {
                ka.kills += 1;
                ka.credits = @min(MAX_CREDITS, ka.credits + 200);
            }
            if (g.num_feed == g.feed.len) {
                std.mem.copyForwards(KillEntry, g.feed[0 .. g.feed.len - 1], g.feed[1..]);
                g.num_feed -= 1;
            }
            g.feed[g.num_feed] = .{ .killer = k, .victim = victim, .weapon = wid, .head = head, .t = 6 };
            g.num_feed += 1;
        }
        g.emit(.{ .kind = .kill, .pos = v.pos, .agent = killer orelse victim, .other = victim, .head = head });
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
                if (f.dot(to.scale(1.0 / d)) < 0.5) continue; // ~120 deg FOV
            }
            if (g.map.segmentBlocked(e, p)) continue;
            if (g.smokeBlocks(e, p)) continue;
            return true;
        }
        return false;
    }

    fn updateSpotting(g: *Game, dt: f32) void {
        _ = dt;
        // An enemy shows on the minimap while any member of the player's team sees them.
        const pt = g.playerTeam();
        for (0..g.num_agents) |ti| {
            const t = &g.agents[ti];
            if (!t.alive or t.team == pt) continue;
            for (0..g.num_agents) |vi| {
                const v = &g.agents[vi];
                if (!v.alive or v.team != pt) continue;
                if (g.canSee(@intCast(vi), @intCast(ti), true)) {
                    t.spotted_t = 0.5;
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

test "game init and run a few seconds" {
    var g = Game.init(1234, .normal);
    var t: f32 = 0;
    while (t < 60) : (t += 1.0 / 60.0) {
        g.update(1.0 / 60.0, .{ .yaw = g.agents[0].yaw });
        g.num_events = 0;
    }
    try std.testing.expect(g.round >= 1);
}

test "bots play full match without crashing" {
    var g = Game.init(42, .hard);
    // let the player be a bot-less dummy far away; just simulate a long time
    var t: f32 = 0;
    while (t < 60 * 20 and g.phase != .match_end) : (t += 1.0 / 30.0) {
        g.update(1.0 / 30.0, .{ .yaw = g.agents[0].yaw });
        g.num_events = 0;
    }
    try std.testing.expect(g.round > 1);
}
