//! Vertex format, CPU mesh builder and procedural primitives.
const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const m = @import("shared").math;

const Vec3 = m.Vec3;
const Mat4 = m.Mat4;

/// Materials understood by the world shader (see world.glsl).
pub const Material = enum(u8) {
    plaster = 0,
    stone_tile = 1,
    wood = 2,
    metal_ribbed = 3,
    painted = 4,
    cloth = 5,
    skin = 6,
    emissive = 7,
    concrete = 8,
    rubber = 9,
    glass = 10,
    smoke = 11,
    /// cast-in-place concrete: form panels, seams, tie holes, weathering
    /// (procedural, in the shader)
    cast = 12,
    /// large floor slabs: polished stone (low roughness) or concrete
    slab = 13,
};

pub const Vertex = extern struct {
    pos: [3]f32,
    nrm: [3]f32,
    color: [4]u8,
    /// x = material id, y = roughness, z = metalness, w = baked AO (all /255)
    mat: [4]u8,
};

/// An agent's vertex on the GPU (bind pose, skinned in the shader).
pub const SkinnedVertex = extern struct {
    pos: [3]f32,
    nrm: [3]f32,
    color: [4]u8,
    /// as Vertex.mat; material 14 is the team light
    mat: [4]u8,
    joints: [4]u8,
    weights: [4]u8,
};

pub const TEAM_MATERIAL: u8 = 14;
/// agents' hair: anisotropic highlight along the hair's flow
pub const HAIR_MATERIAL: u8 = 15;

pub const Surface = struct {
    color: [3]f32,
    material: Material,
    roughness: f32 = 0.7,
    metal: f32 = 0,
    alpha: f32 = 1,

    pub fn packColor(s: Surface) [4]u8 {
        return .{ q(s.color[0]), q(s.color[1]), q(s.color[2]), q(s.alpha) };
    }
    pub fn packMat(s: Surface, ao: f32) [4]u8 {
        return .{ @intFromEnum(s.material), q(s.roughness), q(s.metal), q(ao) };
    }
};

fn q(v: f32) u8 {
    return @intFromFloat(@round(m.clamp(v, 0, 1) * 255));
}

pub fn hex(rgb: u24) [3]f32 {
    return .{
        @as(f32, @floatFromInt((rgb >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((rgb >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(rgb & 0xff)) / 255.0,
    };
}

pub const Builder = struct {
    verts: []Vertex,
    idx: []u32,
    nv: usize = 0,
    ni: usize = 0,
    /// transform applied to emitted geometry
    xf: Mat4 = Mat4.identity,

    pub fn reset(b: *Builder) void {
        b.nv = 0;
        b.ni = 0;
        b.xf = Mat4.identity;
    }

    fn xfNormal(b: *const Builder, n: Vec3) Vec3 {
        const x = b.xf.m;
        return (Vec3{
            .x = x[0] * n.x + x[4] * n.y + x[8] * n.z,
            .y = x[1] * n.x + x[5] * n.y + x[9] * n.z,
            .z = x[2] * n.x + x[6] * n.y + x[10] * n.z,
        }).norm();
    }

    pub fn vertex(b: *Builder, p: Vec3, n: Vec3, s: Surface) u32 {
        std.debug.assert(b.nv < b.verts.len);
        const wp = b.xf.mulPoint(p);
        const wn = b.xfNormal(n);
        b.verts[b.nv] = .{
            .pos = .{ wp.x, wp.y, wp.z },
            .nrm = .{ wn.x, wn.y, wn.z },
            .color = s.packColor(),
            .mat = s.packMat(1),
        };
        b.nv += 1;
        return @intCast(b.nv - 1);
    }

    /// Set baked AO for vertices [from, nv).
    pub fn setAo(b: *Builder, from: usize, ao: f32) void {
        for (b.verts[from..b.nv]) |*v| v.mat[3] = q(ao);
    }

    pub fn tri(b: *Builder, a: u32, c: u32, d: u32) void {
        std.debug.assert(b.ni + 3 <= b.idx.len);
        b.idx[b.ni] = a;
        b.idx[b.ni + 1] = c;
        b.idx[b.ni + 2] = d;
        b.ni += 3;
    }

    /// Quad p0..p3 counter-clockwise seen from the front, subdivided
    /// into roughly `cell`-sized patches (for baked AO resolution).
    pub fn quad(b: *Builder, p: [4]Vec3, n: Vec3, s: Surface, cell: f32) void {
        const eu = p[1].sub(p[0]);
        const ev = p[3].sub(p[0]);
        const nu: usize = if (cell > 0) @max(1, @as(usize, @intFromFloat(@ceil(eu.len() / cell)))) else 1;
        const nvv: usize = if (cell > 0) @max(1, @as(usize, @intFromFloat(@ceil(ev.len() / cell)))) else 1;
        const base: u32 = @intCast(b.nv);
        for (0..nvv + 1) |j| {
            for (0..nu + 1) |i| {
                const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(nu));
                const v = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(nvv));
                _ = b.vertex(p[0].add(eu.scale(u)).add(ev.scale(v)), n, s);
            }
        }
        const row: u32 = @intCast(nu + 1);
        for (0..nvv) |j| {
            for (0..nu) |i| {
                const a = base + @as(u32, @intCast(j)) * row + @as(u32, @intCast(i));
                b.tri(a, a + 1, a + row + 1);
                b.tri(a, a + row + 1, a + row);
            }
        }
    }

    pub const BoxFaces = struct {
        top: bool = true,
        bottom: bool = true,
        sides: bool = true,
    };

    pub fn box(b: *Builder, lo: Vec3, hi: Vec3, s: Surface, top: ?Surface, cell: f32, faces: BoxFaces) void {
        const V = Vec3.new;
        const x0 = lo.x;
        const y0 = lo.y;
        const z0 = lo.z;
        const x1 = hi.x;
        const y1 = hi.y;
        const z1 = hi.z;
        if (faces.top) b.quad(.{ V(x0, y1, z1), V(x1, y1, z1), V(x1, y1, z0), V(x0, y1, z0) }, .{ .y = 1 }, top orelse s, cell);
        if (faces.bottom) b.quad(.{ V(x0, y0, z0), V(x1, y0, z0), V(x1, y0, z1), V(x0, y0, z1) }, .{ .y = -1 }, s, cell);
        if (faces.sides) {
            b.quad(.{ V(x0, y0, z1), V(x1, y0, z1), V(x1, y1, z1), V(x0, y1, z1) }, .{ .z = 1 }, s, cell);
            b.quad(.{ V(x1, y0, z0), V(x0, y0, z0), V(x0, y1, z0), V(x1, y1, z0) }, .{ .z = -1 }, s, cell);
            b.quad(.{ V(x1, y0, z1), V(x1, y0, z0), V(x1, y1, z0), V(x1, y1, z1) }, .{ .x = 1 }, s, cell);
            b.quad(.{ V(x0, y0, z0), V(x0, y0, z1), V(x0, y1, z1), V(x0, y1, z0) }, .{ .x = -1 }, s, cell);
        }
    }

    /// Box centered at `c` with half extents `h`.
    pub fn cbox(b: *Builder, c: Vec3, h: Vec3, s: Surface) void {
        b.box(c.sub(h), c.add(h), s, null, 0, .{});
    }

    /// Box with rounded (bevelled) edges and smooth normals. The sphere is
    /// split per octant with duplicated seam vertices, so flat faces stay flat.
    pub fn roundBox(b: *Builder, c: Vec3, h: Vec3, radius: f32, s: Surface, comptime seg: usize) void {
        const T = DirTable(seg);
        const r = @min(radius, @min(h.x, @min(h.y, h.z)));
        const in_ = Vec3{ .x = h.x - r, .y = h.y - r, .z = h.z - r };
        const base: u32 = @intCast(b.nv);
        for (0..T.nr) |ri| {
            const sy: f32 = if (ri < seg + 1) 1 else -1;
            for (0..T.ns) |si| {
                const quad_i = si / (seg + 1);
                const sx: f32 = if (quad_i == 0 or quad_i == 3) 1 else -1;
                const sz: f32 = if (quad_i < 2) 1 else -1;
                const n = T.dirs[ri * T.ns + si];
                const core = Vec3{ .x = sx * in_.x, .y = sy * in_.y, .z = sz * in_.z };
                _ = b.vertex(c.add(core).add(n.scale(r)), n, s);
            }
        }
        const ns: u32 = T.ns;
        for (0..T.nr - 1) |ri| {
            for (0..T.ns) |si| {
                const a = base + @as(u32, @intCast(ri)) * ns + @as(u32, @intCast(si));
                const bb = base + @as(u32, @intCast(ri)) * ns + @as(u32, @intCast((si + 1) % T.ns));
                b.tri(a, bb, a + ns);
                b.tri(bb, bb + ns, a + ns);
            }
        }
        // flat caps between the four pole corners
        const qc: [4]u32 = .{ 0, seg + 1, 2 * (seg + 1), 3 * (seg + 1) };
        b.tri(base + qc[0], base + qc[3], base + qc[2]);
        b.tri(base + qc[0], base + qc[2], base + qc[1]);
        const last = base + @as(u32, @intCast((T.nr - 1) * T.ns));
        b.tri(last + qc[0], last + qc[1], last + qc[2]);
        b.tri(last + qc[0], last + qc[2], last + qc[3]);
    }

    /// Capsule-like limb between two points (rounded box along the segment).
    pub fn limb(b: *Builder, from: Vec3, to: Vec3, radius: f32, s: Surface) void {
        const d = to.sub(from);
        const l = d.len();
        if (l < 1e-4) return;
        const y = d.scale(1 / l);
        const ref: Vec3 = if (@abs(y.y) < 0.9) .up else .{ .x = 1 };
        const x = ref.cross(y).norm();
        const z = x.cross(y);
        const saved = b.xf;
        b.xf = saved.mul(Mat4.basis(x, y, z, from.add(d.scale(0.5))));
        b.roundBox(.zero, .{ .x = radius, .y = l * 0.5 + radius * 0.6, .z = radius }, radius * 0.95, s, 2);
        b.xf = saved;
    }

    pub fn sphere(b: *Builder, c: Vec3, r: f32, s: Surface, comptime seg: usize) void {
        b.roundBox(c, .{ .x = r, .y = r, .z = r }, r, s, seg);
    }

    /// Cylinder along +Y from c.y to c.y + h.
    pub fn cylinder(b: *Builder, c: Vec3, r: f32, h: f32, s: Surface, seg: usize) void {
        const base: u32 = @intCast(b.nv);
        for (0..seg + 1) |i| {
            const th = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(seg)) * std.math.tau;
            const n = Vec3{ .x = @cos(th), .z = @sin(th) };
            _ = b.vertex(c.add(n.scale(r)), n, s);
            _ = b.vertex(c.add(n.scale(r)).add(.{ .y = h }), n, s);
        }
        for (0..seg) |i| {
            const a = base + @as(u32, @intCast(i)) * 2;
            b.tri(a, a + 1, a + 3);
            b.tri(a, a + 3, a + 2);
        }
        // caps
        const top_c = b.vertex(c.add(.{ .y = h }), .up, s);
        const bot_c = b.vertex(c, .{ .y = -1 }, s);
        const ring_t: u32 = @intCast(b.nv);
        for (0..seg + 1) |i| {
            const th = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(seg)) * std.math.tau;
            _ = b.vertex(c.add(.{ .x = @cos(th) * r, .y = h, .z = @sin(th) * r }), .up, s);
        }
        const ring_b: u32 = @intCast(b.nv);
        for (0..seg + 1) |i| {
            const th = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(seg)) * std.math.tau;
            _ = b.vertex(c.add(.{ .x = @cos(th) * r, .z = @sin(th) * r }), .{ .y = -1 }, s);
        }
        for (0..seg) |i| {
            const k: u32 = @intCast(i);
            b.tri(top_c, ring_t + k + 1, ring_t + k);
            b.tri(bot_c, ring_b + k, ring_b + k + 1);
        }
    }

    pub fn upload(b: *const Builder, label: [*c]const u8) GpuMesh {
        if (b.ni == 0) return .{};
        return .{
            .vbuf = sg.makeBuffer(.{ .data = sg.asRange(b.verts[0..b.nv]), .label = label }),
            .ibuf = sg.makeBuffer(.{ .usage = .{ .index_buffer = true }, .data = sg.asRange(b.idx[0..b.ni]), .label = label }),
            .count = @intCast(b.ni),
        };
    }
};

/// Unit directions for a rounded box, per hemisphere/quadrant with seams
/// duplicated (computed at compile time).
fn DirTable(comptime seg: usize) type {
    return struct {
        const nr = 2 * (seg + 1);
        const ns = 4 * (seg + 1);
        const dirs: [nr * ns]Vec3 = blk: {
            @setEvalBranchQuota(100_000);
            var d: [nr * ns]Vec3 = undefined;
            for (0..nr) |ri| {
                const hemi = ri / (seg + 1);
                const k = ri % (seg + 1);
                const phi = @as(f32, @floatFromInt(hemi * seg + k)) / @as(f32, @floatFromInt(2 * seg)) * std.math.pi;
                for (0..ns) |si| {
                    const qi = si / (seg + 1);
                    const kk = si % (seg + 1);
                    const th = @as(f32, @floatFromInt(qi * seg + kk)) / @as(f32, @floatFromInt(4 * seg)) * std.math.tau;
                    d[ri * ns + si] = .{ .x = @sin(phi) * @cos(th), .y = @cos(phi), .z = @sin(phi) * @sin(th) };
                }
            }
            break :blk d;
        };
    };
}

pub const GpuMesh = struct {
    vbuf: sg.Buffer = .{},
    ibuf: sg.Buffer = .{},
    count: u32 = 0,
};

pub fn layout(attr_pos: usize, attr_nrm: usize, attr_col: usize, attr_mat: usize) sg.VertexLayoutState {
    var l = sg.VertexLayoutState{};
    l.attrs[attr_pos].format = .FLOAT3;
    l.attrs[attr_nrm].format = .FLOAT3;
    l.attrs[attr_col].format = .UBYTE4N;
    l.attrs[attr_mat].format = .UBYTE4N;
    return l;
}
