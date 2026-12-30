//! zigrant-server: headless dedicated server.
//!
//!   zigrant-server [--port 27015] [--difficulty easy|normal|hard] [--local]
//!                  [--lobby [--rooms N] [--ws ADDR:PORT] [--no-udp] [--data DIR]]
//!
//! --data: sign-in with id.neels.dev and player records (rank, XP, match
//! history) kept in DIR.
//!
//! Plain: one match that every client joins, over UDP. --lobby: many
//! matches made on demand (quick play, private rooms with codes); --ws
//! also takes WebSocket clients (browsers) on a TCP address, meant to sit
//! behind a TLS proxy that forwards wss://.../play to it.
const std = @import("std");
const shared = @import("shared");
const server = @import("server.zig");

const log = std.log.scoped(.server);

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var opts: server.Options = .{};
    var sim_n: u32 = 0;
    var sim_mmr: [2]f32 = .{ 1000, 1000 };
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
        } else if (std.mem.eql(u8, a, "--lobby")) {
            opts.lobby = true;
        } else if (std.mem.eql(u8, a, "--rooms") and i + 1 < args.len) {
            i += 1;
            opts.max_rooms = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, a, "--ws") and i + 1 < args.len) {
            i += 1;
            opts.ws_addr = shared.net.udp.parseAddress(args[i], 8080) catch {
                log.err("bad --ws address '{s}' (want IP:PORT)", .{args[i]});
                return error.InvalidArgument;
            };
        } else if (std.mem.eql(u8, a, "--data") and i + 1 < args.len) {
            i += 1;
            opts.data_dir = args[i];
        } else if (std.mem.eql(u8, a, "--sim") and i + 1 < args.len) {
            i += 1;
            sim_n = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--sim-mmr") and i + 2 < args.len) {
            sim_mmr = .{ try std.fmt.parseFloat(f32, args[i + 1]), try std.fmt.parseFloat(f32, args[i + 2]) };
            i += 2;
        } else if (std.mem.eql(u8, a, "--no-udp")) {
            opts.no_udp = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            std.debug.print(
                \\usage: zigrant-server [--port N] [--difficulty easy|normal|hard] [--local]
                \\                      [--lobby [--rooms N] [--ws IP:PORT] [--no-udp] [--data DIR]]
                \\       zigrant-server --sim N [--sim-mmr SQUAD0 SQUAD1]   bot-vs-bot matches, stats
                \\
            , .{});
            return;
        } else {
            log.err("unknown argument '{s}'", .{a});
            return error.InvalidArgument;
        }
    }
    opts.seed = @truncate(@as(u128, @bitCast(@as(i128, udpNow(init.io)))));
    if (sim_n > 0) {
        // bot-vs-bot matches, no network: how the bots play
        shared.sim.report(sim_n, .{ .seed = opts.seed, .mmr = sim_mmr });
        return;
    }

    const srv = try arena.create(server.Server);
    try srv.init(init.io, opts);
    defer srv.deinit();
    if (srv.port() != 0) log.info("listening on UDP port {d} ({d} Hz tick, difficulty {s})", .{ srv.port(), shared.game.TICK_RATE, @tagName(opts.difficulty) });
    if (srv.wsPort() != 0) log.info("WebSocket clients on TCP port {d} (/play)", .{srv.wsPort()});
    if (opts.lobby) log.info("lobby: up to {d} rooms", .{opts.max_rooms});
    if (opts.data_dir) |d| log.info("player records in {s}", .{d});

    var stop: std.atomic.Value(bool) = .init(false);
    srv.run(&stop);
}

fn udpNow(io: std.Io) i96 {
    return shared.net.udp.nowNs(io);
}
