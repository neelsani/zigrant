//! Decodes the embedded material textures into two mipmapped 2D texture
//! arrays: albedo (sRGB, normalized to a neutral mean so vertex colours keep
//! art direction) and normal.xyz + roughness in alpha.
const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const assets = @import("assets");

extern fn stbi_load_from_memory(buf: [*]const u8, len: c_int, x: *c_int, y: *c_int, comp: *c_int, req: c_int) ?[*]u8;
extern fn stbi_image_free(p: ?*anyopaque) void;

pub const SIZE = 1024;
pub const LAYERS = assets.materials.len;
const MIPS = 11; // 1024 .. 1

pub const Arrays = struct {
    albedo: sg.View,
    normal: sg.View,
    sampler: sg.Sampler,
    scales: [8]f32,
};

fn decode(bytes: []const u8, out: []u8) !void {
    var w: c_int = 0;
    var h: c_int = 0;
    var c: c_int = 0;
    const px = stbi_load_from_memory(bytes.ptr, @intCast(bytes.len), &w, &h, &c, 4) orelse return error.DecodeFailed;
    defer stbi_image_free(px);
    if (w != SIZE or h != SIZE) {
        // nearest resample to SIZE (assets are expected to be 1k already)
        const sw: usize = @intCast(w);
        const sh: usize = @intCast(h);
        for (0..SIZE) |y| for (0..SIZE) |x| {
            const sx = x * sw / SIZE;
            const sy = y * sh / SIZE;
            @memcpy(out[(y * SIZE + x) * 4 ..][0..4], px[(sy * sw + sx) * 4 ..][0..4]);
        };
        return;
    }
    @memcpy(out[0 .. SIZE * SIZE * 4], px[0 .. SIZE * SIZE * 4]);
}

var lin_lut: [256]f32 = undefined;
var lut_ready = false;

fn toLin(v: u8) f32 {
    return lin_lut[v];
}
fn toSrgb(v: f32) u8 {
    const c = std.math.clamp(v, 0, 1);
    return @intFromFloat(@round(std.math.pow(f32, c, 1.0 / 2.2) * 255));
}

/// Builds the full mip chain for `layers` RGBA8 images stored contiguously
/// at level 0; returns the tightly packed, mip-major buffer sokol expects.
fn buildMips(a: std.mem.Allocator, base: []const u8, srgb: bool, renorm_normal: bool) ![]u8 {
    var total: usize = 0;
    var dim: usize = SIZE;
    for (0..MIPS) |_| {
        total += dim * dim * 4 * LAYERS;
        dim = @max(1, dim / 2);
    }
    const out = try a.alloc(u8, total);
    @memcpy(out[0..base.len], base);
    var src_off: usize = 0;
    var dst_off: usize = base.len;
    var sd: usize = SIZE;
    for (1..MIPS) |_| {
        const dd = @max(1, sd / 2);
        for (0..LAYERS) |l| {
            const src = out[src_off + l * sd * sd * 4 ..][0 .. sd * sd * 4];
            const dst = out[dst_off + l * dd * dd * 4 ..][0 .. dd * dd * 4];
            for (0..dd) |y| for (0..dd) |x| {
                var acc: [4]f32 = .{ 0, 0, 0, 0 };
                for ([_][2]usize{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |o| {
                    const sx = @min(x * 2 + o[0], sd - 1);
                    const sy = @min(y * 2 + o[1], sd - 1);
                    const p = src[(sy * sd + sx) * 4 ..][0..4];
                    for (0..4) |k| acc[k] += if (srgb and k < 3) toLin(p[k]) else @as(f32, @floatFromInt(p[k])) / 255;
                }
                for (&acc) |*v| v.* *= 0.25;
                if (renorm_normal) {
                    var n: [3]f32 = .{ acc[0] * 2 - 1, acc[1] * 2 - 1, acc[2] * 2 - 1 };
                    const l2 = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
                    if (l2 > 1e-4) for (&n) |*v| {
                        v.* /= l2;
                    };
                    for (0..3) |k| acc[k] = n[k] * 0.5 + 0.5;
                }
                const d = dst[(y * dd + x) * 4 ..][0..4];
                for (0..4) |k| d[k] = if (srgb and k < 3) toSrgb(acc[k]) else @intFromFloat(@round(std.math.clamp(acc[k], 0, 1) * 255));
            };
        }
        src_off = dst_off;
        dst_off += dd * dd * 4 * LAYERS;
        sd = dd;
    }
    return out;
}

pub fn load() !Arrays {
    if (!lut_ready) {
        for (&lin_lut, 0..) |*v, i| v.* = std.math.pow(f32, @as(f32, @floatFromInt(i)) / 255.0, 2.2);
        lut_ready = true;
    }
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layer_bytes = SIZE * SIZE * 4;
    const alb = try a.alloc(u8, layer_bytes * LAYERS);
    const nrm = try a.alloc(u8, layer_bytes * LAYERS);
    const tmp = try a.alloc(u8, layer_bytes);
    var scales: [8]f32 = @splat(1);
    for (assets.materials, 0..) |mat, l| {
        scales[l] = 1 / mat.size_m;
        const al = alb[l * layer_bytes ..][0..layer_bytes];
        try decode(mat.albedo, al);
        // normalize the albedo so its linear mean is 0.5 per channel
        var mean: [3]f64 = .{ 0, 0, 0 };
        var i: usize = 0;
        while (i < layer_bytes) : (i += 4) for (0..3) |k| {
            mean[k] += toLin(al[i + k]);
        };
        for (&mean) |*v| v.* /= SIZE * SIZE;
        i = 0;
        while (i < layer_bytes) : (i += 4) for (0..3) |k| {
            al[i + k] = toSrgb(toLin(al[i + k]) * @as(f32, @floatCast(0.5 / @max(mean[k], 0.02))));
        };
        const nl = nrm[l * layer_bytes ..][0..layer_bytes];
        try decode(mat.normal, nl);
        try decode(mat.rough, tmp);
        i = 0;
        while (i < layer_bytes) : (i += 4) nl[i + 3] = tmp[i];
    }
    const alb_mips = try buildMips(a, alb, true, false);
    const nrm_mips = try buildMips(a, nrm, false, true);
    const img_alb = sg.makeImage(.{
        .type = .ARRAY,
        .width = SIZE,
        .height = SIZE,
        .num_slices = LAYERS,
        .num_mipmaps = MIPS,
        .pixel_format = .SRGB8A8,
        .data = sg.asRange(alb_mips),
        .label = "material-albedo",
    });
    const img_nrm = sg.makeImage(.{
        .type = .ARRAY,
        .width = SIZE,
        .height = SIZE,
        .num_slices = LAYERS,
        .num_mipmaps = MIPS,
        .pixel_format = .RGBA8,
        .data = sg.asRange(nrm_mips),
        .label = "material-normal",
    });
    return .{
        .albedo = sg.makeView(.{ .texture = .{ .image = img_alb } }),
        .normal = sg.makeView(.{ .texture = .{ .image = img_nrm } }),
        .sampler = sg.makeSampler(.{
            .min_filter = .LINEAR,
            .mag_filter = .LINEAR,
            .mipmap_filter = .LINEAR,
            .wrap_u = .REPEAT,
            .wrap_v = .REPEAT,
            .max_anisotropy = 8,
            .label = "material",
        }),
        .scales = scales,
    };
}
