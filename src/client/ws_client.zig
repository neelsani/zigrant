//! WebSocket client for online play (wss://host[:port]/play). One binary
//! message per game packet, so it slots in where the UDP socket would be.
//!
//! Native: a background thread connects (DNS, TCP, TLS with the system's
//! root certificates, the HTTP upgrade) and then reads messages into a
//! queue; `send` writes from the caller's thread. Browser: the page's own
//! WebSocket, through web/net.js. Same API either way.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const is_web = builtin.os.tag == .emscripten;

pub const State = enum(u8) { connecting, open, closed, failed };
pub const Kind = enum(u8) { packet, text };
pub const Message = struct { kind: Kind, data: []u8 };

pub const MAX_MSG = 4096;

pub const WsClient = if (is_web) WebWs else NativeWs;

// ---------------------------------------------------------------------------
// browser

extern fn zigrant_ws_open(url: [*]const u8, len: usize) i32;
extern fn zigrant_ws_state(h: i32) i32;
extern fn zigrant_ws_send(h: i32, data: [*]const u8, len: usize, text: i32) void;
extern fn zigrant_ws_recv(h: i32, buf: [*]u8, cap: usize, kind: *i32) i32;
extern fn zigrant_ws_close(h: i32) void;

const WebWs = struct {
    h: i32 = -1,
    err_buf: [64]u8 = undefined,
    err_len: usize = 0,

    pub fn start(c: *WebWs, io: Io, url: []const u8) !void {
        _ = io;
        c.* = .{};
        c.h = zigrant_ws_open(url.ptr, url.len);
        if (c.h < 0) return error.ConnectFailed;
    }

    pub fn state(c: *WebWs) State {
        return switch (zigrant_ws_state(c.h)) {
            0 => .connecting,
            1 => .open,
            2 => .closed,
            else => .failed,
        };
    }

    pub fn errorText(c: *const WebWs) []const u8 {
        return c.err_buf[0..c.err_len];
    }

    pub fn send(c: *WebWs, data: []const u8) void {
        zigrant_ws_send(c.h, data.ptr, data.len, 0);
    }

    pub fn sendText(c: *WebWs, data: []const u8) void {
        zigrant_ws_send(c.h, data.ptr, data.len, 1);
    }

    pub fn poll(c: *WebWs, buf: []u8) ?Message {
        var kind: i32 = 0;
        const n = zigrant_ws_recv(c.h, buf.ptr, buf.len, &kind);
        if (n < 0) return null;
        return .{ .kind = if (kind == 1) .text else .packet, .data = buf[0..@intCast(n)] };
    }

    pub fn close(c: *WebWs) void {
        if (c.h >= 0) zigrant_ws_close(c.h);
        c.h = -1;
    }
};

// ---------------------------------------------------------------------------
// native

const INBOX = 256;

const NativeWs = struct {
    io: Io,
    url_buf: [256]u8 = undefined,
    url_len: usize = 0,
    st: std.atomic.Value(State) = .init(.connecting),
    err_buf: [96]u8 = undefined,
    err_len: usize = 0,

    mutex: Io.Mutex = .init,
    inbox: [INBOX]struct { kind: Kind, len: u16, data: [MAX_MSG]u8 } = undefined,
    in_head: usize = 0,
    in_len: usize = 0,

    /// writes come from the game thread and (pongs) the reader thread
    wmutex: Io.Mutex = .init,
    out: ?*Io.Writer = null,
    /// over TLS: flushing the TLS writer only encrypts into the socket
    /// writer's buffer, which needs its own flush to go out
    use_tls: bool = false,
    thread: ?std.Thread = null,
    stream: ?Io.net.Stream = null,

    // connection state, owned by the reader thread
    stream_r: Io.net.Stream.Reader = undefined,
    stream_w: Io.net.Stream.Writer = undefined,
    tls: std.crypto.tls.Client = undefined,
    bundle: std.crypto.Certificate.Bundle = .empty,
    bundle_lock: Io.RwLock = .init,
    sock_rbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    sock_wbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    tls_rbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,
    tls_wbuf: [std.crypto.tls.Client.min_buffer_len]u8 = undefined,

    const gpa = std.heap.page_allocator;

    /// `c` must stay at a fixed address until `close`.
    pub fn start(c: *NativeWs, io: Io, url: []const u8) !void {
        c.* = .{ .io = io };
        if (url.len > c.url_buf.len) return error.UrlTooLong;
        @memcpy(c.url_buf[0..url.len], url);
        c.url_len = url.len;
        c.thread = try std.Thread.spawn(.{}, run, .{c});
    }

    pub fn state(c: *NativeWs) State {
        return c.st.load(.acquire);
    }

    pub fn errorText(c: *const NativeWs) []const u8 {
        return c.err_buf[0..c.err_len];
    }

    pub fn send(c: *NativeWs, data: []const u8) void {
        c.writeFrame(.binary, data);
    }

    pub fn sendText(c: *NativeWs, data: []const u8) void {
        c.writeFrame(.text, data);
    }

    pub fn poll(c: *NativeWs, buf: []u8) ?Message {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.in_len == 0) return null;
        const it = &c.inbox[c.in_head];
        c.in_head = (c.in_head + 1) % INBOX;
        c.in_len -= 1;
        const n = @min(it.len, buf.len);
        @memcpy(buf[0..n], it.data[0..n]);
        return .{ .kind = it.kind, .data = buf[0..n] };
    }

    pub fn close(c: *NativeWs) void {
        if (c.state() == .open) c.writeFrame(.close, "");
        c.st.store(.closed, .release);
        if (c.stream) |s| s.shutdown(c.io, .both) catch {};
        if (c.thread) |t| t.join();
        c.thread = null;
        if (c.stream) |s| s.close(c.io);
        c.stream = null;
        c.bundle.deinit(gpa);
    }

    const Op = enum(u4) { text = 1, binary = 2, close = 8, ping = 9, pong = 10 };

    /// Client frames are masked (RFC 6455).
    fn writeFrame(c: *NativeWs, op: Op, data: []const u8) void {
        if (c.state() != .open) return;
        c.wmutex.lockUncancelable(c.io);
        defer c.wmutex.unlock(c.io);
        const w = c.out orelse return;
        var hdr: [14]u8 = undefined;
        var n: usize = 2;
        hdr[0] = 0x80 | @as(u8, @intFromEnum(op));
        if (data.len < 126) {
            hdr[1] = 0x80 | @as(u8, @intCast(data.len));
        } else if (data.len <= 0xffff) {
            hdr[1] = 0x80 | 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(data.len), .big);
            n = 4;
        } else return;
        var mask: [4]u8 = undefined;
        c.io.random(&mask);
        @memcpy(hdr[n..][0..4], &mask);
        n += 4;
        var masked: [MAX_MSG]u8 = undefined;
        if (data.len > masked.len) return;
        for (data, 0..) |b, i| masked[i] = b ^ mask[i % 4];
        w.writeAll(hdr[0..n]) catch return c.fail("send failed");
        w.writeAll(masked[0..data.len]) catch return c.fail("send failed");
        w.flush() catch return c.fail("send failed");
        if (c.use_tls) c.stream_w.interface.flush() catch return c.fail("send failed");
    }

    fn fail(c: *NativeWs, why: []const u8) void {
        if (c.state() == .closed) return;
        c.err_len = @min(why.len, c.err_buf.len);
        @memcpy(c.err_buf[0..c.err_len], why[0..c.err_len]);
        c.st.store(.failed, .release);
        std.log.warn("server connection: {s}", .{c.err_buf[0..c.err_len]});
        std.log.warn("server connection: {s}", .{c.err_buf[0..c.err_len]});
    }

    fn push(c: *NativeWs, kind: Kind, data: []const u8) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.in_len == INBOX) return; // the game isn't keeping up: drop
        const it = &c.inbox[(c.in_head + c.in_len) % INBOX];
        it.kind = kind;
        it.len = @intCast(@min(data.len, MAX_MSG));
        @memcpy(it.data[0..it.len], data[0..it.len]);
        c.in_len += 1;
    }

    const Url = struct { tls: bool, host: []const u8, port: u16, path: []const u8 };

    fn parseUrl(url: []const u8) ?Url {
        var rest = url;
        var tls = true;
        if (std.mem.startsWith(u8, rest, "wss://")) {
            rest = rest[6..];
        } else if (std.mem.startsWith(u8, rest, "ws://")) {
            rest = rest[5..];
            tls = false;
        } else return null;
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const hostport = rest[0..slash];
        const path = if (slash < rest.len) rest[slash..] else "/";
        var host = hostport;
        var port: u16 = if (tls) 443 else 80;
        if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |colon| {
            host = hostport[0..colon];
            port = std.fmt.parseInt(u16, hostport[colon + 1 ..], 10) catch return null;
        }
        if (host.len == 0) return null;
        return .{ .tls = tls, .host = host, .port = port, .path = path };
    }

    fn run(c: *NativeWs) void {
        c.connectAndRead() catch |e| {
            var b: [96]u8 = undefined;
            c.fail(std.fmt.bufPrint(&b, "{t}", .{e}) catch "connection failed");
        };
        if (c.state() == .open) c.st.store(.closed, .release);
    }

    fn connectAndRead(c: *NativeWs) !void {
        const io = c.io;
        const url = parseUrl(c.url_buf[0..c.url_len]) orelse return error.BadUrl;
        const host = try Io.net.HostName.init(url.host);
        const stream = try host.connect(io, url.port, .{ .mode = .stream });
        c.stream = stream;
        if (c.state() == .closed) return;
        c.stream_r = stream.reader(io, &c.sock_rbuf);
        c.stream_w = stream.writer(io, &c.sock_wbuf);
        var in: *Io.Reader = &c.stream_r.interface;
        var out: *Io.Writer = &c.stream_w.interface;
        if (url.tls) {
            const now = Io.Clock.real.now(io);
            c.bundle.rescan(gpa, io, now) catch return error.NoRootCertificates;
            var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
            io.random(&entropy);
            c.tls = try std.crypto.tls.Client.init(in, out, .{
                .host = .{ .explicit = url.host },
                .ca = .{ .bundle = .{ .gpa = gpa, .io = io, .lock = &c.bundle_lock, .bundle = &c.bundle } },
                .read_buffer = &c.tls_rbuf,
                .write_buffer = &c.tls_wbuf,
                .entropy = &entropy,
                .realtime_now = now,
            });
            in = &c.tls.reader;
            out = &c.tls.writer;
            c.use_tls = true;
        }

        // the upgrade
        var key_raw: [16]u8 = undefined;
        io.random(&key_raw);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &key_raw);
        try out.print("GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\nUser-Agent: zigrant\r\n\r\n", .{ url.path, url.host, &key });
        try out.flush();
        if (c.use_tls) try c.stream_w.interface.flush();
        const status = try in.takeDelimiterInclusive('\n');
        if (std.mem.indexOf(u8, status, " 101") == null) return error.UpgradeRefused;
        while (true) {
            const line = try in.takeDelimiterInclusive('\n');
            if (std.mem.trim(u8, line, "\r\n").len == 0) break;
        }
        {
            c.wmutex.lockUncancelable(io);
            defer c.wmutex.unlock(io);
            c.out = out;
        }
        c.st.store(.open, .release);

        // messages (from the server: never masked, never fragmented here)
        while (c.state() == .open) {
            const h = try in.takeArray(2);
            const op: u4 = @truncate(h[0]);
            var len: usize = h[1] & 0x7f;
            if (len == 126) len = try in.takeInt(u16, .big) else if (len == 127) return error.MessageTooBig;
            if (len > MAX_MSG) return error.MessageTooBig;
            const payload = try in.take(len);
            switch (op) {
                1 => c.push(.text, payload),
                2 => c.push(.packet, payload),
                8 => return,
                9 => {
                    var copy: [125]u8 = undefined;
                    const n = @min(payload.len, copy.len);
                    @memcpy(copy[0..n], payload[0..n]);
                    c.writeFrame(.pong, copy[0..n]);
                },
                else => {},
            }
        }
    }
};
