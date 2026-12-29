//! Zigrant: an original 5v5 tactical shooter written in Zig on top of sokol.
//! This file owns the window, input mapping and frame orchestration.
const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const sgl = sokol.gl;
const sapp = sokol.app;
const sglue = sokol.glue;
const sdtx = sokol.debugtext;
const slog = sokol.log;

/// Re-exported for the generated shader module (`@import("root").math`).
pub const math = @import("math.zig");
const m = math;
const game = @import("game.zig");
const render = @import("render.zig");
const hud = @import("hud.zig");
const audio = @import("audio.zig");
const wpn = @import("weapons.zig");

const Vec3 = m.Vec3;

extern "c" fn time(t: ?*i64) i64;
const c_time = time;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

const BASE_HFOV: f32 = 100;
const BASE_SENS: f32 = 0.0022;

const state = struct {
    var g: game.Game = undefined;
    var r: render.Renderer = .{};
    var ui: hud.UiState = .{};
    var pass_action: sg.PassAction = .{};

    var keys: [512]bool = @splat(false);
    var pressed: [512]bool = @splat(false);
    var mouse_l = false;
    var mouse_r = false;
    var mouse_dx: f32 = 0;
    var mouse_dy: f32 = 0;

    var yaw: f32 = 0;
    var pitch: f32 = 0;
    var bob: f32 = 0;
    var last_round: u32 = 0;
    var last_phase: game.Phase = .buy;
    var seed: u64 = 0;
    var autopilot = false;
    var rng: std.Random.DefaultPrng = .init(1);
};

fn key(k: sapp.Keycode) bool {
    return state.keys[@intCast(@intFromEnum(k))];
}

fn keyPressed(k: sapp.Keycode) bool {
    return state.pressed[@intCast(@intFromEnum(k))];
}

fn newMatch() void {
    state.seed +%= 0x9E3779B97F4A7C15;
    state.g = game.Game.init(state.seed, state.ui.difficulty);
    state.g.autopilot = state.autopilot;
    state.r.num_tracers = 0;
    state.r.num_sparks = 0;
    state.r.num_bursts = 0;
    syncView();
    state.last_round = state.g.round;
}

fn syncView() void {
    const p = state.g.playerAgent();
    state.yaw = p.yaw;
    state.pitch = p.pitch;
}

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

    state.seed = @bitCast(@as(i64, c_time(null)));
    state.rng = .init(state.seed);
    state.g = game.Game.init(state.seed, .normal);
    state.r.init(&state.g.map);

    // Dev convenience: ZIGRANT_AUTOSTART=1 skips the title screen.
    if (getenv("ZIGRANT_AUTOSTART") != null) {
        state.ui.started = true;
        newMatch();
    }
    // Dev: ZIGRANT_AUTOPILOT=1 lets the bot AI drive the player (for testing/visual checks).
    if (getenv("ZIGRANT_AUTOPILOT") != null) state.autopilot = true;
    state.g.autopilot = state.autopilot;

    state.pass_action.colors[0] = .{
        .load_action = .CLEAR,
        .clear_value = .{ .r = 0.62, .g = 0.7, .b = 0.8, .a = 1 },
    };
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

fn handleEvents(eye: Vec3, yaw: f32) void {
    const g = &state.g;
    const rnd = state.rng.random();
    const me = g.player;
    for (g.events[0..g.num_events]) |e| {
        const sp = spatial(e.pos, eye, yaw);
        switch (e.kind) {
            .shot => {
                const a = &g.agents[e.agent];
                var start = e.pos;
                if (e.agent == me) {
                    const f = m.dirFromAngles(a.yaw, a.pitch);
                    start = a.eye().add(m.rightFromYaw(a.yaw).scale(0.2)).add(.{ .y = -0.15 }).add(f.scale(0.7));
                }
                state.r.addTracer(start, e.end, e.agent == me);
                audio.play(shotSound(e.weapon), if (e.agent == me) 0.7 else sp.gain * 0.9, if (e.agent == me) 0 else sp.pan);
            },
            .impact => state.r.addSparks(e.pos, e.normal, 5, .{ 0.9, 0.85, 0.6 }, rnd),
            .hit => {
                state.r.addSparks(e.pos, .up, 7, .{ 0.85, 0.1, 0.1 }, rnd);
                if (e.agent == me) {
                    state.ui.hitmarker_t = 0.15;
                    state.ui.hitmarker_head = e.head;
                    audio.play(if (e.head) .hit_head else .hit_body, 0.6, 0);
                }
                if (e.other == me) state.ui.damage_t = 0.6;
            },
            .kill => if (e.agent == me and e.other != me) audio.play(.kill, 0.6, 0),
            .footstep => if (e.agent != me) audio.play(.step, sp.gain * 0.9, sp.pan) else audio.play(.step, 0.18, 0),
            .reload => if (e.agent == me) audio.play(.reload, 0.5, 0),
            .plant_beep => audio.play(.beep, @max(sp.gain, 0.15), sp.pan),
            .planted => audio.play(.planted, 0.7, 0),
            .defused => audio.play(.defused, 0.7, 0),
            .explosion => {
                state.r.addBurst(e.pos, true);
                audio.play(.explosion, 1.0, sp.pan);
            },
            .flash_pop => {
                state.r.addBurst(e.pos, false);
                audio.play(.flash, sp.gain, sp.pan);
            },
            .smoke_pop => audio.play(.smoke, sp.gain, sp.pan),
            .round_win => audio.play(.win, 0.6, 0),
            .round_loss => audio.play(.loss, 0.6, 0),
            .buy => audio.play(.buy, 0.5, 0),
            .deny => audio.play(.deny, 0.5, 0),
            .dash => audio.play(.dash, sp.gain * 0.8, sp.pan),
            .throw => {},
        }
    }
    g.num_events = 0;
}

fn buildPlayerCmd(dt: f32) game.Cmd {
    const g = &state.g;
    const p = g.playerAgent();
    var cmd: game.Cmd = .{};

    // mouse look; scale sensitivity by zoom so scoped aim feels consistent
    const w = wpn.get(p.weapon());
    var zoom: f32 = 1;
    if (p.scoped) zoom = if (w.zoom_fov > 0) w.zoom_fov / 70.0 else 0.85;
    const sens = BASE_SENS * state.ui.sensitivity * zoom;
    state.yaw = m.wrapAngle(state.yaw + state.mouse_dx * sens);
    state.pitch = m.clamp(state.pitch - state.mouse_dy * sens, -1.5, 1.5);
    cmd.yaw = state.yaw;
    cmd.pitch = state.pitch;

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
            if (keyPressed(d) and i < wpn.shop.len) _ = g.buy(g.player, wpn.shop[i]);
        }
    } else {
        cmd.fire = state.mouse_l;
        cmd.scope = state.mouse_r;
        if (keyPressed(._1)) cmd.switch_slot = .primary;
        if (keyPressed(._2)) cmd.switch_slot = .secondary;
    }

    if (p.alive and p.on_ground and p.vel.lenXZ() > 1) state.bob += dt * p.vel.lenXZ() * 1.6;
    return cmd;
}

export fn frame() void {
    const dt: f32 = @floatCast(@min(sapp.frameDuration(), 1.0 / 20.0));
    const g = &state.g;
    const ui = &state.ui;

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
    } else if (ui.paused) {
        if (keyPressed(.MINUS)) ui.sensitivity = @max(0.1, ui.sensitivity - 0.1);
        if (keyPressed(.EQUAL)) ui.sensitivity = @min(5, ui.sensitivity + 0.1);
        if (keyPressed(.Q)) sapp.requestQuit();
    } else {
        if (keyPressed(.B)) ui.buy_open = !ui.buy_open;
        if (g.phase != .buy) ui.buy_open = false;
        ui.scoreboard = key(.TAB);
        if (g.phase == .match_end and keyPressed(.ENTER)) newMatch();

        const cmd = buildPlayerCmd(dt);
        g.update(dt, cmd);

        if (g.autopilot) syncView();
        if (g.round != state.last_round) {
            state.last_round = g.round;
            syncView();
        }
        state.last_phase = g.phase;
    }

    // ---- view
    const va = &g.agents[g.spectate];
    const first_person = g.spectate == g.player;
    var eye = va.eye();
    var yaw = va.yaw;
    var pitch = va.pitch;
    if (first_person) {
        yaw = state.yaw + va.recoil_yaw * 0.5;
        pitch = state.pitch + va.recoil * 0.4;
        if (!va.alive) {
            // death cam: sink to the floor
            eye = va.pos.add(.{ .y = @max(0.3, 1.6 - va.death_t * 2) });
        }
    }
    handleEvents(eye, yaw);
    audio.update();

    const w = wpn.get(va.weapon());
    const aspect = sapp.widthf() / sapp.heightf();
    var vfov = 2 * std.math.atan(@tan(BASE_HFOV * std.math.pi / 360.0) / aspect) * 180 / std.math.pi;
    if (va.scoped and va.alive) vfov = if (w.zoom_fov > 0) w.zoom_fov else vfov * 0.85;

    const view: render.Renderer.View = .{
        .eye = eye,
        .yaw = yaw,
        .pitch = pitch,
        .fov_y = vfov,
        .aspect = aspect,
        .viewer = g.spectate,
        .show_viewmodel = va.alive,
        .bob = state.bob,
    };
    // record all sokol-gl / debugtext geometry before the pass
    if (ui.started) state.r.prepare(view, dt);
    hud.draw(g, ui, dt);

    sg.beginPass(.{ .action = state.pass_action, .swapchain = sglue.swapchain() });
    if (ui.started) state.r.draw(g, view);
    sgl.drawLayer(1);
    sdtx.draw();
    sg.endPass();
    sg.commit();

    state.pressed = @splat(false);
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
            if (!ui.started) {
                ui.started = true;
                newMatch();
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
                    if (!state.g.playerAgent().alive) state.g.cycleSpectate();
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
    audio.shutdown();
    sdtx.shutdown();
    sgl.shutdown();
    sg.shutdown();
}

pub fn main() void {
    sapp.run(.{
        .init_cb = init,
        .frame_cb = frame,
        .cleanup_cb = cleanup,
        .event_cb = event,
        .width = 1600,
        .height = 900,
        .sample_count = 4,
        .high_dpi = true,
        .icon = .{ .sokol_default = true },
        .window_title = "Zigrant",
        .logger = .{ .func = slog.func },
    });
}
