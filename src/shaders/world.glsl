@header const m = @import("root").math
@ctype mat4 m.Mat4
@ctype vec4 m.Vec4

@vs vs
layout(binding = 0) uniform vs_params {
    mat4 vp;
    mat4 model;
    vec4 tint;
};

in vec3 position;
in vec3 normal;
in vec4 color0;

out vec3 v_wpos;
out vec3 v_nrm;
out vec4 v_col;

void main() {
    vec4 wp = model * vec4(position, 1.0);
    gl_Position = vp * wp;
    v_wpos = wp.xyz;
    v_nrm = normalize(mat3(model) * normal);
    v_col = color0 * tint;
}
@end

@fs fs
layout(binding = 1) uniform fs_params {
    vec4 cam_pos;    // xyz camera
    vec4 fog_color;  // rgb fog, a = density
    vec4 params;     // x = pattern strength, y = unlit (0/1), z = flash (0..1)
};

in vec3 v_wpos;
in vec3 v_nrm;
in vec4 v_col;
out vec4 frag_color;

void main() {
    vec3 n = normalize(v_nrm);
    vec3 sun = normalize(vec3(0.45, 0.85, 0.3));
    float diff = max(dot(n, sun), 0.0);
    float sky = 0.5 + 0.5 * n.y;
    float fill = max(dot(n, normalize(vec3(-0.6, 0.3, -0.4))), 0.0);
    vec3 light = vec3(1.0, 0.96, 0.88) * diff * 0.7
               + vec3(0.55, 0.6, 0.72) * fill * 0.35
               + mix(vec3(0.3, 0.28, 0.32), vec3(0.5, 0.54, 0.62), sky);
    vec3 col = v_col.rgb;

    // procedural tile pattern in world space so surfaces read at speed
    vec3 an = abs(n);
    vec2 uv = an.y > 0.5 ? v_wpos.xz : (an.x > 0.5 ? v_wpos.zy : v_wpos.xy);
    vec2 cell = floor(uv * 0.5);
    float checker = mod(cell.x + cell.y, 2.0);
    vec2 f = fract(uv * 0.5);
    float edge = step(0.97, max(f.x, f.y));
    col *= 1.0 - params.x * (0.06 * checker + 0.18 * edge);

    vec3 lit = mix(col * light, col, params.y);
    float d = length(v_wpos - cam_pos.xyz);
    float fog = 1.0 - exp(-d * fog_color.a);
    vec3 outc = mix(lit, fog_color.rgb, fog);
    outc = mix(outc, vec3(1.0), params.z);
    frag_color = vec4(outc, v_col.a);
}
@end

@program world vs fs
