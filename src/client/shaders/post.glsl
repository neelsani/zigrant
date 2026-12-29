@header const m = @import("root").math
@ctype vec4 m.Vec4

// Fullscreen triangle; uv origin matches the backend's texture origin.
@vs vs_fullscreen
layout(binding = 0) uniform fs_vs_params {
    vec4 flip; // x = 1 if render targets have a top-left origin
};
out vec2 uv;
void main() {
    vec2 p = vec2(float((gl_VertexIndex << 1) & 2), float(gl_VertexIndex & 2));
    gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
    uv = p;
    if (flip.x > 0.5) uv.y = 1.0 - uv.y;
}
@end

// ---------------------------------------------------------------------------
// bloom downsample (13 tap), optional soft threshold on the first level

@fs fs_down
layout(binding = 1) uniform down_params {
    vec4 texel;  // xy = 1 / source size
    vec4 cfg;    // x threshold, y knee, z 1 = first level
};
layout(binding = 0) uniform texture2D src;
layout(binding = 0) uniform sampler smp;
in vec2 uv;
out vec4 frag_color;

vec3 tap(vec2 o) {
    return texture(sampler2D(src, smp), uv + o * texel.xy).rgb;
}
float luma(vec3 c) {
    return dot(c, vec3(0.2126, 0.7152, 0.0722));
}
void main() {
    vec3 a = tap(vec2(-2.0, -2.0));
    vec3 b = tap(vec2(0.0, -2.0));
    vec3 c = tap(vec2(2.0, -2.0));
    vec3 d = tap(vec2(-2.0, 0.0));
    vec3 e = tap(vec2(0.0, 0.0));
    vec3 f = tap(vec2(2.0, 0.0));
    vec3 g = tap(vec2(-2.0, 2.0));
    vec3 h = tap(vec2(0.0, 2.0));
    vec3 i = tap(vec2(2.0, 2.0));
    vec3 j = tap(vec2(-1.0, -1.0));
    vec3 k = tap(vec2(1.0, -1.0));
    vec3 l = tap(vec2(-1.0, 1.0));
    vec3 mm = tap(vec2(1.0, 1.0));
    vec3 col = e * 0.125 + (a + c + g + i) * 0.03125 + (b + d + f + h) * 0.0625 + (j + k + l + mm) * 0.125;
    if (cfg.z > 0.5) {
        // soft knee threshold; clamp to kill fireflies
        col = min(col, vec3(64.0));
        float br = max(col.r, max(col.g, col.b));
        float soft = clamp(br - cfg.x + cfg.y, 0.0, 2.0 * cfg.y);
        soft = soft * soft / (4.0 * cfg.y + 1e-4);
        float contrib = max(soft, br - cfg.x) / max(br, 1e-4);
        col *= contrib;
        col /= 1.0 + luma(col) * 0.25;
    }
    frag_color = vec4(col, 1.0);
}
@end

@program down vs_fullscreen fs_down

// ---------------------------------------------------------------------------
// bloom upsample (3x3 tent), blended additively into the larger level

@fs fs_up
layout(binding = 1) uniform up_params {
    vec4 texel;  // xy = 1 / source size
    vec4 cfg;    // x radius, y intensity
};
layout(binding = 0) uniform texture2D src;
layout(binding = 0) uniform sampler smp;
in vec2 uv;
out vec4 frag_color;
vec3 tap(vec2 o) {
    return texture(sampler2D(src, smp), uv + o * texel.xy * cfg.x).rgb;
}
void main() {
    vec3 col = tap(vec2(0.0, 0.0)) * 4.0;
    col += (tap(vec2(-1.0, 0.0)) + tap(vec2(1.0, 0.0)) + tap(vec2(0.0, -1.0)) + tap(vec2(0.0, 1.0))) * 2.0;
    col += tap(vec2(-1.0, -1.0)) + tap(vec2(1.0, -1.0)) + tap(vec2(-1.0, 1.0)) + tap(vec2(1.0, 1.0));
    frag_color = vec4(col / 16.0 * cfg.y, 1.0);
}
@end

@program up vs_fullscreen fs_up

// ---------------------------------------------------------------------------
// final composite: exposure, bloom, filmic tonemap, grading, vignette

@fs fs_composite
layout(binding = 1) uniform composite_params {
    vec4 cfg;    // x exposure, y bloom strength, z vignette, w saturation
    vec4 grade;  // rgb shadow tint, w contrast
};
layout(binding = 0) uniform texture2D hdr;
layout(binding = 1) uniform texture2D bloom;
layout(binding = 0) uniform sampler smp;
in vec2 uv;
out vec4 frag_color;

vec3 aces(vec3 x) {
    // Narkowicz fit
    return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
}
void main() {
    vec3 col = texture(sampler2D(hdr, smp), uv).rgb;
    vec3 bl = texture(sampler2D(bloom, smp), uv).rgb;
    col = (col + bl * cfg.y) * cfg.x;
    col = aces(col);
    // grading in display-ish space
    float l = dot(col, vec3(0.2126, 0.7152, 0.0722));
    col = mix(vec3(l), col, cfg.w);
    col = mix(col, col * grade.rgb, (1.0 - l) * 0.35);
    col = clamp((col - 0.5) * grade.w + 0.5, 0.0, 1.0);
    vec2 d = uv - 0.5;
    col *= 1.0 - dot(d, d) * cfg.z;
    col = pow(col, vec3(1.0 / 2.2));
    frag_color = vec4(col, 1.0);
}
@end

@program composite vs_fullscreen fs_composite
