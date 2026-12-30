//! End-to-end networking tests: a real server and client talking over
//! loopback UDP in one process, stepped deterministically.
const std = @import("std");
const shared = @import("shared");
const server_lib = @import("server");
const NetClient = @import("net_client.zig").NetClient;
const game = shared.game;
const udp = shared.net.udp;

const Harness = struct {
    threaded: std.Io.Threaded,
    srv: server_lib.Server,
    cl: NetClient,

    fn init(h: *Harness) !void {
        h.threaded = .init(std.testing.allocator, .{});
        const io = h.threaded.io();
        try h.srv.init(io, .{ .port = 0, .local_only = true, .seed = 99 });
        try h.cl.init(io, .{ .udp = udp.loopback(h.srv.port()) }, "Tester", false);
    }

    fn deinit(h: *Harness) void {
        h.cl.deinit();
        h.srv.deinit();
        h.threaded.deinit();
    }

    /// One server tick plus one client frame of 1/128 s.
    fn step(h: *Harness, cmd: game.Cmd) void {
        h.srv.pumpPackets();
        h.srv.tick();
        // tiny sleep so loopback packets are delivered
        h.threaded.io().sleep(.fromNanoseconds(50 * std.time.ns_per_us), .awake) catch {};
        h.cl.pump();
        const n = h.cl.ticksDue(1.0 / @as(f64, game.TICK_RATE));
        for (0..n) |_| _ = h.cl.tick(cmd);
        h.cl.interpolate(1.0 / 128.0);
    }
};

test "client connects, takes over an agent, and prediction matches the server" {
    const h = try std.testing.allocator.create(Harness);
    defer std.testing.allocator.destroy(h);
    try h.init();
    defer h.deinit();

    var steps: usize = 0;
    while (steps < 400 and !h.cl.have_snapshot) : (steps += 1) h.step(.{});
    try std.testing.expect(h.cl.state == .connected);
    try std.testing.expect(h.cl.have_snapshot);
    const me = h.cl.agent;
    try std.testing.expectEqual(game.Controller.human, h.srv.mainRoom().g.agents[me].controller);
    try std.testing.expectEqualStrings("Tester", h.srv.mainRoom().g.agents[me].name());

    // wait for the buy phase to end, then walk forward for a while
    while (h.srv.mainRoom().g.phase == .buy) h.step(.{ .yaw = h.cl.pred.yaw });
    const yaw = h.cl.pred.yaw;
    for (0..256) |_| h.step(.{ .forward = 1, .yaw = yaw });
    // settle: stop and let acks catch up
    for (0..64) |_| h.step(.{ .yaw = yaw });

    const server_pos = h.srv.mainRoom().g.agents[me].pos;
    const pred_pos = h.cl.pred.pos;
    try std.testing.expect(server_pos.dist(h.srv.mainRoom().g.agents[me].pos) < 1e-3);
    try std.testing.expect(pred_pos.dist(server_pos) < 0.05);
    try std.testing.expect(h.cl.world.tick > 0);
}

test "events are delivered reliably and in order" {
    const h = try std.testing.allocator.create(Harness);
    defer std.testing.allocator.destroy(h);
    try h.init();
    defer h.deinit();

    var last: u16 = 0;
    var got: usize = 0;
    for (0..game.TICK_RATE * 20) |_| {
        h.step(.{ .yaw = h.cl.pred.yaw });
        for (h.cl.takeEvents()) |e| {
            if (last != 0) try std.testing.expectEqual(if (last == 0xffff) @as(u16, 1) else last + 1, e.id);
            last = e.id;
            got += 1;
        }
    }
    try std.testing.expect(got > 10);
}
