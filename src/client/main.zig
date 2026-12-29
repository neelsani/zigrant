//! zigrant: game client.
//!
//!   zigrant                         title screen; click starts local practice
//!   zigrant --connect host[:port]   join a dedicated server
//!   options: --name NAME  --practice (skip title)  --autopilot (bot drives you)
const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const sgl = sokol.gl;
const sapp = sokol.app;
const sglue = sokol.glue;
const sdtx = sokol.debugtext;
const slog = sokol.log;

const shared = @import("shared");
const server_lib = @import("server");
/// Re-exported for the generated shader module (`@import("root").math`).
pub const math = shared.math;
const m = math;
const game = shared.game;
const wpn = shared.weapons;
const mapmod = shared.map;
const udp = shared.net.udp;
const proto = shared.net.protocol;
const render = @import("render.zig");
const hud = @import("hud.zig");
const audio = @import("audio.zig");
const NetClient = @import("net_client.zig").NetClient;

const Vec3 = m.Vec3;

const BASE_HFOV: f32 = 100;
const BASE_SENS: f32 = 0.0022;

const Mode = enum { title, practice, remote };

const state = struct {
    var io: std.Io = undefined;
    var mode: Mode = .title;
    var connect_addr: ?udp.Address = null;
    var name_buf: [16]u8 = undefined;
    var name_len: usize = 0;
    var autopilot = false;
    var autostart = false;

    var local: server_lib.LocalServer = undefined;
    var local_running = false;
    var net: NetClient = undefined;
    var net_active = false;

    var r: render.Renderer = .{};
    var ui: hud.UiState = .{};
    var pass_action: sg.PassAction = .{};
    var perf: bool = false;
    var renderer_ready = false;
    /// placeholder world for the title screen
    var title_world: game.Game = undefined;

    var keys: [512]bool = @splat(false);
    var pressed: [512]bool = @splat(false);
    var mouse_l = false;
    var mouse_r = false;
    var mouse_l_pressed = false;
    var mouse_dx: f32 = 0;
    var mouse_dy: f32 = 0;

    var yaw: f32 = 0;
    var pitch: f32 = 0;
    var bob: f32 = 0;
    var time: f32 = 0;
    var spectate: u8 = 0;
    var last_round: u32 = 0;
    var last_phase: game.Phase = .buy;
    var was_alive = true;
    var rng: std.Random.DefaultPrng = .init(1);

    var feed: [6]hud.FeedEntry = undefined;
    var num_feed: usize = 0;
    var msg_buf: [96]u8 = undefined;
    var msg_len: usize = 0;
    var msg_t: f32 = 0;
    var status_buf: [96]u8 = undefined;
    var status_len: usize = 0;
};

fn key(k: sapp.Keycode) bool {
    return state.keys[@intCast(@intFromEnum(k))];
}

fn keyPressed(k: sapp.Keycode) bool {
    return state.pressed[@intCast(@intFromEnum(k))];
}

fn setMessage(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&state.msg_buf, fmt, args) catch state.msg_buf[0..0];
    state.msg_len = s.len;
    state.msg_t = 3;
}

fn setStatus(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&state.status_buf, fmt, args) catch state.status_buf[0..0];
    state.status_len = s.len;
}

// ---------------------------------------------------------------------------
// session management

fn startSession() void {
    stopSession();
    const addr: udp.Address = blk: {
        if (state.connect_addr) |a| {
            state.mode = .remote;
            break :blk a;
        }
        state.mode = .practice;
        state.local.start(.{
            .port = 0,
            .difficulty = state.ui.difficulty,
            .seed = @truncate(@as(u128, @bitCast(@as(i128, udp.nowNs(state.io))))),
        }) catch |e| {
            setStatus("Failed to start local server: {s}", .{@errorName(e)});
            return;
        };
        state.local_running = true;
        break :blk udp.loopback(state.local.server.port());
    };
    state.net.init(state.io, addr, state.name_buf[0..state.name_len], state.autopilot) catch |e| {
        setStatus("Network error: {s}", .{@errorName(e)});
        return;
    };
    state.net_active = true;
    state.num_feed = 0;
    state.last_round = 0;
    setStatus("Connecting...", .{});
    state.r.num_tracers = 0;
    state.r.num_sparks = 0;
    state.r.num_bursts = 0;
}

fn stopSession() void {
    if (state.net_active) {
        state.net.deinit();
        state.net_active = false;
    }
    if (state.local_running) {
        state.local.shutdown();
        state.local_running = false;
    }
}

// ---------------------------------------------------------------------------

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

export fn init() void {
    sg.setup(.{
        .environment = sglue.environment(),
        .logger = .{ .func = slog.func },
    });
    sgl.setup(.{
        .max_vertices = 1 << 17,
        .max_commands = 1 << 14,
        .logger = .{ .func = slog.func },
    });
    sdtx.setup(.{
        .fonts = init: {
            var f: [8]sdtx.FontDesc = @splat(.{});
            f[0] = sdtx.fontKc854();
            break :init f;
        },
        .context = .{ .char_buf_size = 1 << 14 },
        .logger = .{ .func = slog.func },
    });
    audio.init();
    hud.init();

    // the renderer only needs the static map geometry
    const map = mapmod.Map.init();
    state.r.init(&map);
    state.renderer_ready = true;
    state.title_world = game.Game.init(0, .normal);
    setupTitleLineup(&state.title_world);

    state.pass_action.colors[0] = .{
        .load_action = .CLEAR,
        .clear_value = .{ .r = 0.62, .g = 0.7, .b = 0.8, .a = 1 },
    };

    if (state.autostart or state.connect_addr != null) {
        state.ui.started = true;
        startSession();
        if (!state.autopilot) sapp.lockMouse(true);
    }
}

const TITLE_X: f32 = -24;
const TITLE_Z: f32 = -22;

fn setupTitleLineup(g: *game.Game) void {
    const loadout = [_]wpn.WeaponId{ .hornet, .warden, .longshot, .warden, .brawler };
    g.num_agents = loadout.len;
    for (loadout, 0..) |w, i| {
        const a = &g.agents[i];
        const fi: f32 = @floatFromInt(i);
        a.alive = true;
        a.team = if (i % 2 == 1) .defend else .attack;
        a.pos = .{ .x = TITLE_X - 3.6 + fi * 1.7, .y = 0, .z = TITLE_Z - @abs(fi - 2) * 0.45 };
        a.vel = .zero;
        a.yaw = std.math.pi + (2 - fi) * 0.12;
        a.pitch = -0.08 - 0.05 * @abs(fi - 2);
        a.crouch = if (i == 4) 0.6 else 0;
        a.on_ground = true;
        if (w == .brawler) {
            a.primary = null;
            a.secondary = w;
            a.slot = .secondary;
        } else {
            a.primary = w;
            a.slot = .primary;
        }
    }
}

/// Logs average frame time every few seconds when ZIGRANT_PERF is set.
fn perfSample(dt: f32) void {
    const S = struct {
        var acc: f32 = 0;
        var n: u32 = 0;
        var worst: f32 = 0;
    };
    if (!state.perf) return;
    S.acc += dt;
    S.n += 1;
    S.worst = @max(S.worst, dt);
    if (S.acc >= 5) {
        const avg = S.acc / @as(f32, @floatFromInt(S.n));
        std.log.info("perf: {d:.2} ms avg ({d:.0} fps), worst {d:.2} ms, {d}x{d}", .{ avg * 1000, 1 / avg, S.worst * 1000, sapp.width(), sapp.height() });
        S.acc = 0;
        S.n = 0;
        S.worst = 0;
    }
}

fn spatial(pos: Vec3, eye: Vec3, yaw: f32) struct { gain: f32, pan: f32 } {
    const to = pos.sub(eye);
    const d = to.len();
    const gain = 1.0 / (1.0 + d * 0.09);
    const pan = if (d > 0.5) to.scale(1 / d).dot(m.rightFromYaw(yaw)) * 0.8 else 0;
    return .{ .gain = gain, .pan = pan };
}

fn shotSound(w: wpn.WeaponId) audio.Sound {
    return switch (w) {
        .sting => .shot_pistol,
        .brawler => .shot_heavy,
        .hornet => .shot_smg,
        .warden => .shot_rifle,
        .longshot => .shot_sniper,
    };
}

fn pushFeed(e: hud.FeedEntry) void {
    if (state.num_feed == state.feed.len) {
        std.mem.copyForwards(hud.FeedEntry, state.feed[0 .. state.feed.len - 1], state.feed[1..]);
        state.num_feed -= 1;
    }
    state.feed[state.num_feed] = e;
    state.num_feed += 1;
}

/// The muzzle position of the local viewmodel, for tracers.
fn localMuzzle(a: *const game.Agent) Vec3 {
    const f = m.dirFromAngles(a.yaw, a.pitch);
    return a.eye().add(m.rightFromYaw(a.yaw).scale(0.17)).add(.{ .y = -0.13 }).add(f.scale(0.6));
}

/// Instant local feedback for a predicted shot (server confirms hits).
fn predictedShot(shot: game.Shot) void {
    const g = &state.net.world;
    const a = &g.agents[state.net.agent];
    const hit = g.map.raycast(shot.origin, shot.dir, 150);
    const t = if (hit) |h| h.t else 150;
    const end = shot.origin.add(shot.dir.scale(t));
    state.r.addTracer(localMuzzle(a), end, true);
    if (hit) |h| state.r.addSparks(end, h.normal, 5, .{ 0.9, 0.85, 0.6 }, state.rng.random());
    audio.play(shotSound(shot.weapon), 0.7, 0);
}

fn handleEvents(events: []const game.Event, eye: Vec3, yaw: f32) void {
    const g = &state.net.world;
    const me = state.net.agent;
    const my_team = g.agents[me].team;
    const rnd = state.rng.random();
    const predicted_self = !state.autopilot;
    for (events) |e| {
        const sp = spatial(e.pos, eye, yaw);
        const mine = e.agent == me;
        switch (e.kind) {
            .shot => {
                if (mine and predicted_self) continue; // already shown locally
                const a = &g.agents[e.agent];
                const start = if (mine) localMuzzle(a) else e.pos;
                state.r.addTracer(start, e.end, mine);
                audio.play(shotSound(e.weapon), if (mine) 0.7 else sp.gain * 0.9, if (mine) 0 else sp.pan);
            },
            .impact => if (!(mine and predicted_self)) state.r.addSparks(e.pos, e.normal, 5, .{ 0.9, 0.85, 0.6 }, rnd),
            .hit => {
                state.r.addSparks(e.pos, .up, 7, .{ 0.85, 0.1, 0.1 }, rnd);
                if (mine) {
                    state.ui.hitmarker_t = 0.15;
                    state.ui.hitmarker_head = e.head;
                    audio.play(if (e.head) .hit_head else .hit_body, 0.6, 0);
                }
                if (e.other == me) state.ui.damage_t = 0.6;
            },
            .kill => {
                if (e.extra == 0) pushFeed(.{ .killer = e.agent, .victim = e.other, .weapon = e.weapon, .head = e.head, .t = 6 });
                if (mine and e.other != me) audio.play(.kill, 0.6, 0);
            },
            .footstep => if (!mine) audio.play(.step, sp.gain * 0.9, sp.pan) else audio.play(.step, 0.18, 0),
            .reload => if (mine) audio.play(.reload, 0.5, 0),
            .plant_beep => audio.play(.beep, @max(sp.gain, 0.15), sp.pan),
            .planted => {
                audio.play(.planted, 0.7, 0);
                setMessage("CHARGE PLANTED AT {s}", .{if (e.extra == 0) "A" else "B"});
            },
            .defused => {
                audio.play(.defused, 0.7, 0);
                setMessage("CHARGE DEFUSED", .{});
            },
            .explosion => {
                state.r.addBurst(e.pos, true);
                audio.play(.explosion, 1.0, sp.pan);
            },
            .flash_pop => {
                state.r.addBurst(e.pos, false);
                audio.play(.flash, sp.gain, sp.pan);
            },
            .smoke_pop => audio.play(.smoke, sp.gain, sp.pan),
            .round_start => {
                if (e.extra2 != 0 and e.extra > 1) {
                    setMessage("SWITCHING SIDES  -  ROUND {d}", .{e.extra});
                } else setMessage("ROUND {d}  -  {s}", .{ e.extra, if (my_team == .attack) "ATTACK" else "DEFEND" });
                state.num_feed = 0;
            },
            .round_end => {
                const won = @as(game.Team, @enumFromInt(e.extra)) == my_team;
                const reason: []const u8 = switch (@as(game.RoundEndReason, @enumFromInt(@min(e.extra2, 3)))) {
                    .elimination => "ELIMINATION",
                    .time => "TIME EXPIRED",
                    .detonated => "CHARGE DETONATED",
                    .defused => "CHARGE DEFUSED",
                };
                setMessage("{s}  -  {s}", .{ if (won) "ROUND WON" else "ROUND LOST", reason });
                audio.play(if (won) .win else .loss, 0.6, 0);
            },
            .match_end => {
                const won = e.extra == g.agents[me].squad;
                setMessage("{s}", .{if (won) "VICTORY" else "DEFEAT"});
                state.msg_t = 12;
            },
            .buy => if (mine) audio.play(.buy, 0.5, 0),
            .deny => if (mine) audio.play(.deny, 0.5, 0),
            .dash => audio.play(.dash, if (mine) 0.6 else sp.gain * 0.8, if (mine) 0 else sp.pan),
            .charge_pickup => if (mine) setMessage("You picked up the charge", .{}),
            .throw => {},
        }
    }
}

fn buildCmd() game.Cmd {
    const g = &state.net.world;
    var cmd: game.Cmd = .{ .yaw = state.yaw, .pitch = state.pitch };
    if (state.ui.paused) return cmd;
    if (key(.W)) cmd.forward += 1;
    if (key(.S)) cmd.forward -= 1;
    if (key(.D)) cmd.right += 1;
    if (key(.A)) cmd.right -= 1;
    cmd.jump = keyPressed(.SPACE);
    cmd.walk = key(.LEFT_SHIFT);
    cmd.crouch = key(.LEFT_CONTROL);
    cmd.use = key(.F);
    cmd.reload = keyPressed(.R);
    cmd.drop_charge = keyPressed(.G);
    cmd.smoke = keyPressed(.Q);
    cmd.flash = keyPressed(.E);
    cmd.dash = keyPressed(.C);

    const shop_open = state.ui.buy_open and g.phase == .buy;
    if (shop_open) {
        const digits = [_]sapp.Keycode{ ._1, ._2, ._3, ._4, ._5, ._6, ._7, ._8, ._9 };
        for (digits, 0..) |d, i| {
            if (keyPressed(d) and i < wpn.shop.len) cmd.buy = @intCast(i);
        }
    } else {
        cmd.fire = state.mouse_l;
        cmd.scope = state.mouse_r;
        if (keyPressed(._1)) cmd.switch_slot = .primary;
        if (keyPressed(._2)) cmd.switch_slot = .secondary;
    }
    return cmd;
}

fn clearEdges() void {
    state.pressed = @splat(false);
    state.mouse_l_pressed = false;
}

fn cycleSpectate() void {
    const g = &state.net.world;
    const t = g.agents[state.net.agent].team;
    var i: usize = 1;
    while (i <= g.num_agents) : (i += 1) {
        const k: u8 = @intCast((state.spectate + i) % g.num_agents);
        if (g.agents[k].alive and g.agents[k].team == t) {
            state.spectate = k;
            return;
        }
    }
    state.spectate = state.net.agent;
}

export fn frame() void {
    const frame_dt: f64 = @min(sapp.frameDuration(), 0.1);
    const dt: f32 = @floatCast(frame_dt);
    const ui = &state.ui;
    state.time += dt;
    if (state.msg_t > 0) state.msg_t -= dt;
    for (state.feed[0..state.num_feed]) |*f| f.t -= dt;
    while (state.num_feed > 0 and state.feed[0].t <= 0) {
        std.mem.copyForwards(hud.FeedEntry, state.feed[0 .. state.num_feed - 1], state.feed[1..state.num_feed]);
        state.num_feed -= 1;
    }

    if (!ui.started) {
        if (keyPressed(.LEFT)) ui.difficulty = switch (ui.difficulty) {
            .easy => .hard,
            .normal => .easy,
            .hard => .normal,
        };
        if (keyPressed(.RIGHT)) ui.difficulty = switch (ui.difficulty) {
            .easy => .normal,
            .normal => .hard,
            .hard => .easy,
        };
    }
    if (ui.paused) {
        if (keyPressed(.MINUS)) ui.sensitivity = @max(0.1, ui.sensitivity - 0.1);
        if (keyPressed(.EQUAL)) ui.sensitivity = @min(5, ui.sensitivity + 0.1);
        if (keyPressed(.Q)) sapp.requestQuit();
    }

    var eye: Vec3 = .zero;
    var yaw: f32 = 0;
    var pitch: f32 = 0;
    var have_view = false;
    var my_team: game.Team = .attack;

    if (state.net_active) {
        const net = &state.net;
        net.pump();
        switch (net.state) {
            .connecting => {},
            .connected => if (net.have_snapshot) {
                state.status_len = 0;
            },
            .rejected => setStatus("Server is full", .{}),
            .timed_out => setStatus("Connection lost - click to retry", .{}),
        }
        const g = &net.world;
        const me = &g.agents[net.agent];

        // mouse look (applied every frame for responsiveness)
        if (!ui.paused and net.have_snapshot) {
            const w = wpn.get(me.weapon());
            var zoom: f32 = 1;
            if (me.scoped) zoom = if (w.zoom_fov > 0) w.zoom_fov / 70.0 else 0.85;
            const sens = BASE_SENS * ui.sensitivity * zoom;
            state.yaw = m.wrapAngle(state.yaw + state.mouse_dx * sens);
            state.pitch = m.clamp(state.pitch - state.mouse_dy * sens, -1.5, 1.5);
        }

        if (!ui.paused) {
            if (keyPressed(.B)) ui.buy_open = !ui.buy_open;
            ui.scoreboard = key(.TAB);
        }
        if (g.phase != .buy) ui.buy_open = false;

        // fixed-rate simulation ticks
        const n = net.ticksDue(frame_dt);
        for (0..n) |_| {
            const out = net.tick(buildCmd());
            clearEdges(); // one-shot inputs go into the first tick only
            if (out.shot) |s| predictedShot(s);
            if (out.reload_started) audio.play(.reload, 0.5, 0);
        }

        net.interpolate(dt);

        if (net.have_snapshot) {
            // a new round (or first snapshot) resets the view direction
            if (g.round != state.last_round) {
                state.last_round = g.round;
                state.yaw = net.pred.yaw;
                state.pitch = net.pred.pitch;
                if (!me.alive) {
                    state.yaw = me.yaw;
                    state.pitch = me.pitch;
                }
            }
            if (g.phase == .action and state.last_phase == .buy) setMessage("GO!", .{});
            state.last_phase = g.phase;
            if (state.autopilot) {
                state.yaw = me.yaw;
                state.pitch = me.pitch;
            }
            if (me.alive) state.spectate = net.agent else if (!g.agents[state.spectate].alive or state.spectate == net.agent) cycleSpectate();
            if (state.mouse_l_pressed and !me.alive) cycleSpectate();
            if (me.alive and me.on_ground and me.vel.lenXZ() > 1) state.bob += dt * me.vel.lenXZ() * 1.6;
            if (me.hp < ui.last_hp and me.alive) ui.damage_t = 0.6;
            ui.last_hp = me.hp;

            const va = &g.agents[state.spectate];
            my_team = me.team;
            eye = va.eye();
            yaw = va.yaw;
            pitch = va.pitch;
            if (state.spectate == net.agent) {
                yaw = state.yaw + va.recoil_yaw * 0.5;
                pitch = state.pitch + va.recoil * 0.4;
                if (!va.alive) eye = va.pos.add(.{ .y = @max(0.3, 1.6 - va.death_t * 2) });
            }
            have_view = true;
            handleEvents(net.takeEvents(), eye, yaw);
        }
    }
    audio.update();

    // ---- rendering
    const aspect = sapp.widthf() / sapp.heightf();
    var vfov = 2 * std.math.atan(@tan(BASE_HFOV * std.math.pi / 360.0) / aspect) * 180 / std.math.pi;
    var view: render.Renderer.View = undefined;
    var hud_view: hud.View = .{
        .me = 0,
        .spectate = 0,
        .feed = state.feed[0..state.num_feed],
        .message = state.msg_buf[0..state.msg_len],
        .message_t = state.msg_t,
        .ping_ms = 0,
        .status = state.status_buf[0..state.status_len],
    };
    var world: *const game.Game = &state.title_world;
    if (have_view) {
        const g = &state.net.world;
        world = g;
        const va = &g.agents[state.spectate];
        const w = wpn.get(va.weapon());
        if (va.scoped and va.alive) vfov = if (w.zoom_fov > 0) w.zoom_fov else vfov * 0.85;
        view = .{
            .eye = eye,
            .yaw = yaw,
            .pitch = pitch,
            .fov_y = vfov,
            .aspect = aspect,
            .viewer = state.spectate,
            .show_viewmodel = va.alive,
            .bob = state.bob,
            .my_team = my_team,
            .time = state.time,
        };
        hud_view.me = state.net.agent;
        hud_view.spectate = state.spectate;
        hud_view.ping_ms = state.net.rtt_ms;
    } else {
        // title backdrop: slow camera drift in front of an operator lineup
        const t = state.time;
        const e = Vec3{ .x = TITLE_X + @sin(t * 0.13) * 1.4, .y = 1.45 + @sin(t * 0.21) * 0.08, .z = TITLE_Z + 6.2 + @sin(t * 0.09) * 0.4 };
        const to = (Vec3{ .x = TITLE_X - 0.9, .y = 1.15, .z = TITLE_Z }).sub(e).norm();
        view = .{
            .eye = e,
            .yaw = m.yawFromDir(to),
            .pitch = std.math.asin(to.y),
            .fov_y = 50,
            .aspect = aspect,
            .viewer = null,
            .show_viewmodel = false,
            .bob = 0,
            .my_team = .attack,
            .time = state.time,
        };
    }
    state.r.prepare(view, dt);
    // record all sokol-gl / debugtext geometry before any pass
    hud.draw(world, ui, &hud_view, dt);
    state.r.render(world, view, dt);
    sgl.drawLayer(1);
    sdtx.draw();
    sg.endPass();
    sg.commit();
    perfSample(dt);

    clearEdges();
    state.mouse_dx = 0;
    state.mouse_dy = 0;
}

export fn event(ev: [*c]const sapp.Event) void {
    const e = ev.*;
    const ui = &state.ui;
    switch (e.type) {
        .KEY_DOWN => {
            const k: usize = @intCast(@intFromEnum(e.key_code));
            if (k < state.keys.len) {
                if (!e.key_repeat) state.pressed[k] = true;
                state.keys[k] = true;
            }
            if (e.key_code == .ESCAPE and ui.started) {
                if (ui.buy_open) {
                    ui.buy_open = false;
                } else {
                    ui.paused = true;
                    sapp.lockMouse(false);
                }
            }
        },
        .KEY_UP => {
            const k: usize = @intCast(@intFromEnum(e.key_code));
            if (k < state.keys.len) state.keys[k] = false;
        },
        .MOUSE_DOWN => {
            if (!ui.started or (state.net_active and (state.net.state == .timed_out or state.net.state == .rejected))) {
                ui.started = true;
                startSession();
                sapp.lockMouse(true);
                return;
            }
            if (ui.paused or !sapp.mouseLocked()) {
                ui.paused = false;
                sapp.lockMouse(true);
                return;
            }
            switch (e.mouse_button) {
                .LEFT => {
                    state.mouse_l = true;
                    state.mouse_l_pressed = true;
                },
                .RIGHT => state.mouse_r = true,
                else => {},
            }
        },
        .MOUSE_UP => switch (e.mouse_button) {
            .LEFT => state.mouse_l = false,
            .RIGHT => state.mouse_r = false,
            else => {},
        },
        .MOUSE_MOVE => if (sapp.mouseLocked()) {
            state.mouse_dx += e.mouse_dx;
            state.mouse_dy += e.mouse_dy;
        },
        .UNFOCUSED => if (ui.started and !state.autopilot) {
            ui.paused = true;
            state.keys = @splat(false);
            state.mouse_l = false;
            state.mouse_r = false;
            sapp.lockMouse(false);
        },
        else => {},
    }
}

export fn cleanup() void {
    stopSession();
    audio.shutdown();
    sdtx.shutdown();
    sgl.shutdown();
    sg.shutdown();
}

pub fn main(init_: std.process.Init) !void {
    state.io = init_.io;
    const arena = init_.arena.allocator();
    const args = try init_.minimal.args.toSlice(arena);
    const default_name = "Player";
    @memcpy(state.name_buf[0..default_name.len], default_name);
    state.name_len = default_name.len;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--connect") and i + 1 < args.len) {
            i += 1;
            state.connect_addr = udp.parseAddress(args[i], proto.DEFAULT_PORT) catch {
                std.debug.print("invalid address '{s}'\n", .{args[i]});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, a, "--name") and i + 1 < args.len) {
            i += 1;
            state.name_len = @min(args[i].len, state.name_buf.len);
            @memcpy(state.name_buf[0..state.name_len], args[i][0..state.name_len]);
        } else if (std.mem.eql(u8, a, "--practice")) {
            state.autostart = true;
        } else if (std.mem.eql(u8, a, "--autopilot")) {
            state.autopilot = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print("usage: zigrant [--connect host[:port]] [--name NAME] [--practice] [--autopilot]\n", .{});
            return;
        }
    }
    if (getenv("ZIGRANT_AUTOSTART") != null) state.autostart = true;
    if (getenv("ZIGRANT_AUTOPILOT") != null) state.autopilot = true;
    if (getenv("ZIGRANT_PERF") != null) state.perf = true;

    sapp.run(.{
        .init_cb = init,
        .frame_cb = frame,
        .cleanup_cb = cleanup,
        .event_cb = event,
        .width = 1600,
        .height = 900,
        .sample_count = 1,
        .high_dpi = true,
        .icon = .{ .sokol_default = true },
        .window_title = "Zigrant",
        .logger = .{ .func = slog.func },
    });
}
