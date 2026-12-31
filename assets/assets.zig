//! Embedded game assets. See CREDITS.md for sources and licenses.
pub const mannequin_glb = @embedFile("characters/mannequin.glb");

/// Sculpted first-person props (tools/agentgen/props.py): gun and hands in gun space.
pub const prop_sting = @embedFile("props/sting.glb");
pub const prop_halberd = @embedFile("props/halberd.glb");
pub const prop_vesper = @embedFile("props/vesper.glb");
pub const prop_breaker = @embedFile("props/breaker.glb");
pub const prop_longshot = @embedFile("props/longshot.glb");
pub const prop_mason = @embedFile("props/mason.glb");
pub const prop_mistral = @embedFile("props/mistral.glb");
pub const prop_thresher = @embedFile("props/thresher.glb");
pub const prop_needle = @embedFile("props/needle.glb");
pub const prop_rumble = @embedFile("props/rumble.glb");
pub const prop_talon = @embedFile("props/talon.glb");
pub const prop_wasp = @embedFile("props/wasp.glb");
pub const prop_whisper = @embedFile("props/whisper.glb");
pub const prop_brawler = @embedFile("props/brawler.glb");
pub const prop_pinch = @embedFile("props/pinch.glb");
pub const prop_hornet = @embedFile("props/hornet.glb");
pub const prop_sentry = @embedFile("props/sentry.glb");
pub const prop_lancer = @embedFile("props/lancer.glb");
pub const prop_vulture = @embedFile("props/vulture.glb");
pub const prop_torrent = @embedFile("props/torrent.glb");
pub const prop_blade = @embedFile("props/blade.glb");

/// Sculpted agents (tools/agentgen), in roster order; null where an agent
/// has not been generated yet (it falls back to the mannequin and gear).
pub const agent_glbs = [_]?[]const u8{
    @embedFile("characters/agents/kestrel.glb"),
    @embedFile("characters/agents/moth.glb"),
    @embedFile("characters/agents/basalt.glb"),
    @embedFile("characters/agents/juniper.glb"),
    @embedFile("characters/agents/wren.glb"),
    @embedFile("characters/agents/vex.glb"),
    @embedFile("characters/agents/cinder.glb"),
    @embedFile("characters/agents/halcyon.glb"),
    @embedFile("characters/agents/rook.glb"),
    @embedFile("characters/agents/sable.glb"),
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
