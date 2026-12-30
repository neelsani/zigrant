//! Progression rules shared by the server (which awards them) and the
//! client (which shows them): levels from XP, ranks from MMR, and the level
//! each skin tier unlocks at. Purely cosmetic: none of it changes a gun.
const std = @import("std");
const skins = @import("skins.zig");

pub const START_MMR: i32 = 1000;

// ---------------------------------------------------------------------------
// levels

/// XP from level `l` to `l + 1`: the first few come quickly.
pub fn xpForLevel(l: u32) u32 {
    return 600 + 150 * (l - 1);
}

pub const Level = struct {
    level: u32,
    /// XP into this level, and what the next one takes
    into: u32,
    need: u32,
};

pub fn levelOf(xp: u32) Level {
    var l: u32 = 1;
    var left = xp;
    while (left >= xpForLevel(l)) : (l += 1) left -= xpForLevel(l);
    return .{ .level = l, .into = left, .need = xpForLevel(l) };
}

/// What a finished match is worth.
pub fn matchXp(won: bool, rounds_won: u32, kills: u32, assists: u32) u32 {
    return 200 + 50 * rounds_won + 15 * kills + 5 * assists + @as(u32, if (won) 200 else 0);
}

// ---------------------------------------------------------------------------
// skin unlocks

pub fn unlockLevel(t: skins.Tier) u32 {
    return switch (t) {
        .standard => 1,
        .select => 2,
        .deluxe => 4,
        .premium => 7,
        .exclusive => 10,
    };
}

pub fn skinUnlocked(skin: u8, level: u32) bool {
    return level >= unlockLevel(skins.get(skin).tier);
}

// ---------------------------------------------------------------------------
// ranks

pub const Tier = struct { name: []const u8, color: [3]f32 };

/// Seven tiers of three divisions, 200 MMR each, from 400.
pub const tiers = [_]Tier{
    .{ .name = "FLINT", .color = .{ 0.55, 0.55, 0.58 } },
    .{ .name = "COPPER", .color = .{ 0.85, 0.5, 0.3 } },
    .{ .name = "COBALT", .color = .{ 0.3, 0.55, 1.0 } },
    .{ .name = "QUARTZ", .color = .{ 0.9, 0.82, 0.95 } },
    .{ .name = "OBSIDIAN", .color = .{ 0.55, 0.3, 0.85 } },
    .{ .name = "AURORA", .color = .{ 0.3, 1.0, 0.7 } },
    .{ .name = "ZENITH", .color = .{ 1.0, 0.85, 0.35 } },
};

pub const Rank = struct { tier: u8, division: u8 };

pub fn rankOf(mmr: i32) Rank {
    const above = @max(0, mmr - 400);
    const t: usize = @min(@as(usize, @intCast(@divTrunc(above, 200))), tiers.len - 1);
    if (t == tiers.len - 1 and above >= 200 * (tiers.len - 1)) {
        return .{ .tier = @intCast(t), .division = @intCast(@min(3, @divTrunc(above - 200 * @as(i32, tiers.len - 1), 67) + 1)) };
    }
    return .{ .tier = @intCast(t), .division = @intCast(@divTrunc(@mod(above, 200), 67) + 1) };
}

pub fn rankName(r: Rank, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s} {d}", .{ tiers[r.tier].name, r.division }) catch "";
}

/// Elo: the change for one player whose team averaged `mine` against a
/// team averaging `theirs`.
pub fn mmrDelta(mine: f32, theirs: f32, won: bool) i32 {
    const expected = 1.0 / (1.0 + std.math.pow(f32, 10, (theirs - mine) / 400.0));
    const score: f32 = if (won) 1 else 0;
    return @intFromFloat(@round(32 * (score - expected)));
}

/// What a bot counts as in the average, by difficulty.
pub fn botMmr(difficulty: u8) f32 {
    return switch (difficulty) {
        0 => 800,
        1 => 1000,
        else => 1200,
    };
}

test "levels and ranks" {
    try std.testing.expectEqual(@as(u32, 1), levelOf(0).level);
    try std.testing.expectEqual(@as(u32, 2), levelOf(600).level);
    try std.testing.expectEqual(@as(u32, 3), levelOf(600 + 750).level);
    const r = rankOf(START_MMR);
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("QUARTZ 1", rankName(r, &b));
    try std.testing.expectEqualStrings("FLINT 1", rankName(rankOf(0), &b));
    try std.testing.expect(rankOf(5000).tier == tiers.len - 1);
    try std.testing.expect(mmrDelta(1000, 1000, true) == 16);
    try std.testing.expect(mmrDelta(1000, 1000, false) == -16);
}
