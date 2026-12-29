//! Builds the static level mesh from the gameplay map: floors, walls with
//! trim, crates, containers, wall fixtures, a distant skyline, and baked
//! per-vertex ambient occlusion.
//!
//! Art direction ("Sunreach outpost"): sun-bleached plaster, terracotta and
//! slate tiles, timber crates and teal/rust containers, with warm amber (A)
//! and cool cyan (B) light accents for readability.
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
    const v = hash(col, row) * 0.08;
    return switch (ch) {
        'A' => .{ .color = mixc(hex(0xB06A45), hex(0xC98A60), v * 6), .material = .stone_tile, .roughness = 0.6 },
        'B' => .{ .color = mixc(hex(0x6F7D88), hex(0x8796A0), v * 6), .material = .stone_tile, .roughness = 0.55 },
        'a' => .{ .color = hex(0xA39380), .material = .concrete, .roughness = 0.9 },
        'd' => .{ .color = hex(0x8F9594), .material = .concrete, .roughness = 0.9 },
        else => .{ .color = mixc(hex(0xB59F7C), hex(0xC4B08E), v * 6), .material = .stone_tile, .roughness = 0.7 },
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
                const plaster: Surface = .{
                    .color = if (t < 0.5) mixc(hex(0xD4BE98), hex(0xC9A57A), t * 2) else mixc(hex(0xC9A57A), hex(0xDCCCB0), (t - 0.5) * 2),
                    .material = .plaster,
                    .roughness = 0.9,
                };
                b.box(lo, hi, plaster, null, 0.5, .{ .bottom = false, .top = false });
                // skirting
                const sk: Surface = .{ .color = hex(0x7E705E), .material = .concrete, .roughness = 0.85 };
                const e: f32 = 0.04;
                b.box(V(lo.x - e, 0, lo.z - e), V(hi.x + e, 0.34, hi.z + e), sk, null, 0.5, .{ .bottom = false });
                // mid band trim (accent by side of the map)
                const band: Surface = .{ .color = if (ctr.x < 0) hex(0xA9583A) else hex(0x3F7480), .material = .painted, .roughness = 0.6 };
                b.box(V(lo.x - 0.015, 2.85, lo.z - 0.015), V(hi.x + 0.015, 3.0, hi.z + 0.015), band, null, 0.5, .{ .bottom = false });
                // coping
                const cap: Surface = .{ .color = hex(0xBCAA8C), .material = .concrete, .roughness = 0.8 };
                b.box(V(lo.x - 0.08, mapmod.WALL_H - 0.18, lo.z - 0.08), V(hi.x + 0.08, mapmod.WALL_H, hi.z + 0.08), cap, null, 0.5, .{});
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
                if (hsel < 0.16) {
                    // wall lamp with emissive panel
                    const accent = if (nch == 'A') ACCENT_A else if (nch == 'B') ACCENT_B else [3]f32{ 1.0, 0.86, 0.62 };
                    const p = face.add(.{ .y = 3.55 });
                    const housing: Surface = .{ .color = hex(0x2C2F33), .material = .painted, .roughness = 0.4, .metal = 0.6 };
                    b.xf = m.Mat4.basis(tangent, .up, n, p);
                    b.roundBox(V(0, 0, 0.06), V(0.28, 0.1, 0.06), 0.02, housing, 1);
                    b.box(V(-0.24, -0.075, 0.115), V(0.24, 0.075, 0.13), .{ .color = accent, .material = .emissive }, null, 0, .{ .bottom = false, .top = false });
                    b.xf = m.Mat4.identity;
                    if (nlamps < lamps_buf.len) {
                        lamps_buf[nlamps] = .{ .pos = p.add(n.scale(0.4)), .color = accent };
                        nlamps += 1;
                    }
                } else if (hsel < 0.26) {
                    // drain pipe
                    const metal: Surface = .{ .color = hex(0x6B6F72), .material = .painted, .roughness = 0.45, .metal = 0.7 };
                    const p = face.add(n.scale(0.1)).add(tangent.scale(0.6));
                    b.cylinder(p, 0.06, mapmod.WALL_H - 0.1, metal, 10);
                    for ([_]f32{ 1.2, 2.6, 4.0 }) |y| {
                        b.xf = m.Mat4.basis(tangent, .up, n, p.add(.{ .y = y }));
                        b.box(V(-0.09, -0.02, -0.1), V(0.09, 0.02, 0.08), metal, null, 0, .{});
                        b.xf = m.Mat4.identity;
                    }
                } else if (hsel < 0.33) {
                    // AC unit / vent box
                    const p = face.add(.{ .y = 2.1 }).add(tangent.scale(-0.3));
                    const body: Surface = .{ .color = hex(0xC9CBC6), .material = .metal_ribbed, .roughness = 0.5, .metal = 0.4 };
                    b.xf = m.Mat4.basis(tangent, .up, n, p);
                    b.roundBox(V(0, 0, 0.2), V(0.42, 0.3, 0.2), 0.03, body, 1);
                    b.xf = b.xf.mul(m.Mat4.translate(V(0, 0, 0.4))).mul(m.Mat4.rotX(std.math.pi / 2.0));
                    b.cylinder(.zero, 0.22, 0.012, .{ .color = hex(0x2A2B2D), .material = .rubber, .roughness = 0.8 }, 20);
                    b.cylinder(.zero, 0.05, 0.02, .{ .color = hex(0x8E9092), .material = .painted, .roughness = 0.4, .metal = 0.6 }, 10);
                    b.xf = m.Mat4.identity;
                }
            }
        }
    }

    // ---- distant skyline: mesas and buildings beyond the outer wall
    {
        var i: i32 = 0;
        while (i < 56) : (i += 1) {
            const ang = @as(f32, @floatFromInt(i)) / 56.0 * std.math.tau + hash(i, 3) * 0.08;
            const dist = 62 + hash(i, 7) * 30;
            const c = V(@cos(ang) * dist, 0, @sin(ang) * dist * 0.92);
            const w = 5 + hash(i, 11) * 10;
            const d = 5 + hash(i, 13) * 9;
            const h = 7 + hash(i, 17) * 16;
            const sel = hash(i, 19);
            const s: Surface = if (sel < 0.6)
                .{ .color = mixc(hex(0xC9A57E), hex(0xE0CDAE), hash(i, 23)), .material = .plaster, .roughness = 0.9 }
            else
                .{ .color = mixc(hex(0xA86F4C), hex(0xC08A62), hash(i, 29)), .material = .concrete, .roughness = 0.95 };
            b.box(V(c.x - w, 0, c.z - d), V(c.x + w, h, c.z + d), s, null, 0, .{ .bottom = false });
            // roof parapet / tower top
            if (sel < 0.6) {
                b.box(V(c.x - w * 0.4, h, c.z - d * 0.4), V(c.x + w * 0.4, h + 2.5 + hash(i, 31) * 4, c.z + d * 0.4), s, null, 0, .{ .bottom = false });
            }
        }
        // ground apron beyond the map
        const g: Surface = .{ .color = hex(0xB79F7E), .material = .concrete, .roughness = 1 };
        const R: f32 = 160;
        b.quad(.{ V(-R, -0.01, R), V(R, -0.01, R), V(R, -0.01, -R), V(-R, -0.01, -R) }, .up, g, 0);
    }

    bakeAo(&b, map);
    return .{ .mesh = b.upload("level"), .lamps = lamps_buf[0..nlamps] };
}

fn buildCrate(b: *Builder, lo: Vec3, hi: Vec3, t: f32) void {
    const wood: Surface = .{ .color = mixc(hex(0x9C6B3E), hex(0xB4834F), t), .material = .wood, .roughness = 0.75 };
    const frame: Surface = .{ .color = hex(0x5A4129), .material = .wood, .roughness = 0.8 };
    const i: f32 = 0.05;
    b.box(lo.add(V(i, 0, i)), hi.sub(V(i, 0.0, i)), wood, null, 0.5, .{ .bottom = false });
    // edge beams
    const f: f32 = 0.085;
    const xs = [_]f32{ lo.x, hi.x - f };
    const zs = [_]f32{ lo.z, hi.z - f };
    for (xs) |x| for (zs) |z| b.box(V(x, 0, z), V(x + f, hi.y, z + f), frame, null, 0, .{ .bottom = false });
    for ([_]f32{ 0, hi.y - f }) |y| {
        for (zs) |z| b.box(V(lo.x, y, z), V(hi.x, y + f, z + f), frame, null, 0, .{ .bottom = false });
        for (xs) |x| b.box(V(x, y, lo.z), V(x + f, y + f, hi.z), frame, null, 0, .{ .bottom = false });
    }
}

fn buildContainer(b: *Builder, lo: Vec3, hi: Vec3, t: f32) void {
    const paint: Surface = if (t < 0.5)
        .{ .color = hex(0x2F6E77), .material = .metal_ribbed, .roughness = 0.5, .metal = 0.3 }
    else
        .{ .color = hex(0xA9502E), .material = .metal_ribbed, .roughness = 0.55, .metal = 0.3 };
    const steel: Surface = .{ .color = hex(0x34383C), .material = .painted, .roughness = 0.45, .metal = 0.7 };
    const i: f32 = 0.04;
    b.box(lo.add(V(i, 0, i)), hi.sub(V(i, 0.0, i)), paint, .{ .color = paint.color, .material = .painted, .roughness = 0.6, .metal = 0.3 }, 0.5, .{ .bottom = false });
    const f: f32 = 0.12;
    const xs = [_]f32{ lo.x, hi.x - f };
    const zs = [_]f32{ lo.z, hi.z - f };
    for (xs) |x| for (zs) |z| b.box(V(x, 0, z), V(x + f, hi.y, z + f), steel, null, 0, .{ .bottom = false });
    for ([_]f32{ 0, hi.y - f }) |y| {
        for (zs) |z| b.box(V(lo.x, y, z), V(hi.x, y + f, z + f), steel, null, 0, .{ .bottom = false });
        for (xs) |x| b.box(V(x, y, lo.z), V(x + f, y + f, hi.z), steel, null, 0, .{ .bottom = false });
    }
    // stencil stripe
    const stripe: Surface = .{ .color = hex(0xE8E2D0), .material = .painted, .roughness = 0.6 };
    b.box(V(lo.x + 0.01, hi.y * 0.62, lo.z + 0.01), V(hi.x - 0.01, hi.y * 0.62 + 0.12, hi.z - 0.01), stripe, null, 0, .{ .bottom = false, .top = false });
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
