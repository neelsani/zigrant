//! zigrant: game client.
//!
//!   zigrant                         title screen; click starts local practice
//!   zigrant --connect host[:port]   join a dedicated server
//!   options: --name NAME  --practice (skip title)  --trainer (aim trainer)
//!            --autopilot (bot drives you)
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
const skins = shared.skins;
const mapmod = shared.map;
const udp = shared.net.udp;
const proto = shared.net.protocol;
const artfetch = @import("artfetch.zig");
const render = @import("render.zig");
const hud = @import("hud.zig");
const audio = @import("audio.zig");
const NetClientMod = @import("net_client.zig");
const authmod = @import("auth.zig");
const WsClient = @import("ws_client.zig").WsClient;
const NetClient = NetClientMod.NetClient;

const Vec3 = m.Vec3;

/// Aim model chosen so muscle memory transfers between games that use the
/// common 0.07 deg/count yaw scale and a fixed 103 deg horizontal FOV:
/// the same sensitivity number + mouse DPI gives the same cm/360.
const BASE_HFOV: f32 = 103;
const YAW_DEG_PER_COUNT: f32 = 0.07;

const Mode = enum { title, practice, remote };

/// The public lobby (play.zigrant.neels.dev, the homelab's edge port).
/// --server / ?server= / ZIGRANT_SERVER override it.
const DEFAULT_SERVER = "wss://play.zigrant.neels.dev:60719/play";

/// What a session connects to.
const Session = union(enum) {
    /// a server of your own, in-process (practice vs bots)
    practice,
    /// the same, as an aim trainer (moving dummies, 60 s sessions)
    trainer,
    /// a UDP server by address (--connect)
    direct: udp.Address,
    /// the online lobby
    online: NetClientMod.RoomChoice,
};

const state = struct {
    var io: std.Io = undefined;
    var mode: Mode = .title;
    var connect_addr: ?udp.Address = null;
    var server_url_buf: [256]u8 = undefined;
    var server_url: []const u8 = DEFAULT_SERVER;
    /// --online / ?online= / ZIGRANT_ONLINE: quick | create | a room code
    var online_buf: [16]u8 = undefined;
    var online_arg: ?[]const u8 = null;
    var auth: authmod.Auth = undefined;
    /// on the title, signed in: a short visit to the lobby for your profile
    var prof_ws: WsClient = undefined;
    var prof_active = false;
    var prof_sent = false;
    var prof_started_ns: i96 = 0;
    var prof_last_ns: i96 = 0;
    var name_buf: [16]u8 = undefined;
    var name_len: usize = 0;
    var autopilot = false;
    var autostart = false;
    var autostart_trainer = false;

    var local: server_lib.LocalServer = undefined;
    var local_running = false;
    var net: NetClient = undefined;
    var net_active = false;

    var r: render.Renderer = .{};
    var ui: hud.UiState = .{};
    var pass_action: sg.PassAction = .{};
    var perf: bool = false;
    var debug_input: bool = false;
    var debug_lineup: bool = false;
    /// ZIGRANT_DEBUG_AGENT=<agent>,<orbit deg>,<zoom 0..2>: one agent framed
    var showcase: ?struct { agent: usize, orbit: f32, zoom: u8 } = null;
    /// screenshot aid for the showcase: the agent fires and hops on a loop
    var debug_motion: bool = false;
    /// ZIGRANT_DEBUG_CAM=x,y,z,yaw,pitch (degrees): a fixed title camera
    var debug_cam: ?[5]f32 = null;
    /// screenshot aid: turn the view this many degrees at each round start
    var debug_yaw: ?f32 = null;
    var sens_from_cli: bool = false;
    var debug_ads: bool = false;
    /// ZIGRANT_DEMO=<skin index>: autopilot footage for the README
    var demo: bool = false;
    /// equipped skin per weapon (saved), and which still need sending
    var loadout: [wpn.COUNT]u8 = @splat(0);
    var equip_pending: [wpn.COUNT]bool = @splat(false);
    /// your kills this round (kill sound / banner step)
    var round_kills: u32 = 0;
    /// gun inspect animation time left / total
    var inspect_t: f32 = 0;
    var inspect_len: f32 = 0;
    var renderer_ready = false;
    /// placeholder world for the title screen
    var title_world: game.Game = undefined;

    var keys: [512]bool = @splat(false);
    var pressed: [512]bool = @splat(false);
    var mouse_l = false;
    var mouse_r = false;
    var mouse_l_pressed = false;
    /// a click that hasn't reached a sim tick yet (fast taps press+release in one frame)
    var fire_latch = false;
    /// shop item clicked, sent with the next command
    var pending_buy: ?u8 = null;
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

/// Equip a skin locally and queue it for the server.
pub fn equipSkin(w: wpn.WeaponId, skin: u8) void {
    state.loadout[@intFromEnum(w)] = skin;
    state.equip_pending[@intFromEnum(w)] = true;
    saveSettings();
}

fn startSession(kind: Session) void {
    stopSession();
    state.equip_pending = @splat(true);
    state.round_kills = 0;
    const target: NetClientMod.Target = switch (kind) {
        .direct => |a| blk: {
            state.mode = .remote;
            break :blk .{ .udp = a };
        },
        .online => blk: {
            state.mode = .remote;
            break :blk .{ .ws = state.server_url };
        },
        .practice, .trainer => blk: {
            state.mode = .practice;
            state.ui.trainer = kind == .trainer;
            state.ui.trainer_over = false;
            state.ui.range = .{};
            state.local.start(.{
                .port = 0,
                .difficulty = state.ui.difficulty,
                .practice = kind == .practice,
                .trainer = kind == .trainer,
                .rich = state.demo,
                .seed = @truncate(@as(u128, @bitCast(@as(i128, udp.nowNs(state.io))))),
            }) catch |e| {
                setStatus("Failed to start local server: {s}", .{@errorName(e)});
                return;
            };
            state.local_running = true;
            break :blk .{ .udp = udp.loopback(state.local.server.port()) };
        },
    };
    const room: NetClientMod.RoomChoice = switch (kind) {
        .online => |r| r,
        else => .{},
    };
    state.net.initRoom(state.io, target, state.name_buf[0..state.name_len], state.autopilot, room) catch |e| {
        setStatus("Network error: {s}", .{@errorName(e)});
        return;
    };
    state.ui.result = .{};
    if (kind == .online) if (state.auth.token()) |t| state.net.setAuth(t);
    state.net_active = true;
    state.num_feed = 0;
    state.last_round = 0;
    setStatus("Connecting...", .{});
    state.r.num_tracers = 0;
    state.r.num_sparks = 0;
    state.r.num_bursts = 0;
}

fn setOnline(v: []const u8) void {
    const n = @min(v.len, state.online_buf.len);
    @memcpy(state.online_buf[0..n], v[0..n]);
    state.online_arg = state.online_buf[0..n];
}

fn setServerUrl(url: []const u8) void {
    const n = @min(url.len, state.server_url_buf.len);
    @memcpy(state.server_url_buf[0..n], url[0..n]);
    state.server_url = state.server_url_buf[0..n];
}

/// Start what a title menu item stands for.
fn activateMenu(item: hud.MenuItem) void {
    const ui = &state.ui;
    switch (item) {
        .practice => beginSession(.practice),
        .trainer => beginSession(.trainer),
        .quick => beginSession(.{ .online = .{ .request = .quick } }),
        // ranked needs an account: start signing in instead (the server
        // would only turn us away)
        .ranked => if (state.auth.status() == .signed_in)
            beginSession(.{ .online = .{ .request = .ranked } })
        else
            state.auth.begin(),
        .create => beginSession(.{ .online = .{ .request = .create } }),
        .join => {
            if (!ui.entering_code) {
                ui.entering_code = true;
                ui.code_len = 0;
            } else if (ui.code_len == proto.ROOM_CODE_LEN) {
                beginSession(.{ .online = .{ .request = .join, .code = ui.code_buf[0..ui.code_len] } });
            }
        },
    }
}

fn beginSession(kind: Session) void {
    state.ui.started = true;
    state.ui.entering_code = false;
    state.status_len = 0;
    startSession(kind);
    if (!state.autopilot) sapp.lockMouse(true);
}

fn backToTitle() void {
    stopSession();
    state.ui.started = false;
    state.ui.paused = false;
    state.ui.buy_open = false;
    state.ui.room_len = 0;
    state.ui.trainer = false;
    state.mode = .title;
    sapp.lockMouse(false);
}

/// Title menu keys: arrows to choose, enter to start, typing a room code.
fn titleKey(k: sapp.Keycode) void {
    const ui = &state.ui;
    if (ui.profile_open) {
        if (k == .ESCAPE or k == .P) ui.profile_open = false;
        return;
    }
    if (!ui.entering_code) switch (k) {
        .N => if (state.auth.status() != .signed_in) state.auth.begin(),
        .L => if (state.auth.status() == .signed_in) {
            state.auth.signOut();
            ui.profile = .{};
        },
        .P => {
            ui.profile_open = true;
            state.prof_last_ns = 0; // fetch it fresh
        },
        else => {},
    };
    if (ui.entering_code) switch (k) {
        .BACKSPACE => if (ui.code_len > 0) {
            ui.code_len -= 1;
        },
        .ESCAPE => ui.entering_code = false,
        .ENTER, .KP_ENTER => activateMenu(.join),
        else => {},
    } else switch (k) {
        .UP, .W => ui.menu_sel = @enumFromInt((@intFromEnum(ui.menu_sel) + hud.MenuItem.count - 1) % hud.MenuItem.count),
        .DOWN, .S => ui.menu_sel = @enumFromInt((@intFromEnum(ui.menu_sel) + 1) % hud.MenuItem.count),
        .ENTER, .KP_ENTER, .SPACE => activateMenu(ui.menu_sel),
        else => {},
    }
}

/// Text from the game server: your profile, a match result, a refused
/// sign-in.
fn onServerText(data: []const u8) void {
    var buf: [32 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const al = fba.allocator();
    const Head = struct { t: []const u8 = "" };
    const head = std.json.parseFromSliceLeaky(Head, al, data, .{ .ignore_unknown_fields = true }) catch return;
    const ui = &state.ui;
    if (std.mem.eql(u8, head.t, "profile")) {
        const P = struct {
            name: []const u8 = "",
            level: u32 = 1,
            xp_into: u32 = 0,
            xp_need: u32 = 600,
            mmr: i32 = 1000,
            matches: u32 = 0,
            wins: u32 = 0,
            kills: u64 = 0,
            deaths: u64 = 0,
            assists: u64 = 0,
            damage: u64 = 0,
            history: []const hud.MatchLine = &.{},
        };
        const p = std.json.parseFromSliceLeaky(P, al, data, .{ .ignore_unknown_fields = true }) catch return;
        var pr: hud.Profile = .{ .valid = true, .level = p.level, .xp_into = p.xp_into, .xp_need = p.xp_need, .mmr = p.mmr, .matches = p.matches, .wins = p.wins, .kills = p.kills, .deaths = p.deaths, .assists = p.assists, .damage = p.damage };
        pr.name_len = @min(p.name.len, pr.name_buf.len);
        @memcpy(pr.name_buf[0..pr.name_len], p.name[0..pr.name_len]);
        pr.n_history = @min(p.history.len, pr.history.len);
        @memcpy(pr.history[0..pr.n_history], p.history[0..pr.n_history]);
        ui.profile = pr;
    } else if (std.mem.eql(u8, head.t, "result")) {
        const R = struct { won: bool = false, xp: u32 = 0, mmr_delta: i32 = 0, ranked: bool = false, level_up: bool = false };
        const r = std.json.parseFromSliceLeaky(R, al, data, .{ .ignore_unknown_fields = true }) catch return;
        ui.result = .{ .valid = true, .won = r.won, .xp = r.xp, .mmr_delta = r.mmr_delta, .ranked = r.ranked, .level_up = r.level_up };
        if (r.level_up) audio.play(.kill, 0.8, 0);
    } else if (std.mem.eql(u8, head.t, "auth_error")) {
        std.log.warn("the server refused the sign-in: {s}", .{data});
    }
}

/// On the title, signed in: fetch your profile from the lobby now and then.
fn titleProfile() void {
    const now = udp.nowNs(state.io);
    if (state.prof_active) {
        var buf: [16 * 1024]u8 = undefined;
        if (!state.prof_sent and state.prof_ws.state() == .open) {
            if (state.auth.token()) |t| {
                var nc: [5000]u8 = undefined;
                const msg = std.fmt.bufPrint(&nc, "{{\"t\":\"auth\",\"token\":\"{s}\"}}", .{t}) catch "";
                state.prof_ws.sendText(msg);
            }
            state.prof_sent = true;
        }
        var done = false;
        while (state.prof_ws.poll(&buf)) |msg| if (msg.kind == .text) {
            onServerText(msg.data);
            done = true;
        };
        const st = state.prof_ws.state();
        if (done or st == .failed or st == .closed or now - state.prof_started_ns > 10 * std.time.ns_per_s) {
            state.prof_ws.close();
            state.prof_active = false;
        }
        return;
    }
    if (state.ui.started or state.auth.status() != .signed_in) return;
    // every 2 minutes, or right away when there's nothing yet
    const due: i96 = if (state.ui.profile.valid) 120 * std.time.ns_per_s else 15 * std.time.ns_per_s;
    if (state.prof_last_ns != 0 and now - state.prof_last_ns < due) return;
    if (state.auth.token() == null) return;
    state.prof_last_ns = now;
    state.prof_ws.start(state.io, state.server_url) catch return;
    state.prof_active = true;
    state.prof_sent = false;
    state.prof_started_ns = now;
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
    state.auth.init(state.io);
    hud.init();

    // the renderer only needs the static map geometry
    const map = mapmod.Map.init();
    state.r.init(&map);
    state.renderer_ready = true;
    // web: the sculpted art streams in from art/ (desktop embeds it)
    artfetch.start(&state.r);
    state.title_world = game.Game.init(0, .normal);
    setupTitleLineup(&state.title_world);
    if (state.showcase) |_| {
        const a = &state.title_world.agents[0];
        state.title_world.num_agents = 1;
        a.pos = .{ .x = SHOW_X, .y = 0, .z = SHOW_Z };
        a.yaw = std.math.pi;
        a.pitch = -0.05;
        a.crouch = 0;
        // plain weapons: their sculpted models (skins use the box builder)
        for (&a.skins) |*sk| sk.* = 0;
    }

    state.pass_action.colors[0] = .{
        .load_action = .CLEAR,
        .clear_value = .{ .r = 0.62, .g = 0.7, .b = 0.8, .a = 1 },
    };

    if (state.online_arg) |s| {
        // quick | create | a room code: straight into an online match
        const choice: NetClientMod.RoomChoice = if (std.mem.eql(u8, s, "quick"))
            .{ .request = .quick }
        else if (std.mem.eql(u8, s, "ranked"))
            .{ .request = .ranked }
        else if (std.mem.eql(u8, s, "create"))
            .{ .request = .create }
        else
            .{ .request = .join, .code = s };
        beginSession(.{ .online = choice });
        return;
    }
    if (state.autostart or state.connect_addr != null) {
        state.ui.started = true;
        startSession(if (state.connect_addr) |a| .{ .direct = a } else if (state.autostart_trainer) .trainer else .practice);
        if (!state.autopilot) sapp.lockMouse(true);
    }
}

const TITLE_X: f32 = -24;
const SHOW_X: f32 = -24;
const SHOW_Z: f32 = -19;
const TITLE_Z: f32 = -22;

fn setupTitleLineup(g: *game.Game) void {
    const loadout = [_]wpn.WeaponId{ .vesper, .halberd, .longshot, .mistral, .brawler };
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
        a.skins[@intFromEnum(w)] = @intCast((i + 2) % skins.skins.len);
        if (wpn.get(w).slot == .secondary) {
            a.primary = null;
            a.secondary = w;
            a.slot = .secondary;
        } else {
            a.primary = w;
            a.slot = .primary;
        }
    }
}

// ---------------------------------------------------------------------------
// settings persistence: ~/.zigrant_settings ("sens 0.40\nscoped 1.00\n")

const FILE = opaque {};
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern "c" fn fclose(f: *FILE) c_int;
extern "c" fn fread(ptr: [*]u8, size: usize, n: usize, f: *FILE) usize;
extern "c" fn fwrite(ptr: [*]const u8, size: usize, n: usize, f: *FILE) usize;

fn settingsPath(buf: []u8) ?[*:0]const u8 {
    const home = getenv("HOME") orelse getenv("USERPROFILE") orelse return null;
    const p = std.fmt.bufPrint(buf, "{s}/.zigrant_settings\x00", .{std.mem.span(home)}) catch return null;
    return @ptrCast(p.ptr);
}

const is_web = @import("builtin").os.tag == .emscripten;
// web/storage.js: settings live in localStorage in the browser
extern fn zigrant_settings_load(buf: [*]u8, cap: usize) usize;
extern fn zigrant_settings_save(ptr: [*]const u8, len: usize) void;

fn readSettings(buf: []u8) usize {
    if (is_web) return zigrant_settings_load(buf.ptr, buf.len);
    var pb: [512]u8 = undefined;
    const path = settingsPath(&pb) orelse return 0;
    const f = fopen(path, "rb") orelse return 0;
    defer _ = fclose(f);
    return fread(buf.ptr, 1, buf.len, f);
}

fn writeSettings(s: []const u8) void {
    if (is_web) return zigrant_settings_save(s.ptr, s.len);
    var pb: [512]u8 = undefined;
    const path = settingsPath(&pb) orelse return;
    const f = fopen(path, "wb") orelse return;
    defer _ = fclose(f);
    _ = fwrite(s.ptr, 1, s.len, f);
}

fn loadSettings() void {
    var buf: [2048]u8 = undefined;
    const n = readSettings(&buf);
    var it = std.mem.tokenizeAny(u8, buf[0..n], " \r\n");
    while (it.next()) |k| {
        const v = it.next() orelse break;
        if (std.mem.eql(u8, k, "skin")) {
            // "skin <weapon> <skin index>"
            const sv = it.next() orelse break;
            const si = std.fmt.parseInt(u8, sv, 10) catch continue;
            for (std.enums.values(wpn.WeaponId)) |wid| {
                if (std.mem.eql(u8, @tagName(wid), v) and si < skins.skins.len) state.loadout[@intFromEnum(wid)] = si;
            }
            continue;
        }
        const x = std.fmt.parseFloat(f32, v) catch continue;
        if (std.mem.eql(u8, k, "sens")) state.ui.sensitivity = m.clamp(x, 0.01, 10);
        if (std.mem.eql(u8, k, "scoped")) state.ui.scoped_mult = m.clamp(x, 0.01, 3);
        if (std.mem.eql(u8, k, "crosshair")) state.ui.crosshair = @intFromFloat(m.clamp(x, 0, hud.crosshairs.len - 1));
        if (std.mem.eql(u8, k, "highlight")) state.ui.highlight = @intFromFloat(m.clamp(x, 0, hud.highlights.len - 1));
        if (std.mem.eql(u8, k, "volume")) audio.master = m.clamp(x, 0, 1);
        if (std.mem.eql(u8, k, "infinite_ammo")) state.ui.infinite_ammo = x != 0;
        for (std.enums.values(game.Difficulty)) |d| {
            var kb: [24]u8 = undefined;
            const name = std.fmt.bufPrint(&kb, "best_{s}", .{@tagName(d)}) catch continue;
            if (std.mem.eql(u8, k, name)) state.ui.trainer_best[@intFromEnum(d)] = @intFromFloat(m.clamp(x, 0, 10000));
        }
        if (std.mem.eql(u8, k, "effects")) audio.effects = m.clamp(x, 0, 1);
        if (std.mem.eql(u8, k, "interface")) audio.interface = m.clamp(x, 0, 1);
    }
}

fn saveSettings() void {
    var buf: [2048]u8 = undefined;
    var len = (std.fmt.bufPrint(&buf, "sens {d:.3}\nscoped {d:.3}\ncrosshair {d}\nhighlight {d}\nvolume {d:.2}\neffects {d:.2}\ninterface {d:.2}\ninfinite_ammo {d}\n", .{ state.ui.sensitivity, state.ui.scoped_mult, state.ui.crosshair, state.ui.highlight, audio.master, audio.effects, audio.interface, @intFromBool(state.ui.infinite_ammo) }) catch return).len;
    for (std.enums.values(game.Difficulty)) |d| {
        const best = state.ui.trainer_best[@intFromEnum(d)];
        if (best > 0) len += (std.fmt.bufPrint(buf[len..], "best_{s} {d}\n", .{ @tagName(d), best }) catch break).len;
    }
    for (std.enums.values(wpn.WeaponId)) |wid| {
        const si = state.loadout[@intFromEnum(wid)];
        if (si == 0) continue;
        len += (std.fmt.bufPrint(buf[len..], "skin {s} {d}\n", .{ @tagName(wid), si }) catch break).len;
    }
    writeSettings(buf[0..len]);
}

var web_was_locked = false;

const FpsState = struct { acc: f32 = 0, n: u32 = 0, fps: f32 = 0, ms: f32 = 0 };
var fps_state: FpsState = .{};

/// Averages over ~0.25 s so the readout is stable but responsive.
fn fpsUpdate(dt: f32) *const FpsState {
    fps_state.acc += dt;
    fps_state.n += 1;
    if (fps_state.acc >= 0.25) {
        const avg = fps_state.acc / @as(f32, @floatFromInt(fps_state.n));
        fps_state.fps = 1 / avg;
        fps_state.ms = avg * 1000;
        fps_state.acc = 0;
        fps_state.n = 0;
    }
    return &fps_state;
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

fn spatial(pos: Vec3, eye: Vec3, yaw: f32) struct { gain: f32, pan: f32, front: f32, dy: f32 } {
    const to = pos.sub(eye);
    const d = to.len();
    const gain = 1.0 / (1.0 + d * 0.09);
    const dir = if (d > 0.5) to.scale(1 / d) else Vec3.zero;
    const pan = dir.dot(m.rightFromYaw(yaw)) * 0.8;
    const front = if (d > 0.5) dir.dot(m.dirFromAngles(yaw, 0)) else 1;
    return .{ .gain = gain, .pan = pan, .front = front, .dy = to.y };
}

/// Someone else's footstep: louder and brighter in front, duller behind,
/// quieter from another floor.
/// Practice stats: when you first hit each target, for time to kill.
var first_hit: [game.MAX_AGENTS]f64 = @splat(0);
var last_hit: [game.MAX_AGENTS]f64 = @splat(0);

fn practiceHit(victim: u8, head: bool) void {
    const r = &state.ui.range;
    r.hits += 1;
    if (head) r.heads += 1;
    const now: f64 = state.time;
    // a new fight if this target hasn't been hit for a while
    if (first_hit[victim] == 0 or now - last_hit[victim] > 2.5) first_hit[victim] = now;
    last_hit[victim] = now;
}

fn practiceKill(victim: u8) void {
    const r = &state.ui.range;
    r.kills += 1;
    if (first_hit[victim] > 0) {
        const t: f32 = @floatCast(state.time - first_hit[victim]);
        // one-shot kills count as 0 (instant); fights that dragged on don't count
        if (t < 6) {
            r.ttk_sum += t;
            r.ttk_n += 1;
            r.last_ttk = t;
        }
    }
    first_hit[victim] = 0;
}

fn playStep(sp: anytype) void {
    var gain = sp.gain * 0.9;
    if (@abs(sp.dy) > 2.2) gain *= 0.6;
    if (sp.front < -0.25) {
        audio.play(.step_back, gain * 0.95, sp.pan * 0.85);
    } else audio.play(.step, gain, sp.pan);
}

fn shotLayer(sk: *const skins.Skin) ?audio.Sound {
    return switch (sk.shot_layer) {
        .none => null,
        .crystal => .layer_crystal,
        .plasma => .layer_plasma,
        .thunder => .layer_thunder,
        .brass => .layer_brass,
    };
}

fn shotSound(w: wpn.WeaponId) audio.Sound {
    const def = wpn.get(w);
    return switch (def.category) {
        .melee => .shot_pistol,
        .sidearm => if (def.brackets[0].body >= 39 or def.pellets > 1) .shot_heavy else .shot_pistol,
        .smg => .shot_smg,
        .shotgun => .shot_heavy,
        .rifle, .heavy => .shot_rifle,
        .sniper => .shot_sniper,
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
    if (wpn.get(shot.weapon).category == .melee) {
        // a blade: no tracer and no gunshot, a swing and a spark on contact
        state.r.triggerSwing(shot.alt);
        audio.play(.swing, 0.8, 0);
        if (g.map.raycast(shot.origin, shot.dir, game.MELEE_RANGE)) |h|
            state.r.addSparks(shot.origin.add(shot.dir.scale(h.t)), h.normal, 4, .{ 0.9, 0.85, 0.6 }, state.rng.random());
        return;
    }
    const hit = g.map.raycast(shot.origin, shot.dir, 150);
    const t = if (hit) |h| h.t else 150;
    const end = shot.origin.add(shot.dir.scale(t));
    const sk = skins.get(state.loadout[@intFromEnum(shot.weapon)]);
    state.r.addTracer(localMuzzle(a), end, true, sk.tracer);
    if (hit) |h| state.r.addSparks(end, h.normal, 5, .{ 0.9, 0.85, 0.6 }, state.rng.random());
    audio.play(shotSound(shot.weapon), 0.7, 0);
    if (shotLayer(sk)) |l| audio.play(l, 0.45, 0);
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
                if (mine and state.mode == .practice) state.ui.range.shots += 1;
                if (mine and predicted_self) continue; // already shown locally
                const a = &g.agents[e.agent];
                if (wpn.get(e.weapon).category == .melee) {
                    if (mine) state.r.triggerSwing(false);
                    audio.play(.swing, if (mine) 0.8 else sp.gain * 0.9, if (mine) 0 else sp.pan);
                    continue;
                }
                const start = if (mine) localMuzzle(a) else e.pos;
                if (!mine) state.r.ejectFrom(a, e.agent);
                const sk = skins.get(e.extra2);
                state.r.addTracer(start, e.end, mine, sk.tracer);
                audio.play(shotSound(e.weapon), if (mine) 0.7 else sp.gain * 0.9, if (mine) 0 else sp.pan);
                if (shotLayer(sk)) |l| audio.play(l, if (mine) 0.45 else sp.gain * 0.5, if (mine) 0 else sp.pan);
            },
            .impact => if (!(mine and predicted_self)) state.r.addSparks(e.pos, e.normal, 5, .{ 0.9, 0.85, 0.6 }, rnd),
            .hit => {
                state.r.addSparks(e.pos, .up, 7, .{ 0.85, 0.1, 0.1 }, rnd);
                if (e.other < g.num_agents) state.r.hitReaction(g, e.other, g.agents[e.agent].pos, e.head, false);
                if (mine and state.mode == .practice) practiceHit(e.other, e.head);
                if (e.head) {
                    // headshot: a bright burst off the helmet, seen by everyone
                    state.r.addSparks(e.pos, .up, 14, .{ 1.0, 0.92, 0.7 }, rnd);
                    state.r.addLight(e.pos, .{ 6, 5, 3.5 }, 2.5);
                }
                if (mine) {
                    state.ui.hitmarker_t = 0.15;
                    state.ui.hitmarker_head = e.head;
                    audio.play(if (e.head) .hit_head else .hit_body, 0.6, 0);
                }
                if (e.other == me) state.ui.damage_t = 0.6;
            },
            .kill => {
                if (e.extra == 0 and e.other < g.num_agents and e.agent != e.other) state.r.hitReaction(g, e.other, g.agents[e.agent].pos, e.head, true);
                if (mine and e.other != me and state.mode == .practice) practiceKill(e.other);
                if (e.extra == 0) pushFeed(.{ .killer = e.agent, .victim = e.other, .weapon = e.weapon, .head = e.head, .t = 6 });
                const sk = skins.get(e.extra2);
                if (mine and e.other != me and e.extra == 0) {
                    state.round_kills += 1;
                    if (audio.killSound(@intFromEnum(sk.kill_set), state.round_kills)) |ks| {
                        audio.play(ks, 0.7, 0);
                    } else audio.play(.kill, 0.6, 0);
                    state.ui.banner_t = 2.2;
                    state.ui.banner_n = state.round_kills;
                    state.ui.banner_skin = if (sk.banner) e.extra2 else 0;
                    state.ui.banner_head = e.head;
                }
                // round-ending kill: the killer's skin finisher, seen by everyone
                const vteam = g.agents[e.other].team;
                if (e.extra == 0 and sk.finisher != .none and g.teamAlive(vteam) == 0 and g.agents[e.agent].team != vteam) {
                    state.r.addFinisher(e.pos, sk.finisher, sk.glow, rnd);
                    const fs: audio.Sound = switch (sk.finisher) {
                        .shatter => .finisher_shatter,
                        .implode => .finisher_implode,
                        else => .finisher_nova,
                    };
                    audio.play(fs, @max(sp.gain, 0.5), sp.pan);
                }
            },
            .footstep => if (!mine) playStep(sp) else audio.play(.step, 0.18, 0),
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
                state.round_kills = 0;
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
    if (state.mode == .practice) cmd.restart = keyPressed(.ENTER) or keyPressed(.KP_ENTER);
    cmd.infinite_ammo = state.mode == .practice and state.ui.infinite_ammo;
    // the aim trainer: a new session starts the stats over
    if (state.ui.trainer and cmd.restart) {
        state.ui.range = .{};
        state.ui.trainer_over = false;
        first_hit = @splat(0);
    }
    if (state.mode == .practice and keyPressed(.BACKSPACE)) state.ui.range = .{};
    for (state.equip_pending, 0..) |pending, wi| {
        if (!pending) continue;
        cmd.equip = .{ @intCast(wi), state.loadout[wi] };
        state.equip_pending[wi] = false;
        break;
    }

    const shop_open = state.ui.buy_open and (g.phase == .buy or state.ui.trainer);
    if (shop_open or (state.debug_ads and state.pending_buy != null and g.phase == .buy)) {
        cmd.buy = state.pending_buy;
        state.pending_buy = null;
    }
    if (!shop_open) {
        // trackpad-friendly alternatives: J fires, K aims/scopes
        cmd.fire = state.mouse_l or state.fire_latch or key(.J);
        cmd.scope = state.mouse_r or key(.K) or state.debug_ads;
        if (keyPressed(._1)) cmd.switch_slot = .primary;
        if (keyPressed(._2)) cmd.switch_slot = .secondary;
        if (keyPressed(._3)) cmd.switch_slot = .melee;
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
    artfetch.frame();
    if (state.demo and sapp.mouseShown()) sapp.showMouse(false);
    // browser: the practice server runs in this page, ticked from here
    if (state.mode == .practice) state.local.pump();
    // browser: Esc releases the mouse before the game sees the key, so
    // losing the pointer lock mid-game pauses (but not when the game let go
    // of it itself, for the shop or the collection screen)
    if (is_web) {
        const locked = sapp.mouseLocked();
        const menu = state.ui.buy_open or state.ui.collection_open;
        if (web_was_locked and !locked and !menu and state.ui.started and !state.ui.paused and !state.autopilot) {
            state.ui.paused = true;
            state.keys = @splat(false);
            state.mouse_l = false;
            state.mouse_r = false;
        }
        web_was_locked = locked;
    }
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

    // the title's sign-in line, and your profile
    {
        const st = state.auth.status();
        ui.auth = .{
            .signed_in = st == .signed_in,
            .name = state.auth.name(),
            .code = if (st == .waiting) state.auth.userCode() else "",
            .url = if (st == .waiting) state.auth.verifyUrl() else "",
            .working = st == .working,
            .err = if (st == .failed) state.auth.errorText() else "",
        };
        if (st != .signed_in and ui.profile.valid) ui.profile = .{};
        titleProfile();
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
    if ((!ui.started or ui.paused) and keyPressed(.V)) ui.collection_open = !ui.collection_open;
    if (ui.collection_open and keyPressed(.ESCAPE)) ui.collection_open = false;
    if (ui.paused) {
        const big = key(.LEFT_SHIFT) or key(.RIGHT_SHIFT);
        const step: f32 = if (big) 0.1 else 0.01;
        var changed = false;
        if (keyPressed(.MINUS)) {
            ui.sensitivity = @max(0.01, ui.sensitivity - step);
            changed = true;
        }
        if (keyPressed(.EQUAL)) {
            ui.sensitivity = @min(10, ui.sensitivity + step);
            changed = true;
        }
        if (keyPressed(.COMMA)) {
            ui.scoped_mult = @max(0.01, ui.scoped_mult - step);
            changed = true;
        }
        if (keyPressed(.PERIOD)) {
            ui.scoped_mult = @min(3, ui.scoped_mult + step);
            changed = true;
        }
        if (keyPressed(.X)) {
            ui.crosshair = @intCast((ui.crosshair + 1) % hud.crosshairs.len);
            changed = true;
        }
        if (keyPressed(.O)) {
            ui.highlight = @intCast((ui.highlight + 1) % hud.highlights.len);
            changed = true;
        }
        if (keyPressed(.U)) {
            ui.infinite_ammo = !ui.infinite_ammo;
            changed = true;
        }
        // volumes in steps of 10% (1% with shift): [ ] master, ; ' effects,
        // 9 0 interface; M mutes / unmutes
        const vstep: f32 = if (big) 0.01 else 0.1;
        const vols = [_]struct { v: *f32, down: sapp.Keycode, up: sapp.Keycode }{
            .{ .v = &audio.master, .down = .LEFT_BRACKET, .up = .RIGHT_BRACKET },
            .{ .v = &audio.effects, .down = .SEMICOLON, .up = .APOSTROPHE },
            .{ .v = &audio.interface, .down = ._9, .up = ._0 },
        };
        for (vols) |vk| {
            if (keyPressed(vk.down)) {
                vk.v.* = @max(0, @round((vk.v.* - vstep) * 100) / 100);
                changed = true;
            }
            if (keyPressed(vk.up)) {
                vk.v.* = @min(1, @round((vk.v.* + vstep) * 100) / 100);
                changed = true;
            }
        }
        if (keyPressed(.M)) {
            if (audio.master > 0) {
                ui.unmute_to = audio.master;
                audio.master = 0;
            } else audio.master = if (ui.unmute_to > 0) ui.unmute_to else 1;
            changed = true;
        }
        if (changed and audio.master > 0) audio.play(.buy, 0.5, 0);
        if (changed) saveSettings();
        if (keyPressed(.Q)) {
            // leave the match for the title menu
            backToTitle();
            return;
        }
    }

    var eye: Vec3 = .zero;
    var yaw: f32 = 0;
    var pitch: f32 = 0;
    var have_view = false;
    var my_team: game.Team = .attack;

    if (state.net_active) {
        const net = &state.net;
        net.pump();
        while (net.takeText()) |t| onServerText(t);
        switch (net.state) {
            .connecting => {},
            .connected => if (net.have_snapshot) {
                state.status_len = 0;
                ui.room_buf = net.accepted.room;
                ui.room_len = net.accepted.room_len;
                ui.room_private = net.accepted.private;
            },
            .rejected => setStatus("{s} - click to go back", .{net.reject_reason.text()}),
            .timed_out => if (net.linkError()) |why|
                setStatus("Can't reach the server ({s}) - click to go back", .{why})
            else
                setStatus("Connection lost - click to go back", .{}),
        }
        const g = &net.world;
        const me = &g.agents[net.agent];

        // mouse look (applied every frame for responsiveness)
        if (!ui.paused and net.have_snapshot) {
            const w = wpn.get(me.weapon());
            // scoped: scale by the zoom (tan ratio of the FOVs) times the
            // scoped multiplier, so 1.0 keeps the same feel at the crosshair
            var zoom: f32 = 1;
            if (me.scoped) zoom = ui.scoped_mult / w.zoomAt(me.zoom_level);
            const sens = YAW_DEG_PER_COUNT * std.math.pi / 180.0 * ui.sensitivity * zoom;
            state.yaw = m.wrapAngle(state.yaw + state.mouse_dx * sens);
            state.pitch = m.clamp(state.pitch - state.mouse_dy * sens, -1.5, 1.5);
        }

        if (!ui.paused) {
            if (keyPressed(.B)) ui.buy_open = !ui.buy_open;
            ui.scoreboard = key(.TAB);
            // inspect (Y); firing, aiming or switching cancels it
            if (keyPressed(.Y) and state.inspect_t <= 0 and me.alive and me.reload_t <= 0) {
                state.inspect_len = if (skins.get(me.skins[@intFromEnum(me.weapon())]).flourish) 2.6 else 2.0;
                state.inspect_t = state.inspect_len;
                audio.play(.inspect, 0.5, 0);
            }
            if (state.mouse_l or state.mouse_r or keyPressed(._1) or keyPressed(._2) or keyPressed(._3) or me.reload_t > 0) state.inspect_t = 0;
        }
        if (state.inspect_t > 0) state.inspect_t = @max(0, state.inspect_t - dt);
        if (state.inspect_t <= 0) state.inspect_len = 0;
        if (g.phase != .buy and !ui.trainer and getenv("ZIGRANT_DEBUG_SHOP") == null) ui.buy_open = false;
        // aim trainer: a session just ended, keep the best
        if (ui.trainer) {
            const over = g.phase == .round_end;
            if (over and !ui.trainer_over) {
                const d = @intFromEnum(ui.difficulty);
                ui.trainer_new_best = ui.range.kills > ui.trainer_best[d];
                if (ui.trainer_new_best) {
                    ui.trainer_best[d] = ui.range.kills;
                    saveSettings();
                }
                ui.buy_open = false;
            }
            ui.trainer_over = over;
            if (over and keyPressed(.Q)) {
                backToTitle();
                return;
            }
        }
        // the shop uses a free cursor; gameplay uses a locked one
        if (!ui.paused and !state.autopilot) {
            if (ui.buy_open and sapp.mouseLocked()) sapp.lockMouse(false);
            if (!ui.buy_open and !sapp.mouseLocked() and sapp.isvalid()) sapp.lockMouse(true);
        }

        // fixed-rate simulation ticks
        const n = net.ticksDue(frame_dt);
        for (0..n) |_| {
            const out = net.tick(buildCmd());
            state.fire_latch = false;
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
                if (state.debug_yaw) |dy| state.yaw = m.wrapAngle(state.yaw + dy * std.math.pi / 180.0);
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
        .fps = fpsUpdate(dt).fps,
        .frame_ms = fps_state.ms,
        .practice = state.mode == .practice,
        .trainer = state.ui.trainer,
        .loadout = state.loadout,
        .status = state.status_buf[0..state.status_len],
    };
    var world: *const game.Game = &state.title_world;
    if (have_view) {
        const g = &state.net.world;
        world = g;
        const va = &g.agents[state.spectate];
        const w = wpn.get(va.weapon());
        if (va.scoped and va.alive) {
            // magnification divides tan(fov/2)
            const z = w.zoomAt(va.zoom_level);
            vfov = 2 * std.math.atan(@tan(vfov * std.math.pi / 360.0) / z) * 180 / std.math.pi;
        }
        view = .{
            .eye = eye,
            .yaw = yaw,
            .pitch = pitch,
            .fov_y = vfov,
            .aspect = aspect,
            .viewer = state.spectate,
            .show_viewmodel = va.alive,
            .bob = state.bob,
            .inspect = if (state.spectate == state.net.agent and state.inspect_len > 0) 1 - state.inspect_t / state.inspect_len else 0,
            .inspect_flourish = skins.get(va.skins[@intFromEnum(va.weapon())]).flourish,
            .outline_color = hud.highlights[@min(state.ui.highlight, hud.highlights.len - 1)].color,
            .my_team = my_team,
            .time = state.time,
        };
        hud_view.me = state.net.agent;
        hud_view.spectate = state.spectate;
        hud_view.ping_ms = state.net.rtt_ms;
    } else {
        // title backdrop: slow camera drift in front of an operator lineup
        const t = state.time;
        var e = if (state.debug_lineup) Vec3{ .x = TITLE_X - 0.2, .y = 1.4, .z = TITLE_Z + 4.4 } else Vec3{ .x = TITLE_X + @sin(t * 0.13) * 1.4, .y = 1.45 + @sin(t * 0.21) * 0.08, .z = TITLE_Z + 6.2 + @sin(t * 0.09) * 0.4 };
        var to = (if (state.debug_lineup) Vec3{ .x = TITLE_X - 0.2, .y = 1.1, .z = TITLE_Z } else Vec3{ .x = TITLE_X - 0.9, .y = 1.15, .z = TITLE_Z }).sub(e).norm();
        if (state.debug_cam) |dc| {
            e = .{ .x = dc[0], .y = dc[1], .z = dc[2] };
            const yw = dc[3] * std.math.pi / 180.0;
            const pt = dc[4] * std.math.pi / 180.0;
            to = (Vec3{ .x = @sin(yw) * @cos(pt), .y = @sin(pt), .z = -@cos(yw) * @cos(pt) }).norm();
        }
        if (state.showcase != null and state.debug_motion) {
            // fire ~3 times a second (the kick follows the synced recoil)
            // and leave the ground for half a second every two
            const a = &state.title_world.agents[0];
            a.recoil = @mod(t * 3.0, 1.0) * 0.02;
            a.on_ground = @mod(t, 2.0) > 0.5;
        }
        if (state.showcase) |sc| {
            // the agent faces +z (yaw pi); orbit around it
            const dist: f32 = switch (sc.zoom) { 0 => 3.3, 1 => 1.6, else => 0.62 };
            const h: f32 = switch (sc.zoom) { 0 => 1.0, 1 => 1.35, else => 1.68 };
            const ang = sc.orbit * std.math.pi / 180.0;
            const target: Vec3 = .{ .x = SHOW_X, .y = h, .z = SHOW_Z };
            e = target.add(.{ .x = @sin(ang) * dist, .y = 0.05 * dist, .z = @cos(ang) * dist });
            to = target.sub(e).norm();
        }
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
    for (state.r.tinks[0..state.r.num_tinks]) |t| {
        const sp = spatial(t.p, view.eye, view.yaw);
        audio.play(if (t.shell) .tink_shell else .tink, sp.gain * t.loud * 0.45, sp.pan);
    }
    // record all sokol-gl / debugtext geometry before any pass
    if (!((state.debug_lineup or state.showcase != null or state.debug_cam != null) and !have_view)) hud.draw(world, ui, &hud_view, dt);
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
            if (!ui.started and !ui.collection_open) titleKey(e.key_code);
            if (e.key_code == .ESCAPE and ui.started) {
                if (ui.buy_open) {
                    ui.buy_open = false;
                } else {
                    ui.paused = true;
                    sapp.lockMouse(false);
                }
            }
        },
        .CHAR => if (!ui.started and ui.entering_code) {
            // room codes: letters and digits from the code alphabet
            const ch = std.ascii.toUpper(@as(u8, @truncate(e.char_code)));
            if (e.char_code < 128 and std.mem.indexOfScalar(u8, proto.ROOM_ALPHABET, ch) != null and ui.code_len < ui.code_buf.len) {
                ui.code_buf[ui.code_len] = ch;
                ui.code_len += 1;
            }
        },
        .KEY_UP => {
            const k: usize = @intCast(@intFromEnum(e.key_code));
            if (k < state.keys.len) state.keys[k] = false;
        },
        .MOUSE_DOWN => {
            if (ui.collection_open) {
                if (e.mouse_button == .LEFT) switch (hud.collectionHit(e.mouse_x, e.mouse_y)) {
                    .none => {},
                    .close => ui.collection_open = false,
                    .weapon => |wi| ui.coll_weapon = wi,
                    .skin => |si| equipSkin(@enumFromInt(ui.coll_weapon), si),
                    .skin_all => |si| for (std.enums.values(wpn.WeaponId)) |wid| equipSkin(wid, si),
                };
                return;
            }
            if (!ui.started) {
                if (hud.titleHit(e.mouse_x, e.mouse_y)) |item| {
                    ui.menu_sel = item;
                    activateMenu(item);
                }
                return;
            }
            if (state.net_active and (state.net.state == .timed_out or state.net.state == .rejected)) {
                // back to the title, with what went wrong still showing
                backToTitle();
                return;
            }
            if (ui.paused) {
                ui.paused = false;
                sapp.lockMouse(true);
                return;
            }
            if (ui.buy_open) {
                if (e.mouse_button == .LEFT) {
                    if (hud.buyItemAt(e.mouse_x, e.mouse_y)) |i| state.pending_buy = i;
                }
                return;
            }
            // re-lock if the OS dropped the lock, but still treat it as a shot
            if (!sapp.mouseLocked()) sapp.lockMouse(true);
            if (state.debug_input) std.log.info("mouse down: button={s} locked={}", .{ @tagName(e.mouse_button), sapp.mouseLocked() });
            switch (e.mouse_button) {
                .LEFT => {
                    state.mouse_l = true;
                    state.mouse_l_pressed = true;
                    state.fire_latch = true;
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
        .MOUSE_MOVE => if (sapp.mouseLocked() and !ui.collection_open) {
            state.mouse_dx += e.mouse_dx;
            state.mouse_dy += e.mouse_dy;
        } else {
            ui.mouse_x = e.mouse_x;
            ui.mouse_y = e.mouse_y;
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
    artfetch.shutdown();
    audio.shutdown();
    sdtx.shutdown();
    sgl.shutdown();
    sg.shutdown();
}

pub fn main(init_: std.process.Init) !void {
    state.io = init_.io;
    const arena = init_.arena.allocator();
    loadSettings();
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
        } else if (std.mem.eql(u8, a, "--online") and i + 1 < args.len) {
            i += 1;
            setOnline(args[i]);
        } else if (std.mem.eql(u8, a, "--server") and i + 1 < args.len) {
            i += 1;
            setServerUrl(args[i]);
        } else if (std.mem.eql(u8, a, "--name") and i + 1 < args.len) {
            i += 1;
            state.name_len = @min(args[i].len, state.name_buf.len);
            @memcpy(state.name_buf[0..state.name_len], args[i][0..state.name_len]);
        } else if (std.mem.eql(u8, a, "--sens") and i + 1 < args.len) {
            i += 1;
            state.ui.sensitivity = m.clamp(std.fmt.parseFloat(f32, args[i]) catch state.ui.sensitivity, 0.01, 10);
            state.sens_from_cli = true;
        } else if (std.mem.eql(u8, a, "--scoped-sens") and i + 1 < args.len) {
            i += 1;
            state.ui.scoped_mult = m.clamp(std.fmt.parseFloat(f32, args[i]) catch state.ui.scoped_mult, 0.01, 3);
            state.sens_from_cli = true;
        } else if (std.mem.eql(u8, a, "--practice")) {
            state.autostart = true;
        } else if (std.mem.eql(u8, a, "--trainer")) {
            state.autostart = true;
            state.autostart_trainer = true;
        } else if (std.mem.eql(u8, a, "--difficulty") and i + 1 < args.len) {
            i += 1;
            state.ui.difficulty = std.meta.stringToEnum(game.Difficulty, args[i]) orelse state.ui.difficulty;
        } else if (std.mem.eql(u8, a, "--autopilot")) {
            state.autopilot = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print("usage: zigrant [--connect host[:port]] [--name NAME] [--practice | --trainer [--difficulty easy|normal|hard]] [--autopilot] [--sens S] [--scoped-sens M]\n", .{});
            return;
        }
    }
    if (getenv("ZIGRANT_SERVER")) |v| setServerUrl(std.mem.span(v));
    if (getenv("ZIGRANT_ONLINE")) |v| setOnline(std.mem.span(v));
    if (getenv("ZIGRANT_AUTOSTART") != null) state.autostart = true;
    if (getenv("ZIGRANT_AUTOPILOT") != null) state.autopilot = true;
    if (getenv("ZIGRANT_DEMO")) |v| {
        // a bot plays for you on a rich server; skins are not saved
        state.demo = true;
        state.autopilot = true;
        state.autostart = true;
        const si = std.fmt.parseInt(u8, std.mem.span(v), 10) catch 0;
        if (si < skins.skins.len) state.loadout = @splat(si);
    }
    if (getenv("ZIGRANT_PERF") != null) state.perf = true;
    if (getenv("ZIGRANT_DEBUG_INPUT") != null) state.debug_input = true;
    if (getenv("ZIGRANT_DEBUG_SHOP") != null) state.ui.buy_open = true;
    // screenshots of the pause menu
    if (getenv("ZIGRANT_DEBUG_PAUSE") != null) state.ui.paused = true;
    if (getenv("ZIGRANT_DEBUG_SWING") != null) render.Renderer.debug_swing = true;
    if (getenv("ZIGRANT_DEBUG_WEAPON")) |v| render.Renderer.debug_vm_weapon = std.meta.stringToEnum(wpn.WeaponId, std.mem.span(v));
    // screenshots of the agents: no menu, camera close to the lineup
    if (getenv("ZIGRANT_DEBUG_LINEUP")) |v| {
        state.debug_lineup = true;
        render.agent_design_offset = std.fmt.parseInt(usize, std.mem.span(v), 10) catch 0;
    }
    if (getenv("ZIGRANT_DEBUG_CAM")) |v| {
        var it = std.mem.splitScalar(u8, std.mem.span(v), ',');
        var dc: [5]f32 = .{ 0, 1.6, 0, 0, 0 };
        for (&dc) |*x| x.* = std.fmt.parseFloat(f32, it.next() orelse break) catch x.*;
        state.debug_cam = dc;
    }
    if (getenv("ZIGRANT_DEBUG_AGENT")) |v| {
        var it = std.mem.splitScalar(u8, std.mem.span(v), ',');
        const ai = std.fmt.parseInt(usize, it.next() orelse "0", 10) catch 0;
        const orbit = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0;
        const zoom = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
        state.showcase = .{ .agent = ai, .orbit = orbit, .zoom = zoom };
        render.agent_design_offset = ai;
    }
    if (getenv("ZIGRANT_DEBUG_COLLECTION") != null) state.ui.collection_open = true;
    if (getenv("ZIGRANT_DEBUG_MOTION") != null) state.debug_motion = true;
    if (getenv("ZIGRANT_DEBUG_YAW")) |v| state.debug_yaw = std.fmt.parseFloat(f32, std.mem.span(v)) catch null;
    if (getenv("ZIGRANT_DEBUG_ADS")) |v| {
        // screenshot aid: buy the named weapon and hold aim
        state.debug_ads = true;
        for (wpn.shop, 0..) |it, si| {
            if (it == .weapon and std.mem.eql(u8, @tagName(it.weapon), std.mem.span(v))) state.pending_buy = @intCast(si);
        }
    }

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
