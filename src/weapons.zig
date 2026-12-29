//! Weapon and shop definitions. All names are original to this project.

pub const WeaponId = enum(u8) {
    sting, // free sidearm
    brawler, // heavy pistol
    hornet, // smg
    warden, // assault rifle
    longshot, // sniper
};

pub const Slot = enum(u8) { primary, secondary };

pub const Weapon = struct {
    name: []const u8,
    price: u32,
    slot: Slot,
    dmg_head: f32,
    dmg_body: f32,
    dmg_leg: f32,
    /// seconds between shots
    interval: f32,
    mag: u16,
    reserve: u16,
    reload_time: f32,
    automatic: bool,
    /// cone half-angle in radians when standing still
    spread: f32,
    /// extra spread at full run speed
    move_spread: f32,
    /// extra spread per consecutive shot in a spray
    spray_spread: f32,
    max_spray_spread: f32,
    /// vertical recoil per shot (radians)
    kick: f32,
    /// field of view when scoped (0 = no scope, uses light ADS zoom)
    zoom_fov: f32,
    /// spread used while scoped (snipers)
    scoped_spread: f32 = 0,
    /// movement speed multiplier while holding
    speed_mult: f32,
    /// viewmodel barrel length (cosmetic)
    length: f32,
    color: [3]f32,
};

pub const weapons = [_]Weapon{
    .{
        .name = "Sting",
        .price = 0,
        .slot = .secondary,
        .dmg_head = 78,
        .dmg_body = 26,
        .dmg_leg = 22,
        .interval = 0.15,
        .mag = 12,
        .reserve = 36,
        .reload_time = 1.5,
        .automatic = false,
        .spread = 0.004,
        .move_spread = 0.035,
        .spray_spread = 0.006,
        .max_spray_spread = 0.03,
        .kick = 0.012,
        .zoom_fov = 0,
        .speed_mult = 1.0,
        .length = 0.22,
        .color = .{ 0.25, 0.27, 0.3 },
    },
    .{
        .name = "Brawler",
        .price = 500,
        .slot = .secondary,
        .dmg_head = 159,
        .dmg_body = 55,
        .dmg_leg = 47,
        .interval = 0.5,
        .mag = 6,
        .reserve = 24,
        .reload_time = 2.2,
        .automatic = false,
        .spread = 0.003,
        .move_spread = 0.06,
        .spray_spread = 0.02,
        .max_spray_spread = 0.05,
        .kick = 0.05,
        .zoom_fov = 0,
        .speed_mult = 1.0,
        .length = 0.28,
        .color = .{ 0.55, 0.42, 0.2 },
    },
    .{
        .name = "Hornet",
        .price = 1600,
        .slot = .primary,
        .dmg_head = 67,
        .dmg_body = 27,
        .dmg_leg = 22,
        .interval = 1.0 / 13.0,
        .mag = 25,
        .reserve = 75,
        .reload_time = 2.25,
        .automatic = true,
        .spread = 0.01,
        .move_spread = 0.012,
        .spray_spread = 0.0025,
        .max_spray_spread = 0.035,
        .kick = 0.0055,
        .zoom_fov = 0,
        .speed_mult = 0.98,
        .length = 0.38,
        .color = .{ 0.2, 0.32, 0.25 },
    },
    .{
        .name = "Warden",
        .price = 2900,
        .slot = .primary,
        .dmg_head = 160,
        .dmg_body = 40,
        .dmg_leg = 34,
        .interval = 1.0 / 9.75,
        .mag = 25,
        .reserve = 75,
        .reload_time = 2.5,
        .automatic = true,
        .spread = 0.0025,
        .move_spread = 0.07,
        .spray_spread = 0.004,
        .max_spray_spread = 0.045,
        .kick = 0.011,
        .zoom_fov = 0,
        .speed_mult = 0.95,
        .length = 0.55,
        .color = .{ 0.18, 0.18, 0.2 },
    },
    .{
        .name = "Longshot",
        .price = 4700,
        .slot = .primary,
        .dmg_head = 255,
        .dmg_body = 150,
        .dmg_leg = 127,
        .interval = 1.5,
        .mag = 5,
        .reserve = 10,
        .reload_time = 3.7,
        .automatic = false,
        .spread = 0.06,
        .move_spread = 0.12,
        .spray_spread = 0,
        .max_spray_spread = 0,
        .kick = 0.06,
        .zoom_fov = 28,
        .scoped_spread = 0.0008,
        .speed_mult = 0.9,
        .length = 0.75,
        .color = .{ 0.3, 0.25, 0.4 },
    },
};

pub fn get(id: WeaponId) *const Weapon {
    return &weapons[@intFromEnum(id)];
}

pub const LIGHT_ARMOR_PRICE: u32 = 400;
pub const HEAVY_ARMOR_PRICE: u32 = 1000;
pub const LIGHT_ARMOR: f32 = 25;
pub const HEAVY_ARMOR: f32 = 50;

pub const SMOKE_PRICE: u32 = 150;
pub const FLASH_PRICE: u32 = 200;
pub const MAX_SMOKES: u8 = 2;
pub const MAX_FLASHES: u8 = 2;

pub const ShopItem = union(enum) {
    weapon: WeaponId,
    light_armor,
    heavy_armor,
    smoke,
    flash,
};

/// Shop list, indexed by number keys 1-9 in the buy menu.
pub const shop = [_]ShopItem{
    .{ .weapon = .sting },
    .{ .weapon = .brawler },
    .{ .weapon = .hornet },
    .{ .weapon = .warden },
    .{ .weapon = .longshot },
    .light_armor,
    .heavy_armor,
    .smoke,
    .flash,
};

pub fn shopPrice(item: ShopItem) u32 {
    return switch (item) {
        .weapon => |w| get(w).price,
        .light_armor => LIGHT_ARMOR_PRICE,
        .heavy_armor => HEAVY_ARMOR_PRICE,
        .smoke => SMOKE_PRICE,
        .flash => FLASH_PRICE,
    };
}

pub fn shopName(item: ShopItem) []const u8 {
    return switch (item) {
        .weapon => |w| get(w).name,
        .light_armor => "Light Shield (25)",
        .heavy_armor => "Heavy Shield (50)",
        .smoke => "Haze (smoke) [Q]",
        .flash => "Flare (flash) [E]",
    };
}
