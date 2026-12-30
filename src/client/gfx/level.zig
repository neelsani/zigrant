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
        else => .{ .color = mixc(hex(0x6C6A66), hex(0x75736E), v), .material = .slab, .roughness = 0.7 },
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
                const cap: Surface = .{ .color = hex(0x2A2C30), .material = .painted, .roughness = 0.35, .metal = 0.75 };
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

/// Low cover: a precast concrete block, chamfered, on a dark plinth.
fn buildCrate(b: *Builder, lo: Vec3, hi: Vec3, t: f32) void {
    const concrete: Surface = .{ .color = mixc(hex(0x85837E), hex(0x918F89), t), .material = .cast, .roughness = 0.75 };
    const plinth: Surface = .{ .color = hex(0x1E2023), .material = .painted, .roughness = 0.5, .metal = 0.4 };
    const c = lo.add(hi).scale(0.5);
    const h = hi.sub(lo).scale(0.5);
    b.box(V(lo.x + 0.03, 0, lo.z + 0.03), V(hi.x - 0.03, 0.08, hi.z - 0.03), plinth, null, 0, .{ .bottom = false });
    b.roundBox(V(c.x, (hi.y + 0.08) * 0.5, c.z), V(h.x, (hi.y - 0.08) * 0.5, h.z), 0.06, concrete, 1);
}

/// Tall cover: a graphite pillar of ribbed metal panels with a band of
/// the side's accent light near the top.
fn buildContainer(b: *Builder, lo: Vec3, hi: Vec3, t: f32) void {
    _ = t;
    const panel: Surface = .{ .color = hex(0x34373C), .material = .metal_ribbed, .roughness = 0.4, .metal = 0.7 };
    const edge: Surface = .{ .color = hex(0x1C1E21), .material = .painted, .roughness = 0.3, .metal = 0.8 };
    const c = lo.add(hi).scale(0.5);
    const h = hi.sub(lo).scale(0.5);
    const i: f32 = 0.05;
    b.box(lo.add(V(i, 0, i)), hi.sub(V(i, 0.0, i)), panel, edge, 0.5, .{ .bottom = false });
    // chamfered corner posts
    const f: f32 = 0.09;
    for ([_]f32{ lo.x + f, hi.x - f }) |x| for ([_]f32{ lo.z + f, hi.z - f }) |z| {
        b.roundBox(V(x, h.y, z), V(f, h.y, f), 0.03, edge, 1);
    };
    // accent band
    const accent = if (c.x < 0) ACCENT_A else ACCENT_B;
    const y = hi.y - 0.42;
    b.box(V(lo.x + i - 0.006, y, lo.z + i - 0.006), V(hi.x - i + 0.006, y + 0.05, hi.z - i + 0.006), .{ .color = accent, .material = .emissive }, null, 0, .{ .bottom = false, .top = false });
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
        const ao = 1 - occ / RAYS * 1.35;
        v.mat[3] = @intFromFloat(@round(m.clamp(ao, 0.18, 1) * 255));
    }
}
