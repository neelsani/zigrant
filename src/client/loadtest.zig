//! zigrant-load: many headless clients against a lobby server, to see how
//! much it takes. Each room gets one client that creates it and others that
//! join by its code; every client lets the server's bot AI play its agent
//! (autopilot), so the server does exactly the work real players cause.
//!
//!   zigrant-load --server wss://host:port/play [--rooms 4] [--per-room 10]
//!                [--seconds 60] [--ramp 2]
//!
//! Prints, every 5 s: clients connected, snapshots received per second per
//! client (64 when the server keeps up), and round-trip times.
const std = @import("std");
const shared = @import("shared");
const NetClient = @import("net_client.zig").NetClient;
const proto = shared.net.protocol;
const game = shared.game;

const MAX = 200;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var url: []const u8 = "";
    var rooms: usize = 4;
    var per_room: usize = 10;
    var seconds: f64 = 60;
    var ramp: f64 = 2;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const v = if (i + 1 < args.len) args[i + 1] else "";
        if (std.mem.eql(u8, a, "--server")) {
            url = v;
        } else if (std.mem.eql(u8, a, "--rooms")) {
            rooms = try std.fmt.parseInt(usize, v, 10);
        } else if (std.mem.eql(u8, a, "--per-room")) {
            per_room = try std.fmt.parseInt(usize, v, 10);
        } else if (std.mem.eql(u8, a, "--seconds")) {
            seconds = try std.fmt.parseFloat(f64, v);
        } else if (std.mem.eql(u8, a, "--ramp")) {
            ramp = try std.fmt.parseFloat(f64, v);
        } else {
            std.debug.print("usage: zigrant-load --server wss://HOST:PORT/play [--rooms N] [--per-room N] [--seconds S] [--ramp S]\n", .{});
            return error.InvalidArgument;
        }
        i += 1;
    }
    if (url.len == 0) return error.InvalidArgument;
    per_room = @min(per_room, game.MAX_AGENTS);
    const total = @min(rooms * per_room, MAX);

    const clients = try arena.alloc(NetClient, total);
    var started: usize = 0;
    var codes: [64][proto.ROOM_CODE_LEN]u8 = undefined;
    var have_code: [64]bool = @splat(false);
    var names: [MAX][16]u8 = undefined;
    var last_snaps: [MAX]u64 = @splat(0);
    var snaps: [MAX]u64 = @splat(0);
    var last_tick: [MAX]u32 = @splat(0);

    const t_start = shared.net.udp.nowNs(io);
    var next_report: f64 = 5;
    var last_report: f64 = 0;
    const dt: f64 = 1.0 / @as(f64, game.TICK_RATE);
    var t_prev = t_start;
    while (true) {
        const now = shared.net.udp.nowNs(io);
        const t: f64 = @as(f64, @floatFromInt(now - t_start)) / std.time.ns_per_s;
        if (t > seconds) break;
        const frame: f64 = @as(f64, @floatFromInt(now - t_prev)) / std.time.ns_per_s;
        t_prev = now;

        // start clients: room creators first, joiners once their code is known
        while (started < total and t >= @as(f64, @floatFromInt(started)) * ramp / @as(f64, @floatFromInt(@max(total, 1)))) {
            const room = started / per_room;
            const first = started % per_room == 0;
            if (!first and !have_code[room]) break;
            const name = try std.fmt.bufPrint(&names[started], "load{d}", .{started});
            const choice: @import("net_client.zig").RoomChoice = if (first) .{ .request = .create } else .{ .request = .join, .code = &codes[room] };
            try clients[started].initRoom(io, .{ .ws = url }, name, true, choice);
            started += 1;
        }

        for (clients[0..started], 0..) |*c, ci| {
            c.pump();
            const n = c.ticksDue(frame);
            for (0..n) |_| _ = c.tick(.{ .yaw = c.pred.yaw, .pitch = c.pred.pitch });
            if (c.have_snapshot and c.world.tick != last_tick[ci]) {
                last_tick[ci] = c.world.tick;
                snaps[ci] += 1;
            }
            const room = ci / per_room;
            if (ci % per_room == 0 and !have_code[room] and c.state == .connected and c.accepted.room_len > 0) {
                @memcpy(&codes[room], c.accepted.room[0..proto.ROOM_CODE_LEN]);
                have_code[room] = true;
                std.debug.print("room {d}: {s}\n", .{ room, codes[room] });
            }
        }

        if (t >= next_report) {
            report(clients[0..started], &snaps, &last_snaps, t - last_report, t);
            last_report = t;
            next_report += 5;
        }
        io.sleep(.fromNanoseconds(@intFromFloat(dt * 0.5 * std.time.ns_per_s)), .awake) catch {};
    }
    for (clients[0..started]) |*c| c.deinit();
}

fn report(clients: []NetClient, snaps: []u64, last: []u64, span: f64, t: f64) void {
    var connected: usize = 0;
    var rejected: usize = 0;
    var rate_sum: f64 = 0;
    var rate_min: f64 = 1e9;
    var rtt_sum: f64 = 0;
    var rtt_max: f64 = 0;
    for (clients, 0..) |*c, i| {
        switch (c.state) {
            .connected => {},
            .rejected => {
                rejected += 1;
                continue;
            },
            else => continue,
        }
        connected += 1;
        const rate = @as(f64, @floatFromInt(snaps[i] - last[i])) / span;
        last[i] = snaps[i];
        rate_sum += rate;
        rate_min = @min(rate_min, rate);
        rtt_sum += c.rtt_ms;
        rtt_max = @max(rtt_max, c.rtt_ms);
    }
    const n: f64 = @floatFromInt(@max(connected, 1));
    std.debug.print("{d:>4.0}s  {d}/{d} connected ({d} rejected)  snapshots/s avg {d:.1} min {d:.1}  rtt avg {d:.0} ms max {d:.0}\n", .{
        t, connected, clients.len, rejected, rate_sum / n, if (connected == 0) 0 else rate_min, rtt_sum / n, rtt_max,
    });
}
