//! Code shared by the client and the dedicated server (no graphics).
pub const math = @import("math.zig");
pub const map = @import("map.zig");
pub const weapons = @import("weapons.zig");
pub const skins = @import("skins.zig");
pub const progress = @import("progress.zig");
pub const game = @import("game.zig");
pub const bots = @import("bots.zig");
pub const sim = @import("sim.zig");
pub const trainer = @import("trainer.zig");
pub const net = struct {
    pub const wire = @import("net/wire.zig");
    pub const udp = @import("net/udp.zig");
    pub const protocol = @import("net/protocol.zig");
};

test {
    _ = math;
    _ = map;
    _ = game;
    _ = progress;
    _ = trainer;
    _ = net.wire;
    _ = net.protocol;
}

/// Allocator for big one-off buffers. In the browser this must be the C
/// allocator: Zig's page allocator grows wasm memory behind Emscripten's
/// malloc, and the two heaps end up overlapping.
pub const heap = if (@import("builtin").os.tag == .emscripten) @import("std").heap.c_allocator else @import("std").heap.page_allocator;
