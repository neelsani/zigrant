//! 2D HUD and menus via sokol-gl (shapes) and sokol-debugtext (text).
const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const sgl = sokol.gl;
const sdtx = sokol.debugtext;
const sapp = sokol.app;
const shared = @import("shared");
const m = shared.math;
const mapmod = shared.map;
const game = shared.game;
const wpn = shared.weapons;

pub const FeedEntry = struct {
    killer: u8,
    victim: u8,
    weapon: wpn.WeaponId,
    head: bool,
    t: f32,
};

/// Client-side presentation state the HUD needs besides the world.
pub const View = struct {
    me: u8,
    spectate: u8,
    feed: []const FeedEntry,
    message: []const u8,
    message_t: f32,
    ping_ms: f32,
    fps: f32 = 0,
    practice: bool = false,
    frame_ms: f32 = 0,
    status: []const u8,
};

pub const UiState = struct {
    started: bool = false,
    paused: bool = false,
    buy_open: bool = false,
    scoreboard: bool = false,
    hitmarker_t: f32 = 0,
    hitmarker_head: bool = false,
    damage_t: f32 = 0,
    last_hp: f32 = 100,
    /// yaw = 0.07 deg per mouse count x sensitivity
    sensitivity: f32 = 0.4,
    scoped_mult: f32 = 1.0,
    difficulty: game.Difficulty = .normal,
};

const vf = @import("vfont.zig");

var pip2d: sgl.Pipeline = .{};
var W: f32 = 0;
var H: f32 = 0;
var S: f32 = 1; // ui scale
var TS: f32 = 2; // text scale (pixels per font pixel)

pub fn init() void {
    var colors: [8]sg.ColorTargetState = @splat(.{});
    colors[0].blend = .{
        .enabled = true,
        .src_factor_rgb = .SRC_ALPHA,
        .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA,
    };
    pip2d = sgl.makePipeline(.{ .colors = colors, .depth = .{ .compare = .ALWAYS } });
}

// ---------------------------------------------------------------------------
// primitives

fn rect(x: f32, y: f32, w: f32, h: f32, c: [4]f32) void {
    sgl.c4f(c[0], c[1], c[2], c[3]);
    sgl.v2f(x, y);
    sgl.v2f(x + w, y);
    sgl.v2f(x + w, y + h);
    sgl.v2f(x, y + h);
}

fn text(x: f32, y: f32, c: [3]u8, comptime fmt: []const u8, args: anytype) void {
    // geometric vector font, metrics matched to the 8px text grid
    vf.print(x, y + 0.6 * TS, .{
        .size = 6.6 * TS,
        .weight = 0.78,
        .tracking = 1.67,
        .color = .{ @as(f32, @floatFromInt(c[0])) / 255, @as(f32, @floatFromInt(c[1])) / 255, @as(f32, @floatFromInt(c[2])) / 255, 1 },
        .shadow = 0.6,
    }, fmt, args);
}

fn rectH(x: f32, y: f32, w: f32, h: f32, left: [4]f32, right: [4]f32) void {
    sgl.c4f(left[0], left[1], left[2], left[3]);
    sgl.v2f(x, y);
    sgl.c4f(right[0], right[1], right[2], right[3]);
    sgl.v2f(x + w, y);
    sgl.v2f(x + w, y + h);
    sgl.c4f(left[0], left[1], left[2], left[3]);
    sgl.v2f(x, y + h);
}

/// Width in pixels of `n` characters.
fn tw(n: usize) f32 {
    return @as(f32, @floatFromInt(n)) * 8 * TS;
}

fn textCentered(cx: f32, y: f32, c: [3]u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    text(cx - tw(s.len) * 0.5, y, c, "{s}", .{s});
}

fn bar(x: f32, y: f32, w: f32, h: f32, frac: f32, c: [4]f32) void {
    rect(x, y, w, h, .{ 0, 0, 0, 0.5 });
    rect(x, y, w * m.clamp(frac, 0, 1), h, c);
}

const WHITE = [3]u8{ 240, 240, 240 };
const GREY = [3]u8{ 170, 170, 175 };
const TEAL = [3]u8{ 80, 220, 220 };
const RED = [3]u8{ 255, 90, 80 };
const GOLD = [3]u8{ 255, 205, 90 };

// ---------------------------------------------------------------------------

pub fn draw(g: *const game.Game, ui: *UiState, view: *const View, dt: f32) void {
    W = sapp.widthf();
    H = sapp.heightf();
    S = @max(1.0, H / 900.0);
    TS = @round(@max(1.5, H / 450.0) * 2) / 2;
    sdtx.canvas(W / TS, H / TS);
    sdtx.origin(0, 0);
    sdtx.font(0);

    sgl.layer(1);
    sgl.defaults();
    sgl.loadPipeline(pip2d);
    sgl.matrixModeProjection();
    sgl.ortho(0, W, H, 0, -1, 1);
    sgl.matrixModeModelview();
    sgl.loadIdentity();
    sgl.beginQuads();

    if (ui.hitmarker_t > 0) ui.hitmarker_t -= dt;
    if (ui.damage_t > 0) ui.damage_t -= dt;

    const p = &g.agents[view.me];
    const view_agent = &g.agents[view.spectate];

    // FPS counter (top right, always on)
    text(W - tw(20) - 10 * S, 8 * S, .{ 150, 230, 150 }, "{d:>4.0} FPS {d:>5.2}MS", .{ view.fps, view.frame_ms });

    if (!ui.started or view.status.len > 0) {
        drawTitle(ui, view.status);
        sgl.end();
        return;
    }

    // full screen overlays first
    if (inSmoke(g, view_agent.eye())) rect(0, 0, W, H, .{ 0.45, 0.42, 0.55, 0.92 });
    if (view_agent.scoped and wpn.get(view_agent.weapon()).zoom_fov > 0 and view_agent.alive) drawScope();
    if (ui.damage_t > 0) {
        const a = ui.damage_t * 0.5;
        const e = 60 * S;
        rect(0, 0, W, e, .{ 0.8, 0, 0, a });
        rect(0, H - e, W, e, .{ 0.8, 0, 0, a });
        rect(0, 0, e, H, .{ 0.8, 0, 0, a });
        rect(W - e, 0, e, H, .{ 0.8, 0, 0, a });
    }

    if (view_agent.alive) drawCrosshair(view_agent, ui);
    drawTopBar(g, view);
    drawMinimap(g, view);
    drawFeed(g, view);
    if (view_agent.alive) drawVitals(g, view_agent);
    drawObjective(g, p, view);

    if (view.message_t > 0) {
        textCentered(W * 0.5, H * 0.3, GOLD, "{s}", .{view.message});
    }

    if (view.practice) {
        if (!p.alive and g.phase != .match_end) {
            textCentered(W * 0.5, H - 150 * S, WHITE, "RESTARTING...   (ENTER NOW)", .{});
        } else if (g.phase == .buy) {
            textCentered(W * 0.5, H - 150 * S, GREY, "ENTER TO SKIP BUY PHASE", .{});
        } else {
            text(10 * S, H - 24 * S, GREY, "ENTER  RESTART ROUND", .{});
        }
    } else if (!p.alive and g.phase != .match_end) {
        textCentered(W * 0.5, H - 150 * S, GREY, "SPECTATING {s}  (click to cycle)", .{g.agents[view.spectate].name()});
    }
    text(W - tw(12) - 10 * S, H - 100 * S, GREY, "{d:>4.0} ms", .{view.ping_ms});

    if (ui.buy_open and g.phase == .buy) drawBuyMenu(g, p);
    if (g.phase == .buy and !ui.buy_open) textCentered(W * 0.5, H * 0.3 + 30 * S, WHITE, "Press B to open the shop", .{});
    if (ui.scoreboard or g.phase == .match_end) drawScoreboard(g, view);

    if (ui.paused) {
        rect(0, 0, W, H, .{ 0, 0, 0, 0.55 });
        textCentered(W * 0.5, H * 0.42, WHITE, "PAUSED", .{});
        textCentered(W * 0.5, H * 0.42 + 30 * S, WHITE, "SENSITIVITY {d:.3}   (- / =,  SHIFT x10)", .{ui.sensitivity});
        textCentered(W * 0.5, H * 0.42 + 56 * S, WHITE, "SCOPED MULTIPLIER {d:.3}   (, / .)", .{ui.scoped_mult});
        textCentered(W * 0.5, H * 0.42 + 82 * S, GREY, "0.07 DEG PER COUNT   -   103 DEG HORIZONTAL FOV", .{});
        textCentered(W * 0.5, H * 0.42 + 116 * S, GREY, "CLICK TO RESUME   -   Q TO QUIT", .{});
    }

    // flash overlay last so it covers everything
    if (view_agent.blind_t > 0) {
        rect(0, 0, W, H, .{ 1, 1, 1, m.clamp(view_agent.blind_t / 1.2, 0, 1) });
    }
    sgl.end();
}

fn inSmoke(g: *const game.Game, eye: m.Vec3) bool {
    for (g.smokes[0..g.num_smokes]) |s| {
        if (eye.dist(s.pos) < s.radius() * 0.85) return true;
    }
    return false;
}

fn drawTitle(ui: *UiState, status: []const u8) void {
    // translucent side panel over the live 3D backdrop
    const pw = W * 0.34;
    const dark = [4]f32{ 0.03, 0.04, 0.06, 0.86 };
    rectH(0, 0, pw, H, dark, .{ 0.03, 0.04, 0.06, 0.62 });
    rectH(pw, 0, W * 0.16, H, .{ 0.03, 0.04, 0.06, 0.62 }, .{ 0.03, 0.04, 0.06, 0 });
    const x = 56 * S;
    rect(x, H * 0.22, 64 * S, 4 * S, .{ 0.95, 0.38, 0.32, 1 });
    vf.draw(x, H * 0.25, .{ .size = 44 * S, .weight = 0.95, .tracking = 0.6 }, "ZIGRANT");
    text(x, H * 0.25 + 56 * S, GREY, "5v5 tactical shooter", .{});
    text(x, H * 0.25 + 76 * S, GREY, "plant or defuse the charge", .{});
    const lines = [_][]const u8{
        "WASD     move",
        "SHIFT    walk (silent)",
        "CTRL     crouch",
        "SPACE    jump",
        "LMB/RMB  fire / aim  (or J/K)",
        "R        reload",
        "1 2      weapons",
        "B        shop (buy phase)",
        "Q E C    smoke, flash, dash",
        "F        plant / defuse",
        "TAB      scores",
    };
    for (lines, 0..) |l, i| text(x, H * 0.44 + @as(f32, @floatFromInt(i)) * 22 * S, .{ 215, 220, 228 }, "{s}", .{l});
    text(x, H * 0.8, GOLD, "Bots: < {s} >  (left/right)", .{@tagName(ui.difficulty)});
    if (status.len > 0) {
        text(x, H * 0.85, GOLD, "{s}", .{status});
    } else {
        rect(x - 8 * S, H * 0.85 - 10 * S, 300 * S, 36 * S, .{ 0.95, 0.38, 0.32, 0.92 });
        vf.draw(x + 8 * S, H * 0.85 - 1 * S, .{ .size = 16 * S, .weight = 0.9, .tracking = 0.5, .shadow = 0 }, "CLICK TO PLAY");
    }
}

fn drawCrosshair(a: *const game.Agent, ui: *const UiState) void {
    const w = wpn.get(a.weapon());
    if (a.scoped and w.zoom_fov > 0) return;
    const cx = W * 0.5;
    const cy = H * 0.5;
    const move = m.clamp(a.vel.lenXZ() / game.RUN_SPEED, 0, 1);
    const gap = (4 + @min(a.spray, 8) * 1.2 + move * w.move_spread * 300 + (if (a.on_ground) @as(f32, 0) else 10)) * S;
    const len = 6 * S;
    const th = 2 * S;
    const c: [4]f32 = .{ 0.3, 1, 0.5, 0.95 };
    rect(cx - th * 0.5, cy - th * 0.5, th, th, c);
    rect(cx + gap, cy - th * 0.5, len, th, c);
    rect(cx - gap - len, cy - th * 0.5, len, th, c);
    rect(cx - th * 0.5, cy + gap, th, len, c);
    rect(cx - th * 0.5, cy - gap - len, th, len, c);
    if (ui.hitmarker_t > 0) {
        const hc: [4]f32 = if (ui.hitmarker_head) .{ 1, 0.3, 0.2, 1 } else .{ 1, 1, 1, 1 };
        const d = 10 * S;
        const s = 4 * S;
        rect(cx - d - s, cy - d - s, s, s, hc);
        rect(cx + d, cy - d - s, s, s, hc);
        rect(cx - d - s, cy + d, s, s, hc);
        rect(cx + d, cy + d, s, s, hc);
    }
}

fn drawScope() void {
    const cx = W * 0.5;
    const cy = H * 0.5;
    const r = H * 0.45;
    // black outside the circle, approximated with horizontal strips
    const black: [4]f32 = .{ 0, 0, 0, 1 };
    const strips = 90;
    var i: usize = 0;
    while (i < strips) : (i += 1) {
        const y0 = cy - r + @as(f32, @floatFromInt(i)) * (2 * r / strips);
        const y1 = y0 + 2 * r / strips + 1;
        const yc = (y0 + y1) * 0.5 - cy;
        const half = @sqrt(@max(r * r - yc * yc, 0));
        rect(0, y0, cx - half, y1 - y0, black);
        rect(cx + half, y0, W - (cx + half), y1 - y0, black);
    }
    rect(0, 0, W, cy - r, black);
    rect(0, cy + r, W, H - (cy + r), black);
    rect(cx - 0.5 * S, cy - r, 1 * S, 2 * r, black);
    rect(cx - r, cy - 0.5 * S, 2 * r, 1 * S, black);
    rect(cx - 2 * S, cy - 2 * S, 4 * S, 4 * S, .{ 1, 0.2, 0.2, 1 });
}

fn drawTopBar(g: *const game.Game, view: *const View) void {
    const cx = W * 0.5;
    const my = g.agents[view.me].squad;
    const pt = g.agents[view.me].team;
    const box_w = 120 * S;
    rect(cx - box_w * 0.5, 8 * S, box_w, 52 * S, .{ 0, 0, 0, 0.55 });
    rect(cx - box_w * 0.5 - 60 * S, 8 * S, 56 * S, 52 * S, .{ 0.1, 0.4, 0.45, 0.8 });
    rect(cx + box_w * 0.5 + 4 * S, 8 * S, 56 * S, 52 * S, .{ 0.55, 0.15, 0.12, 0.8 });
    textCentered(cx - box_w * 0.5 - 32 * S, 24 * S, WHITE, "{d}", .{g.score[my]});
    textCentered(cx + box_w * 0.5 + 32 * S, 24 * S, WHITE, "{d}", .{g.score[~my]});

    switch (g.phase) {
        .planted => {
            textCentered(cx, 14 * S, RED, "CHARGE", .{});
            textCentered(cx, 34 * S, RED, "{d:.1}", .{@max(g.phase_t, 0)});
        },
        else => {
            const t = @max(g.phase_t, 0);
            const mins: u32 = @intFromFloat(@floor(t / 60));
            const secs: u32 = @intFromFloat(@floor(@mod(t, 60)));
            const label: []const u8 = switch (g.phase) {
                .buy => "BUY",
                .round_end => "END",
                .match_end => "FINAL",
                else => if (pt == .attack) "ATTACK" else "DEFEND",
            };
            textCentered(cx, 14 * S, GREY, "{s}", .{label});
            textCentered(cx, 34 * S, WHITE, "{d}:{d:0>2}", .{ mins, secs });
        },
    }
    // alive pips
    var ai: f32 = 0;
    var ei: f32 = 0;
    for (g.agents[0..g.num_agents]) |a| {
        const ally = a.team == pt;
        const c: [4]f32 = if (!a.alive) .{ 0.3, 0.3, 0.3, 0.8 } else if (ally) .{ 0.3, 0.85, 0.9, 1 } else .{ 1, 0.35, 0.3, 1 };
        if (ally) {
            rect(cx - box_w * 0.5 - 70 * S - (ai + 1) * 16 * S, 22 * S, 12 * S, 24 * S, c);
            ai += 1;
        } else {
            rect(cx + box_w * 0.5 + 70 * S + ei * 16 * S, 22 * S, 12 * S, 24 * S, c);
            ei += 1;
        }
    }
}

fn drawMinimap(g: *const game.Game, view: *const View) void {
    const cs = 5 * S;
    const ox = 12 * S;
    const oy = 12 * S;
    rect(ox - 4 * S, oy - 4 * S, mapmod.W * cs + 8 * S, mapmod.H * cs + 8 * S, .{ 0, 0, 0, 0.5 });
    for (0..mapmod.H) |r| {
        for (0..mapmod.W) |c| {
            const ch = mapmod.layout[r][c];
            const col: [4]f32 = switch (ch) {
                '#' => continue,
                'A', 'B' => .{ 0.55, 0.45, 0.3, 0.7 },
                'c', 'C' => .{ 0.3, 0.3, 0.3, 0.8 },
                else => .{ 0.45, 0.45, 0.48, 0.55 },
            };
            rect(ox + @as(f32, @floatFromInt(c)) * cs, oy + @as(f32, @floatFromInt(r)) * cs, cs, cs, col);
        }
    }
    const toMap = struct {
        fn f(p: m.Vec3, o: [2]f32, s: f32) [2]f32 {
            return .{
                o[0] + (p.x / mapmod.CELL + mapmod.W * 0.5) * s,
                o[1] + (p.z / mapmod.CELL + mapmod.H * 0.5) * s,
            };
        }
    }.f;
    const pt = g.agents[view.me].team;
    // smokes
    for (g.smokes[0..g.num_smokes]) |s| {
        const q = toMap(s.pos, .{ ox, oy }, cs);
        const rr = s.radius() / mapmod.CELL * cs;
        rect(q[0] - rr, q[1] - rr, rr * 2, rr * 2, .{ 0.6, 0.5, 0.8, 0.6 });
    }
    // charge
    if (g.chargePos()) |cp| {
        const visible = pt == .attack or g.charge == .planted;
        if (visible) {
            const q = toMap(cp, .{ ox, oy }, cs);
            rect(q[0] - 3 * S, q[1] - 3 * S, 6 * S, 6 * S, .{ 1, 0.85, 0.2, 1 });
        }
    }
    for (g.agents[0..g.num_agents], 0..) |a, i| {
        if (!a.alive) continue;
        const ally = a.team == pt;
        if (!ally and a.spotted[@intFromEnum(pt)] <= 0) continue;
        const q = toMap(a.pos, .{ ox, oy }, cs);
        const sz = 3.5 * S;
        const c: [4]f32 = if (i == view.me) .{ 1, 1, 0.4, 1 } else if (ally) .{ 0.3, 0.9, 0.95, 1 } else .{ 1, 0.3, 0.25, 1 };
        rect(q[0] - sz, q[1] - sz, sz * 2, sz * 2, c);
        // facing tick
        const d = m.dirFromAngles(a.yaw, 0);
        rect(q[0] + d.x * sz * 2 - 1 * S, q[1] + d.z * sz * 2 - 1 * S, 2 * S, 2 * S, c);
    }
    // site labels
    const la = toMap(mapmod.cellCenter(.{ .c = 7, .r = 7 }), .{ ox, oy }, cs);
    const lb = toMap(mapmod.cellCenter(.{ .c = 32, .r = 7 }), .{ ox, oy }, cs);
    text(la[0] - 4 * TS, la[1] - 4 * TS, GOLD, "A", .{});
    text(lb[0] - 4 * TS, lb[1] - 4 * TS, GOLD, "B", .{});
}

fn drawFeed(g: *const game.Game, view: *const View) void {
    const pt = g.agents[view.me].team;
    var y = 40 * S; // below the FPS counter
    for (view.feed) |f| {
        const k = &g.agents[f.killer];
        const v = &g.agents[f.victim];
        var buf: [80]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{s}  {s}{s}  {s}", .{ k.name(), wpn.get(f.weapon).name, if (f.head) " HS" else "", v.name() }) catch continue;
        const w = tw(s.len) + 12 * S;
        const involved = f.killer == view.me or f.victim == view.me;
        rect(W - w - 12 * S, y - 4 * S, w, 8 * TS + 8 * S, if (involved) .{ 0.5, 0.4, 0.1, 0.6 } else .{ 0, 0, 0, 0.45 });
        text(W - w - 6 * S, y, if (k.team == pt) TEAL else RED, "{s}", .{k.name()});
        text(W - w - 6 * S + tw(k.name().len + 2), y, if (f.head) GOLD else GREY, "{s}{s}", .{ wpn.get(f.weapon).name, if (f.head) " HS" else "" });
        text(W - 18 * S - tw(v.name().len), y, if (v.team == pt) TEAL else RED, "{s}", .{v.name()});
        y += 8 * TS + 12 * S;
    }
}

fn drawVitals(g: *const game.Game, a: *const game.Agent) void {
    _ = g;
    const by = H - 70 * S;
    rect(16 * S, by - 8 * S, 260 * S, 62 * S, .{ 0, 0, 0, 0.45 });
    text(26 * S, by, WHITE, "HP {d:>3}", .{@as(u32, @intFromFloat(@max(@ceil(a.hp), 0)))});
    bar(26 * S + tw(8), by + 2 * S, 120 * S, 10 * S, a.hp / 100, .{ 0.95, 0.95, 0.95, 1 });
    text(26 * S, by + 24 * S, TEAL, "SH {d:>3}", .{@as(u32, @intFromFloat(@ceil(a.armor)))});
    bar(26 * S + tw(8), by + 26 * S, 120 * S, 10 * S, a.armor / 50, .{ 0.3, 0.8, 0.9, 1 });

    const w = wpn.get(a.weapon());
    const si = a.slotIndex();
    const rx = W - 300 * S;
    rect(rx, by - 8 * S, 284 * S, 62 * S, .{ 0, 0, 0, 0.45 });
    if (a.reload_t > 0) {
        text(rx + 12 * S, by, GOLD, "RELOADING", .{});
        bar(rx + 12 * S, by + 26 * S, 140 * S, 8 * S, 1 - a.reload_t / w.reload_time, .{ 1, 0.8, 0.3, 1 });
    } else {
        text(rx + 12 * S, by, if (a.mag[si] == 0) RED else WHITE, "{d:>2} / {d}", .{ a.mag[si], a.reserve[si] });
        text(rx + 12 * S, by + 24 * S, GREY, "{s}", .{w.name});
    }
    text(rx + 170 * S, by, WHITE, "Q {d}", .{a.smokes});
    text(rx + 170 * S, by + 24 * S, WHITE, "E {d}", .{a.flashes});
    text(rx + 230 * S, by, if (a.dash > 0) WHITE else GREY, "C {d}", .{a.dash});
}

fn drawObjective(g: *const game.Game, p: *const game.Agent, view: *const View) void {
    if (!p.alive) return;
    const carrying = switch (g.charge) {
        .carried => |c| c == view.me,
        else => false,
    };
    const y = H - 120 * S;
    if (p.use_t > 0) {
        const total = if (g.phase == .planted) game.DEFUSE_TIME else game.PLANT_TIME;
        textCentered(W * 0.5, y - 26 * S, GOLD, "{s}", .{if (g.phase == .planted) "DEFUSING" else "PLANTING"});
        bar(W * 0.5 - 150 * S, y, 300 * S, 12 * S, p.use_t / total, .{ 1, 0.8, 0.25, 1 });
        if (g.phase == .planted) {
            const half = game.DEFUSE_TIME * 0.5;
            rect(W * 0.5 - 150 * S + 300 * S * (half / game.DEFUSE_TIME), y - 2 * S, 2 * S, 16 * S, .{ 1, 1, 1, 0.9 });
        }
        return;
    }
    if (carrying and g.phase == .action) {
        if (mapmod.siteAt(p.pos) != null) {
            textCentered(W * 0.5, y, GOLD, "Hold F to plant the charge", .{});
        } else {
            textCentered(W * 0.5, y, GREY, "You carry the charge - plant it on site A or B   (G to drop)", .{});
        }
    } else if (g.phase == .planted and p.team == .defend) {
        if (g.chargePos()) |cp| {
            if (p.pos.dist(cp) < 1.6) textCentered(W * 0.5, y, GOLD, "Hold F to defuse", .{});
        }
    }
}

fn drawBuyMenu(g: *const game.Game, p: *const game.Agent) void {
    const pw = 520 * S;
    const ph = (wpn.shop.len + 4) * 30 * S;
    const x = W * 0.5 - pw * 0.5;
    const y = H * 0.5 - ph * 0.5;
    rect(x, y, pw, ph, .{ 0.05, 0.06, 0.09, 0.88 });
    rect(x, y, pw, 3 * S, .{ 0.9, 0.35, 0.3, 1 });
    text(x + 20 * S, y + 16 * S, WHITE, "SHOP", .{});
    text(x + pw - 20 * S - tw(14), y + 16 * S, GOLD, "Credits {d:>5}", .{p.credits});
    for (wpn.shop, 0..) |item, i| {
        const price = wpn.shopPrice(item);
        const iy = y + (2 + @as(f32, @floatFromInt(i))) * 30 * S;
        const owned = switch (item) {
            .weapon => |wid| p.primary == wid or (p.secondary == wid and wid != .sting),
            .light_armor => p.armor >= wpn.LIGHT_ARMOR,
            .heavy_armor => p.armor >= wpn.HEAVY_ARMOR,
            .smoke => p.smokes >= wpn.MAX_SMOKES,
            .flash => p.flashes >= wpn.MAX_FLASHES,
        };
        const afford = p.credits >= price;
        const c = if (owned) TEAL else if (afford) WHITE else GREY;
        text(x + 20 * S, iy, GOLD, "{d}", .{i + 1});
        text(x + 60 * S, iy, c, "{s}", .{wpn.shopName(item)});
        if (owned) {
            text(x + pw - 20 * S - tw(5), iy, TEAL, "OWNED", .{});
        } else text(x + pw - 20 * S - tw(5), iy, c, "{d:>5}", .{price});
    }
    _ = g;
    text(x + 20 * S, y + ph - 34 * S, GREY, "Number keys buy  -  B closes", .{});
}

fn drawScoreboard(g: *const game.Game, view: *const View) void {
    const pw = 640 * S;
    const ph = 400 * S;
    const x = W * 0.5 - pw * 0.5;
    const y = H * 0.5 - ph * 0.5 + 40 * S;
    rect(x, y, pw, ph, .{ 0.04, 0.05, 0.08, 0.9 });
    const pt = g.agents[view.me].team;
    text(x + 20 * S, y + 14 * S, GREY, "NAME            K    D    CREDITS", .{});
    var row: f32 = 0;
    inline for (.{ true, false }) |allies| {
        for (g.agents[0..g.num_agents]) |a| {
            if ((a.team == pt) != allies) continue;
            const ry = y + 46 * S + row * 30 * S;
            const c = if (!a.alive) GREY else if (allies) TEAL else RED;
            if (allies) {
                text(x + 20 * S, ry, c, "{s:<14}  {d:>2}   {d:>2}   {d:>6}", .{ a.name(), a.kills, a.deaths, a.credits });
            } else {
                text(x + 20 * S, ry, c, "{s:<14}  {d:>2}   {d:>2}        -", .{ a.name(), a.kills, a.deaths });
            }
            const wn: []const u8 = if (a.primary) |pw2| wpn.get(pw2).name else wpn.get(a.secondary).name;
            text(x + pw - 20 * S - tw(wn.len), ry, GREY, "{s}", .{wn});
            row += 1;
        }
        row += 0.6;
    }
    if (g.phase == .match_end) {
        textCentered(W * 0.5, y + ph - 40 * S, GOLD, "Match over  -  a new match starts shortly", .{});
    }
}
