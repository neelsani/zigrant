//! Little-endian byte writer/reader with sticky error flags, so encoding
//! code can be written straight-line and checked once at the end.
const std = @import("std");

pub const Writer = struct {
    buf: []u8,
    len: usize = 0,
    overflow: bool = false,

    pub fn init(buf: []u8) Writer {
        return .{ .buf = buf };
    }

    pub fn remaining(w: *const Writer) usize {
        return w.buf.len - w.len;
    }

    pub fn bytes(w: *Writer, data: []const u8) void {
        if (w.overflow or w.remaining() < data.len) {
            w.overflow = true;
            return;
        }
        @memcpy(w.buf[w.len..][0..data.len], data);
        w.len += data.len;
    }

    pub fn int(w: *Writer, comptime T: type, v: T) void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .little);
        w.bytes(&tmp);
    }

    pub fn u8_(w: *Writer, v: u8) void {
        w.int(u8, v);
    }
    pub fn u16_(w: *Writer, v: u16) void {
        w.int(u16, v);
    }
    pub fn u32_(w: *Writer, v: u32) void {
        w.int(u32, v);
    }
    pub fn i16_(w: *Writer, v: i16) void {
        w.int(i16, v);
    }
    pub fn f32_(w: *Writer, v: f32) void {
        w.int(u32, @bitCast(v));
    }
    pub fn bool_(w: *Writer, v: bool) void {
        w.u8_(@intFromBool(v));
    }

    /// Quantize a float in [-range, range] to i16.
    pub fn qf16(w: *Writer, v: f32, range: f32) void {
        const c = std.math.clamp(v / range, -1.0, 1.0);
        w.i16_(@intFromFloat(@round(c * 32767.0)));
    }
    /// Quantize a float in [0, range] to u8.
    pub fn qu8(w: *Writer, v: f32, range: f32) void {
        const c = std.math.clamp(v / range, 0.0, 1.0);
        w.u8_(@intFromFloat(@round(c * 255.0)));
    }
    /// Angle in radians to u16.
    pub fn angle(w: *Writer, a: f32) void {
        const t = @mod(a, std.math.tau) / std.math.tau;
        w.u16_(@intFromFloat(@round(t * 65535.0)));
    }

    pub fn written(w: *const Writer) []const u8 {
        return w.buf[0..w.len];
    }
};

pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,
    err: bool = false,

    pub fn init(buf: []const u8) Reader {
        return .{ .buf = buf };
    }

    pub fn remaining(r: *const Reader) usize {
        return r.buf.len - r.pos;
    }

    pub fn bytes(r: *Reader, n: usize) []const u8 {
        if (r.err or r.remaining() < n) {
            r.err = true;
            return &.{};
        }
        const s = r.buf[r.pos..][0..n];
        r.pos += n;
        return s;
    }

    pub fn int(r: *Reader, comptime T: type) T {
        const s = r.bytes(@sizeOf(T));
        if (s.len != @sizeOf(T)) return 0;
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    pub fn u8_(r: *Reader) u8 {
        return r.int(u8);
    }
    pub fn u16_(r: *Reader) u16 {
        return r.int(u16);
    }
    pub fn u32_(r: *Reader) u32 {
        return r.int(u32);
    }
    pub fn i16_(r: *Reader) i16 {
        return r.int(i16);
    }
    pub fn f32_(r: *Reader) f32 {
        const v: f32 = @bitCast(r.int(u32));
        return if (std.math.isFinite(v)) v else 0;
    }
    pub fn bool_(r: *Reader) bool {
        return r.u8_() != 0;
    }
    pub fn qf16(r: *Reader, range: f32) f32 {
        return @as(f32, @floatFromInt(r.i16_())) / 32767.0 * range;
    }
    pub fn qu8(r: *Reader, range: f32) f32 {
        return @as(f32, @floatFromInt(r.u8_())) / 255.0 * range;
    }
    pub fn angle(r: *Reader) f32 {
        return @as(f32, @floatFromInt(r.u16_())) / 65535.0 * std.math.tau;
    }
};

test "roundtrip" {
    var buf: [64]u8 = undefined;
    var w = Writer.init(&buf);
    w.u32_(0xDEADBEEF);
    w.f32_(1.5);
    w.qf16(-3.25, 50);
    w.angle(1.0);
    var r = Reader.init(w.written());
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), r.u32_());
    try std.testing.expectEqual(@as(f32, 1.5), r.f32_());
    try std.testing.expectApproxEqAbs(@as(f32, -3.25), r.qf16(50), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), r.angle(), 0.001);
    try std.testing.expect(!r.err);
    _ = r.u8_();
    try std.testing.expect(r.err);
}
