//! The agents: ten original characters, one per agent slot, each with its
//! own palette and silhouette. The skinned body is coloured by region
//! (skin, top, sleeves, hands, legs, boots) from the bone each vertex
//! follows; hair, hoods, coats, collars, masks and armour are built here
//! and ride on the bones.
//!
//! Team colour stays on small lights only (a band on the back and the
//! shoulder): who's on which side is told by those and by the enemy
//! outline, so each agent can keep their own colours.
const std = @import("std");
const shared = @import("shared");
const mesh = @import("mesh.zig");
const m = shared.math;

const Vec3 = m.Vec3;
const Mat4 = m.Mat4;
const V = Vec3.new;
const hex = mesh.hex;
const Surface = mesh.Surface;

pub const Region = enum(u8) { skin, top, sleeve, hands, legs, feet };

pub fn regionOf(bone: []const u8) Region {
    const has = struct {
        fn f(s: []const u8, p: []const u8) bool {
            return std.mem.indexOf(u8, s, p) != null;
        }
    }.f;
    if (has(bone, "head") or has(bone, "neck")) return .skin;
    if (has(bone, "hand") or has(bone, "f_") or has(bone, "thumb")) return .hands;
    if (has(bone, "upper_arm") or has(bone, "forearm")) return .sleeve;
    if (has(bone, "foot") or has(bone, "toe")) return .feet;
    if (has(bone, "hips") or has(bone, "thigh") or has(bone, "shin")) return .legs;
    return .top;
}

pub const Hair = enum { none, crop, spikes, undercut, ponytail, bun, mohawk, long, slick };
pub const Headwear = enum { none, hood, hood_down, beanie, goggles };
pub const Face = enum { none, mask, beard, visor };
pub const Coat = enum { none, short, long };
pub const Pads = enum { none, left, right, both };

pub const Design = struct {
    name: []const u8,
    skin: u24,
    hair_c: u24,
    top: u24,
    sleeve: u24,
    hands: u24,
    legs: u24,
    feet: u24,
    /// secondary colour: armour, trim, collars
    trim: u24,
    /// the agent's own light colour (visor, gauntlet seams, goggles)
    glow: u24,
    hair: Hair = .crop,
    headwear: Headwear = .none,
    face: Face = .none,
    coat: Coat = .none,
    pads: Pads = .none,
    collar: bool = false,
    scarf: bool = false,
    gauntlets: bool = false,
    kneepads: bool = false,
    harness: bool = false,
    belt: bool = true,
};

pub const roster = [_]Design{
    // Kestrel: a fast entry: an orange shell jacket, spiked hair, goggles
    .{ .name = "Kestrel", .skin = 0xC68E6A, .hair_c = 0x2A1B14, .top = 0xE0702C, .sleeve = 0xE0702C, .hands = 0x26272B, .legs = 0x2F3340, .feet = 0x1E1F22, .trim = 0xE9E6E0, .glow = 0xFFB066, .hair = .spikes, .headwear = .goggles, .pads = .left, .collar = true },
    // Moth: recon: a hooded lavender long coat, masked, silver hair
    .{ .name = "Moth", .skin = 0xE8C9B5, .hair_c = 0xCFCBD6, .top = 0x7C6E8C, .sleeve = 0x6A5E79, .hands = 0x3A3442, .legs = 0x3D3846, .feet = 0x2A262E, .trim = 0xD9C9A3, .glow = 0xC6A8FF, .hair = .long, .headwear = .hood, .face = .mask, .coat = .long },
    // Basalt: a heavy: bare arms, double pauldrons, lava-lit gauntlets
    .{ .name = "Basalt", .skin = 0x6B4430, .hair_c = 0x1A1210, .top = 0x34363A, .sleeve = 0x6B4430, .hands = 0x222326, .legs = 0x45403A, .feet = 0x1C1C1E, .trim = 0x5C6068, .glow = 0xFF7A1A, .hair = .none, .face = .beard, .pads = .both, .gauntlets = true, .kneepads = true },
    // Juniper: a controller: forest-green jacket, auburn ponytail, scarf
    .{ .name = "Juniper", .skin = 0xF0C8A8, .hair_c = 0x8A3A1E, .top = 0x2F5A44, .sleeve = 0x2F5A44, .hands = 0xB8936A, .legs = 0x3B3A35, .feet = 0x5A3E2A, .trim = 0xE5DCC8, .glow = 0x8BE38B, .hair = .ponytail, .coat = .short, .scarf = true },
    // Wren: small and quick: a yellow hoodie, navy track pants, a bun
    .{ .name = "Wren", .skin = 0xA9714E, .hair_c = 0x141012, .top = 0xF2C230, .sleeve = 0x22304A, .hands = 0x22304A, .legs = 0x22304A, .feet = 0xE6E6E6, .trim = 0x22304A, .glow = 0xFFE066, .hair = .bun, .headwear = .hood_down, .kneepads = true },
    // Vex: tech: black with magenta, an undercut, a light visor, harness
    .{ .name = "Vex", .skin = 0xEBC2A6, .hair_c = 0x8E3BD6, .top = 0x1C1B22, .sleeve = 0x1C1B22, .hands = 0x111114, .legs = 0x2A2733, .feet = 0x18171C, .trim = 0xE0328A, .glow = 0xFF3DA8, .hair = .undercut, .face = .visor, .harness = true },
    // Cinder: fire: a deep red jacket, a flame-red mohawk, a face scarf
    .{ .name = "Cinder", .skin = 0x8C5A3C, .hair_c = 0xD8431E, .top = 0x7A1F1A, .sleeve = 0x2A2222, .hands = 0x2A2222, .legs = 0x262222, .feet = 0x1A1717, .trim = 0x2C2626, .glow = 0xFF5A1F, .hair = .mohawk, .face = .mask, .pads = .right, .gauntlets = true },
    // Halcyon: calm: a long white coat with teal, long white hair
    .{ .name = "Halcyon", .skin = 0x4E3426, .hair_c = 0xE6E8EC, .top = 0xE8EAEC, .sleeve = 0x2E7F86, .hands = 0x2E3438, .legs = 0x30383D, .feet = 0x23282B, .trim = 0x2E9AA3, .glow = 0x6FF0FF, .hair = .long, .coat = .long, .collar = true },
    // Rook: the veteran: olive field jacket, beanie, beard, kneepads
    .{ .name = "Rook", .skin = 0xD9AE90, .hair_c = 0x4A3526, .top = 0x4F5A3A, .sleeve = 0x4F5A3A, .hands = 0x3C3328, .legs = 0x5C5446, .feet = 0x3A2E22, .trim = 0x2B2E30, .glow = 0xFFC266, .hair = .crop, .headwear = .beanie, .face = .beard, .kneepads = true, .pads = .left },
    // Sable: a shadow: all black, gold trim, slick hair, a half mask
    .{ .name = "Sable", .skin = 0xF2D3C2, .hair_c = 0x0E0E10, .top = 0x141416, .sleeve = 0x141416, .hands = 0x141416, .legs = 0x1C1C20, .feet = 0x0E0E10, .trim = 0xC9A34A, .glow = 0xFFD27A, .hair = .slick, .face = .mask, .coat = .long, .collar = true },
};

pub fn get(slot: usize) *const Design {
    return &roster[slot % roster.len];
}

/// Surface for one body region.
pub fn regionSurface(d: *const Design, r: Region) Surface {
    return switch (r) {
        .skin => .{ .color = hex(d.skin), .material = .skin, .roughness = 0.6 },
        .top => .{ .color = hex(d.top), .material = .cloth, .roughness = 0.82 },
        .sleeve => if (d.sleeve == d.skin)
            .{ .color = hex(d.skin), .material = .skin, .roughness = 0.6 }
        else
            .{ .color = hex(d.sleeve), .material = .cloth, .roughness = 0.82 },
        .hands => .{ .color = hex(d.hands), .material = .rubber, .roughness = 0.6 },
        .legs => .{ .color = hex(d.legs), .material = .cloth, .roughness = 0.85 },
        .feet => .{ .color = hex(d.feet), .material = .rubber, .roughness = 0.55 },
    };
}

/// Bone frames the outfit is built on (see character.boneFrame: -Z is the
/// body's front, +X its right, +Y along the bone).
pub const Frames = struct {
    head: Mat4,
    neck: Mat4,
    chest: Mat4,
    spine2: Mat4,
    hips: Mat4,
    ua_l: Mat4,
    ua_r: Mat4,
    fa_l: Mat4,
    fa_r: Mat4,
    thigh_l: Mat4,
    thigh_r: Mat4,
    shin_l: Mat4,
    shin_r: Mat4,
};

const B = mesh.Builder;

fn put(b: *B, base: Mat4, p: Vec3, h: Vec3, r: f32, s: Surface) void {
    b.xf = base;
    b.roundBox(p, h, r, s, 2);
}

/// A part turned about its own centre: `rx` pitches it (about X), `rz`
/// rolls it (about Z).
fn putR(b: *B, base: Mat4, p: Vec3, rx: f32, rz: f32, h: Vec3, r: f32, s: Surface) void {
    b.xf = base.mul(Mat4.translate(p)).mul(Mat4.rotZ(rz)).mul(Mat4.rotX(rx));
    b.roundBox(.zero, h, r, s, 2);
}

pub fn buildOutfit(b: *B, f: Frames, d: *const Design, team: [3]f32, carrying: bool) void {
    const saved = b.xf;
    defer b.xf = saved;
    const hair: Surface = .{ .color = hex(d.hair_c), .material = .cloth, .roughness = 0.55 };
    const top: Surface = .{ .color = hex(d.top), .material = .cloth, .roughness = 0.82 };
    const trim: Surface = .{ .color = hex(d.trim), .material = .painted, .roughness = 0.45, .metal = 0.25 };
    const dark: Surface = .{ .color = hex(0x1D1E22), .material = .rubber, .roughness = 0.6 };
    const glow: Surface = .{ .color = hex(d.glow), .material = .emissive };
    const team_glow: Surface = .{ .color = team, .material = .emissive };
    const eye: Surface = .{ .color = hex(0x141518), .material = .painted, .roughness = 0.25 };

    // ---- face: eyes and brows (hidden under a visor)
    if (d.face != .visor) {
        for ([_]f32{ -1, 1 }) |sx| {
            put(b, f.head, V(sx * 0.036, 0.122, -0.098), V(0.014, 0.008, 0.012), 0.006, eye);
            put(b, f.head, V(sx * 0.037, 0.145, -0.1), V(0.022, 0.005, 0.01), 0.004, hair);
        }
    }

    // ---- hair
    const cap_lo = V(0, 0.172, 0.018);
    const cap_h = V(0.1, 0.07, 0.112);
    switch (d.hair) {
        .none => {},
        .crop => put(b, f.head, cap_lo, cap_h, 0.065, hair),
        .slick => {
            put(b, f.head, cap_lo.add(V(0, 0.008, 0)), cap_h, 0.065, hair);
            putR(b, f.head, V(0, 0.215, -0.04), 0.25, 0, V(0.085, 0.03, 0.07), 0.03, hair);
        },
        .spikes => {
            put(b, f.head, cap_lo, cap_h, 0.065, hair);
            const spikes = [_][3]f32{ .{ -0.05, -0.05, 0.3 }, .{ 0.0, -0.06, 0.0 }, .{ 0.05, -0.05, -0.3 }, .{ -0.04, 0.03, 0.25 }, .{ 0.04, 0.03, -0.25 }, .{ 0.0, 0.08, 0.0 } };
            for (spikes) |sp| putR(b, f.head, V(sp[0], 0.235, sp[1]), -0.5 + sp[1] * 4, sp[2], V(0.022, 0.045, 0.022), 0.018, hair);
        },
        .undercut => {
            put(b, f.head, cap_lo.add(V(0, -0.01, 0.01)), V(0.098, 0.06, 0.108), 0.06, .{ .color = mixHex(d.hair_c, d.skin, 0.55), .material = .cloth, .roughness = 0.7 });
            putR(b, f.head, V(0.025, 0.235, -0.02), 0.1, -0.35, V(0.085, 0.04, 0.11), 0.04, hair);
        },
        .ponytail => {
            put(b, f.head, cap_lo, cap_h, 0.065, hair);
            putR(b, f.head, V(0, 0.17, 0.13), -0.5, 0, V(0.028, 0.035, 0.028), 0.025, hair);
            putR(b, f.head, V(0, 0.07, 0.17), 0.25, 0, V(0.03, 0.1, 0.03), 0.028, hair);
        },
        .bun => {
            put(b, f.head, cap_lo, cap_h, 0.065, hair);
            put(b, f.head, V(0, 0.25, 0.07), V(0.05, 0.045, 0.05), 0.045, hair);
        },
        .mohawk => {
            put(b, f.head, cap_lo.add(V(0, -0.012, 0.0)), V(0.097, 0.06, 0.108), 0.06, .{ .color = mixHex(d.hair_c, d.skin, 0.75), .material = .cloth, .roughness = 0.7 });
            putR(b, f.head, V(0, 0.25, 0.0), -0.1, 0, V(0.02, 0.05, 0.12), 0.02, hair);
        },
        .long => {
            put(b, f.head, cap_lo, cap_h, 0.065, hair);
            put(b, f.head, V(0, 0.07, 0.085), V(0.1, 0.13, 0.045), 0.04, hair);
        },
    }

    // ---- headwear
    switch (d.headwear) {
        .none => {},
        .hood => {
            const hood: Surface = .{ .color = hex(d.top), .material = .cloth, .roughness = 0.85 };
            put(b, f.head, V(0, 0.24, 0.02), V(0.125, 0.04, 0.135), 0.04, hood);
            for ([_]f32{ -1, 1 }) |sx| put(b, f.head, V(sx * 0.118, 0.13, 0.01), V(0.03, 0.12, 0.125), 0.03, hood);
            put(b, f.head, V(0, 0.12, 0.115), V(0.125, 0.14, 0.035), 0.035, hood);
            put(b, f.chest, V(0, 0.19, 0.1), V(0.13, 0.05, 0.06), 0.04, hood);
        },
        .hood_down => put(b, f.chest, V(0, 0.18, 0.11), V(0.13, 0.06, 0.07), 0.05, .{ .color = hex(d.top), .material = .cloth, .roughness = 0.85 }),
        .beanie => {
            const knit: Surface = .{ .color = hex(d.trim), .material = .cloth, .roughness = 0.95 };
            put(b, f.head, V(0, 0.2, 0.015), V(0.108, 0.065, 0.118), 0.065, knit);
            put(b, f.head, V(0, 0.165, 0.015), V(0.112, 0.022, 0.122), 0.02, knit);
        },
        .goggles => {
            put(b, f.head, V(0, 0.19, 0.01), V(0.104, 0.016, 0.115), 0.014, dark);
            for ([_]f32{ -1, 1 }) |sx| {
                putR(b, f.head, V(sx * 0.04, 0.2, -0.1), -0.35, 0, V(0.03, 0.022, 0.012), 0.012, trim);
                putR(b, f.head, V(sx * 0.04, 0.2, -0.108), -0.35, 0, V(0.022, 0.015, 0.006), 0.005, glow);
            }
        },
    }

    // ---- lower face
    switch (d.face) {
        .none => {},
        .mask => {
            put(b, f.head, V(0, 0.065, -0.045), V(0.092, 0.05, 0.065), 0.04, .{ .color = hex(d.trim), .material = .painted, .roughness = 0.5, .metal = 0.2 });
            put(b, f.head, V(0, 0.07, -0.108), V(0.05, 0.004, 0.004), 0.003, glow);
        },
        .beard => {
            put(b, f.head, V(0, 0.055, -0.055), V(0.082, 0.045, 0.055), 0.04, hair);
        },
        .visor => {
            put(b, f.head, V(0, 0.125, -0.02), V(0.106, 0.026, 0.1), 0.022, dark);
            put(b, f.head, V(0, 0.125, -0.112), V(0.088, 0.016, 0.006), 0.006, glow);
        },
    }

    // ---- neck: collar or scarf
    if (d.collar) {
        put(b, f.chest, V(0, 0.2, 0.06), V(0.1, 0.06, 0.03), 0.025, top);
        for ([_]f32{ -1, 1 }) |sx| putR(b, f.chest, V(sx * 0.085, 0.19, -0.01), 0, sx * 0.25, V(0.025, 0.055, 0.06), 0.022, top);
    }
    if (d.scarf) {
        const sc: Surface = .{ .color = hex(d.trim), .material = .cloth, .roughness = 0.9 };
        put(b, f.neck, V(0, 0.02, 0), V(0.085, 0.045, 0.085), 0.045, sc);
        putR(b, f.chest, V(0.05, 0.05, -0.13), 0.1, 0.12, V(0.035, 0.11, 0.015), 0.014, sc);
    }

    // ---- torso: jacket bulk, harness, belt
    put(b, f.chest, V(0, -0.02, -0.1), V(0.145, 0.12, 0.03), 0.03, top);
    put(b, f.chest, V(0, -0.0, 0.1), V(0.14, 0.13, 0.03), 0.03, top);
    if (d.harness) {
        for ([_]f32{ -1, 1 }) |sx| putR(b, f.chest, V(sx * 0.05, -0.01, -0.13), 0, sx * 0.45, V(0.018, 0.15, 0.008), 0.006, trim);
        put(b, f.chest, V(0, -0.02, -0.14), V(0.03, 0.03, 0.012), 0.01, glow);
    }
    if (d.belt) {
        put(b, f.hips, V(0, 0.07, 0), V(0.155, 0.025, 0.115), 0.02, dark);
        put(b, f.hips, V(0.11, 0.02, -0.08), V(0.035, 0.04, 0.025), 0.012, dark);
    }

    // ---- coat tails (from the waist, open at the front)
    if (d.coat != .none) {
        const len: f32 = if (d.coat == .long) 0.27 else 0.15;
        const cy = 0.05 - len;
        putR(b, f.hips, V(0, cy, 0.135), -0.12, 0, V(0.165, len, 0.016), 0.014, top);
        for ([_]f32{ -1, 1 }) |sx| {
            putR(b, f.hips, V(sx * 0.15, cy, 0.0), 0, sx * 0.1, V(0.016, len, 0.11), 0.014, top);
            putR(b, f.hips, V(sx * 0.095, cy, -0.125), 0.12, 0, V(0.065, len, 0.016), 0.014, top);
            // trim along the front edge
            putR(b, f.hips, V(sx * 0.034, cy, -0.135), 0.12, 0, V(0.008, len, 0.008), 0.006, trim);
        }
    }

    // ---- shoulders and arms
    const pads = [_]struct { on: bool, f: Mat4 }{
        .{ .on = d.pads == .left or d.pads == .both, .f = f.ua_l },
        .{ .on = d.pads == .right or d.pads == .both, .f = f.ua_r },
    };
    for (pads, 0..) |pd, side| {
        if (pd.on) {
            put(b, pd.f, V(0, 0.045, 0), V(0.075, 0.07, 0.082), 0.05, trim);
            put(b, pd.f, V(0, 0.12, 0), V(0.072, 0.012, 0.08), 0.01, dark);
        }
        // team light: a small band on the upper arm
        put(b, pd.f, V(0, 0.15, 0), V(0.05, 0.008, 0.052), 0.006, team_glow);
        if (d.gauntlets) {
            const fa = if (side == 0) f.fa_l else f.fa_r;
            put(b, fa, V(0, 0.14, 0), V(0.048, 0.085, 0.048), 0.03, trim);
            put(b, fa, V(0, 0.14, -0.05), V(0.012, 0.07, 0.004), 0.004, glow);
        }
    }

    // ---- legs
    if (d.kneepads) {
        for ([_]Mat4{ f.shin_l, f.shin_r }) |sh| put(b, sh, V(0, 0.025, -0.055), V(0.05, 0.055, 0.025), 0.022, dark);
    }

    // ---- back: the charge when carrying, else a slim pack with the team light
    if (carrying) {
        put(b, f.chest, V(0, -0.02, 0.2), V(0.12, 0.13, 0.065), 0.03, .{ .color = hex(0x2E3236), .material = .painted, .roughness = 0.4, .metal = 0.7 });
        put(b, f.chest, V(0, -0.02, 0.268), V(0.045, 0.045, 0.004), 0.003, .{ .color = .{ 1, 0.3, 0.15 }, .material = .emissive });
    } else {
        put(b, f.chest, V(0, -0.05, 0.155), V(0.095, 0.1, 0.035), 0.03, dark);
        put(b, f.chest, V(0, 0.01, 0.192), V(0.05, 0.007, 0.002), 0.002, team_glow);
    }
}

/// The charge on an agent's back (GPU-skinned agents carry nothing else
/// built at runtime).
pub fn buildCarry(b: *B, chest: Mat4) void {
    const saved = b.xf;
    defer b.xf = saved;
    put(b, chest, V(0, -0.02, 0.2), V(0.12, 0.13, 0.065), 0.03, .{ .color = hex(0x2E3236), .material = .painted, .roughness = 0.4, .metal = 0.7 });
    put(b, chest, V(0, -0.02, 0.268), V(0.045, 0.045, 0.004), 0.003, .{ .color = .{ 1, 0.3, 0.15 }, .material = .emissive });
}

fn mixHex(a: u24, c: u24, t: f32) [3]f32 {
    const x = hex(a);
    const y = hex(c);
    return .{ x[0] + (y[0] - x[0]) * t, x[1] + (y[1] - x[1]) * t, x[2] + (y[2] - x[2]) * t };
}

test "every slot has a distinct design" {
    for (roster, 0..) |d, i| for (roster[i + 1 ..]) |e| try std.testing.expect(!std.mem.eql(u8, d.name, e.name));
}
