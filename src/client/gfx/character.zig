//! Skinned operator: animation state blending (locomotion, crouch, air,
//! aim layer, reload, death), two-hand IK onto the weapon, CPU skinning into
//! the dynamic vertex buffer, and attachment frames for gear.
const std = @import("std");
const shared = @import("shared");
const gltf = @import("gltf.zig");
const mesh = @import("mesh.zig");
const models = @import("models.zig");
const agents = @import("agents.zig");
const m = shared.math;
const game = shared.game;
const wpn = shared.weapons;

const Vec3 = m.Vec3;
const Mat4 = m.Mat4;
const V = Vec3.new;

pub const Rig = struct {
    model: gltf.Model,
    nverts: usize,
    nidx: usize,
    a_idle: usize,
    a_walk: usize,
    a_jog: usize,
    a_sprint: usize,
    a_cidle: usize,
    a_cfwd: usize,
    a_air: usize,
    a_land: usize,
    a_death: usize,
    a_aim_mid: usize,
    a_aim_up: usize,
    a_aim_down: usize,
    a_reload: usize,
    n_hips: usize,
    n_spine1: usize,
    n_chest: usize,
    n_head: usize,
    n_ua_l: usize,
    n_fa_l: usize,
    n_hand_l: usize,
    n_ua_r: usize,
    n_fa_r: usize,
    n_hand_r: usize,
    n_neck: usize,
    n_spine2: usize,
    n_thigh_l: usize,
    n_thigh_r: usize,
    n_shin_l: usize,
    n_shin_r: usize,
    /// body region of each vertex (from the bone it follows most)
    region: []const agents.Region = &.{},
    upper: [gltf.MAX_NODES]bool,
    /// the model's up, in the frames the hips and spine1 rotate in (their
    /// parents'): the strafe twist turns about it. The skeleton's root is
    /// rotated (exported Z-up), so this is not simply +Y for the hips.
    up_hips: Vec3 = .up,
    up_spine1: Vec3 = .up,
    /// descendants of each hand (fingers), for IK propagation
    hand_l_desc: [gltf.MAX_NODES]bool,
    hand_r_desc: [gltf.MAX_NODES]bool,

    pub fn init(model: gltf.Model) !Rig {
        if (model.nodes.len > gltf.MAX_NODES) return error.TooManyNodes;
        const A = struct {
            fn anim(md: *const gltf.Model, name: []const u8) !usize {
                return md.findAnimation(name) orelse {
                    std.log.err("animation '{s}' missing", .{name});
                    return error.MissingAnimation;
                };
            }
            fn node(md: *const gltf.Model, name: []const u8) !usize {
                return md.findNode(name) orelse {
                    std.log.err("bone '{s}' missing", .{name});
                    return error.MissingBone;
                };
            }
        };
        var r: Rig = .{
            .model = model,
            .nverts = model.verts.len,
            .nidx = model.indices.len,
            .a_idle = try A.anim(&model, "Idle_Loop"),
            .a_walk = try A.anim(&model, "Walk_Loop"),
            .a_jog = try A.anim(&model, "Jog_Fwd_Loop"),
            .a_sprint = try A.anim(&model, "Sprint_Loop"),
            .a_cidle = try A.anim(&model, "Crouch_Idle_Loop"),
            .a_cfwd = try A.anim(&model, "Crouch_Fwd_Loop"),
            .a_air = try A.anim(&model, "Jump_Loop"),
            .a_land = try A.anim(&model, "Jump_Land"),
            .a_death = try A.anim(&model, "Death01"),
            .a_aim_mid = try A.anim(&model, "Pistol_Aim_Neutral"),
            .a_aim_up = try A.anim(&model, "Pistol_Aim_Up"),
            .a_aim_down = try A.anim(&model, "Pistol_Aim_Down"),
            .a_reload = try A.anim(&model, "Pistol_Reload"),
            .n_hips = try A.node(&model, "DEF-hips"),
            .n_spine1 = try A.node(&model, "DEF-spine.001"),
            .n_chest = try A.node(&model, "DEF-spine.003"),
            .n_head = try A.node(&model, "DEF-head"),
            .n_ua_l = try A.node(&model, "DEF-upper_arm.L"),
            .n_fa_l = try A.node(&model, "DEF-forearm.L"),
            .n_hand_l = try A.node(&model, "DEF-hand.L"),
            .n_ua_r = try A.node(&model, "DEF-upper_arm.R"),
            .n_fa_r = try A.node(&model, "DEF-forearm.R"),
            .n_hand_r = try A.node(&model, "DEF-hand.R"),
            .n_neck = try A.node(&model, "DEF-neck"),
            .n_spine2 = try A.node(&model, "DEF-spine.002"),
            .n_thigh_l = try A.node(&model, "DEF-thigh.L"),
            .n_thigh_r = try A.node(&model, "DEF-thigh.R"),
            .n_shin_l = try A.node(&model, "DEF-shin.L"),
            .n_shin_r = try A.node(&model, "DEF-shin.R"),
            .upper = @splat(false),
            .hand_l_desc = @splat(false),
            .hand_r_desc = @splat(false),
        };
        if (model.verts.len > region_buf.len) return error.TooManyVerts;
        for (model.verts, 0..) |v, vi| {
            var best: usize = 0;
            for (1..4) |k| if (v.weights[k] > v.weights[best]) {
                best = k;
            };
            region_buf[vi] = agents.regionOf(model.nodes[model.joints[v.joints[best]]].name);
        }
        r.region = region_buf[0..model.verts.len];
        r.up_hips = upIn(&model, r.n_hips);
        r.up_spine1 = upIn(&model, r.n_spine1);
        const spine2 = try A.node(&model, "DEF-spine.002");
        for (0..model.nodes.len) |i| {
            r.upper[i] = isDescendant(&model, i, spine2, true);
            r.hand_l_desc[i] = isDescendant(&model, i, r.n_hand_l, false);
            r.hand_r_desc[i] = isDescendant(&model, i, r.n_hand_r, false);
        }
        return r;
    }

    fn isDescendant(md: *const gltf.Model, node: usize, ancestor: usize, inclusive: bool) bool {
        if (node == ancestor) return inclusive;
        var p = md.nodes[node].parent;
        while (p >= 0) : (p = md.nodes[@intCast(p)].parent) {
            if (@as(usize, @intCast(p)) == ancestor) return true;
        }
        return false;
    }
};

var region_buf: [9000]agents.Region = undefined;

/// bone palette size of the skinned shaders (world.glsl MAX_BONES)
pub const MAX_BONES = 56;

pub const State = struct {
    phase: f32 = 0,
    time: f32 = 0,
    speed: f32 = 0,
    lvel: Vec3 = .zero,
    hip_yaw: f32 = 0,
    air: f32 = 0,
    /// time in the air so far, and the landing reaction (1 at touchdown,
    /// fading over ~0.35 s, scaled by how long the fall was)
    air_time: f32 = 0,
    land: f32 = 0,
    land_w: f32 = 0,
    crouch: f32 = 0,
    death: f32 = 0,
    reload: f32 = 0,
    alive_prev: bool = true,
    /// hit reaction: 1 on a hit, fading over ~0.25 s; the push in the
    /// body's own frame (x right, z forward) and whether it was the head
    flinch: f32 = 0,
    flinch_x: f32 = 0,
    flinch_z: f32 = 0,
    flinch_head: bool = false,
    /// shot kick: 1 when the agent fires (its synced recoil rises), gone
    /// in ~0.1 s; the chest rocks back with the weapon
    kick: f32 = 0,
    recoil_prev: f32 = 0,
    /// the killing shot's push (world, horizontal): the body slides and
    /// falls with it
    knock: Vec3 = .zero,
};

/// A bullet hit the agent from `dir` (shooter to victim, horizontal).
pub fn hit(st: *State, a: *const game.Agent, dir: Vec3, head: bool) void {
    const fwd = V(@sin(a.yaw), 0, -@cos(a.yaw));
    const right = V(@cos(a.yaw), 0, @sin(a.yaw));
    st.flinch = 1;
    st.flinch_x = dir.dot(right);
    st.flinch_z = dir.dot(fwd);
    st.flinch_head = head;
}

pub fn update(st: *State, a: *const game.Agent, dt: f32) void {
    st.time += dt;
    st.flinch = @max(0, st.flinch - dt * 4.5);
    st.kick = @max(0, st.kick - dt * 10);
    if (a.alive and a.recoil > st.recoil_prev + 0.0005) st.kick = 1;
    st.recoil_prev = a.recoil;
    if (a.alive) st.knock = .zero;
    const c = @cos(a.yaw);
    const s = @sin(a.yaw);
    const lv = V(a.vel.x * c + a.vel.z * s, 0, -a.vel.x * s + a.vel.z * c);
    const k = 1 - @exp(-10 * dt);
    st.lvel = st.lvel.add(lv.sub(st.lvel).scale(k));
    st.speed = st.lvel.len();
    // gait cycle: one walk/jog loop per ~1.25 m (walk) .. 2.2 m (run) travelled
    const cycle_len = 1.25 + 0.95 * m.clamp((st.speed - 1.5) / 4.5, 0, 1);
    if (a.on_ground) st.phase = @mod(st.phase + st.speed * dt / cycle_len, 1.0);
    st.air = m.approach(st.air, if (a.on_ground) 0 else 1, dt * 6);
    if (!a.on_ground) {
        st.air_time += dt;
    } else {
        if (st.air_time > 0.25) {
            st.land = 1;
            st.land_w = m.clamp((st.air_time - 0.25) / 0.5, 0.3, 1) * 0.6;
        }
        st.air_time = 0;
    }
    st.land = @max(st.land - dt / 0.35, 0);
    st.crouch = m.approach(st.crouch, a.crouch, dt * 8);
    if (a.alive) {
        st.death = 0;
    } else {
        st.death = @min(a.death_t, 10);
    }
    const w = wpn.get(a.weapon());
    st.reload = m.approach(st.reload, if (a.reload_t > 0 and a.alive) 1 else 0, dt * 6);
    _ = w;
    // turn the legs towards the movement direction (strafe), keep the torso aiming
    var target_yaw: f32 = 0;
    if (st.speed > 0.6) {
        const ang = std.math.atan2(st.lvel.x, -st.lvel.z); // 0 = forward
        var a2 = ang;
        if (@abs(a2) > std.math.pi * 0.5) a2 = m.wrapAngle(a2 - std.math.pi); // backwards: play reversed
        target_yaw = m.clamp(a2, -1.1, 1.1);
    }
    st.hip_yaw += (target_yaw - st.hip_yaw) * (1 - @exp(-10 * dt));
}

/// Model-space up (+Y) expressed in the frame of `node`'s parent, from the
/// rest pose: a rotation applied before the node's own (q * local) turns
/// about this axis to turn about the model's vertical.
fn upIn(model: *const gltf.Model, node: usize) Vec3 {
    const par = model.nodes[node].parent;
    if (par < 0) return .up;
    const rest = gltf.Pose.rest(model);
    var g: [gltf.MAX_NODES]Mat4 = undefined;
    rest.globals(model, &g);
    const pm = g[@intCast(par)].m;
    // column i of the parent's matrix is its local axis i in model space;
    // up's component along each (normalised) is up in the parent's frame
    var v: Vec3 = .zero;
    inline for (.{ 0, 1, 2 }, 0..) |c, k| {
        const col = V(pm[c * 4], pm[c * 4 + 1], pm[c * 4 + 2]);
        const comp = col.y / @max(col.len(), 1e-6);
        switch (k) {
            0 => v.x = comp,
            1 => v.y = comp,
            else => v.z = comp,
        }
    }
    return v.norm();
}

fn moving_backwards(st: *const State) bool {
    return st.speed > 0.6 and st.lvel.z > 0.2 and @abs(st.lvel.x) < st.lvel.z * 2.5;
}

/// Model space convention: the glTF model faces +Z; agents face -Z.
const FLIP = Mat4.rotY(std.math.pi);

pub const Built = struct {
    muzzle: Vec3,
    muzzle_dir: Vec3,
    /// gun space (faces -Z, grip at the origin) to world, while alive
    gun_xf: ?Mat4 = null,
};

var pose_buf: gltf.Pose = .{};
var tmp_pose: gltf.Pose = .{};
var globals: [gltf.MAX_NODES]Mat4 = undefined;
var skin: [gltf.MAX_NODES]Mat4 = undefined;

fn sampleInto(p: *gltf.Pose, rig: *const Rig, anim: usize, t_norm: f32, loop: bool) void {
    const an = &rig.model.animations[anim];
    p.sample(an, t_norm * an.duration, loop);
}

fn blendAnim(dst: *gltf.Pose, rig: *const Rig, anim: usize, t_norm: f32, loop: bool, w: f32) void {
    if (w <= 0.001) return;
    tmp_pose = dst.*;
    sampleInto(&tmp_pose, rig, anim, t_norm, loop);
    dst.blendFrom(&tmp_pose, w, rig.model.nodes.len);
}

fn blendAnimMasked(dst: *gltf.Pose, rig: *const Rig, anim: usize, t_sec: f32, loop: bool, w: f32) void {
    if (w <= 0.001) return;
    tmp_pose = dst.*;
    tmp_pose.sample(&rig.model.animations[anim], t_sec, loop);
    dst.blendMasked(&tmp_pose, w, rig.upper[0..rig.model.nodes.len]);
}

fn pos(mm: Mat4) Vec3 {
    return .{ .x = mm.m[12], .y = mm.m[13], .z = mm.m[14] };
}

fn rotBetween(a: Vec3, b: Vec3) Mat4 {
    const an = a.norm();
    const bn = b.norm();
    const axis = an.cross(bn);
    const s = axis.len();
    const c = an.dot(bn);
    if (s < 1e-6) return Mat4.identity;
    const k = axis.scale(1 / s);
    const ang = std.math.atan2(s, c);
    return (gltf.Trs{ .r = gltf.Quat.axisAngle(k, ang) }).matrix();
}

fn about(pivot: Vec3, r: Mat4) Mat4 {
    return Mat4.translate(pivot).mul(r).mul(Mat4.translate(pivot.scale(-1)));
}

/// Two-bone IK on node globals: moves the hand (and its children) to `target`.
fn armIk(rig: *const Rig, ua: usize, fa: usize, hand: usize, desc: []const bool, target: Vec3, pole: Vec3) void {
    const S = pos(globals[ua]);
    const E = pos(globals[fa]);
    const H = pos(globals[hand]);
    const l1 = E.sub(S).len();
    const l2 = H.sub(E).len();
    const sol = models.ik(S, target, l1, l2, pole);
    const r1 = about(S, rotBetween(E.sub(S), sol.joint.sub(S)));
    const H1 = r1.mulPoint(H);
    const r2 = about(sol.joint, rotBetween(H1.sub(sol.joint), sol.end.sub(sol.joint)));
    const total_fa = r2.mul(r1);
    globals[ua] = r1.mul(globals[ua]);
    globals[fa] = total_fa.mul(globals[fa]);
    globals[hand] = total_fa.mul(globals[hand]);
    for (0..rig.model.nodes.len) |i| {
        if (desc[i]) globals[i] = total_fa.mul(globals[i]);
    }
}

/// Builds the skinned body (into `skinned`, packed at `slot`) and the gear +
/// weapon (into `gear`). Returns muzzle position/direction in world space.
pub fn build(
    rig: *const Rig,
    st: *const State,
    a: *const game.Agent,
    skinned: []mesh.Vertex,
    gear: *mesh.Builder,
    accent: [3]f32,
    carrying: bool,
    design: *const agents.Design,
    /// GPU-skinned agent mesh: receive the bone palette instead of CPU
    /// skinning into `skinned` (and skip the box outfit)
    bones_out: ?*[MAX_BONES]Mat4,
    /// the renderer draws a sculpted model at `gun_xf`: no box gun
    skip_gun: bool,
) Built {
    const md = &rig.model;
    const n = md.nodes.len;

    // ---- locomotion pose
    var p = &pose_buf;
    p.* = gltf.Pose.rest(md);
    const ph = if (moving_backwards(st)) 1 - st.phase else st.phase;
    const sp = st.speed;
    sampleInto(p, rig, rig.a_idle, @mod(st.time / md.animations[rig.a_idle].duration, 1), true);
    const w_walk = m.clamp(sp / 1.8, 0, 1);
    const w_jog = m.clamp((sp - 2.6) / 2.2, 0, 1);
    const w_sprint = m.clamp((sp - 6.3) / 1.0, 0, 1) * 0.5;
    blendAnim(p, rig, rig.a_walk, ph, true, w_walk);
    blendAnim(p, rig, rig.a_jog, ph, true, w_jog);
    blendAnim(p, rig, rig.a_sprint, ph, true, w_sprint);
    if (st.crouch > 0.01) {
        tmp_pose = gltf.Pose.rest(md);
        var cp = tmp_pose;
        sampleInto(&cp, rig, rig.a_cidle, @mod(st.time / md.animations[rig.a_cidle].duration, 1), true);
        const w_cf = m.clamp(sp / 1.5, 0, 1);
        if (w_cf > 0.01) {
            var cf = cp;
            sampleInto(&cf, rig, rig.a_cfwd, ph, true);
            cp.blendFrom(&cf, w_cf, n);
        }
        p.blendFrom(&cp, st.crouch, n);
    }
    blendAnim(p, rig, rig.a_air, @mod(st.time, 1), true, st.air);
    if (st.land > 0) blendAnim(p, rig, rig.a_land, 1 - st.land, false, st.land * st.land_w);

    // ---- upper body aim layer (pitch blend), reload overrides
    const alive = a.alive;
    if (alive) {
        var aim = p.*;
        const aim_t = 0.0;
        aim.sample(&md.animations[rig.a_aim_mid], aim_t, false);
        const up = m.clamp(a.pitch / 1.0, 0, 1);
        const dn = m.clamp(-a.pitch / 1.0, 0, 1);
        if (up > 0) {
            var t2 = aim;
            t2.sample(&md.animations[rig.a_aim_up], 0, false);
            aim.blendFrom(&t2, up, n);
        }
        if (dn > 0) {
            var t2 = aim;
            t2.sample(&md.animations[rig.a_aim_down], 0, false);
            aim.blendFrom(&t2, dn, n);
        }
        p.blendMasked(&aim, 1, rig.upper[0..n]);
        if (st.reload > 0.01) {
            const w = wpn.get(a.weapon());
            const k = m.clamp((w.reload_time - a.reload_t) / w.reload_time, 0, 1);
            blendAnimMasked(p, rig, rig.a_reload, k * md.animations[rig.a_reload].duration, false, st.reload);
        }
        // strafe: legs turn, torso counter-turns to keep aiming forward
        const hy = st.hip_yaw;
        p.local[rig.n_hips].r = gltf.Quat.axisAngle(rig.up_hips, -hy).mul(p.local[rig.n_hips].r);
        p.local[rig.n_spine1].r = gltf.Quat.axisAngle(rig.up_spine1, hy).mul(p.local[rig.n_spine1].r);
        // hit reaction: the chest gives with the bullet, then recovers
        if (st.flinch > 0) {
            const f = st.flinch * st.flinch * (3 - 2 * st.flinch); // ease out
            const bend = -st.flinch_z * 0.32 * f;
            const lean = st.flinch_x * 0.22 * f;
            p.local[rig.n_chest].r = gltf.Quat.axisAngle(V(1, 0, 0), bend).mul(gltf.Quat.axisAngle(V(0, 0, 1), lean)).mul(p.local[rig.n_chest].r);
            if (st.flinch_head) p.local[rig.n_head].r = gltf.Quat.axisAngle(V(1, 0, 0), bend * 1.8 - 0.25 * f).mul(p.local[rig.n_head].r);
        }
        if (st.kick > 0) {
            const kk = st.kick * st.kick;
            p.local[rig.n_chest].r = gltf.Quat.axisAngle(V(1, 0, 0), -0.12 * kk).mul(p.local[rig.n_chest].r);
        }
    } else {
        tmp_pose = p.*;
        sampleInto(&tmp_pose, rig, rig.a_death, m.clamp(st.death / md.animations[rig.a_death].duration, 0, 1), false);
        p.blendFrom(&tmp_pose, m.clamp(st.death * 8, 0, 1), n);
    }

    p.globals(md, globals[0..n]);

    // ---- weapon frame in model space (model faces +Z)
    const scale: f32 = game.STAND_H / 1.83;
    // dead: slide a little with the killing shot (most of it in the first 0.3 s)
    const slide = if (alive) 0 else 1 - @exp(-st.death * 9);
    const root = Mat4.translate(a.pos.add(st.knock.scale(slide))).mul(Mat4.rotY(-a.yaw)).mul(FLIP).mul(Mat4.scaling(.{ .x = scale, .y = scale, .z = scale }));
    var res: Built = .{ .muzzle = a.pos.add(.{ .y = 1.4 }), .muzzle_dir = m.dirFromAngles(a.yaw, a.pitch) };
    if (alive) {
        const gi = models.gunInfo(a.weapon());
        const chest = pos(globals[rig.n_chest]);
        const shoulder_y = chest.y + 0.12;
        const w = wpn.get(a.weapon());
        var drop: f32 = 0;
        if (a.reload_t > 0) drop = @sin(m.clamp((w.reload_time - a.reload_t) / w.reload_time, 0, 1) * std.math.pi);
        const kick = if (a.muzzle_t > 0) @as(f32, 0.025) else 0;
        const hold = if (gi.two_handed_pistol) V(-0.03, -0.05, 0.44) else V(-0.12, -0.1, 0.24);
        // aim pitch in model space: rotating forward (+Z) up means rotX(-pitch)
        const aim = Mat4.translate(V(chest.x * 0.3, shoulder_y, chest.z))
            .mul(Mat4.rotX(-(a.pitch - drop * 0.5)))
            .mul(Mat4.translate(hold.add(V(0, -drop * 0.05, -kick))))
            .mul(FLIP); // gun space faces -Z
        const grip = aim.mulPoint(.zero);
        const support = if (drop > 0.3) aim.mulPoint(V(-0.02, -0.12, -0.08)) else aim.mulPoint(gi.support);
        armIk(rig, rig.n_ua_r, rig.n_fa_r, rig.n_hand_r, rig.hand_r_desc[0..n], grip, V(-0.8, -1, -0.3));
        armIk(rig, rig.n_ua_l, rig.n_fa_l, rig.n_hand_l, rig.hand_l_desc[0..n], support, V(0.8, -1, -0.2));

        const saved = gear.xf;
        gear.xf = root.mul(aim).mul(Mat4.scaling(.{ .x = 1 / scale, .y = 1 / scale, .z = 1 / scale }));
        if (!skip_gun) models.buildGun(gear, a.weapon(), accent, a.skins[@intFromEnum(a.weapon())]);
        res.gun_xf = gear.xf;
        const mz = gear.xf.mulPoint(gi.muzzle);
        res.muzzle = mz;
        res.muzzle_dir = gear.xf.mulPoint(gi.muzzle.add(V(0, 0, -1))).sub(mz).norm();
        gear.xf = saved;
    }

    // ---- skinning
    for (md.joints, 0..) |j, i| skin[i] = root.mul(globals[j]).mul(md.inverse_bind[i]);
    if (bones_out) |bo| {
        for (0..@min(md.joints.len, MAX_BONES)) |i| bo[i] = skin[i];
        if (carrying) agents.buildCarry(gear, root.mul(boneFrame(rig.n_chest)));
        return res;
    }
    var mc: [6][4]u8 = undefined;
    var mm: [6][4]u8 = undefined;
    for (0..6) |ri| {
        const s = agents.regionSurface(design, @enumFromInt(ri));
        mc[ri] = s.packColor();
        mm[ri] = s.packMat(1);
    }
    for (md.verts, 0..) |v, vi| {
        var x: [12]f32 = @splat(0);
        inline for (0..4) |k| {
            const w = v.weights[k];
            if (w > 0) {
                const s = &skin[v.joints[k]].m;
                inline for (0..3) |col| {
                    inline for (0..3) |row| x[col * 3 + row] += s[col * 4 + row] * w;
                }
                x[9] += s[12] * w;
                x[10] += s[13] * w;
                x[11] += s[14] * w;
            }
        }
        const pp = v.pos;
        const nn = v.nrm;
        const px = x[0] * pp.x + x[3] * pp.y + x[6] * pp.z + x[9];
        const py = x[1] * pp.x + x[4] * pp.y + x[7] * pp.z + x[10];
        const pz = x[2] * pp.x + x[5] * pp.y + x[8] * pp.z + x[11];
        var nx = x[0] * nn.x + x[3] * nn.y + x[6] * nn.z;
        var ny = x[1] * nn.x + x[4] * nn.y + x[7] * nn.z;
        var nz = x[2] * nn.x + x[5] * nn.y + x[8] * nn.z;
        const il = 1 / @sqrt(@max(nx * nx + ny * ny + nz * nz, 1e-12));
        nx *= il;
        ny *= il;
        nz *= il;
        const mi: usize = @intFromEnum(rig.region[vi]);
        skinned[vi] = .{ .pos = .{ px, py, pz }, .nrm = .{ nx, ny, nz }, .color = mc[mi], .mat = mm[mi] };
    }

    // ---- gear attached to bones
    agents.buildOutfit(gear, .{
        .head = root.mul(boneFrame(rig.n_head)),
        .neck = root.mul(boneFrame(rig.n_neck)),
        .chest = root.mul(boneFrame(rig.n_chest)),
        .spine2 = root.mul(boneFrame(rig.n_spine2)),
        .hips = root.mul(boneFrame(rig.n_hips)),
        .ua_l = root.mul(boneFrame(rig.n_ua_l)),
        .ua_r = root.mul(boneFrame(rig.n_ua_r)),
        .fa_l = root.mul(boneFrame(rig.n_fa_l)),
        .fa_r = root.mul(boneFrame(rig.n_fa_r)),
        .thigh_l = root.mul(boneFrame(rig.n_thigh_l)),
        .thigh_r = root.mul(boneFrame(rig.n_thigh_r)),
        .shin_l = root.mul(boneFrame(rig.n_shin_l)),
        .shin_r = root.mul(boneFrame(rig.n_shin_r)),
    }, design, accent, carrying);
    return res;
}

/// Frame at a bone: origin at the bone, up along the bone's Y axis, facing
/// the model's forward. Gear-local convention: -Z is front, +X is right.
fn boneFrame(node: usize) Mat4 {
    const g = globals[node];
    const up = (Vec3{ .x = g.m[4], .y = g.m[5], .z = g.m[6] }).norm();
    const z_axis = (Vec3{ .x = g.m[8], .y = g.m[9], .z = g.m[10] }).norm();
    // model forward is +Z; derive a forward perpendicular to up
    var fwd = z_axis;
    if (fwd.dot(.{ .z = 1 }) < 0) fwd = fwd.scale(-1);
    fwd = fwd.sub(up.scale(fwd.dot(up))).norm();
    const back = fwd.scale(-1);
    const right = up.cross(back).norm();
    return Mat4.basis(right, up, back, pos(g));
}
