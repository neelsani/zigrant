//! Builds the static level mesh from the gameplay map: floors, walls with
//! trim, crates, containers, wall fixtures, a distant skyline, and baked
//! per-vertex ambient occlusion.
//!
//! Art direction ("Monolith"): cast-in-place concrete and dark polished
//! stone under an overcast sky, with sharp shadows from a low sun. Colour
//! comes almost only from light: a line of amber (A) or cyan (B) runs along
//! the foot of every wall that faces a site, the cover pillars carry the
//! same accent, and slim light slots punctuate the lanes. Edges are
//! chamfered so they catch the light; long walls get a rhythm of shallow
//! fins and recessed panels.
const std = @import("std");
const shared = @import("shared");
const mesh = @import("mesh.zig");
const m = shared.math;
const mapmod = shared.map;

const Vec3 = m.Vec3;
const Builder = mesh.Builder;
const Surface = mesh.Surface;
const hex = mesh.hex;
const V = Vec3.new;

pub const ACCENT_A = [3]f32{ 1.0, 0.55, 0.18 };
pub const ACCENT_B = [3]f32{ 0.2, 0.85, 1.0 };
/// neutral light slots in the lanes: cool white
const LAMP_WHITE = [3]f32{ 0.82, 0.9, 1.0 };

/// A static light fixture, used for dynamic light selection near the camera.
pub const Lamp = struct { pos: Vec3, color: [3]f32 };

pub const Level = struct {
    mesh: mesh.GpuMesh,
    lamps: []const Lamp,
};

const MAX_VERTS = 400_000;
const MAX_IDX = 900_000;

var verts_buf: [MAX_VERTS]mesh.Vertex = undefined;
var idx_buf: [MAX_IDX]u32 = undefined;
var lamps_buf: [128]Lamp = undefined;

fn hash(x: i32, y: i32) f32 {
    var h: u32 = @bitCast(x *% 374761393 +% y *% 668265263);
    h = (h ^ (h >> 13)) *% 1274126177;
    h ^= h >> 16;
    return @as(f32, @floatFromInt(h & 0xffff)) / 65535.0;
}

fn mixc(a: [3]f32, b: [3]f32, t: f32) [3]f32 {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t };
}

fn floorSurface(ch: u8, col: i32, row: i32) Surface {
    const v = hash(col, row) * 0.5;
    return switch (ch) {
        // sites: dark polished stone, warm charcoal (A) and blue slate (B)
        'A' => .{ .color = mixc(hex(0x3B3936), hex(0x46423D), v), .material = .slab, .roughness = 0.26 },
        'B' => .{ .color = mixc(hex(0x323840), hex(0x3B424B), v), .material = .slab, .roughness = 0.26 },
        // spawns: pale, matte
        'a' => .{ .color = hex(0x7A7874), .material = .slab, .roughness = 0.85 },
        'd' => .{ .color = hex(0x75787A), .material = .slab, .roughness = 0.85 },
        // lanes: troweled concrete
        // lanes: troweled concrete; slab to slab the pour varies, and now
        // and then a newer, cooler replacement slab
        else => blk: {
            const h = hash(col, row);
            const h2 = hash(col * 7 + 3, row * 13 + 5);
            if (h2 < 0.12) break :blk .{ .color = mixc(hex(0x7D7C7A), hex(0x858481), h), .material = .slab, .roughness = 0.82 };
            break :blk .{ .color = mixc(hex(0x635F5A), hex(0x7A7771), h), .material = .slab, .roughness = 0.58 + 0.2 * h2 };
        },
    };
}

fn isWall(col: i32, row: i32) bool {
    if (col < 0 or row < 0 or col >= mapmod.W or row >= mapmod.H) return true;
    return mapmod.layout[@intCast(row)][@intCast(col)] == '#';
}

fn charAt(col: i32, row: i32) u8 {
    if (col < 0 or row < 0 or col >= mapmod.W or row >= mapmod.H) return '#';
    return mapmod.layout[@intCast(row)][@intCast(col)];
}

/// Sagging service cables strung across lanes just under the wall tops:
/// one where a floor cell hugs a wall and the opposite wall is at most 4
/// cells away, on roughly one row in eight, never over sites or spawns.
/// Visual only (thin and high, they hide nothing).
fn buildCables(b: *Builder) void {
    const cable: Surface = .{ .color = hex(0x1C1D20), .material = .rubber, .roughness = 0.6 };
    const clampc: Surface = .{ .color = hex(0x3A3D42), .material = .painted, .roughness = 0.5, .metal = 0.6 };
    const H: f32 = 4.5;
    const SAG: f32 = 0.4;
    const SEGS = 16;
    for (0..mapmod.H) |ru| for (0..mapmod.W) |cu| {
        const col: i32 = @intCast(cu);
        const row: i32 = @intCast(ru);
        if (charAt(col, row) != '.') continue;
        // across x (lanes running north-south), then across z
        for (0..2) |axis| {
            const dc: i32 = if (axis == 0) 1 else 0;
            const dr: i32 = if (axis == 0) 0 else 1;
            if (!isWall(col - dc, row - dr)) continue;
            if (hash(col * 17 + @as(i32, @intCast(axis)) * 5, row * 23 + 9) > 0.3) continue;
            var k: i32 = 1;
            var found = false;
            while (k <= 4) : (k += 1) {
                const ch = charAt(col + dc * k, row + dr * k);
                if (ch == '#') {
                    found = true;
                    break;
                }
                if (ch != '.' and ch != 'c' and ch != 'C') break;
            }
            if (!found or k < 2) continue;
            const lo = mapmod.cellMin(col, row);
            const mid = if (axis == 0) lo.z + mapmod.CELL * 0.5 else lo.x + mapmod.CELL * 0.5;
            const a0 = if (axis == 0) lo.x else lo.z;
            const a1 = a0 + @as(f32, @floatFromInt(k)) * mapmod.CELL;
            const r: f32 = 0.012;
            for (0..SEGS) |si| {
                const t0 = @as(f32, @floatFromInt(si)) / SEGS;
                const t1 = @as(f32, @floatFromInt(si + 1)) / SEGS;
                const y0 = H - SAG * 4 * t0 * (1 - t0);
                const y1 = H - SAG * 4 * t1 * (1 - t1);
                const e0 = a0 + (a1 - a0) * t0;
                const e1 = a0 + (a1 - a0) * t1;
                const p0 = if (axis == 0) V(e0, y0, mid) else V(mid, y0, e0);
                const p1 = if (axis == 0) V(e1, y1, mid) else V(mid, y1, e1);
                // two crossed ribbons from sag point to sag point (a smooth
                // curve, where boxes stepped), wound both ways
                const side = if (axis == 0) V(0, 0, r) else V(r, 0, 0);
                const upv = V(0, r, 0);
                for ([_]Vec3{ side, upv }) |o| {
                    const q = [4]Vec3{ p0.sub(o), p1.sub(o), p1.add(o), p0.add(o) };
                    const nrm = if (o.y != 0) side.norm() else V(0, 1, 0);
                    b.quad(q, nrm, cable, 0);
                    b.quad(.{ q[3], q[2], q[1], q[0] }, nrm.scale(-1), cable, 0);
                }
            }
            // wall clamps at both ends
            for ([_]f32{ a0, a1 }) |e| {
                const s0 = if (e == a0) e else e - 0.06;
                if (axis == 0)
                    b.box(V(s0, H - 0.05, mid - 0.04), V(s0 + 0.06, H + 0.05, mid + 0.04), clampc, null, 0, .{})
                else
                    b.box(V(mid - 0.04, H - 0.05, s0), V(mid + 0.04, H + 0.05, s0 + 0.06), clampc, null, 0, .{});
            }
        }
    };
}

pub fn build(map: *const mapmod.Map) Level {
    var b: Builder = .{ .verts = &verts_buf, .idx = &idx_buf };
    var nlamps: usize = 0;

    // ---- floors
    for (0..mapmod.H) |ru| {
        for (0..mapmod.W) |cu| {
            const col: i32 = @intCast(cu);
            const row: i32 = @intCast(ru);
            const ch = charAt(col, row);
            if (ch == '#') continue;
            const lo = mapmod.cellMin(col, row);
            const hi = lo.add(.{ .x = mapmod.CELL, .z = mapmod.CELL });
            b.quad(.{ V(lo.x, 0, hi.z), V(hi.x, 0, hi.z), V(hi.x, 0, lo.z), V(lo.x, 0, lo.z) }, .up, floorSurface(ch, col, row), 0.5);

            // glowing site borders
            const site = ch == 'A' or ch == 'B';
            if (site) {
                const accent = if (ch == 'A') ACCENT_A else ACCENT_B;
                const glow: Surface = .{ .color = accent, .material = .emissive };
                const w: f32 = 0.07;
                const y: f32 = 0.006;
                const dirs = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
                for (dirs) |d| {
                    const nc = charAt(col + d[0], row + d[1]);
                    if (nc == ch or nc == '#' or nc == 'c' or nc == 'C') continue;
                    const e: [4]Vec3 = switch (d[0] * 10 + d[1]) {
                        10 => .{ V(hi.x - w, y, hi.z), V(hi.x, y, hi.z), V(hi.x, y, lo.z), V(hi.x - w, y, lo.z) },
                        -10 => .{ V(lo.x, y, hi.z), V(lo.x + w, y, hi.z), V(lo.x + w, y, lo.z), V(lo.x, y, lo.z) },
                        1 => .{ V(lo.x, y, hi.z), V(hi.x, y, hi.z), V(hi.x, y, hi.z - w), V(lo.x, y, hi.z - w) },
                        else => .{ V(lo.x, y, lo.z + w), V(hi.x, y, lo.z + w), V(hi.x, y, lo.z), V(lo.x, y, lo.z) },
                    };
                    b.quad(e, .up, glow, 0);
                }
            }
        }
    }

    // ---- walls, crates, containers
    for (map.slice()) |bx| {
        const lo = bx.aabb.min;
        const hi = bx.aabb.max;
        const ctr = bx.aabb.center();
        const hc: i32 = @intFromFloat(ctr.x * 3);
        const hr: i32 = @intFromFloat(ctr.z * 3);
        switch (bx.kind) {
            .wall => {
                const t = hash(hc, hr);
                const concrete: Surface = .{ .color = mixc(hex(0x8F8D88), hex(0x9C9993), t), .material = .cast, .roughness = 0.78 };
                b.box(lo, hi, concrete, null, 0.5, .{ .bottom = false, .top = false });
                // a shadow gap at the foot: dark, slightly proud
                const gap: Surface = .{ .color = hex(0x1E2023), .material = .painted, .roughness = 0.6, .metal = 0.3 };
                const e: f32 = 0.012;
                b.box(V(lo.x - e, 0, lo.z - e), V(hi.x + e, 0.07, hi.z + e), gap, null, 0.5, .{ .bottom = false });
                // coping: a graphite metal cap, chamfered, overhanging a touch
                const cap: Surface = .{ .color = hex(0x5E6065), .material = .painted, .roughness = 0.62, .metal = 0.2 };
                const ch_ = V((hi.x - lo.x) * 0.5 + 0.06, 0.08, (hi.z - lo.z) * 0.5 + 0.06);
                b.roundBox(V(ctr.x, mapmod.WALL_H - 0.08, ctr.z), ch_, 0.03, cap, 1);
            },
            .crate => buildCrate(&b, lo, hi, hash(hc, hr)),
            .tall_crate => buildContainer(&b, lo, hi, hash(hc, hr)),
        }
    }

    // ---- wall fixtures on exposed faces: lamps, pipes, vents
    for (0..mapmod.H) |ru| {
        for (0..mapmod.W) |cu| {
            const col: i32 = @intCast(cu);
            const row: i32 = @intCast(ru);
            if (!isWall(col, row)) continue;
            const dirs = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
            for (dirs, 0..) |d, di| {
                if (isWall(col + d[0], row + d[1])) continue;
                const n = V(@floatFromInt(d[0]), 0, @floatFromInt(d[1]));
                const lo = mapmod.cellMin(col, row);
                const center = lo.add(.{ .x = mapmod.CELL * 0.5, .z = mapmod.CELL * 0.5 });
                const face = center.add(n.scale(mapmod.CELL * 0.5));
                const tangent = V(-n.z, 0, n.x);
                const hsel = hash(col * 7 + @as(i32, @intCast(di)), row * 13);
                const nch = charAt(col + d[0], row + d[1]);
                // the foot of a wall facing a site: a line of the site's light
                if (nch == 'A' or nch == 'B') {
                    const accent = if (nch == 'A') ACCENT_A else ACCENT_B;
                    b.xf = m.Mat4.basis(tangent, .up, n, face);
                    b.box(V(-1.0, 0.085, 0.006), V(1.0, 0.13, 0.03), .{ .color = accent, .material = .emissive }, null, 0, .{ .bottom = false });
                    b.xf = m.Mat4.identity;
                }
                if (hsel < 0.13) {
                    // a slim vertical light slot in a graphite frame
                    const accent = if (nch == 'A') ACCENT_A else if (nch == 'B') ACCENT_B else LAMP_WHITE;
                    const p = face.add(.{ .y = 1.15 });
                    const frame: Surface = .{ .color = hex(0x1F2125), .material = .painted, .roughness = 0.3, .metal = 0.7 };
                    b.xf = m.Mat4.basis(tangent, .up, n, p);
                    b.roundBox(V(0, 0.8, 0.025), V(0.09, 0.86, 0.025), 0.012, frame, 1);
                    b.box(V(-0.035, 0.0, 0.05), V(0.035, 1.6, 0.058), .{ .color = accent, .material = .emissive }, null, 0, .{ .bottom = false, .top = false });
                    b.xf = m.Mat4.identity;
                    if (nlamps < lamps_buf.len) {
                        lamps_buf[nlamps] = .{ .pos = p.add(.{ .y = 1.0 }).add(n.scale(0.5)), .color = accent };
                        nlamps += 1;
                    }
                } else if (hsel < 0.27 and nch != 'A' and nch != 'B') {
                    // a downpipe: graphite, bracketed to the wall
                    const pipe: Surface = .{ .color = hex(0x2B2E33), .material = .painted, .roughness = 0.4, .metal = 0.8 };
                    const p = face.add(n.scale(0.09)).add(tangent.scale(0.7));
                    b.cylinder(p, 0.055, mapmod.WALL_H - 0.16, pipe, 10);
                    b.xf = m.Mat4.basis(tangent, .up, n, face.add(tangent.scale(0.7)));
                    var y: f32 = 0.6;
                    while (y < mapmod.WALL_H - 0.4) : (y += 1.4) {
                        b.box(V(-0.075, y, 0), V(0.075, y + 0.05, 0.13), pipe, null, 0, .{ .bottom = false });
                    }
                    b.xf = m.Mat4.identity;
                } else if (hsel < 0.22) {
                    // a recessed dark panel (reads as a service door / glass)
                    const glass: Surface = .{ .color = hex(0x15181C), .material = .painted, .roughness = 0.12, .metal = 0.6 };
                    const frame: Surface = .{ .color = hex(0x2A2C30), .material = .painted, .roughness = 0.35, .metal = 0.75 };
                    b.xf = m.Mat4.basis(tangent, .up, n, face.add(.{ .y = 0.07 }));
                    b.box(V(-0.62, 0, 0.0), V(0.62, 2.3, 0.03), frame, null, 0, .{ .bottom = false });
                    b.box(V(-0.55, 0.05, 0.03), V(0.55, 2.22, 0.035), glass, null, 0, .{ .bottom = false });
                    b.xf = m.Mat4.identity;
                }
            }
        }
    }

    buildWallRhythm(&b);
    buildFloorDetail(&b);
    buildSiteInlays(&b);
    buildSignage(&b);
    buildCables(&b);
    buildSpawnMarks(&b);
    buildFacades(&b);
    buildGates(&b);

    // ---- distant skyline: concrete towers and slabs, lit window slits
    {
        var i: i32 = 0;
        while (i < 64) : (i += 1) {
            const ang = @as(f32, @floatFromInt(i)) / 64.0 * std.math.tau + hash(i, 3) * 0.06;
            const dist = 64 + hash(i, 7) * 36;
            const c = V(@cos(ang) * dist, 0, @sin(ang) * dist * 0.92);
            const sel = hash(i, 19);
            // slender towers or long low slabs
            const tower = sel < 0.55;
            const w = if (tower) 3 + hash(i, 11) * 4 else 8 + hash(i, 11) * 10;
            const d = if (tower) 3 + hash(i, 13) * 4 else 4 + hash(i, 13) * 5;
            const h = if (tower) 22 + hash(i, 17) * 34 else 8 + hash(i, 17) * 10;
            const s: Surface = .{ .color = mixc(hex(0x3E4146), hex(0x55585C), hash(i, 23)), .material = .cast, .roughness = 0.85 };
            b.box(V(c.x - w, 0, c.z - d), V(c.x + w, h, c.z + d), s, .{ .color = hex(0x2A2C30), .material = .painted, .roughness = 0.5, .metal = 0.5 }, 0, .{ .bottom = false });
            // window slits: thin horizontal light bands, a few floors lit
            var fl: f32 = 3;
            while (fl < h - 2) : (fl += 3.2) {
                const fi: i32 = @intFromFloat(fl);
                if (hash(i * 31 + fi, 41) > 0.32) continue;
                const lit: Surface = .{ .color = if (hash(i, fi) < 0.5) [3]f32{ 1.0, 0.86, 0.66 } else [3]f32{ 0.75, 0.9, 1.0 }, .material = .emissive };
                b.box(V(c.x - w - 0.02, fl, c.z - d - 0.02), V(c.x + w + 0.02, fl + 0.22, c.z + d + 0.02), lit, null, 0, .{ .bottom = false, .top = false });
            }
        }
        // ground apron beyond the map
        const g: Surface = .{ .color = hex(0x4A4B4D), .material = .slab, .roughness = 0.9 };
        const R: f32 = 170;
        b.quad(.{ V(-R, -0.01, R), V(R, -0.01, R), V(R, -0.01, -R), V(-R, -0.01, -R) }, .up, g, 0);
    }

    bakeAo(&b, map);
    return .{ .mesh = b.upload("level"), .lamps = lamps_buf[0..nlamps] };
}

// ---------------------------------------------------------------------------
// architecture above the play space
//
// Smokes and flashes arc over the 5 m interior walls, so anything built
// above them would hide utility that the simulation lets through. Only the
// walls on the map's edge, beyond which nothing is ever thrown, rise
// higher: they become the faces of the buildings that enclose the map.

/// A wall cell on the edge: walls all the way to the border in some
/// direction, so the open side faces the map and the other faces nothing.
/// Structure on every exposed wall face: a dark reveal groove at 3 m, and
/// a shallow pilaster at every third cell edge (6 cm proud: inside the
/// collision tolerance, so shots and players still meet the wall plane).
// (quads here list their corners from +tan to -tan: tan x up points into
// the wall, so the other order would face away from the player and be culled)
fn buildWallRhythm(b: *Builder) void {
    const pil: Surface = .{ .color = hex(0x9F9C96), .material = .cast, .roughness = 0.72 };
    const groove: Surface = .{ .color = hex(0x303236), .material = .painted, .roughness = 0.7 };
    const dirs = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
    for (0..mapmod.H) |ru| for (0..mapmod.W) |cu| {
        const col: i32 = @intCast(cu);
        const row: i32 = @intCast(ru);
        if (!isWall(col, row)) continue;
        for (dirs, 0..) |d, di| {
            if (isWall(col + d[0], row + d[1])) continue;
            // faces carrying a fixture (lamp slot, downpipe, service door:
            // see the fixtures pass) keep a plain face
            const hsel = hash(col * 7 + @as(i32, @intCast(di)), row * 13);
            const fixture = hsel < 0.27;
            const n = V(@floatFromInt(d[0]), 0, @floatFromInt(d[1]));
            const tan = V(-n.z, 0, n.x);
            const center = mapmod.cellMin(col, row).add(.{ .x = mapmod.CELL * 0.5, .z = mapmod.CELL * 0.5 });
            const face = center.add(n.scale(mapmod.CELL * 0.5));
            b.xf = m.Mat4.basis(tan, .up, n, face);
            b.box(V(-1.0, 2.98, -0.004), V(1.0, 3.03, 0.003), groove, null, 0, .{});
            // finish of this 3-cell block of wall, below the reveal
            const along_c: i32 = if (d[0] != 0) row else col;
            const across: i32 = if (d[0] != 0) col * 2 + d[0] else row * 2 + d[1];
            const fsel = hash(@divFloor(along_c, 3) * 31 + across, across * 7 + 5);
            const nch = charAt(col + d[0], row + d[1]);
            const site_face = nch == 'A' or nch == 'B';
            // zone colour for wayfinding: A side warm, B side teal, mid slate
            const zone: [3]f32 = if (face.x < -12) hex(0xB07A3C) else if (face.x > 12) hex(0x2F8A8C) else hex(0x5C6878);
            const zone_dim: [3]f32 = .{ zone[0] * 0.35 + 0.3, zone[1] * 0.35 + 0.3, zone[2] * 0.35 + 0.3 };
            if (!fixture) {
                // a painted stripe at hip height on every plain face
                const stripe: Surface = .{ .color = zone, .material = .painted, .roughness = 0.5 };
                b.quad(.{ V(1.0, 1.0, 0.0035), V(-1.0, 1.0, 0.0035), V(-1.0, 1.07, 0.0035), V(1.0, 1.07, 0.0035) }, .{ .z = 1 }, stripe, 0.5);
            }
            if (!fixture) {
                if (site_face and fsel < 0.5) {
                    // polished stone slabs, joints every cell
                    const stone: Surface = .{ .color = hex(0x3B3C40), .material = .slab, .roughness = 0.3 };
                    b.quad(.{ V(0.995, 0.14, 0.002), V(-0.995, 0.14, 0.002), V(-0.995, 2.9, 0.002), V(0.995, 2.9, 0.002) }, .{ .z = 1 }, stone, 0.5);
                } else if (fsel < 0.3) {
                    // ribbed graphite cladding with a sill
                    const clad: Surface = .{ .color = hex(0x7A7F87), .material = .metal_ribbed, .roughness = 0.62, .metal = 0.15 };
                    const sill: Surface = .{ .color = hex(0x26282C), .material = .painted, .roughness = 0.4, .metal = 0.6 };
                    b.quad(.{ V(1.0, 0.07, 0.002), V(-1.0, 0.07, 0.002), V(-1.0, 2.88, 0.002), V(1.0, 2.88, 0.002) }, .{ .z = 1 }, clad, 0.5);
                    b.box(V(-1.0, 2.88, 0), V(1.0, 2.93, 0.03), sill, null, 0, .{});
                } else {
                    // a darker base band
                    const base: Surface = .{ .color = zone_dim, .material = .cast, .roughness = 0.8 };
                    b.quad(.{ V(1.0, 0.07, 0.002), V(-1.0, 0.07, 0.002), V(-1.0, 1.0, 0.002), V(1.0, 1.0, 0.002) }, .{ .z = 1 }, base, 0.5);
                }
            }
            // a painted floor line 30 cm out from lane walls, in the zone
            // colour (worn: dimmer than the wall stripe)
            if (!site_face and charAt(col + d[0], row + d[1]) == '.') {
                const line_s: Surface = .{ .color = .{ zone[0] * 0.9 + 0.06, zone[1] * 0.9 + 0.06, zone[2] * 0.9 + 0.06 }, .material = .painted, .roughness = 0.7 };
                b.quad(.{ V(1.0, 0.004, 0.3), V(1.0, 0.004, 0.36), V(-1.0, 0.004, 0.36), V(-1.0, 0.004, 0.3) }, .{ .y = 1 }, line_s, 0.5);
            }
            // a service conduit along lane walls above head height: runs
            // whole 3-cell blocks so it reads as continuous, with a clamp
            // per cell and now and then a junction box (all within 4 cm of
            // the wall, so it hides nothing from thrown utility)
            if (fsel > 0.4) {
                const pipe: Surface = .{ .color = hex(0x4A4E55), .material = .painted, .roughness = 0.45, .metal = 0.55 };
                const clamp: Surface = .{ .color = hex(0x2A2C30), .material = .painted, .roughness = 0.5, .metal = 0.6 };
                b.box(V(-1.0, 3.3, 0), V(1.0, 3.335, 0.035), pipe, null, 0, .{});
                b.box(V(-0.03, 3.285, 0), V(0.03, 3.35, 0.04), clamp, null, 0, .{});
                if (hash(col * 5 + @as(i32, @intCast(di)) * 3, row * 11 + 2) < 0.17) {
                    const jb: Surface = .{ .color = hex(0x6B7078), .material = .painted, .roughness = 0.55, .metal = 0.4 };
                    b.box(V(0.35, 3.2, 0), V(0.6, 3.45, 0.04), jb, null, 0, .{ .bottom = false });
                    // conduit drop from the box
                    b.box(V(0.46, 2.2, 0), V(0.49, 3.2, 0.03), pipe, null, 0, .{});
                }
            }
            // pilasters where the cell index along the wall is a multiple of 3
            const along: i32 = if (d[0] != 0) row else col;
            if (@mod(along, 3) == 0 and !fixture) {
                const cap: f32 = mapmod.WALL_H - 0.16;
                b.box(V(-0.22, 0.07, 0), V(0.22, cap, 0.06), pil, null, 0, .{ .bottom = false });
                b.box(V(-0.235, 2.95, 0), V(0.235, 3.06, 0.075), groove, null, 0, .{});
            }
            b.xf = m.Mat4.identity;
        }
    };
}

/// Floors: a band of dark stone along the foot of every wall, and drain
/// grates now and then in the lanes.
fn buildFloorDetail(b: *Builder) void {
    const border: Surface = .{ .color = hex(0x5C5D61), .material = .slab, .roughness = 0.55 };
    const steel: Surface = .{ .color = hex(0x55585E), .material = .painted, .roughness = 0.45, .metal = 0.6 };
    const slot: Surface = .{ .color = hex(0x0E0F11), .material = .painted, .roughness = 0.9 };
    const dirs = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
    for (0..mapmod.H) |ru| for (0..mapmod.W) |cu| {
        const col: i32 = @intCast(cu);
        const row: i32 = @intCast(ru);
        if (isWall(col, row)) continue;
        const ch = charAt(col, row);
        const lo = mapmod.cellMin(col, row);
        const hi = lo.add(.{ .x = mapmod.CELL, .z = mapmod.CELL });
        const y: f32 = 0.003;
        const w: f32 = 0.32;
        for (dirs) |d| {
            if (!isWall(col + d[0], row + d[1])) continue;
            const q: [4]Vec3 = switch (d[0] * 10 + d[1]) {
                10 => .{ V(hi.x - w, y, hi.z), V(hi.x, y, hi.z), V(hi.x, y, lo.z), V(hi.x - w, y, lo.z) },
                -10 => .{ V(lo.x, y, hi.z), V(lo.x + w, y, hi.z), V(lo.x + w, y, lo.z), V(lo.x, y, lo.z) },
                1 => .{ V(lo.x, y, hi.z), V(hi.x, y, hi.z), V(hi.x, y, hi.z - w), V(lo.x, y, hi.z - w) },
                else => .{ V(lo.x, y, lo.z + w), V(hi.x, y, lo.z + w), V(hi.x, y, lo.z), V(lo.x, y, lo.z) },
            };
            b.quad(q, .up, border, 0.5);
        }
        // drains: on plain lane floor, away from walls, now and then
        if (ch == '.' and hash(col * 5, row * 11) < 0.06) {
            const c = lo.add(.{ .x = 1.0, .z = 1.0 });
            b.box(V(c.x - 0.35, 0, c.z - 0.12), V(c.x + 0.35, 0.008, c.z + 0.12), steel, null, 0, .{ .bottom = false });
            var x: f32 = -0.3;
            while (x < 0.3) : (x += 0.06) {
                b.box(V(c.x + x, 0.0081, c.z - 0.09), V(c.x + x + 0.025, 0.0085, c.z + 0.09), slot, null, 0, .{ .bottom = false, .sides = false });
            }
        }
    };
}

/// Each site's centrepiece: an inlaid ring of the site's colour with
/// tick marks, flush with the floor, at the middle of the site's cells.
fn buildSiteInlays(b: *Builder) void {
    for ([_]u8{ 'A', 'B' }) |site| {
        var sum = V(0, 0, 0);
        var n: f32 = 0;
        for (0..mapmod.H) |ru| for (0..mapmod.W) |cu| {
            if (charAt(@intCast(cu), @intCast(ru)) != site) continue;
            sum = sum.add(mapmod.cellMin(@intCast(cu), @intCast(ru)).add(.{ .x = 1, .z = 1 }));
            n += 1;
        };
        if (n == 0) continue;
        const c = sum.scale(1 / n);
        const accent = if (site == 'A') ACCENT_A else ACCENT_B;
        const paint: Surface = .{ .color = .{ accent[0] * 0.6, accent[1] * 0.6, accent[2] * 0.6 }, .material = .painted, .roughness = 0.5 };
        const steel: Surface = .{ .color = hex(0x2A2C30), .material = .painted, .roughness = 0.3, .metal = 0.85 };
        const segs = 64;
        for (0..segs) |i| {
            const a0 = @as(f32, @floatFromInt(i)) / segs * std.math.tau;
            const a1 = @as(f32, @floatFromInt(i + 1)) / segs * std.math.tau;
            const ring = struct {
                fn q(bb: *Builder, cc: Vec3, r0: f32, r1: f32, t0: f32, t1: f32, y: f32, sf: Surface) void {
                    bb.quad(.{ V(cc.x + @cos(t0) * r0, y, cc.z + @sin(t0) * r0), V(cc.x + @cos(t0) * r1, y, cc.z + @sin(t0) * r1), V(cc.x + @cos(t1) * r1, y, cc.z + @sin(t1) * r1), V(cc.x + @cos(t1) * r0, y, cc.z + @sin(t1) * r0) }, .up, sf, 0);
                }
            }.q;
            ring(b, c, 2.7, 2.78, a1, a0, 0.004, steel);
            ring(b, c, 2.5, 2.66, a1, a0, 0.004, paint);
            if (i % 8 == 0) ring(b, c, 2.1, 2.45, a0 + 0.02, a0 - 0.02, 0.004, paint);
        }
    }
}

/// Lane signs: flush graphite plates on wall faces at lane corners, with
/// a lit chevron pointing along the wall towards the nearer site.
fn buildSignage(b: *Builder) void {
    const plate: Surface = .{ .color = hex(0x1C1E22), .material = .painted, .roughness = 0.35, .metal = 0.6 };
    const dirs = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
    for (0..mapmod.H) |ru| for (0..mapmod.W) |cu| {
        const col: i32 = @intCast(cu);
        const row: i32 = @intCast(ru);
        if (!isWall(col, row)) continue;
        for (dirs) |d| {
            const nc = col + d[0];
            const nr = row + d[1];
            if (isWall(nc, nr)) continue;
            const ch = charAt(nc, nr);
            if (ch != '.') continue;
            if (hash(col * 17 + d[0], row * 29 + d[1]) > 0.09) continue;
            const n = V(@floatFromInt(d[0]), 0, @floatFromInt(d[1]));
            const tan = V(-n.z, 0, n.x);
            const center = mapmod.cellMin(col, row).add(.{ .x = mapmod.CELL * 0.5, .z = mapmod.CELL * 0.5 });
            const face = center.add(n.scale(mapmod.CELL * 0.5));
            // nearer site by x: A lies west (x < 0), B east
            const to_a = face.x < 0;
            const accent = if (to_a) ACCENT_A else ACCENT_B;
            const dir_x: f32 = if (to_a) -1 else 1;
            var sgn: f32 = dir_x * tan.x;
            if (sgn == 0) sgn = 1;
            b.xf = m.Mat4.basis(tan, .up, n, face.add(.{ .y = 1.9 }));
            b.box(V(-0.45, -0.22, 0), V(0.45, 0.22, 0.02), plate, null, 0, .{ .bottom = false });
            // chevron: two slanted bars
            const glow: Surface = .{ .color = accent, .material = .emissive };
            const k = sgn;
            // tan x up points into the wall, so a quad faces out only when
            // its corners turn clockwise in (tan, up): mirroring by k flips
            // that, so the order follows k
            const bars = [2][4]Vec3{
                .{ V(k * 0.02, -0.12, 0.021), V(k * 0.1, 0.0, 0.021), V(k * 0.06, 0.0, 0.021), V(k * -0.02, -0.12, 0.021) },
                .{ V(k * 0.06, 0.0, 0.021), V(k * 0.1, 0.0, 0.021), V(k * 0.02, 0.12, 0.021), V(k * -0.02, 0.12, 0.021) },
            };
            for (bars) |q| {
                if (k > 0) b.quad(.{ q[3], q[2], q[1], q[0] }, .{ .z = 1 }, glow, 0) else b.quad(q, .{ .z = 1 }, glow, 0);
            }
            // a site letter band: a short bar in the accent beside it
            b.box(V(-k * 0.34, -0.03, 0.02), V(-k * 0.14, 0.03, 0.024), glow, null, 0, .{ .bottom = false });
            b.xf = m.Mat4.identity;
        }
    };
}

/// 5x7 stencil glyphs for the spawn walls, top row first, bit 4 = left
const Glyph = [7]u5;
fn glyph(ch: u8) Glyph {
    return switch (ch) {
        'A' => .{ 0b01110, 0b10001, 0b10001, 0b11111, 0b10001, 0b10001, 0b10001 },
        'T' => .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 },
        'K' => .{ 0b10001, 0b10010, 0b10100, 0b11000, 0b10100, 0b10010, 0b10001 },
        'D' => .{ 0b11110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b11110 },
        'E' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 },
        'F' => .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b10000 },
        '0' => .{ 0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110 },
        '1' => .{ 0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110 },
        '2' => .{ 0b01110, 0b10001, 0b00001, 0b00010, 0b00100, 0b01000, 0b11111 },
        else => @splat(0),
    };
}

/// Stencil text in the current wall frame (x along the wall, y up, z out),
/// centred on x = 0, bottom at y0; px is one glyph cell.
fn stencil(b: *Builder, text: []const u8, y0: f32, px: f32, z: f32, s: Surface) void {
    const adv: f32 = 6 * px;
    const width = adv * @as(f32, @floatFromInt(text.len)) - px;
    for (text, 0..) |ch, i| {
        const g = glyph(ch);
        // right-handed wall frame: +x is the viewer's right
        const gx = -width * 0.5 + adv * @as(f32, @floatFromInt(i));
        for (g, 0..) |bits, r| {
            const y = y0 + px * @as(f32, @floatFromInt(6 - r));
            var c: u3 = 0;
            while (c < 5) {
                if ((bits >> (4 - c)) & 1 == 0) {
                    c += 1;
                    continue;
                }
                var e = c;
                while (e < 5 and (bits >> (4 - e)) & 1 == 1) e += 1;
                const x_lo = gx + px * @as(f32, @floatFromInt(c));
                const x_hi = gx + px * @as(f32, @floatFromInt(e));
                b.box(V(x_lo, y, z), V(x_hi, y + px, z + 0.004), s, null, 0, .{ .bottom = false });
                if (e >= 5) break;
                c = @intCast(e);
            }
        }
    }
}

/// Each spawn's back wall: a broad painted team band carrying a stencilled
/// call sign, so a player knows at a glance which side they are on.
fn buildSpawnMarks(b: *Builder) void {
    const Mark = struct { z: f32, n: f32, text: []const u8, band: [3]f32 };
    const marks = [_]Mark{
        // attackers: back wall south of row 34, faces -z
        .{ .z = 34, .n = -1, .text = "ATK 01", .band = hex(0x8A3A26) },
        // defenders: back wall north of row 1, faces +z
        .{ .z = -34, .n = 1, .text = "DEF 02", .band = hex(0x23506A) },
    };
    const paint: Surface = .{ .color = hex(0xE6E2DA), .material = .painted, .roughness = 0.75 };
    const dark: Surface = .{ .color = hex(0x1B1C1F), .material = .painted, .roughness = 0.6 };
    for (marks) |mk| {
        const n = V(0, 0, mk.n);
        // right-handed (tan x up = n), so boxes face out of the wall
        const tan = V(n.z, 0, -n.x);
        b.xf = m.Mat4.basis(tan, .up, n, V(0, 0, mk.z));
        const band: Surface = .{ .color = mk.band, .material = .painted, .roughness = 0.8 };
        // a sign box on the wall: the band, with dark frame rails above and below
        b.box(V(-7, 3.5, 0), V(7, 4.7, 0.1), band, null, 0.5, .{ .bottom = false });
        b.box(V(-7.02, 4.7, 0), V(7.02, 4.78, 0.11), dark, null, 0, .{ .bottom = false });
        b.box(V(-7.02, 3.42, 0), V(7.02, 3.5, 0.11), dark, null, 0, .{ .bottom = false });
        // hazard ends: slanted stripes in paint
        for ([_]f32{ -1, 1 }) |side| {
            var k: f32 = 0;
            while (k < 4) : (k += 1) {
                const x0 = side * (6.9 - k * 0.42);
                const q = [4]Vec3{ V(x0, 3.5, 0.102), V(x0 - side * 0.2, 3.5, 0.102), V(x0 - side * 0.2 + 0.38, 4.7, 0.102), V(x0 + 0.38, 4.7, 0.102) };
                // counter-clockwise in (x, y) faces +z
                var area: f32 = 0;
                for (0..4) |e| area += q[e].x * q[(e + 1) % 4].y - q[(e + 1) % 4].x * q[e].y;
                if (area > 0) b.quad(q, .{ .z = 1 }, paint, 0) else b.quad(.{ q[3], q[2], q[1], q[0] }, .{ .z = 1 }, paint, 0);
            }
        }
        stencil(b, mk.text, 3.68, 0.12, 0.1, paint);
        b.xf = m.Mat4.identity;
    }
}

fn isOuter(col: i32, row: i32) bool {
    if (!isWall(col, row)) return false;
    const dirs = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
    for (dirs) |d| {
        var c = col;
        var r = row;
        while (c >= 0 and r >= 0 and c < mapmod.W and r < mapmod.H) : ({
            c += d[0];
            r += d[1];
        }) {
            if (!isWall(c, r)) break;
        } else return true;
    }
    return false;
}

/// Facade height of an edge cell (0 for any other): stepped in blocks of
/// 4 cells so the roofline reads as separate buildings.
fn facadeHeight(col: i32, row: i32) f32 {
    if (!isOuter(col, row)) return 0;
    const t = hash(@divFloor(col, 4) + 101, @divFloor(row, 4) + 57);
    return 9.0 + @floor(t * 4) * 2.8;
}

fn buildFacades(b: *Builder) void {
    const conc: Surface = .{ .color = hex(0x8A8883), .material = .cast, .roughness = 0.8 };
    const roof: Surface = .{ .color = hex(0x3A3C40), .material = .painted, .roughness = 0.7, .metal = 0.2 };
    const glass: Surface = .{ .color = hex(0x1A2129), .material = .painted, .roughness = 0.08, .metal = 0.75 };
    const mullion: Surface = .{ .color = hex(0x26282C), .material = .painted, .roughness = 0.35, .metal = 0.8 };
    const ledge: Surface = .{ .color = hex(0x2A2C30), .material = .painted, .roughness = 0.35, .metal = 0.75 };
    const dirs = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
    for (0..mapmod.H) |ru| for (0..mapmod.W) |cu| {
        const col: i32 = @intCast(cu);
        const row: i32 = @intCast(ru);
        const h = facadeHeight(col, row);
        if (h == 0) continue;
        const lo = mapmod.cellMin(col, row);
        const hi = lo.add(.{ .x = mapmod.CELL, .z = mapmod.CELL });
        b.quad(.{ V(lo.x, h, hi.z), V(hi.x, h, hi.z), V(hi.x, h, lo.z), V(lo.x, h, lo.z) }, .up, roof, 0);
        const center = lo.add(.{ .x = mapmod.CELL * 0.5, .z = mapmod.CELL * 0.5 });
        // rooftop silhouettes: condensers, plant rooms, masts
        {
            const r = hash(col * 13 + 3, row * 7 + 1);
            const unit: Surface = .{ .color = hex(0x6E7176), .material = .painted, .roughness = 0.6, .metal = 0.3 };
            const grille: Surface = .{ .color = hex(0x2A2C30), .material = .metal_ribbed, .roughness = 0.5, .metal = 0.5 };
            if (r < 0.1) {
                b.roundBox(center.add(.{ .y = h + 0.55 }), V(0.6, 0.55, 0.42), 0.04, unit, 1);
                b.box(center.add(V(-0.45, h + 1.1, -0.3)), center.add(V(0.45, h + 1.13, 0.3)), grille, null, 0, .{ .bottom = false });
            } else if (r < 0.15) {
                b.box(center.add(V(-0.9, h, -0.9)), center.add(V(0.9, h + 2.4, 0.9)), conc, roof, 0, .{ .bottom = false });
                b.box(center.add(V(-0.96, h + 2.4, -0.96)), center.add(V(0.96, h + 2.52, 0.96)), ledge, null, 0, .{ .bottom = false });
            } else if (r < 0.17) {
                b.cylinder(center.add(.{ .y = h }), 0.06, 6.5, ledge, 8);
                b.box(center.add(V(-0.03, h + 6.5, -0.03)), center.add(V(0.03, h + 6.62, 0.03)), .{ .color = .{ 1.0, 0.25, 0.2 }, .material = .emissive }, null, 0, .{ .bottom = false });
            }
        }
        for (dirs) |d| {
            const nc = col + d[0];
            const nr = row + d[1];
            if (nc < 0 or nr < 0 or nc >= mapmod.W or nr >= mapmod.H) continue;
            const y0 = @max(mapmod.WALL_H, facadeHeight(nc, nr));
            if (y0 >= h) continue;
            const n = V(@floatFromInt(d[0]), 0, @floatFromInt(d[1]));
            const tangent = V(-n.z, 0, n.x);
            b.xf = m.Mat4.basis(tangent, .up, n, center.add(n.scale(mapmod.CELL * 0.5)));
            b.quad(.{ V(1, y0, 0), V(-1, y0, 0), V(-1, h, 0), V(1, h, 0) }, V(0, 0, 1), conc, 2);
            // ribbon windows, one per storey, with a mullion per cell
            const lit_row = hash(col * 5 + d[0], row * 3 + d[1]);
            var fl: f32 = 6.0;
            var k: i32 = 0;
            while (fl + 1.5 < h - 0.5) : ({
                fl += 2.8;
                k += 1;
            }) {
                if (fl < y0 + 0.2) continue;
                const lit = hash(col + k * 17, row - k * 11) < 0.04 + lit_row * 0.06;
                const pane: Surface = if (lit) .{ .color = .{ 0.13, 0.115, 0.09 }, .material = .emissive } else glass;
                b.quad(.{ V(1, fl, 0.012), V(-1, fl, 0.012), V(-1, fl + 1.35, 0.012), V(1, fl + 1.35, 0.012) }, V(0, 0, 1), pane, 0);
                // sill and head: thin dark lines framing the ribbon
                b.box(V(-1, fl - 0.06, 0), V(1, fl, 0.05), mullion, null, 0, .{ .bottom = false });
                b.box(V(0.94, fl - 0.04, 0), V(1.0, fl + 1.39, 0.06), mullion, null, 0, .{ .bottom = false });
            }
            // a thin overhanging roof edge
            b.box(V(-1, h - 0.22, 0), V(1, h + 0.06, 0.16), ledge, null, 0, .{});
            b.xf = m.Mat4.identity;
        }
    };
}

/// Site entrances: a concrete beam across each narrow opening onto a site,
/// flush with the wall tops, with the site's light along its underside.
fn buildGates(b: *Builder) void {
    const beam: Surface = .{ .color = hex(0x8F8D88), .material = .cast, .roughness = 0.78 };
    const dark: Surface = .{ .color = hex(0x1E2023), .material = .painted, .roughness = 0.4, .metal = 0.6 };
    const H = mapmod.H;
    const W = mapmod.W;
    // runs along a row (beam spans x) and along a column (beam spans z)
    for (0..2) |axis| {
        const outer_n: usize = if (axis == 0) H else W;
        const inner_n: usize = if (axis == 0) W else H;
        for (0..outer_n) |oi| {
            var i: usize = 0;
            while (i < inner_n) {
                const at = struct {
                    fn f(ax: usize, o: i32, in_: i32) u8 {
                        return if (ax == 0) charAt(in_, o) else charAt(o, in_);
                    }
                }.f;
                const o: i32 = @intCast(oi);
                if (at(axis, o, @intCast(i)) == '#') {
                    i += 1;
                    continue;
                }
                const start = i;
                while (i < inner_n and at(axis, o, @intCast(i)) != '#') i += 1;
                const len = i - start;
                // bounded by walls at both ends, narrow, and a site on
                // exactly one side
                if (start == 0 or i >= inner_n or len > 6) continue;
                var site_a: u8 = 0;
                var site_b: u8 = 0;
                var here_site = false;
                for (start..i) |k| {
                    const kk: i32 = @intCast(k);
                    const c0 = at(axis, o, kk);
                    if (c0 == 'A' or c0 == 'B') here_site = true;
                    const cm = at(axis, o - 1, kk);
                    const cp = at(axis, o + 1, kk);
                    if (cm == 'A' or cm == 'B') site_a = cm;
                    if (cp == 'A' or cp == 'B') site_b = cp;
                }
                if (here_site or (site_a == 0) == (site_b == 0)) continue;
                const site = if (site_a != 0) site_a else site_b;
                const accent = if (site == 'A') ACCENT_A else ACCENT_B;
                // world extent of the beam
                const s0: f32 = @floatFromInt(start);
                const s1: f32 = @floatFromInt(i);
                const ofs: f32 = @floatFromInt(oi);
                const lo_in = s0 * mapmod.CELL - @as(f32, @floatFromInt(inner_n)) * mapmod.CELL * 0.5;
                const hi_in = s1 * mapmod.CELL - @as(f32, @floatFromInt(inner_n)) * mapmod.CELL * 0.5;
                // beam on the site side of the cell row
                const side: f32 = if (site_a != 0) 0 else 1;
                const mid_o = (ofs + side) * mapmod.CELL - @as(f32, @floatFromInt(outer_n)) * mapmod.CELL * 0.5;
                const y0: f32 = 4.35;
                const y1: f32 = mapmod.WALL_H;
                const d0: f32 = 0.3;
                if (axis == 0) {
                    b.box(V(lo_in, y0, mid_o - d0), V(hi_in, y1, mid_o + d0), beam, null, 0.5, .{});
                    b.box(V(lo_in, y0 - 0.03, mid_o - 0.05), V(hi_in, y0, mid_o + 0.05), .{ .color = accent, .material = .emissive }, null, 0, .{ .top = false });
                    b.box(V(lo_in, y1 - 0.08, mid_o - d0 - 0.04), V(hi_in, y1 + 0.02, mid_o + d0 + 0.04), dark, null, 0, .{});
                } else {
                    b.box(V(mid_o - d0, y0, lo_in), V(mid_o + d0, y1, hi_in), beam, null, 0.5, .{});
                    b.box(V(mid_o - 0.05, y0 - 0.03, lo_in), V(mid_o + 0.05, y0, hi_in), .{ .color = accent, .material = .emissive }, null, 0, .{ .top = false });
                    b.box(V(mid_o - d0 - 0.04, y1 - 0.08, lo_in), V(mid_o + d0 + 0.04, y1 + 0.02, hi_in), dark, null, 0, .{});
                }
            }
        }
    }
}

/// Low cover: a precast barrier block. Chamfered body with a recessed
/// waist band, two lifting pockets on the long sides, steel corner guards
/// and a painted stripe in the side's accent on the face towards mid.
fn buildCrate(b: *Builder, lo: Vec3, hi: Vec3, t: f32) void {
    const concrete: Surface = .{ .color = mixc(hex(0x8E8B85), hex(0x9A9790), t), .material = .cast, .roughness = 0.75 };
    const band: Surface = .{ .color = mixc(hex(0x6F6D69), hex(0x77746F), t), .material = .cast, .roughness = 0.8 };
    const plinth: Surface = .{ .color = hex(0x1E2023), .material = .painted, .roughness = 0.5, .metal = 0.4 };
    const steel: Surface = .{ .color = hex(0x5A5E64), .material = .painted, .roughness = 0.35, .metal = 0.85 };
    const dark: Surface = .{ .color = hex(0x141518), .material = .painted, .roughness = 0.7 };
    const c = lo.add(hi).scale(0.5);
    const h = hi.sub(lo).scale(0.5);
    const top = hi.y;
    b.box(V(lo.x + 0.04, 0, lo.z + 0.04), V(hi.x - 0.04, 0.07, hi.z - 0.04), plinth, null, 0, .{ .bottom = false });
    // lower and upper courses, the waist band set back between them
    const yb0: f32 = 0.07;
    const ym0 = top * 0.46;
    const ym1 = top * 0.56;
    b.roundBox(V(c.x, (yb0 + ym0) * 0.5, c.z), V(h.x, (ym0 - yb0) * 0.5, h.z), 0.05, concrete, 1);
    b.roundBox(V(c.x, (ym0 + ym1) * 0.5, c.z), V(h.x - 0.035, (ym1 - ym0) * 0.5 + 0.01, h.z - 0.035), 0.02, band, 1);
    b.roundBox(V(c.x, (ym1 + top) * 0.5, c.z), V(h.x, (top - ym1) * 0.5, h.z), 0.06, concrete, 1);
    // lifting pockets: dark recesses on the two long faces
    const along_x = h.x >= h.z;
    for ([_]f32{ -1, 1 }) |sd| for ([_]f32{ -0.5, 0.5 }) |u| {
        if (along_x) {
            const x = c.x + u * h.x;
            const z = c.z + sd * (h.z + 0.002);
            b.box(V(x - 0.09, top * 0.2, z - 0.004), V(x + 0.09, top * 0.3, z + 0.004), dark, null, 0, .{});
        } else {
            const z = c.z + u * h.z;
            const x = c.x + sd * (h.x + 0.002);
            b.box(V(x - 0.004, top * 0.2, z - 0.09), V(x + 0.004, top * 0.3, z + 0.09), dark, null, 0, .{});
        }
    };
    // steel corner guards (thin L angles up the vertical edges)
    for ([_]f32{ lo.x, hi.x }) |x| for ([_]f32{ lo.z, hi.z }) |z| {
        const sx: f32 = if (x < c.x) 1 else -1;
        const sz: f32 = if (z < c.z) 1 else -1;
        b.box(V(@min(x - sx * 0.008, x + sx * 0.06), 0.1, @min(z - sz * 0.008, z + sz * 0.008)), V(@max(x - sx * 0.008, x + sx * 0.06), top - 0.06, @max(z - sz * 0.008, z + sz * 0.008)), steel, null, 0, .{});
        b.box(V(@min(x - sx * 0.008, x + sx * 0.008), 0.1, @min(z - sz * 0.008, z + sz * 0.06)), V(@max(x - sx * 0.008, x + sx * 0.008), top - 0.06, @max(z - sz * 0.008, z + sz * 0.06)), steel, null, 0, .{});
    };
    // accent stripe across the upper course, on the face towards x = 0
    const accent = if (c.x < 0) ACCENT_A else ACCENT_B;
    const paint: Surface = .{ .color = .{ accent[0] * 0.75, accent[1] * 0.75, accent[2] * 0.75 }, .material = .painted, .roughness = 0.55 };
    const fx = if (c.x < 0) hi.x + 0.003 else lo.x - 0.003;
    b.box(V(fx - 0.002, top * 0.7, c.z - h.z * 0.7), V(fx + 0.002, top * 0.76, c.z + h.z * 0.7), paint, null, 0, .{});
}

/// Tall cover: a graphite equipment case. A pale bevelled frame holds
/// inset panels with vent louvres; rubber bumpers on the corners, a strip
/// of status lights, and a band of the side's accent near the top.
fn buildContainer(b: *Builder, lo: Vec3, hi: Vec3, t: f32) void {
    const body: Surface = .{ .color = mixc(hex(0x60656C), hex(0x6A6F76), t), .material = .painted, .roughness = 0.55, .metal = 0.15 };
    const inset: Surface = .{ .color = hex(0x44484E), .material = .metal_ribbed, .roughness = 0.5, .metal = 0.2 };
    const frame: Surface = .{ .color = hex(0x9A9DA1), .material = .painted, .roughness = 0.4, .metal = 0.6 };
    const rubber: Surface = .{ .color = hex(0x18191B), .material = .rubber, .roughness = 0.85 };
    const louvre: Surface = .{ .color = hex(0x1A1C1F), .material = .painted, .roughness = 0.5, .metal = 0.5 };
    const c = lo.add(hi).scale(0.5);
    const h = hi.sub(lo).scale(0.5);
    const i: f32 = 0.04;
    // plinth and body
    b.box(V(lo.x + 0.02, 0, lo.z + 0.02), V(hi.x - 0.02, 0.1, hi.z - 0.02), rubber, null, 0, .{ .bottom = false });
    b.roundBox(V(c.x, (0.1 + hi.y) * 0.5, c.z), V(h.x - i, (hi.y - 0.1) * 0.5, h.z - i), 0.035, body, 1);
    // frame: top rim and mid rail on all sides
    for ([_]f32{ hi.y - 0.06, 1.05, 0.16 }) |y| {
        b.roundBox(V(c.x, y, c.z), V(h.x - i + 0.012, 0.035, h.z - i + 0.012), 0.012, frame, 1);
    }
    // inset panels with louvres on each face
    const faces = [_][2]f32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };
    for (faces) |f| {
        const n = V(f[0], 0, f[1]);
        const tan = V(-f[1], 0, f[0]);
        const half_w = (if (f[0] != 0) h.z else h.x) - i - 0.09;
        const depth = (if (f[0] != 0) h.x else h.z) - i;
        const face_c = c.add(n.scale(depth));
        b.xf = m.Mat4.basis(tan, .up, n, V(face_c.x, 0, face_c.z));
        // lower panel: louvres
        b.box(V(-half_w, 0.26, -0.01), V(half_w, 0.95, 0.004), inset, null, 0, .{ .bottom = false });
        var y: f32 = 0.34;
        while (y < 0.9) : (y += 0.075) {
            b.box(V(-half_w + 0.06, y, 0.004), V(half_w - 0.06, y + 0.03, 0.016), louvre, null, 0, .{});
        }
        // upper panel: plain, with a status-light strip
        b.box(V(-half_w, 1.15, -0.01), V(half_w, hi.y - 0.2, 0.004), inset, null, 0, .{ .bottom = false });
        b.box(V(-half_w + 0.05, hi.y - 0.33, 0.004), V(-half_w + 0.3, hi.y - 0.3, 0.012), .{ .color = .{ 0.55, 1.0, 0.6 }, .material = .emissive }, null, 0, .{});
        b.xf = m.Mat4.identity;
    }
    // corner bumpers
    const f: f32 = 0.075;
    for ([_]f32{ lo.x + f, hi.x - f }) |x| for ([_]f32{ lo.z + f, hi.z - f }) |z| {
        b.roundBox(V(x, 0.55, z), V(f, 0.45, f), 0.03, rubber, 1);
        b.roundBox(V(x, hi.y - 0.45, z), V(f, 0.4, f), 0.03, rubber, 1);
    };
    // accent band
    const accent = if (c.x < 0) ACCENT_A else ACCENT_B;
    const y = hi.y - 0.14;
    b.box(V(lo.x + i - 0.006, y, lo.z + i - 0.006), V(hi.x - i + 0.006, y + 0.04, hi.z - i + 0.006), .{ .color = accent, .material = .emissive }, null, 0, .{ .bottom = false, .top = false });
}

// ---------------------------------------------------------------------------
// baked ambient occlusion

fn bakeAo(b: *Builder, map: *const mapmod.Map) void {
    const RAYS = 20;
    const MAX_D: f32 = 2.2;
    // fixed cosine-weighted hemisphere samples around +Z
    var samples: [RAYS]Vec3 = undefined;
    for (0..RAYS) |i| {
        const u = (@as(f32, @floatFromInt(i)) + 0.5) / RAYS;
        const phi = @as(f32, @floatFromInt(i)) * 2.39996; // golden angle
        const r = @sqrt(u);
        samples[i] = .{ .x = r * @cos(phi), .y = r * @sin(phi), .z = @sqrt(1 - u) };
    }
    const boxes = map.slice();
    var near: [64]m.Aabb = undefined;
    for (b.verts[0..b.nv]) |*v| {
        if (v.mat[0] == @intFromEnum(mesh.Material.emissive)) continue;
        const p = Vec3{ .x = v.pos[0], .y = v.pos[1], .z = v.pos[2] };
        const n = Vec3{ .x = v.nrm[0], .y = v.nrm[1], .z = v.nrm[2] };
        // only the playable area gets AO
        if (@abs(p.x) > 41 or @abs(p.z) > 37) continue;
        const o = p.add(n.scale(0.03));
        var nn: usize = 0;
        for (boxes) |bx| {
            const a = bx.aabb;
            const dx = @max(a.min.x - o.x, 0, o.x - a.max.x);
            const dy = @max(a.min.y - o.y, 0, o.y - a.max.y);
            const dz = @max(a.min.z - o.z, 0, o.z - a.max.z);
            if (dx * dx + dy * dy + dz * dz > MAX_D * MAX_D) continue;
            // skip the box we are sitting on/in
            if (o.x > a.min.x and o.x < a.max.x and o.y > a.min.y and o.y < a.max.y and o.z > a.min.z and o.z < a.max.z) continue;
            if (nn < near.len) {
                near[nn] = a;
                nn += 1;
            }
        }
        const t = if (@abs(n.y) < 0.9) n.cross(.up).norm() else n.cross(.{ .x = 1 }).norm();
        const bt = n.cross(t);
        var occ: f32 = 0;
        for (samples) |s| {
            const d = t.scale(s.x).add(bt.scale(s.y)).add(n.scale(s.z));
            var hit_t: f32 = MAX_D;
            if (d.y < -1e-3) hit_t = @min(hit_t, o.y / -d.y);
            for (near[0..nn]) |a| {
                if (a.raycast(o, d, hit_t)) |h| hit_t = @min(hit_t, h.t);
            }
            if (hit_t < MAX_D) occ += 1 - hit_t / MAX_D;
        }
        // gentle: a corner where wall meets floor loses half its rays at
        // once, and the shader occludes the ambient again, so a strong bake
        // turned every wall base near black
        const ao = 1 - occ / RAYS;
        v.mat[3] = @intFromFloat(@round(m.clamp(ao, 0.35, 1) * 255));
    }
}
