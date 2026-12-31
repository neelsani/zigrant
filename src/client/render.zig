//! HDR forward renderer.
//!
//! Frame: sun shadow map -> HDR MSAA pass (sky, level, operators, smoke,
//! additive FX, viewmodel) -> bloom down/up chain -> filmic composite into
//! the swapchain. The caller draws the HUD on top and ends the final pass.
const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const sapp = sokol.app;
const sglue = sokol.glue;
const shd = @import("shader");
const skins = @import("shared").skins;
const post = @import("post_shader");
const shared = @import("shared");
const mesh = @import("gfx/mesh.zig");
const level = @import("gfx/level.zig");
const models = @import("gfx/models.zig");
const gltf = @import("gfx/gltf.zig");
const character = @import("gfx/character.zig");
const agents = @import("gfx/agents.zig");
/// screenshot aid: which agent designs the title lineup shows
pub var agent_design_offset: usize = 0;
const assets = @import("assets");
const textures = @import("gfx/textures.zig");
const m = shared.math;
const mapmod = shared.map;
const game = shared.game;
const wpn = shared.weapons;

const Vec3 = m.Vec3;
const Vec4 = m.Vec4;
const Mat4 = m.Mat4;
const V = Vec3.new;

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

const HDR_FMT: sg.PixelFormat = .RGBA16F;
const MSAA = 4;
const SHADOW_SIZE = 4096;
const BLOOM_LEVELS = 6;
const NEAR: f32 = 0.05;
const FAR: f32 = 450;
const VIEWMODEL_FOV: f32 = 52;

// art direction: warm late-afternoon sun, clear sky, light haze
// Monolith: a low sun through high overcast, neutral and a little cool;
// long, sharp shadows; grey ground bounce
const SUN_DIR = V(-0.52, 0.46, 0.7);
const SUN_COL = [3]f32{ 2.75, 2.68, 2.58 };
const SKY_TOP = [3]f32{ 0.36, 0.45, 0.58 };
const SKY_HORIZON = [3]f32{ 0.76, 0.79, 0.83 };
const GROUND = [3]f32{ 0.33, 0.33, 0.34 };

fn v4(c: [3]f32, w: f32) Vec4 {
    return .{ .x = c[0], .y = c[1], .z = c[2], .w = w };
}
fn v4p(p: Vec3, w: f32) Vec4 {
    return .{ .x = p.x, .y = p.y, .z = p.z, .w = w };
}

const DynBuf = struct {
    vbuf: sg.Buffer = .{},
    ibuf: sg.Buffer = .{},
    count: u32 = 0,

    fn init(max_v: usize, max_i: usize, label: [*c]const u8) DynBuf {
        return .{
            .vbuf = sg.makeBuffer(.{ .usage = .{ .vertex_buffer = true, .write_transient = true }, .size = max_v * @sizeOf(mesh.Vertex), .label = label }),
            .ibuf = sg.makeBuffer(.{ .usage = .{ .index_buffer = true, .write_transient = true }, .size = max_i * @sizeOf(u32), .label = label }),
        };
    }

    fn upload(d: *DynBuf, b: *const mesh.Builder) void {
        d.count = @intCast(b.ni);
        if (b.ni == 0) return;
        sg.writeBufferTransient(.{ .src = .{ .data = sg.asRange(b.verts[0..b.nv]) }, .dst = .{ .buffer = d.vbuf }, .size = b.nv * @sizeOf(mesh.Vertex) });
        sg.writeBufferTransient(.{ .src = .{ .data = sg.asRange(b.idx[0..b.ni]) }, .dst = .{ .buffer = d.ibuf }, .size = b.ni * @sizeOf(u32) });
    }
};

const RenderTarget = struct {
    w: i32 = 0,
    h: i32 = 0,
    msaa: sg.Image = .{},
    depth: sg.Image = .{},
    resolve: sg.Image = .{},
    att_msaa: sg.View = .{},
    att_resolve: sg.View = .{},
    att_depth: sg.View = .{},
    tex: sg.View = .{},
};

const BloomLevel = struct {
    w: i32 = 0,
    h: i32 = 0,
    img: sg.Image = .{},
    att: sg.View = .{},
    tex: sg.View = .{},
};

// ---------------------------------------------------------------------------
// effects

const Tracer = struct { a: Vec3, b: Vec3, t: f32, player: bool, c: [3]f32 = .{ 1, 0.78, 0.42 } };
const Spark = struct { p: Vec3, v: Vec3, t: f32, life: f32, c: [3]f32 };
const Burst = struct { p: Vec3, t: f32, life: f32, kind: enum { explosion, flash, shatter, implode, nova }, c: [3]f32 = .{ 1, 1, 1 } };
const Light = struct { p: Vec3, c: [3]f32, r: f32 };
/// A spent case flying out of a gun's ejection port and bouncing on the
/// floor: tumbling about its own short axis, turned to `yaw`.
const Casing = struct {
    p: Vec3,
    v: Vec3,
    yaw: f32,
    spin: f32,
    ang: f32 = 0,
    t: f32 = 0,
    len: f32,
    rad: f32,
    shell: bool, // shotgun hull (red plastic) rather than brass
    bounces: u8 = 0,
    rest: bool = false,
};
/// The first-person gun's motion on top of its pose: recoil (pushed back,
/// tipped up, rolled), lag behind the mouse, and a dip on landing. Damped
/// springs, so it settles the way a held gun does.
const VmMotion = struct {
    back: f32 = 0,
    back_v: f32 = 0,
    pitch: f32 = 0,
    pitch_v: f32 = 0,
    roll: f32 = 0,
    roll_v: f32 = 0,
    dip: f32 = 0,
    dip_v: f32 = 0,
    sway_x: f32 = 0,
    sway_y: f32 = 0,
    last_yaw: f32 = 0,
    last_pitch: f32 = 0,
    last_muzzle: f32 = 0,
    /// melee swing: time left (s) and whether it is the heavy one
    swing_t: f32 = 0,
    swing_heavy: bool = false,
    fall: f32 = 0,
    on_ground: bool = true,
    shots: u32 = 0,
};
/// Where a case hit something, for its sound.
pub const Tink = struct { p: Vec3, shell: bool, loud: f32 };

var dyn_verts: [160_000]mesh.Vertex = undefined;
var skin_verts: [game.MAX_AGENTS * 9000]mesh.Vertex = undefined;
var rig_arena: std.heap.ArenaAllocator = .init(@import("shared").heap);
var dyn_idx: [320_000]u32 = undefined;

fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

/// One GPU-skinned agent this frame.
const SkinDraw = struct {
    mesh: mesh.GpuMesh,
    bones: [character.MAX_BONES]Mat4,
    team: [3]f32,
    outline: bool,
};

pub const Renderer = struct {
    zero_one: bool = false,
    origin_tl: bool = false,

    pip_world: sg.Pipeline = .{},
    pip_view: sg.Pipeline = .{},
    pip_alpha: sg.Pipeline = .{},
    pip_add: sg.Pipeline = .{},
    pip_shadow: sg.Pipeline = .{},
    pip_sky: sg.Pipeline = .{},
    pip_outline: sg.Pipeline = .{},
    /// skin slots holding a living enemy (drawn with an outline)
    skin_outline: [game.MAX_AGENTS]bool = @splat(false),
    pip_down: sg.Pipeline = .{},
    pip_up: sg.Pipeline = .{},
    pip_comp: sg.Pipeline = .{},

    shadow_img: sg.Image = .{},
    shadow_att: sg.View = .{},
    shadow_tex: sg.View = .{},
    shadow_smp: sg.Sampler = .{},
    lin_smp: sg.Sampler = .{},
    mats: textures.Arrays = undefined,

    rt: RenderTarget = .{},
    bloom: [BLOOM_LEVELS]BloomLevel = @splat(.{}),
    render_scale: f32 = 1,

    level: level.Level = undefined,
    sphere: mesh.GpuMesh = .{},
    dyn_agents: DynBuf = .{},
    dyn_view: DynBuf = .{},
    dyn_fx: DynBuf = .{},
    anims: [game.MAX_AGENTS]models.Anim = @splat(.{}),
    rig: ?character.Rig = null,
    rig_states: [game.MAX_AGENTS]character.State = @splat(.{}),
    skin_vbuf: sg.Buffer = .{},
    skin_ibuf: sg.Buffer = .{},
    skin_count: u32 = 0,
    /// sculpted agents on the GPU, per roster entry (null: not generated)
    agent_gpu: [agents.roster.len]?mesh.GpuMesh = @splat(null),
    pip_skinned: sg.Pipeline = .{},
    /// sculpted first-person props, drawn with the viewmodel frame
    vm_props: [wpn.COUNT]?mesh.GpuMesh = @splat(null),
    /// index count of each prop without its first-person hands
    prop_body: [wpn.COUNT]u32 = @splat(0),
    vm_prop: ?mesh.GpuMesh = null,
    /// sculpted weapons held by agents this frame (third person)
    held: [game.MAX_AGENTS]struct { mesh: mesh.GpuMesh, xf: Mat4 } = undefined,
    num_held: usize = 0,
    vm_frame: Mat4 = Mat4.identity,
    pip_shadow_skinned: sg.Pipeline = .{},
    pip_outline_skinned: sg.Pipeline = .{},
    skin_draws: [game.MAX_AGENTS]SkinDraw = undefined,
    num_skin_draws: usize = 0,
    muzzles: [game.MAX_AGENTS]Vec3 = @splat(Vec3.zero),

    tracers: [64]Tracer = undefined,
    num_tracers: usize = 0,
    sparks: [384]Spark = undefined,
    num_sparks: usize = 0,
    bursts: [16]Burst = undefined,
    num_bursts: usize = 0,
    lights: [8]Light = undefined,
    num_lights: usize = 0,
    casings: [96]Casing = undefined,
    num_casings: usize = 0,
    /// cases that hit the floor this frame, near the camera (main plays them)
    tinks: [8]Tink = undefined,
    num_tinks: usize = 0,
    vm: VmMotion = .{},
    map: *const mapmod.Map = undefined,
    seed: u32 = 0x9E3779B9,

    // per-frame
    vp: Mat4 = Mat4.identity,
    view_vp: Mat4 = Mat4.identity,
    light_vp: Mat4 = Mat4.identity,
    cam: Vec3 = .zero,
    fwd: Vec3 = .{ .z = -1 },
    fs: shd.FsParams = std.mem.zeroes(shd.FsParams),
    time: f32 = 0,
    frame_dt: f32 = 0,
    /// aim-down-sights blend for the first-person gun (0 hip .. 1 aimed)
    ads_k: f32 = 0,

    pub fn init(r: *Renderer, map: *const mapmod.Map) void {
        const backend = sg.queryBackend();
        r.zero_one = !(backend == .GLCORE or backend == .GLES3);
        r.map = map;
        r.origin_tl = sg.queryFeatures().origin_top_left;
        if (getenv("ZIGRANT_SCALE")) |s| {
            r.render_scale = m.clamp(std.fmt.parseFloat(f32, std.mem.span(s)) catch 1, 0.25, 2);
        }

        const world_shd = sg.makeShader(shd.worldShaderDesc(backend));
        const layout = mesh.layout(shd.ATTR_world_position, shd.ATTR_world_normal, shd.ATTR_world_color0, shd.ATTR_world_mat0);
        var hdr_colors: [8]sg.ColorTargetState = @splat(.{});
        hdr_colors[0].pixel_format = HDR_FMT;
        const hdr_depth: sg.DepthState = .{ .pixel_format = .DEPTH, .compare = .LESS_EQUAL, .write_enabled = true };

        r.pip_world = sg.makePipeline(.{
            .shader = world_shd,
            .layout = layout,
            .index_type = .UINT32,
            .depth = hdr_depth,
            .colors = hdr_colors,
            .cull_mode = .BACK,
            .face_winding = .CCW,
            .sample_count = MSAA,
            .label = "world",
        });
        r.pip_view = r.pip_world;

        // enemy outline (inverted hull, see world.glsl)
        {
            var ol: sg.VertexLayoutState = .{};
            ol.buffers[0].stride = @sizeOf(mesh.Vertex);
            ol.attrs[shd.ATTR_outline_position] = .{ .format = .FLOAT3, .offset = @offsetOf(mesh.Vertex, "pos") };
            ol.attrs[shd.ATTR_outline_normal] = .{ .format = .FLOAT3, .offset = @offsetOf(mesh.Vertex, "nrm") };
            r.pip_outline = sg.makePipeline(.{
                .shader = sg.makeShader(shd.outlineShaderDesc(backend)),
                .layout = ol,
                .index_type = .UINT32,
                .depth = .{ .pixel_format = .DEPTH, .compare = .LESS_EQUAL, .write_enabled = false },
                .colors = hdr_colors,
                .cull_mode = .FRONT,
                .face_winding = .CCW,
                .sample_count = MSAA,
                .label = "outline",
            });
        }

        var alpha_colors = hdr_colors;
        alpha_colors[0].blend = .{
            .enabled = true,
            .src_factor_rgb = .SRC_ALPHA,
            .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA,
            .src_factor_alpha = .ONE,
            .dst_factor_alpha = .ONE_MINUS_SRC_ALPHA,
        };
        r.pip_alpha = sg.makePipeline(.{
            .shader = world_shd,
            .layout = layout,
            .index_type = .UINT32,
            .depth = .{ .pixel_format = .DEPTH, .compare = .LESS_EQUAL, .write_enabled = false },
            .colors = alpha_colors,
            .cull_mode = .NONE,
            .sample_count = MSAA,
            .label = "alpha",
        });
        var add_colors = hdr_colors;
        add_colors[0].blend = .{
            .enabled = true,
            .src_factor_rgb = .SRC_ALPHA,
            .dst_factor_rgb = .ONE,
            .src_factor_alpha = .ZERO,
            .dst_factor_alpha = .ONE,
        };
        r.pip_add = sg.makePipeline(.{
            .shader = world_shd,
            .layout = layout,
            .index_type = .UINT32,
            .depth = .{ .pixel_format = .DEPTH, .compare = .LESS_EQUAL, .write_enabled = false },
            .colors = add_colors,
            .cull_mode = .NONE,
            .sample_count = MSAA,
            .label = "additive",
        });

        // GPU-skinned agents: lit, shadow and outline
        {
            const SV = mesh.SkinnedVertex;
            var sl: sg.VertexLayoutState = .{};
            sl.buffers[0].stride = @sizeOf(SV);
            sl.attrs[shd.ATTR_world_skinned_position] = .{ .format = .FLOAT3, .offset = @offsetOf(SV, "pos") };
            sl.attrs[shd.ATTR_world_skinned_normal] = .{ .format = .FLOAT3, .offset = @offsetOf(SV, "nrm") };
            sl.attrs[shd.ATTR_world_skinned_color0] = .{ .format = .UBYTE4N, .offset = @offsetOf(SV, "color") };
            sl.attrs[shd.ATTR_world_skinned_mat0] = .{ .format = .UBYTE4N, .offset = @offsetOf(SV, "mat") };
            sl.attrs[shd.ATTR_world_skinned_joints] = .{ .format = .UBYTE4N, .offset = @offsetOf(SV, "joints") };
            sl.attrs[shd.ATTR_world_skinned_weights] = .{ .format = .UBYTE4N, .offset = @offsetOf(SV, "weights") };
            r.pip_skinned = sg.makePipeline(.{
                .shader = sg.makeShader(shd.worldSkinnedShaderDesc(backend)),
                .layout = sl,
                .index_type = .UINT32,
                .depth = hdr_depth,
                .colors = hdr_colors,
                .cull_mode = .BACK,
                .face_winding = .CCW,
                .sample_count = MSAA,
                .label = "skinned",
            });
            var ss: sg.VertexLayoutState = .{};
            ss.buffers[0].stride = @sizeOf(SV);
            ss.attrs[shd.ATTR_shadow_skinned_position] = .{ .format = .FLOAT3, .offset = @offsetOf(SV, "pos") };
            ss.attrs[shd.ATTR_shadow_skinned_joints] = .{ .format = .UBYTE4N, .offset = @offsetOf(SV, "joints") };
            ss.attrs[shd.ATTR_shadow_skinned_weights] = .{ .format = .UBYTE4N, .offset = @offsetOf(SV, "weights") };
            r.pip_shadow_skinned = sg.makePipeline(.{
                .shader = sg.makeShader(shd.shadowSkinnedShaderDesc(backend)),
                .layout = ss,
                .index_type = .UINT32,
                .depth = .{ .pixel_format = .DEPTH, .compare = .LESS_EQUAL, .write_enabled = true },
                .colors = blk: {
                    var c: [8]sg.ColorTargetState = @splat(.{});
                    c[0].pixel_format = .NONE;
                    break :blk c;
                },
                .cull_mode = .FRONT,
                .face_winding = .CCW,
                .sample_count = 1,
                .label = "shadow-skinned",
            });
            var so: sg.VertexLayoutState = .{};
            so.buffers[0].stride = @sizeOf(SV);
            so.attrs[shd.ATTR_outline_skinned_position] = .{ .format = .FLOAT3, .offset = @offsetOf(SV, "pos") };
            so.attrs[shd.ATTR_outline_skinned_normal] = .{ .format = .FLOAT3, .offset = @offsetOf(SV, "nrm") };
            so.attrs[shd.ATTR_outline_skinned_joints] = .{ .format = .UBYTE4N, .offset = @offsetOf(SV, "joints") };
            so.attrs[shd.ATTR_outline_skinned_weights] = .{ .format = .UBYTE4N, .offset = @offsetOf(SV, "weights") };
            r.pip_outline_skinned = sg.makePipeline(.{
                .shader = sg.makeShader(shd.outlineSkinnedShaderDesc(backend)),
                .layout = so,
                .index_type = .UINT32,
                .depth = .{ .pixel_format = .DEPTH, .compare = .LESS_EQUAL, .write_enabled = false },
                .colors = hdr_colors,
                .cull_mode = .FRONT,
                .face_winding = .CCW,
                .sample_count = MSAA,
                .label = "outline-skinned",
            });
        }

        // shadow: depth only, front-face culling to avoid acne on lit faces
        var shadow_layout = sg.VertexLayoutState{};
        shadow_layout.buffers[0].stride = @sizeOf(mesh.Vertex);
        shadow_layout.attrs[shd.ATTR_shadow_position].format = .FLOAT3;
        r.pip_shadow = sg.makePipeline(.{
            .shader = sg.makeShader(shd.shadowShaderDesc(backend)),
            .layout = shadow_layout,
            .index_type = .UINT32,
            .depth = .{ .pixel_format = .DEPTH, .compare = .LESS_EQUAL, .write_enabled = true },
            .colors = blk: {
                var c: [8]sg.ColorTargetState = @splat(.{});
                c[0].pixel_format = .NONE;
                break :blk c;
            },
            // both faces: single-sided facade quads and open boxes would
            // otherwise leave gaps the sun leaks through (the slope bias in
            // shadowTerm keeps lit faces clean)
            .cull_mode = .NONE,
            .face_winding = .CCW,
            .sample_count = 1,
            .label = "shadow",
        });
        r.pip_sky = sg.makePipeline(.{
            .shader = sg.makeShader(shd.skyShaderDesc(backend)),
            .depth = .{ .pixel_format = .DEPTH, .compare = .ALWAYS, .write_enabled = false },
            .colors = hdr_colors,
            .sample_count = MSAA,
            .label = "sky",
        });

        var bloom_colors = hdr_colors;
        const no_depth: sg.DepthState = .{ .pixel_format = .NONE };
        r.pip_down = sg.makePipeline(.{
            .shader = sg.makeShader(post.downShaderDesc(backend)),
            .depth = no_depth,
            .colors = bloom_colors,
            .label = "bloom-down",
        });
        bloom_colors[0].blend = .{ .enabled = true, .src_factor_rgb = .ONE, .dst_factor_rgb = .ONE, .src_factor_alpha = .ONE, .dst_factor_alpha = .ONE };
        r.pip_up = sg.makePipeline(.{
            .shader = sg.makeShader(post.upShaderDesc(backend)),
            .depth = no_depth,
            .colors = bloom_colors,
            .label = "bloom-up",
        });
        r.pip_comp = sg.makePipeline(.{
            .shader = sg.makeShader(post.compositeShaderDesc(backend)),
            .label = "composite",
        });

        // shadow map
        r.shadow_img = sg.makeImage(.{
            .usage = .{ .depth_stencil_attachment = true },
            .width = SHADOW_SIZE,
            .height = SHADOW_SIZE,
            .pixel_format = .DEPTH,
            .sample_count = 1,
            .label = "shadow-map",
        });
        r.shadow_att = sg.makeView(.{ .depth_stencil_attachment = .{ .image = r.shadow_img } });
        r.shadow_tex = sg.makeView(.{ .texture = .{ .image = r.shadow_img } });
        r.shadow_smp = sg.makeSampler(.{
            .min_filter = .LINEAR,
            .mag_filter = .LINEAR,
            .wrap_u = .CLAMP_TO_EDGE,
            .wrap_v = .CLAMP_TO_EDGE,
            .compare = .LESS_EQUAL,
            .label = "shadow-cmp",
        });
        r.lin_smp = sg.makeSampler(.{
            .min_filter = .LINEAR,
            .mag_filter = .LINEAR,
            .wrap_u = .CLAMP_TO_EDGE,
            .wrap_v = .CLAMP_TO_EDGE,
            .label = "linear",
        });

        r.mats = textures.load() catch |e| std.debug.panic("material textures failed to load: {s}", .{@errorName(e)});
        r.level = level.build(map);
        {
            const S = struct {
                var verts: [2048]mesh.Vertex = undefined;
                var idx: [8192]u32 = undefined;
            };
            var b: mesh.Builder = .{ .verts = &S.verts, .idx = &S.idx };
            b.sphere(.zero, 1, .{ .color = .{ 1, 1, 1 }, .material = .painted }, 5);
            r.sphere = b.upload("sphere");
        }
        r.dyn_agents = DynBuf.init(110_000, 220_000, "dyn-agents");
        r.loadRig();
        r.dyn_view = DynBuf.init(20_000, 40_000, "dyn-view");
        r.dyn_fx = DynBuf.init(30_000, 60_000, "dyn-fx");
        r.ensureTargets();
    }

    fn loadRig(r: *Renderer) void {
        const model = gltf.load(rig_arena.allocator(), assets.mannequin_glb) catch |e| {
            std.log.err("character model failed to load ({s}); using procedural operators", .{@errorName(e)});
            return;
        };
        const rig = character.Rig.init(model) catch |e| {
            std.log.err("character rig unusable ({s}); using procedural operators", .{@errorName(e)});
            return;
        };
        if (rig.nverts > 9000) {
            std.log.err("character model too large ({d} verts)", .{rig.nverts});
            return;
        }
        // one index list per agent slot, offset to that slot's vertex range
        const idx = rig_arena.allocator().alloc(u32, rig.nidx * game.MAX_AGENTS) catch return;
        for (0..game.MAX_AGENTS) |slot| {
            for (rig.model.indices, 0..) |ix, i| idx[slot * rig.nidx + i] = ix + @as(u32, @intCast(slot * rig.nverts));
        }
        r.skin_ibuf = sg.makeBuffer(.{ .usage = .{ .index_buffer = true }, .data = sg.asRange(idx), .label = "skin-idx" });
        r.skin_vbuf = sg.makeBuffer(.{ .usage = .{ .vertex_buffer = true, .write_transient = true }, .size = rig.nverts * game.MAX_AGENTS * @sizeOf(mesh.Vertex), .label = "skin-verts" });
        std.log.info("character rig: {d} verts, {d} bones, {d} animations", .{ rig.nverts, rig.model.joints.len, rig.model.animations.len });
        r.rig = rig;
        for (assets.prop_glbs, 0..) |maybe, pi| if (maybe) |bytes| r.loadPropBytes(pi, bytes);
        for (assets.agent_glbs, 0..) |maybe, ai| if (maybe) |bytes| r.loadAgentBytes(ai, bytes);
    }

    /// Upload sculpted prop `pi` (index into assets.prop_names) from glb
    /// bytes: embedded at startup, or fetched later on the web. The bytes
    /// may be freed afterwards.
    pub fn loadPropBytes(r: *Renderer, pi: usize, bytes: []const u8) void {
        const name = assets.prop_names[pi];
        const wid = std.meta.stringToEnum(wpn.WeaponId, name) orelse {
            std.log.err("prop {s}: no such weapon", .{name});
            return;
        };
        const pm = gltf.loadPropMesh(rig_arena.allocator(), bytes) catch |e| {
            std.log.err("{s} prop failed to load ({s})", .{ name, @errorName(e) });
            return;
        };
        r.vm_props[@intFromEnum(wid)] = .{
            .vbuf = sg.makeBuffer(.{ .usage = .{ .vertex_buffer = true }, .data = sg.asRange(pm.verts), .label = "prop" }),
            .ibuf = sg.makeBuffer(.{ .usage = .{ .index_buffer = true }, .data = sg.asRange(pm.indices), .label = "prop-idx" }),
            .count = @intCast(pm.indices.len),
        };
        r.prop_body[@intFromEnum(wid)] = pm.body_count;
    }

    /// Upload sculpted agent `ai` (roster order) from glb bytes; until it
    /// arrives that agent is drawn with the mannequin and gear.
    pub fn loadAgentBytes(r: *Renderer, ai: usize, bytes: []const u8) void {
        const rig = r.rig orelse return;
        if (rig.model.joints.len > character.MAX_BONES) return;
        const am = gltf.loadAgentMesh(rig_arena.allocator(), bytes) catch |e| {
            std.log.err("agent {d} mesh failed to load ({s})", .{ ai, @errorName(e) });
            return;
        };
        r.agent_gpu[ai] = .{
            .vbuf = sg.makeBuffer(.{ .usage = .{ .vertex_buffer = true }, .data = sg.asRange(am.verts), .label = "agent-verts" }),
            .ibuf = sg.makeBuffer(.{ .usage = .{ .index_buffer = true }, .data = sg.asRange(am.indices), .label = "agent-idx" }),
            .count = @intCast(am.indices.len),
        };
        std.log.info("agent {s}: {d} verts, {d} tris", .{ agents.roster[ai].name, am.verts.len, am.indices.len / 3 });
    }

    /// The sculpted model for the weapon an agent holds, if it has one and
    /// no skin is equipped on it (skins are drawn by the box builder).
    fn heldProp(r: *const Renderer, a: *const game.Agent) ?mesh.GpuMesh {
        const wid = a.weapon();
        if (a.skins[@intFromEnum(wid)] != 0) return null;
        // a prop built before the hands were flagged has no gun-only range
        const body = r.prop_body[@intFromEnum(wid)];
        var pm = r.vm_props[@intFromEnum(wid)] orelse return null;
        if (body == 0 or body >= pm.count) return null;
        pm.count = body;
        return pm;
    }

    fn ensureTargets(r: *Renderer) void {
        const w: i32 = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(sapp.width())) * r.render_scale)));
        const h: i32 = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(sapp.height())) * r.render_scale)));
        if (w == r.rt.w and h == r.rt.h) return;
        if (r.rt.w != 0) {
            for ([_]sg.View{ r.rt.att_msaa, r.rt.att_resolve, r.rt.att_depth, r.rt.tex }) |v| sg.destroyView(v);
            for ([_]sg.Image{ r.rt.msaa, r.rt.depth, r.rt.resolve }) |i| sg.destroyImage(i);
            for (r.bloom) |bl| {
                sg.destroyView(bl.att);
                sg.destroyView(bl.tex);
                sg.destroyImage(bl.img);
            }
        }
        var rt: RenderTarget = .{ .w = w, .h = h };
        rt.msaa = sg.makeImage(.{ .usage = .{ .color_attachment = true }, .width = w, .height = h, .pixel_format = HDR_FMT, .sample_count = MSAA, .label = "hdr-msaa" });
        rt.depth = sg.makeImage(.{ .usage = .{ .depth_stencil_attachment = true }, .width = w, .height = h, .pixel_format = .DEPTH, .sample_count = MSAA, .label = "hdr-depth" });
        rt.resolve = sg.makeImage(.{ .usage = .{ .resolve_attachment = true }, .width = w, .height = h, .pixel_format = HDR_FMT, .sample_count = 1, .label = "hdr" });
        rt.att_msaa = sg.makeView(.{ .color_attachment = .{ .image = rt.msaa } });
        rt.att_resolve = sg.makeView(.{ .resolve_attachment = .{ .image = rt.resolve } });
        rt.att_depth = sg.makeView(.{ .depth_stencil_attachment = .{ .image = rt.depth } });
        rt.tex = sg.makeView(.{ .texture = .{ .image = rt.resolve } });
        r.rt = rt;
        var bw = w;
        var bh = h;
        for (&r.bloom) |*bl| {
            bw = @max(1, @divTrunc(bw, 2));
            bh = @max(1, @divTrunc(bh, 2));
            bl.w = bw;
            bl.h = bh;
            bl.img = sg.makeImage(.{ .usage = .{ .color_attachment = true }, .width = bw, .height = bh, .pixel_format = HDR_FMT, .sample_count = 1, .label = "bloom" });
            bl.att = sg.makeView(.{ .color_attachment = .{ .image = bl.img } });
            bl.tex = sg.makeView(.{ .texture = .{ .image = bl.img } });
        }
    }

    pub const View = struct {
        eye: Vec3,
        yaw: f32,
        pitch: f32,
        fov_y: f32,
        aspect: f32,
        viewer: ?u8, // agent index whose body is hidden (first-person)
        show_viewmodel: bool,
        bob: f32,
        my_team: game.Team,
        time: f32,
        /// enemy highlight colour (alpha 0 = off)
        outline_color: [4]f32 = .{ 1, 0.03, 0.03, 1 },
        /// gun inspect progress 0..1 (0 = not inspecting)
        inspect: f32 = 0,
        inspect_flourish: bool = false,
    };

    /// Advance effects; call once per frame before render().
    pub fn prepare(r: *Renderer, view: View, dt: f32) void {
        r.time = view.time;
        r.frame_dt = dt;
        var i: usize = 0;
        while (i < r.num_tracers) {
            r.tracers[i].t -= dt;
            if (r.tracers[i].t <= 0) {
                r.tracers[i] = r.tracers[r.num_tracers - 1];
                r.num_tracers -= 1;
            } else i += 1;
        }
        i = 0;
        while (i < r.num_sparks) {
            const s = &r.sparks[i];
            s.t -= dt;
            if (s.t <= 0) {
                r.sparks[i] = r.sparks[r.num_sparks - 1];
                r.num_sparks -= 1;
                continue;
            }
            s.v.y -= 9.5 * dt;
            s.v = s.v.scale(@exp(-1.5 * dt));
            s.p = s.p.add(s.v.scale(dt));
            if (s.p.y < 0.01) {
                s.p.y = 0.01;
                s.v.y = -s.v.y * 0.35;
            }
            i += 1;
        }
        r.num_tinks = 0;
        i = 0;
        while (i < r.num_casings) {
            if (!r.stepCasing(&r.casings[i], dt)) {
                r.casings[i] = r.casings[r.num_casings - 1];
                r.num_casings -= 1;
            } else i += 1;
        }
        i = 0;
        while (i < r.num_bursts) {
            r.bursts[i].t -= dt;
            if (r.bursts[i].t <= 0) {
                r.bursts[i] = r.bursts[r.num_bursts - 1];
                r.num_bursts -= 1;
            } else i += 1;
        }
    }

    // -----------------------------------------------------------------------

    fn applyVs(r: *Renderer, vp: Mat4, model: Mat4, tint: [4]f32) void {
        const vs: shd.VsParams = .{
            .vp = vp,
            .model = model,
            .light_vp = r.light_vp,
            .tint = .{ .x = tint[0], .y = tint[1], .z = tint[2], .w = tint[3] },
        };
        sg.applyUniforms(shd.UB_vs_params, sg.asRange(&vs));
    }

    fn applyFs(r: *Renderer, unlit: f32, gain: f32, alpha: f32, rim: f32) void {
        r.fs.misc = .{ .x = unlit, .y = gain, .z = alpha, .w = rim };
        sg.applyUniforms(shd.UB_fs_params, sg.asRange(&r.fs));
    }

    /// Thin outline around every visible living enemy, in the player's
    /// chosen highlight colour.
    fn drawOutlines(r: *Renderer, view: View) void {
        const rig = r.rig orelse return;
        if (view.outline_color[3] <= 0) return;
        sg.applyPipeline(r.pip_outline);
        var bind: sg.Bindings = .{};
        bind.vertex_buffers[0] = r.skin_vbuf;
        bind.index_buffer = r.skin_ibuf;
        sg.applyBindings(bind);
        // ~2.5 px at 1080p, scaled with resolution
        const w_px = @max(1.5, 2.5 * @as(f32, @floatFromInt(r.rt.h)) / 1080.0);
        const vs: shd.OutlineVsParams = .{
            .vp = r.vp,
            .px = .{ .x = 2 * w_px / @as(f32, @floatFromInt(r.rt.w)), .y = 2 * w_px / @as(f32, @floatFromInt(r.rt.h)) },
        };
        sg.applyUniforms(shd.UB_outline_vs_params, sg.asRange(&vs));
        const c = view.outline_color;
        const fs: shd.OutlineFsParams = .{ .outline_col = .{ .x = c[0], .y = c[1], .z = c[2], .w = 1 } };
        sg.applyUniforms(shd.UB_outline_fs_params, sg.asRange(&fs));
        const slots = r.skin_count / rig.nidx;
        for (r.skin_outline[0..slots], 0..) |on, slot| {
            if (on) sg.draw(@intCast(slot * rig.nidx), @intCast(rig.nidx), 1);
        }
    }

    /// GPU-skinned agents, then their outlines.
    fn drawSkinned(r: *Renderer, view: View) void {
        sg.applyPipeline(r.pip_skinned);
        r.applyFs(0, 6, 1, 0.6);
        for (r.skin_draws[0..r.num_skin_draws]) |*d| {
            const u: shd.SkinVsParams = .{
                .vp = r.vp,
                .light_vp = r.light_vp,
                .tint = .{ .x = 1, .y = 1, .z = 1, .w = 1 },
                .team = .{ .x = d.team[0], .y = d.team[1], .z = d.team[2], .w = 1 },
                .bones = d.bones,
            };
            sg.applyUniforms(shd.UB_skin_vs_params, sg.asRange(&u));
            sg.applyUniforms(shd.UB_fs_params, sg.asRange(&r.fs));
            r.bindMesh(d.mesh.vbuf, d.mesh.ibuf, true);
            sg.draw(0, d.mesh.count, 1);
        }
        if (view.outline_color[3] <= 0) return;
        sg.applyPipeline(r.pip_outline_skinned);
        const w_px = @max(1.5, 2.5 * @as(f32, @floatFromInt(r.rt.h)) / 1080.0);
        const px: m.Vec4 = .{ .x = 2 * w_px / @as(f32, @floatFromInt(r.rt.w)), .y = 2 * w_px / @as(f32, @floatFromInt(r.rt.h)) };
        const c = view.outline_color;
        const fs: shd.OutlineFsParams = .{ .outline_col = .{ .x = c[0], .y = c[1], .z = c[2], .w = 1 } };
        for (r.skin_draws[0..r.num_skin_draws]) |*d| {
            if (!d.outline) continue;
            const u: shd.SkinOutlineParams = .{ .vp = r.vp, .px = px, .cam = .{ .x = view.eye.x, .y = view.eye.y, .z = view.eye.z, .w = 0.05 }, .bones = d.bones };
            sg.applyUniforms(shd.UB_skin_outline_params, sg.asRange(&u));
            sg.applyUniforms(shd.UB_outline_fs_params, sg.asRange(&fs));
            var bind: sg.Bindings = .{};
            bind.vertex_buffers[0] = d.mesh.vbuf;
            bind.index_buffer = d.mesh.ibuf;
            sg.applyBindings(bind);
            sg.draw(0, d.mesh.count, 1);
        }
    }

    fn bindMesh(r: *Renderer, vb: sg.Buffer, ib: sg.Buffer, with_shadow: bool) void {
        var bind: sg.Bindings = .{};
        bind.vertex_buffers[0] = vb;
        bind.index_buffer = ib;
        if (with_shadow) {
            bind.views[shd.VIEW_shadow_map] = r.shadow_tex;
            bind.samplers[shd.SMP_shadow_smp] = r.shadow_smp;
            bind.views[shd.VIEW_mat_albedo] = r.mats.albedo;
            bind.views[shd.VIEW_mat_normal] = r.mats.normal;
            bind.samplers[shd.SMP_mat_smp] = r.mats.sampler;
        }
        sg.applyBindings(bind);
    }

    pub fn addLight(r: *Renderer, p: Vec3, c: [3]f32, radius: f32) void {
        if (r.num_lights >= r.lights.len) return;
        r.lights[r.num_lights] = .{ .p = p, .c = c, .r = radius };
        r.num_lights += 1;
    }

    /// Renders the whole 3D frame and leaves the swapchain pass open with
    /// the tonemapped image drawn, ready for HUD overlays.
    pub fn render(r: *Renderer, g: *const game.Game, view: View, dt: f32) void {
        r.ensureTargets();
        const aspect = @as(f32, @floatFromInt(r.rt.w)) / @as(f32, @floatFromInt(r.rt.h));

        // ---- camera + light matrices
        r.fwd = m.dirFromAngles(view.yaw, view.pitch);
        r.cam = view.eye;
        const viewm = Mat4.lookat(view.eye, view.eye.add(r.fwd), .up);
        r.vp = Mat4.perspective(view.fov_y, aspect, NEAR, FAR, r.zero_one).mul(viewm);
        var squash = Mat4.identity;
        squash.m[10] = 0.04;
        if (!r.zero_one) squash.m[14] = -0.96;
        r.view_vp = squash.mul(Mat4.perspective(VIEWMODEL_FOV, aspect, 0.01, 10, r.zero_one)).mul(viewm);
        const sun = SUN_DIR.norm();
        const light_view = Mat4.lookat(sun.scale(150), .zero, .up);
        r.light_vp = Mat4.ortho(-58, 58, -58, 58, 20, 300, r.zero_one).mul(light_view);

        // ---- build dynamic geometry
        r.num_lights = 0;
        r.buildAgents(g, view, dt);
        r.buildViewmodel(g, view);
        r.buildFx(g, view);

        // ---- fragment uniforms
        r.fs.cam_pos = v4p(view.eye, view.time);
        r.fs.sun_dir = v4p(sun, 0);
        r.fs.sun_col = v4(SUN_COL, 0);
        r.fs.sky_top = v4(SKY_TOP, 0);
        r.fs.sky_horizon = v4(SKY_HORIZON, 0);
        r.fs.ground_col = v4(GROUND, 0);
        r.fs.fog = .{ .x = 0.0042, .y = 1.0, .z = 0.5 };
        r.fs.shadow_cfg = .{
            .x = if (r.zero_one) 0 else 1,
            .y = if (r.origin_tl) 1 else 0,
            .z = 1.0 / @as(f32, SHADOW_SIZE),
            .w = 0.00012,
        };
        r.fs.tex_scale = .{
            .{ .x = r.mats.scales[0], .y = r.mats.scales[1], .z = r.mats.scales[2], .w = r.mats.scales[3] },
            .{ .x = r.mats.scales[4], .y = r.mats.scales[5], .z = r.mats.scales[6], .w = r.mats.scales[7] },
        };
        r.pickLamps();
        for (0..8) |i| {
            if (i < r.num_lights) {
                const l = r.lights[i];
                r.fs.light_pos[i] = v4p(l.p, l.r);
                r.fs.light_col[i] = v4(l.c, 0);
            } else {
                r.fs.light_pos[i] = .{};
                r.fs.light_col[i] = .{};
            }
        }

        // ---- shadow pass
        {
            var pass: sg.Pass = .{ .label = "shadow" };
            pass.action.depth = .{ .load_action = .CLEAR, .store_action = .STORE, .clear_value = 1 };
            pass.attachments.depth_stencil = r.shadow_att;
            sg.beginPass(pass);
            sg.applyPipeline(r.pip_shadow);
            const sp: shd.ShadowParams = .{ .light_mvp = r.light_vp };
            sg.applyUniforms(shd.UB_shadow_params, sg.asRange(&sp));
            r.bindMesh(r.level.mesh.vbuf, r.level.mesh.ibuf, false);
            sg.draw(0, r.level.mesh.count, 1);
            if (r.dyn_agents.count > 0) {
                r.bindMesh(r.dyn_agents.vbuf, r.dyn_agents.ibuf, false);
                sg.draw(0, r.dyn_agents.count, 1);
            }
            if (r.skin_count > 0) {
                r.bindMesh(r.skin_vbuf, r.skin_ibuf, false);
                sg.draw(0, r.skin_count, 1);
            }
            if (r.num_skin_draws > 0) {
                sg.applyPipeline(r.pip_shadow_skinned);
                for (r.skin_draws[0..r.num_skin_draws]) |*d| {
                    const u: shd.SkinShadowParams = .{ .light_mvp = r.light_vp, .bones = d.bones };
                    sg.applyUniforms(shd.UB_skin_shadow_params, sg.asRange(&u));
                    r.bindMesh(d.mesh.vbuf, d.mesh.ibuf, false);
                    sg.draw(0, d.mesh.count, 1);
                }
            }
            // sculpted weapons in agents' hands
            if (r.num_held > 0) {
                sg.applyPipeline(r.pip_shadow);
                for (r.held[0..r.num_held]) |h| {
                    const hp: shd.ShadowParams = .{ .light_mvp = r.light_vp.mul(h.xf) };
                    sg.applyUniforms(shd.UB_shadow_params, sg.asRange(&hp));
                    r.bindMesh(h.mesh.vbuf, h.mesh.ibuf, false);
                    sg.draw(0, h.mesh.count, 1);
                }
            }
            sg.endPass();
        }

        // ---- HDR scene pass
        {
            var pass: sg.Pass = .{ .label = "scene" };
            pass.action.colors[0] = .{ .load_action = .CLEAR, .store_action = .DONTCARE, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 } };
            pass.action.depth = .{ .load_action = .CLEAR, .clear_value = 1 };
            pass.attachments.colors[0] = r.rt.att_msaa;
            pass.attachments.resolves[0] = r.rt.att_resolve;
            pass.attachments.depth_stencil = r.rt.att_depth;
            sg.beginPass(pass);

            // sky
            sg.applyPipeline(r.pip_sky);
            {
                const ty = @tan(view.fov_y * std.math.pi / 360.0);
                const tx = ty * aspect;
                const right = r.fwd.cross(.up).norm();
                const up = right.cross(r.fwd).norm();
                const sv: shd.SkyVsParams = .{
                    .cam_fwd = v4p(r.fwd, 0),
                    .cam_right = v4p(right.scale(tx), 0),
                    .cam_up = v4p(up.scale(ty), 0),
                };
                const sf: shd.SkyFsParams = .{
                    .sun_dir = v4p(sun, 0),
                    .sun_col = v4(SUN_COL, 0),
                    .sky_top = v4(SKY_TOP, 0),
                    .sky_horizon = v4(SKY_HORIZON, 0),
                    .time = .{ .x = view.time },
                };
                sg.applyUniforms(shd.UB_sky_vs_params, sg.asRange(&sv));
                sg.applyUniforms(shd.UB_sky_fs_params, sg.asRange(&sf));
                sg.draw(0, 3, 1);
            }

            // opaque level + operators
            sg.applyPipeline(r.pip_world);
            r.bindMesh(r.level.mesh.vbuf, r.level.mesh.ibuf, true);
            r.applyVs(r.vp, Mat4.identity, .{ 1, 1, 1, 1 });
            r.applyFs(0, 5, 1, 0);
            sg.draw(0, r.level.mesh.count, 1);
            if (r.dyn_agents.count > 0) {
                r.bindMesh(r.dyn_agents.vbuf, r.dyn_agents.ibuf, true);
                r.applyFs(0, 6, 1, 0.6);
                sg.draw(0, r.dyn_agents.count, 1);
            }
            if (r.skin_count > 0) {
                r.bindMesh(r.skin_vbuf, r.skin_ibuf, true);
                r.applyFs(0, 6, 1, 0.6);
                sg.draw(0, r.skin_count, 1);
                r.drawOutlines(view);
            }
            if (r.num_skin_draws > 0) r.drawSkinned(view);
            // sculpted weapons in agents' hands
            if (r.num_held > 0) {
                sg.applyPipeline(r.pip_world);
                for (r.held[0..r.num_held]) |h| {
                    r.bindMesh(h.mesh.vbuf, h.mesh.ibuf, true);
                    r.applyVs(r.vp, h.xf, .{ 1, 1, 1, 1 });
                    r.applyFs(0, 6, 1, 0.6);
                    sg.draw(0, h.mesh.count, 1);
                }
            }

            // smoke shells
            if (g.num_smokes > 0) {
                sg.applyPipeline(r.pip_alpha);
                r.bindMesh(r.sphere.vbuf, r.sphere.ibuf, true);
                r.applyFs(0, 1, 1, 0);
                for (g.smokes[0..g.num_smokes]) |s| {
                    const rad = s.radius();
                    const shells = [_][2]f32{ .{ 1.0, 0.55 }, .{ 0.9, 0.7 }, .{ 0.75, 0.85 } };
                    for (shells, 0..) |sh, k| {
                        const rr = rad * sh[0];
                        const wob = @sin(view.time * 0.7 + @as(f32, @floatFromInt(k)) * 2.1) * 0.04;
                        const model = Mat4.translate(s.pos.add(.{ .y = 0.1 * @as(f32, @floatFromInt(k)) })).mul(Mat4.rotY(view.time * 0.05 * @as(f32, @floatFromInt(k + 1)))).mul(Mat4.scaling(.{ .x = rr * (1 + wob), .y = rr * 0.86, .z = rr * (1 - wob) }));
                        r.applyVs(r.vp, model, .{ 0.66, 0.6, 0.74, sh[1] });
                        sg.draw(0, r.sphere.count, 1);
                    }
                }
            }

            // additive FX
            if (r.dyn_fx.count > 0) {
                sg.applyPipeline(r.pip_add);
                r.bindMesh(r.dyn_fx.vbuf, r.dyn_fx.ibuf, true);
                r.applyVs(r.vp, Mat4.identity, .{ 1, 1, 1, 1 });
                r.applyFs(1, 7, 1, 0);
                sg.draw(0, r.dyn_fx.count, 1);
            }

            // first-person weapon (depth-squashed into the front of the range)
            if (r.dyn_view.count > 0) {
                sg.applyPipeline(r.pip_view);
                r.bindMesh(r.dyn_view.vbuf, r.dyn_view.ibuf, true);
                r.applyVs(r.view_vp, Mat4.identity, .{ 1, 1, 1, 1 });
                r.applyFs(0, 6, 1, 0.25);
                sg.draw(0, r.dyn_view.count, 1);
                if (r.vm_prop) |pm| {
                    r.bindMesh(pm.vbuf, pm.ibuf, true);
                    r.applyVs(r.view_vp, r.vm_frame, .{ 1, 1, 1, 1 });
                    r.applyFs(0, 6, 1, 0.25);
                    sg.draw(0, pm.count, 1);
                }
            }
            sg.endPass();
        }

        // ---- bloom
        {
            var src = r.rt.tex;
            var sw = r.rt.w;
            var sh = r.rt.h;
            for (&r.bloom, 0..) |*bl, i| {
                var pass: sg.Pass = .{ .label = "bloom-down" };
                pass.action.colors[0] = .{ .load_action = .DONTCARE };
                pass.attachments.colors[0] = bl.att;
                sg.beginPass(pass);
                sg.applyPipeline(r.pip_down);
                r.bindPost(src, null);
                const fv: post.FsVsParams = .{ .flip = .{ .x = if (r.origin_tl) 1 else 0 } };
                sg.applyUniforms(post.UB_fs_vs_params, sg.asRange(&fv));
                const dp: post.DownParams = .{
                    .texel = .{ .x = 1 / @as(f32, @floatFromInt(sw)), .y = 1 / @as(f32, @floatFromInt(sh)) },
                    .cfg = .{ .x = 1.4, .y = 0.7, .z = if (i == 0) 1 else 0 },
                };
                sg.applyUniforms(post.UB_down_params, sg.asRange(&dp));
                sg.draw(0, 3, 1);
                sg.endPass();
                src = bl.tex;
                sw = bl.w;
                sh = bl.h;
            }
            var i: usize = BLOOM_LEVELS - 1;
            while (i > 0) : (i -= 1) {
                const from = &r.bloom[i];
                const to = &r.bloom[i - 1];
                var pass: sg.Pass = .{ .label = "bloom-up" };
                pass.action.colors[0] = .{ .load_action = .LOAD };
                pass.attachments.colors[0] = to.att;
                sg.beginPass(pass);
                sg.applyPipeline(r.pip_up);
                r.bindPost(from.tex, null);
                const fv: post.FsVsParams = .{ .flip = .{ .x = if (r.origin_tl) 1 else 0 } };
                sg.applyUniforms(post.UB_fs_vs_params, sg.asRange(&fv));
                const up: post.UpParams = .{
                    .texel = .{ .x = 1 / @as(f32, @floatFromInt(from.w)), .y = 1 / @as(f32, @floatFromInt(from.h)) },
                    .cfg = .{ .x = 1.0, .y = 0.85 },
                };
                sg.applyUniforms(post.UB_up_params, sg.asRange(&up));
                sg.draw(0, 3, 1);
                sg.endPass();
            }
        }

        // ---- composite to the swapchain (left open for the HUD)
        {
            var action: sg.PassAction = .{};
            action.colors[0] = .{ .load_action = .CLEAR, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 } };
            sg.beginPass(.{ .action = action, .swapchain = sglue.swapchain(), .label = "composite" });
            sg.applyPipeline(r.pip_comp);
            r.bindPost(r.rt.tex, r.bloom[0].tex);
            const fv: post.FsVsParams = .{ .flip = .{ .x = if (r.origin_tl) 1 else 0 } };
            sg.applyUniforms(post.UB_fs_vs_params, sg.asRange(&fv));
            const cp: post.CompositeParams = .{
                .cfg = .{ .x = 0.74, .y = 0.18, .z = 0.55, .w = 0.96 },
                .grade = .{ .x = 0.88, .y = 0.95, .z = 1.08, .w = 1.08 },
            };
            sg.applyUniforms(post.UB_composite_params, sg.asRange(&cp));
            sg.draw(0, 3, 1);
        }
    }

    fn bindPost(r: *Renderer, a: sg.View, b: ?sg.View) void {
        var bind: sg.Bindings = .{};
        bind.views[0] = a;
        if (b) |bb| bind.views[1] = bb;
        bind.samplers[0] = r.lin_smp;
        sg.applyBindings(bind);
    }

    /// Fill remaining light slots with the lamps closest to the camera.
    fn pickLamps(r: *Renderer) void {
        const lamps = r.level.lamps;
        var used: [128]bool = @splat(false);
        while (r.num_lights < r.lights.len) {
            var best: ?usize = null;
            var best_d: f32 = 30 * 30;
            for (lamps, 0..) |l, i| {
                if (used[i]) continue;
                const d = l.pos.sub(r.cam);
                const dd = d.dot(d);
                // prefer lamps in front of the camera
                const facing = d.dot(r.fwd);
                const score = if (facing < -4) dd * 4 else dd;
                if (score < best_d) {
                    best_d = score;
                    best = i;
                }
            }
            const i = best orelse break;
            used[i] = true;
            const c = lamps[i].color;
            r.addLight(lamps[i].pos, .{ c[0] * 2.2, c[1] * 2.2, c[2] * 2.2 }, 6.5);
        }
    }

    // -----------------------------------------------------------------------
    // dynamic geometry

    fn buildAgents(r: *Renderer, g: *const game.Game, view: View, dt: f32) void {
        var b: mesh.Builder = .{ .verts = &dyn_verts, .idx = &dyn_idx };
        var slot: usize = 0;
        defer if (r.rig) |rig| {
            r.skin_count = @intCast(slot * rig.nidx);
            if (slot > 0) sg.writeBufferTransient(.{
                .src = .{ .data = sg.asRange(skin_verts[0 .. slot * rig.nverts]) },
                .dst = .{ .buffer = r.skin_vbuf },
                .size = slot * rig.nverts * @sizeOf(mesh.Vertex),
            });
        };
        r.num_skin_draws = 0;
        r.num_held = 0;
        for (g.agents[0..g.num_agents], 0..) |*a, i| {
            models.updateAnim(&r.anims[i], a, dt);
            if (view.viewer != null and view.viewer.? == i and a.alive) {
                continue;
            }
            if (!a.alive and a.death_t > 12) continue;
            // cheap frustum-ish cull (still cast shadows when just behind us)
            const to = a.pos.sub(view.eye);
            if (to.dot(r.fwd) < -6 and to.len() > 12) continue;
            const ally = a.team == view.my_team;
            const accent = if (ally) models.ALLY_ACCENT else models.ENEMY_ACCENT;
            const carrying = switch (g.charge) {
                .carried => |c| c == i,
                else => false,
            };
            const design_i = (i + agent_design_offset) % agents.roster.len;
            const gpu = if (r.rig != null) r.agent_gpu[design_i] else null;
            const res = if (gpu) |gm| blk: {
                character.update(&r.rig_states[i], a, dt);
                const d = &r.skin_draws[r.num_skin_draws];
                r.num_skin_draws += 1;
                d.* = .{ .mesh = gm, .bones = undefined, .team = accent, .outline = !ally and a.alive };
                const held = r.heldProp(a);
                const bres = character.build(&r.rig.?, &r.rig_states[i], a, &.{}, &b, accent, carrying, agents.get(design_i), &d.bones, held != null);
                if (held) |hm| if (bres.gun_xf) |xf| {
                    r.held[r.num_held] = .{ .mesh = hm, .xf = xf };
                    r.num_held += 1;
                };
                break :blk models.BuildResult{ .muzzle = bres.muzzle, .muzzle_dir = bres.muzzle_dir };
            } else if (r.rig) |*rig| blk: {
                character.update(&r.rig_states[i], a, dt);
                const out = skin_verts[slot * rig.nverts ..][0..rig.nverts];
                r.skin_outline[slot] = !ally and a.alive;
                slot += 1;
                const bres = character.build(rig, &r.rig_states[i], a, out, &b, accent, carrying, agents.get(design_i), null, false);
                break :blk models.BuildResult{ .muzzle = bres.muzzle, .muzzle_dir = bres.muzzle_dir };
            } else models.buildOperator(&b, a, &r.anims[i], accent, carrying);
            r.muzzles[i] = res.muzzle;
            if (a.muzzle_t > 0 and a.alive) {
                r.addLight(res.muzzle.add(res.muzzle_dir.scale(0.1)), .{ 9, 6, 2.5 }, 5);
            }
        }

        // the charge on the ground
        switch (g.charge) {
            .dropped, .planted => |p| {
                const planted = g.charge == .planted;
                const fast = g.phase_t < 10;
                const blink = planted and @mod(view.time, if (fast) @as(f32, 0.3) else 1.0) < 0.15;
                const steelc: mesh.Surface = .{ .color = mesh.hex(0x2D3135), .material = .painted, .roughness = 0.4, .metal = 0.7 };
                const s = b.xf;
                b.xf = Mat4.translate(p);
                b.roundBox(V(0, 0.11, 0), V(0.22, 0.11, 0.15), 0.03, steelc, 1);
                b.roundBox(V(0, 0.23, 0), V(0.14, 0.02, 0.09), 0.01, .{ .color = mesh.hex(0x1A1B1D), .material = .rubber }, 1);
                b.roundBox(V(0, 0.255, 0), V(0.05, 0.012, 0.05), 0.01, .{ .color = if (blink) .{ 1, 0.25, 0.1 } else .{ 0.35, 0.06, 0.03 }, .material = .emissive }, 1);
                b.roundBox(V(0.15, 0.24, 0.0), V(0.01, 0.06, 0.01), 0.005, steelc, 1);
                b.xf = s;
                if (blink) r.addLight(p.add(.{ .y = 0.5 }), .{ 6, 1.2, 0.4 }, 5);
            },
            else => {},
        }

        // spent cases
        for (r.casings[0..r.num_casings]) |c| {
            if (c.p.sub(view.eye).len() > 30) continue;
            const s = b.xf;
            b.xf = Mat4.translate(c.p).mul(Mat4.rotY(-c.yaw)).mul(Mat4.rotX(c.ang)).mul(Mat4.rotZ(std.math.pi * 0.5));
            const body: mesh.Surface = if (c.shell)
                .{ .color = .{ 0.55, 0.07, 0.05 }, .material = .painted, .roughness = 0.5 }
            else
                .{ .color = .{ 0.78, 0.58, 0.26 }, .material = .painted, .roughness = 0.25, .metal = 0.95 };
            const base: mesh.Surface = .{ .color = .{ 0.8, 0.62, 0.3 }, .material = .painted, .roughness = 0.3, .metal = 0.95 };
            const cap = if (c.shell) c.len * 0.25 else c.len * 0.12;
            b.cylinder(V(0, -c.len * 0.5, 0), c.rad, cap, base, 6);
            b.cylinder(V(0, -c.len * 0.5 + cap, 0), c.rad * 0.93, c.len - cap, body, 6);
            b.xf = s;
        }

        // thrown abilities
        for (g.projectiles[0..g.num_projectiles]) |p| {
            const c: [3]f32 = if (p.kind == .smoke) .{ 0.45, 0.42, 0.55 } else .{ 0.9, 0.85, 0.6 };
            b.roundBox(p.pos, V(0.06, 0.09, 0.06), 0.05, .{ .color = c, .material = .painted, .roughness = 0.4, .metal = 0.5 }, 1);
            b.roundBox(p.pos.add(.{ .y = 0.09 }), V(0.02, 0.012, 0.02), 0.01, .{ .color = if (p.kind == .smoke) .{ 0.6, 0.4, 1 } else .{ 1, 0.9, 0.4 }, .material = .emissive }, 1);
        }
        r.dyn_agents.upload(&b);
    }

    pub const SWING_LIGHT: f32 = 0.32;
    pub const SWING_HEAVY: f32 = 0.55;

    /// Start the first-person knife swing.
    pub fn triggerSwing(r: *Renderer, heavy: bool) void {
        r.vm.swing_heavy = heavy;
        r.vm.swing_t = if (heavy) SWING_HEAVY else SWING_LIGHT;
    }

    /// ZIGRANT_DEBUG_WEAPON: show this weapon's first-person model (visual only)
    pub var debug_vm_weapon: ?wpn.WeaponId = null;
    /// ZIGRANT_DEBUG_SWING: repeat the melee swing
    pub var debug_swing = false;

    fn smooth01(x: f32) f32 {
        const t = m.clamp(x, 0, 1);
        return t * t * (3 - 2 * t);
    }

    fn buildViewmodel(r: *Renderer, g: *const game.Game, view: View) void {
        var b: mesh.Builder = .{ .verts = dyn_verts[110_000..], .idx = dyn_idx[220_000..] };
        defer r.dyn_view.upload(&b);
        if (!view.show_viewmodel or view.viewer == null) return;
        const a = &g.agents[view.viewer.?];
        if (!a.alive) return;
        const wid = debug_vm_weapon orelse a.weapon();
        const w = wpn.get(wid);
        if (a.scoped and w.scopeOverlay()) return;

        const fwd = r.fwd;
        const right = m.rightFromYaw(view.yaw);
        const up = right.cross(fwd).norm();
        var drop: f32 = 0;
        var tilt: f32 = 0;
        if (a.reload_t > 0) {
            const k = m.clamp((w.reload_time - a.reload_t) / w.reload_time, 0, 1);
            drop = 0.1 * @sin(k * std.math.pi);
            tilt = 0.6 * @sin(k * std.math.pi);
        }
        if (a.switch_t > 0) drop = a.switch_t * 0.45;
        const new_shot = a.muzzle_t > r.vm.last_muzzle + 1e-4;
        r.vm.last_muzzle = a.muzzle_t;
        if (new_shot) r.vmRecoil(w);
        r.vmUpdate(a, view);
        const vm = &r.vm;
        const bob_x = @sin(view.bob) * 0.01;
        const bob_y = @abs(@cos(view.bob)) * 0.01;
        // aim-down-sights blend: ~0.15 s in, a little faster out
        const want: f32 = if (a.scoped and w.aimable()) 1 else 0;
        const rate: f32 = if (want > r.ads_k) 7 else 9;
        r.ads_k = m.approach(r.ads_k, want, r.frame_dt * rate);
        const k = r.ads_k * r.ads_k * (3 - 2 * r.ads_k); // smoothstep
        const pistol = w.slot != .primary;
        const gi = models.gunInfo(wid);
        // hip position
        const hip_side: f32 = if (pistol) 0.13 else 0.15;
        const hip_down: f32 = if (pistol) -0.15 else -0.165;
        const hip_ahead: f32 = if (pistol) 0.46 else 0.38;
        // aimed: the sight centre sits on the view axis `sight_dist` ahead
        // (gun space faces -Z, so sight.z > 0 is toward the eye)
        const ads_side: f32 = -gi.sight.x;
        const ads_down: f32 = -gi.sight.y;
        const ads_ahead: f32 = gi.sight_dist + gi.sight.z;
        const sway = 1 - k; // aimed: no bob, so the sight sits exactly on the crosshair
        const pos = view.eye
            .add(right.scale(lerp(hip_side, ads_side, k) + (bob_x + vm.sway_x) * sway))
            .add(up.scale(lerp(hip_down, ads_down, k) - drop + (bob_y + vm.sway_y + vm.dip) * sway))
            .add(fwd.scale(lerp(hip_ahead, ads_ahead, k) - vm.back * (1 - k * 0.6)));
        // (aimed, recoil mostly pushes the gun back along the view axis, so
        // the sight stays on the crosshair)
        // inspect: bring the gun in, turn it to show the side, tilt back;
        // flourish skins add a full roll in the middle
        var ins_y: f32 = 0;
        var ins_z: f32 = 0;
        var ins_x: f32 = 0;
        var ins_pos: Vec3 = .zero;
        if (view.inspect > 0 and k < 0.01) {
            const t = view.inspect;
            const env = @sin(m.clamp(t, 0, 1) * std.math.pi); // in and out
            ins_y = env * 1.15;
            ins_z = env * 0.35 + @sin(t * std.math.pi * 2) * 0.12;
            ins_x = @sin(t * std.math.pi * 3) * 0.08 * env;
            if (view.inspect_flourish and t > 0.35 and t < 0.65) ins_z += ((t - 0.35) / 0.3) * std.math.tau;
            ins_pos = right.scale(-0.07 * env).add(up.scale(0.03 * env)).add(fwd.scale(-0.04 * env));
        }
        // melee swing: a diagonal slash from upper right to lower left
        // (heavy: a wider overhead arc), the blade leading with a lunge
        var sw_pos: Vec3 = .zero;
        var sw_x: f32 = 0;
        var sw_y: f32 = 0;
        var sw_z: f32 = 0;
        if (debug_swing and vm.swing_t <= 0) r.triggerSwing(false);
        if (vm.swing_t > 0) {
            const dur = if (vm.swing_heavy) SWING_HEAVY else SWING_LIGHT;
            const u = 1 - vm.swing_t / dur; // 0 -> 1
            // wind-up (first 20%), fast cut, slow recovery
            const cut = m.clamp((u - 0.18) / 0.32, 0, 1);
            const cut_s = cut * cut * (3 - 2 * cut);
            const env = @sin(m.clamp(u, 0, 1) * std.math.pi);
            const wind = @sin(m.clamp(u / 0.18, 0, 1) * std.math.pi * 0.5) * (1 - cut_s);
            const span: f32 = if (vm.swing_heavy) 1.6 else 1.15;
            sw_y = (wind * 0.5 - cut_s * span + cut_s * span * smooth01((u - 0.55) / 0.45)) * 1.0;
            sw_z = (wind * 0.4 - cut_s * 0.9 * (1 - smooth01((u - 0.55) / 0.45)));
            sw_x = if (vm.swing_heavy) -env * 0.7 else -env * 0.25;
            sw_pos = right.scale(env * -0.06).add(fwd.scale(env * 0.14)).add(up.scale(env * @as(f32, if (vm.swing_heavy) 0.06 else 0.02)));
            vm.swing_t = @max(0, vm.swing_t - r.frame_dt);
        }
        const frame = Mat4.basis(right, up, fwd.scale(-1), pos.add(ins_pos).add(sw_pos))
            .mul(Mat4.rotX(vm.pitch * (1 - k * 0.8) - drop * 1.5 + ins_x + sw_x))
            .mul(Mat4.rotZ(tilt + ins_z + vm.roll * (1 - k * 0.7) + sw_z))
            .mul(Mat4.rotY(-0.04 * (1 - k) + ins_y + sw_y));
        const accent = if (a.team == view.my_team) models.ALLY_ACCENT else models.ENEMY_ACCENT;
        const skin: u8 = if (debug_vm_weapon != null) 0 else a.skins[@intFromEnum(wid)];
        // default-skinned weapons with a sculpted model
        r.vm_prop = if (skin == 0) r.vm_props[@intFromEnum(wid)] else null;
        r.vm_frame = frame;
        const muzzle = models.buildViewmodel(&b, frame, wid, accent, skin, r.vm_prop != null);
        r.muzzles[view.viewer.?] = muzzle;
        if (new_shot) {
            // the case leaves the port to the right, up and a little back
            const port = frame.mulPoint(models.ejectPort(a.weapon()));
            const vel = right.scale(1.9 + r.rand() * 0.9).add(up.scale(1.2 + r.rand() * 0.8)).add(fwd.scale(-0.4 + r.rand() * 0.3)).add(a.vel);
            r.addCasing(port, vel, view.yaw, w.category);
        }
        if (a.muzzle_t > 0) {
            r.addLight(muzzle.add(fwd.scale(0.3)), .{ 10, 6.5, 2.8 }, 6);
            // muzzle flash billboard drawn as part of the viewmodel pass
            flashStar(&b, muzzle, fwd, right, up, 0.07 + 0.03 * @sin(view.time * 97), view.time, skins.get(skin).flash);
        }
    }

    fn buildFx(r: *Renderer, g: *const game.Game, view: View) void {
        var b: mesh.Builder = .{ .verts = dyn_verts[130_000..], .idx = dyn_idx[260_000..] };
        defer r.dyn_fx.upload(&b);
        const cam = view.eye;

        // muzzle flashes of visible operators
        for (g.agents[0..g.num_agents], 0..) |*a, i| {
            if (!a.alive or a.muzzle_t <= 0) continue;
            if (view.viewer != null and view.viewer.? == i) continue;
            const p = r.muzzles[i];
            const to_cam = cam.sub(p).norm();
            const right = to_cam.cross(.up).norm();
            const up = right.cross(to_cam);
            flashStar(&b, p, m.dirFromAngles(a.yaw, a.pitch), right, up, 0.12, view.time, skins.get(a.skins[@intFromEnum(a.weapon())]).flash);
        }

        // tracers: tapered camera-facing ribbons
        for (r.tracers[0..r.num_tracers]) |t| {
            const alpha = t.t / 0.09;
            const d = t.b.sub(t.a).norm();
            const start = t.a.add(d.scale(if (t.player) @as(f32, 1.2) else 0.4));
            const mid = start.add(t.b).scale(0.5);
            const to_cam = cam.sub(mid).norm();
            const side = d.cross(to_cam).norm().scale(0.011);
            ribbon(&b, start, t.b, side, t.c, 0, 0.9 * alpha);
        }

        // sparks: streaks along velocity
        for (r.sparks[0..r.num_sparks]) |s| {
            const k = s.t / s.life;
            const tail = s.p.sub(s.v.scale(0.025));
            const to_cam = cam.sub(s.p).norm();
            const dir = s.p.sub(tail);
            const side = (if (dir.len() > 1e-4) dir.cross(to_cam).norm() else to_cam.cross(.up).norm()).scale(0.012);
            ribbon(&b, tail, s.p, side, s.c, 0.2 * k, k);
        }

        // bursts: soft glowing discs
        for (r.bursts[0..r.num_bursts]) |bu| {
            const k = 1 - bu.t / bu.life;
            switch (bu.kind) {
                .explosion => {
                    const rad = 1.5 + k * game.EXPLOSION_RADIUS * 0.9;
                    disc(&b, bu.p.add(.{ .y = 1 }), cam, rad, .{ 1, 0.5, 0.15 }, (1 - k) * 0.9);
                    disc(&b, bu.p.add(.{ .y = 1 }), cam, rad * 0.45, .{ 1, 0.85, 0.5 }, (1 - k) * (1 - k));
                    r.addLight(bu.p.add(.{ .y = 2 }), .{ 40 * (1 - k), 18 * (1 - k), 5 * (1 - k) }, game.EXPLOSION_RADIUS * 1.5);
                },
                .flash => {
                    const rad = 0.4 + k * 2.2;
                    disc(&b, bu.p, cam, rad, .{ 1, 0.97, 0.88 }, (1 - k));
                    r.addLight(bu.p, .{ 30 * (1 - k), 29 * (1 - k), 26 * (1 - k) }, 14);
                },
                // skin finishers on the round-ending kill
                .shatter => {
                    const c = bu.c;
                    const ring = 0.3 + k * 3.2;
                    disc(&b, bu.p.add(.{ .y = 1.0 }), cam, ring, c, (1 - k) * 0.55);
                    disc(&b, bu.p.add(.{ .y = 1.0 }), cam, 0.5 * (1 - k), .{ 1, 1, 1 }, (1 - k));
                    const li = (1 - k) * 18;
                    r.addLight(bu.p.add(.{ .y = 1.2 }), .{ c[0] * li, c[1] * li, c[2] * li }, 9);
                },
                .implode => {
                    const c = bu.c;
                    // ring collapses for the first half, then a beam fires upward
                    if (k < 0.45) {
                        const kk = k / 0.45;
                        disc(&b, bu.p.add(.{ .y = 1.0 }), cam, 3.0 * (1 - kk) + 0.1, c, 0.25 + 0.6 * kk);
                    } else {
                        const kk = (k - 0.45) / 0.55;
                        const to_cam = cam.sub(bu.p).norm();
                        const side = Vec3.up.cross(to_cam).norm().scale(0.35 * (1 - kk) + 0.05);
                        ribbon(&b, bu.p, bu.p.add(.{ .y = 14 }), side, c, 0.9 * (1 - kk), 0);
                        disc(&b, bu.p.add(.{ .y = 0.1 }), cam, 0.6 + kk * 2.5, c, (1 - kk) * 0.6);
                    }
                    const li = (1 - k) * 22;
                    r.addLight(bu.p.add(.{ .y = 1.5 }), .{ c[0] * li, c[1] * li, c[2] * li }, 10);
                },
                .nova => {
                    const c = bu.c;
                    const rad = 0.4 + k * 5.5;
                    disc(&b, bu.p.add(.{ .y = 1.1 }), cam, rad, c, (1 - k) * 0.7);
                    disc(&b, bu.p.add(.{ .y = 1.1 }), cam, rad * 0.4, .{ 1, 1, 0.95 }, (1 - k) * (1 - k));
                    const to_cam = cam.sub(bu.p).norm();
                    const side = Vec3.up.cross(to_cam).norm().scale(0.2 * (1 - k));
                    ribbon(&b, bu.p, bu.p.add(.{ .y = 10 * (0.3 + k) }), side, .{ 1, 0.95, 0.8 }, (1 - k), 0);
                    const li = (1 - k) * 35;
                    r.addLight(bu.p.add(.{ .y = 2 }), .{ c[0] * li, c[1] * li, c[2] * li }, 14);
                },
            }
        }

        // site hologram markers floating above each site
        for ([_]u8{ 'A', 'B' }) |ch| {
            var cells: [256]mapmod.Cell = undefined;
            const n = mapmod.cellsOf(ch, &cells);
            if (n == 0) continue;
            var c: Vec3 = .zero;
            for (cells[0..n]) |cl| c = c.add(mapmod.cellCenter(cl));
            c = c.scale(1 / @as(f32, @floatFromInt(n)));
            const col = if (ch == 'A') level.ACCENT_A else level.ACCENT_B;
            const p = c.add(.{ .y = 4.2 + @sin(view.time * 1.3) * 0.08 });
            const dist = p.sub(cam).len();
            const fade = m.clamp((dist - 6) / 10, 0, 1) * 0.35;
            if (fade > 0.01) siteGlyph(&b, p, cam, ch, col, fade);
        }
    }

    // -----------------------------------------------------------------------
    // effect API (called from gameplay event handling)

    fn rand(r: *Renderer) f32 {
        r.seed ^= r.seed << 13;
        r.seed ^= r.seed >> 17;
        r.seed ^= r.seed << 5;
        return @as(f32, @floatFromInt(r.seed >> 8)) / 16777216.0;
    }

    /// A shot's kick on the first-person gun, by how hard the gun hits.
    fn vmRecoil(r: *Renderer, w: *const wpn.Weapon) void {
        const kick: f32 = switch (w.category) {
            .melee => return,
            .sidearm => 0.75,
            .smg => 0.45,
            .shotgun => 1.3,
            .rifle => 0.65,
            .sniper => 1.6,
            .heavy => 0.5,
        };
        const vm = &r.vm;
        vm.shots +%= 1;
        // fast autos build up less per shot but don't fully settle between
        // the kick is mostly push-back along the barrel; the camera already
        // climbs with the real recoil, so the gun only tips a little on
        // top of it (or it would point above where the bullets go)
        vm.back_v += 0.6 * kick;
        vm.pitch_v += 2.6 * kick;
        const side: f32 = if (r.rand() < 0.5) -1 else 1;
        vm.roll_v += side * (1.5 + r.rand() * 2.0) * kick;
    }

    /// Advances the gun's springs and its lag behind the view.
    fn vmUpdate(r: *Renderer, a: *const game.Agent, view: View) void {
        const vm = &r.vm;
        var left = @min(r.frame_dt, 0.1);
        while (left > 0) {
            const h = @min(left, 1.0 / 240.0);
            left -= h;
            // stiffness / damping: back snaps home, pitch a little slower
            spring(&vm.back, &vm.back_v, 260, 26, h);
            spring(&vm.pitch, &vm.pitch_v, 180, 20, h);
            spring(&vm.roll, &vm.roll_v, 140, 16, h);
            spring(&vm.dip, &vm.dip_v, 120, 14, h);
        }
        vm.back = m.clamp(vm.back, -0.02, 0.09);
        vm.pitch = m.clamp(vm.pitch, -0.05, 0.09);
        // the gun trails the mouse a little, then catches up
        const dt = @max(r.frame_dt, 1e-4);
        const dyaw = m.wrapAngle(view.yaw - vm.last_yaw);
        const dpitch = view.pitch - vm.last_pitch;
        vm.last_yaw = view.yaw;
        vm.last_pitch = view.pitch;
        const tx = m.clamp(dyaw / dt * 0.0035, -0.025, 0.025);
        const ty = m.clamp(-dpitch / dt * 0.0035, -0.02, 0.02);
        const k = 1 - @exp(-12 * dt);
        vm.sway_x += (tx - vm.sway_x) * k;
        vm.sway_y += (ty - vm.sway_y) * k;
        // landing: the gun dips with how hard you came down
        if (!a.on_ground) vm.fall = @min(vm.fall, a.vel.y);
        if (a.on_ground and !vm.on_ground) {
            vm.dip_v -= m.clamp(-vm.fall, 0, 9) * 0.06;
            vm.fall = 0;
        }
        vm.on_ground = a.on_ground;
    }

    /// A bullet hit agent `i` from `from`: their body flinches; the killing
    /// shot (`kill`) pushes the falling body.
    pub fn hitReaction(r: *Renderer, g: *const game.Game, i: usize, from: Vec3, head: bool, kill: bool) void {
        const a = &g.agents[i];
        var d = a.pos.sub(from);
        d.y = 0;
        const l = d.len();
        if (l < 1e-3) return;
        d = d.scale(1 / l);
        const st = &r.rig_states[i];
        if (kill) {
            st.knock = d.scale(if (head) 0.25 else 0.45);
        } else character.hit(st, a, d, head);
    }

    /// Another player's shot: their case, if they're close enough to see it.
    pub fn ejectFrom(r: *Renderer, a: *const game.Agent, i: usize) void {
        const w = wpn.get(a.weapon());
        if (w.category == .melee) return;
        const mz = r.muzzles[i];
        if (mz.sub(r.cam).len() > 25) return;
        const dir = m.dirFromAngles(a.yaw, a.pitch);
        const right = m.rightFromYaw(a.yaw);
        const back: f32 = switch (w.category) {
            .sidearm => 0.15,
            .smg => 0.3,
            else => 0.45,
        };
        const port = mz.sub(dir.scale(back)).add(right.scale(0.03)).add(.{ .y = 0.03 });
        const vel = right.scale(1.8 + r.rand()).add(.{ .y = 1.3 + r.rand() * 0.7 }).add(a.vel);
        r.addCasing(port, vel, a.yaw, w.category);
    }

    fn addCasing(r: *Renderer, p: Vec3, v: Vec3, yaw: f32, cat: wpn.Category) void {
        const size: [2]f32 = switch (cat) {
            .melee => return,
            .sidearm => .{ 0.021, 0.0052 },
            .smg => .{ 0.022, 0.0052 },
            .shotgun => .{ 0.065, 0.0105 },
            .rifle => .{ 0.045, 0.0058 },
            .sniper => .{ 0.07, 0.0075 },
            .heavy => .{ 0.05, 0.006 },
        };
        if (r.num_casings >= r.casings.len) {
            // drop the oldest
            std.mem.copyForwards(Casing, r.casings[0 .. r.casings.len - 1], r.casings[1..]);
            r.num_casings -= 1;
        }
        r.casings[r.num_casings] = .{
            .p = p,
            .v = v,
            .yaw = yaw + (r.rand() - 0.5) * 0.6,
            .spin = 18 + r.rand() * 14,
            .len = size[0],
            .rad = size[1],
            .shell = cat == .shotgun,
        };
        r.num_casings += 1;
    }

    /// Moves a case, bouncing it off the level. False once it's gone.
    fn stepCasing(r: *Renderer, c: *Casing, dt: f32) bool {
        c.t += dt;
        if (c.t > 6) return false;
        if (c.rest) return true;
        c.v.y -= 9.8 * dt;
        c.ang += c.spin * dt;
        const step = c.v.scale(dt);
        const d = step.len();
        if (d > 1e-6) {
            const dir = step.scale(1 / d);
            if (r.map.raycast(c.p, dir, d + c.rad)) |hit| {
                c.p = c.p.add(dir.scale(@max(hit.t - c.rad, 0)));
                const vn = c.v.dot(hit.normal);
                const speed = -vn;
                // reflect, losing most of the bounce and some slide
                c.v = c.v.sub(hit.normal.scale(vn * 1.35)).scale(0.6);
                c.spin *= 0.6;
                if (speed > 0.6 and c.bounces < 3) {
                    const dist = c.p.sub(r.cam).len();
                    if (dist < 14 and r.num_tinks < r.tinks.len) {
                        r.tinks[r.num_tinks] = .{ .p = c.p, .shell = c.shell, .loud = m.clamp(speed / 3, 0.25, 1) / (1 + c.bounces) };
                        r.num_tinks += 1;
                    }
                    c.bounces += 1;
                }
                if (hit.normal.y > 0.7 and c.v.len() < 0.35) {
                    c.rest = true;
                    // lie flat
                    c.ang = std.math.pi * 0.5 * @round(c.ang / (std.math.pi * 0.5));
                    if (@mod(@round(c.ang / (std.math.pi * 0.5)), 2) == 0) c.ang += std.math.pi * 0.5;
                }
            } else c.p = c.p.add(step);
        }
        if (c.p.y < -5) return false;
        return true;
    }

    pub fn addTracer(r: *Renderer, a: Vec3, b: Vec3, player: bool, c: [3]f32) void {
        if (r.num_tracers >= r.tracers.len) return;
        r.tracers[r.num_tracers] = .{ .a = a, .b = b, .t = 0.09, .player = player, .c = c };
        r.num_tracers += 1;
    }

    pub fn addSparks(r: *Renderer, p: Vec3, n: Vec3, count: usize, c: [3]f32, rng: std.Random) void {
        for (0..count + count / 2) |_| {
            if (r.num_sparks >= r.sparks.len) return;
            const rv = Vec3{ .x = rng.float(f32) - 0.5, .y = rng.float(f32) - 0.5, .z = rng.float(f32) - 0.5 };
            const life = 0.25 + rng.float(f32) * 0.4;
            r.sparks[r.num_sparks] = .{ .p = p.add(n.scale(0.02)), .v = n.scale(2.5 + rng.float(f32) * 2).add(rv.scale(5)), .t = life, .life = life, .c = c };
            r.num_sparks += 1;
        }
        r.addLight(p.add(n.scale(0.2)), .{ c[0] * 1.5, c[1] * 1.5, c[2] * 1.5 }, 1.5);
    }

    /// Round-ending finisher effect at a victim's position.
    pub fn addFinisher(r: *Renderer, p: Vec3, fin: skins.Finisher, c: [3]f32, rng: std.Random) void {
        if (fin == .none or r.num_bursts >= r.bursts.len) return;
        const life: f32 = switch (fin) {
            .shatter => 1.1,
            .implode => 1.8,
            .nova => 1.5,
            .none => 0,
        };
        r.bursts[r.num_bursts] = .{ .p = p, .t = life, .life = life, .kind = switch (fin) {
            .shatter => .shatter,
            .implode => .implode,
            else => .nova,
        }, .c = c };
        r.num_bursts += 1;
        // shards / embers
        const n: usize = if (fin == .shatter) 60 else 34;
        r.addSparks(p.add(.{ .y = 1.0 }), .up, n, c, rng);
    }

    pub fn addBurst(r: *Renderer, p: Vec3, explosion: bool) void {
        if (r.num_bursts >= r.bursts.len) return;
        const life: f32 = if (explosion) 1.4 else 0.35;
        r.bursts[r.num_bursts] = .{ .p = p, .t = life, .life = life, .kind = if (explosion) .explosion else .flash };
        r.num_bursts += 1;
    }
};

// ---------------------------------------------------------------------------
// FX primitives (additive, unlit; vertex alpha drives intensity)

/// One step of a damped spring pulling `x` back to 0.
fn spring(x: *f32, v: *f32, k: f32, c: f32, h: f32) void {
    v.* += (-k * x.* - c * v.*) * h;
    x.* += v.* * h;
}

fn fxVert(b: *mesh.Builder, p: Vec3, c: [3]f32, a: f32) u32 {
    return b.vertex(p, .up, .{ .color = c, .material = .emissive, .alpha = m.clamp(a, 0, 1) });
}

fn ribbon(b: *mesh.Builder, from: Vec3, to: Vec3, side: Vec3, c: [3]f32, a0: f32, a1: f32) void {
    if (b.nv + 4 > b.verts.len or b.ni + 6 > b.idx.len) return;
    const v0 = fxVert(b, from.sub(side), c, a0);
    const v1 = fxVert(b, from.add(side), c, a0);
    const v2 = fxVert(b, to.add(side), c, a1);
    const v3 = fxVert(b, to.sub(side), c, a1);
    b.tri(v0, v1, v2);
    b.tri(v0, v2, v3);
}

fn disc(b: *mesh.Builder, center: Vec3, cam: Vec3, radius: f32, c: [3]f32, a: f32) void {
    const SEG = 20;
    if (b.nv + SEG + 1 > b.verts.len or b.ni + SEG * 3 > b.idx.len) return;
    const to_cam = cam.sub(center).norm();
    const right = to_cam.cross(.up).norm();
    const up = right.cross(to_cam);
    const ci = fxVert(b, center, c, a);
    const first: u32 = @intCast(b.nv);
    for (0..SEG) |i| {
        const th = @as(f32, @floatFromInt(i)) / SEG * std.math.tau;
        _ = fxVert(b, center.add(right.scale(@cos(th) * radius)).add(up.scale(@sin(th) * radius)), c, 0);
    }
    for (0..SEG) |i| {
        const k: u32 = @intCast(i);
        b.tri(ci, first + k, first + (k + 1) % SEG);
    }
}

fn flashStar(b: *mesh.Builder, p: Vec3, dir: Vec3, right: Vec3, up: Vec3, size: f32, time: f32, c: [3]f32) void {
    const rot = time * 31.0;
    for (0..3) |i| {
        const th = rot + @as(f32, @floatFromInt(i)) * std.math.pi / 3.0;
        const ax = right.scale(@cos(th)).add(up.scale(@sin(th))).scale(size);
        ribbon(b, p.sub(ax), p.add(ax), dir.scale(size * 0.25), c, 0.0, 0.0);
        // make the centre bright: two half-ribbons meeting at the core
        ribbon(b, p.sub(ax), p, dir.scale(size * 0.3), c, 0, 1);
        ribbon(b, p, p.add(ax), dir.scale(size * 0.3), c, 1, 0);
    }
    ribbon(b, p, p.add(dir.scale(size * 2.5)), right.scale(size * 0.35), c, 1, 0);
    disc(b, p, p.sub(dir), size * 0.8, .{ 1, 0.85, 0.55 }, 0.9);
}

/// Simple segmented glyph for site markers ('A' or 'B'), camera facing.
fn siteGlyph(b: *mesh.Builder, p: Vec3, cam: Vec3, ch: u8, c: [3]f32, a: f32) void {
    const to_cam = cam.sub(p).norm();
    const right = to_cam.cross(.up).norm().scale(-1);
    const up = Vec3.up;
    const W: f32 = 0.42;
    const Hh: f32 = 0.6;
    const t: f32 = 0.06;
    const segs_a = [_][4]f32{ .{ -1, -1, -0.3, 1 }, .{ -0.3, 1, 0.3, 1 }, .{ 0.3, 1, 1, -1 }, .{ -0.6, -0.1, 0.6, -0.1 } };
    const segs_b = [_][4]f32{ .{ -0.8, -1, -0.8, 1 }, .{ -0.8, 1, 0.5, 1 }, .{ 0.5, 1, 0.8, 0.55 }, .{ 0.8, 0.55, 0.5, 0.05 }, .{ -0.8, 0.05, 0.55, 0.05 }, .{ 0.55, 0.05, 0.9, -0.45 }, .{ 0.9, -0.45, 0.55, -1 }, .{ 0.55, -1, -0.8, -1 } };
    const segs: []const [4]f32 = if (ch == 'A') &segs_a else &segs_b;
    for (segs) |s| {
        const p0 = p.add(right.scale(s[0] * W)).add(up.scale(s[1] * Hh));
        const p1 = p.add(right.scale(s[2] * W)).add(up.scale(s[3] * Hh));
        const d = p1.sub(p0).norm();
        const side = d.cross(to_cam).norm().scale(t);
        ribbon(b, p0, p1, side, c, a, a);
    }
}
