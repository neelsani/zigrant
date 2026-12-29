//! Thin non-blocking UDP wrapper over `std.Io.net`.
const std = @import("std");
const net = std.Io.net;

pub const Address = net.IpAddress;

pub const Socket = struct {
    io: std.Io,
    sock: net.Socket,

    pub fn open(io: std.Io, bind_addr: Address) !Socket {
        const s = try bind_addr.bind(io, .{ .mode = .dgram, .protocol = .udp });
        return .{ .io = io, .sock = s };
    }

    pub fn close(s: *Socket) void {
        s.sock.close(s.io);
    }

    pub fn localPort(s: *const Socket) u16 {
        return s.sock.address.getPort();
    }

    /// Best-effort send; UDP errors are dropped like lost packets.
    pub fn send(s: *Socket, to: *const Address, data: []const u8) void {
        s.sock.send(s.io, to, data) catch {};
    }

    pub const Packet = struct {
        from: Address,
        data: []u8,
    };

    /// Returns a packet if one is queued, without blocking.
    pub fn poll(s: *Socket, buf: []u8) ?Packet {
        return s.pollTimeout(buf, 0);
    }

    /// Waits up to `ns` nanoseconds for a packet.
    pub fn pollTimeout(s: *Socket, buf: []u8, ns: i96) ?Packet {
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

pub fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}
