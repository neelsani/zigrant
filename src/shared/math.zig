//! Minimal linear algebra for the game. Column-major matrices (OpenGL style),
//! compatible with sokol-shdc `@ctype mat4`.
const std = @import("std");

pub const Vec2 = extern struct {
    x: f32 = 0,
    y: f32 = 0,
};

pub const Vec3 = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,

    pub const zero: Vec3 = .{};
    pub const up: Vec3 = .{ .y = 1 };

    pub inline fn new(x: f32, y: f32, z: f32) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }
    pub inline fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }
    pub inline fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }
    pub inline fn scale(a: Vec3, s: f32) Vec3 {
        return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
    }
    pub inline fn mulv(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x * b.x, .y = a.y * b.y, .z = a.z * b.z };
    }
    pub inline fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }
    pub inline fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{
            .x = a.y * b.z - a.z * b.y,
            .y = a.z * b.x - a.x * b.z,
            .z = a.x * b.y - a.y * b.x,
        };
    }
    pub inline fn len(a: Vec3) f32 {
        return @sqrt(a.dot(a));
    }
    pub inline fn lenXZ(a: Vec3) f32 {
        return @sqrt(a.x * a.x + a.z * a.z);
    }
    pub fn norm(a: Vec3) Vec3 {
        const l = a.len();
        if (l < 1e-8) return .zero;
        return a.scale(1.0 / l);
    }
    pub inline fn lerp(a: Vec3, b: Vec3, t: f32) Vec3 {
        return a.add(b.sub(a).scale(t));
    }
    pub inline fn dist(a: Vec3, b: Vec3) f32 {
        return a.sub(b).len();
    }
};

pub const Vec4 = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 0,

    pub inline fn new(x: f32, y: f32, z: f32, w: f32) Vec4 {
        return .{ .x = x, .y = y, .z = z, .w = w };
    }
};

pub const Mat4 = extern struct {
    m: [16]f32,

    pub const identity: Mat4 = .{ .m = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } };

    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        var r: Mat4 = undefined;
        for (0..4) |c| {
            for (0..4) |row| {
                var s: f32 = 0;
                for (0..4) |k| s += a.m[k * 4 + row] * b.m[c * 4 + k];
                r.m[c * 4 + row] = s;
            }
        }
        return r;
    }

    pub fn persp(fovy_deg: f32, aspect: f32, near: f32, far: f32) Mat4 {
        const t = @tan(fovy_deg * std.math.pi / 360.0);
        var r: Mat4 = .{ .m = @splat(0) };
        r.m[0] = 1.0 / (t * aspect);
        r.m[5] = 1.0 / t;
        r.m[10] = (far + near) / (near - far);
        r.m[11] = -1.0;
        r.m[14] = (2.0 * far * near) / (near - far);
        return r;
    }

    /// Perspective projection. `zero_one` = clip depth in [0,1] (Metal/D3D),
    /// otherwise [-1,1] (OpenGL).
    pub fn perspective(fovy_deg: f32, aspect: f32, near: f32, far: f32, zero_one: bool) Mat4 {
        if (!zero_one) return persp(fovy_deg, aspect, near, far);
        const t = @tan(fovy_deg * std.math.pi / 360.0);
        var r: Mat4 = .{ .m = @splat(0) };
        r.m[0] = 1.0 / (t * aspect);
        r.m[5] = 1.0 / t;
        r.m[10] = far / (near - far);
        r.m[11] = -1.0;
        r.m[14] = (far * near) / (near - far);
        return r;
    }

    pub fn ortho(l: f32, r_: f32, b: f32, t: f32, n: f32, f: f32, zero_one: bool) Mat4 {
        var r: Mat4 = identity;
        r.m[0] = 2 / (r_ - l);
        r.m[5] = 2 / (t - b);
        r.m[12] = -(r_ + l) / (r_ - l);
        r.m[13] = -(t + b) / (t - b);
        if (zero_one) {
            r.m[10] = -1 / (f - n);
            r.m[14] = -n / (f - n);
        } else {
            r.m[10] = -2 / (f - n);
            r.m[14] = -(f + n) / (f - n);
        }
        return r;
    }

    pub fn lookat(eye: Vec3, center: Vec3, up: Vec3) Mat4 {
        const f = center.sub(eye).norm();
        const s = f.cross(up).norm();
        const u = s.cross(f);
        return .{ .m = .{
            s.x,         u.x,         -f.x,       0,
            s.y,         u.y,         -f.y,       0,
            s.z,         u.z,         -f.z,       0,
            -s.dot(eye), -u.dot(eye), f.dot(eye), 1,
        } };
    }

    pub fn translate(t: Vec3) Mat4 {
        var r = identity;
        r.m[12] = t.x;
        r.m[13] = t.y;
        r.m[14] = t.z;
        return r;
    }

    pub fn scaling(s: Vec3) Mat4 {
        var r = identity;
        r.m[0] = s.x;
        r.m[5] = s.y;
        r.m[10] = s.z;
        return r;
    }

    pub fn rotY(a: f32) Mat4 {
        const c = @cos(a);
        const s = @sin(a);
        var r = identity;
        r.m[0] = c;
        r.m[2] = -s;
        r.m[8] = s;
        r.m[10] = c;
        return r;
    }

    pub fn rotX(a: f32) Mat4 {
        const c = @cos(a);
        const s = @sin(a);
        var r = identity;
        r.m[5] = c;
        r.m[6] = s;
        r.m[9] = -s;
        r.m[10] = c;
        return r;
    }

    pub fn rotZ(a: f32) Mat4 {
        const c = @cos(a);
        const s = @sin(a);
        var r = identity;
        r.m[0] = c;
        r.m[1] = s;
        r.m[4] = -s;
        r.m[5] = c;
        return r;
    }

    /// Matrix whose columns are the given basis vectors and translation.
    pub fn basis(x: Vec3, y: Vec3, z: Vec3, t: Vec3) Mat4 {
        return .{ .m = .{
            x.x, x.y, x.z, 0,
            y.x, y.y, y.z, 0,
            z.x, z.y, z.z, 0,
            t.x, t.y, t.z, 1,
        } };
    }

    pub fn mulPoint(a: Mat4, p: Vec3) Vec3 {
        return .{
            .x = a.m[0] * p.x + a.m[4] * p.y + a.m[8] * p.z + a.m[12],
            .y = a.m[1] * p.x + a.m[5] * p.y + a.m[9] * p.z + a.m[13],
            .z = a.m[2] * p.x + a.m[6] * p.y + a.m[10] * p.z + a.m[14],
        };
    }
};

/// Forward vector for a yaw/pitch view. yaw=0 looks down -Z, positive yaw turns right (+X).
pub fn dirFromAngles(yaw: f32, pitch: f32) Vec3 {
    const cp = @cos(pitch);
    return .{ .x = @sin(yaw) * cp, .y = @sin(pitch), .z = -@cos(yaw) * cp };
}

pub fn rightFromYaw(yaw: f32) Vec3 {
    return .{ .x = @cos(yaw), .y = 0, .z = @sin(yaw) };
}

pub fn yawFromDir(d: Vec3) f32 {
    return std.math.atan2(d.x, -d.z);
}

pub fn pitchFromDir(d: Vec3) f32 {
    return std.math.atan2(d.y, d.lenXZ());
}

/// Wrap angle to [-pi, pi].
pub fn wrapAngle(a: f32) f32 {
    var r = a;
    while (r > std.math.pi) r -= 2 * std.math.pi;
    while (r < -std.math.pi) r += 2 * std.math.pi;
    return r;
}

pub fn approach(cur: f32, target: f32, max_step: f32) f32 {
    const d = target - cur;
    if (@abs(d) <= max_step) return target;
    return cur + std.math.sign(d) * max_step;
}

pub fn clamp(v: f32, lo: f32, hi: f32) f32 {
    return @max(lo, @min(hi, v));
}

pub const Aabb = struct {
    min: Vec3,
    max: Vec3,

    pub fn center(b: Aabb) Vec3 {
        return b.min.add(b.max).scale(0.5);
    }
    pub fn size(b: Aabb) Vec3 {
        return b.max.sub(b.min);
    }
    pub fn overlaps(a: Aabb, b: Aabb) bool {
        return a.min.x < b.max.x and a.max.x > b.min.x and
            a.min.y < b.max.y and a.max.y > b.min.y and
            a.min.z < b.max.z and a.max.z > b.min.z;
    }

    /// Slab ray test. Returns entry distance and hit normal, or null.
    pub fn raycast(b: Aabb, o: Vec3, d: Vec3, max_t: f32) ?RayHit {
        var tmin: f32 = 0;
        var tmax: f32 = max_t;
        var n: Vec3 = .zero;
        const os = [3]f32{ o.x, o.y, o.z };
        const ds = [3]f32{ d.x, d.y, d.z };
        const mins = [3]f32{ b.min.x, b.min.y, b.min.z };
        const maxs = [3]f32{ b.max.x, b.max.y, b.max.z };
        inline for (0..3) |i| {
            if (@abs(ds[i]) < 1e-9) {
                if (os[i] < mins[i] or os[i] > maxs[i]) return null;
            } else {
                const inv = 1.0 / ds[i];
                var t1 = (mins[i] - os[i]) * inv;
                var t2 = (maxs[i] - os[i]) * inv;
                var sgn: f32 = -1;
                if (t1 > t2) {
                    const tmp = t1;
                    t1 = t2;
                    t2 = tmp;
                    sgn = 1;
                }
                if (t1 > tmin) {
                    tmin = t1;
                    n = .zero;
                    switch (i) {
                        0 => n.x = sgn,
                        1 => n.y = sgn,
                        else => n.z = sgn,
                    }
                }
                tmax = @min(tmax, t2);
                if (tmin > tmax) return null;
            }
        }
        return .{ .t = tmin, .normal = n };
    }
};

pub const RayHit = struct {
    t: f32,
    normal: Vec3,
};

/// Ray vs sphere; returns entry distance (0 if origin inside) or null.
pub fn raySphere(o: Vec3, d: Vec3, c: Vec3, r: f32, max_t: f32) ?f32 {
    const oc = o.sub(c);
    const b = oc.dot(d);
    const cc = oc.dot(oc) - r * r;
    if (cc <= 0) return 0;
    const disc = b * b - cc;
    if (disc < 0) return null;
    const t = -b - @sqrt(disc);
    if (t < 0 or t > max_t) return null;
    return t;
}

/// Shortest distance between a segment [a,b] and a point is inside sphere test.
pub fn segmentHitsSphere(a: Vec3, b: Vec3, c: Vec3, r: f32) bool {
    const ab = b.sub(a);
    const l = ab.len();
    if (l < 1e-6) return a.dist(c) < r;
    return raySphere(a, ab.scale(1.0 / l), c, r, l) != null;
}

test "mat4 identity mul" {
    const a = Mat4.translate(.{ .x = 1, .y = 2, .z = 3 });
    const r = Mat4.mul(Mat4.identity, a);
    try std.testing.expectEqual(a.m, r.m);
}

test "aabb raycast" {
    const b: Aabb = .{ .min = .{ .x = -1, .y = -1, .z = -1 }, .max = .{ .x = 1, .y = 1, .z = 1 } };
    const h = b.raycast(.{ .z = 5 }, .{ .z = -1 }, 100).?;
    try std.testing.expectApproxEqAbs(@as(f32, 4), h.t, 1e-5);
    try std.testing.expectEqual(@as(f32, 1), h.normal.z);
}

test "angles" {
    const d = dirFromAngles(std.math.pi / 2.0, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 1), d.x, 1e-5);
    try std.testing.expectApproxEqAbs(std.math.pi / 2.0, yawFromDir(d), 1e-5);
}
