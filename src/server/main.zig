//! zigrant-server: headless dedicated server.
//!
//!   zigrant-server [--port 27015] [--difficulty easy|normal|hard] [--local]
const std = @import("std");
const shared = @import("shared");
const server = @import("server.zig");

const log = std.log.scoped(.server);

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var opts: server.Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--port") and i + 1 < args.len) {
            i += 1;
            opts.port = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, a, "--difficulty") and i + 1 < args.len) {
            i += 1;
            opts.difficulty = std.meta.stringToEnum(shared.game.Difficulty, args[i]) orelse {
                log.err("unknown difficulty '{s}'", .{args[i]});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, a, "--local")) {
            opts.local_only = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print("usage: zigrant-server [--port N] [--difficulty easy|normal|hard] [--local]\n", .{});
            return;
        } else {
            log.err("unknown argument '{s}'", .{a});
            return error.InvalidArgument;
        }
    }
    opts.seed = @truncate(@as(u128, @bitCast(@as(i128, udpNow(init.io)))));

    const srv = try arena.create(server.Server);
    try srv.init(init.io, opts);
    defer srv.deinit();
    log.info("listening on UDP port {d} ({d} Hz tick, difficulty {s})", .{ srv.port(), shared.game.TICK_RATE, @tagName(opts.difficulty) });

    var stop: std.atomic.Value(bool) = .init(false);
    srv.run(&stop);
}

fn udpNow(io: std.Io) i96 {
    return shared.net.udp.nowNs(io);
}
