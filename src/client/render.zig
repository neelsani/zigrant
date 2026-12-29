//! 3D rendering with sokol-gfx: a static level mesh plus unit cube / sphere
//! meshes drawn with per-draw transforms. Effects (tracers, sparks) use sokol-gl.
const std = @import("std");
const sokol = @import("sokol");
const sg = sokol.gfx;
const sgl = sokol.gl;
const shd = @import("shader");
const shared = @import("shared");
const m = shared.math;
const mapmod = shared.map;
const game = shared.game;
const wpn = shared.weapons;

const Vec3 = m.Vec3;
const Vec4 = m.Vec4;
const Mat4 = m.Mat4;

const Vertex = extern struct {
    px: f32,
    py: f32,
    pz: f32,
    nx: f32,
    ny: f32,
    nz: f32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
};

const Mesh = struct {
    vbuf: sg.Buffer = .{},
    ibuf: sg.Buffer = .{},
    count: u32 = 0,
};

const MeshBuilder = struct {
    verts: []Vertex,
    idx: []u16,
    nv: usize = 0,
    ni: usize = 0,

    fn quad(b: *MeshBuilder, p: [4]Vec3, n: Vec3, c: [4]f32) void {
        const base: u16 = @intCast(b.nv);
        for (p) |v| {
            b.verts[b.nv] = .{ .px = v.x, .py = v.y, .pz = v.z, .nx = n.x, .ny = n.y, .nz = n.z, .r = c[0], .g = c[1], .b = c[2], .a = c[3] };
            b.nv += 1;
        }
        const ids = [6]u16{ 0, 1, 2, 0, 2, 3 };
        for (ids) |i| {
            b.idx[b.ni] = base + i;
            b.ni += 1;
        }
    }

    /// Axis-aligned box, CCW winding seen from outside. `top`/`side` colors.
    fn box(b: *MeshBuilder, lo: Vec3, hi: Vec3, side: [4]f32, top: [4]f32, skip_bottom: bool) void {
        const x0 = lo.x;
        const y0 = lo.y;
        const z0 = lo.z;
        const x1 = hi.x;
        const y1 = hi.y;
        const z1 = hi.z;
        const V = Vec3.new;
        // +Y
        b.quad(.{ V(x0, y1, z1), V(x1, y1, z1), V(x1, y1, z0), V(x0, y1, z0) }, .{ .y = 1 }, top);
        // -Y
        if (!skip_bottom) b.quad(.{ V(x0, y0, z0), V(x1, y0, z0), V(x1, y0, z1), V(x0, y0, z1) }, .{ .y = -1 }, side);
        // +Z
        b.quad(.{ V(x0, y0, z1), V(x1, y0, z1), V(x1, y1, z1), V(x0, y1, z1) }, .{ .z = 1 }, side);
        // -Z
        b.quad(.{ V(x1, y0, z0), V(x0, y0, z0), V(x0, y1, z0), V(x1, y1, z0) }, .{ .z = -1 }, side);
        // +X
        b.quad(.{ V(x1, y0, z1), V(x1, y0, z0), V(x1, y1, z0), V(x1, y1, z1) }, .{ .x = 1 }, side);
        // -X
        b.quad(.{ V(x0, y0, z0), V(x0, y0, z1), V(x0, y1, z1), V(x0, y1, z0) }, .{ .x = -1 }, side);
    }

    fn upload(b: *MeshBuilder) Mesh {
        return .{
            .vbuf = sg.makeBuffer(.{ .data = sg.asRange(b.verts[0..b.nv]) }),
            .ibuf = sg.makeBuffer(.{ .usage = .{ .index_buffer = true }, .data = sg.asRange(b.idx[0..b.ni]) }),
            .count = @intCast(b.ni),
        };
    }
};

// ---------------------------------------------------------------------------
// Effects

const Tracer = struct { a: Vec3, b: Vec3, t: f32, player: bool };
const Spark = struct { p: Vec3, v: Vec3, t: f32, c: [3]f32 };
const Burst = struct { p: Vec3, t: f32, kind: enum { explosion, flash } };

pub const Renderer = struct {
    pip: sg.Pipeline = .{},
    pip_alpha: sg.Pipeline = .{},
    pip_overlay: sg.Pipeline = .{},
    sgl_3d: sgl.Pipeline = .{},
    world: Mesh = .{},
    cube: Mesh = .{},
    sphere: Mesh = .{},

    tracers: [64]Tracer = undefined,
    num_tracers: usize = 0,
    sparks: [256]Spark = undefined,
    num_sparks: usize = 0,
    bursts: [8]Burst = undefined,
    num_bursts: usize = 0,

    vp: Mat4 = Mat4.identity,
    cam: Vec3 = .zero,
    fs: shd.FsParams = undefined,

    pub fn init(r: *Renderer, map: *const mapmod.Map) void {
        const shader = sg.makeShader(shd.worldShaderDesc(sg.queryBackend()));
        var layout = sg.VertexLayoutState{};
        layout.attrs[shd.ATTR_world_position].format = .FLOAT3;
        layout.attrs[shd.ATTR_world_normal].format = .FLOAT3;
        layout.attrs[shd.ATTR_world_color0].format = .FLOAT4;

        r.pip = sg.makePipeline(.{
            .shader = shader,
            .layout = layout,
            .index_type = .UINT16,
            .depth = .{ .compare = .LESS_EQUAL, .write_enabled = true },
            .cull_mode = .BACK,
            .face_winding = .CCW,
        });
        var alpha_colors: [8]sg.ColorTargetState = @splat(.{});
        alpha_colors[0].blend = .{
            .enabled = true,
            .src_factor_rgb = .SRC_ALPHA,
            .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA,
            .src_factor_alpha = .ONE,
            .dst_factor_alpha = .ONE_MINUS_SRC_ALPHA,
        };
        r.pip_alpha = sg.makePipeline(.{
            .shader = shader,
            .layout = layout,
            .index_type = .UINT16,
            .depth = .{ .compare = .LESS_EQUAL, .write_enabled = false },
            .cull_mode = .NONE,
            .colors = alpha_colors,
        });
        r.pip_overlay = sg.makePipeline(.{
            .shader = shader,
            .layout = layout,
            .index_type = .UINT16,
            .depth = .{ .compare = .ALWAYS, .write_enabled = false },
            .cull_mode = .BACK,
            .face_winding = .CCW,
        });
        r.sgl_3d = sgl.makePipeline(.{
            .depth = .{ .compare = .LESS_EQUAL, .write_enabled = false },
            .colors = alpha_colors,
        });

        r.buildWorld(map);
        r.buildCube();
        r.buildSphere();
    }

    fn buildWorld(r: *Renderer, map: *const mapmod.Map) void {
        const S = struct {
            var verts: [16384]Vertex = undefined;
            var idx: [24576]u16 = undefined;
        };
        var b: MeshBuilder = .{ .verts = &S.verts, .idx = &S.idx };
        // floor tiles
        for (0..mapmod.H) |row| {
            for (0..mapmod.W) |col| {
                const ch = mapmod.layout[row][col];
                if (ch == '#') continue;
                const lo = mapmod.cellMin(@intCast(col), @intCast(row));
                const hi = lo.add(.{ .x = mapmod.CELL, .z = mapmod.CELL });
                const c: [4]f32 = switch (ch) {
                    'A' => .{ 0.62, 0.52, 0.42, 1 },
                    'B' => .{ 0.45, 0.53, 0.6, 1 },
                    'a' => .{ 0.6, 0.45, 0.4, 1 },
                    'd' => .{ 0.4, 0.55, 0.52, 1 },
                    else => .{ 0.58, 0.56, 0.52, 1 },
                };
                b.quad(.{
                    .{ .x = lo.x, .y = 0, .z = hi.z },
                    .{ .x = hi.x, .y = 0, .z = hi.z },
                    .{ .x = hi.x, .y = 0, .z = lo.z },
                    .{ .x = lo.x, .y = 0, .z = lo.z },
                }, .up, c);
            }
        }
        for (map.slice()) |bx| {
            const center = bx.aabb.center();
            const hsh = @abs(@sin(center.x * 12.9898 + center.z * 78.233)) * 0.08;
            switch (bx.kind) {
                .wall => b.box(bx.aabb.min, bx.aabb.max, .{ 0.78 - hsh, 0.7 - hsh, 0.6 - hsh, 1 }, .{ 0.55, 0.5, 0.45, 1 }, true),
                .crate => b.box(bx.aabb.min, bx.aabb.max, .{ 0.55, 0.38, 0.22, 1 }, .{ 0.62, 0.45, 0.28, 1 }, true),
                .tall_crate => b.box(bx.aabb.min, bx.aabb.max, .{ 0.35, 0.42, 0.48, 1 }, .{ 0.42, 0.5, 0.56, 1 }, true),
            }
        }
        // site letters painted as big floor marks: small colored pillars at site centers
        r.world = b.upload();
    }

    fn buildCube(r: *Renderer) void {
        var verts: [24]Vertex = undefined;
        var idx: [36]u16 = undefined;
        var b: MeshBuilder = .{ .verts = &verts, .idx = &idx };
        const w: [4]f32 = .{ 1, 1, 1, 1 };
        b.box(.{ .x = -0.5, .y = -0.5, .z = -0.5 }, .{ .x = 0.5, .y = 0.5, .z = 0.5 }, w, w, false);
        r.cube = b.upload();
    }

    fn buildSphere(r: *Renderer) void {
        const SEG = 20;
        const RINGS = 12;
        var verts: [(SEG + 1) * (RINGS + 1)]Vertex = undefined;
        var idx: [SEG * RINGS * 6]u16 = undefined;
        var nv: usize = 0;
        for (0..RINGS + 1) |ri| {
            const v = @as(f32, @floatFromInt(ri)) / RINGS;
            const phi = v * std.math.pi;
            for (0..SEG + 1) |si| {
                const u = @as(f32, @floatFromInt(si)) / SEG;
                const th = u * std.math.tau;
                const n = Vec3{ .x = @sin(phi) * @cos(th), .y = @cos(phi), .z = @sin(phi) * @sin(th) };
                verts[nv] = .{ .px = n.x, .py = n.y, .pz = n.z, .nx = n.x, .ny = n.y, .nz = n.z, .r = 1, .g = 1, .b = 1, .a = 1 };
                nv += 1;
            }
        }
        var ni: usize = 0;
        for (0..RINGS) |ri| {
            for (0..SEG) |si| {
                const a: u16 = @intCast(ri * (SEG + 1) + si);
                const b2: u16 = a + SEG + 1;
                const ids = [6]u16{ a, a + 1, b2, a + 1, b2 + 1, b2 };
                for (ids) |i| {
                    idx[ni] = i;
                    ni += 1;
                }
            }
        }
        r.sphere = .{
            .vbuf = sg.makeBuffer(.{ .data = sg.asRange(&verts) }),
            .ibuf = sg.makeBuffer(.{ .usage = .{ .index_buffer = true }, .data = sg.asRange(&idx) }),
            .count = @intCast(ni),
        };
    }

    // -----------------------------------------------------------------------

    fn drawMesh(r: *Renderer, mesh: Mesh, model: Mat4, tint: [4]f32) void {
        var bind: sg.Bindings = .{};
        bind.vertex_buffers[0] = mesh.vbuf;
        bind.index_buffer = mesh.ibuf;
        sg.applyBindings(bind);
        const vs: shd.VsParams = .{ .vp = r.vp, .model = model, .tint = .{ .x = tint[0], .y = tint[1], .z = tint[2], .w = tint[3] } };
        sg.applyUniforms(shd.UB_vs_params, sg.asRange(&vs));
        sg.draw(0, mesh.count, 1);
    }

    fn applyFs(r: *Renderer, pattern: f32, unlit: f32, flash: f32) void {
        r.fs.params = .{ .x = pattern, .y = unlit, .z = flash };
        sg.applyUniforms(shd.UB_fs_params, sg.asRange(&r.fs));
    }

    fn cubeAt(r: *Renderer, base: Mat4, center: Vec3, size: Vec3, tint: [4]f32) void {
        r.drawMesh(r.cube, base.mul(Mat4.translate(center)).mul(Mat4.scaling(size)), tint);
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
    };

    /// Call before the render pass: sets up camera matrices and records the
    /// sokol-gl effect geometry (sokol-gl must have all vertices recorded
    /// before its first draw call in a frame).
    pub fn prepare(r: *Renderer, view: View, dt: f32) void {
        const fwd = m.dirFromAngles(view.yaw, view.pitch);
        const proj = Mat4.persp(view.fov_y, view.aspect, 0.05, 300);
        const v = Mat4.lookat(view.eye, view.eye.add(fwd), .up);
        r.vp = proj.mul(v);
        r.cam = view.eye;
        r.fs = .{
            .cam_pos = .{ .x = view.eye.x, .y = view.eye.y, .z = view.eye.z, .w = 1 },
            .fog_color = .{ .x = 0.62, .y = 0.7, .z = 0.8, .w = 0.006 },
            .params = .{},
        };
        r.recordEffects(dt);
    }

    pub fn draw(r: *Renderer, g: *const game.Game, view: View) void {
        // ---- opaque
        sg.applyPipeline(r.pip);
        r.applyFs(1, 0, 0);
        r.drawMesh(r.world, Mat4.identity, .{ 1, 1, 1, 1 });
        r.applyFs(0, 0, 0);

        const pteam = view.my_team;
        for (g.agents[0..g.num_agents], 0..) |*a, i| {
            if (view.viewer != null and view.viewer.? == i and a.alive) continue;
            if (!a.alive and a.death_t > 12) continue;
            r.drawAgent(g, a, @intCast(i), a.team == pteam, view.time);
        }

        // charge on the ground
        switch (g.charge) {
            .dropped, .planted => |p| {
                const planted = g.charge == .planted;
                const blink = planted and @mod(view.time, if (g.phase_t < 10) @as(f32, 0.3) else 1.0) < 0.15;
                const base = Mat4.translate(p);
                r.cubeAt(base, .{ .y = 0.12 }, .{ .x = 0.45, .y = 0.24, .z = 0.3 }, .{ 0.2, 0.2, 0.22, 1 });
                r.applyFs(0, 1, 0);
                r.cubeAt(base, .{ .y = 0.27 }, .{ .x = 0.12, .y = 0.06, .z = 0.12 }, if (blink) .{ 1, 0.2, 0.1, 1 } else .{ 0.6, 0.1, 0.05, 1 });
                r.applyFs(0, 0, 0);
            },
            else => {},
        }

        // projectiles
        for (g.projectiles[0..g.num_projectiles]) |p| {
            const c: [4]f32 = if (p.kind == .smoke) .{ 0.5, 0.45, 0.6, 1 } else .{ 1, 0.95, 0.6, 1 };
            r.drawMesh(r.sphere, Mat4.translate(p.pos).mul(Mat4.scaling(.{ .x = 0.09, .y = 0.09, .z = 0.09 })), c);
        }

        // ---- translucent: smokes, bursts
        sg.applyPipeline(r.pip_alpha);
        r.applyFs(0, 0, 0);
        for (g.smokes[0..g.num_smokes]) |s| {
            const rad = s.radius();
            const model = Mat4.translate(s.pos).mul(Mat4.scaling(.{ .x = rad, .y = rad * 0.85, .z = rad }));
            r.drawMesh(r.sphere, model, .{ 0.5, 0.46, 0.6, 0.97 });
            const model2 = Mat4.translate(s.pos.add(.{ .y = 0.2 })).mul(Mat4.scaling(.{ .x = rad * 1.08, .y = rad * 0.95, .z = rad * 1.08 }));
            r.drawMesh(r.sphere, model2, .{ 0.55, 0.5, 0.65, 0.45 });
        }
        r.applyFs(0, 1, 0);
        for (r.bursts[0..r.num_bursts]) |b| {
            switch (b.kind) {
                .explosion => {
                    const k = 1 - b.t / 1.2;
                    const rad = 1 + k * game.EXPLOSION_RADIUS;
                    r.drawMesh(r.sphere, Mat4.translate(b.p).mul(Mat4.scaling(.{ .x = rad, .y = rad, .z = rad })), .{ 1, 0.55, 0.15, 0.6 * (1 - k) });
                },
                .flash => {
                    const k = 1 - b.t / 0.3;
                    const rad = 0.3 + k * 1.5;
                    r.drawMesh(r.sphere, Mat4.translate(b.p).mul(Mat4.scaling(.{ .x = rad, .y = rad, .z = rad })), .{ 1, 1, 0.9, 0.9 * (1 - k) });
                },
            }
        }

        // effects layer 0 (tracers/sparks)
        sgl.drawLayer(0);

        // ---- viewmodel
        if (view.show_viewmodel and view.viewer != null) {
            const a = &g.agents[view.viewer.?];
            if (a.alive) r.drawViewmodel(g, a, view);
        }
    }

    fn drawAgent(r: *Renderer, g: *const game.Game, a: *const game.Agent, idx: u8, ally: bool, time: f32) void {
        _ = time;
        const k = a.height() / game.STAND_H;
        var base = Mat4.translate(a.pos).mul(Mat4.rotY(-a.yaw));
        if (!a.alive) base = base.mul(Mat4.rotX(-std.math.pi / 2.0 * @min(a.death_t * 3, 1.0))).mul(Mat4.translate(.{ .y = 0.15 }));
        const team_c: [4]f32 = if (ally) .{ 0.2, 0.62, 0.72, 1 } else .{ 0.86, 0.28, 0.24, 1 };
        const dark: [4]f32 = .{ 0.16, 0.17, 0.2, 1 };
        const skin: [4]f32 = .{ 0.8, 0.65, 0.52, 1 };
        // legs
        r.cubeAt(base, .{ .x = -0.12, .y = 0.42 * k }, .{ .x = 0.17, .y = 0.84 * k, .z = 0.2 }, dark);
        r.cubeAt(base, .{ .x = 0.12, .y = 0.42 * k }, .{ .x = 0.17, .y = 0.84 * k, .z = 0.2 }, dark);
        // torso
        r.cubeAt(base, .{ .y = 1.14 * k }, .{ .x = 0.5, .y = 0.6 * k, .z = 0.3 }, team_c);
        // head + visor
        const hy = a.height() - 0.16;
        r.cubeAt(base, .{ .y = hy }, .{ .x = 0.26, .y = 0.28, .z = 0.26 }, skin);
        r.cubeAt(base, .{ .y = hy + 0.1 }, .{ .x = 0.28, .y = 0.1, .z = 0.28 }, team_c);
        r.cubeAt(base, .{ .y = hy, .z = -0.13 }, .{ .x = 0.2, .y = 0.07, .z = 0.03 }, dark);
        // arms + gun
        const ay = 1.3 * k;
        const w = wpn.get(a.weapon());
        const wc: [4]f32 = .{ w.color[0], w.color[1], w.color[2], 1 };
        r.cubeAt(base, .{ .x = 0.2, .y = ay, .z = -0.18 }, .{ .x = 0.1, .y = 0.1, .z = 0.4 }, team_c);
        r.cubeAt(base, .{ .x = -0.12, .y = ay, .z = -0.25 }, .{ .x = 0.1, .y = 0.1, .z = 0.45 }, team_c);
        r.cubeAt(base, .{ .x = 0.06, .y = ay + 0.05, .z = -0.4 - w.length * 0.5 }, .{ .x = 0.07, .y = 0.11, .z = 0.25 + w.length }, wc);
        // charge on back
        switch (g.charge) {
            .carried => |c| if (c == idx and a.alive) {
                r.cubeAt(base, .{ .y = 1.15 * k, .z = 0.22 }, .{ .x = 0.34, .y = 0.3, .z = 0.14 }, .{ 0.25, 0.25, 0.28, 1 });
            },
            else => {},
        }
        // muzzle flash
        if (a.muzzle_t > 0 and a.alive) {
            r.applyFs(0, 1, 0);
            r.cubeAt(base, .{ .x = 0.06, .y = ay + 0.05, .z = -0.55 - w.length }, .{ .x = 0.12, .y = 0.12, .z = 0.12 }, .{ 1, 0.85, 0.4, 1 });
            r.applyFs(0, 0, 0);
        }
    }

    fn drawViewmodel(r: *Renderer, g: *const game.Game, a: *const game.Agent, view: View) void {
        _ = g;
        const w = wpn.get(a.weapon());
        if (a.scoped and w.zoom_fov > 0) return;
        sg.applyPipeline(r.pip_overlay);
        r.applyFs(0, 0, 0);

        const fwd = m.dirFromAngles(view.yaw, view.pitch);
        const right = m.rightFromYaw(view.yaw);
        const up = right.cross(fwd).norm();
        // lower the gun while reloading/switching, kick back on fire
        var drop: f32 = 0;
        if (a.reload_t > 0) drop = 0.12 * @sin(@min(1.0, (w.reload_time - a.reload_t) / w.reload_time) * std.math.pi);
        if (a.switch_t > 0) drop = a.switch_t * 0.4;
        const kick = if (a.muzzle_t > 0) @as(f32, 0.03) else 0;
        const bob_x = @sin(view.bob) * 0.012;
        const bob_y = @abs(@cos(view.bob)) * 0.012;
        const ads = a.scoped;
        const side: f32 = if (ads) 0.0 else 0.17;
        const pos = view.eye
            .add(right.scale(side + bob_x))
            .add(up.scale(-0.15 - drop + bob_y + (if (ads) @as(f32, 0.05) else 0)))
            .add(fwd.scale(0.36 - kick));
        const base = Mat4.basis(right, up, fwd.scale(-1), pos).mul(Mat4.rotX(-drop * 2)).mul(Mat4.scaling(.{ .x = 0.6, .y = 0.6, .z = 0.6 }));

        const wc: [4]f32 = .{ w.color[0], w.color[1], w.color[2], 1 };
        const dark: [4]f32 = .{ 0.12, 0.12, 0.14, 1 };
        const glove: [4]f32 = .{ 0.22, 0.24, 0.27, 1 };
        const team_c: [4]f32 = if (a.team == .attack) .{ 0.7, 0.3, 0.22, 1 } else .{ 0.2, 0.55, 0.62, 1 };
        const L = w.length;
        // sleeve + hand (behind gun)
        r.cubeAt(base, .{ .x = 0.04, .y = -0.12, .z = 0.18 }, .{ .x = 0.09, .y = 0.09, .z = 0.3 }, team_c);
        // receiver
        r.cubeAt(base, .{ .z = -0.05 }, .{ .x = 0.065, .y = 0.1, .z = 0.22 + L * 0.3 }, wc);
        // barrel
        r.cubeAt(base, .{ .y = 0.02, .z = -0.16 - L * 0.5 }, .{ .x = 0.035, .y = 0.035, .z = L }, dark);
        // grip + mag
        r.cubeAt(base, .{ .y = -0.09, .z = 0.04 }, .{ .x = 0.05, .y = 0.12, .z = 0.06 }, dark);
        if (w.slot == .primary) r.cubeAt(base, .{ .y = -0.1, .z = -0.1 }, .{ .x = 0.045, .y = 0.13, .z = 0.07 }, dark);
        if (w.zoom_fov > 0) r.cubeAt(base, .{ .y = 0.085, .z = -0.06 }, .{ .x = 0.05, .y = 0.05, .z = 0.22 }, dark);
        r.cubeAt(base, .{ .y = -0.07, .z = 0.05 }, .{ .x = 0.075, .y = 0.07, .z = 0.08 }, glove);
        // front hand
        if (w.slot == .primary) r.cubeAt(base, .{ .x = -0.02, .y = -0.05, .z = -0.2 }, .{ .x = 0.08, .y = 0.06, .z = 0.09 }, glove);
        // muzzle flash
        if (a.muzzle_t > 0) {
            r.applyFs(0, 1, 0);
            r.cubeAt(base, .{ .y = 0.02, .z = -0.2 - L }, .{ .x = 0.09, .y = 0.09, .z = 0.06 }, .{ 1, 0.85, 0.45, 1 });
        }
    }

    // -----------------------------------------------------------------------
    // Effects

    pub fn addTracer(r: *Renderer, a: Vec3, b: Vec3, player: bool) void {
        if (r.num_tracers >= r.tracers.len) return;
        r.tracers[r.num_tracers] = .{ .a = a, .b = b, .t = 0.08, .player = player };
        r.num_tracers += 1;
    }

    pub fn addSparks(r: *Renderer, p: Vec3, n: Vec3, count: usize, c: [3]f32, rng: std.Random) void {
        for (0..count) |_| {
            if (r.num_sparks >= r.sparks.len) return;
            const rv = Vec3{ .x = rng.float(f32) - 0.5, .y = rng.float(f32) - 0.5, .z = rng.float(f32) - 0.5 };
            r.sparks[r.num_sparks] = .{ .p = p, .v = n.scale(2.5).add(rv.scale(4)), .t = 0.3 + rng.float(f32) * 0.3, .c = c };
            r.num_sparks += 1;
        }
    }

    pub fn addBurst(r: *Renderer, p: Vec3, explosion: bool) void {
        if (r.num_bursts >= r.bursts.len) return;
        r.bursts[r.num_bursts] = .{ .p = p, .t = if (explosion) 1.2 else 0.3, .kind = if (explosion) .explosion else .flash };
        r.num_bursts += 1;
    }

    fn recordEffects(r: *Renderer, dt: f32) void {
        sgl.layer(0);
        sgl.defaults();
        sgl.loadPipeline(r.sgl_3d);
        sgl.matrixModeProjection();
        sgl.loadMatrix(&r.vp.m[0]);
        sgl.matrixModeModelview();
        sgl.loadIdentity();

        // tracers as camera-facing ribbons
        sgl.beginQuads();
        var i: usize = 0;
        while (i < r.num_tracers) {
            const t = &r.tracers[i];
            t.t -= dt;
            if (t.t <= 0) {
                r.tracers[i] = r.tracers[r.num_tracers - 1];
                r.num_tracers -= 1;
                continue;
            }
            const alpha = t.t / 0.08;
            const d = t.b.sub(t.a).norm();
            const to_cam = r.cam.sub(t.a).norm();
            const side = d.cross(to_cam).norm().scale(0.012);
            const start = t.a.add(d.scale(if (t.player) @as(f32, 1.0) else 0.3));
            sgl.c4f(1, 0.9, 0.55, 0.0);
            sgl.v3f(start.x - side.x, start.y - side.y, start.z - side.z);
            sgl.v3f(start.x + side.x, start.y + side.y, start.z + side.z);
            sgl.c4f(1, 0.9, 0.55, 0.75 * alpha);
            sgl.v3f(t.b.x + side.x, t.b.y + side.y, t.b.z + side.z);
            sgl.v3f(t.b.x - side.x, t.b.y - side.y, t.b.z - side.z);
            i += 1;
        }
        // sparks as small quads
        i = 0;
        while (i < r.num_sparks) {
            const s = &r.sparks[i];
            s.t -= dt;
            if (s.t <= 0) {
                r.sparks[i] = r.sparks[r.num_sparks - 1];
                r.num_sparks -= 1;
                continue;
            }
            s.v.y -= 9 * dt;
            s.p = s.p.add(s.v.scale(dt));
            const sz: f32 = 0.035;
            const to_cam = r.cam.sub(s.p).norm();
            const ax = to_cam.cross(.up).norm().scale(sz);
            const ay = ax.cross(to_cam).norm().scale(sz);
            sgl.c4f(s.c[0], s.c[1], s.c[2], @min(1, s.t * 4));
            sgl.v3f(s.p.x - ax.x - ay.x, s.p.y - ax.y - ay.y, s.p.z - ax.z - ay.z);
            sgl.v3f(s.p.x + ax.x - ay.x, s.p.y + ax.y - ay.y, s.p.z + ax.z - ay.z);
            sgl.v3f(s.p.x + ax.x + ay.x, s.p.y + ax.y + ay.y, s.p.z + ax.z + ay.z);
            sgl.v3f(s.p.x - ax.x + ay.x, s.p.y - ax.y + ay.y, s.p.z - ax.z + ay.z);
            i += 1;
        }
        sgl.end();

        i = 0;
        while (i < r.num_bursts) {
            r.bursts[i].t -= dt;
            if (r.bursts[i].t <= 0) {
                r.bursts[i] = r.bursts[r.num_bursts - 1];
                r.num_bursts -= 1;
                continue;
            }
            i += 1;
        }
    }
};
