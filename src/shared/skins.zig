//! Weapon cosmetics: original skin collections. A skin applies to any gun
//! and changes its finish, tracer and muzzle-flash colour; higher tiers add
//! a glow trim, a gunshot sound layer, an escalating kill sound with a kill
//! banner, and a round-ending finisher effect.
//!
//! Purely cosmetic: no skin changes any gameplay number.

const std = @import("std");

pub const Tier = enum(u8) {
    standard,
    select,
    deluxe,
    premium,
    exclusive,

    pub fn label(t: Tier) []const u8 {
        return switch (t) {
            .standard => "STANDARD",
            .select => "SELECT",
            .deluxe => "DELUXE",
            .premium => "PREMIUM",
            .exclusive => "EXCLUSIVE",
        };
    }

    pub fn color(t: Tier) [3]f32 {
        return switch (t) {
            .standard => .{ 0.6, 0.62, 0.66 },
            .select => .{ 0.35, 0.7, 1.0 },
            .deluxe => .{ 0.3, 0.95, 0.6 },
            .premium => .{ 0.85, 0.45, 1.0 },
            .exclusive => .{ 1.0, 0.75, 0.3 },
        };
    }
};

/// Extra layer mixed over the weapon's base gunshot.
pub const ShotLayer = enum(u8) { none, crystal, plasma, thunder, brass };
/// Escalating kill-sound set (5 steps).
pub const KillSet = enum(u8) { none, ember, crystal, void, brass };
/// Effect on the kill that ends the round.
pub const Finisher = enum(u8) { none, shatter, implode, nova };

pub const Skin = struct {
    name: []const u8,
    tier: Tier,
    /// gun body paint (null = the weapon's own factory colour)
    body: ?[3]f32 = null,
    /// secondary paint (stock, grips)
    trim: ?[3]f32 = null,
    /// emissive colour for sights and trim lines
    glow: [3]f32 = .{ 1.0, 0.2, 0.15 },
    /// glowing trim strips along the gun
    glow_trim: bool = false,
    metal: f32 = 0.2,
    rough: f32 = 0.42,
    tracer: [3]f32 = .{ 1, 0.78, 0.42 },
    flash: [3]f32 = .{ 1, 0.72, 0.32 },
    shot_layer: ShotLayer = .none,
    kill_set: KillSet = .none,
    /// on-screen kill banner on each kill
    banner: bool = false,
    finisher: Finisher = .none,
    /// flourish when inspecting (Y)
    flourish: bool = false,
};

pub const skins = [_]Skin{
    .{ .name = "Factory", .tier = .standard },
    .{
        .name = "Tidewire",
        .tier = .select,
        .body = .{ 0.06, 0.1, 0.18 },
        .trim = .{ 0.12, 0.2, 0.3 },
        .glow = .{ 0.2, 0.9, 1.0 },
        .tracer = .{ 0.4, 0.9, 1.0 },
        .flash = .{ 0.5, 0.9, 1.0 },
    },
    .{
        .name = "Verdant Circuit",
        .tier = .deluxe,
        .body = .{ 0.05, 0.08, 0.06 },
        .trim = .{ 0.16, 0.2, 0.17 },
        .glow = .{ 0.25, 1.0, 0.45 },
        .glow_trim = true,
        .metal = 0.5,
        .rough = 0.35,
        .tracer = .{ 0.4, 1.0, 0.5 },
        .flash = .{ 0.5, 1.0, 0.55 },
    },
    .{
        .name = "Ember Rite",
        .tier = .premium,
        .body = .{ 0.07, 0.06, 0.06 },
        .trim = .{ 0.28, 0.12, 0.06 },
        .glow = .{ 1.0, 0.45, 0.1 },
        .glow_trim = true,
        .metal = 0.3,
        .rough = 0.55,
        .tracer = .{ 1.0, 0.5, 0.15 },
        .flash = .{ 1.0, 0.45, 0.12 },
        .shot_layer = .thunder,
        .kill_set = .ember,
        .banner = true,
    },
    .{
        .name = "Glacier Bloom",
        .tier = .premium,
        .body = .{ 0.82, 0.88, 0.94 },
        .trim = .{ 0.45, 0.62, 0.78 },
        .glow = .{ 0.55, 0.9, 1.0 },
        .glow_trim = true,
        .metal = 0.15,
        .rough = 0.25,
        .tracer = .{ 0.7, 0.95, 1.0 },
        .flash = .{ 0.7, 0.92, 1.0 },
        .shot_layer = .crystal,
        .kill_set = .crystal,
        .banner = true,
        .finisher = .shatter,
    },
    .{
        .name = "Brass Comet",
        .tier = .exclusive,
        .body = .{ 0.75, 0.55, 0.22 },
        .trim = .{ 0.12, 0.1, 0.08 },
        .glow = .{ 1.0, 0.9, 0.6 },
        .glow_trim = true,
        .metal = 0.95,
        .rough = 0.22,
        .tracer = .{ 1.0, 0.85, 0.45 },
        .flash = .{ 1.0, 0.8, 0.45 },
        .shot_layer = .brass,
        .kill_set = .brass,
        .banner = true,
        .finisher = .nova,
        .flourish = true,
    },
    .{
        .name = "Nullstar",
        .tier = .exclusive,
        .body = .{ 0.03, 0.02, 0.05 },
        .trim = .{ 0.1, 0.06, 0.16 },
        .glow = .{ 0.7, 0.35, 1.0 },
        .glow_trim = true,
        .metal = 0.4,
        .rough = 0.3,
        .tracer = .{ 0.75, 0.4, 1.0 },
        .flash = .{ 0.7, 0.4, 1.0 },
        .shot_layer = .plasma,
        .kill_set = .void,
        .banner = true,
        .finisher = .implode,
        .flourish = true,
    },
    .{
        .name = "Coralglass",
        .tier = .exclusive,
        .body = .{ 0.86, 0.84, 0.8 },
        .trim = .{ 0.04, 0.2, 0.22 },
        .glow = .{ 1.0, 0.32, 0.5 },
        .glow_trim = true,
        .metal = 0.1,
        .rough = 0.18,
        .tracer = .{ 1.0, 0.45, 0.6 },
        .flash = .{ 1.0, 0.5, 0.62 },
        .shot_layer = .crystal,
        .kill_set = .crystal,
        .banner = true,
        .finisher = .shatter,
        .flourish = true,
    },
};

pub fn get(id: u8) *const Skin {
    return &skins[if (id < skins.len) id else 0];
}

pub fn byName(name: []const u8) ?u8 {
    for (skins, 0..) |s, i| {
        if (std.ascii.eqlIgnoreCase(s.name, name)) return @intCast(i);
    }
    return null;
}
