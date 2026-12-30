//! Thin non-blocking UDP wrapper over `std.Io.net`.
//!
//! In the browser (wasm32-emscripten) there are no UDP sockets, so `Socket`
//! is an in-memory loopback instead: client and server run in the same
//! page, and packets go through per-port queues. Same API either way.
const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;

pub const Address = net.IpAddress;

pub const is_web = builtin.os.tag == .emscripten;

pub const Socket = if (is_web) MemSocket else NetSocket;

/// In-process datagram "network" for the web build.
const MemSocket = struct {
    io: std.Io,
    slot: usize,
    address: Address,

    const MAX_PORTS = 4;
    const QLEN = 256;
    const MAX_LEN = 1500;
    const Datagram = struct { from: u16, len: u16, data: [MAX_LEN]u8 };
    const Queue = struct {
        port: u16 = 0, // 0 = slot free
        head: usize = 0,
        len: usize = 0,
        items: [QLEN]Datagram = undefined,
    };
    var queues: [MAX_PORTS]Queue = @splat(.{});
    var next_port: u16 = 40000;

    pub fn open(io: std.Io, bind_addr: Address) !MemSocket {
        var p = bind_addr.getPort();
        if (p == 0) {
            p = next_port;
            next_port +%= 1;
            if (next_port < 40000) next_port = 40000;
        }
        for (&queues, 0..) |*q, i| {
            if (q.port == p) return error.AddressInUse;
            if (q.port == 0) {
                q.* = .{ .port = p };
                return .{ .io = io, .slot = i, .address = loopback(p) };
            }
        }
        return error.SystemResources;
    }

    pub fn close(s: *MemSocket) void {
        queues[s.slot].port = 0;
    }

    pub fn localPort(s: *const MemSocket) u16 {
        return s.address.getPort();
    }

    pub fn send(s: *MemSocket, to: *const Address, data: []const u8) void {
        if (data.len > MAX_LEN) return;
        const dst = to.getPort();
        for (&queues) |*q| {
            if (q.port != dst or q.port == 0) continue;
            if (q.len == QLEN) return; // full: dropped, like UDP
            const d = &q.items[(q.head + q.len) % QLEN];
            d.from = s.address.getPort();
            d.len = @intCast(data.len);
            @memcpy(d.data[0..data.len], data);
            q.len += 1;
            return;
        }
    }

    pub const Packet = struct {
        from: Address,
        data: []u8,
    };

    pub fn poll(s: *MemSocket, buf: []u8) ?Packet {
        const q = &queues[s.slot];
        if (q.len == 0) return null;
        const d = &q.items[q.head];
        q.head = (q.head + 1) % QLEN;
        q.len -= 1;
        const n = @min(d.len, buf.len);
        @memcpy(buf[0..n], d.data[0..n]);
        return .{ .from = loopback(d.from), .data = buf[0..n] };
    }

    /// No blocking in the browser: same as `poll`.
    pub fn pollTimeout(s: *MemSocket, buf: []u8, ns: i96) ?Packet {
        _ = ns;
        return s.poll(buf);
    }
};

const NetSocket = struct {
    io: std.Io,
    sock: net.Socket,

    pub fn open(io: std.Io, bind_addr: Address) !NetSocket {
        const s = try bind_addr.bind(io, .{ .mode = .dgram, .protocol = .udp });
        return .{ .io = io, .sock = s };
    }

    pub fn close(s: *NetSocket) void {
        s.sock.close(s.io);
    }

    pub fn localPort(s: *const NetSocket) u16 {
        return s.sock.address.getPort();
    }

    /// Best-effort send; UDP errors are dropped like lost packets.
    pub fn send(s: *NetSocket, to: *const Address, data: []const u8) void {
        s.sock.send(s.io, to, data) catch {};
    }

    pub const Packet = struct {
        from: Address,
        data: []u8,
    };

    /// Returns a packet if one is queued, without blocking.
    pub fn poll(s: *NetSocket, buf: []u8) ?Packet {
        return s.pollTimeout(buf, 0);
    }

    /// Waits up to `ns` nanoseconds for a packet.
    pub fn pollTimeout(s: *NetSocket, buf: []u8, ns: i96) ?Packet {
        const msg = s.sock.receiveTimeout(s.io, buf, .{ .duration = .{
            .raw = .fromNanoseconds(ns),
            .clock = .awake,
        } }) catch return null;
        return .{ .from = msg.from, .data = msg.data };
    }
};

pub fn parseAddress(text: []const u8, default_port: u16) !Address {
    if (std.mem.lastIndexOfScalar(u8, text, ':')) |colon| {
        const port = try std.fmt.parseInt(u16, text[colon + 1 ..], 10);
        return Address.parse(text[0..colon], port);
    }
    return Address.parse(text, default_port);
}

pub fn loopback(port: u16) Address {
    return .{ .ip4 = net.Ip4Address.loopback(port) };
}

pub fn any(port: u16) Address {
    return .{ .ip4 = net.Ip4Address.unspecified(port) };
}

extern "c" fn emscripten_get_now() f64;

pub fn nowNs(io: std.Io) i96 {
    if (is_web) return @intFromFloat(emscripten_get_now() * std.time.ns_per_ms);
    return std.Io.Clock.awake.now(io).nanoseconds;
}
