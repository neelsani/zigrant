//! Weapon and shop definitions.
//!
//! Weapon *names* are original to this project. The handling numbers
//! (damage by range, fire rate, magazine, reload, run speed, spread,
//! recoil, penetration, price) mirror the published stats of the
//! weapon roles in the tactical-shooter genre's best-known arsenal, so
//! aim and spray-control practice here transfers there. See
//! docs/WEAPONS.md for sources and the role each weapon fills.
//!
//! Units: metres, seconds, degrees (converted with `rad()`), m/s.

const std = @import("std");

pub const WeaponId = enum(u8) {
    blade, // melee
    // sidearms
    sting, // free semi-auto with 3-pellet alt
    pinch, // 2-shell pocket shotgun
    wasp, // machine pistol
    whisper, // suppressed precision pistol
    talon, // heavy semi-auto pistol
    brawler, // heavy revolver
    // SMGs
    hornet, // fast SMG, 4-round burst when aimed
    vesper, // suppressed all-round SMG
    // shotguns
    breaker, // pump, airburst alt
    thresher, // auto shotgun
    // rifles
    mason, // 3-round-burst-when-aimed rifle
    sentry, // semi-auto marksman rifle
    mistral, // suppressed rifle with falloff
    halberd, // one-tap rifle, no falloff
    lancer, // scoped semi-auto rifle
    // snipers
    needle, // light bolt sniper
    vulture, // double-shot heavy sniper
    longshot, // heavy bolt sniper, two zoom levels
    // heavies
    rumble, // light machine gun
    torrent, // heavy machine gun, fire rate ramps up
};

pub const COUNT = std.enums.values(WeaponId).len;

pub const Slot = enum(u8) { primary, secondary, melee };

pub const Category = enum(u8) {
    melee,
    sidearm,
    smg,
    shotgun,
    rifle,
    sniper,
    heavy,

    pub fn label(c: Category) []const u8 {
        return switch (c) {
            .melee => "MELEE",
            .sidearm => "SIDEARMS",
            .smg => "SMGS",
            .shotgun => "SHOTGUNS",
            .rifle => "RIFLES",
            .sniper => "SNIPERS",
            .heavy => "HEAVIES",
        };
    }
};

/// Wall penetration depth class.
pub const Pen = enum(u8) {
    none,
    low,
    medium,
    high,

    /// Thickest wall (m) a bullet passes through.
    pub fn depth(p: Pen) f32 {
        return switch (p) {
            .none => 0,
            .low => 0.25,
            .medium => 0.5,
            .high => 1.0,
        };
    }
    /// Damage multiplier after passing a wall.
    pub fn dmgMult(p: Pen) f32 {
        return switch (p) {
            .none => 0,
            .low => 0.5,
            .medium => 0.6,
            .high => 0.75,
        };
    }
};

/// What the right mouse button does.
pub const Alt = enum(u8) {
    /// aim down sights (zoom, tighter spread, slower move)
    zoom,
    /// aimed fire is a burst of `burst` rounds
    zoom_burst,
    /// fires `alt_pellets` pellets as one shot (sidearm alt, shotgun airburst)
    pellets,
    /// melee heavy attack
    heavy_melee,
    none,
};

/// Gun mesh family used by the client.
pub const Model = enum(u8) { knife, pistol, machine_pistol, pocket_shotgun, long_pistol, revolver, smg_compact, smg, pump, auto_shotgun, burst_rifle, marksman, rifle_supp, rifle, sniper_light, sniper_double, sniper_heavy, lmg_light, lmg_heavy };

pub const Bracket = struct {
    /// bracket applies up to this distance (m)
    to: f32,
    head: f32,
    body: f32,
    leg: f32,
};

pub const Weapon = struct {
    name: []const u8,
    /// short role description shown in the shop
    role: []const u8,
    price: u32,
    slot: Slot,
    category: Category,
    model: Model,

    /// damage per bullet (or per pellet) by distance; last bracket is open-ended
    brackets: []const Bracket,
    pellets: u8 = 1,

    /// rounds per second (hip)
    rate: f32,
    /// rounds per second when aimed; for burst weapons: bursts per second
    ads_rate: f32 = 0,
    /// fire-rate ramp (heavy MG): starts at `spin_min_rate`, reaches `rate`
    spin_min_rate: f32 = 0,
    spin_time: f32 = 0,
    automatic: bool,

    alt: Alt = .zoom,
    /// zoom magnification when aimed (1 = none)
    zoom: f32 = 1,
    /// second zoom level (0 = none)
    zoom2: f32 = 0,
    burst: u8 = 0,
    /// rounds/s inside a burst
    burst_rate: f32 = 0,
    alt_pellets: u8 = 0,
    /// alt shots per second
    alt_rate: f32 = 0,
    /// first-shot spread (deg) of the alt shot
    alt_spread: f32 = 0,

    mag: u16,
    reserve: u16,
    reload_time: f32,
    equip_time: f32,

    /// run speed holding this weapon (m/s)
    run_speed: f32,
    /// movement multiplier while aimed
    ads_move_mult: f32 = 0.76,

    /// spread (deg): first shot / cap, hip and aimed
    hip_spread: f32,
    ads_spread: f32,
    max_spread: f32,
    ads_max_spread: f32,
    /// movement error (deg) added: crouch-walking, walking, running, airborne
    cwalk_error: f32,
    walk_error: f32,
    run_error: f32,
    air_error: f32,
    /// spread multiplier when crouched
    crouch_mult: f32,
    /// shots of continuous fire to reach the spread cap
    spray_shots: u8,
    /// fraction of max speed under which you count as standing still
    deadzone: f32 = 0.275,

    // recoil (aim punch). The exact per-bullet angles are not published;
    // these approximate the shape (vertical climb, then horizontal sway).
    /// vertical aim kick per shot (deg) for the first `climb_shots`
    kick: f32,
    climb_shots: u8,
    /// vertical climb cap (deg)
    max_climb: f32,
    /// horizontal sway amplitude (deg) after the climb
    sway: f32,
    /// seconds after the last shot until accuracy fully resets
    recovery: f32,

    pen: Pen,

    /// cosmetic
    length: f32,
    color: [3]f32,

    pub fn interval(w: *const Weapon, aimed: bool) f32 {
        const r = if (aimed and w.ads_rate > 0) w.ads_rate else w.rate;
        return 1.0 / r;
    }

    pub fn damageAt(w: *const Weapon, dist: f32, part: u2) f32 {
        var b = w.brackets[w.brackets.len - 1];
        for (w.brackets) |br| {
            if (dist <= br.to) {
                b = br;
                break;
            }
        }
        return switch (part) {
            0 => b.head,
            1 => b.body,
            else => b.leg,
        };
    }

    /// full-screen scope overlay + toggle zoom (2x and up)
    pub fn hasScope(w: *const Weapon) bool {
        return w.zoom >= 2;
    }

    /// magnification at a zoom level (0 = hip)
    pub fn zoomAt(w: *const Weapon, level: u8) f32 {
        return switch (level) {
            0 => 1,
            1 => w.zoom,
            else => if (w.zoom2 > 0) w.zoom2 else w.zoom,
        };
    }

    /// client: aimed view is a full-screen optic instead of the gun's sight
    pub fn scopeOverlay(w: *const Weapon) bool {
        return w.zoom >= 1.5;
    }

    pub fn aimable(w: *const Weapon) bool {
        return w.alt == .zoom or w.alt == .zoom_burst;
    }
};

pub fn rad(deg: f32) f32 {
    return deg * std.math.pi / 180.0;
}

const INF: f32 = 1e9;


/// run speed with the blade out; guns run at a fraction of this
pub const BASE_RUN: f32 = 6.75;

pub const weapons = blk: {
    var t: [COUNT]Weapon = undefined;
    const W = WeaponId;
    t[@intFromEnum(W.blade)] = .{
        .name = "Blade",
        .role = "melee: 50, heavy 75, x2 from behind",
        .price = 0,
        .slot = .melee,
        .category = .melee,
        .model = .knife,
        .brackets = &[_]Bracket{ .{ .to = INF, .head = 50.0, .body = 50.0, .leg = 50.0 } },
        .pellets = 1,
        .rate = 2.5,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = true,
        .alt = .heavy_melee,
        .zoom = 1.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 1,
        .reserve = 0,
        .reload_time = 0.0,
        .equip_time = 0.5,
        .run_speed = 1.0 * BASE_RUN,
        .ads_move_mult = 1.0,
        .hip_spread = 0.0,
        .ads_spread = 0.0,
        .max_spread = 0.0,
        .ads_max_spread = 0.0,
        .cwalk_error = 0.0,
        .walk_error = 0.0,
        .run_error = 0.0,
        .air_error = 0.0,
        .crouch_mult = 1.0,
        .spray_shots = 1,
        .deadzone = 0.275,
        .kick = 0.0,
        .climb_shots = 0,
        .max_climb = 0.0,
        .sway = 0.0,
        .recovery = 0.0,
        .pen = .none,
        .length = 0.2,
        .color = .{ 0.3, 0.3, 0.32 },
    };
    t[@intFromEnum(W.sting)] = .{
        .name = "Sting",
        .role = "free, 3-pellet alt",
        .price = 0,
        .slot = .secondary,
        .category = .sidearm,
        .model = .pistol,
        .brackets = &[_]Bracket{ .{ .to = 30.0, .head = 78.0, .body = 26.0, .leg = 22.1 }, .{ .to = INF, .head = 66.0, .body = 22.0, .leg = 18.7 } },
        .pellets = 1,
        .rate = 6.75,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .pellets,
        .zoom = 1.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 3,
        .alt_rate = 2.22,
        .alt_spread = 1.9,
        .mag = 12,
        .reserve = 36,
        .reload_time = 1.75,
        .equip_time = 0.75,
        .run_speed = 0.85 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.4,
        .ads_spread = 0.4,
        .max_spread = 1.8,
        .ads_max_spread = 1.8,
        .cwalk_error = 0.5,
        .walk_error = 1.1,
        .run_error = 2.3,
        .air_error = 7.0,
        .crouch_mult = 0.75,
        .spray_shots = 5,
        .deadzone = 0.275,
        .kick = 0.8,
        .climb_shots = 3,
        .max_climb = 3.0,
        .sway = 0.5,
        .recovery = 0.3,
        .pen = .low,
        .length = 0.22,
        .color = .{ 0.25, 0.27, 0.3 },
    };
    t[@intFromEnum(W.pinch)] = .{
        .name = "Pinch",
        .role = "2-shell pocket shotgun",
        .price = 300,
        .slot = .secondary,
        .category = .sidearm,
        .model = .pocket_shotgun,
        .brackets = &[_]Bracket{ .{ .to = 7.0, .head = 22.0, .body = 11.0, .leg = 9.35 }, .{ .to = 15.0, .head = 12.0, .body = 6.0, .leg = 5.1 }, .{ .to = INF, .head = 6.0, .body = 3.0, .leg = 2.55 } },
        .pellets = 15,
        .rate = 3.0,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .none,
        .zoom = 1.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 2,
        .reserve = 6,
        .reload_time = 1.75,
        .equip_time = 0.75,
        .run_speed = 0.8 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 4.0,
        .ads_spread = 4.0,
        .max_spread = 4.0,
        .ads_max_spread = 4.0,
        .cwalk_error = 0.5,
        .walk_error = 1.0,
        .run_error = 2.0,
        .air_error = 4.0,
        .crouch_mult = 0.75,
        .spray_shots = 1,
        .deadzone = 0.275,
        .kick = 2.0,
        .climb_shots = 1,
        .max_climb = 2.0,
        .sway = 0.0,
        .recovery = 0.3,
        .pen = .low,
        .length = 0.2,
        .color = .{ 0.4, 0.3, 0.22 },
    };
    t[@intFromEnum(W.wasp)] = .{
        .name = "Wasp",
        .role = "machine pistol",
        .price = 450,
        .slot = .secondary,
        .category = .sidearm,
        .model = .machine_pistol,
        .brackets = &[_]Bracket{ .{ .to = 20.0, .head = 78.0, .body = 26.0, .leg = 22.1 }, .{ .to = INF, .head = 63.0, .body = 21.0, .leg = 17.85 } },
        .pellets = 1,
        .rate = 10.0,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = true,
        .alt = .none,
        .zoom = 1.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 15,
        .reserve = 45,
        .reload_time = 1.5,
        .equip_time = 1.0,
        .run_speed = 0.85 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.65,
        .ads_spread = 0.65,
        .max_spread = 1.7,
        .ads_max_spread = 1.7,
        .cwalk_error = 0.5,
        .walk_error = 0.8,
        .run_error = 2.0,
        .air_error = 7.0,
        .crouch_mult = 0.75,
        .spray_shots = 5,
        .deadzone = 0.275,
        .kick = 0.6,
        .climb_shots = 5,
        .max_climb = 3.5,
        .sway = 1.0,
        .recovery = 0.35,
        .pen = .low,
        .length = 0.24,
        .color = .{ 0.22, 0.24, 0.26 },
    };
    t[@intFromEnum(W.whisper)] = .{
        .name = "Whisper",
        .role = "silenced pistol",
        .price = 500,
        .slot = .secondary,
        .category = .sidearm,
        .model = .long_pistol,
        .brackets = &[_]Bracket{ .{ .to = 30.0, .head = 105.0, .body = 30.0, .leg = 25.5 }, .{ .to = INF, .head = 87.5, .body = 25.0, .leg = 21.25 } },
        .pellets = 1,
        .rate = 6.75,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .none,
        .zoom = 1.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 13,
        .reserve = 39,
        .reload_time = 1.5,
        .equip_time = 0.75,
        .run_speed = 0.85 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.3,
        .ads_spread = 0.3,
        .max_spread = 1.65,
        .ads_max_spread = 1.65,
        .cwalk_error = 0.5,
        .walk_error = 1.1,
        .run_error = 2.3,
        .air_error = 7.0,
        .crouch_mult = 0.75,
        .spray_shots = 5,
        .deadzone = 0.275,
        .kick = 0.8,
        .climb_shots = 3,
        .max_climb = 3.0,
        .sway = 0.5,
        .recovery = 0.3,
        .pen = .medium,
        .length = 0.28,
        .color = .{ 0.2, 0.22, 0.24 },
    };
    t[@intFromEnum(W.talon)] = .{
        .name = "Talon",
        .role = "heavy semi-auto pistol",
        .price = 600,
        .slot = .secondary,
        .category = .sidearm,
        .model = .pistol,
        .brackets = &[_]Bracket{ .{ .to = 10.0, .head = 152.0, .body = 39.0, .leg = 33.0 }, .{ .to = 30.0, .head = 128.0, .body = 39.0, .leg = 33.0 }, .{ .to = INF, .head = 112.0, .body = 34.0, .leg = 28.0 } },
        .pellets = 1,
        .rate = 5.1,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .none,
        .zoom = 1.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 8,
        .reserve = 24,
        .reload_time = 1.5,
        .equip_time = 0.75,
        .run_speed = 0.85 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.275,
        .ads_spread = 0.275,
        .max_spread = 1.8,
        .ads_max_spread = 1.8,
        .cwalk_error = 0.5,
        .walk_error = 1.1,
        .run_error = 2.3,
        .air_error = 7.0,
        .crouch_mult = 0.75,
        .spray_shots = 4,
        .deadzone = 0.275,
        .kick = 1.2,
        .climb_shots = 2,
        .max_climb = 3.5,
        .sway = 0.5,
        .recovery = 0.4,
        .pen = .medium,
        .length = 0.25,
        .color = .{ 0.3, 0.28, 0.26 },
    };
    t[@intFromEnum(W.brawler)] = .{
        .name = "Brawler",
        .role = "heavy revolver",
        .price = 800,
        .slot = .secondary,
        .category = .sidearm,
        .model = .revolver,
        .brackets = &[_]Bracket{ .{ .to = 30.0, .head = 159.5, .body = 55.0, .leg = 46.75 }, .{ .to = INF, .head = 145.0, .body = 50.0, .leg = 42.5 } },
        .pellets = 1,
        .rate = 4.0,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .none,
        .zoom = 1.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 6,
        .reserve = 24,
        .reload_time = 2.25,
        .equip_time = 1.0,
        .run_speed = 0.8 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.25,
        .ads_spread = 0.25,
        .max_spread = 2.75,
        .ads_max_spread = 2.75,
        .cwalk_error = 0.5,
        .walk_error = 1.2,
        .run_error = 3.0,
        .air_error = 7.0,
        .crouch_mult = 0.75,
        .spray_shots = 3,
        .deadzone = 0.275,
        .kick = 2.2,
        .climb_shots = 2,
        .max_climb = 5.0,
        .sway = 0.6,
        .recovery = 0.5,
        .pen = .high,
        .length = 0.28,
        .color = .{ 0.55, 0.42, 0.2 },
    };
    t[@intFromEnum(W.hornet)] = .{
        .name = "Hornet",
        .role = "fast SMG, aimed burst",
        .price = 1100,
        .slot = .primary,
        .category = .smg,
        .model = .smg_compact,
        .brackets = &[_]Bracket{ .{ .to = 15.0, .head = 67.5, .body = 27.0, .leg = 22.95 }, .{ .to = INF, .head = 57.0, .body = 23.0, .leg = 19.0 } },
        .pellets = 1,
        .rate = 16.0,
        .ads_rate = 2.118,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = true,
        .alt = .zoom_burst,
        .zoom = 1.15,
        .zoom2 = 0.0,
        .burst = 4,
        .burst_rate = 18.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 20,
        .reserve = 60,
        .reload_time = 2.25,
        .equip_time = 0.75,
        .run_speed = 0.85 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.65,
        .ads_spread = 0.35,
        .max_spread = 1.5,
        .ads_max_spread = 2.74,
        .cwalk_error = 0.15,
        .walk_error = 1.0,
        .run_error = 2.5,
        .air_error = 10.0,
        .crouch_mult = 0.85,
        .spray_shots = 4,
        .deadzone = 0.275,
        .kick = 0.45,
        .climb_shots = 5,
        .max_climb = 3.5,
        .sway = 1.3,
        .recovery = 0.4,
        .pen = .low,
        .length = 0.34,
        .color = .{ 0.3, 0.22, 0.18 },
    };
    t[@intFromEnum(W.vesper)] = .{
        .name = "Vesper",
        .role = "silenced SMG",
        .price = 1600,
        .slot = .primary,
        .category = .smg,
        .model = .smg,
        .brackets = &[_]Bracket{ .{ .to = 15.0, .head = 78.0, .body = 26.0, .leg = 22.1 }, .{ .to = 30.0, .head = 66.0, .body = 22.0, .leg = 18.7 }, .{ .to = INF, .head = 60.0, .body = 20.0, .leg = 17.0 } },
        .pellets = 1,
        .rate = 13.333,
        .ads_rate = 12.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = true,
        .alt = .zoom,
        .zoom = 1.15,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 30,
        .reserve = 90,
        .reload_time = 2.25,
        .equip_time = 0.75,
        .run_speed = 0.85 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.4,
        .ads_spread = 0.25,
        .max_spread = 1.4,
        .ads_max_spread = 1.25,
        .cwalk_error = 0.15,
        .walk_error = 1.0,
        .run_error = 2.5,
        .air_error = 10.0,
        .crouch_mult = 0.85,
        .spray_shots = 8,
        .deadzone = 0.275,
        .kick = 0.4,
        .climb_shots = 5,
        .max_climb = 3.0,
        .sway = 1.0,
        .recovery = 0.4,
        .pen = .low,
        .length = 0.38,
        .color = .{ 0.2, 0.32, 0.25 },
    };
    t[@intFromEnum(W.breaker)] = .{
        .name = "Breaker",
        .role = "pump, airburst alt",
        .price = 850,
        .slot = .primary,
        .category = .shotgun,
        .model = .pump,
        .brackets = &[_]Bracket{ .{ .to = 8.0, .head = 34.0, .body = 17.0, .leg = 14.0 }, .{ .to = 12.0, .head = 26.0, .body = 13.0, .leg = 11.05 }, .{ .to = INF, .head = 18.0, .body = 9.0, .leg = 7.65 } },
        .pellets = 15,
        .rate = 1.1,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .pellets,
        .zoom = 1.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 5,
        .alt_rate = 1.1,
        .alt_spread = 1.0,
        .mag = 5,
        .reserve = 10,
        .reload_time = 2.5,
        .equip_time = 1.0,
        .run_speed = 0.75 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 3.0,
        .ads_spread = 3.0,
        .max_spread = 3.0,
        .ads_max_spread = 3.0,
        .cwalk_error = 0.5,
        .walk_error = 1.0,
        .run_error = 2.0,
        .air_error = 4.0,
        .crouch_mult = 0.85,
        .spray_shots = 1,
        .deadzone = 0.275,
        .kick = 3.0,
        .climb_shots = 1,
        .max_climb = 3.0,
        .sway = 0.0,
        .recovery = 0.5,
        .pen = .low,
        .length = 0.6,
        .color = .{ 0.4, 0.28, 0.18 },
    };
    t[@intFromEnum(W.thresher)] = .{
        .name = "Thresher",
        .role = "auto shotgun",
        .price = 1850,
        .slot = .primary,
        .category = .shotgun,
        .model = .auto_shotgun,
        .brackets = &[_]Bracket{ .{ .to = 10.0, .head = 34.0, .body = 17.0, .leg = 14.45 }, .{ .to = 15.0, .head = 20.0, .body = 10.0, .leg = 8.5 }, .{ .to = INF, .head = 14.0, .body = 7.0, .leg = 5.95 } },
        .pellets = 12,
        .rate = 3.5,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = true,
        .alt = .none,
        .zoom = 1.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 5,
        .reserve = 15,
        .reload_time = 2.2,
        .equip_time = 1.0,
        .run_speed = 0.75 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 2.5,
        .ads_spread = 2.5,
        .max_spread = 2.5,
        .ads_max_spread = 2.5,
        .cwalk_error = 0.5,
        .walk_error = 1.0,
        .run_error = 2.0,
        .air_error = 4.0,
        .crouch_mult = 0.85,
        .spray_shots = 1,
        .deadzone = 0.275,
        .kick = 1.6,
        .climb_shots = 3,
        .max_climb = 4.0,
        .sway = 0.5,
        .recovery = 0.4,
        .pen = .low,
        .length = 0.55,
        .color = .{ 0.25, 0.25, 0.22 },
    };
    t[@intFromEnum(W.mason)] = .{
        .name = "Mason",
        .role = "rifle, aimed burst",
        .price = 2050,
        .slot = .primary,
        .category = .rifle,
        .model = .burst_rifle,
        .brackets = &[_]Bracket{ .{ .to = INF, .head = 115.5, .body = 35.0, .leg = 29.75 } },
        .pellets = 1,
        .rate = 10.0,
        .ads_rate = 2.105,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = true,
        .alt = .zoom_burst,
        .zoom = 1.25,
        .zoom2 = 0.0,
        .burst = 3,
        .burst_rate = 13.33,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 24,
        .reserve = 72,
        .reload_time = 2.5,
        .equip_time = 1.0,
        .run_speed = 0.8 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.3,
        .ads_spread = 0.3,
        .max_spread = 1.25,
        .ads_max_spread = 1.5,
        .cwalk_error = 0.8,
        .walk_error = 3.0,
        .run_error = 6.0,
        .air_error = 10.0,
        .crouch_mult = 0.85,
        .spray_shots = 6,
        .deadzone = 0.275,
        .kick = 0.6,
        .climb_shots = 5,
        .max_climb = 4.5,
        .sway = 1.4,
        .recovery = 0.35,
        .pen = .medium,
        .length = 0.5,
        .color = .{ 0.32, 0.3, 0.22 },
    };
    t[@intFromEnum(W.sentry)] = .{
        .name = "Sentry",
        .role = "semi-auto marksman rifle",
        .price = 2250,
        .slot = .primary,
        .category = .rifle,
        .model = .marksman,
        .brackets = &[_]Bracket{ .{ .to = INF, .head = 195.0, .body = 65.0, .leg = 48.75 } },
        .pellets = 1,
        .rate = 5.25,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .zoom,
        .zoom = 1.5,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 12,
        .reserve = 36,
        .reload_time = 2.5,
        .equip_time = 1.0,
        .run_speed = 0.8 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.1,
        .ads_spread = 0.0,
        .max_spread = 1.58,
        .ads_max_spread = 1.58,
        .cwalk_error = 0.8,
        .walk_error = 3.0,
        .run_error = 6.0,
        .air_error = 10.0,
        .crouch_mult = 0.85,
        .spray_shots = 4,
        .deadzone = 0.275,
        .kick = 1.1,
        .climb_shots = 3,
        .max_climb = 3.5,
        .sway = 0.5,
        .recovery = 0.35,
        .pen = .high,
        .length = 0.62,
        .color = .{ 0.26, 0.28, 0.3 },
    };
    t[@intFromEnum(W.mistral)] = .{
        .name = "Mistral",
        .role = "silenced rifle, falloff",
        .price = 2900,
        .slot = .primary,
        .category = .rifle,
        .model = .rifle_supp,
        .brackets = &[_]Bracket{ .{ .to = 20.0, .head = 156.0, .body = 39.0, .leg = 33.15 }, .{ .to = INF, .head = 140.0, .body = 35.0, .leg = 29.75 } },
        .pellets = 1,
        .rate = 11.0,
        .ads_rate = 9.9,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = true,
        .alt = .zoom,
        .zoom = 1.25,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 30,
        .reserve = 60,
        .reload_time = 2.5,
        .equip_time = 1.0,
        .run_speed = 0.8 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.2,
        .ads_spread = 0.11,
        .max_spread = 0.9,
        .ads_max_spread = 0.91,
        .cwalk_error = 0.8,
        .walk_error = 3.0,
        .run_error = 6.0,
        .air_error = 10.0,
        .crouch_mult = 0.85,
        .spray_shots = 8,
        .deadzone = 0.275,
        .kick = 0.5,
        .climb_shots = 6,
        .max_climb = 4.0,
        .sway = 1.2,
        .recovery = 0.35,
        .pen = .medium,
        .length = 0.6,
        .color = .{ 0.18, 0.2, 0.22 },
    };
    t[@intFromEnum(W.halberd)] = .{
        .name = "Halberd",
        .role = "one-tap rifle, no falloff",
        .price = 2900,
        .slot = .primary,
        .category = .rifle,
        .model = .rifle,
        .brackets = &[_]Bracket{ .{ .to = INF, .head = 160.0, .body = 40.0, .leg = 34.0 } },
        .pellets = 1,
        .rate = 9.75,
        .ads_rate = 8.775,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = true,
        .alt = .zoom,
        .zoom = 1.25,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 25,
        .reserve = 50,
        .reload_time = 2.5,
        .equip_time = 1.0,
        .run_speed = 0.8 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.25,
        .ads_spread = 0.1575,
        .max_spread = 1.0,
        .ads_max_spread = 1.02,
        .cwalk_error = 0.8,
        .walk_error = 3.0,
        .run_error = 6.0,
        .air_error = 10.0,
        .crouch_mult = 0.85,
        .spray_shots = 8,
        .deadzone = 0.275,
        .kick = 0.55,
        .climb_shots = 6,
        .max_climb = 4.5,
        .sway = 1.4,
        .recovery = 0.375,
        .pen = .medium,
        .length = 0.55,
        .color = .{ 0.18, 0.18, 0.2 },
    };
    t[@intFromEnum(W.lancer)] = .{
        .name = "Lancer",
        .role = "scoped semi-auto rifle",
        .price = 2900,
        .slot = .primary,
        .category = .rifle,
        .model = .marksman,
        .brackets = &[_]Bracket{ .{ .to = INF, .head = 200.0, .body = 50.0, .leg = 42.0 } },
        .pellets = 1,
        .rate = 7.0,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .zoom,
        .zoom = 2.0,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 18,
        .reserve = 36,
        .reload_time = 2.5,
        .equip_time = 1.0,
        .run_speed = 0.8 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.15,
        .ads_spread = 0.04,
        .max_spread = 1.5,
        .ads_max_spread = 1.5,
        .cwalk_error = 0.8,
        .walk_error = 3.0,
        .run_error = 6.0,
        .air_error = 10.0,
        .crouch_mult = 0.85,
        .spray_shots = 4,
        .deadzone = 0.275,
        .kick = 1.0,
        .climb_shots = 3,
        .max_climb = 3.5,
        .sway = 0.5,
        .recovery = 0.35,
        .pen = .high,
        .length = 0.64,
        .color = .{ 0.24, 0.26, 0.24 },
    };
    t[@intFromEnum(W.needle)] = .{
        .name = "Needle",
        .role = "light bolt sniper",
        .price = 950,
        .slot = .primary,
        .category = .sniper,
        .model = .sniper_light,
        .brackets = &[_]Bracket{ .{ .to = INF, .head = 202.0, .body = 101.0, .leg = 85.85 } },
        .pellets = 1,
        .rate = 1.5,
        .ads_rate = 1.2,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .zoom,
        .zoom = 3.5,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 5,
        .reserve = 15,
        .reload_time = 2.5,
        .equip_time = 1.25,
        .run_speed = 0.8 * BASE_RUN,
        .ads_move_mult = 0.9,
        .hip_spread = 1.0,
        .ads_spread = 0.0,
        .max_spread = 1.0,
        .ads_max_spread = 1.0,
        .cwalk_error = 7.5,
        .walk_error = 10.0,
        .run_error = 15.0,
        .air_error = 20.0,
        .crouch_mult = 0.9,
        .spray_shots = 1,
        .deadzone = 0.275,
        .kick = 2.5,
        .climb_shots = 1,
        .max_climb = 2.5,
        .sway = 0.0,
        .recovery = 0.5,
        .pen = .medium,
        .length = 0.7,
        .color = .{ 0.28, 0.3, 0.24 },
    };
    t[@intFromEnum(W.vulture)] = .{
        .name = "Vulture",
        .role = "double-shot heavy sniper",
        .price = 2400,
        .slot = .primary,
        .category = .sniper,
        .model = .sniper_double,
        .brackets = &[_]Bracket{ .{ .to = INF, .head = 238.0, .body = 140.0, .leg = 119.0 } },
        .pellets = 1,
        .rate = 2.75,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .zoom,
        .zoom = 3.5,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 2,
        .reserve = 10,
        .reload_time = 3.8,
        .equip_time = 1.25,
        .run_speed = 0.8 * BASE_RUN,
        .ads_move_mult = 0.8,
        .hip_spread = 3.5,
        .ads_spread = 0.0,
        .max_spread = 3.5,
        .ads_max_spread = 3.5,
        .cwalk_error = 7.5,
        .walk_error = 10.0,
        .run_error = 15.0,
        .air_error = 20.0,
        .crouch_mult = 0.9,
        .spray_shots = 1,
        .deadzone = 0.275,
        .kick = 3.0,
        .climb_shots = 1,
        .max_climb = 3.0,
        .sway = 0.0,
        .recovery = 0.5,
        .pen = .high,
        .length = 0.72,
        .color = .{ 0.34, 0.26, 0.2 },
    };
    t[@intFromEnum(W.longshot)] = .{
        .name = "Longshot",
        .role = "heavy sniper, 2 zooms",
        .price = 4700,
        .slot = .primary,
        .category = .sniper,
        .model = .sniper_heavy,
        .brackets = &[_]Bracket{ .{ .to = INF, .head = 255.0, .body = 150.0, .leg = 120.0 } },
        .pellets = 1,
        .rate = 0.6,
        .ads_rate = 0.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = false,
        .alt = .zoom,
        .zoom = 2.5,
        .zoom2 = 5.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 5,
        .reserve = 10,
        .reload_time = 3.7,
        .equip_time = 1.5,
        .run_speed = 0.76 * BASE_RUN,
        .ads_move_mult = 0.72,
        .hip_spread = 5.0,
        .ads_spread = 0.0,
        .max_spread = 5.0,
        .ads_max_spread = 5.0,
        .cwalk_error = 7.5,
        .walk_error = 10.0,
        .run_error = 15.0,
        .air_error = 15.0,
        .crouch_mult = 0.9,
        .spray_shots = 1,
        .deadzone = 0.15,
        .kick = 3.5,
        .climb_shots = 1,
        .max_climb = 3.5,
        .sway = 0.0,
        .recovery = 0.75,
        .pen = .high,
        .length = 0.75,
        .color = .{ 0.3, 0.25, 0.4 },
    };
    t[@intFromEnum(W.rumble)] = .{
        .name = "Rumble",
        .role = "light machine gun",
        .price = 1600,
        .slot = .primary,
        .category = .heavy,
        .model = .lmg_light,
        .brackets = &[_]Bracket{ .{ .to = 30.0, .head = 75.0, .body = 30.0, .leg = 25.5 }, .{ .to = INF, .head = 70.0, .body = 28.0, .leg = 23.8 } },
        .pellets = 1,
        .rate = 13.0,
        .ads_rate = 13.0,
        .spin_min_rate = 0.0,
        .spin_time = 0.0,
        .automatic = true,
        .alt = .zoom,
        .zoom = 1.15,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 50,
        .reserve = 100,
        .reload_time = 3.25,
        .equip_time = 1.25,
        .run_speed = 0.76 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 1.0,
        .ads_spread = 0.9,
        .max_spread = 1.0,
        .ads_max_spread = 1.0,
        .cwalk_error = 0.4,
        .walk_error = 3.0,
        .run_error = 6.5,
        .air_error = 10.0,
        .crouch_mult = 0.6,
        .spray_shots = 1,
        .deadzone = 0.275,
        .kick = 0.35,
        .climb_shots = 8,
        .max_climb = 3.5,
        .sway = 1.6,
        .recovery = 0.5,
        .pen = .high,
        .length = 0.7,
        .color = .{ 0.3, 0.3, 0.26 },
    };
    t[@intFromEnum(W.torrent)] = .{
        .name = "Torrent",
        .role = "heavy MG, rate ramps",
        .price = 3200,
        .slot = .primary,
        .category = .heavy,
        .model = .lmg_heavy,
        .brackets = &[_]Bracket{ .{ .to = 30.0, .head = 95.0, .body = 38.0, .leg = 32.3 }, .{ .to = INF, .head = 77.5, .body = 31.0, .leg = 26.35 } },
        .pellets = 1,
        .rate = 15.6,
        .ads_rate = 15.6,
        .spin_min_rate = 12.0,
        .spin_time = 1.0,
        .automatic = true,
        .alt = .zoom,
        .zoom = 1.15,
        .zoom2 = 0.0,
        .burst = 0,
        .burst_rate = 0.0,
        .alt_pellets = 0,
        .alt_rate = 0.0,
        .alt_spread = 0.0,
        .mag = 100,
        .reserve = 200,
        .reload_time = 5.0,
        .equip_time = 1.25,
        .run_speed = 0.76 * BASE_RUN,
        .ads_move_mult = 0.76,
        .hip_spread = 0.8,
        .ads_spread = 0.79,
        .max_spread = 1.3,
        .ads_max_spread = 1.3,
        .cwalk_error = 0.4,
        .walk_error = 3.0,
        .run_error = 6.5,
        .air_error = 10.0,
        .crouch_mult = 0.6,
        .spray_shots = 10,
        .deadzone = 0.275,
        .kick = 0.3,
        .climb_shots = 8,
        .max_climb = 3.5,
        .sway = 1.8,
        .recovery = 0.5,
        .pen = .high,
        .length = 0.8,
        .color = .{ 0.22, 0.22, 0.2 },
    };
    break :blk t;
};

pub fn get(id: WeaponId) *const Weapon {
    return &weapons[@intFromEnum(id)];
}

// shields absorb 66% of each hit until depleted
pub const LIGHT_ARMOR_PRICE: u32 = 400;
pub const HEAVY_ARMOR_PRICE: u32 = 1000;
pub const LIGHT_ARMOR: f32 = 25;
pub const HEAVY_ARMOR: f32 = 50;
/// fraction of incoming damage the shield absorbs while it lasts
pub const ARMOR_ABSORB: f32 = 0.66;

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

/// Shop list in buy-menu order (grouped by category).
pub const shop = blk: {
    var items: [COUNT - 1 + 4]ShopItem = undefined;
    var n: usize = 0;
    for (std.enums.values(WeaponId)) |w| {
        if (w == .blade) continue;
        items[n] = .{ .weapon = w };
        n += 1;
    }
    items[n] = .light_armor;
    items[n + 1] = .heavy_armor;
    items[n + 2] = .smoke;
    items[n + 3] = .flash;
    break :blk items;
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
        .light_armor => "Light Shield",
        .heavy_armor => "Heavy Shield",
        .smoke => "Haze smoke",
        .flash => "Flare flash",
    };
}

pub fn shopIndex(item: ShopItem) ?u8 {
    for (shop, 0..) |s, i| {
        if (std.meta.eql(s, item)) return @intCast(i);
    }
    return null;
}

test "weapon table sane" {
    for (weapons) |w| {
        try std.testing.expect(w.brackets.len >= 1);
        try std.testing.expect(w.rate > 0);
        try std.testing.expect(w.run_speed > 4 and w.run_speed <= 6.75);
    }
    try std.testing.expectEqual(@as(f32, 22), get(.sting).damageAt(40, 1));
    try std.testing.expectEqual(@as(f32, 160), get(.halberd).damageAt(45, 0));
    try std.testing.expectEqual(@as(f32, 140), get(.mistral).damageAt(25, 0));
}
