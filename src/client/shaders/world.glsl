@header const m = @import("root").math
@ctype mat4 m.Mat4
@ctype vec4 m.Vec4

// ===========================================================================
// shared helpers
@block common
const float PI = 3.14159265;

float hash12(vec2 p) {
    vec3 p3 = fract(vec3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}
float vnoise(vec2 p) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash12(i), hash12(i + vec2(1.0, 0.0)), u.x),
               mix(hash12(i + vec2(0.0, 1.0)), hash12(i + vec2(1.0, 1.0)), u.x), u.y);
}
float fbm(vec2 p) {
    float s = 0.0;
    float a = 0.5;
    for (int i = 0; i < 4; i++) {
        s += a * vnoise(p);
        p = p * 2.03 + vec2(1.7, 9.2);
        a *= 0.5;
    }
    return s;
}

vec3 skyColor(vec3 dir, vec3 sun, vec3 sun_col, vec3 top, vec3 horizon, float time, float with_sun) {
    float h = dir.y;
    vec3 col;
    if (h >= 0.0) {
        col = mix(horizon, top, pow(h, 0.5));
    } else {
        col = mix(horizon, horizon * vec3(0.62, 0.58, 0.55), clamp(-h * 5.0, 0.0, 1.0));
    }
    float sd = max(dot(dir, sun), 0.0);
    col += sun_col * (pow(sd, 6.0) * 0.05 + pow(sd, 48.0) * 0.18);
    if (with_sun > 0.5) {
        col += sun_col * smoothstep(0.99955, 0.99975, sd) * 14.0;
        if (h > 0.01) {
            vec2 cp = dir.xz / (h + 0.1) * 1.4 + vec2(time * 0.004, time * 0.0015);
            float c = fbm(cp * 1.2);
            c = smoothstep(0.36, 0.78, c) * smoothstep(0.0, 0.25, h);
            // layered, high-altitude overcast: grey bellies, lit edges
            vec3 cloud = mix(horizon * vec3(0.86, 0.88, 0.92), vec3(0.98, 0.98, 1.0) * 1.2, 0.35 + 0.65 * pow(sd, 3.0));
            col = mix(col, cloud, c * 0.85);
        }
    }
    return col;
}
@end

// ===========================================================================
// lit geometry

@vs vs_world
layout(binding = 0) uniform vs_params {
    mat4 vp;
    mat4 model;
    mat4 light_vp;
    vec4 tint;
};

in vec3 position;
in vec3 normal;
in vec4 color0;
in vec4 mat0;

out vec3 v_wpos;
out vec3 v_nrm;
out vec4 v_col;
out vec4 v_mat;
out vec4 v_lpos;
out vec4 v_bpos;
out vec3 v_tan;

void main() {
    vec4 wp = model * vec4(position, 1.0);
    v_bpos = vec4(position, 0.0);
    v_tan = vec3(0.0);
    gl_Position = vp * wp;
    v_wpos = wp.xyz;
    v_nrm = normalize(mat3(model) * normal);
    v_col = color0 * tint;
    v_mat = mat0;
    v_lpos = light_vp * wp;
}
@end

@fs fs_world
@include_block common

layout(binding = 1) uniform fs_params {
    vec4 cam_pos;      // xyz camera, w time
    vec4 sun_dir;      // xyz towards the sun
    vec4 sun_col;
    vec4 sky_top;
    vec4 sky_horizon;
    vec4 ground_col;
    vec4 fog;          // x density, y ambient scale, z sky reflection scale
    vec4 misc;         // x unlit, y emissive gain, z alpha mult, w rim
    vec4 shadow_cfg;   // x GL depth, y origin top-left, z texel, w bias
    vec4 light_pos[8]; // xyz position, w radius (0 = off)
    vec4 light_col[8];
    vec4 tex_scale[2]; // 1 / metres per repeat, per material layer
};

layout(binding = 1) uniform texture2DArray mat_albedo;
layout(binding = 2) uniform texture2DArray mat_normal;
layout(binding = 1) uniform sampler mat_smp;

layout(binding = 0) uniform texture2D shadow_map;
layout(binding = 0) uniform sampler shadow_smp;
@image_sample_type shadow_map depth
@sampler_type shadow_smp comparison

in vec3 v_wpos;
in vec3 v_nrm;
in vec4 v_col;
in vec4 v_mat;
in vec4 v_lpos;
// bind-pose position (agents: xyz in the mesh's own space, w = 1)
in vec4 v_bpos;
// agents' hair: the direction the hair flows (world space)
in vec3 v_tan;
out vec4 frag_color;

float shadowTerm(vec3 n, vec3 l) {
    vec3 ndc = v_lpos.xyz / v_lpos.w;
    vec2 uv = ndc.xy * 0.5 + 0.5;
    if (shadow_cfg.y > 0.5) uv.y = 1.0 - uv.y;
    float depth = shadow_cfg.x > 0.5 ? ndc.z * 0.5 + 0.5 : ndc.z;
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || depth > 1.0) return 1.0;
    float slope = 1.0 - max(dot(n, l), 0.0);
    depth -= shadow_cfg.w * (1.0 + 3.0 * slope);
    float t = shadow_cfg.z;
    float s = 0.0;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            s += texture(sampler2DShadow(shadow_map, shadow_smp), vec3(uv + vec2(float(x), float(y)) * t * 1.2, depth));
        }
    }
    return s / 9.0;
}

vec2 planarUV(vec3 p, vec3 n) {
    vec3 an = abs(n);
    if (an.y > 0.5) return p.xz;
    if (an.x > 0.5) return vec2(p.z, p.y);
    return vec2(p.x, p.y);
}

float tileEdge(vec2 uv, float size) {
    vec2 f = fract(uv / size);
    return min(min(f.x, 1.0 - f.x), min(f.y, 1.0 - f.y)) * size;
}

// Height field used for procedural bump mapping.
float heightFor(int id, vec3 p, vec3 n) {
    vec2 uv = planarUV(p, n);
    if (id == 1) return smoothstep(0.0, 0.025, tileEdge(uv, 1.0)) * 0.5 + vnoise(uv * 11.0) * 0.08;
    if (id == 0) return fbm(uv * 2.5) * 0.35 + vnoise(uv * 18.0) * 0.06;
    if (id == 2) {
        float v = fract(uv.y * 4.0);
        return smoothstep(0.0, 0.08, min(v, 1.0 - v)) * 0.4 + vnoise(vec2(uv.x * 1.5, uv.y * 60.0)) * 0.05;
    }
    if (id == 3) {
        float r = abs(fract(uv.x * 3.0) - 0.5) * 2.0;
        return smoothstep(0.25, 0.6, r) * 0.6;
    }
    if (id == 8) return smoothstep(0.0, 0.02, tileEdge(uv, 2.0)) * 0.3 + vnoise(uv * 7.0) * 0.12 + vnoise(uv * 35.0) * 0.05;
    return 0.0;
}

void main() {
    int id = int(v_mat.x * 255.0 + 0.5);
    float ao = v_mat.w;
    // skin scatters light under the surface, so its creases (eye sockets,
    // nostrils, under the jaw) never go as dark as hard surfaces do
    if (abs(v_mat.x * 255.0 - 6.0) < 0.5) ao = mix(ao, 1.0, 0.4);
    vec3 gn = normalize(v_nrm);
    vec3 n = gn;
    vec3 p = v_wpos;
    vec3 base = pow(v_col.rgb, vec3(2.2));
    float rough = max(v_mat.y, 0.04);
    float metal = v_mat.z;
    vec3 emissive = vec3(0.0);
    vec2 uv = planarUV(p, n);

    if (misc.x > 0.5) {
        frag_color = vec4(base * misc.y, v_col.a * misc.z);
        return;
    }

    if (id == 11) {
        // smoke: soft-edged, noise-broken shell lit by sun + sky
        vec3 Vd = normalize(cam_pos.xyz - p);
        float nd = abs(dot(gn, Vd));
        float t = cam_pos.w;
        float nz = fbm(p.xz * 0.9 + vec2(p.y * 0.7, t * 0.15)) * 0.7 + fbm(p.zy * 1.7 - vec2(t * 0.1, 0.0)) * 0.3;
        float alpha = v_col.a * smoothstep(0.0, 0.55, nd) * (0.55 + 0.6 * nz);
        float wrap = 0.5 + 0.5 * dot(gn, sun_dir.xyz);
        vec3 c = base * (mix(ground_col.rgb, sky_top.rgb, 0.5) * 1.1 + sun_col.rgb * 0.28 * wrap) * (0.8 + 0.3 * nz);
        frag_color = vec4(c, clamp(alpha, 0.0, 1.0) * misc.z);
        return;
    }

    // --- scanned PBR materials (planar mapped)
    int layer = id == 0 ? 0 : id == 1 ? 1 : id == 2 ? 2 : id == 3 ? 3 : id == 8 ? 4 : -1;
    if (layer >= 0) {
        vec4 s0 = tex_scale[0];
        float sc = layer == 0 ? s0.x : layer == 1 ? s0.y : layer == 2 ? s0.z : layer == 3 ? s0.w : tex_scale[1].x;
        vec3 an = abs(gn);
        vec2 tuv;
        vec3 T;
        vec3 B;
        if (an.y > 0.5) { tuv = p.xz; T = vec3(1.0, 0.0, 0.0); B = vec3(0.0, 0.0, 1.0); }
        else if (an.x > 0.5) { tuv = vec2(p.z * sign(gn.x), p.y); T = vec3(0.0, 0.0, sign(gn.x)); B = vec3(0.0, 1.0, 0.0); }
        else { tuv = vec2(-p.x * sign(gn.z), p.y); T = vec3(-sign(gn.z), 0.0, 0.0); B = vec3(0.0, 1.0, 0.0); }
        // break up repetition: per-object offset from the vertex colour seed
        vec3 tc = vec3(tuv * sc, float(layer));
        vec4 alb = texture(sampler2DArray(mat_albedo, mat_smp), tc);
        vec4 nr = texture(sampler2DArray(mat_normal, mat_smp), tc);
        base *= alb.rgb * 2.0;
        rough = clamp(mix(rough, nr.a, 0.85), 0.08, 1.0);
        vec3 tn = nr.xyz * 2.0 - 1.0;
        tn.y = -tn.y; // image rows run top-down
        n = normalize(T * tn.x + B * tn.y + gn * max(tn.z, 0.2));
        if (id == 0) base *= mix(0.72, 1.0, smoothstep(0.0, 1.3, p.y)); // grime near the ground
        if (id == 3) metal = 0.45;
    } else if (id == 7) {
        emissive = base * misc.y;
    } else if (id == 5) { // cloth
        base *= 0.94 + 0.08 * vnoise(uv * 60.0);
    } else if (id == 12) {
        // cast concrete: smooth form panels (1.8 x 0.9 m) with hairline
        // seams and tie holes, faint tonal drift, rain streaks and a damp
        // base on walls
        vec2 ps = vec2(1.8, 0.9);
        vec2 cell = floor(uv / ps);
        vec2 f = uv - cell * ps;
        base *= 0.93 + 0.1 * hash12(cell + 17.0);
        base *= 0.9 + 0.16 * fbm(uv * 0.6);
        base *= 0.97 + 0.05 * vnoise(uv * 9.0);
        float e = min(min(f.x, ps.x - f.x), min(f.y, ps.y - f.y));
        float seam = 1.0 - smoothstep(0.0, 0.008, e);
        vec2 hp = vec2(mod(f.x, 0.6) - 0.3, mod(f.y, 0.45) - 0.225);
        float hole = 1.0 - smoothstep(0.011, 0.019, length(hp));
        base = mix(base, base * 0.5, max(seam * 0.8, hole));
        if (abs(gn.y) < 0.5) {
            float streak = vnoise(vec2(uv.x * 5.0, uv.y * 0.35)) * smoothstep(1.2, 4.8, p.y);
            base *= 1.0 - 0.14 * streak;
            base *= mix(0.82, 1.0, smoothstep(0.0, 0.7, p.y));
        }
        rough = clamp(rough + 0.1 * (vnoise(uv * 4.0) - 0.5) + hole * 0.2, 0.3, 1.0);
    } else if (id == 13) {
        // floor slabs, 2 m: polished stone with soft veins when glossy,
        // otherwise troweled concrete
        vec2 cell = floor(uv / 2.0);
        base *= 0.9 + 0.16 * hash12(cell + 3.0);
        if (rough < 0.5) {
            vec2 w = uv * 0.6 + vec2(fbm(uv * 0.45 + cell * 1.7), fbm(uv * 0.45 - cell * 2.3)) * 1.6;
            float vein = 1.0 - smoothstep(0.0, 0.035, abs(fbm(w) - 0.5));
            // full veins underfoot; on wall slabs only a hint (at wall
            // scale they read as noise)
            base = mix(base, base * 1.7 + 0.015, vein * mix(0.06, 0.2, abs(gn.y)));
            base *= 0.95 + 0.08 * fbm(uv * 1.3);
        } else {
            base *= 0.9 + 0.18 * fbm(uv * 0.8);
            base *= 0.96 + 0.06 * vnoise(uv * 12.0);
        }
        float seam = 1.0 - smoothstep(0.0, 0.012, tileEdge(uv, 2.0));
        if (rough >= 0.5 && abs(gn.y) > 0.9) {
            // lanes: the pattern changes every 6 m block
            float zone = hash12(floor(uv / 6.0) + 11.0);
            if (zone < 0.33) {
                // running-bond pavers, 1 x 0.5 m
                vec2 q = uv / vec2(1.0, 0.5);
                q.x += 0.5 * mod(floor(q.y), 2.0);
                vec2 f = abs(fract(q) - 0.5);
                float e = min((0.5 - f.x) * 1.0, (0.5 - f.y) * 0.5);
                seam = 1.0 - smoothstep(0.0, 0.008, e);
                base *= 0.93 + 0.12 * hash12(floor(q) + 5.0);
            } else if (zone < 0.6) {
                // slabs crossed by an inset steel expansion strip
                float strip = 1.0 - smoothstep(0.03, 0.04, abs(mod(uv.x, 6.0) - 3.0));
                base = mix(base, vec3(0.05, 0.055, 0.06), strip);
                rough = mix(rough, 0.35, strip);
                metal = mix(metal, 0.8, strip);
            }
            // scuffs: faint darker, smoother wear patches
            float wear = smoothstep(0.55, 0.8, fbm(uv * 0.35 + 7.0));
            base *= 1.0 - 0.1 * wear;
            rough -= 0.12 * wear;
        }
        base = mix(base, base * 0.45, seam);
        rough = mix(clamp(rough + 0.06 * (vnoise(uv * 3.0) - 0.5), 0.12, 1.0), 0.9, seam);
    }

    // --- legacy procedural detail (kept for untextured fallbacks)
    if (false) { // plaster
        float big = fbm(uv * 0.35);
        base *= 0.86 + 0.22 * big;
        base *= mix(0.78, 1.0, smoothstep(0.0, 1.4, p.y)); // grime near the ground
        rough = 0.85;
    } else if (id == 1) { // stone tiles
        vec2 cell = floor(uv);
        float hv = hash12(cell);
        float e = tileEdge(uv, 1.0);
        base *= 0.9 + 0.18 * hv;
        base *= 0.92 + 0.12 * vnoise(uv * 3.0);
        float grout = 1.0 - smoothstep(0.0, 0.03, e);
        base = mix(base, base * 0.55, grout);
        rough = mix(0.55 + 0.25 * hv, 0.95, grout);
    } else if (id == 2) { // wood
        float plank = floor(uv.y * 4.0);
        float pv = hash12(vec2(plank, 3.1));
        float grain = vnoise(vec2(uv.x * 1.2 + pv * 10.0, uv.y * 50.0));
        base *= 0.78 + 0.25 * pv + 0.12 * grain;
        rough = 0.75;
    } else if (id == 3) { // ribbed painted metal
        float chips = smoothstep(0.72, 0.8, fbm(uv * 3.0));
        base = mix(base, vec3(0.32, 0.3, 0.28), chips);
        base *= 0.92 + 0.1 * vnoise(uv * 2.0);
        rough = mix(0.4, 0.6, chips);
        metal = mix(0.3, 0.8, chips);
    } else if (id == 8) { // concrete slabs
        base *= 0.84 + 0.22 * fbm(uv * 1.5);
        base *= 0.95 + 0.1 * hash12(floor(uv / 2.0));
        float seam = 1.0 - smoothstep(0.0, 0.02, tileEdge(uv, 2.0));
        base = mix(base, base * 0.6, seam);
        rough = 0.9;
    } else if (id == 7) {
        emissive = base * misc.y;
    } else if (id == 5) { // cloth
        base *= 0.94 + 0.08 * vnoise(uv * 60.0);
    }

    // --- procedural bump (disabled: textured materials carry normal maps)
    if (false) {
        vec3 t = abs(gn.y) > 0.5 ? vec3(1.0, 0.0, 0.0) : normalize(cross(vec3(0.0, 1.0, 0.0), gn));
        vec3 b = cross(gn, t);
        float e = 0.01;
        float h0 = heightFor(id, p, gn);
        float hx = heightFor(id, p + t * e, gn);
        float hy = heightFor(id, p + b * e, gn);
        float strength = id == 1 ? 0.012 : 0.006;
        n = normalize(gn - (t * (hx - h0) + b * (hy - h0)) / e * strength);
    }

    // --- agents: fine surface detail in bind space (it sticks to the body),
    // faded out before it would alias
    bool agent = v_bpos.w > 0.5;
    if (agent) {
        vec3 bp = v_bpos.xyz;
        float px = length(fwidth(bp));
        if (id == 5) {
            // woven fabric: a fine twill plus slubs
            float f = 2200.0;
            float fade = 1.0 - smoothstep(0.15, 0.5, px * f / 6.2832);
            float tw = sin((bp.x + bp.y) * f) * sin((bp.z - bp.y) * f * 0.9);
            base *= 1.0 + fade * (0.05 * tw + 0.05 * (vnoise(vec2(bp.x + bp.z, bp.y) * 900.0) - 0.5));
            rough = clamp(rough + fade * 0.05 * tw, 0.04, 1.0);
        } else if (id == 6) {
            // skin: faint pores and mottling
            float fade = 1.0 - smoothstep(0.15, 0.5, px * 1500.0 / 6.2832);
            float po = vnoise(vec2(bp.x * 1500.0 + bp.z * 700.0, bp.y * 1500.0));
            base *= 1.0 + fade * 0.04 * (po - 0.5);
            rough = clamp(rough + fade * 0.1 * (po - 0.5), 0.04, 1.0);
        } else if (id == 4 || id == 9) {
            // leather / rubber: pebbled grain
            float fade = 1.0 - smoothstep(0.15, 0.5, px * 1200.0 / 6.2832);
            float g = vnoise(vec2(bp.x * 1200.0 + bp.y * 300.0, bp.z * 1200.0 - bp.y * 500.0));
            base *= 1.0 + fade * 0.06 * (g - 0.5);
            rough = clamp(rough + fade * 0.15 * (g - 0.5), 0.04, 1.0);
        }
    }

    // --- lighting
    vec3 V = normalize(cam_pos.xyz - p);
    vec3 L = sun_dir.xyz;
    float NdL = max(dot(n, L), 0.0);
    float NdV = max(dot(n, V), 1e-3);
    vec3 H = normalize(L + V);
    float NdH = max(dot(n, H), 0.0);
    float a = rough * rough;
    float a2 = a * a;
    float dd = NdH * NdH * (a2 - 1.0) + 1.0;
    float D = a2 / (PI * dd * dd);
    vec3 F0 = mix(vec3(0.04), base, metal);
    vec3 F = F0 + (1.0 - F0) * pow(1.0 - max(dot(H, V), 0.0), 5.0);
    float k = (rough + 1.0) * (rough + 1.0) / 8.0;
    float G = (NdL / (NdL * (1.0 - k) + k)) * (NdV / (NdV * (1.0 - k) + k));
    vec3 spec = D * F * G / max(4.0 * NdL * NdV, 1e-3);
    vec3 kd = (1.0 - F) * (1.0 - metal);

    float sh = NdL > 0.0 ? shadowTerm(gn, L) : 0.0;
    vec3 direct = (kd * base + spec * PI) * sun_col.rgb * NdL * sh;
    if (agent) {
        // wrapped diffuse: light bleeds past the terminator (cloth, skin);
        // skin warms where it turns away from the light
        float w = id == 6 ? 0.45 : 0.25;
        float ndl_raw = dot(n, L);
        float wrap = clamp((ndl_raw + w) / (1.0 + w), 0.0, 1.0);
        float shw = ndl_raw > -w ? shadowTerm(gn, L) : 0.0;
        vec3 diff = kd * base * wrap;
        if (id == 6) {
            float band = wrap * (1.0 - smoothstep(0.0, 0.5, ndl_raw + 0.1));
            diff += kd * base * vec3(0.42, 0.16, 0.08) * band * 0.7; // gentler on deep skin tones
        }
        vec3 sp = spec * PI * NdL;
        if (id == 15) {
            // two lobes along the strands (Kajiya-Kay): a tight white shine
            // and a broad tinted one shifted towards the tips
            vec3 T = normalize(v_tan - n * dot(v_tan, n));
            float th1 = dot(normalize(T + n * 0.08), H);
            float th2 = dot(normalize(T - n * 0.12), H);
            float s1 = pow(sqrt(max(1.0 - th1 * th1, 0.0)), 48.0);
            float s2 = pow(sqrt(max(1.0 - th2 * th2, 0.0)), 14.0);
            // no shine down in the grooves between clumps: there the strand
            // direction bends sharply and a tight lobe draws white cracks
            float open = smoothstep(0.45, 0.9, ao);
            sp = (vec3(0.14) * s1 * open + base * 1.6 * s2 * 0.3 * mix(0.4, 1.0, open)) * smoothstep(-0.1, 0.3, ndl_raw);
        }
        direct = (diff + sp) * sun_col.rgb * max(shw, 0.0);
    }

    // local point lights (muzzle flashes, explosions, lamps)
    for (int i = 0; i < 8; i++) {
        float rad = light_pos[i].w;
        if (rad <= 0.0) continue;
        vec3 Lv = light_pos[i].xyz - p;
        float d2 = dot(Lv, Lv);
        float fall = clamp(1.0 - d2 / (rad * rad), 0.0, 1.0);
        fall = fall * fall / (1.0 + d2);
        if (fall <= 0.0) continue;
        vec3 Li = Lv * inversesqrt(max(d2, 1e-4));
        float nl = max(dot(n, Li), 0.0);
        vec3 Hi = normalize(Li + V);
        float sp = pow(max(dot(n, Hi), 0.0), mix(64.0, 8.0, rough)) * (1.0 - rough) * 2.0;
        direct += (kd * base + vec3(sp) * F0 * 4.0) * light_col[i].rgb * nl * fall;
    }

    // hemisphere ambient + sky reflection, occluded by baked AO
    float up = n.y * 0.5 + 0.5;
    vec3 amb_col = mix(ground_col.rgb, mix(sky_horizon.rgb, sky_top.rgb, 0.5), up);
    vec3 ambient = kd * base * amb_col * ao * fog.y;
    vec3 R = reflect(-V, n);
    vec3 env = mix(ground_col.rgb, sky_horizon.rgb, smoothstep(-0.2, 0.3, R.y));
    vec3 Fr = F0 + (max(vec3(1.0 - rough), F0) - F0) * pow(1.0 - NdV, 5.0);
    // hair: the groove walls between clumps face away at grazing angles and
    // would mirror the sky as white lines; keep reflection on the open locks
    if (id == 15) Fr *= 0.5 * smoothstep(0.45, 0.9, ao);
    ambient += env * Fr * ao * fog.z;

    // soft rim to separate characters from the background
    // (hair: not in the grooves between clumps, where it drew white lines)
    float rim_k = id == 15 ? smoothstep(0.55, 0.95, ao) : 1.0;
    ambient += misc.w * pow(1.0 - NdV, 3.0) * sky_horizon.rgb * 0.5 * ao * ao * rim_k;
    // bounce from the sunlit floor: vertical faces near the ground pick up
    // a warm fill (strongest at the foot, fading with height)
    {
        float side = 1.0 - abs(n.y);
        float fall = exp(-max(p.y, 0.0) / 2.2);
        ambient += kd * base * sun_col.rgb * vec3(0.52, 0.5, 0.47) * 0.085 * side * fall * ao * sun_dir.y;
    }
    if (agent) {
        // a character fill: soft light from the viewer's side so agents in
        // shade keep their colours and forms
        ambient += kd * base * sky_horizon.rgb * (0.12 + 0.22 * max(dot(n, V), 0.0)) * ao;
    }

    vec3 col = direct + ambient + emissive;

    // aerial perspective towards the sky colour
    vec3 vd = p - cam_pos.xyz;
    float dist = length(vd);
    float f = 1.0 - exp(-dist * fog.x);
    vec3 fogc = skyColor(vd / max(dist, 1e-3), L, sun_col.rgb, sky_top.rgb, sky_horizon.rgb, cam_pos.w, 0.0);
    col = mix(col, fogc, f);

    frag_color = vec4(col, v_col.a * misc.z);
}
@end

@program world vs_world fs_world

// ===========================================================================
// shadow depth pass

@vs vs_shadow
layout(binding = 0) uniform shadow_params {
    mat4 light_mvp;
};
in vec3 position;
void main() {
    gl_Position = light_mvp * vec4(position, 1.0);
}
@end

@fs fs_shadow
void main() {
}
@end

@program shadow vs_shadow fs_shadow

// ===========================================================================
// sky (fullscreen triangle, drawn first)

@vs vs_sky
layout(binding = 0) uniform sky_vs_params {
    vec4 cam_fwd;
    vec4 cam_right; // scaled by tan(fov_x / 2)
    vec4 cam_up;    // scaled by tan(fov_y / 2)
};
out vec3 ray;
void main() {
    vec2 p = vec2(float((gl_VertexIndex << 1) & 2), float(gl_VertexIndex & 2)) * 2.0 - 1.0;
    gl_Position = vec4(p, 0.0, 1.0);
    ray = cam_fwd.xyz + cam_right.xyz * p.x + cam_up.xyz * p.y;
}
@end

@fs fs_sky
@include_block common
layout(binding = 1) uniform sky_fs_params {
    vec4 sun_dir;
    vec4 sun_col;
    vec4 sky_top;
    vec4 sky_horizon;
    vec4 time;
};
in vec3 ray;
out vec4 frag_color;
void main() {
    vec3 d = normalize(ray);
    frag_color = vec4(skyColor(d, sun_dir.xyz, sun_col.rgb, sky_top.rgb, sky_horizon.rgb, time.x, 1.0), 1.0);
}
@end

@program sky vs_sky fs_sky

// ===========================================================================
// enemy outline: the body drawn again, back faces only, pushed out along
// the normals by a fixed number of pixels and filled flat. The real body
// covers the inside, so a thin rim is left; depth-tested, so never through
// walls.

@vs vs_outline
layout(binding = 0) uniform outline_vs_params {
    mat4 vp;
    vec4 px; // xy: outline width in clip units (2 * pixels / size)
};

in vec3 position;
in vec3 normal;

void main() {
    vec4 c = vp * vec4(position, 1.0);
    vec2 d = (vp * vec4(normal, 0.0)).xy;
    float l = length(d);
    d = l > 1e-5 ? d / l : vec2(0.0);
    c.xy += d * px.xy * c.w;
    gl_Position = c;
}
@end

@fs fs_outline
layout(binding = 1) uniform outline_fs_params {
    vec4 outline_col;
};

out vec4 frag_color;

void main() {
    frag_color = outline_col;
}
@end

@program outline vs_outline fs_outline

// ===========================================================================
// skinned agents: the mesh lives on the GPU in bind pose; each draw blends
// up to four of the agent's bone matrices per vertex. Material 14 is the
// team light: lit as emissive in the team's colour.

@block skin
#define MAX_BONES 56
#define SKIN_MATRIX(JJ, WW) (bones[int(JJ.x * 255.0 + 0.5)] * WW.x + bones[int(JJ.y * 255.0 + 0.5)] * WW.y + bones[int(JJ.z * 255.0 + 0.5)] * WW.z + bones[int(JJ.w * 255.0 + 0.5)] * WW.w)
@end

@vs vs_skinned
@include_block skin
layout(binding = 0) uniform skin_vs_params {
    mat4 vp;
    mat4 light_vp;
    vec4 tint;
    vec4 team;
    mat4 bones[MAX_BONES];
};

in vec3 position;
in vec3 normal;
in vec4 color0;
in vec4 mat0;
in vec4 joints;
in vec4 weights;

out vec3 v_wpos;
out vec3 v_nrm;
out vec4 v_col;
out vec4 v_mat;
out vec4 v_lpos;
out vec4 v_bpos;
out vec3 v_tan;

void main() {
    mat4 s = SKIN_MATRIX(joints, weights);
    vec4 wp = s * vec4(position, 1.0);
    v_bpos = vec4(position, 1.0);
    // hair flows out from the crown
    v_tan = mat3(s) * normalize(position - vec3(0.0, 1.8, -0.03));
    gl_Position = vp * wp;
    v_wpos = wp.xyz;
    v_nrm = normalize(mat3(s) * normal);
    v_col = color0 * tint;
    v_mat = mat0;
    if (abs(mat0.x * 255.0 - 14.0) < 0.5) {
        v_col = vec4(team.rgb, 1.0);
        v_mat.x = 7.0 / 255.0;
    }
    v_lpos = light_vp * wp;
}
@end

@program world_skinned vs_skinned fs_world

@vs vs_shadow_skinned
@include_block skin
layout(binding = 0) uniform skin_shadow_params {
    mat4 light_mvp;
    mat4 bones[MAX_BONES];
};
in vec3 position;
in vec4 joints;
in vec4 weights;
void main() {
    gl_Position = light_mvp * (SKIN_MATRIX(joints, weights) * vec4(position, 1.0));
}
@end

@program shadow_skinned vs_shadow_skinned fs_shadow

@vs vs_outline_skinned
@include_block skin
layout(binding = 0) uniform skin_outline_params {
    mat4 vp;
    vec4 px;
    vec4 cam; // xyz: eye, w: how far to sink the shell behind the body (m)
    mat4 bones[MAX_BONES];
};
in vec3 position;
in vec3 normal;
in vec4 joints;
in vec4 weights;
void main() {
    mat4 s = SKIN_MATRIX(joints, weights);
    // sink the shell away from the eye so that the body's own front faces
    // hide creases inside the silhouette (eyes, folds, hair clumps)
    vec3 wp = (s * vec4(position, 1.0)).xyz;
    wp += normalize(wp - cam.xyz) * cam.w;
    vec4 c = vp * vec4(wp, 1.0);
    vec2 d = (vp * vec4(mat3(s) * normal, 0.0)).xy;
    float l = length(d);
    d = l > 1e-5 ? d / l : vec2(0.0);
    c.xy += d * px.xy * c.w;
    gl_Position = c;
}
@end

@program outline_skinned vs_outline_skinned fs_outline
