//! WebSocket listener for the game server: browsers can't send UDP, so
//! online play goes over WebSockets (TLS is nginx's job in front of it).
//! Each binary message is one game packet, exactly as it would be over UDP.
//!
//! Every connection has a reader thread and a writer thread. The game loop
//! never blocks on a socket: it takes messages from `poll` and hands
//! packets to `send`, which only queues them. A client that falls behind
//! loses its oldest queued packets, the same as UDP loss, instead of
//! stalling the tick.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const http = std.http;

const log = std.log.scoped(.ws);

pub const MAX_CONNS = 96;
const OUTBOX = 64;
const INBOX = 1024;
pub const MAX_MSG = 4096;

/// A connection id: slot in the low byte, the slot's generation above it,
/// so an id from a closed connection never matches its successor.
pub const ConnId = u32;

pub const Kind = enum(u8) {
    /// a binary message: one game packet
    packet,
    /// a text message (sign-in)
    text,
    /// the connection is gone
    closed,
};

pub const Message = struct {
    from: ConnId,
    kind: Kind,
    data: []u8,
};

const Item = struct {
    from: ConnId,
    kind: Kind,
    len: u16,
    data: [MAX_MSG]u8,
};

const Out = struct {
    len: u16,
    text: bool,
    data: [MAX_MSG]u8,
};

const Conn = struct {
    gen: u24 = 0,
    used: bool = false,
    open: bool = false,
    closing: bool = false,
    stream: net.Stream = undefined,
    /// guarded by Hub.mutex
    out: [OUTBOX]Out = undefined,
    out_head: usize = 0,
    out_len: usize = 0,
    cond: Io.Condition = .init,
};

pub const Hub = struct {
    io: Io,
    listener: net.Server,
    mutex: Io.Mutex = .init,
    conns: [MAX_CONNS]Conn = @splat(.{}),
    inbox: [INBOX]Item = undefined,
    in_head: usize = 0,
    in_len: usize = 0,
    dropped: u64 = 0,

    /// `h` must stay at a fixed address (it's shared with the threads).
    pub fn start(h: *Hub, io: Io, addr: net.IpAddress) !void {
        h.* = .{ .io = io, .listener = try addr.listen(io, .{ .reuse_address = true }) };
        const t = try std.Thread.spawn(.{}, acceptLoop, .{h});
        t.detach();
    }

    pub fn port(h: *const Hub) u16 {
        return h.listener.socket.address.getPort();
    }

    /// The next message, if any. `buf` receives its bytes.
    pub fn poll(h: *Hub, buf: []u8) ?Message {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.in_len == 0) return null;
        const it = &h.inbox[h.in_head];
        h.in_head = (h.in_head + 1) % INBOX;
        h.in_len -= 1;
        const n = @min(it.len, buf.len);
        @memcpy(buf[0..n], it.data[0..n]);
        return .{ .from = it.from, .kind = it.kind, .data = buf[0..n] };
    }

    /// Queue a packet for a connection (dropped if it's gone).
    pub fn send(h: *Hub, to: ConnId, data: []const u8) void {
        h.queue(to, data, false);
    }

    pub fn sendText(h: *Hub, to: ConnId, data: []const u8) void {
        h.queue(to, data, true);
    }

    fn queue(h: *Hub, to: ConnId, data: []const u8, text: bool) void {
        if (data.len > MAX_MSG) return;
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        const c = h.lookup(to) orelse return;
        if (!c.open) return;
        if (c.out_len == OUTBOX) {
            // falling behind: lose the oldest, like a lost datagram
            c.out_head = (c.out_head + 1) % OUTBOX;
            c.out_len -= 1;
        }
        const o = &c.out[(c.out_head + c.out_len) % OUTBOX];
        o.len = @intCast(data.len);
        o.text = text;
        @memcpy(o.data[0..data.len], data);
        c.out_len += 1;
        c.cond.signal(h.io);
    }

    /// Close a connection (the game dropped its client).
    pub fn close(h: *Hub, id: ConnId) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        const c = h.lookup(id) orelse return;
        h.beginClose(c);
    }

    fn beginClose(h: *Hub, c: *Conn) void {
        if (c.closing) return;
        c.closing = true;
        c.stream.shutdown(h.io, .both) catch {};
        c.cond.broadcast(h.io);
    }

    fn lookup(h: *Hub, id: ConnId) ?*Conn {
        const c = &h.conns[id & 0xff];
        if (!c.used or c.gen != @as(u24, @truncate(id >> 8))) return null;
        return c;
    }

    fn idOf(h: *Hub, c: *Conn) ConnId {
        const slot: u32 = @intCast((@intFromPtr(c) - @intFromPtr(&h.conns[0])) / @sizeOf(Conn));
        return (@as(u32, c.gen) << 8) | slot;
    }

    fn push(h: *Hub, from: ConnId, kind: Kind, data: []const u8) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.in_len == INBOX) {
            h.dropped += 1;
            return;
        }
        const it = &h.inbox[(h.in_head + h.in_len) % INBOX];
        it.from = from;
        it.kind = kind;
        it.len = @intCast(@min(data.len, MAX_MSG));
        @memcpy(it.data[0..it.len], data[0..it.len]);
        h.in_len += 1;
    }

    fn acceptLoop(h: *Hub) void {
        while (true) {
            const stream = h.listener.accept(h.io) catch |e| {
                log.warn("accept: {t}", .{e});
                std.Io.sleep(h.io, .fromMilliseconds(100), .awake) catch {};
                continue;
            };
            const c = blk: {
                h.mutex.lockUncancelable(h.io);
                defer h.mutex.unlock(h.io);
                for (&h.conns) |*c| {
                    if (c.used) continue;
                    c.gen +%= 1;
                    c.used = true;
                    c.open = false;
                    c.closing = false;
                    c.stream = stream;
                    c.out_head = 0;
                    c.out_len = 0;
                    break :blk c;
                }
                break :blk null;
            } orelse {
                stream.close(h.io);
                continue;
            };
            const t = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, serve, .{ h, c }) catch {
                h.release(c);
                continue;
            };
            t.detach();
        }
    }

    fn release(h: *Hub, c: *Conn) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        c.stream.close(h.io);
        c.used = false;
        c.open = false;
    }

    /// Reader thread: the HTTP upgrade, then messages until it closes.
    fn serve(h: *Hub, c: *Conn) void {
        var rbuf: [MAX_MSG + 64]u8 = undefined;
        var wbuf: [MAX_MSG + 64]u8 = undefined;
        var reader = c.stream.reader(h.io, &rbuf);
        var writer = c.stream.writer(h.io, &wbuf);
        var server = http.Server.init(&reader.interface, &writer.interface);
        const id = h.idOf(c);

        var req = server.receiveHead() catch {
            h.release(c);
            return;
        };
        const key = switch (req.upgradeRequested()) {
            .websocket => |k| k,
            else => null,
        };
        if (key == null) {
            // anything that isn't the game: a health check
            const ok = std.mem.eql(u8, req.head.target, "/health");
            req.respond(if (ok) "ok\n" else "zigrant game server: connect with a WebSocket at /play\n", .{
                .status = if (ok) .ok else .not_found,
                .keep_alive = false,
            }) catch {};
            h.release(c);
            return;
        }
        if (!std.mem.eql(u8, req.head.target, "/play")) {
            req.respond("not found\n", .{ .status = .not_found, .keep_alive = false }) catch {};
            h.release(c);
            return;
        }
        var ws = req.respondWebSocket(.{ .key = key.? }) catch {
            h.release(c);
            return;
        };
        ws.flush() catch {
            h.release(c);
            return;
        };
        {
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            c.open = true;
        }
        const wt = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, writeLoop, .{ h, c, &ws }) catch {
            h.release(c);
            return;
        };

        while (true) {
            const msg = ws.readSmallMessage() catch break;
            switch (msg.opcode) {
                .binary => h.push(id, .packet, msg.data),
                .text => h.push(id, .text, msg.data),
                else => {},
            }
        }

        {
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            c.open = false;
            h.beginClose(c);
        }
        wt.join();
        h.push(id, .closed, "");
        h.release(c);
    }

    /// Writer thread: sends queued packets until the connection closes.
    fn writeLoop(h: *Hub, c: *Conn, ws: *http.Server.WebSocket) void {
        var buf: Out = undefined;
        while (true) {
            {
                h.mutex.lockUncancelable(h.io);
                defer h.mutex.unlock(h.io);
                while (c.out_len == 0 and !c.closing) c.cond.waitUncancelable(h.io, &h.mutex);
                if (c.closing) return;
                buf = c.out[c.out_head];
                c.out_head = (c.out_head + 1) % OUTBOX;
                c.out_len -= 1;
            }
            ws.writeMessage(buf.data[0..buf.len], if (buf.text) .text else .binary) catch {
                h.mutex.lockUncancelable(h.io);
                defer h.mutex.unlock(h.io);
                h.beginClose(c);
                return;
            };
        }
    }
};
