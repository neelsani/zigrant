//! Minimal glTF 2.0 binary (.glb) loader for skinned, animated meshes:
//! triangle primitives with POSITION/NORMAL/JOINTS_0/WEIGHTS_0, one skin,
//! node hierarchy and TRS animation channels.
const std = @import("std");
const shared = @import("shared");
const m = shared.math;

const Vec3 = m.Vec3;
const Mat4 = m.Mat4;
const Value = std.json.Value;

pub const Quat = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 1,

    pub fn nlerp(a: Quat, b0: Quat, t: f32) Quat {
        var b = b0;
        if (a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w < 0) b = .{ .x = -b.x, .y = -b.y, .z = -b.z, .w = -b.w };
        const q: Quat = .{
            .x = a.x + (b.x - a.x) * t,
            .y = a.y + (b.y - a.y) * t,
            .z = a.z + (b.z - a.z) * t,
            .w = a.w + (b.w - a.w) * t,
        };
        return q.normalize();
    }

    pub fn normalize(q: Quat) Quat {
        const l = @sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
        if (l < 1e-8) return .{};
        return .{ .x = q.x / l, .y = q.y / l, .z = q.z / l, .w = q.w / l };
    }

    pub fn mul(a: Quat, b: Quat) Quat {
        return .{
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
        };
    }

    pub fn axisAngle(axis: Vec3, angle: f32) Quat {
        const s = @sin(angle * 0.5);
        return .{ .x = axis.x * s, .y = axis.y * s, .z = axis.z * s, .w = @cos(angle * 0.5) };
    }
};

pub const Trs = struct {
    t: Vec3 = .zero,
    r: Quat = .{},
    s: Vec3 = .{ .x = 1, .y = 1, .z = 1 },

    pub fn matrix(p: Trs) Mat4 {
        const q = p.r;
        const xx = q.x * q.x;
        const yy = q.y * q.y;
        const zz = q.z * q.z;
        const xy = q.x * q.y;
        const xz = q.x * q.z;
        const yz = q.y * q.z;
        const wx = q.w * q.x;
        const wy = q.w * q.y;
        const wz = q.w * q.z;
        var r: Mat4 = .{ .m = @splat(0) };
        r.m[0] = (1 - 2 * (yy + zz)) * p.s.x;
        r.m[1] = (2 * (xy + wz)) * p.s.x;
        r.m[2] = (2 * (xz - wy)) * p.s.x;
        r.m[4] = (2 * (xy - wz)) * p.s.y;
        r.m[5] = (1 - 2 * (xx + zz)) * p.s.y;
        r.m[6] = (2 * (yz + wx)) * p.s.y;
        r.m[8] = (2 * (xz + wy)) * p.s.z;
        r.m[9] = (2 * (yz - wx)) * p.s.z;
        r.m[10] = (1 - 2 * (xx + yy)) * p.s.z;
        r.m[12] = p.t.x;
        r.m[13] = p.t.y;
        r.m[14] = p.t.z;
        r.m[15] = 1;
        return r;
    }

    pub fn blend(a: Trs, b: Trs, t: f32) Trs {
        return .{
            .t = a.t.add(b.t.sub(a.t).scale(t)),
            .r = Quat.nlerp(a.r, b.r, t),
            .s = a.s.add(b.s.sub(a.s).scale(t)),
        };
    }
};

pub const Path = enum { translation, rotation, scale };

pub const Channel = struct {
    node: u16,
    path: Path,
    times: []const f32,
    /// 3 or 4 floats per key
    values: []const f32,
    step: bool,
};

pub const Animation = struct {
    name: []const u8,
    duration: f32,
    channels: []Channel,
};

pub const Node = struct {
    name: []const u8,
    parent: i16 = -1,
    rest: Trs = .{},
};

pub const SkinVertex = struct {
    pos: Vec3,
    nrm: Vec3,
    joints: [4]u8,
    weights: [4]f32,
    material: u8,
};

pub const Model = struct {
    nodes: []Node,
    /// node indices in topological order (parents first)
    order: []u16,
    joints: []u16,
    inverse_bind: []Mat4,
    verts: []SkinVertex,
    indices: []u32,
    animations: []Animation,
    material_colors: [][4]f32,

    pub fn findAnimation(model: *const Model, name: []const u8) ?usize {
        for (model.animations, 0..) |a, i| if (std.mem.eql(u8, a.name, name)) return i;
        return null;
    }

    pub fn findNode(model: *const Model, name: []const u8) ?usize {
        for (model.nodes, 0..) |n, i| if (std.mem.eql(u8, n.name, name)) return i;
        return null;
    }

    pub fn jointIndexOfNode(model: *const Model, node: usize) ?usize {
        for (model.joints, 0..) |j, i| if (j == node) return i;
        return null;
    }
};

pub const Error = error{ BadGlb, Unsupported } || std.mem.Allocator.Error || std.json.ParseError(std.json.Scanner);

const Ctx = struct {
    root: Value,
    bin: []const u8,
    a: std.mem.Allocator,

    fn arr(v: Value, key: []const u8) []Value {
        const x = v.object.get(key) orelse return &.{};
        return x.array.items;
    }
    fn num(v: Value) f32 {
        return switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| @floatCast(f),
            else => 0,
        };
    }
    fn int(v: Value, key: []const u8, default: i64) i64 {
        const x = v.object.get(key) orelse return default;
        return switch (x) {
            .integer => |i| i,
            else => default,
        };
    }

    /// Read accessor `idx` as floats (normalized ints are converted).
    fn readFloats(c: *Ctx, idx: usize) Error![]f32 {
        const acc = arr(c.root, "accessors")[idx];
        const count: usize = @intCast(int(acc, "count", 0));
        const ty = acc.object.get("type").?.string;
        const comps: usize = if (std.mem.eql(u8, ty, "SCALAR")) 1 else if (std.mem.eql(u8, ty, "VEC2")) 2 else if (std.mem.eql(u8, ty, "VEC3")) 3 else if (std.mem.eql(u8, ty, "VEC4")) 4 else if (std.mem.eql(u8, ty, "MAT4")) 16 else return error.Unsupported;
        const ct = int(acc, "componentType", 5126);
        const normalized = if (acc.object.get("normalized")) |n| n == .bool and n.bool else false;
        const csize: usize = switch (ct) {
            5126, 5125 => 4,
            5123, 5122 => 2,
            5121, 5120 => 1,
            else => return error.Unsupported,
        };
        const out = try c.a.alloc(f32, count * comps);
        if (acc.object.get("bufferView") == null) {
            @memset(out, 0);
            return out;
        }
        const bv = arr(c.root, "bufferViews")[@intCast(int(acc, "bufferView", 0))];
        const base: usize = @intCast(int(bv, "byteOffset", 0) + int(acc, "byteOffset", 0));
        const stride: usize = @intCast(int(bv, "byteStride", @intCast(csize * comps)));
        for (0..count) |i| {
            for (0..comps) |k| {
                const off = base + i * stride + k * csize;
                if (off + csize > c.bin.len) return error.BadGlb;
                const p = c.bin[off..][0..csize];
                out[i * comps + k] = switch (ct) {
                    5126 => @bitCast(std.mem.readInt(u32, p[0..4], .little)),
                    5125 => @floatFromInt(std.mem.readInt(u32, p[0..4], .little)),
                    5123 => blk: {
                        const v: f32 = @floatFromInt(std.mem.readInt(u16, p[0..2], .little));
                        break :blk if (normalized) v / 65535.0 else v;
                    },
                    5122 => blk: {
                        const v: f32 = @floatFromInt(std.mem.readInt(i16, p[0..2], .little));
                        break :blk if (normalized) @max(v / 32767.0, -1) else v;
                    },
                    5121 => blk: {
                        const v: f32 = @floatFromInt(p[0]);
                        break :blk if (normalized) v / 255.0 else v;
                    },
                    5120 => blk: {
                        const v: f32 = @floatFromInt(@as(i8, @bitCast(p[0])));
                        break :blk if (normalized) @max(v / 127.0, -1) else v;
                    },
                    else => unreachable,
                };
            }
        }
        return out;
    }
};

/// Parse a .glb. All memory comes from `a` (use an arena; never freed).
pub fn load(a: std.mem.Allocator, glb: []const u8) Error!Model {
    if (glb.len < 20 or !std.mem.eql(u8, glb[0..4], "glTF")) return error.BadGlb;
    const json_len = std.mem.readInt(u32, glb[12..16], .little);
    if (20 + json_len + 8 > glb.len) return error.BadGlb;
    const json = glb[20 .. 20 + json_len];
    const bin_hdr = 20 + json_len;
    const bin_len = std.mem.readInt(u32, glb[bin_hdr..][0..4], .little);
    const bin = glb[bin_hdr + 8 ..][0..bin_len];

    const root = try std.json.parseFromSliceLeaky(Value, a, json, .{});
    var c: Ctx = .{ .root = root, .bin = bin, .a = a };

    // ---- nodes
    const jnodes = Ctx.arr(root, "nodes");
    const nodes = try a.alloc(Node, jnodes.len);
    for (jnodes, 0..) |jn, i| {
        var n: Node = .{ .name = if (jn.object.get("name")) |nm| nm.string else "" };
        if (jn.object.get("translation")) |t| n.rest.t = .{ .x = Ctx.num(t.array.items[0]), .y = Ctx.num(t.array.items[1]), .z = Ctx.num(t.array.items[2]) };
        if (jn.object.get("rotation")) |r| n.rest.r = .{ .x = Ctx.num(r.array.items[0]), .y = Ctx.num(r.array.items[1]), .z = Ctx.num(r.array.items[2]), .w = Ctx.num(r.array.items[3]) };
        if (jn.object.get("scale")) |s| n.rest.s = .{ .x = Ctx.num(s.array.items[0]), .y = Ctx.num(s.array.items[1]), .z = Ctx.num(s.array.items[2]) };
        nodes[i] = n;
    }
    for (jnodes, 0..) |jn, i| {
        for (Ctx.arr(jn, "children")) |ch| nodes[@intCast(ch.integer)].parent = @intCast(i);
    }
    // topological order
    const order = try a.alloc(u16, nodes.len);
    {
        var n_out: usize = 0;
        const done = try a.alloc(bool, nodes.len);
        @memset(done, false);
        while (n_out < nodes.len) {
            const before = n_out;
            for (nodes, 0..) |n, i| {
                if (done[i]) continue;
                if (n.parent < 0 or done[@intCast(n.parent)]) {
                    done[i] = true;
                    order[n_out] = @intCast(i);
                    n_out += 1;
                }
            }
            if (n_out == before) return error.BadGlb; // cycle
        }
    }

    // ---- skin
    const skins = Ctx.arr(root, "skins");
    if (skins.len == 0) return error.Unsupported;
    const jjoints = Ctx.arr(skins[0], "joints");
    const joints = try a.alloc(u16, jjoints.len);
    for (jjoints, 0..) |j, i| joints[i] = @intCast(j.integer);
    const inv = try a.alloc(Mat4, joints.len);
    {
        const f = try c.readFloats(@intCast(Ctx.int(skins[0], "inverseBindMatrices", 0)));
        for (inv, 0..) |*mm, i| @memcpy(&mm.m, f[i * 16 ..][0..16]);
    }

    // ---- materials
    const jmats = Ctx.arr(root, "materials");
    const mats = try a.alloc([4]f32, @max(jmats.len, 1));
    for (mats) |*mc| mc.* = .{ 0.8, 0.8, 0.8, 1 };
    for (jmats, 0..) |jm, i| {
        if (jm.object.get("pbrMetallicRoughness")) |pbr| {
            if (pbr.object.get("baseColorFactor")) |bc| {
                for (0..4) |k| mats[i][k] = Ctx.num(bc.array.items[k]);
            }
        }
    }

    // ---- mesh primitives (all primitives of the first mesh)
    var verts: std.ArrayList(SkinVertex) = .empty;
    var indices: std.ArrayList(u32) = .empty;
    const meshes = Ctx.arr(root, "meshes");
    if (meshes.len == 0) return error.Unsupported;
    for (Ctx.arr(meshes[0], "primitives")) |prim| {
        const attrs = prim.object.get("attributes").?;
        const pos = try c.readFloats(@intCast(attrs.object.get("POSITION").?.integer));
        const nrm = try c.readFloats(@intCast(attrs.object.get("NORMAL").?.integer));
        const jn = try c.readFloats(@intCast(attrs.object.get("JOINTS_0").?.integer));
        const wt = try c.readFloats(@intCast(attrs.object.get("WEIGHTS_0").?.integer));
        const material: u8 = @intCast(Ctx.int(prim, "material", 0));
        const base: u32 = @intCast(verts.items.len);
        const n = pos.len / 3;
        for (0..n) |i| {
            var w: [4]f32 = .{ wt[i * 4], wt[i * 4 + 1], wt[i * 4 + 2], wt[i * 4 + 3] };
            const sum = w[0] + w[1] + w[2] + w[3];
            if (sum > 1e-6) {
                for (&w) |*x| x.* /= sum;
            } else w = .{ 1, 0, 0, 0 };
            try verts.append(a, .{
                .pos = .{ .x = pos[i * 3], .y = pos[i * 3 + 1], .z = pos[i * 3 + 2] },
                .nrm = .{ .x = nrm[i * 3], .y = nrm[i * 3 + 1], .z = nrm[i * 3 + 2] },
                .joints = .{ @intFromFloat(jn[i * 4]), @intFromFloat(jn[i * 4 + 1]), @intFromFloat(jn[i * 4 + 2]), @intFromFloat(jn[i * 4 + 3]) },
                .weights = w,
                .material = material,
            });
        }
        if (prim.object.get("indices")) |ix| {
            const idx = try c.readFloats(@intCast(ix.integer));
            for (idx) |v| try indices.append(a, base + @as(u32, @intFromFloat(v)));
        } else {
            for (0..n) |i| try indices.append(a, base + @as(u32, @intCast(i)));
        }
    }

    // ---- animations
    const janims = Ctx.arr(root, "animations");
    const anims = try a.alloc(Animation, janims.len);
    for (janims, 0..) |ja, ai| {
        const samplers = Ctx.arr(ja, "samplers");
        const jch = Ctx.arr(ja, "channels");
        var chans: std.ArrayList(Channel) = .empty;
        var duration: f32 = 0;
        for (jch) |ch| {
            const target = ch.object.get("target").?;
            const node_v = target.object.get("node") orelse continue;
            const path_s = target.object.get("path").?.string;
            const path: Path = if (std.mem.eql(u8, path_s, "translation")) .translation else if (std.mem.eql(u8, path_s, "rotation")) .rotation else if (std.mem.eql(u8, path_s, "scale")) .scale else continue;
            const smp = samplers[@intCast(ch.object.get("sampler").?.integer)];
            const interp = if (smp.object.get("interpolation")) |ip| ip.string else "LINEAR";
            const times = try c.readFloats(@intCast(smp.object.get("input").?.integer));
            var values = try c.readFloats(@intCast(smp.object.get("output").?.integer));
            const comps: usize = if (path == .rotation) 4 else 3;
            if (std.mem.eql(u8, interp, "CUBICSPLINE")) {
                // keep only the value of each (in-tangent, value, out-tangent) triple
                const keys = times.len;
                const vv = try a.alloc(f32, keys * comps);
                for (0..keys) |k| @memcpy(vv[k * comps ..][0..comps], values[(k * 3 + 1) * comps ..][0..comps]);
                values = vv;
            }
            if (times.len > 0) duration = @max(duration, times[times.len - 1]);
            try chans.append(a, .{
                .node = @intCast(node_v.integer),
                .path = path,
                .times = times,
                .values = values,
                .step = std.mem.eql(u8, interp, "STEP"),
            });
        }
        anims[ai] = .{
            .name = if (ja.object.get("name")) |nm| nm.string else "",
            .duration = duration,
            .channels = chans.items,
        };
    }

    return .{
        .nodes = nodes,
        .order = order,
        .joints = joints,
        .inverse_bind = inv,
        .verts = verts.items,
        .indices = indices.items,
        .animations = anims,
        .material_colors = mats,
    };
}

// ---------------------------------------------------------------------------
// poses

pub const MAX_NODES = 96;

pub const Pose = struct {
    local: [MAX_NODES]Trs = @splat(.{}),

    pub fn rest(model: *const Model) Pose {
        var p: Pose = .{};
        for (model.nodes, 0..) |n, i| p.local[i] = n.rest;
        return p;
    }

    /// Overwrite animated channels of `anim` sampled at time `t` (looping if `loop`).
    pub fn sample(p: *Pose, anim: *const Animation, t_in: f32, loop: bool) void {
        const dur = @max(anim.duration, 1e-4);
        const t = if (loop) @mod(t_in, dur) else m.clamp(t_in, 0, dur);
        for (anim.channels) |ch| {
            if (ch.node >= MAX_NODES) continue;
            const times = ch.times;
            const comps: usize = if (ch.path == .rotation) 4 else 3;
            var k0: usize = 0;
            var f: f32 = 0;
            if (times.len > 1 and t > times[0]) {
                // binary search the bracketing keys
                var lo: usize = 0;
                var hi: usize = times.len - 1;
                if (t >= times[hi]) {
                    k0 = hi;
                } else {
                    while (hi - lo > 1) {
                        const mid = (lo + hi) / 2;
                        if (times[mid] <= t) lo = mid else hi = mid;
                    }
                    k0 = lo;
                    const span = times[hi] - times[lo];
                    f = if (ch.step or span <= 0) 0 else (t - times[lo]) / span;
                }
            }
            const k1 = @min(k0 + 1, times.len - 1);
            const a = ch.values[k0 * comps ..][0..comps];
            const b = ch.values[k1 * comps ..][0..comps];
            const dst = &p.local[ch.node];
            switch (ch.path) {
                .translation => dst.t = lerp3(a, b, f),
                .scale => dst.s = lerp3(a, b, f),
                .rotation => dst.r = Quat.nlerp(.{ .x = a[0], .y = a[1], .z = a[2], .w = a[3] }, .{ .x = b[0], .y = b[1], .z = b[2], .w = b[3] }, f),
            }
        }
    }

    pub fn blendFrom(p: *Pose, other: *const Pose, t: f32, n: usize) void {
        for (0..n) |i| p.local[i] = Trs.blend(p.local[i], other.local[i], t);
    }

    /// Blend only nodes where mask[i] is true.
    pub fn blendMasked(p: *Pose, other: *const Pose, t: f32, mask: []const bool) void {
        for (mask, 0..) |on, i| {
            if (on) p.local[i] = Trs.blend(p.local[i], other.local[i], t);
        }
    }

    /// World (model-space) matrices for every node.
    pub fn globals(p: *const Pose, model: *const Model, out: []Mat4) void {
        for (model.order) |ni| {
            const lm = p.local[ni].matrix();
            const par = model.nodes[ni].parent;
            out[ni] = if (par < 0) lm else out[@intCast(par)].mul(lm);
        }
    }
};

fn lerp3(a: []const f32, b: []const f32, f: f32) Vec3 {
    return .{ .x = a[0] + (b[0] - a[0]) * f, .y = a[1] + (b[1] - a[1]) * f, .z = a[2] + (b[2] - a[2]) * f };
}

// ---------------------------------------------------------------------------
// agent meshes (tools/agentgen): skinned to the mannequin's joints, painted
// in vertex colours (alpha = roughness), one primitive per material name.

pub const AgentMesh = struct {
    verts: []mesh.SkinnedVertex,
    indices: []u32,
    /// indices before any primitive flagged `extras.hands` (props: the
    /// first-person hands come last, so third person draws only these)
    body_count: u32 = 0,
};

const mesh = @import("mesh.zig");

fn materialFor(name: []const u8) struct { id: u8, metal: f32 } {
    const M = mesh.Material;
    const eq = std.mem.eql;
    if (eq(u8, name, "skin")) return .{ .id = @intFromEnum(M.skin), .metal = 0 };
    if (eq(u8, name, "cloth")) return .{ .id = @intFromEnum(M.cloth), .metal = 0 };
    if (eq(u8, name, "rubber")) return .{ .id = @intFromEnum(M.rubber), .metal = 0 };
    if (eq(u8, name, "metal")) return .{ .id = @intFromEnum(M.painted), .metal = 0.85 };
    if (eq(u8, name, "emissive")) return .{ .id = @intFromEnum(M.emissive), .metal = 0 };
    if (eq(u8, name, "team")) return .{ .id = mesh.TEAM_MATERIAL, .metal = 0 };
    if (eq(u8, name, "hair")) return .{ .id = mesh.HAIR_MATERIAL, .metal = 0 };
    // eye, hair, leather: the plain painted path (glossiness from the paint)
    return .{ .id = @intFromEnum(M.painted), .metal = if (eq(u8, name, "leather")) 0.05 else 0 };
}

pub fn loadAgentMesh(a: std.mem.Allocator, glb: []const u8) Error!AgentMesh {
    if (glb.len < 20 or !std.mem.eql(u8, glb[0..4], "glTF")) return error.BadGlb;
    const json_len = std.mem.readInt(u32, glb[12..16], .little);
    if (20 + json_len + 8 > glb.len) return error.BadGlb;
    const json = glb[20 .. 20 + json_len];
    const bin_hdr = 20 + json_len;
    const bin_len = std.mem.readInt(u32, glb[bin_hdr..][0..4], .little);
    const bin = glb[bin_hdr + 8 ..][0..bin_len];
    const root = try std.json.parseFromSliceLeaky(Value, a, json, .{});
    var c: Ctx = .{ .root = root, .bin = bin, .a = a };
    const jmats = Ctx.arr(root, "materials");
    var verts: std.ArrayList(mesh.SkinnedVertex) = .empty;
    var indices: std.ArrayList(u32) = .empty;
    const meshes = Ctx.arr(root, "meshes");
    if (meshes.len == 0) return error.Unsupported;
    // 16-bit positions: p = pos_center + q * pos_scale
    var pc: [3]f32 = .{ 0, 0, 0 };
    var ps: f32 = 1;
    var quantised = false;
    if (meshes[0].object.get("extras")) |ex| {
        if (ex.object.get("pos_scale")) |sc| {
            quantised = true;
            ps = Ctx.num(sc);
            if (ex.object.get("pos_center")) |cc| for (0..3) |k| {
                pc[k] = Ctx.num(cc.array.items[k]);
            };
        }
    }
    var body_count: u32 = 0;
    for (0..2) |pass| for (Ctx.arr(meshes[0], "primitives")) |prim| {
        const is_hands = if (prim.object.get("extras")) |ex| ex.object.get("hands") != null else false;
        if (is_hands != (pass == 1)) continue;
        const attrs = prim.object.get("attributes").?;
        const pos = try c.readFloats(@intCast(attrs.object.get("POSITION").?.integer));
        if (quantised) for (pos, 0..) |*x, k| {
            x.* = pc[k % 3] + x.* * ps;
        };
        const nrm = try c.readFloats(@intCast(attrs.object.get("NORMAL").?.integer));
        const col = try c.readFloats(@intCast(attrs.object.get("COLOR_0").?.integer));
        const n_attr = (try c.readFloats(@intCast(attrs.object.get("POSITION").?.integer))).len / 3;
        const jn: []f32 = if (attrs.object.get("JOINTS_0")) |x| try c.readFloats(@intCast(x.integer)) else blk: {
            const z = try a.alloc(f32, n_attr * 4);
            @memset(z, 0);
            break :blk z;
        };
        const wt: []f32 = if (attrs.object.get("WEIGHTS_0")) |x| try c.readFloats(@intCast(x.integer)) else blk: {
            const z = try a.alloc(f32, n_attr * 4);
            for (z, 0..) |*x, k| x.* = if (k % 4 == 0) 1 else 0;
            break :blk z;
        };
        const ao: ?[]f32 = if (attrs.object.get("_AO")) |x| try c.readFloats(@intCast(x.integer)) else null;
        const mi: usize = @intCast(Ctx.int(prim, "material", 0));
        const mname = if (mi < jmats.len) (if (jmats[mi].object.get("name")) |nm| nm.string else "") else "";
        const mf = materialFor(mname);
        const base: u32 = @intCast(verts.items.len);
        const n = pos.len / 3;
        for (0..n) |i| {
            var w: [4]f32 = .{ wt[i * 4], wt[i * 4 + 1], wt[i * 4 + 2], wt[i * 4 + 3] };
            const sum = w[0] + w[1] + w[2] + w[3];
            if (sum > 1e-6) {
                for (&w) |*x| x.* /= sum;
            } else w = .{ 1, 0, 0, 0 };
            // keep the quantised weights summing to exactly 255
            var wq: [4]u8 = undefined;
            var tot: u32 = 0;
            for (0..4) |k| {
                wq[k] = @intFromFloat(@round(w[k] * 255));
                tot += wq[k];
            }
            if (tot != 255) wq[0] = @intCast(@as(i32, wq[0]) + 255 - @as(i32, @intCast(tot)));
            const q = struct {
                fn f(x: f32) u8 {
                    return @intFromFloat(@round(std.math.clamp(x, 0, 1) * 255));
                }
            }.f;
            try verts.append(a, .{
                .pos = .{ pos[i * 3], pos[i * 3 + 1], pos[i * 3 + 2] },
                .nrm = .{ nrm[i * 3], nrm[i * 3 + 1], nrm[i * 3 + 2] },
                .color = .{ q(col[i * 4]), q(col[i * 4 + 1]), q(col[i * 4 + 2]), 255 },
                .mat = .{ mf.id, q(col[i * 4 + 3]), q(mf.metal), if (ao) |o| q(o[i]) else 255 },
                .joints = .{ @intFromFloat(jn[i * 4]), @intFromFloat(jn[i * 4 + 1]), @intFromFloat(jn[i * 4 + 2]), @intFromFloat(jn[i * 4 + 3]) },
                .weights = wq,
            });
        }
        const idx = try c.readFloats(@intCast(prim.object.get("indices").?.integer));
        for (idx) |v| try indices.append(a, base + @as(u32, @intFromFloat(v)));
        if (pass == 0) body_count = @intCast(indices.items.len);
    };
    return .{ .verts = verts.items, .indices = indices.items, .body_count = body_count };
}

/// A static prop (no skin): the same format as agent meshes.
pub const PropMesh = struct {
    verts: []mesh.Vertex,
    indices: []u32,
    body_count: u32,
};

pub fn loadPropMesh(a: std.mem.Allocator, glb: []const u8) Error!PropMesh {
    const am = try loadAgentMesh(a, glb);
    const out = try a.alloc(mesh.Vertex, am.verts.len);
    for (am.verts, out) |sv, *o| o.* = .{ .pos = sv.pos, .nrm = sv.nrm, .color = sv.color, .mat = sv.mat };
    return .{ .verts = out, .indices = am.indices, .body_count = am.body_count };
}
