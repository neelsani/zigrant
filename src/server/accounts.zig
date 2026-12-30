//! Signed-in players (lobby servers with --data): who someone is, from the
//! ID token id.neels.dev (Rauthy) gave them, and their record on disk.
//!
//! The token is checked here, offline: its Ed25519 signature against
//! Rauthy's published keys (fetched at start and every hour, and again
//! when a token names a key we haven't seen), its issuer, audience and
//! expiry. Records are one JSON file per player under the data directory,
//! written whole to a temporary file and renamed over the old one.
const std = @import("std");
const Io = std.Io;
const shared = @import("shared");
const progress = shared.progress;

const log = std.log.scoped(.accounts);
const Ed25519 = std.crypto.sign.Ed25519;

pub const ISSUER = "https://id.neels.dev/auth/v1/";
pub const JWKS_URL = "https://id.neels.dev/auth/v1/oidc/certs";
pub const CLIENT_ID = "zigrant";

pub const HISTORY = 20;
const MAX_LOADED = 128;
const MAX_KEYS = 8;
const KEY_REFRESH_NS: i96 = 3600 * std.time.ns_per_s;

/// One finished match, from that player's side.
pub const MatchRecord = struct {
    /// unix seconds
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

/// What's saved per player.
pub const Record = struct {
    sub: []const u8 = "",
    name: []const u8 = "",
    mmr: i32 = progress.START_MMR,
    xp: u32 = 0,
    matches: u32 = 0,
    wins: u32 = 0,
    ranked_matches: u32 = 0,
    kills: u64 = 0,
    deaths: u64 = 0,
    assists: u64 = 0,
    damage: u64 = 0,
    /// newest first
    history: []const MatchRecord = &.{},
};

pub const Player = struct {
    sub_buf: [64]u8 = undefined,
    sub_len: u8 = 0,
    name_buf: [15]u8 = undefined,
    name_len: u8 = 0,
    mmr: i32 = progress.START_MMR,
    xp: u32 = 0,
    matches: u32 = 0,
    wins: u32 = 0,
    ranked_matches: u32 = 0,
    kills: u64 = 0,
    deaths: u64 = 0,
    assists: u64 = 0,
    damage: u64 = 0,
    history: [HISTORY]MatchRecord = undefined,
    n_history: u8 = 0,
    /// connections using this record
    refs: u32 = 0,

    pub fn sub(p: *const Player) []const u8 {
        return p.sub_buf[0..p.sub_len];
    }

    pub fn name(p: *const Player) []const u8 {
        return p.name_buf[0..p.name_len];
    }

    pub fn level(p: *const Player) u32 {
        return progress.levelOf(p.xp).level;
    }

    fn setName(p: *Player, n: []const u8) void {
        p.name_len = @intCast(@min(n.len, p.name_buf.len));
        @memcpy(p.name_buf[0..p.name_len], n[0..p.name_len]);
    }

    pub fn addMatch(p: *Player, rec: MatchRecord) void {
        p.matches += 1;
        if (rec.won) p.wins += 1;
        if (rec.ranked) p.ranked_matches += 1;
        p.kills += rec.kills;
        p.deaths += rec.deaths;
        p.assists += rec.assists;
        p.damage += rec.damage;
        p.xp += rec.xp;
        p.mmr += rec.mmr_delta;
        const n = @min(p.n_history, HISTORY - 1);
        std.mem.copyBackwards(MatchRecord, p.history[1 .. n + 1], p.history[0..n]);
        p.history[0] = rec;
        p.n_history = n + 1;
    }

    fn toRecord(p: *const Player) Record {
        return .{
            .sub = p.sub(),
            .name = p.name(),
            .mmr = p.mmr,
            .xp = p.xp,
            .matches = p.matches,
            .wins = p.wins,
            .ranked_matches = p.ranked_matches,
            .kills = p.kills,
            .deaths = p.deaths,
            .assists = p.assists,
            .damage = p.damage,
            .history = p.history[0..p.n_history],
        };
    }

    /// The player's profile, as the JSON text message the client reads.
    pub fn writeProfile(p: *const Player, w: *Io.Writer) !void {
        const lv = progress.levelOf(p.xp);
        var rb: [32]u8 = undefined;
        const rank = progress.rankName(progress.rankOf(p.mmr), &rb);
        try std.json.Stringify.value(.{
            .t = "profile",
            .name = p.name(),
            .level = lv.level,
            .xp_into = lv.into,
            .xp_need = lv.need,
            .mmr = p.mmr,
            .rank = rank,
            .matches = p.matches,
            .wins = p.wins,
            .kills = p.kills,
            .deaths = p.deaths,
            .assists = p.assists,
            .damage = p.damage,
            .history = p.history[0..p.n_history],
        }, .{}, w);
    }
};

pub const Claims = struct {
    sub: []const u8,
    name: []const u8,
};

const Key = struct { kid: [64]u8 = undefined, kid_len: u8 = 0, pk: Ed25519.PublicKey };

pub const Accounts = struct {
    io: Io,
    gpa: std.mem.Allocator,
    dir: Io.Dir,
    keys_mutex: Io.Mutex = .init,
    keys: [MAX_KEYS]Key = undefined,
    n_keys: usize = 0,
    /// a token named a key we don't have: fetch again (at most once a minute)
    want_refresh: std.atomic.Value(bool) = .init(false),
    players: [MAX_LOADED]?*Player = @splat(null),

    /// `a` must stay at a fixed address (the key thread uses it).
    pub fn init(a: *Accounts, io: Io, gpa: std.mem.Allocator, data_dir: []const u8) !void {
        // open first: the directory may be a symlink (systemd's DynamicUser
        // makes /var/lib/<name> one), which createDirPath refuses
        const dir = Io.Dir.cwd().openDir(io, data_dir, .{}) catch |err| switch (err) {
            error.FileNotFound => blk: {
                try Io.Dir.cwd().createDirPath(io, data_dir);
                break :blk try Io.Dir.cwd().openDir(io, data_dir, .{});
            },
            else => return err,
        };
        a.* = .{ .io = io, .gpa = gpa, .dir = dir };
        try a.dir.createDirPath(io, "players");
        const t = try std.Thread.spawn(.{}, keyLoop, .{a});
        t.detach();
    }

    // ---- keys

    fn keyLoop(a: *Accounts) void {
        var last: i96 = 0;
        var last_try: i96 = 0;
        while (true) {
            const now = Io.Clock.awake.now(a.io).nanoseconds;
            const due = now - last > KEY_REFRESH_NS or (a.want_refresh.load(.acquire) and now - last_try > 60 * std.time.ns_per_s);
            if (due or last == 0 and now - last_try > 10 * std.time.ns_per_s) {
                last_try = now;
                if (a.fetchKeys()) |n| {
                    last = now;
                    a.want_refresh.store(false, .release);
                    log.info("{d} signing keys from {s}", .{ n, JWKS_URL });
                } else |e| log.warn("fetching signing keys: {t}", .{e});
            }
            a.io.sleep(.fromSeconds(1), .awake) catch {};
        }
    }

    fn fetchKeys(a: *Accounts) !usize {
        var client: std.http.Client = .{ .allocator = a.gpa, .io = a.io };
        defer client.deinit();
        var body: Io.Writer.Allocating = .init(a.gpa);
        defer body.deinit();
        const res = try client.fetch(.{ .location = .{ .url = JWKS_URL }, .response_writer = &body.writer });
        if (res.status != .ok) return error.BadStatus;
        const Jwks = struct { keys: []const struct {
            kty: []const u8 = "",
            crv: []const u8 = "",
            kid: []const u8 = "",
            x: []const u8 = "",
        } };
        const parsed = try std.json.parseFromSlice(Jwks, a.gpa, body.written(), .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        var keys: [MAX_KEYS]Key = undefined;
        var n: usize = 0;
        for (parsed.value.keys) |k| {
            if (n == MAX_KEYS) break;
            if (!std.mem.eql(u8, k.kty, "OKP") or !std.mem.eql(u8, k.crv, "Ed25519") or k.kid.len > 64) continue;
            var raw: [32]u8 = undefined;
            const len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(k.x) catch continue;
            if (len != 32) continue;
            std.base64.url_safe_no_pad.Decoder.decode(&raw, k.x) catch continue;
            keys[n] = .{ .pk = Ed25519.PublicKey.fromBytes(raw) catch continue };
            @memcpy(keys[n].kid[0..k.kid.len], k.kid);
            keys[n].kid_len = @intCast(k.kid.len);
            n += 1;
        }
        if (n == 0) return error.NoEd25519Keys;
        a.keys_mutex.lockUncancelable(a.io);
        defer a.keys_mutex.unlock(a.io);
        a.keys = keys;
        a.n_keys = n;
        return n;
    }

    fn keyFor(a: *Accounts, kid: []const u8) ?Ed25519.PublicKey {
        a.keys_mutex.lockUncancelable(a.io);
        defer a.keys_mutex.unlock(a.io);
        for (a.keys[0..a.n_keys]) |k| {
            if (std.mem.eql(u8, k.kid[0..k.kid_len], kid)) return k.pk;
        }
        return null;
    }

    // ---- tokens

    /// Check an ID token. The returned slices point into `arena` memory.
    pub fn verify(a: *Accounts, arena: std.mem.Allocator, token: []const u8) !Claims {
        var it = std.mem.splitScalar(u8, token, '.');
        const h64 = it.next() orelse return error.Malformed;
        const p64 = it.next() orelse return error.Malformed;
        const s64 = it.next() orelse return error.Malformed;
        if (it.next() != null) return error.Malformed;

        const header = try b64(arena, h64);
        const Header = struct { alg: []const u8 = "", kid: []const u8 = "" };
        const hdr = (try std.json.parseFromSliceLeaky(Header, arena, header, .{ .ignore_unknown_fields = true }));
        if (!std.mem.eql(u8, hdr.alg, "EdDSA")) return error.WrongAlgorithm;
        const pk = a.keyFor(hdr.kid) orelse {
            a.want_refresh.store(true, .release);
            return error.UnknownKey;
        };
        const sig_bytes = try b64(arena, s64);
        if (sig_bytes.len != 64) return error.Malformed;
        const sig = Ed25519.Signature.fromBytes(sig_bytes[0..64].*);
        sig.verify(token[0 .. h64.len + 1 + p64.len], pk) catch return error.BadSignature;

        const payload = try b64(arena, p64);
        const Payload = struct {
            iss: []const u8 = "",
            sub: []const u8 = "",
            aud: std.json.Value = .null,
            exp: i64 = 0,
            preferred_username: []const u8 = "",
        };
        const pl = try std.json.parseFromSliceLeaky(Payload, arena, payload, .{ .ignore_unknown_fields = true });
        if (!std.mem.eql(u8, pl.iss, ISSUER)) return error.WrongIssuer;
        const aud_ok = switch (pl.aud) {
            .string => |s| std.mem.eql(u8, s, CLIENT_ID),
            .array => |arr| for (arr.items) |v| {
                if (v == .string and std.mem.eql(u8, v.string, CLIENT_ID)) break true;
            } else false,
            else => false,
        };
        if (!aud_ok) return error.WrongAudience;
        const now_s: i64 = @intCast(@divTrunc(Io.Clock.real.now(a.io).nanoseconds, std.time.ns_per_s));
        if (pl.exp + 30 < now_s) return error.Expired;
        if (pl.sub.len == 0 or pl.sub.len > 64) return error.Malformed;
        for (pl.sub) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.Malformed;
        return .{ .sub = pl.sub, .name = if (pl.preferred_username.len > 0) pl.preferred_username else "player" };
    }

    fn b64(arena: std.mem.Allocator, s: []const u8) ![]u8 {
        const d = std.base64.url_safe_no_pad.Decoder;
        const out = try arena.alloc(u8, try d.calcSizeForSlice(s));
        try d.decode(out, s);
        return out;
    }

    // ---- records

    /// The record for a signed-in player, loaded from disk or new.
    pub fn acquire(a: *Accounts, c: Claims) !*Player {
        for (a.players) |slot| if (slot) |p| {
            if (std.mem.eql(u8, p.sub(), c.sub)) {
                p.refs += 1;
                p.setName(c.name);
                return p;
            }
        };
        const slot = for (&a.players) |*s| {
            if (s.* == null) break s;
        } else return error.TooManyPlayers;
        const p = try a.gpa.create(Player);
        errdefer a.gpa.destroy(p);
        p.* = .{};
        @memcpy(p.sub_buf[0..c.sub.len], c.sub);
        p.sub_len = @intCast(c.sub.len);
        a.load(p) catch |e| switch (e) {
            error.FileNotFound => log.info("new player {s} ({s})", .{ c.name, c.sub }),
            else => log.warn("reading {s}'s record: {t} (starting fresh)", .{ c.sub, e }),
        };
        p.setName(c.name); // the username can't change, but take the token's
        p.refs = 1;
        slot.* = p;
        return p;
    }

    pub fn release(a: *Accounts, p: *Player) void {
        p.refs -|= 1;
        if (p.refs > 0) return;
        for (&a.players) |*s| if (s.* == p) {
            s.* = null;
        };
        a.gpa.destroy(p);
    }

    fn path(p: *const Player, buf: []u8, tmp: bool) []const u8 {
        return std.fmt.bufPrint(buf, "players/{s}.json{s}", .{ p.sub(), if (tmp) ".tmp" else "" }) catch unreachable;
    }

    fn load(a: *Accounts, p: *Player) !void {
        var pb: [96]u8 = undefined;
        const data = try a.dir.readFileAlloc(a.io, path(p, &pb, false), a.gpa, .limited(1 << 20));
        defer a.gpa.free(data);
        const parsed = try std.json.parseFromSlice(Record, a.gpa, data, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const r = parsed.value;
        p.mmr = r.mmr;
        p.xp = r.xp;
        p.matches = r.matches;
        p.wins = r.wins;
        p.ranked_matches = r.ranked_matches;
        p.kills = r.kills;
        p.deaths = r.deaths;
        p.assists = r.assists;
        p.damage = r.damage;
        p.n_history = @intCast(@min(r.history.len, HISTORY));
        @memcpy(p.history[0..p.n_history], r.history[0..p.n_history]);
    }

    pub fn save(a: *Accounts, p: *const Player) void {
        a.saveInner(p) catch |e| log.err("saving {s}'s record: {t}", .{ p.sub(), e });
    }

    fn saveInner(a: *Accounts, p: *const Player) !void {
        const json = try std.json.Stringify.valueAlloc(a.gpa, p.toRecord(), .{ .whitespace = .indent_2 });
        defer a.gpa.free(json);
        var tb: [96]u8 = undefined;
        var fb: [96]u8 = undefined;
        const tmp = path(p, &tb, true);
        try a.dir.writeFile(a.io, .{ .sub_path = tmp, .data = json });
        try a.dir.rename(tmp, a.dir, path(p, &fb, false), a.io);
    }
};

test "ID tokens: signature, issuer, audience, expiry" {
    const gpa = std.testing.allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const kp = Ed25519.KeyPair.generate(io);
    var a: Accounts = .{ .io = io, .gpa = gpa, .dir = undefined };
    a.keys[0] = .{ .pk = kp.public_key };
    @memcpy(a.keys[0].kid[0..4], "k123");
    a.keys[0].kid_len = 4;
    a.n_keys = 1;

    const now_s: i64 = @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    const T = struct {
        fn make(al: std.mem.Allocator, k: Ed25519.KeyPair, kid: []const u8, payload: anytype) ![]u8 {
            const enc = std.base64.url_safe_no_pad.Encoder;
            const h = try std.json.Stringify.valueAlloc(al, .{ .alg = "EdDSA", .kid = kid }, .{});
            const p = try std.json.Stringify.valueAlloc(al, payload, .{});
            const hb = try al.alloc(u8, enc.calcSize(h.len));
            _ = enc.encode(hb, h);
            const pb = try al.alloc(u8, enc.calcSize(p.len));
            _ = enc.encode(pb, p);
            const signing = try std.mem.concat(al, u8, &.{ hb, ".", pb });
            const sig = try k.sign(signing, null);
            const sb = try al.alloc(u8, enc.calcSize(64));
            _ = enc.encode(sb, &sig.toBytes());
            return std.mem.concat(al, u8, &.{ signing, ".", sb });
        }
    };
    const good = .{ .iss = ISSUER, .sub = "abc123", .aud = CLIENT_ID, .exp = now_s + 600, .preferred_username = "neel" };
    const tok = try T.make(arena, kp, "k123", good);
    const c = try a.verify(arena, tok);
    try std.testing.expectEqualStrings("abc123", c.sub);
    try std.testing.expectEqualStrings("neel", c.name);

    // a changed byte in the payload breaks the signature
    var bad = try arena.dupe(u8, tok);
    const dot = std.mem.indexOfScalar(u8, bad, '.').? + 3;
    bad[dot] = if (bad[dot] == 'A') 'B' else 'A';
    try std.testing.expectError(error.BadSignature, a.verify(arena, bad));

    // signed by someone else
    const other = Ed25519.KeyPair.generate(io);
    try std.testing.expectError(error.BadSignature, a.verify(arena, try T.make(arena, other, "k123", good)));
    try std.testing.expectError(error.UnknownKey, a.verify(arena, try T.make(arena, kp, "nope", good)));
    try std.testing.expectError(error.Expired, a.verify(arena, try T.make(arena, kp, "k123", .{ .iss = ISSUER, .sub = "abc123", .aud = CLIENT_ID, .exp = now_s - 3600 })));
    try std.testing.expectError(error.WrongAudience, a.verify(arena, try T.make(arena, kp, "k123", .{ .iss = ISSUER, .sub = "abc123", .aud = "grafana", .exp = now_s + 600 })));
    try std.testing.expectError(error.WrongIssuer, a.verify(arena, try T.make(arena, kp, "k123", .{ .iss = "https://evil/", .sub = "abc123", .aud = CLIENT_ID, .exp = now_s + 600 })));
    try std.testing.expectError(error.Malformed, a.verify(arena, try T.make(arena, kp, "k123", .{ .iss = ISSUER, .sub = "../etc/passwd", .aud = CLIENT_ID, .exp = now_s + 600 })));
}

test "match records" {
    var p: Player = .{};
    for (0..HISTORY + 5) |i| p.addMatch(.{ .won = i % 2 == 0, .kills = 10, .xp = 500, .mmr_delta = 3 });
    try std.testing.expectEqual(@as(u8, HISTORY), p.n_history);
    try std.testing.expectEqual(@as(u32, HISTORY + 5), p.matches);
    try std.testing.expectEqual(progress.START_MMR + 3 * (HISTORY + 5), p.mmr);
}
