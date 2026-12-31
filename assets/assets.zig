//! Embedded game assets. See CREDITS.md for sources and licenses.
pub const mannequin_glb = @embedFile("characters/mannequin.glb");


const builtin = @import("builtin");

/// The sculpted art (agents and first-person weapons) is embedded in the
/// desktop binary. The web build fetches it at startup instead: every file
/// a static host serves has a size cap (Cloudflare: 25 MiB), and the wasm
/// would pass it with the art inside. The files install next to the page,
/// under `art/` (see build.zig).
pub const embed_art = builtin.os.tag != .emscripten;

fn art(comptime path: []const u8) ?[]const u8 {
    return if (embed_art) @embedFile(path) else null;
}

/// Sculpted agents (tools/agentgen), in roster order: the path under
/// assets/ (and under art/ on the web), and the bytes when embedded.
pub const agent_files = [_][]const u8{
    "characters/agents/kestrel.glb",
    "characters/agents/moth.glb",
    "characters/agents/basalt.glb",
    "characters/agents/juniper.glb",
    "characters/agents/wren.glb",
    "characters/agents/vex.glb",
    "characters/agents/cinder.glb",
    "characters/agents/halcyon.glb",
    "characters/agents/rook.glb",
    "characters/agents/sable.glb",
};
pub const agent_glbs = blk: {
    var out: [agent_files.len]?[]const u8 = undefined;
    for (agent_files, 0..) |f, i| out[i] = art(f);
    break :blk out;
};

/// Sculpted first-person weapons (tools/agentgen/props.py), by weapon id.
pub const prop_names = [_][]const u8{ "sting", "halberd", "vesper", "breaker", "longshot", "mason", "mistral", "thresher", "needle", "rumble", "talon", "wasp", "whisper", "brawler", "pinch", "hornet", "sentry", "lancer", "vulture", "torrent", "blade" };
pub const prop_glbs = blk: {
    var out: [prop_names.len]?[]const u8 = undefined;
    for (prop_names, 0..) |n, i| out[i] = art("props/" ++ n ++ ".glb");
    break :blk out;
};


pub const Material = struct {
    albedo: []const u8,
    normal: []const u8,
    rough: []const u8,
    /// real-world size of one texture repeat, metres
    size_m: f32,
};

/// Layers of the world material texture arrays, in shader layer order:
/// plaster, tiles, wood, metal, concrete.
pub const materials = [_]Material{
    .{ .albedo = @embedFile("textures/white_plaster_rough_01_Diffuse.jpg"), .normal = @embedFile("textures/white_plaster_rough_01_nor_gl.jpg"), .rough = @embedFile("textures/white_plaster_rough_01_Rough.jpg"), .size_m = 1.6 }, // plaster
    .{ .albedo = @embedFile("textures/stone_tiles_Diffuse.jpg"), .normal = @embedFile("textures/stone_tiles_nor_gl.jpg"), .rough = @embedFile("textures/stone_tiles_Rough.jpg"), .size_m = 3.17 }, // tiles
    .{ .albedo = @embedFile("textures/brown_planks_03_Diffuse.jpg"), .normal = @embedFile("textures/brown_planks_03_nor_gl.jpg"), .rough = @embedFile("textures/brown_planks_03_Rough.jpg"), .size_m = 1.0 }, // wood
    .{ .albedo = @embedFile("textures/corrugated_iron_02_Diffuse.jpg"), .normal = @embedFile("textures/corrugated_iron_02_nor_gl.jpg"), .rough = @embedFile("textures/corrugated_iron_02_Rough.jpg"), .size_m = 2.7 }, // metal
    .{ .albedo = @embedFile("textures/square_concrete_pavers_Diffuse.jpg"), .normal = @embedFile("textures/square_concrete_pavers_nor_gl.jpg"), .rough = @embedFile("textures/square_concrete_pavers_Rough.jpg"), .size_m = 1.8 }, // concrete
};
