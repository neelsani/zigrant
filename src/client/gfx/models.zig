//! Procedural character ("operator") and weapon models, rebuilt each frame
//! into a dynamic vertex buffer with IK-driven animation.
const std = @import("std");
const shared = @import("shared");
const mesh = @import("mesh.zig");
const m = shared.math;
const game = shared.game;
const wpn = shared.weapons;
const skins = shared.skins;

/// skin applied by the paint/polymer/glow helpers during buildGun
var cur_skin: *const skins.Skin = &skins.skins[0];

const Vec3 = m.Vec3;
const Mat4 = m.Mat4;
const Builder = mesh.Builder;
const Surface = mesh.Surface;
const hex = mesh.hex;
const V = Vec3.new;

pub const ALLY_ACCENT = [3]f32{ 0.22, 0.86, 0.92 };
pub const ENEMY_ACCENT = [3]f32{ 1.0, 0.27, 0.3 };

// ---------------------------------------------------------------------------
// weapons (gun space: origin at the firing-hand grip, barrel towards -Z)

pub const GunInfo = struct {
    muzzle: Vec3,
    /// support hand position
    support: Vec3,
    /// hold offset from the chest (third person)
    two_handed_pistol: bool,
    /// gun-space point you look through when aiming (sight centre)
    sight: Vec3 = V(0, 0.058, 0),
    /// how far in front of the eye the sight sits when aimed (m)
    sight_dist: f32 = 0.2,
};

/// Gun-space point where spent cases come out (right side of the receiver).
pub fn ejectPort(id: wpn.WeaponId) Vec3 {
    return switch (wpn.get(id).category) {
        .sidearm => V(0.014, 0.05, -0.05),
        .smg => V(0.022, 0.045, -0.1),
        .shotgun => V(0.026, 0.04, -0.14),
        .sniper => V(0.024, 0.045, -0.16),
        else => V(0.024, 0.045, -0.13),
    };
}

pub fn gunInfo(id: wpn.WeaponId) GunInfo {
    var gi = gunInfoBase(id);
    gi.sight = switch (wpn.get(id).model) {
        .pistol, .machine_pistol, .long_pistol => V(0, 0.058, 0.03),
        .revolver => V(0, 0.07, 0.04),
        .pocket_shotgun => V(0, 0.046, 0.0),
        .smg_compact, .smg => V(0, 0.103, -0.06),
        .burst_rifle => V(0, 0.115, -0.05),
        .rifle, .rifle_supp => V(0, 0.132, -0.02),
        .marksman => V(0, 0.13, 0.05),
        .lmg_light, .lmg_heavy => V(0, 0.124, -0.02),
        .pump, .auto_shotgun => V(0, 0.085, 0.0),
        .sniper_light, .sniper_double, .sniper_heavy => V(0, 0.125, 0.06),
        .knife => V(0, 0.0, 0),
    };
    gi.sight_dist = switch (wpn.get(id).model) {
        .rifle, .rifle_supp, .burst_rifle => 0.27,
        .smg_compact, .smg => 0.26,
        .lmg_light, .lmg_heavy => 0.28,
        .marksman => 0.12,
        else => 0.24,
    };
    return gi;
}

fn gunInfoBase(id: wpn.WeaponId) GunInfo {
    const P = struct {
        fn pistol(len: f32) GunInfo {
            return .{ .muzzle = V(0, 0.038, -len), .support = V(-0.012, -0.045, 0.005), .two_handed_pistol = true };
        }
        fn long(len: f32, support_z: f32) GunInfo {
            return .{ .muzzle = V(0, 0.052, -len), .support = V(0, -0.01, -support_z), .two_handed_pistol = false };
        }
    };
    return switch (wpn.get(id).model) {
        .knife => .{ .muzzle = V(0, 0.0, -0.2), .support = V(-0.05, -0.08, 0.1), .two_handed_pistol = true },
        .pistol => P.pistol(0.17),
        .machine_pistol => P.pistol(0.2),
        .pocket_shotgun => P.pistol(0.19),
        .long_pistol => P.pistol(0.29),
        .revolver => P.pistol(0.21),
        .smg_compact => P.long(0.37, 0.21),
        .smg => P.long(0.5, 0.22),
        .pump => P.long(0.66, 0.36),
        .auto_shotgun => P.long(0.6, 0.3),
        .burst_rifle => P.long(0.58, 0.3),
        .marksman => P.long(0.72, 0.33),
        .rifle_supp => P.long(0.78, 0.33),
        .rifle => P.long(0.66, 0.33),
        .sniper_light => P.long(0.86, 0.4),
        .sniper_double => P.long(0.86, 0.4),
        .sniper_heavy => P.long(0.99, 0.42),
        .lmg_light => P.long(0.78, 0.36),
        .lmg_heavy => P.long(0.86, 0.38),
    };
}

fn steel(c: u24) Surface {
    return .{ .color = hex(c), .material = .painted, .roughness = 0.32, .metal = 0.85 };
}
fn polymer(c: u24) Surface {
    if (cur_skin.trim) |t| return .{ .color = t, .material = .rubber, .roughness = 0.5, .metal = 0.05 };
    return .{ .color = hex(c), .material = .rubber, .roughness = 0.55, .metal = 0 };
}
fn paint(c: [3]f32) Surface {
    if (cur_skin.body) |bc| return .{ .color = bc, .material = .painted, .roughness = cur_skin.rough, .metal = cur_skin.metal };
    return .{ .color = c, .material = .painted, .roughness = 0.42, .metal = 0.2 };
}
fn glow(c: [3]f32) Surface {
    if (cur_skin.tier != .standard) return .{ .color = cur_skin.glow, .material = .emissive };
    return .{ .color = c, .material = .emissive };
}

/// Push `local` onto the builder transform for the duration of a scope.
fn push(b: *Builder, local: Mat4) Mat4 {
    const saved = b.xf;
    b.xf = saved.mul(local);
    return saved;
}

/// Cylinder along -Z starting at z0 (in current space).
fn barrel(b: *Builder, x: f32, y: f32, z0: f32, len: f32, r: f32, s: Surface, seg: usize) void {
    const saved = push(b, Mat4.translate(V(x, y, z0)).mul(Mat4.rotX(-std.math.pi / 2.0)));
    b.cylinder(.zero, r, len, s, seg);
    b.xf = saved;
}

fn rb(b: *Builder, c: Vec3, h: Vec3, r: f32, s: Surface) void {
    b.roundBox(c, h, r, s, 1);
}

pub fn buildGun(b: *Builder, id: wpn.WeaponId, accent: [3]f32, skin_id: u8) void {
    _ = accent;
    cur_skin = skins.get(skin_id);
    defer cur_skin = &skins.skins[0];
    const w = wpn.get(id);
    const tone = w.color;
    defer if (cur_skin.glow_trim and w.category != .melee) {
        // glowing trim lines along both flanks
        const gi = gunInfo(id);
        const z0: f32 = 0.06;
        const z1: f32 = gi.muzzle.z * 0.62;
        const half_len = (z0 - z1) * 0.5;
        const half_w: f32 = if (gi.two_handed_pistol) 0.0175 else 0.0265;
        for ([_]f32{ -1, 1 }) |sd| {
            rb(b, V(sd * half_w, gi.muzzle.y - 0.004, (z0 + z1) * 0.5), V(0.0012, 0.0022, half_len), 0.0008, glow(cur_skin.glow));
        }
    };
    switch (w.model) {
        .knife => {
            const blade_s: Surface = .{ .color = hex(0xB8BCC2), .material = .painted, .roughness = 0.18, .metal = 1 };
            rb(b, V(0, 0.0, -0.1), V(0.0025, 0.016, 0.085), 0.0015, blade_s);
            rb(b, V(0, 0.006, -0.188), V(0.0024, 0.009, 0.012), 0.0015, blade_s);
            rb(b, V(0, 0.0, 0.0), V(0.01, 0.024, 0.012), 0.003, steel(0x2A2B2E)); // guard
            rb(b, V(0, -0.002, 0.06), V(0.011, 0.014, 0.05), 0.006, polymer(0x24262A));
            rb(b, V(0, 0.0, -0.1), V(0.0028, 0.002, 0.08), 0.0008, glow(.{ 0.3, 0.9, 1.0 }));
        },
        .pistol => pistolBase(b, tone, 0.1, false),
        .machine_pistol => {
            pistolBase(b, tone, 0.11, false);
            rb(b, V(0, -0.11, 0.012), V(0.012, 0.03, 0.018), 0.004, polymer(0x1C1E20)); // extended mag
            barrel(b, 0, 0.036, -0.175, 0.03, 0.011, steel(0x1A1B1D), 10); // compensator
        },
        .pocket_shotgun => {
            const dark = steel(0x2A2826);
            barrel(b, -0.009, 0.032, -0.02, 0.17, 0.0105, dark, 10);
            barrel(b, 0.009, 0.032, -0.02, 0.17, 0.0105, dark, 10);
            rb(b, V(0, 0.032, -0.01), V(0.022, 0.016, 0.03), 0.006, steel(0x34322E));
            {
                const sv = push(b, Mat4.translate(V(0, -0.035, 0.03)).mul(Mat4.rotX(0.35)));
                rb(b, .zero, V(0.015, 0.05, 0.02), 0.007, polymer(0x4A3A2C));
                b.xf = sv;
            }
            rb(b, V(0, 0.032, -0.105), V(0.021, 0.013, 0.012), 0.004, paint(tone));
        },
        .long_pistol => {
            pistolBase(b, tone, 0.1, false);
            barrel(b, 0, 0.036, -0.17, 0.12, 0.0135, steel(0x1F2022), 12); // suppressor
        },
        .revolver => {
            const dark = steel(0x2B2C2E);
            rb(b, V(0, 0.042, -0.075), V(0.019, 0.024, 0.128), 0.007, dark);
            rb(b, V(0, 0.042, -0.075), V(0.0195, 0.006, 0.11), 0.002, .{ .color = tone, .material = .painted, .roughness = 0.25, .metal = 1 });
            rb(b, V(0, 0.01, -0.08), V(0.017, 0.013, 0.1), 0.005, steel(0x3A3B3E));
            {
                const sv = push(b, Mat4.translate(V(0, -0.05, 0.016)).mul(Mat4.rotX(0.22)));
                rb(b, .zero, V(0.017, 0.06, 0.024), 0.008, polymer(0x4A3A2C));
                b.xf = sv;
            }
            rb(b, V(0, 0.07, -0.19), V(0.003, 0.005, 0.003), 0.001, glow(.{ 1.0, 0.7, 0.3 }));
            rb(b, V(0, 0.06, 0.05), V(0.006, 0.012, 0.01), 0.003, dark); // hammer
            barrel(b, 0, 0.042, -0.203, 0.01, 0.008, steel(0x141414), 8);
        },
        .smg_compact => smgBase(b, tone, 0.15, false),
        .smg => smgBase(b, tone, 0.15, true),
        .pump => {
            const body = paint(mesh.hex(0x2E2B28));
            rb(b, V(0, 0.045, -0.05), V(0.024, 0.04, 0.13), 0.008, body);
            barrel(b, 0, 0.06, -0.18, 0.48, 0.014, steel(0x1A1A1B), 10);
            barrel(b, 0, 0.03, -0.18, 0.4, 0.012, steel(0x252525), 10); // tube
            rb(b, V(0, 0.032, -0.34), V(0.021, 0.022, 0.07), 0.008, paint(tone)); // pump
            gripAndStock(b, tone, 0.012, true);
            rb(b, V(0, 0.085, -0.62), V(0.002, 0.006, 0.003), 0.001, glow(.{ 1.0, 0.6, 0.2 }));
        },
        .auto_shotgun => {
            const body = paint(mesh.hex(0x2A2C2E));
            rb(b, V(0, 0.05, -0.08), V(0.028, 0.048, 0.17), 0.01, body);
            barrel(b, 0, 0.06, -0.25, 0.35, 0.016, steel(0x1A1A1B), 10);
            rb(b, V(0, 0.04, -0.32), V(0.026, 0.03, 0.09), 0.008, paint(tone));
            barrel(b, 0, -0.04, -0.1, 0.06, 0.05, polymer(0x1D1E20), 16); // drum
            gripAndStock(b, tone, 0.01, true);
            redDot(b, 0.12, -0.04);
        },
        .burst_rifle => {
            rifleBase(b, tone, 0.46, 0.0);
            sightFrame(b, 0.115, -0.05, 0.016, 0.012);
        },
        .marksman => {
            rifleBase(b, tone, 0.6, 0.0);
            scope(b, 0.13, 0.03, 0.3, 0.02);
        },
        .rifle_supp => {
            rifleBase(b, tone, 0.52, 0.0);
            barrel(b, 0, 0.054, -0.6, 0.18, 0.02, steel(0x1E1F22), 12); // suppressor
            redDot(b, 0.132, -0.02);
        },
        .rifle => {
            rifleBase(b, tone, 0.6, 0.06);
            redDot(b, 0.132, -0.02);
        },
        .sniper_light => {
            sniperBase(b, tone, 0.74, false);
            scope(b, 0.125, 0.04, 0.3, 0.021);
        },
        .sniper_double => {
            sniperBase(b, tone, 0.74, true);
            scope(b, 0.13, 0.04, 0.32, 0.024);
        },
        .sniper_heavy => {
            sniperBase(b, tone, 0.9, false);
            scope(b, 0.125, 0.06, 0.4, 0.026);
            rb(b, V(0.012, 0.0, -0.55), V(0.004, 0.004, 0.1), 0.002, steel(0x1E1F21));
            rb(b, V(-0.012, 0.0, -0.55), V(0.004, 0.004, 0.1), 0.002, steel(0x1E1F21));
        },
        .lmg_light, .lmg_heavy => {
            const heavy = w.model == .lmg_heavy;
            const body = paint(mesh.hex(0x2C2D2B));
            rb(b, V(0, 0.05, -0.08), V(0.03, 0.05, 0.2), 0.01, body);
            const shroud_len: f32 = if (heavy) 0.42 else 0.34;
            barrel(b, 0, 0.055, -0.28, shroud_len, if (heavy) @as(f32, 0.03) else 0.024, .{ .color = tone, .material = .metal_ribbed, .roughness = 0.5, .metal = 0.4 }, 14);
            barrel(b, 0, 0.055, -0.28 - shroud_len, 0.08, 0.012, steel(0x18191B), 10);
            rb(b, V(0, -0.04, -0.12), V(0.035, if (heavy) @as(f32, 0.05) else 0.04, 0.06), 0.008, polymer(0x2A3024)); // ammo box
            rb(b, V(0, 0.11, -0.06), V(0.024, 0.012, 0.09), 0.004, steel(0x1E1F21)); // top cover
            gripAndStock(b, tone, 0.01, false);
            rb(b, V(0.016, 0.0, -0.6), V(0.004, 0.004, 0.09), 0.002, steel(0x1E1F21));
            rb(b, V(-0.016, 0.0, -0.6), V(0.004, 0.004, 0.09), 0.002, steel(0x1E1F21));
        },
    }
}

fn pistolBase(b: *Builder, tone: [3]f32, slide_half: f32, _: bool) void {
    const dark = steel(0x26292D);
    rb(b, V(0, 0.036, -0.062), V(0.016, 0.019, slide_half), 0.006, dark); // slide
    rb(b, V(0, 0.036, -0.062), V(0.0165, 0.004, slide_half * 0.8), 0.002, paint(tone));
    rb(b, V(0, 0.01, -0.07), V(0.0145, 0.012, 0.085), 0.005, polymer(0x3B3F45));
    {
        const sv = push(b, Mat4.translate(V(0, -0.045, 0.012)).mul(Mat4.rotX(0.28)));
        rb(b, .zero, V(0.015, 0.055, 0.021), 0.007, polymer(0x33363B));
        b.xf = sv;
    }
    rb(b, V(0, -0.008, -0.032), V(0.004, 0.012, 0.022), 0.003, dark);
    rb(b, V(0, 0.058, -0.152), V(0.0025, 0.004, 0.003), 0.001, glow(.{ 0.4, 1.0, 0.5 }));
    rb(b, V(0, 0.057, 0.03), V(0.01, 0.004, 0.004), 0.001, dark);
    barrel(b, 0, 0.036, -0.162, 0.008, 0.006, steel(0x111214), 8);
}

fn smgBase(b: *Builder, tone: [3]f32, half: f32, suppressed: bool) void {
    const body = paint(mesh.hex(0x2F3438));
    rb(b, V(0, 0.045, -0.07), V(0.023, 0.04, half), 0.008, body);
    rb(b, V(0, 0.08, -0.08), V(0.012, 0.006, 0.11), 0.002, steel(0x1E2022)); // rail
    rb(b, V(0, 0.03, -0.18), V(0.024, 0.028, 0.06), 0.008, paint(tone));
    {
        const sv = push(b, Mat4.translate(V(0, -0.05, 0.01)).mul(Mat4.rotX(0.25)));
        rb(b, .zero, V(0.016, 0.055, 0.022), 0.008, polymer(0x24272A));
        b.xf = sv;
    }
    rb(b, V(0, -0.07, -0.11), V(0.013, 0.075, 0.019), 0.004, polymer(0x1C1E20)); // mag
    barrel(b, 0, 0.05, -0.215, 0.15, 0.021, steel(0x2A2D30), 12); // shroud
    if (suppressed) barrel(b, 0, 0.05, -0.36, 0.14, 0.019, steel(0x1E1F22), 12);
    rb(b, V(0, 0.06, 0.13), V(0.006, 0.006, 0.08), 0.003, steel(0x1E2022));
    rb(b, V(0, 0.0, 0.13), V(0.006, 0.006, 0.08), 0.003, steel(0x1E2022));
    rb(b, V(0, 0.03, 0.22), V(0.016, 0.05, 0.012), 0.006, polymer(0x24272A));
    sightFrame(b, 0.103, -0.06, 0.017, 0.012);
}

fn gripAndStock(b: *Builder, tone: [3]f32, grip_z: f32, wood: bool) void {
    {
        const sv = push(b, Mat4.translate(V(0, -0.05, grip_z)).mul(Mat4.rotX(0.28)));
        rb(b, .zero, V(0.016, 0.055, 0.022), 0.008, polymer(0x222427));
        b.xf = sv;
    }
    const stock: Surface = if (wood) .{ .color = .{ 0.33, 0.22, 0.13 }, .material = .painted, .roughness = 0.6, .metal = 0 } else paint(tone);
    rb(b, V(0, 0.035, 0.18), V(0.021, 0.04, 0.09), 0.01, stock);
    rb(b, V(0, 0.02, 0.275), V(0.022, 0.06, 0.014), 0.008, polymer(0x1A1A1C));
}

fn rifleBase(b: *Builder, tone: [3]f32, barrel_end: f32, brake: f32) void {
    const body = paint(mesh.hex(0x2C3033));
    rb(b, V(0, 0.048, -0.07), V(0.024, 0.045, 0.17), 0.008, body);
    rb(b, V(0, 0.054, -0.355), V(0.027, 0.033, 0.13), 0.01, .{ .color = tone, .material = .metal_ribbed, .roughness = 0.5, .metal = 0.3 });
    rb(b, V(0, 0.096, -0.2), V(0.012, 0.006, 0.26), 0.002, steel(0x1B1D1F)); // rail
    barrel(b, 0, 0.054, -0.485, barrel_end - 0.485, 0.011, steel(0x18191B), 10);
    if (brake > 0) barrel(b, 0, 0.054, -barrel_end, brake, 0.017, steel(0x232528), 10);
    {
        const sv = push(b, Mat4.translate(V(0, -0.05, -0.13)).mul(Mat4.rotX(-0.18)));
        rb(b, .zero, V(0.014, 0.06, 0.028), 0.006, polymer(0x1D1F21)); // mag
        rb(b, V(0, -0.075, -0.018), V(0.014, 0.03, 0.026), 0.006, polymer(0x1D1F21));
        b.xf = sv;
    }
    gripAndStock(b, tone, 0.01, false);
}

fn sniperBase(b: *Builder, tone: [3]f32, barrel_end: f32, double: bool) void {
    const body = paint(mesh.hex(0x30302E));
    rb(b, V(0, 0.045, -0.1), V(0.025, 0.042, 0.2), 0.009, body);
    rb(b, V(0, 0.04, -0.4), V(0.026, 0.03, 0.12), 0.01, paint(tone));
    if (double) {
        barrel(b, -0.011, 0.05, -0.52, barrel_end - 0.52, 0.011, steel(0x1B1C1E), 10);
        barrel(b, 0.011, 0.05, -0.52, barrel_end - 0.52, 0.011, steel(0x1B1C1E), 10);
    } else {
        barrel(b, 0, 0.05, -0.52, barrel_end - 0.52, 0.013, steel(0x1B1C1E), 10);
        barrel(b, 0, 0.05, -barrel_end, 0.09, 0.02, steel(0x232528), 10);
    }
    {
        const sv = push(b, Mat4.translate(V(0, -0.05, 0.01)).mul(Mat4.rotX(0.3)));
        rb(b, .zero, V(0.016, 0.055, 0.022), 0.008, polymer(0x262624));
        b.xf = sv;
    }
    rb(b, V(0, -0.035, -0.12), V(0.014, 0.035, 0.035), 0.006, polymer(0x1B1B1A));
    rb(b, V(0, 0.03, 0.2), V(0.022, 0.05, 0.12), 0.012, paint(tone));
    rb(b, V(0, 0.02, 0.325), V(0.023, 0.065, 0.014), 0.008, polymer(0x1A1A1C));
}

fn scope(b: *Builder, y: f32, z0: f32, len: f32, r: f32) void {
    const s = steel(0x151617);
    barrel(b, 0, y, z0, len, r, s, 16);
    barrel(b, 0, y, z0 - len + 0.1, 0.1, r * 1.35, s, 16);
    barrel(b, 0, y, z0 + 0.02, 0.05, r * 1.25, s, 16);
    barrel(b, 0, y, z0 - len - 0.001, 0.002, r * 1.2, .{ .color = .{ 0.25, 0.45, 0.6 }, .material = .glass, .roughness = 0.03, .metal = 0.7 }, 16);
    rb(b, V(0, y - 0.035, z0 - len * 0.4), V(0.01, 0.015, 0.012), 0.003, s);
    rb(b, V(0, y - 0.035, z0 - len * 0.85), V(0.01, 0.015, 0.012), 0.003, s);
}

/// Open reflex sight: a thin window frame you look through, with a small
/// projected dot on the sight axis (y, z).
fn redDot(b: *Builder, y: f32, z: f32) void {
    sightFrame(b, y, z, 0.021, 0.017);
}

fn sightFrame(b: *Builder, y: f32, z: f32, half_w: f32, half_h: f32) void {
    const s = steel(0x17181A);
    const t: f32 = 0.0022; // frame bar thickness
    const d: f32 = 0.006; // frame depth
    rb(b, V(-half_w, y, z), V(t, half_h, d), 0.001, s); // left post
    rb(b, V(half_w, y, z), V(t, half_h, d), 0.001, s); // right post
    rb(b, V(0, y + half_h, z), V(half_w + t, t, d), 0.001, s); // top bar
    // base: same inner edge thickness as the top bar so the window is
    // centred exactly on the sight axis; the extra bulk hangs below
    rb(b, V(0, y - half_h, z), V(half_w + t, t, d * 3), 0.001, s);
    rb(b, V(0, y - half_h - t * 1.2, z), V(half_w + t, t * 0.8, d * 3), 0.001, s);
    rb(b, V(0, y - half_h - 0.012, z), V(0.01, 0.012, 0.022), 0.003, s); // mount
}

// ---------------------------------------------------------------------------
// operator

pub const Anim = struct {
    phase: f32 = 0,
    /// smoothed local-space horizontal velocity
    lvel: Vec3 = .zero,
    air: f32 = 0,
};

pub fn ik(root: Vec3, target: Vec3, l1: f32, l2: f32, pole: Vec3) struct { joint: Vec3, end: Vec3 } {
    const d = target.sub(root);
    const len = @max(d.len(), 1e-4);
    const dir = d.scale(1 / len);
    const dist = m.clamp(len, 0.02, l1 + l2 - 0.001);
    const a = (l1 * l1 - l2 * l2 + dist * dist) / (2 * dist);
    const h = @sqrt(@max(l1 * l1 - a * a, 0));
    var pp = pole.sub(dir.scale(pole.dot(dir)));
    const pl = pp.len();
    pp = if (pl > 1e-4) pp.scale(1 / pl) else V(0, -1, 0);
    return .{ .joint = root.add(dir.scale(a)).add(pp.scale(h)), .end = root.add(dir.scale(dist)) };
}

pub fn updateAnim(an: *Anim, a: *const game.Agent, dt: f32) void {
    const c = @cos(a.yaw);
    const s = @sin(a.yaw);
    // world -> agent local (agent forward is -Z, right is +X)
    const lv = V(a.vel.x * c + a.vel.z * s, 0, -a.vel.x * s + a.vel.z * c);
    const k = 1 - @exp(-12 * dt);
    an.lvel = an.lvel.add(lv.sub(an.lvel).scale(k));
    const speed = an.lvel.len();
    const stride = 0.62 + 0.12 * speed / game.RUN_SPEED;
    if (a.on_ground) an.phase += speed * dt / stride * std.math.pi;
    an.air = m.approach(an.air, if (a.on_ground) 0 else 1, dt * 6);
}

pub const BuildResult = struct { muzzle: Vec3, muzzle_dir: Vec3 };

pub fn buildOperator(b: *Builder, a: *const game.Agent, an: *const Anim, accent: [3]f32, carrying: bool) BuildResult {
    const suit: Surface = .{ .color = hex(0x2B2F35), .material = .cloth, .roughness = 0.85 };
    const suit2: Surface = .{ .color = hex(0x3A3F46), .material = .cloth, .roughness = 0.8 };
    const plate: Surface = .{ .color = hex(0x4A5058), .material = .painted, .roughness = 0.45, .metal = 0.25 };
    const acc: Surface = .{ .color = accent, .material = .painted, .roughness = 0.4, .metal = 0.15 };
    const boot: Surface = .{ .color = hex(0x1E1F22), .material = .rubber, .roughness = 0.7 };
    const glove: Surface = .{ .color = hex(0x23252A), .material = .rubber, .roughness = 0.65 };
    const helmet: Surface = .{ .color = hex(0x565D66), .material = .painted, .roughness = 0.35, .metal = 0.3 };

    var root = Mat4.translate(a.pos).mul(Mat4.rotY(-a.yaw));
    if (!a.alive) {
        const k = m.clamp(a.death_t * 2.8, 0, 1);
        const e = 1 - (1 - k) * (1 - k);
        root = root.mul(Mat4.translate(V(0, 0, 0.25 * e))).mul(Mat4.rotX(e * std.math.pi * 0.47)).mul(Mat4.translate(V(0, 0.12 * e, 0)));
    }
    const saved = b.xf;
    b.xf = root;
    defer b.xf = saved;

    const crouch = a.crouch;
    const speed = an.lvel.len();
    const move_k = m.clamp(speed / 2.5, 0, 1);
    const ph = an.phase;
    const bob = -@abs(@sin(ph)) * 0.035 * move_k;
    const hip_y = 0.93 - 0.52 * crouch + bob + an.air * 0.05;
    const lean = 0.06 * an.lvel.z / game.RUN_SPEED * -1 + crouch * 0.25;

    // ---- legs (IK from hips to animated feet)
    const mdir = if (speed > 0.3) an.lvel.scale(1 / speed) else V(0, 0, -1);
    const stride = (0.62 + 0.12 * speed / game.RUN_SPEED) * move_k;
    for ([_]f32{ -1, 1 }) |side| {
        const p = ph + (if (side > 0) @as(f32, std.math.pi) else 0);
        const fwd_off = @sin(p) * stride * 0.5;
        var lift = @max(0, @cos(p)) * 0.16 * move_k;
        lift += an.air * 0.22;
        const foot = V(side * 0.115 + mdir.x * fwd_off, 0.085 + lift, mdir.z * fwd_off - crouch * 0.12 - an.air * 0.1);
        const hip = V(side * 0.1, hip_y, 0.02);
        const leg = ik(hip, foot, 0.44, 0.43, V(0, 0.1, -1));
        b.limb(hip, leg.joint, 0.088, suit);
        b.limb(leg.joint, leg.end, 0.07, suit2);
        // thigh holster/pocket
        b.limb(hip.add(leg.joint.sub(hip).scale(0.3)).add(V(side * 0.075, 0, 0)), hip.add(leg.joint.sub(hip).scale(0.7)).add(V(side * 0.075, 0, 0)), 0.045, plate);
        // knee pad
        b.limb(leg.joint.add(V(0, 0.03, -0.065)), leg.joint.add(V(0, -0.07, -0.06)), 0.052, plate);
        // boot
        b.roundBox(leg.end.add(V(0, -0.04, -0.05)), V(0.066, 0.05, 0.135), 0.035, boot, 1);
        b.limb(leg.end.add(V(0, 0.02, 0)), leg.end.add(V(0, 0.14, 0.0)), 0.075, boot);
    }

    // ---- torso (rotates with lean + some pitch)
    const spine_pitch = lean + a.pitch * 0.25;
    const torso = Mat4.translate(V(0, hip_y + 0.08, 0)).mul(Mat4.rotX(-spine_pitch));
    {
        const s = push(b, torso);
        b.roundBox(V(0, 0.0, 0.0), V(0.19, 0.1, 0.12), 0.07, suit, 2); // pelvis
        b.roundBox(V(0, -0.1, 0.02), V(0.205, 0.1, 0.13), 0.06, suit2, 2); // jacket hem
        b.roundBox(V(0, -0.02, 0.0), V(0.175, 0.03, 0.115), 0.02, plate, 1); // belt
        b.roundBox(V(-0.12, -0.03, -0.06), V(0.035, 0.04, 0.03), 0.01, suit2, 1); // pouch
        b.roundBox(V(0, 0.22, 0.0), V(0.215, 0.18, 0.13), 0.08, suit2, 2); // abdomen/chest
        b.roundBox(V(0, 0.27, -0.065), V(0.19, 0.14, 0.07), 0.04, plate, 2); // front plate
        b.roundBox(V(0.09, 0.16, -0.135), V(0.045, 0.045, 0.025), 0.012, suit, 1); // mag pouches
        b.roundBox(V(-0.0, 0.16, -0.135), V(0.04, 0.045, 0.025), 0.012, suit, 1);
        b.roundBox(V(0, 0.44, 0.0), V(0.1, 0.05, 0.08), 0.04, suit, 2); // collar
        b.roundBox(V(0, 0.3, -0.115), V(0.11, 0.025, 0.012), 0.008, acc, 1); // accent stripe
        b.roundBox(V(0, 0.24, 0.1), V(0.15, 0.15, 0.06), 0.04, plate, 1); // back plate
        if (carrying) {
            b.roundBox(V(0, 0.25, 0.2), V(0.13, 0.14, 0.07), 0.03, steel(0x2E3236), 1);
            b.roundBox(V(0, 0.25, 0.272), V(0.05, 0.05, 0.004), 0.003, glow(.{ 1.0, 0.3, 0.15 }), 1);
        } else {
            b.roundBox(V(0, 0.22, 0.17), V(0.11, 0.12, 0.05), 0.03, suit, 1); // small pack
            b.roundBox(V(0, 0.3, 0.222), V(0.06, 0.008, 0.002), 0.002, glow(accent), 1);
        }
        // shoulder pads
        b.roundBox(V(-0.225, 0.37, 0.0), V(0.08, 0.06, 0.09), 0.05, acc, 2);
        b.roundBox(V(0.225, 0.37, 0.0), V(0.08, 0.06, 0.09), 0.05, acc, 2);
        b.xf = s;
    }

    // ---- head (full pitch, from the neck)
    const neck = torso.mulPoint(V(0, 0.42, 0));
    {
        const s = push(b, Mat4.translate(neck).mul(Mat4.rotX(a.pitch * 0.6 - spine_pitch * 0.5)));
        b.limb(V(0, -0.02, 0), V(0, 0.06, 0), 0.05, suit);
        b.roundBox(V(0, 0.14, 0.0), V(0.1, 0.115, 0.11), 0.09, .{ .color = hex(0x1A1C1F), .material = .rubber, .roughness = 0.6 }, 2); // mask/head
        b.roundBox(V(0, 0.18, 0.015), V(0.115, 0.095, 0.12), 0.09, helmet, 2); // helmet
        b.roundBox(V(0, 0.15, -0.103), V(0.085, 0.02, 0.012), 0.012, glow(accent), 1); // visor
        b.roundBox(V(0.0, 0.27, 0.02), V(0.02, 0.012, 0.07), 0.01, acc, 1); // crest
        b.xf = s;
    }

    // ---- weapon held at the aim pitch, arms by IK to grip + support hand
    const gi = gunInfo(a.weapon());
    const shoulder_y = torso.mulPoint(V(0, 0.36, 0)).y;
    const pistol = gi.two_handed_pistol;
    const hold = if (pistol) V(0.02, -0.06, -0.42) else V(0.13, -0.11, -0.23);
    var reload_drop: f32 = 0;
    const w = wpn.get(a.weapon());
    if (a.reload_t > 0 and a.alive) reload_drop = @sin(m.clamp((w.reload_time - a.reload_t) / w.reload_time, 0, 1) * std.math.pi);
    const kick = if (a.muzzle_t > 0) @as(f32, 0.025) else 0;
    const aim = Mat4.translate(V(0, shoulder_y, 0))
        .mul(Mat4.rotX(a.pitch - reload_drop * 0.5))
        .mul(Mat4.translate(hold.add(V(0, -reload_drop * 0.05, kick))));
    if (a.alive) {
        const s = push(b, aim);
        buildGun(b, a.weapon(), accent, a.skins[@intFromEnum(a.weapon())]);
        b.xf = s;
    }
    const grip = aim.mulPoint(.zero);
    const support = if (reload_drop > 0.3) aim.mulPoint(V(-0.02, -0.12, -0.08)) else aim.mulPoint(gi.support);
    for ([_]f32{ 1, -1 }) |side| {
        const sh = torso.mulPoint(V(side * 0.235, 0.33, 0.0));
        const target = if (a.alive) (if (side > 0) grip else support) else torso.mulPoint(V(side * 0.3, -0.05, -0.05));
        const arm = ik(sh, target, 0.29, 0.27, V(side * 0.8, -1, 0.2));
        b.limb(sh, arm.joint, 0.068, suit2);
        b.limb(arm.joint, arm.end, 0.058, suit);
        b.limb(arm.joint.add(arm.end.sub(arm.joint).scale(0.5)), arm.end.add(arm.joint.sub(arm.end).scale(0.12)), 0.064, plate); // bracer
        b.roundBox(arm.end, V(0.045, 0.05, 0.05), 0.035, glove, 1);
    }

    const muzzle_local = aim.mulPoint(gi.muzzle);
    const dir_local = aim.mulPoint(gi.muzzle.add(V(0, 0, -1))).sub(muzzle_local);
    return .{ .muzzle = root.mulPoint(muzzle_local), .muzzle_dir = root.mulPoint(muzzle_local.add(dir_local)).sub(root.mulPoint(muzzle_local)) };
}

/// First-person arms + gun, built in a camera-aligned frame.
/// `sculpted`: the gun and hands come from a sculpted prop mesh drawn with
/// `frame`; only the forearms are built here.
pub fn buildViewmodel(b: *Builder, frame: Mat4, id: wpn.WeaponId, team_accent: [3]f32, skin_id: u8, sculpted: bool) Vec3 {
    const gi = gunInfo(id);
    const suit: Surface = .{ .color = hex(0x30353C), .material = .cloth, .roughness = 0.85 };
    const plate: Surface = .{ .color = hex(0x4A5058), .material = .painted, .roughness = 0.45, .metal = 0.25 };
    const glove: Surface = .{ .color = hex(0x23252A), .material = .rubber, .roughness = 0.6 };
    const acc: Surface = .{ .color = .{ team_accent[0] * 0.55, team_accent[1] * 0.55, team_accent[2] * 0.55 }, .material = .painted, .roughness = 0.6 };
    const saved = b.xf;
    b.xf = frame;
    if (!sculpted) buildGun(b, id, team_accent, skin_id);
    b.xf = saved;
    // arms come from below/behind the camera
    const grip = frame.mulPoint(.zero);
    const support = frame.mulPoint(gi.support);
    const sh_r = frame.mulPoint(V(0.12, -0.22, 0.42));
    const sh_l = frame.mulPoint(V(-0.28, -0.25, 0.32));
    const fr = ik(sh_r, grip, 0.3, 0.29, frame.mulPoint(V(0.6, -1, 0.3)).sub(frame.mulPoint(.zero)));
    const fl = ik(sh_l, support, 0.3, 0.29, frame.mulPoint(V(-0.6, -1, 0.3)).sub(frame.mulPoint(.zero)));
    for ([_]@TypeOf(fr){ fr, fl }, [_]Vec3{ sh_r, sh_l }) |arm_ik, sh| {
        var arm = arm_ik;
        // with sculpted hands the sleeve stops at the glove's cuff
        if (sculpted) arm.end = arm.end.add(arm.joint.sub(arm.end).norm().scale(0.1));
        b.limb(sh, arm.joint, 0.05, suit);
        b.limb(arm.joint, arm.end, 0.042, suit);
        b.limb(arm.joint.add(arm.end.sub(arm.joint).scale(0.5)), arm.end.add(arm.joint.sub(arm.end).scale(0.12)), 0.046, plate);
        b.limb(arm.joint.add(arm.end.sub(arm.joint).scale(0.8)), arm.end.add(arm.joint.sub(arm.end).scale(0.17)), 0.047, acc);
        if (!sculpted) b.roundBox(arm.end, V(0.036, 0.04, 0.042), 0.028, glove, 1);
    }
    return frame.mulPoint(gi.muzzle);
}
