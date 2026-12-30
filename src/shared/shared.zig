//! Code shared by the client and the dedicated server (no graphics).
pub const math = @import("math.zig");
pub const map = @import("map.zig");
pub const weapons = @import("weapons.zig");
pub const skins = @import("skins.zig");
pub const game = @import("game.zig");
pub const bots = @import("bots.zig");
pub const net = struct {
    pub const wire = @import("net/wire.zig");
    pub const udp = @import("net/udp.zig");
    pub const protocol = @import("net/protocol.zig");
};

test {
    _ = math;
    _ = map;
    _ = game;
    _ = net.wire;
    _ = net.protocol;
}
