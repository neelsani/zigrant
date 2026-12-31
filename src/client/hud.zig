//! 2D HUD and menus via sokol-gl (shapes) and sokol-debugtext (text).
const std = @import("std");
const audio = @import("audio.zig");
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
const skins = shared.skins;
const progress = shared.progress;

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
    trainer: bool = false,
    loadout: [wpn.COUNT]u8 = @splat(0),
    frame_ms: f32 = 0,
    status: []const u8,
};

/// One finished match, as the server reports it.
pub const MatchLine = struct {
    time: i64 = 0,
    won: bool = false,
    rounds_us: u8 = 0,
    rounds_them: u8 = 0,
    kills: u32 = 0,
    deaths: u32 = 0,
    assists: u32 = 0,
    damage: u32 = 0,
    hs_pct: u8 = 0,
    ranked: bool = false,
    mmr_delta: i32 = 0,
    xp: u32 = 0,
};

/// Your record on the online server (signed in).
pub const Profile = struct {
    valid: bool = false,
    name_buf: [32]u8 = undefined,
    name_len: usize = 0,
    level: u32 = 1,
    xp_into: u32 = 0,
    xp_need: u32 = 600,
    mmr: i32 = progress.START_MMR,
    matches: u32 = 0,
    wins: u32 = 0,
    kills: u64 = 0,
    deaths: u64 = 0,
    assists: u64 = 0,
    damage: u64 = 0,
    history: [20]MatchLine = undefined,
    n_history: usize = 0,

    pub fn name(p: *const Profile) []const u8 {
        return p.name_buf[0..p.name_len];
    }
};

/// What the match that just ended was worth (online, signed in).
pub const MatchResult = struct {
    valid: bool = false,
    won: bool = false,
    xp: u32 = 0,
    mmr_delta: i32 = 0,
    ranked: bool = false,
    level_up: bool = false,
};

/// The title's sign-in line.
pub const AuthLine = struct {
    signed_in: bool = false,
    name: []const u8 = "",
    /// device sign-in in progress: the code to enter, and where
    code: []const u8 = "",
    url: []const u8 = "",
    working: bool = false,
    err: []const u8 = "",
};

/// The title screen's choices.
pub const MenuItem = enum(u8) {
    practice,
    trainer,
    quick,
    ranked,
    create,
    join,

    pub const count = std.enums.values(MenuItem).len;

    pub fn label(i: MenuItem) []const u8 {
        return switch (i) {
            .practice => "PRACTICE",
            .trainer => "AIM TRAINER",
            .quick => "QUICK PLAY",
            .ranked => "RANKED",
            .create => "CREATE ROOM",
            .join => "JOIN ROOM",
        };
    }

    pub fn hint(i: MenuItem) []const u8 {
        return switch (i) {
            .practice => "you and bots, offline",
            .trainer => "moving targets, 60 s sessions",
            .quick => "online: any open match",
            .ranked => "online: rated, bots fill empty slots",
            .create => "online: a private room, share its code",
            .join => "online: type a friend's room code",
        };
    }
};

/// Practice: how your shooting is going this session (BACKSPACE resets).
pub const RangeStats = struct {
    shots: u32 = 0,
    hits: u32 = 0,
    heads: u32 = 0,
    kills: u32 = 0,
    ttk_sum: f32 = 0,
    ttk_n: u32 = 0,
    last_ttk: f32 = 0,
};

pub const UiState = struct {
    range: RangeStats = .{},
    /// in an aim-trainer session; its best kills per difficulty
    trainer: bool = false,
    trainer_over: bool = false,
    trainer_new_best: bool = false,
    trainer_best: [3]u32 = @splat(0),
    started: bool = false,
    /// title menu: highlighted item, and the room code being typed
    menu_sel: MenuItem = .practice,
    entering_code: bool = false,
    code_buf: [5]u8 = @splat(' '),
    code_len: u8 = 0,
    /// the room you're in, for the scoreboard and pause menu ("" offline)
    room_buf: [5]u8 = @splat(' '),
    room_len: u8 = 0,
    room_private: bool = false,
    profile: Profile = .{},
    result: MatchResult = .{},
    profile_open: bool = false,
    auth: AuthLine = .{},
    paused: bool = false,
    buy_open: bool = false,
    scoreboard: bool = false,
    hitmarker_t: f32 = 0,
    hitmarker_head: bool = false,
    damage_t: f32 = 0,
    last_hp: f32 = 100,
    /// yaw = 0.07 deg per mouse count x sensitivity
    sensitivity: f32 = 0.4,
    /// master volume before M muted it
    unmute_to: f32 = 1,
    /// practice and aim trainer: shots don't use ammo, no reloads
    infinite_ammo: bool = false,
    scoped_mult: f32 = 1.0,
    difficulty: game.Difficulty = .normal,
    /// cursor position (pixels) while the shop is open
    mouse_x: f32 = -1,
    mouse_y: f32 = -1,
    /// aim-down-sights blend for the edge vignette
    ads_k: f32 = 0,
    /// index into `crosshairs`
    crosshair: u8 = 0,
    /// index into `highlights` (enemy outline colour)
    highlight: u8 = 0,
    /// kill banner
    banner_t: f32 = 0,
    banner_n: u32 = 0,
    banner_skin: u8 = 0,
    banner_head: bool = false,
    /// skin collection screen
    collection_open: bool = false,
    coll_weapon: u8 = @intFromEnum(wpn.WeaponId.halberd),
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

    // FPS / frame time / ping (top right, always on)
    lbl(W - 14 * S, 10 * S, 4.2 * TS, MUTED4, .right, "{d:.0} FPS  {d:.2} MS  {d:.0} PING", .{ view.fps, view.frame_ms, view.ping_ms });

    if (ui.collection_open) {
        if (ui.started) rect(0, 0, W, H, .{ 0, 0, 0, 0.5 });
        drawCollection(ui, view);
        sgl.end();
        return;
    }
    if (!ui.started and ui.profile_open) {
        drawProfile(ui);
        sgl.end();
        return;
    }
    if (!ui.started or view.status.len > 0) {
        drawTitle(ui, view.status);
        sgl.end();
        return;
    }

    // full screen overlays first
    if (inSmoke(g, view_agent.eye())) rect(0, 0, W, H, .{ 0.45, 0.42, 0.55, 0.92 });
    if (view_agent.scoped and wpn.get(view_agent.weapon()).scopeOverlay() and view_agent.alive) drawScope();
    {
        // aimed (non-scope) sights: darken and soften the screen edges
        const vw = wpn.get(view_agent.weapon());
        const want: f32 = if (view_agent.alive and view_agent.scoped and vw.aimable() and !vw.scopeOverlay()) 1 else 0;
        ui.ads_k = m.approach(ui.ads_k, want, dt * 7);
        if (ui.ads_k > 0.01) drawAdsVignette(ui.ads_k);
    }
    if (ui.damage_t > 0) {
        // soft red vignette from the edges
        const a = m.clamp(ui.damage_t, 0, 1) * 0.45;
        const e = 140 * S;
        const red = [4]f32{ 0.75, 0.02, 0.02, a };
        const clear = [4]f32{ 0.75, 0.02, 0.02, 0 };
        rectV(0, 0, W, e, red, clear);
        rectV(0, H - e, W, e, clear, red);
        rectH(0, 0, e, H, red, clear);
        rectH(W - e, 0, e, H, clear, red);
    }

    if (view_agent.alive) drawCrosshair(view_agent, ui);
    drawTopBar(g, view);
    if (g.phase == .warmup) drawQueue(g);
    drawMinimap(g, view);
    if (ui.room_len > 0) {
        // the room's code under the minimap, to share
        const ry = 12 * S + mapmod.H * 5 * S + 16 * S;
        text(12 * S, ry, GREY, "ROOM {s}{s}", .{ ui.room_buf[0..ui.room_len], if (ui.room_private) "  (PRIVATE)" else "" });
    }
    drawFeed(g, view);
    if (view_agent.alive) drawVitals(g, view_agent);
    if (ui.banner_t > 0) {
        ui.banner_t -= dt;
        drawKillBanner(ui);
    }
    drawObjective(g, p, view);

    if (view.message_t > 0) {
        // banner: fades in/out, thin accent lines above and below
        const a = m.clamp(view.message_t * 2, 0, 1);
        const bw = @max(lblWidth(9 * TS, view.message) + 120 * S, 420 * S);
        const by = H * 0.26;
        rectH(W * 0.5 - bw * 0.5, by, bw * 0.5, 54 * S, .{ 0.03, 0.04, 0.06, 0 }, .{ 0.03, 0.04, 0.06, 0.7 * a });
        rectH(W * 0.5, by, bw * 0.5, 54 * S, .{ 0.03, 0.04, 0.06, 0.7 * a }, .{ 0.03, 0.04, 0.06, 0 });
        rectH(W * 0.5 - bw * 0.5, by, bw * 0.5, 2 * S, .{ 1, 0.82, 0.4, 0 }, with(GOLD4, a));
        rectH(W * 0.5, by, bw * 0.5, 2 * S, with(GOLD4, a), .{ 1, 0.82, 0.4, 0 });
        lbl(W * 0.5, by + 16 * S, 9 * TS, with(WHITE4, a), .center, "{s}", .{view.message});
    }

    const hint_y = H - 130 * S;
    if (view.practice) {
        if (!p.alive and g.phase != .match_end) {
            lbl(W * 0.5, H * 0.42, 7 * TS, WHITE4, .center, "RESPAWNING", .{});
            keyHint(W * 0.5, H * 0.42 + 34 * S, "ENTER", "NOW", .{});
        } else if (g.phase == .buy and !ui.buy_open) {
            keyHint(W * 0.5 - 120 * S, hint_y, "B", "SHOP", .{});
            keyHint(W * 0.5 + 100 * S, hint_y, "ENTER", "START ROUND", .{});
        } else if (g.phase != .buy) {
            lbl(24 * S, H - 26 * S, 4.2 * TS, MUTED4, .left, "{s}", .{if (view.trainer) "ENTER  RESTART    B  SHOP (ANY GUN)" else "ENTER  RESTART ROUND"});
        }
        drawRange(&ui.range);
        if (ui.infinite_ammo) lbl(24 * S, H - 48 * S, 4.2 * TS, GOLD4, .left, "UNLIMITED AMMO  (U IN PAUSE MENU)", .{});
    } else if (!p.alive and g.phase != .match_end) {
        lbl(W * 0.5, H - 150 * S, 5 * TS, DIM4, .center, "SPECTATING {s}", .{g.agents[view.spectate].name()});
        keyHint(W * 0.5, H - 124 * S, "LMB", "NEXT PLAYER", .{});
    } else if (g.phase == .buy and !ui.buy_open) {
        keyHint(W * 0.5, hint_y, "B", "OPEN SHOP", .{});
    }

    if (ui.buy_open and (g.phase == .buy or view.trainer)) drawBuyMenu(g, p, ui);
    if (view.trainer and g.phase == .round_end) drawTrainerResults(ui);
    if (ui.scoreboard or g.phase == .match_end) drawScoreboard(g, view, ui);

    if (ui.paused) {
        rect(0, 0, W, H, .{ 0, 0, 0, 0.55 });
        textCentered(W * 0.5, H * 0.42, WHITE, "PAUSED", .{});
        if (ui.room_len > 0) textCentered(W * 0.5, H * 0.42 - 40 * S, GOLD, "ROOM CODE  {s}   -   FRIENDS USE JOIN ROOM WITH IT", .{ui.room_buf[0..ui.room_len]});
        textCentered(W * 0.5, H * 0.42 + 30 * S, WHITE, "SENSITIVITY {d:.3}   (- / =,  SHIFT x10)", .{ui.sensitivity});
        textCentered(W * 0.5, H * 0.42 + 56 * S, WHITE, "SCOPED MULTIPLIER {d:.3}   (, / .)", .{ui.scoped_mult});
        textCentered(W * 0.5, H * 0.42 + 82 * S, GREY, "0.07 DEG PER COUNT   -   103 DEG HORIZONTAL FOV", .{});
        textCentered(W * 0.5, H * 0.42 + 116 * S, GREY, "CLICK TO RESUME   -   Q TO LEAVE", .{});
        keyHint(W * 0.5 - 130 * S, H * 0.42 + 150 * S, "V", "COLLECTION", .{});
        keyHint(W * 0.5 + 110 * S, H * 0.42 + 150 * S, "X", "CROSSHAIR: {s}", .{crosshairs[@min(ui.crosshair, crosshairs.len - 1)].name});
        keyHint(W * 0.5, H * 0.42 + 184 * S, "O", "ENEMY HIGHLIGHT: {s}", .{highlights[@min(ui.highlight, highlights.len - 1)].name});
        if (view.practice) {
            keyHint(W * 0.5, H * 0.42 + 218 * S, "U", "UNLIMITED AMMO: {s}", .{if (ui.infinite_ammo) "ON" else "OFF"});
            drawVolumes(W * 0.5, H * 0.42 + 256 * S);
        } else drawVolumes(W * 0.5, H * 0.42 + 222 * S);
    }

    // flash overlay last so it covers everything
    if (view_agent.blind_t > 0) {
        rect(0, 0, W, H, .{ 1, 1, 1, m.clamp(view_agent.blind_t / 1.2, 0, 1) });
    }
    sgl.end();
}

/// The three volume sliders (pause menu).
fn drawVolumes(cx: f32, y0: f32) void {
    const rows = [_]struct { name: []const u8, v: f32, keys: []const u8 }{
        .{ .name = "MASTER", .v = audio.master, .keys = "[ ]" },
        .{ .name = "EFFECTS", .v = audio.effects, .keys = "; '" },
        .{ .name = "INTERFACE", .v = audio.interface, .keys = "9 0" },
    };
    const bar_w = 220 * S;
    const x = cx - 80 * S;
    for (rows, 0..) |r, i| {
        const y = y0 + @as(f32, @floatFromInt(i)) * 28 * S;
        lbl(x - 16 * S, y, 4.6 * TS, WHITE4, .right, "{s}", .{r.name});
        rect(x, y + 4 * S, bar_w, 8 * S, .{ 1, 1, 1, 0.15 });
        rect(x, y + 4 * S, bar_w * r.v, 8 * S, .{ 0.95, 0.38, 0.32, 1 });
        lbl(x + bar_w + 14 * S, y, 4.6 * TS, WHITE4, .left, "{d:>3}%", .{@as(u32, @intFromFloat(@round(r.v * 100)))});
        lbl(x + bar_w + 74 * S, y, 4.2 * TS, MUTED4, .left, "{s}", .{r.keys});
    }
    lbl(cx, y0 + 3 * 28 * S + 4 * S, 4.2 * TS, MUTED4, .center, "M  MUTE   -   SHIFT FOR 1% STEPS", .{});
}

fn inSmoke(g: *const game.Game, eye: m.Vec3) bool {
    for (g.smokes[0..g.num_smokes]) |s| {
        if (eye.dist(s.pos) < s.radius() * 0.85) return true;
    }
    return false;
}

fn drawTitle(ui: *UiState, status: []const u8) void {
    // the menu sits to the right of the controls list, past its widest line
    // (text scales with TS, the layout with S: measure, don't assume)
    // (the difficulty line is the widest)
    const list_w = tw("Difficulty: < normal >  (left/right)".len);
    const mx = @max(W * 0.34 - 330 * S, 56 * S + list_w + 48 * S);
    // translucent side panel over the live 3D backdrop, wide enough for both
    // menu boxes fit their longest hint
    var bw: f32 = 300 * S;
    for (std.enums.values(MenuItem)) |item| bw = @max(bw, tw(item.hint().len) + 32 * S);
    const pw = @max(W * 0.34, mx + bw + 30 * S);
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
        "Y        inspect weapon",
        "3        knife",
        "Q E C    smoke, flash, dash",
        "F        plant / defuse",
        "TAB      scores",
    };
    // the list and everything under it stack downward, so short windows
    // don't overlap (the block moves up as far as the subtitle allows)
    const n: f32 = @floatFromInt(lines.len);
    const block = n * 22 * S + 26 * S + 46 * S + 44 * S;
    const top = @max(H * 0.25 + 104 * S, @min(H * 0.44, H - 30 * S - block));
    for (lines, 0..) |l, i| text(x, top + @as(f32, @floatFromInt(i)) * 22 * S, .{ 215, 220, 228 }, "{s}", .{l});
    const bots_y = top + n * 22 * S + 10 * S;
    text(x, bots_y, GOLD, "Difficulty: < {s} >  (left/right)", .{@tagName(ui.difficulty)});
    const play_y = bots_y + 46 * S;
    const my = top;
    for (std.enums.values(MenuItem), 0..) |item, i| {
        const y = my + @as(f32, @floatFromInt(i)) * 58 * S;
        const sel = ui.menu_sel == item;
        title_rects[i] = .{ mx - 8 * S, y - 10 * S, bw, 46 * S };
        rect(mx - 8 * S, y - 10 * S, bw, 46 * S, if (sel) .{ 0.95, 0.38, 0.32, 0.92 } else .{ 1, 1, 1, 0.07 });
        vf.draw(mx + 8 * S, y - 3 * S, .{ .size = 15 * S, .weight = 0.9, .tracking = 0.5, .shadow = 0 }, item.label());
        text(mx + 8 * S, y + 18 * S, if (sel) .{ 255, 236, 230 } else GREY, "{s}", .{item.hint()});
    }
    if (ui.entering_code) {
        const y = my + @as(f32, MenuItem.count) * 58 * S + 4 * S;
        rect(mx - 8 * S, y - 10 * S, bw, 40 * S, .{ 0, 0, 0, 0.55 });
        var shown: [5]u8 = @splat('_');
        @memcpy(shown[0..ui.code_len], ui.code_buf[0..ui.code_len]);
        vf.draw(mx + 8 * S, y - 2 * S, .{ .size = 18 * S, .weight = 0.9, .tracking = 1.2, .shadow = 0 }, &shown);
        text(mx + 140 * S, y + 4 * S, GREY, "enter to join, esc", .{});
    }
    if (status.len > 0) text(x, play_y, GOLD, "{s}", .{status});
    keyHint(x + 90 * S, play_y + 44 * S, "V", "COLLECTION", .{});
    drawAccount(ui, mx, my + @as(f32, MenuItem.count + 1) * 58 * S + 10 * S);
}

/// The sign-in line under the title menu.
fn drawAccount(ui: *const UiState, x: f32, y: f32) void {
    const a = ui.auth;
    if (a.code.len > 0) {
        text(x, y, WHITE, "SIGN IN: OPEN", .{});
        text(x, y + 20 * S, GOLD, "{s}", .{a.url});
        text(x, y + 40 * S, WHITE, "AND ENTER", .{});
        vf.draw(x + 110 * S, y + 36 * S, .{ .size = 18 * S, .weight = 0.9, .tracking = 0.8 }, a.code);
        text(x, y + 66 * S, GREY, "(the browser should open by itself)", .{});
        return;
    }
    if (a.working) {
        text(x, y, GREY, "SIGNING IN...", .{});
        return;
    }
    if (!a.signed_in) {
        keyHintLeft(x, y, "N", "SIGN IN WITH ID.NEELS.DEV", .{});
        text(x, y + 26 * S, GREY, "for rank, levels and skin unlocks online", .{});
        if (a.err.len > 0) text(x, y + 46 * S, RED, "{s}", .{a.err});
        return;
    }
    const p = &ui.profile;
    var rb: [32]u8 = undefined;
    if (p.valid) {
        const rank = progress.rankOf(p.mmr);
        const rc = progress.tiers[rank.tier].color;
        text(x, y, WHITE, "{s}", .{a.name});
        text(x, y + 20 * S, .{ @intFromFloat(rc[0] * 255), @intFromFloat(rc[1] * 255), @intFromFloat(rc[2] * 255) }, "{s}  ({d} MMR)", .{ progress.rankName(rank, &rb), p.mmr });
        text(x, y + 40 * S, GREY, "LEVEL {d}", .{p.level});
        // XP bar
        const bw = 180 * S;
        rect(x + 90 * S, y + 46 * S, bw, 4 * S, .{ 1, 1, 1, 0.12 });
        rect(x + 90 * S, y + 46 * S, bw * @as(f32, @floatFromInt(p.xp_into)) / @as(f32, @floatFromInt(@max(p.xp_need, 1))), 4 * S, .{ 0.95, 0.38, 0.32, 1 });
    } else {
        text(x, y, WHITE, "{s}", .{a.name});
        text(x, y + 20 * S, GREY, "signed in", .{});
    }
    keyHintLeft(x, y + 72 * S, "P", "PROFILE", .{});
    keyHintLeft(x + 130 * S, y + 72 * S, "L", "SIGN OUT", .{});
}

/// Your record and recent matches (P on the title).
fn drawProfile(ui: *const UiState) void {
    rect(0, 0, W, H, .{ 0.03, 0.04, 0.06, 0.92 });
    const p = &ui.profile;
    const x = W * 0.5 - 380 * S;
    var y = H * 0.12;
    vf.draw(x, y, .{ .size = 32 * S, .weight = 0.95, .tracking = 0.5 }, "PROFILE");
    text(x + 560 * S, y + 6 * S, GREY, "ESC / P TO CLOSE", .{});
    y += 56 * S;
    if (!p.valid) {
        text(x, y, GREY, "{s}", .{if (ui.auth.signed_in) "loading your record from the server..." else "sign in (N on the title) to keep a record"});
        return;
    }
    var rb: [32]u8 = undefined;
    const rank = progress.rankOf(p.mmr);
    const rc = progress.tiers[rank.tier].color;
    text(x, y, WHITE, "{s}", .{p.name()});
    text(x + 260 * S, y, .{ @intFromFloat(rc[0] * 255), @intFromFloat(rc[1] * 255), @intFromFloat(rc[2] * 255) }, "{s}   {d} MMR", .{ progress.rankName(rank, &rb), p.mmr });
    text(x + 560 * S, y, GREY, "LEVEL {d}  ({d}/{d} XP)", .{ p.level, p.xp_into, p.xp_need });
    y += 32 * S;
    const kd = @as(f32, @floatFromInt(p.kills)) / @as(f32, @floatFromInt(@max(p.deaths, 1)));
    const wr = if (p.matches == 0) 0 else p.wins * 100 / p.matches;
    text(x, y, GREY, "{d} MATCHES   {d}% WON   K/D {d:.2}   {d} KILLS   {d} ASSISTS", .{ p.matches, wr, kd, p.kills, p.assists });
    y += 44 * S;
    text(x, y, GREY, "RECENT MATCHES", .{});
    y += 26 * S;
    if (p.n_history == 0) text(x, y, GREY, "none yet: quick play counts towards rank", .{});
    for (p.history[0..p.n_history]) |h| {
        const c: [3]u8 = if (h.won) TEAL else RED;
        text(x, y, c, "{s}  {d:>2}-{d:<2}", .{ if (h.won) "WIN " else "LOSS", h.rounds_us, h.rounds_them });
        text(x + 140 * S, y, WHITE, "{d:>2}/{d:>2}/{d:>2}   {d:>5} DMG   {d:>2}% HS", .{ h.kills, h.deaths, h.assists, h.damage, h.hs_pct });
        text(x + 470 * S, y, GREY, "+{d} XP", .{h.xp});
        if (h.ranked) {
            text(x + 580 * S, y, if (h.mmr_delta >= 0) TEAL else RED, "{s}{d} MMR", .{ if (h.mmr_delta >= 0) "+" else "", h.mmr_delta });
        } else text(x + 580 * S, y, GREY, "UNRANKED", .{});
        y += 24 * S;
        if (y > H - 40 * S) break;
    }
}

var title_rects: [MenuItem.count][4]f32 = @splat(.{ 0, 0, 0, 0 });

/// The title menu item under the cursor.
pub fn titleHit(x: f32, y: f32) ?MenuItem {
    for (title_rects, 0..) |r, i| {
        if (x >= r[0] and x < r[0] + r[2] and y >= r[1] and y < r[1] + r[3]) return @enumFromInt(i);
    }
    return null;
}

/// Crosshair profiles (pause menu: X cycles). Sizes are in UI pixels and
/// snapped to whole device pixels so the centre never smears.
pub const Crosshair = struct {
    name: []const u8,
    color: [3]f32,
    /// centre dot size (0 = none)
    dot: f32 = 0,
    /// arm length (0 = no arms), gap from centre, thickness
    len: f32 = 0,
    gap: f32 = 0,
    thick: f32 = 2,
    outline: f32 = 1,
    outline_alpha: f32 = 0.9,
};

/// Enemy outline colours: red by default, with yellow (red-green colour
/// blindness) and purple (blue-yellow) as accessibility options.
pub const Highlight = struct { name: []const u8, color: [4]f32 };
pub const highlights = [_]Highlight{
    .{ .name = "RED", .color = .{ 1.0, 0.03, 0.03, 1 } },
    .{ .name = "YELLOW", .color = .{ 0.95, 0.8, 0.02, 1 } },
    .{ .name = "PURPLE", .color = .{ 0.62, 0.08, 1.0, 1 } },
    .{ .name = "OFF", .color = .{ 0, 0, 0, 0 } },
};

pub const crosshairs = [_]Crosshair{
    .{ .name = "GREEN DOT", .color = .{ 0.2, 1.0, 0.3 }, .dot = 2, .outline = 1, .outline_alpha = 1 },
    .{ .name = "CLASSIC", .color = .{ 0.45, 1, 0.75 }, .dot = 1.6, .len = 6, .gap = 4, .thick = 1.6, .outline = 0.8, .outline_alpha = 0.55 },
    .{ .name = "WHITE CROSS", .color = .{ 1, 1, 1 }, .len = 5, .gap = 3, .thick = 1.5, .outline = 0.8, .outline_alpha = 0.8 },
    .{ .name = "CYAN PLUS", .color = .{ 0.0, 1, 1 }, .dot = 1.5, .len = 4, .gap = 2, .thick = 1.5, .outline = 0.8, .outline_alpha = 0.8 },
};

fn drawCrosshair(a: *const game.Agent, ui: *const UiState) void {
    const w = wpn.get(a.weapon());
    if (a.scoped and w.scopeOverlay()) return;
    const ch = crosshairs[@min(ui.crosshair, crosshairs.len - 1)];
    // static crosshair (movement / firing error indicators off, the usual
    // competitive default) so it never hides where the first shot lands
    const px = struct {
        fn f(v: f32) f32 {
            return if (v <= 0) 0 else @max(1, @round(v * S));
        }
    }.f;
    const cx = @floor(W * 0.5);
    const cy = @floor(H * 0.5);
    const th = px(ch.thick);
    const gap = px(ch.gap);
    const len = px(ch.len);
    const o = px(ch.outline);
    const c: [4]f32 = .{ ch.color[0], ch.color[1], ch.color[2], 1 };
    const oc: [4]f32 = .{ 0, 0, 0, ch.outline_alpha };
    var bars: [5][4]f32 = undefined;
    var n: usize = 0;
    if (len > 0) {
        // arms centred on the same pixel grid as the dot
        const h0 = @floor(th * 0.5);
        bars[0] = .{ cx + h0 + gap, cy - h0, len, th };
        bars[1] = .{ cx - h0 - gap - len, cy - h0, len, th };
        bars[2] = .{ cx - h0, cy + h0 + gap, th, len };
        bars[3] = .{ cx - h0, cy - h0 - gap - len, th, len };
        n = 4;
    }
    if (ch.dot > 0) {
        const d = px(ch.dot);
        const hd = @floor(d * 0.5);
        bars[n] = .{ cx - hd, cy - hd, d, d };
        n += 1;
    }
    if (o > 0) for (bars[0..n]) |bb| rect(bb[0] - o, bb[1] - o, bb[2] + 2 * o, bb[3] + 2 * o, oc);
    for (bars[0..n]) |bb| rect(bb[0], bb[1], bb[2], bb[3], c);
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

fn drawAdsVignette(k: f32) void {
    // radial-ish falloff from stacked edge gradients; clear centre
    const a = 0.55 * k;
    const edge = [4]f32{ 0.01, 0.015, 0.02, a };
    const clear = [4]f32{ 0.01, 0.015, 0.02, 0 };
    const ex = W * 0.2;
    const ey = H * 0.18;
    rectH(0, 0, ex, H, edge, clear);
    rectH(W - ex, 0, ex, H, clear, edge);
    rectV(0, 0, W, ey, edge, clear);
    rectV(0, H - ey, W, ey, clear, edge);
    // second, tighter layer for a soft corner build-up
    const e2 = [4]f32{ 0.01, 0.015, 0.02, a * 0.6 };
    rectH(0, 0, ex * 0.45, H, e2, clear);
    rectH(W - ex * 0.45, 0, ex * 0.45, H, clear, e2);
}

fn drawScope() void {
    const cx = W * 0.5;
    const cy = H * 0.5;
    const r = H * 0.45;
    // black outside the lens: a ring of quads out past the screen corners,
    // with a soft feathered edge instead of stair steps
    const black: [4]f32 = .{ 0, 0, 0, 1 };
    const far = @sqrt(W * W + H * H);
    const feather = 3 * S;
    const segs = 180;
    var k: usize = 0;
    while (k < segs) : (k += 1) {
        const a0 = @as(f32, @floatFromInt(k)) * (2 * std.math.pi / @as(f32, segs));
        const a1 = @as(f32, @floatFromInt(k + 1)) * (2 * std.math.pi / @as(f32, segs));
        const c0 = @cos(a0);
        const s0 = @sin(a0);
        const c1 = @cos(a1);
        const s1 = @sin(a1);
        const ri = r - feather;
        // feather band: clear inside, opaque at the lens edge
        sgl.c4f(0, 0, 0, 0);
        sgl.v2f(cx + c0 * ri, cy + s0 * ri);
        sgl.v2f(cx + c1 * ri, cy + s1 * ri);
        sgl.c4f(0, 0, 0, 1);
        sgl.v2f(cx + c1 * r, cy + s1 * r);
        sgl.v2f(cx + c0 * r, cy + s0 * r);
        // solid black out past the corners
        sgl.v2f(cx + c0 * r, cy + s0 * r);
        sgl.v2f(cx + c1 * r, cy + s1 * r);
        sgl.v2f(cx + c1 * far, cy + s1 * far);
        sgl.v2f(cx + c0 * far, cy + s0 * far);
    }
    rect(cx - 0.5 * S, cy - r, 1 * S, 2 * r, black);
    rect(cx - r, cy - 0.5 * S, 2 * r, 1 * S, black);
    rect(cx - 2 * S, cy - 2 * S, 4 * S, 4 * S, .{ 1, 0.2, 0.2, 1 });
}

// ---------------------------------------------------------------------------
// HUD style: dark translucent chamfered panels, thin accent lines, a light
// condensed vector font at a few fixed sizes.

const Align = enum { left, center, right };
const WHITE4 = [4]f32{ 0.96, 0.96, 0.97, 1 };
const DIM4 = [4]f32{ 0.72, 0.74, 0.78, 1 };
const MUTED4 = [4]f32{ 0.55, 0.57, 0.62, 0.9 };
const ALLY4 = [4]f32{ 0.33, 0.9, 0.86, 1 };
const ENEMY4 = [4]f32{ 1.0, 0.36, 0.33, 1 };
const GOLD4 = [4]f32{ 1.0, 0.82, 0.4, 1 };
const PANEL4 = [4]f32{ 0.03, 0.04, 0.06, 0.58 };

/// Practice stats, top right under the frame counter.
fn drawRange(r: *const RangeStats) void {
    const w = 290 * S;
    const x = 12 * S;
    const y = 12 * S + mapmod.H * 5 * S + 12 * S; // under the minimap
    rect(x, y, w, 112 * S, .{ 0.03, 0.04, 0.06, 0.55 });
    rect(x, y, 2 * S, 112 * S, .{ 0.35, 0.85, 0.8, 0.9 });
    lbl(x + 14 * S, y + 10 * S, 4 * TS, MUTED4, .left, "PRACTICE STATS", .{});
    const acc = if (r.shots > 0) @as(f32, @floatFromInt(r.hits)) * 100 / @as(f32, @floatFromInt(r.shots)) else 0;
    const hs = if (r.hits > 0) @as(f32, @floatFromInt(r.heads)) * 100 / @as(f32, @floatFromInt(r.hits)) else 0;
    const any = r.ttk_n > 0;
    const rows = [_]struct { k: []const u8, v: f32, unit: u8 }{
        .{ .k = "ACCURACY", .v = @min(acc, 100), .unit = '%' },
        .{ .k = "HEADSHOTS", .v = hs, .unit = '%' },
        .{ .k = "AVG TIME TO KILL", .v = if (r.ttk_n > 0) r.ttk_sum / @as(f32, @floatFromInt(r.ttk_n)) else 0, .unit = 's' },
        .{ .k = "LAST TIME TO KILL", .v = r.last_ttk, .unit = 's' },
    };
    for (rows, 0..) |row, i| {
        const ry = y + 30 * S + @as(f32, @floatFromInt(i)) * 17 * S;
        lbl(x + 14 * S, ry, 4.2 * TS, DIM4, .left, "{s}", .{row.k});
        if (row.unit == '%')
            lbl(x + w - 14 * S, ry, 4.6 * TS, WHITE4, .right, "{d:.0}%", .{row.v})
        else if (any)
            lbl(x + w - 14 * S, ry, 4.6 * TS, WHITE4, .right, "{d:.2}s", .{row.v})
        else
            lbl(x + w - 14 * S, ry, 4.6 * TS, MUTED4, .right, "-", .{});
    }
    lbl(x + 14 * S, y + 96 * S, 3.6 * TS, MUTED4, .left, "{d} KILLS  {d} SHOTS   BKSP RESET", .{ r.kills, r.shots });
}

fn lbl(x: f32, y: f32, size: f32, c: [4]f32, al: Align, comptime fmt: []const u8, args: anytype) void {
    var buf: [160]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, fmt, args) catch return;
    const st: vf.Style = .{ .size = size, .weight = 0.72, .tracking = 1.4, .color = c, .shadow = 0.5 };
    switch (al) {
        .left => vf.draw(x, y, st, str),
        .center => vf.drawCentered(x, y, st, str),
        .right => vf.drawRight(x, y, st, str),
    }
}

fn lblWidth(size: f32, str: []const u8) f32 {
    return vf.width(.{ .size = size, .weight = 0.72, .tracking = 1.4 }, str);
}

/// Panel with 45-degree cut top-left and bottom-right corners.
fn chamfer(x: f32, y: f32, w: f32, h: f32, k: f32, c: [4]f32) void {
    sgl.c4f(c[0], c[1], c[2], c[3]);
    // left part with the top-left cut
    sgl.v2f(x, y + k);
    sgl.v2f(x + k, y);
    sgl.v2f(x + k, y + h);
    sgl.v2f(x, y + h);
    // middle
    sgl.v2f(x + k, y);
    sgl.v2f(x + w - k, y);
    sgl.v2f(x + w - k, y + h);
    sgl.v2f(x + k, y + h);
    // right part with the bottom-right cut
    sgl.v2f(x + w - k, y);
    sgl.v2f(x + w, y);
    sgl.v2f(x + w, y + h - k);
    sgl.v2f(x + w - k, y + h);
}

fn rectV(x: f32, y: f32, w: f32, h: f32, top: [4]f32, bottom: [4]f32) void {
    sgl.c4f(top[0], top[1], top[2], top[3]);
    sgl.v2f(x, y);
    sgl.v2f(x + w, y);
    sgl.c4f(bottom[0], bottom[1], bottom[2], bottom[3]);
    sgl.v2f(x + w, y + h);
    sgl.v2f(x, y + h);
}

fn with(c: [4]f32, a: f32) [4]f32 {
    return .{ c[0], c[1], c[2], c[3] * a };
}

/// Small keycap + label, e.g. [F] HOLD TO PLANT. `cx` centers the pair.
/// A key hint starting at `x` (keyHint centres on its x).
fn keyHintLeft(x: f32, y: f32, key: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [96]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, fmt, args) catch return;
    const size = 5.2 * TS;
    const kw = @max(lblWidth(size, key) + 12 * S, 22 * S);
    keyHint(x + (kw + 10 * S + lblWidth(size, str)) * 0.5, y, key, "{s}", .{str});
}

fn keyHint(cx: f32, y: f32, key: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [96]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, fmt, args) catch return;
    const size = 5.2 * TS;
    const kw = @max(lblWidth(size, key) + 12 * S, 22 * S);
    const tw2 = lblWidth(size, str);
    const total = kw + 10 * S + tw2;
    const x = cx - total * 0.5;
    const kh = 22 * S;
    rect(x, y, kw, kh, .{ 0.92, 0.93, 0.95, 0.92 });
    lbl(x + kw * 0.5, y + (kh - size) * 0.5, size, .{ 0.05, 0.06, 0.08, 1 }, .center, "{s}", .{key});
    lbl(x + kw + 10 * S, y + (kh - size) * 0.5, size, DIM4, .left, "{s}", .{str});
}

/// Ranked, before the match: who's here, and when it starts.
fn drawQueue(g: *const game.Game) void {
    var humans: u32 = 0;
    for (g.agents[0..g.num_agents]) |a| humans += @intFromBool(a.controller == .human);
    const w = 680 * S;
    const h = 92 * S;
    const x = W * 0.5 - w * 0.5;
    const y = H * 0.22;
    chamfer(x, y, w, h, 12 * S, PANEL4);
    rect(x, y, w, 3 * S, .{ 0.95, 0.38, 0.32, 1 });
    const dots = "...";
    const nd: usize = @intFromFloat(@mod(g.time * 2, 4));
    lbl(W * 0.5, y + 12 * S, 7 * TS, WHITE4, .center, "FINDING PLAYERS{s}", .{dots[0..@min(nd, 3)]});
    lbl(W * 0.5, y + 40 * S, 5.2 * TS, MUTED4, .center, "{d}/{d} PLAYERS  -  STARTS IN {d}s", .{ humans, g.num_agents, @as(u32, @intFromFloat(@ceil(@max(g.phase_t, 0)))) });
    lbl(W * 0.5, y + 62 * S, 4.4 * TS, MUTED4, .center, "bots at your rank fill empty slots  -  no damage in warmup", .{});
}

/// Aim trainer: how the session went.
fn drawTrainerResults(ui: *const UiState) void {
    const r = &ui.range;
    const w = 520 * S;
    const h = 300 * S;
    const x = W * 0.5 - w * 0.5;
    const y = H * 0.24;
    chamfer(x, y, w, h, 14 * S, .{ 0.03, 0.04, 0.06, 0.88 });
    rect(x, y, w, 3 * S, .{ 0.95, 0.38, 0.32, 1 });
    lbl(W * 0.5, y + 16 * S, 5 * TS, MUTED4, .center, "SESSION OVER  -  {s}", .{switch (ui.difficulty) {
        .easy => "EASY",
        .normal => "NORMAL",
        .hard => "HARD",
    }});
    lbl(W * 0.5, y + 42 * S, 22 * TS, WHITE4, .center, "{d}", .{r.kills});
    lbl(W * 0.5, y + 112 * S, 5 * TS, MUTED4, .center, "KILLS IN {d} S", .{@as(u32, @intFromFloat(shared.trainer.SESSION_TIME))});
    const acc: u32 = if (r.shots == 0) 0 else r.hits * 100 / r.shots;
    const hs: u32 = if (r.hits == 0) 0 else r.heads * 100 / r.hits;
    const ttk: f32 = if (r.ttk_n == 0) 0 else r.ttk_sum / @as(f32, @floatFromInt(r.ttk_n));
    const cols = [_]struct { name: []const u8, v: u32, unit: []const u8 }{
        .{ .name = "ACCURACY", .v = acc, .unit = "%" },
        .{ .name = "HEADSHOTS", .v = hs, .unit = "%" },
        .{ .name = "AVG TTK", .v = @intFromFloat(ttk * 1000), .unit = " MS" },
    };
    for (cols, 0..) |c, i| {
        const cx = x + w * (@as(f32, @floatFromInt(i)) + 0.5) / 3;
        if (i == 2 and r.ttk_n == 0) {
            lbl(cx, y + 150 * S, 9 * TS, WHITE4, .center, "-", .{});
        } else lbl(cx, y + 150 * S, 9 * TS, WHITE4, .center, "{d}{s}", .{ c.v, c.unit });
        lbl(cx, y + 186 * S, 4.4 * TS, MUTED4, .center, "{s}", .{c.name});
    }
    const best = ui.trainer_best[@intFromEnum(ui.difficulty)];
    if (ui.trainer_new_best) {
        lbl(W * 0.5, y + 220 * S, 6 * TS, GOLD4, .center, "NEW BEST", .{});
    } else lbl(W * 0.5, y + 220 * S, 5 * TS, MUTED4, .center, "BEST {d}", .{best});
    keyHint(W * 0.5 - 90 * S, y + h - 34 * S, "ENTER", "GO AGAIN", .{});
    keyHint(W * 0.5 + 100 * S, y + h - 34 * S, "Q", "MENU", .{});
}

fn drawTopBar(g: *const game.Game, view: *const View) void {
    const cx = W * 0.5;
    const my = g.agents[view.me].squad;
    const pt = g.agents[view.me].team;
    const y = 10 * S;
    const tw_ = 132 * S;
    const h = 50 * S;
    // timer
    chamfer(cx - tw_ * 0.5, y, tw_, h, 10 * S, PANEL4);
    if (g.phase == .planted) {
        const pulse = 0.55 + 0.45 * @sin(g.time * 8);
        chamfer(cx - tw_ * 0.5, y, tw_, h, 10 * S, .{ 0.7, 0.08, 0.06, 0.35 * pulse });
        lbl(cx, y + 6 * S, 4.4 * TS, ENEMY4, .center, "CHARGE PLANTED", .{});
        lbl(cx, y + 20 * S, 10 * TS, WHITE4, .center, "{d:.1}", .{@max(g.phase_t, 0)});
    } else {
        const t = @max(g.phase_t, 0);
        const mins: u32 = @intFromFloat(@floor(t / 60));
        const secs: u32 = @intFromFloat(@floor(@mod(t, 60)));
        const label: []const u8 = switch (g.phase) {
            .buy => "BUY PHASE",
            .warmup => "WARMUP",
            .action => if (view.trainer) "AIM TRAINER" else if (pt == .attack) "ATTACKING" else "DEFENDING",
            .round_end => if (view.trainer) "SESSION OVER" else "ROUND OVER",
            .match_end => "MATCH OVER",
            else => if (pt == .attack) "ATTACKING" else "DEFENDING",
        };
        lbl(cx, y + 6 * S, 4.4 * TS, MUTED4, .center, "{s}", .{label});
        const urgent = g.phase == .action and t < 10;
        lbl(cx, y + 20 * S, 10 * TS, if (urgent) ENEMY4 else WHITE4, .center, "{d}:{d:0>2}", .{ mins, secs });
    }
    if (!view.trainer) lbl(cx, y + h + 6 * S, 4.2 * TS, MUTED4, .center, "ROUND {d}", .{g.round});

    // scores
    const sw = 54 * S;
    const ally_x = cx - tw_ * 0.5 - 6 * S - sw;
    const enemy_x = cx + tw_ * 0.5 + 6 * S;
    chamfer(ally_x, y, sw, h, 8 * S, .{ 0.05, 0.25, 0.26, 0.75 });
    rect(ally_x, y + h - 3 * S, sw, 3 * S, ALLY4);
    chamfer(enemy_x, y, sw, h, 8 * S, .{ 0.3, 0.06, 0.06, 0.75 });
    rect(enemy_x, y + h - 3 * S, sw, 3 * S, ENEMY4);
    lbl(ally_x + sw * 0.5, y + 14 * S, 11 * TS, WHITE4, .center, "{d}", .{g.score[my]});
    lbl(enemy_x + sw * 0.5, y + 14 * S, 11 * TS, WHITE4, .center, "{d}", .{g.score[~my]});

    // alive tiles
    var ai: f32 = 0;
    var ei: f32 = 0;
    const pw = 26 * S;
    const ph = 34 * S;
    for (g.agents[0..g.num_agents]) |a| {
        const ally = a.team == pt;
        const base = if (ally) ALLY4 else ENEMY4;
        const x = if (ally) ally_x - 8 * S - (ai + 1) * (pw + 4 * S) else enemy_x + sw + 8 * S + ei * (pw + 4 * S);
        if (ally) ai += 1 else ei += 1;
        const ty = y + (h - ph) * 0.5;
        if (a.alive) {
            rectV(x, ty, pw, ph, with(base, 0.55), with(base, 0.2));
            rect(x, ty + ph - 3 * S, pw * m.clamp(a.hp / 100, 0, 1), 3 * S, base);
            lbl(x + pw * 0.5, ty + 9 * S, 5 * TS, WHITE4, .center, "{c}", .{std.ascii.toUpper(a.name()[0])});
        } else {
            rect(x, ty, pw, ph, .{ 0.08, 0.08, 0.1, 0.55 });
            rect(x + 4 * S, ty + ph * 0.5 - 1 * S, pw - 8 * S, 2 * S, .{ 0.4, 0.4, 0.44, 0.8 });
        }
    }
}

fn drawFeed(g: *const game.Game, view: *const View) void {
    const pt = g.agents[view.me].team;
    var y = 34 * S;
    const size = 5 * TS;
    const rh = 26 * S;
    for (view.feed) |f| {
        const k = &g.agents[f.killer];
        const v = &g.agents[f.victim];
        const wn = wpn.get(f.weapon).name;
        const kw = lblWidth(size, k.name());
        const ww = lblWidth(size * 0.85, wn);
        const vw = lblWidth(size, v.name());
        const hs_w: f32 = if (f.head) 14 * S else 0;
        const w = kw + ww + vw + hs_w + 46 * S;
        const x = W - w - 14 * S;
        const involved = f.killer == view.me or f.victim == view.me;
        chamfer(x, y, w, rh, 6 * S, if (involved) .{ 0.45, 0.34, 0.1, 0.55 } else .{ 0.03, 0.04, 0.06, 0.55 });
        if (involved) rect(x, y + rh - 2 * S, w, 2 * S, GOLD4);
        const ty = y + (rh - size) * 0.5;
        var cx2 = x + 12 * S;
        lbl(cx2, ty, size, if (k.team == pt) ALLY4 else ENEMY4, .left, "{s}", .{k.name()});
        cx2 += kw + 11 * S;
        lbl(cx2, ty + size * 0.08, size * 0.85, DIM4, .left, "{s}", .{wn});
        cx2 += ww + 8 * S;
        if (f.head) {
            // headshot marker: small diamond
            const d = 4 * S;
            const my2 = y + rh * 0.5;
            sgl.c4f(GOLD4[0], GOLD4[1], GOLD4[2], 1);
            sgl.v2f(cx2 + d, my2 - d);
            sgl.v2f(cx2 + 2 * d, my2);
            sgl.v2f(cx2 + d, my2 + d);
            sgl.v2f(cx2, my2);
            cx2 += hs_w;
        }
        lbl(cx2 + 4 * S, ty, size, if (v.team == pt) ALLY4 else ENEMY4, .left, "{s}", .{v.name()});
        y += rh + 5 * S;
    }
}

fn drawVitals(g: *const game.Game, a: *const game.Agent) void {
    _ = g;
    const by = H - 24 * S;

    // --- health / shield, bottom centre-left
    const vx = W * 0.5 - 330 * S;
    const vw = 250 * S;
    const vh = 64 * S;
    const vy = by - vh;
    chamfer(vx, vy, vw, vh, 10 * S, PANEL4);
    const hp: u32 = @intFromFloat(@max(@ceil(a.hp), 0));
    const low = a.hp <= 30;
    lbl(vx + 16 * S, vy + 12 * S, 14 * TS, if (low) ENEMY4 else WHITE4, .left, "{d}", .{hp});
    const bx = vx + 112 * S;
    const bw = vw - 128 * S;
    // shield value + bar
    lbl(bx, vy + 12 * S, 4.4 * TS, ALLY4, .left, "SHIELD {d}", .{@as(u32, @intFromFloat(@ceil(a.armor)))});
    rect(bx, vy + 28 * S, bw, 4 * S, .{ 1, 1, 1, 0.12 });
    rect(bx, vy + 28 * S, bw * m.clamp(a.armor / wpn.HEAVY_ARMOR, 0, 1), 4 * S, ALLY4);
    // health bar, segmented every 25
    rect(bx, vy + 40 * S, bw, 8 * S, .{ 1, 1, 1, 0.12 });
    rect(bx, vy + 40 * S, bw * m.clamp(a.hp / 100, 0, 1), 8 * S, if (low) ENEMY4 else WHITE4);
    for (1..4) |i| rect(bx + bw * @as(f32, @floatFromInt(i)) / 4 - 1 * S, vy + 40 * S, 2 * S, 8 * S, .{ 0.03, 0.04, 0.06, 0.8 });

    // --- abilities, bottom centre
    const slots = [_]struct { key: []const u8, n: u8, max: u8 }{
        .{ .key = "Q", .n = a.smokes, .max = wpn.MAX_SMOKES },
        .{ .key = "E", .n = a.flashes, .max = wpn.MAX_FLASHES },
        .{ .key = "C", .n = a.dash, .max = 1 },
    };
    const aw = 56 * S;
    const ax0 = W * 0.5 - 70 * S;
    for (slots, 0..) |sl, i| {
        const x = ax0 + @as(f32, @floatFromInt(i)) * (aw + 6 * S);
        const ready = sl.n > 0;
        chamfer(x, vy, aw, vh, 8 * S, if (ready) [4]f32{ 0.08, 0.1, 0.13, 0.7 } else PANEL4);
        lbl(x + aw * 0.5, vy + 12 * S, 8 * TS, if (ready) WHITE4 else MUTED4, .center, "{s}", .{sl.key});
        // charge pips
        const pip = 8 * S;
        const total = @as(f32, @floatFromInt(sl.max)) * (pip + 4 * S) - 4 * S;
        for (0..sl.max) |pi| {
            const px = x + (aw - total) * 0.5 + @as(f32, @floatFromInt(pi)) * (pip + 4 * S);
            rect(px, vy + vh - 16 * S, pip, 4 * S, if (pi < sl.n) ALLY4 else [4]f32{ 1, 1, 1, 0.15 });
        }
    }

    // --- weapon + ammo, bottom right
    const w = wpn.get(a.weapon());
    const si = a.slotIndex();
    const rw = 270 * S;
    const rx = W - rw - 24 * S;
    chamfer(rx, vy, rw, vh, 10 * S, PANEL4);
    if (w.category == .melee) {
        lbl(rx + rw - 16 * S, vy + 14 * S, 12 * TS, WHITE4, .right, "{s}", .{"--"});
    } else if (a.reload_t > 0) {
        lbl(rx + rw - 16 * S, vy + 12 * S, 6 * TS, GOLD4, .right, "RELOADING", .{});
        rect(rx + 16 * S, vy + vh - 10 * S, rw - 32 * S, 3 * S, .{ 1, 1, 1, 0.12 });
        rect(rx + 16 * S, vy + vh - 10 * S, (rw - 32 * S) * m.clamp(1 - a.reload_t / w.reload_time, 0, 1), 3 * S, GOLD4);
    } else {
        const empty = a.mag[si] == 0;
        const lowm = !empty and a.mag[si] * 4 <= w.mag;
        var rb: [12]u8 = undefined;
        const res = std.fmt.bufPrint(&rb, "{d}", .{a.reserve[si]}) catch "";
        const res_w = lblWidth(5.5 * TS, res);
        lbl(rx + rw - 16 * S, vy + 22 * S, 5.5 * TS, DIM4, .right, "{s}", .{res});
        lbl(rx + rw - 26 * S - res_w, vy + 10 * S, 14 * TS, if (empty) ENEMY4 else if (lowm) GOLD4 else WHITE4, .right, "{d}", .{a.mag[si]});
    }
    lbl(rx + 16 * S, vy + 14 * S, 5.8 * TS, WHITE4, .left, "{s}", .{w.name});
    lbl(rx + 16 * S, vy + 34 * S, 4 * TS, MUTED4, .left, "{s}", .{w.category.label()});

    // inventory list above the ammo panel
    var iy = vy - 10 * S;
    const inv = [_]struct { key: []const u8, slot: wpn.Slot, id: ?wpn.WeaponId }{
        .{ .key = "3", .slot = .melee, .id = .blade },
        .{ .key = "2", .slot = .secondary, .id = a.secondary },
        .{ .key = "1", .slot = .primary, .id = a.primary },
    };
    for (inv) |it| {
        const id = it.id orelse continue;
        iy -= 22 * S;
        const active = a.slot == it.slot;
        const c = if (active) WHITE4 else MUTED4;
        lbl(rx + rw - 16 * S, iy, 4.6 * TS, c, .right, "{s}", .{wpn.get(id).name});
        lbl(rx + rw - 30 * S - lblWidth(4.6 * TS, wpn.get(id).name), iy, 4.6 * TS, with(c, 0.6), .right, "{s}", .{it.key});
        if (active) rect(rx + rw - 8 * S, iy - 2 * S, 3 * S, 4.6 * TS + 4 * S, ALLY4);
    }
}

fn drawObjective(g: *const game.Game, p: *const game.Agent, view: *const View) void {
    if (!p.alive) return;
    const carrying = switch (g.charge) {
        .carried => |c| c == view.me,
        else => false,
    };
    const y = H - 140 * S;
    if (p.use_t > 0) {
        const total = if (g.phase == .planted) game.DEFUSE_TIME else game.PLANT_TIME;
        lbl(W * 0.5, y - 24 * S, 5.5 * TS, GOLD4, .center, "{s}", .{if (g.phase == .planted) "DEFUSING" else "PLANTING"});
        rect(W * 0.5 - 160 * S, y, 320 * S, 6 * S, .{ 1, 1, 1, 0.15 });
        rect(W * 0.5 - 160 * S, y, 320 * S * m.clamp(p.use_t / total, 0, 1), 6 * S, GOLD4);
        if (g.phase == .planted) rect(W * 0.5 - 1 * S, y - 3 * S, 2 * S, 12 * S, WHITE4);
        return;
    }
    if (carrying and g.phase == .action) {
        if (mapmod.siteAt(p.pos) != null) {
            keyHint(W * 0.5, y, "F", "HOLD TO PLANT", .{});
        } else {
            keyHint(W * 0.5, y, "G", "CARRYING THE CHARGE  -  DROP", .{});
        }
    } else if (g.phase == .planted and p.team == .defend) {
        if (g.chargePos()) |cp| {
            if (p.pos.dist(cp) < 1.6) keyHint(W * 0.5, y, "F", "HOLD TO DEFUSE", .{});
        }
    }
}

fn drawMinimap(g: *const game.Game, view: *const View) void {
    const cs = 5 * S;
    const ox = 12 * S;
    const oy = 12 * S;
    chamfer(ox - 6 * S, oy - 6 * S, mapmod.W * cs + 12 * S, mapmod.H * cs + 12 * S, 8 * S, .{ 0.03, 0.04, 0.06, 0.62 });
    for (0..mapmod.H) |r| {
        for (0..mapmod.W) |c| {
            const ch = mapmod.layout[r][c];
            const col: [4]f32 = switch (ch) {
                '#' => continue,
                'A', 'B' => .{ 0.62, 0.5, 0.32, 0.55 },
                'c', 'C' => .{ 0.22, 0.23, 0.26, 0.85 },
                else => .{ 0.5, 0.52, 0.56, 0.32 },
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
    lbl(la[0], la[1] - 4 * TS, 6 * TS, GOLD4, .center, "A", .{});
    lbl(lb[0], lb[1] - 4 * TS, 6 * TS, GOLD4, .center, "B", .{});
}

fn sk3(c: [3]f32, a: f32) [4]f32 {
    return .{ c[0], c[1], c[2], a };
}

/// Kill banner: a plate with five diamonds, lit up to this round's kill
/// count, in the killing skin's glow colour.
fn drawKillBanner(ui: *const UiState) void {
    const sk = skins.get(ui.banner_skin);
    const life: f32 = 2.2;
    const age = life - ui.banner_t;
    const a = m.clamp(@min(age * 8, ui.banner_t * 3), 0, 1);
    const pop = 1 + 0.25 * @exp(-age * 12); // quick scale pop
    const cx = W * 0.5;
    const cy = H * 0.7;
    const col = if (ui.banner_skin == 0) [3]f32{ 0.95, 0.95, 0.97 } else sk.glow;
    const pw = 240 * S * pop;
    const ph = 50 * S * pop;
    rectH(cx - pw * 0.5, cy - ph * 0.5, pw * 0.5, ph, .{ 0.03, 0.04, 0.06, 0 }, .{ 0.03, 0.04, 0.06, 0.65 * a });
    rectH(cx, cy - ph * 0.5, pw * 0.5, ph, .{ 0.03, 0.04, 0.06, 0.65 * a }, .{ 0.03, 0.04, 0.06, 0 });
    const n = @min(ui.banner_n, 5);
    const d = 9 * S * pop;
    const step = 30 * S * pop;
    for (0..5) |i| {
        const x = cx + (@as(f32, @floatFromInt(i)) - 2) * step;
        const lit = i < n;
        const c = if (lit) sk3(col, a) else [4]f32{ 1, 1, 1, 0.18 * a };
        const dd = if (lit and i + 1 == n) d * (1.25 + 0.15 * @sin(age * 18)) else d;
        sgl.c4f(c[0], c[1], c[2], c[3]);
        sgl.v2f(x, cy - dd);
        sgl.v2f(x + dd, cy);
        sgl.v2f(x, cy + dd);
        sgl.v2f(x - dd, cy);
        // headshot kill: a red X across the newest diamond
        if (lit and i + 1 == n and ui.banner_head) {
            const xr = dd * 0.75;
            const t = 2.2 * S;
            const red = [4]f32{ 1, 0.22, 0.2, a };
            sgl.end();
            sgl.beginTriangles();
            for ([_]f32{ 1, -1 }) |sx| {
                // a thin quad from (-xr, -sx*xr) to (xr, sx*xr)
                const ax = x - xr;
                const ay = cy - sx * xr;
                const bx = x + xr;
                const by = cy + sx * xr;
                const nx = -(by - ay);
                const ny = bx - ax;
                const l = @sqrt(nx * nx + ny * ny);
                const ox = nx / l * t;
                const oy = ny / l * t;
                sgl.c4f(red[0], red[1], red[2], red[3]);
                sgl.v2f(ax + ox, ay + oy);
                sgl.v2f(bx + ox, by + oy);
                sgl.v2f(bx - ox, by - oy);
                sgl.v2f(ax + ox, ay + oy);
                sgl.v2f(bx - ox, by - oy);
                sgl.v2f(ax - ox, ay - oy);
            }
            sgl.end();
            sgl.beginQuads();
        }
    }
    const label: []const u8 = switch (n) {
        1 => if (ui.banner_head) "HEADSHOT" else "ELIMINATED",
        2 => "DOUBLE",
        3 => "TRIPLE",
        4 => "QUADRA",
        else => "ACE",
    };
    lbl(cx, cy + ph * 0.5 + 6 * S, 6 * TS, sk3(col, a), .center, "{s}", .{label});
}

pub const CollectionHit = union(enum) { none, close, weapon: u8, skin: u8, skin_all: u8 };

var coll_weapon_rects: [wpn.COUNT][4]f32 = @splat(.{ 0, 0, 0, 0 });
var coll_skin_rects: [skins.skins.len][4]f32 = @splat(.{ 0, 0, 0, 0 });
var coll_all_rects: [skins.skins.len][4]f32 = @splat(.{ 0, 0, 0, 0 });
var coll_close_rect: [4]f32 = .{ 0, 0, 0, 0 };

fn inRect(r: [4]f32, x: f32, y: f32) bool {
    return x >= r[0] and y >= r[1] and x < r[0] + r[2] and y < r[1] + r[3];
}

pub fn collectionHit(x: f32, y: f32) CollectionHit {
    if (inRect(coll_close_rect, x, y)) return .close;
    for (coll_weapon_rects, 0..) |r, i| if (inRect(r, x, y)) return .{ .weapon = @intCast(i) };
    for (coll_all_rects, 0..) |r, i| if (inRect(r, x, y)) return .{ .skin_all = @intCast(i) };
    for (coll_skin_rects, 0..) |r, i| if (inRect(r, x, y)) return .{ .skin = @intCast(i) };
    return .none;
}

fn drawCollection(ui: *const UiState, view: *const View) void {
    rect(0, 0, W, H, .{ 0.02, 0.025, 0.04, 0.9 });
    const margin = 44 * S;
    lbl(margin, 30 * S, 11 * TS, WHITE4, .left, "COLLECTION", .{});
    lbl(margin, 30 * S + 11 * TS + 10 * S, 4.6 * TS, MUTED4, .left, "SKINS ARE COSMETIC: FINISH, TRACERS, SOUNDS, KILL BANNER, FINISHERS", .{});
    // close button
    const cw = 120 * S;
    coll_close_rect = .{ W - margin - cw, 30 * S, cw, 34 * S };
    chamfer(coll_close_rect[0], coll_close_rect[1], cw, 34 * S, 8 * S, .{ 0.15, 0.16, 0.2, 0.9 });
    lbl(coll_close_rect[0] + cw * 0.5, coll_close_rect[1] + 10 * S, 5 * TS, WHITE4, .center, "CLOSE  V", .{});

    // weapon list
    const top = 110 * S;
    const lw = 250 * S;
    const rh = (H - top - 30 * S) / @as(f32, @floatFromInt(wpn.COUNT));
    const hov_x = ui.mouse_x;
    const hov_y = ui.mouse_y;
    for (std.enums.values(wpn.WeaponId), 0..) |wid, i| {
        const y = top + @as(f32, @floatFromInt(i)) * rh;
        const r = [4]f32{ margin, y, lw, rh - 2 * S };
        coll_weapon_rects[i] = r;
        const sel = ui.coll_weapon == i;
        const hov = inRect(r, hov_x, hov_y);
        rect(r[0], r[1], r[2], r[3], if (sel) [4]f32{ 0.16, 0.2, 0.26, 0.95 } else if (hov) [4]f32{ 0.1, 0.12, 0.16, 0.9 } else [4]f32{ 0.06, 0.07, 0.09, 0.8 });
        if (sel) rect(r[0], r[1], 3 * S, r[3], ALLY4);
        const size = @min(5 * TS, rh * 0.5);
        lbl(r[0] + 12 * S, r[1] + (r[3] - size) * 0.5, size, if (sel) WHITE4 else DIM4, .left, "{s}", .{wpn.get(wid).name});
        const eq = skins.get(view.loadout[i]);
        if (view.loadout[i] != 0) {
            const t = eq.tier.color();
            rect(r[0] + r[2] - 14 * S, r[1] + r[3] * 0.5 - 4 * S, 8 * S, 8 * S, .{ t[0], t[1], t[2], 1 });
        }
    }

    // skin cards for the selected weapon
    const gx = margin + lw + 30 * S;
    const gw = W - gx - margin;
    const cols: usize = 3;
    const gap = 16 * S;
    const card_w = (gw - gap * @as(f32, @floatFromInt(cols - 1))) / @as(f32, @floatFromInt(cols));
    const card_h = 190 * S;
    const sel_w: wpn.WeaponId = @enumFromInt(ui.coll_weapon);
    lbl(gx, top - 4 * S, 7 * TS, WHITE4, .left, "{s}", .{wpn.get(sel_w).name});
    for (skins.skins, 0..) |sk, i| {
        const cx = gx + @as(f32, @floatFromInt(i % cols)) * (card_w + gap);
        const cy = top + 40 * S + @as(f32, @floatFromInt(i / cols)) * (card_h + gap);
        const r = [4]f32{ cx, cy, card_w, card_h };
        coll_skin_rects[i] = r;
        const equipped = view.loadout[ui.coll_weapon] == i;
        const hov = inRect(r, hov_x, hov_y);
        const tc = sk.tier.color();
        chamfer(cx, cy, card_w, card_h, 12 * S, if (hov) [4]f32{ 0.12, 0.13, 0.17, 0.96 } else [4]f32{ 0.07, 0.08, 0.11, 0.94 });
        rectV(cx, cy, card_w, 4 * S, sk3(tc, 1), sk3(tc, 0.4));
        // swatch: body / trim / glow
        const base = wpn.get(sel_w).color;
        const body = sk.body orelse base;
        const trim = sk.trim orelse [3]f32{ 0.2, 0.21, 0.23 };
        const sw_y = cy + 18 * S;
        rect(cx + 16 * S, sw_y, card_w - 32 * S, 46 * S, sk3(body, 1));
        rect(cx + 16 * S, sw_y + 30 * S, card_w - 32 * S, 16 * S, sk3(trim, 1));
        if (sk.glow_trim or sk.tier != .standard) rect(cx + 16 * S, sw_y + 27 * S, card_w - 32 * S, 3 * S, sk3(sk.glow, 1));
        lbl(cx + 16 * S, cy + 78 * S, 6.5 * TS, WHITE4, .left, "{s}", .{sk.name});
        lbl(cx + 16 * S, cy + 78 * S + 6.5 * TS + 8 * S, 4.2 * TS, sk3(tc, 1), .left, "{s}", .{sk.tier.label()});
        // feature list
        var fb: [96]u8 = undefined;
        var fl: usize = 0;
        const feats = [_]struct { on: bool, s: []const u8 }{
            .{ .on = sk.tier != .standard, .s = "TRACER" },
            .{ .on = sk.glow_trim, .s = "GLOW" },
            .{ .on = sk.shot_layer != .none, .s = "SOUND" },
            .{ .on = sk.kill_set != .none, .s = "KILL FX" },
            .{ .on = sk.finisher != .none, .s = "FINISHER" },
            .{ .on = sk.flourish, .s = "INSPECT" },
        };
        for (feats) |f| {
            if (!f.on) continue;
            const part = std.fmt.bufPrint(fb[fl..], "{s}{s}", .{ if (fl > 0) "  " else "", f.s }) catch break;
            fl += part.len;
        }
        lbl(cx + 16 * S, cy + card_h - 52 * S, 4 * TS, MUTED4, .left, "{s}", .{if (fl > 0) fb[0..fl] else "DEFAULT FINISH"});
        const need = progress.unlockLevel(sk.tier);
        const level: u32 = if (ui.profile.valid) ui.profile.level else 1;
        if (level < need) {
            // usable in practice; online it needs the level
            lbl(cx + 16 * S, cy + card_h - 26 * S - 22 * S, 3.8 * TS, GOLD4, .left, "ONLINE: LEVEL {d}", .{need});
        }
        if (equipped) {
            lbl(cx + card_w - 16 * S, cy + card_h - 26 * S, 4.6 * TS, ALLY4, .right, "EQUIPPED", .{});
        } else if (hov) {
            lbl(cx + card_w - 16 * S, cy + card_h - 26 * S, 4.6 * TS, WHITE4, .right, "CLICK TO EQUIP", .{});
        }
        // "all guns" mini button
        const bw = 88 * S;
        const ar = [4]f32{ cx + 16 * S, cy + card_h - 30 * S, bw, 22 * S };
        coll_all_rects[i] = ar;
        rect(ar[0], ar[1], ar[2], ar[3], if (inRect(ar, hov_x, hov_y)) [4]f32{ 0.3, 0.32, 0.38, 0.95 } else [4]f32{ 0.16, 0.17, 0.21, 0.9 });
        lbl(ar[0] + bw * 0.5, ar[1] + 6 * S, 3.8 * TS, DIM4, .center, "ALL GUNS", .{});
    }
}

/// Shop tile rectangles from the last drawn frame (screen pixels), used by
/// main.zig to hit-test clicks. Index = position in `wpn.shop`.
pub var buy_rects: [wpn.shop.len][4]f32 = @splat(.{ 0, 0, 0, 0 });

/// Index into `wpn.shop` under the cursor, if any.
pub fn buyItemAt(x: f32, y: f32) ?u8 {
    for (buy_rects, 0..) |r, i| {
        if (x >= r[0] and y >= r[1] and x < r[0] + r[2] and y < r[1] + r[3]) return @intCast(i);
    }
    return null;
}

fn textSized(x: f32, y: f32, size: f32, c: [3]u8, comptime fmt: []const u8, args: anytype) void {
    vf.print(x, y, .{
        .size = size,
        .weight = 0.78,
        .tracking = 1.67,
        .color = .{ @as(f32, @floatFromInt(c[0])) / 255, @as(f32, @floatFromInt(c[1])) / 255, @as(f32, @floatFromInt(c[2])) / 255, 1 },
        .shadow = 0.5,
    }, fmt, args);
}

fn drawBuyMenu(g: *const game.Game, p: *const game.Agent, ui: *const UiState) void {
    _ = g;
    rect(0, 0, W, H, .{ 0.02, 0.03, 0.05, 0.72 });
    // columns, left to right
    const Col = struct { cats: []const wpn.Category, extras: bool = false };
    const cols = [_]Col{
        .{ .cats = &.{.sidearm} },
        .{ .cats = &.{ .smg, .shotgun } },
        .{ .cats = &.{.rifle} },
        .{ .cats = &.{ .sniper, .heavy } },
        .{ .cats = &.{}, .extras = true },
    };
    const margin = 40 * S;
    const gap = 14 * S;
    const col_w = (W - 2 * margin - gap * @as(f32, @floatFromInt(cols.len - 1))) / @as(f32, @floatFromInt(cols.len));
    const tile_h = 74 * S;
    const top = 96 * S;
    textSized(margin, 34 * S, 11 * TS, WHITE, "BUY", .{});
    textSized(W - margin - 9 * TS * 14 * 0.92, 38 * S, 8 * TS, GOLD, "CREDITS {d}", .{p.credits});
    buy_rects = @splat(.{ 0, 0, 0, 0 });
    const hover = buyItemAt(ui.mouse_x, ui.mouse_y);

    for (cols, 0..) |col, ci| {
        const x = margin + @as(f32, @floatFromInt(ci)) * (col_w + gap);
        var y = top;
        const Ctx = struct {
            fn tile(i: usize, tx: f32, ty: f32, w: f32, h: f32, pl: *const game.Agent, hov: ?u8) void {
                const item = wpn.shop[i];
                const price = wpn.shopPrice(item);
                const owned = switch (item) {
                    .weapon => |wid| pl.primary == wid or (pl.secondary == wid and wid != .sting),
                    .light_armor => pl.armor >= wpn.LIGHT_ARMOR,
                    .heavy_armor => pl.armor >= wpn.HEAVY_ARMOR,
                    .smoke => pl.smokes >= wpn.MAX_SMOKES,
                    .flash => pl.flashes >= wpn.MAX_FLASHES,
                };
                const afford = pl.credits >= price;
                const is_hover = hov != null and hov.? == i;
                const bg: [4]f32 = if (owned) .{ 0.1, 0.32, 0.32, 0.85 } else if (is_hover and afford) .{ 0.26, 0.28, 0.32, 0.95 } else .{ 0.1, 0.11, 0.14, 0.88 };
                rect(tx, ty, w, h, bg);
                rect(tx, ty, 3 * S, h, if (owned) [4]f32{ 0.3, 0.9, 0.9, 1 } else if (afford) [4]f32{ 0.9, 0.85, 0.75, 0.9 } else [4]f32{ 0.4, 0.4, 0.42, 0.9 });
                const c = if (owned) TEAL else if (afford) WHITE else GREY;
                textSized(tx + 12 * S, ty + 10 * S, 7.5 * TS, c, "{s}", .{wpn.shopName(item)});
                const role: []const u8 = switch (item) {
                    .weapon => |wid| wpn.get(wid).role,
                    .light_armor => "25 shield, takes 66%",
                    .heavy_armor => "50 shield, takes 66%",
                    .smoke => "Q: smoke, 2 max",
                    .flash => "E: flash, 2 max",
                };
                // advance per char is ~1.21 x the glyph size
                const max_chars: usize = @intFromFloat(@max(0, (w - 24 * S) / (4.6 * TS * 1.21)));
                textSized(tx + 12 * S, ty + 36 * S, 4.6 * TS, GREY, "{s}", .{role[0..@min(role.len, max_chars)]});
                if (owned) {
                    textSized(tx + w - 12 * S - 5 * 4.6 * TS * 1.21, ty + 54 * S, 4.6 * TS, TEAL, "OWNED", .{});
                } else {
                    var buf: [8]u8 = undefined;
                    const ps = std.fmt.bufPrint(&buf, "{d}", .{price}) catch "";
                    textSized(tx + w - 12 * S - @as(f32, @floatFromInt(ps.len)) * 5.6 * TS * 1.21, ty + 52 * S, 5.6 * TS, if (afford) GOLD else GREY, "{s}", .{ps});
                }
                buy_rects[i] = .{ tx, ty, w, h };
            }
        };
        if (col.extras) {
            textSized(x, y - 26 * S, 5.6 * TS, GREY, "SHIELDS + ABILITIES", .{});
            for (wpn.shop, 0..) |item, i| {
                if (item == .weapon) continue;
                Ctx.tile(i, x, y, col_w, tile_h, p, hover);
                y += tile_h + 8 * S;
            }
            continue;
        }
        for (col.cats) |cat| {
            textSized(x, y - 26 * S, 5.6 * TS, GREY, "{s}", .{cat.label()});
            for (wpn.shop, 0..) |item, i| {
                if (item != .weapon or wpn.get(item.weapon).category != cat) continue;
                Ctx.tile(i, x, y, col_w, tile_h, p, hover);
                y += tile_h + 8 * S;
            }
            y += 34 * S;
        }
    }
    textCentered(W * 0.5, H - 40 * S, GREY, "CLICK TO BUY  -  B CLOSES", .{});
}

fn drawScoreboard(g: *const game.Game, view: *const View, ui: *const UiState) void {
    const pw = 820 * S;
    const ph = 400 * S;
    const x = W * 0.5 - pw * 0.5;
    const y = H * 0.5 - ph * 0.5 + 40 * S;
    if (g.phase == .match_end) drawMatchSummary(g, view, ui, y - 20 * S);
    rect(x, y, pw, ph, .{ 0.04, 0.05, 0.08, 0.9 });
    const pt = g.agents[view.me].team;
    text(x + 20 * S, y + 14 * S, GREY, "NAME             K   D   A   DMG/R  HS%   CREDITS", .{});
    const rounds: u32 = @max(1, g.round - @intFromBool(g.phase == .buy and g.round > 1));
    var row: f32 = 0;
    inline for (.{ true, false }) |allies| {
        for (g.agents[0..g.num_agents], 0..) |a, ai| {
            if ((a.team == pt) != allies) continue;
            const ry = y + 46 * S + row * 30 * S;
            const c = if (!a.alive) GREY else if (allies) TEAL else RED;
            if (ai == view.me) rect(x + 8 * S, ry - 6 * S, pw - 16 * S, 26 * S, .{ 1, 1, 1, 0.06 });
            const hs = if (a.hits == 0) 0 else a.headshots * 100 / a.hits;
            const adr = a.damage_dealt / rounds;
            if (allies) {
                text(x + 20 * S, ry, c, "{s:<15}  {d:>2}  {d:>2}  {d:>2}   {d:>4}  {d:>3}   {d:>6}", .{ a.name(), a.kills, a.deaths, a.assists, adr, hs, a.credits });
            } else {
                text(x + 20 * S, ry, c, "{s:<15}  {d:>2}  {d:>2}  {d:>2}   {d:>4}  {d:>3}        -", .{ a.name(), a.kills, a.deaths, a.assists, adr, hs });
            }
            // online, say which players are bots
            if (ui.room_len > 0 and a.controller == .bot) text(x + 20 * S + tw(a.name().len) + 8 * S, ry, GREY, "BOT", .{});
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

/// Above the scoreboard when a match ends: the result, your line, and (signed
/// in, online) what it was worth.
fn drawMatchSummary(g: *const game.Game, view: *const View, ui: *const UiState, bottom: f32) void {
    const me = &g.agents[view.me];
    const sq = me.squad;
    const won = g.score[sq] > g.score[~sq];
    const y = bottom - 150 * S;
    rect(W * 0.5 - 410 * S, y, 820 * S, 140 * S, .{ 0.04, 0.05, 0.08, 0.9 });
    vf.drawCentered(W * 0.5, y + 14 * S, .{ .size = 34 * S, .weight = 0.95, .tracking = 0.6 }, if (won) "VICTORY" else "DEFEAT");
    textCentered(W * 0.5, y + 58 * S, if (won) TEAL else RED, "{d}  -  {d}", .{ g.score[sq], g.score[~sq] });
    const hs = if (me.hits == 0) 0 else me.headshots * 100 / me.hits;
    textCentered(W * 0.5, y + 84 * S, WHITE, "YOU   {d} / {d} / {d}    {d} DAMAGE    {d}% HEADSHOTS", .{ me.kills, me.deaths, me.assists, me.damage_dealt, hs });
    const r = ui.result;
    if (r.valid) {
        var b: [96]u8 = undefined;
        const mmr = if (r.ranked) std.fmt.bufPrint(&b, "   {s}{d} MMR", .{ if (r.mmr_delta >= 0) "+" else "", r.mmr_delta }) catch "" else "   UNRANKED";
        textCentered(W * 0.5, y + 110 * S, GOLD, "+{d} XP{s}{s}", .{ r.xp, mmr, if (r.level_up) "   LEVEL UP!" else "" });
    } else if (ui.room_len > 0 and !ui.auth.signed_in) {
        textCentered(W * 0.5, y + 110 * S, GREY, "SIGN IN TO EARN XP AND RANK", .{});
    }
}
