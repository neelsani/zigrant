//! Signing in with id.neels.dev, for online rank and progress.
//!
//! Browser: the page does the OAuth redirect (web/shell.html, web/auth.js)
//! and keeps the tokens in localStorage; this just asks it.
//! Desktop: the device flow. The game asks Rauthy for a code, opens the
//! browser at the page where you approve it, shows the code, and polls
//! until you do. The tokens are kept in ~/.zigrant_auth (readable only by
//! you) and renewed with the refresh token when the ID token runs out.
//!
//! The game server checks the ID token itself (src/server/accounts.zig).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const ISSUER = "https://id.neels.dev/auth/v1";
pub const CLIENT_ID = "zigrant";

pub const is_web = builtin.os.tag == .emscripten;

pub const Status = enum {
    signed_out,
    /// asking for a device code / swapping tokens
    working,
    /// waiting for you to approve `userCode()` at `verifyUrl()`
    waiting,
    signed_in,
    failed,
};

pub const Auth = if (is_web) WebAuth else NativeAuth;

// ---------------------------------------------------------------------------
// browser

extern fn zigrant_auth_begin() void;
extern fn zigrant_auth_token(buf: [*]u8, cap: usize) usize;
extern fn zigrant_auth_name(buf: [*]u8, cap: usize) usize;
extern fn zigrant_auth_sign_out() void;

const WebAuth = struct {
    tok_buf: [4096]u8 = undefined,
    name_buf: [32]u8 = undefined,

    pub fn init(a: *WebAuth, io: Io) void {
        _ = io;
        a.* = .{};
    }

    pub fn status(a: *WebAuth) Status {
        return if (a.token() != null) .signed_in else .signed_out;
    }

    pub fn begin(a: *WebAuth) void {
        _ = a;
        zigrant_auth_begin();
    }

    pub fn token(a: *WebAuth) ?[]const u8 {
        const n = zigrant_auth_token(&a.tok_buf, a.tok_buf.len);
        return if (n == 0) null else a.tok_buf[0..n];
    }

    pub fn name(a: *WebAuth) []const u8 {
        return a.name_buf[0..zigrant_auth_name(&a.name_buf, a.name_buf.len)];
    }

    pub fn signOut(a: *WebAuth) void {
        _ = a;
        zigrant_auth_sign_out();
    }

    pub fn userCode(a: *const WebAuth) []const u8 {
        _ = a;
        return "";
    }
    pub fn verifyUrl(a: *const WebAuth) []const u8 {
        _ = a;
        return "";
    }
    pub fn errorText(a: *const WebAuth) []const u8 {
        _ = a;
        return "";
    }
    pub fn poll(a: *WebAuth) void {
        _ = a;
    }
};

// ---------------------------------------------------------------------------
// desktop

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

const NativeAuth = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    st: Status = .signed_out,
    busy: bool = false,
    id_token: [4096]u8 = undefined,
    id_len: usize = 0,
    refresh: [2048]u8 = undefined,
    refresh_len: usize = 0,
    exp: i64 = 0,
    name_buf: [32]u8 = undefined,
    name_len: usize = 0,
    code_buf: [32]u8 = undefined,
    code_len: usize = 0,
    url_buf: [256]u8 = undefined,
    url_len: usize = 0,
    err_buf: [96]u8 = undefined,
    err_len: usize = 0,
    cancel: std.atomic.Value(bool) = .init(false),

    const gpa = std.heap.page_allocator;

    pub fn init(a: *NativeAuth, io: Io) void {
        a.* = .{ .io = io };
        a.load() catch {};
        if (a.id_len > 0) a.st = .signed_in;
    }

    pub fn status(a: *NativeAuth) Status {
        a.mutex.lockUncancelable(a.io);
        defer a.mutex.unlock(a.io);
        return a.st;
    }

    /// Start the device flow (no-op while one is running).
    pub fn begin(a: *NativeAuth) void {
        a.mutex.lockUncancelable(a.io);
        defer a.mutex.unlock(a.io);
        if (a.busy) return;
        a.busy = true;
        a.st = .working;
        a.cancel.store(false, .release);
        const t = std.Thread.spawn(.{}, deviceFlow, .{a}) catch {
            a.busy = false;
            a.setErrorLocked("can't start sign-in");
            return;
        };
        t.detach();
    }

    /// A usable ID token, or null. Renews it in the background when it's
    /// close to running out.
    pub fn token(a: *NativeAuth) ?[]const u8 {
        a.mutex.lockUncancelable(a.io);
        defer a.mutex.unlock(a.io);
        if (a.id_len == 0) return null;
        const now = unixNow(a.io);
        if (a.exp - now < 120 and a.refresh_len > 0 and !a.busy) {
            a.busy = true;
            if (std.Thread.spawn(.{}, refreshFlow, .{a})) |t| t.detach() else |_| {
                a.busy = false;
            }
        }
        if (a.exp < now) return null;
        return a.id_token[0..a.id_len];
    }

    pub fn name(a: *NativeAuth) []const u8 {
        return a.name_buf[0..a.name_len];
    }

    pub fn userCode(a: *const NativeAuth) []const u8 {
        return a.code_buf[0..a.code_len];
    }

    pub fn verifyUrl(a: *const NativeAuth) []const u8 {
        return a.url_buf[0..a.url_len];
    }

    pub fn errorText(a: *const NativeAuth) []const u8 {
        return a.err_buf[0..a.err_len];
    }

    pub fn poll(a: *NativeAuth) void {
        _ = a;
    }

    pub fn signOut(a: *NativeAuth) void {
        a.cancel.store(true, .release);
        a.mutex.lockUncancelable(a.io);
        defer a.mutex.unlock(a.io);
        a.id_len = 0;
        a.refresh_len = 0;
        a.name_len = 0;
        a.st = .signed_out;
        var pb: [512]u8 = undefined;
        if (path(&pb)) |p| Io.Dir.cwd().deleteFile(a.io, p) catch {};
    }

    fn setErrorLocked(a: *NativeAuth, why: []const u8) void {
        a.err_len = @min(why.len, a.err_buf.len);
        @memcpy(a.err_buf[0..a.err_len], why[0..a.err_len]);
        a.st = .failed;
    }

    fn fail(a: *NativeAuth, why: []const u8) void {
        a.mutex.lockUncancelable(a.io);
        defer a.mutex.unlock(a.io);
        a.busy = false;
        a.setErrorLocked(why);
    }

    // ---- HTTP

    fn post(a: *NativeAuth, url: []const u8, form: []const u8, body: *Io.Writer.Allocating) !std.http.Status {
        var client: std.http.Client = .{ .allocator = gpa, .io = a.io };
        defer client.deinit();
        const res = try client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = form,
            .headers = .{ .content_type = .{ .override = "application/x-www-form-urlencoded" } },
            .response_writer = &body.writer,
        });
        return res.status;
    }

    const Tokens = struct {
        id_token: []const u8 = "",
        refresh_token: []const u8 = "",
        @"error": []const u8 = "",
        interval: u32 = 5,
    };

    fn deviceFlow(a: *NativeAuth) void {
        a.deviceFlowInner() catch |e| {
            var b: [96]u8 = undefined;
            a.fail(std.fmt.bufPrint(&b, "sign-in failed: {t}", .{e}) catch "sign-in failed");
        };
    }

    fn deviceFlowInner(a: *NativeAuth) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var body: Io.Writer.Allocating = .init(arena);
        const st = try a.post(ISSUER ++ "/oidc/device", "client_id=" ++ CLIENT_ID ++ "&scope=openid%20profile", &body);
        if (st != .ok and st != .created) return error.DeviceCodeRefused;
        const Dev = struct {
            device_code: []const u8,
            user_code: []const u8,
            verification_uri: []const u8,
            verification_uri_complete: []const u8 = "",
            expires_in: u32 = 300,
            interval: u32 = 5,
        };
        const dev = try std.json.parseFromSliceLeaky(Dev, arena, body.written(), .{ .ignore_unknown_fields = true });
        const open_url = if (dev.verification_uri_complete.len > 0) dev.verification_uri_complete else dev.verification_uri;
        {
            a.mutex.lockUncancelable(a.io);
            defer a.mutex.unlock(a.io);
            a.code_len = @min(dev.user_code.len, a.code_buf.len);
            @memcpy(a.code_buf[0..a.code_len], dev.user_code[0..a.code_len]);
            a.url_len = @min(dev.verification_uri.len, a.url_buf.len);
            @memcpy(a.url_buf[0..a.url_len], dev.verification_uri[0..a.url_len]);
            a.st = .waiting;
        }
        openBrowser(a.io, open_url);

        const form = try std.fmt.allocPrint(arena, "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&client_id=" ++ CLIENT_ID ++ "&device_code={s}", .{dev.device_code});
        var interval: u32 = @max(dev.interval, 1);
        var waited: u32 = 0;
        while (waited < dev.expires_in) {
            a.io.sleep(.fromSeconds(interval), .awake) catch {};
            waited += interval;
            if (a.cancel.load(.acquire)) return;
            var res: Io.Writer.Allocating = .init(arena);
            const s = try a.post(ISSUER ++ "/oidc/token", form, &res);
            const t = std.json.parseFromSliceLeaky(Tokens, arena, res.written(), .{ .ignore_unknown_fields = true }) catch Tokens{};
            if (s == .ok and t.id_token.len > 0) return a.take(t);
            if (std.mem.eql(u8, t.@"error", "slow_down")) {
                interval += 5;
            } else if (!std.mem.eql(u8, t.@"error", "authorization_pending")) {
                return if (t.@"error".len > 0) error.Refused else error.BadResponse;
            }
        }
        return error.CodeExpired;
    }

    fn refreshFlow(a: *NativeAuth) void {
        a.refreshInner() catch {
            a.mutex.lockUncancelable(a.io);
            defer a.mutex.unlock(a.io);
            a.busy = false;
            // the old token may still be good for a while; if not, sign in again
            if (a.exp < unixNow(a.io)) {
                a.id_len = 0;
                a.st = .signed_out;
            }
        };
    }

    fn refreshInner(a: *NativeAuth) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const rt = blk: {
            a.mutex.lockUncancelable(a.io);
            defer a.mutex.unlock(a.io);
            break :blk try arena.dupe(u8, a.refresh[0..a.refresh_len]);
        };
        const form = try std.fmt.allocPrint(arena, "grant_type=refresh_token&client_id=" ++ CLIENT_ID ++ "&refresh_token={s}", .{rt});
        var res: Io.Writer.Allocating = .init(arena);
        const s = try a.post(ISSUER ++ "/oidc/token", form, &res);
        if (s != .ok) return error.RefreshRefused;
        const t = try std.json.parseFromSliceLeaky(Tokens, arena, res.written(), .{ .ignore_unknown_fields = true });
        if (t.id_token.len == 0) return error.NoIdToken;
        try a.take(t);
    }

    /// New tokens: keep them, in memory and on disk.
    fn take(a: *NativeAuth, t: Tokens) !void {
        if (t.id_token.len > a.id_token.len or t.refresh_token.len > a.refresh.len) return error.TokenTooLong;
        const c = claims(t.id_token) orelse return error.BadToken;
        {
            a.mutex.lockUncancelable(a.io);
            defer a.mutex.unlock(a.io);
            @memcpy(a.id_token[0..t.id_token.len], t.id_token);
            a.id_len = t.id_token.len;
            if (t.refresh_token.len > 0) {
                @memcpy(a.refresh[0..t.refresh_token.len], t.refresh_token);
                a.refresh_len = t.refresh_token.len;
            }
            a.exp = c.exp;
            a.name_len = @min(c.name_len, a.name_buf.len);
            @memcpy(a.name_buf[0..a.name_len], c.name_buf[0..a.name_len]);
            a.st = .signed_in;
            a.busy = false;
        }
        a.save() catch {};
    }

    const Claims = struct { exp: i64, name_buf: [32]u8, name_len: usize };

    /// What the game needs from the token (the server does the checking).
    fn claims(id_token: []const u8) ?Claims {
        var it = std.mem.splitScalar(u8, id_token, '.');
        _ = it.next() orelse return null;
        const p64 = it.next() orelse return null;
        var buf: [4096]u8 = undefined;
        const d = std.base64.url_safe_no_pad.Decoder;
        const n = d.calcSizeForSlice(p64) catch return null;
        if (n > buf.len) return null;
        d.decode(buf[0..n], p64) catch return null;
        var fba: std.heap.FixedBufferAllocator = .init(buf[n..]);
        const P = struct { exp: i64 = 0, preferred_username: []const u8 = "" };
        const p = std.json.parseFromSliceLeaky(P, fba.allocator(), buf[0..n], .{ .ignore_unknown_fields = true }) catch return null;
        var c: Claims = .{ .exp = p.exp, .name_buf = undefined, .name_len = @min(p.preferred_username.len, 32) };
        @memcpy(c.name_buf[0..c.name_len], p.preferred_username[0..c.name_len]);
        return c;
    }

    // ---- ~/.zigrant_auth

    fn path(buf: []u8) ?[]const u8 {
        const home = getenv("HOME") orelse getenv("USERPROFILE") orelse return null;
        return std.fmt.bufPrint(buf, "{s}/.zigrant_auth", .{std.mem.span(home)}) catch null;
    }

    fn load(a: *NativeAuth) !void {
        var pb: [512]u8 = undefined;
        const p = path(&pb) orelse return error.NoHome;
        var buf: [8192]u8 = undefined;
        const data = try Io.Dir.cwd().readFile(a.io, p, &buf);
        var fba_buf: [8192]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
        const t = try std.json.parseFromSliceLeaky(Tokens, fba.allocator(), data, .{ .ignore_unknown_fields = true });
        const c = claims(t.id_token) orelse return error.BadToken;
        if (t.id_token.len > a.id_token.len or t.refresh_token.len > a.refresh.len) return error.TokenTooLong;
        @memcpy(a.id_token[0..t.id_token.len], t.id_token);
        a.id_len = t.id_token.len;
        @memcpy(a.refresh[0..t.refresh_token.len], t.refresh_token);
        a.refresh_len = t.refresh_token.len;
        a.exp = c.exp;
        a.name_len = c.name_len;
        @memcpy(a.name_buf[0..c.name_len], c.name_buf[0..c.name_len]);
    }

    fn save(a: *NativeAuth) !void {
        var pb: [512]u8 = undefined;
        const p = path(&pb) orelse return error.NoHome;
        var buf: [8192]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        {
            a.mutex.lockUncancelable(a.io);
            defer a.mutex.unlock(a.io);
            try std.json.Stringify.value(.{
                .id_token = a.id_token[0..a.id_len],
                .refresh_token = a.refresh[0..a.refresh_len],
            }, .{}, &w);
        }
        try Io.Dir.cwd().writeFile(a.io, .{
            .sub_path = p,
            .data = w.buffered(),
            .flags = .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) },
        });
    }
};

fn unixNow(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

/// Open a URL in the default browser (best effort: the code is on screen).
fn openBrowser(io: Io, url: []const u8) void {
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
        else => &.{ "xdg-open", url },
    };
    var child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return;
    _ = child.wait(io) catch {};
}
