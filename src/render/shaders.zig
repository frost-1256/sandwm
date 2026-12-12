//! Embedded GLSL ES 1.00 shader sources and custom shader helpers for the
//! sandwm GLES2 rendering pipeline.

const std = @import("std");

pub const quad_vert: [:0]const u8 =
    \\attribute vec2 a_pos;
    \\uniform mat3 u_proj;
    \\uniform vec4 u_rect;
    \\uniform vec4 u_tex_rect;
    \\varying vec2 v_uv;
    \\varying vec2 v_tex_uv;
    \\varying vec2 v_local_px;
    \\
    \\void main() {
    \\    vec2 px = u_rect.xy + a_pos * u_rect.zw;
    \\    vec3 clip = u_proj * vec3(px, 1.0);
    \\    gl_Position = vec4(clip.xy, 0.0, 1.0);
    \\    v_uv = a_pos;
    \\    v_tex_uv = u_tex_rect.xy + a_pos * u_tex_rect.zw;
    \\    v_local_px = a_pos * u_rect.zw;
    \\}
;

pub const background_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform vec4 u_color0;
    \\uniform vec4 u_color1;
    \\uniform vec2 u_dir;
    \\varying vec2 v_uv;
    \\
    \\void main() {
    \\    float t = clamp(dot(v_uv - vec2(0.5), u_dir) + 0.5, 0.0, 1.0);
    \\    vec4 col = mix(u_color0, u_color1, t);
    \\    gl_FragColor = vec4(col.rgb * col.a, col.a);
    \\}
;

pub const shadow_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform vec2 u_quad_size;
    \\uniform vec2 u_box_size;
    \\uniform float u_radius;
    \\uniform float u_range;
    \\uniform vec4 u_color;
    \\uniform float u_opacity;
    \\uniform vec2 u_offset;
    \\uniform float u_clip_interior;
    \\varying vec2 v_local_px;
    \\
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\
    \\void main() {
    \\    vec2 p = v_local_px - u_quad_size * 0.5;
    \\    float r = min(u_radius, min(u_box_size.x, u_box_size.y) * 0.5);
    \\    float d = sdRoundedBox(p, u_box_size * 0.5, r);
    \\    float norm = clamp(max(d, 0.0) / max(u_range, 0.001), 0.0, 1.0);
    \\    float falloff = 1.0 - smoothstep(0.0, 1.0, norm);
    \\    falloff = falloff * falloff;
    \\    float a = u_color.a * falloff * u_opacity;
    \\    if (u_clip_interior > 0.5) {
    \\        float d_win = sdRoundedBox(p + u_offset, u_box_size * 0.5, r);
    \\        a *= smoothstep(-0.5, 0.5, d_win);
    \\    }
    \\    gl_FragColor = vec4(u_color.rgb * a, a);
    \\}
;

pub const blur_down_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_halfpixel;
    \\uniform float u_offset;
    \\varying vec2 v_tex_uv;
    \\
    \\void main() {
    \\    vec2 uv = v_tex_uv;
    \\    vec2 o = u_halfpixel * u_offset;
    \\    vec4 sum = texture2D(u_tex, uv) * 4.0;
    \\    sum += texture2D(u_tex, clamp(uv - o, 0.0, 1.0));
    \\    sum += texture2D(u_tex, clamp(uv + o, 0.0, 1.0));
    \\    sum += texture2D(u_tex, clamp(uv + vec2(o.x, -o.y), 0.0, 1.0));
    \\    sum += texture2D(u_tex, clamp(uv - vec2(o.x, -o.y), 0.0, 1.0));
    \\    gl_FragColor = sum / 8.0;
    \\}
;

pub const blur_up_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_halfpixel;
    \\uniform float u_offset;
    \\varying vec2 v_tex_uv;
    \\
    \\void main() {
    \\    vec2 uv = v_tex_uv;
    \\    vec2 o = u_halfpixel * u_offset;
    \\    vec4 sum = texture2D(u_tex, clamp(uv + vec2(-o.x * 2.0, 0.0), 0.0, 1.0));
    \\    sum += texture2D(u_tex, clamp(uv + vec2(-o.x, o.y), 0.0, 1.0)) * 2.0;
    \\    sum += texture2D(u_tex, clamp(uv + vec2(0.0, o.y * 2.0), 0.0, 1.0));
    \\    sum += texture2D(u_tex, clamp(uv + vec2(o.x, o.y), 0.0, 1.0)) * 2.0;
    \\    sum += texture2D(u_tex, clamp(uv + vec2(o.x * 2.0, 0.0), 0.0, 1.0));
    \\    sum += texture2D(u_tex, clamp(uv + vec2(o.x, -o.y), 0.0, 1.0)) * 2.0;
    \\    sum += texture2D(u_tex, clamp(uv + vec2(0.0, -o.y * 2.0), 0.0, 1.0));
    \\    sum += texture2D(u_tex, clamp(uv + vec2(-o.x, -o.y), 0.0, 1.0)) * 2.0;
    \\    gl_FragColor = sum / 12.0;
    \\}
;

pub const rounded_blur_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_fb_size;
    \\uniform vec2 u_size;
    \\uniform float u_radius;
    \\varying vec2 v_local_px;
    \\
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\
    \\void main() {
    \\    vec2 p = v_local_px - u_size * 0.5;
    \\    float r = min(u_radius, min(u_size.x, u_size.y) * 0.5);
    \\    float mask = 1.0;
    \\    if (r > 0.001) {
    \\        float d = sdRoundedBox(p, u_size * 0.5, r);
    \\        mask = 1.0 - smoothstep(-0.5, 0.5, d);
    \\    }
    \\    vec2 screen_uv = clamp(gl_FragCoord.xy / u_fb_size, 0.0, 1.0);
    \\    vec4 blur_col = texture2D(u_tex, screen_uv);
    \\    gl_FragColor = vec4(blur_col.rgb * mask, mask);
    \\}
;

const rounded_tex_body =
    \\precision mediump float;
    \\uniform SAMPLER_TYPE u_tex;
    \\uniform vec2 u_size;
    \\uniform float u_radius;
    \\uniform float u_opacity;
    \\uniform float u_has_alpha;
    \\uniform float u_clip_enabled;
    \\uniform vec2 u_clip_offset;
    \\uniform vec2 u_clip_size;
    \\uniform float u_clip_radius;
    \\varying vec2 v_tex_uv;
    \\varying vec2 v_local_px;
    \\
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\
    \\void main() {
    \\    vec2 p = v_local_px - u_size * 0.5;
    \\    float r = min(u_radius, min(u_size.x, u_size.y) * 0.5);
    \\    float mask = 1.0;
    \\    if (r > 0.001) {
    \\        float d = sdRoundedBox(p, u_size * 0.5, r);
    \\        mask = 1.0 - smoothstep(-0.5, 0.5, d);
    \\    }
    \\    if (u_clip_enabled > 0.5) {
    \\        vec2 cp = (v_local_px + u_clip_offset) - u_clip_size * 0.5;
    \\        float cr = min(u_clip_radius, min(u_clip_size.x, u_clip_size.y) * 0.5);
    \\        if (cr > 0.001) {
    \\            float cd = sdRoundedBox(cp, u_clip_size * 0.5, cr);
    \\            mask *= 1.0 - smoothstep(-0.5, 0.5, cd);
    \\        }
    \\    }
    \\    vec4 texel = texture2D(u_tex, v_tex_uv);
    \\    if (u_has_alpha < 0.5) {
    \\        texel.a = 1.0;
    \\    }
    \\    gl_FragColor = texel * (mask * u_opacity);
    \\}
;

pub const rounded_tex_frag: [:0]const u8 =
    "#define SAMPLER_TYPE sampler2D\n" ++ rounded_tex_body;

pub const rounded_tex_oes_frag: [:0]const u8 =
    "#extension GL_OES_EGL_image_external : require\n" ++
    "#define SAMPLER_TYPE samplerExternalOES\n" ++
    rounded_tex_body;

pub const border_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform vec2 u_outer_size;
    \\uniform vec2 u_inner_size;
    \\uniform float u_radius_inner;
    \\uniform float u_radius_outer;
    \\uniform vec4 u_color0;
    \\uniform vec4 u_color1;
    \\uniform vec2 u_dir;
    \\uniform float u_opacity;
    \\varying vec2 v_uv;
    \\varying vec2 v_local_px;
    \\
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\
    \\void main() {
    \\    vec2 p = v_local_px - u_outer_size * 0.5;
    \\    float d_outer = sdRoundedBox(p, u_outer_size * 0.5, u_radius_outer);
    \\    float d_inner = sdRoundedBox(p, u_inner_size * 0.5, u_radius_inner);
    \\    float outer_mask = 1.0 - smoothstep(-0.5, 0.5, d_outer);
    \\    float inner_mask = smoothstep(-0.5, 0.5, d_inner);
    \\    float ring = outer_mask * inner_mask;
    \\    float t = clamp(dot(v_uv - vec2(0.5), u_dir) + 0.5, 0.0, 1.0);
    \\    vec4 col = mix(u_color0, u_color1, t);
    \\    float a = col.a * ring * u_opacity;
    \\    gl_FragColor = vec4(col.rgb * a, a);
    \\}
;

pub const blit_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\varying vec2 v_tex_uv;
    \\
    \\void main() {
    \\    gl_FragColor = texture2D(u_tex, v_tex_uv);
    \\}
;

pub const rect_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform vec2 u_size;
    \\uniform float u_radius;
    \\uniform vec4 u_color0;
    \\uniform vec4 u_color1;
    \\uniform vec2 u_dir;
    \\uniform float u_opacity;
    \\varying vec2 v_uv;
    \\varying vec2 v_local_px;
    \\
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + vec2(r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\
    \\void main() {
    \\    vec2 p = v_local_px - u_size * 0.5;
    \\    float r = min(u_radius, min(u_size.x, u_size.y) * 0.5);
    \\    float mask = 1.0;
    \\    if (r > 0.001) {
    \\        float d = sdRoundedBox(p, u_size * 0.5, r);
    \\        mask = 1.0 - smoothstep(-0.5, 0.5, d);
    \\    }
    \\    float t = clamp(dot(v_uv - vec2(0.5), u_dir) + 0.5, 0.0, 1.0);
    \\    vec4 col = mix(u_color0, u_color1, t);
    \\    float a = col.a * mask * u_opacity;
    \\    gl_FragColor = vec4(col.rgb * a, a);
    \\}
;

pub const line_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform vec2 u_p0;
    \\uniform vec2 u_p1;
    \\uniform float u_half_width;
    \\uniform vec4 u_color;
    \\uniform float u_opacity;
    \\varying vec2 v_local_px;
    \\
    \\void main() {
    \\    vec2 pa = v_local_px - u_p0;
    \\    vec2 ba = u_p1 - u_p0;
    \\    float denom = dot(ba, ba);
    \\    float h = denom > 0.0001 ? clamp(dot(pa, ba) / denom, 0.0, 1.0) : 0.0;
    \\    float d = length(pa - ba * h) - u_half_width;
    \\    float mask = 1.0 - smoothstep(-0.5, 0.5, d);
    \\    float a = u_color.a * mask * u_opacity;
    \\    gl_FragColor = vec4(u_color.rgb * a, a);
    \\}
;

pub const text_frag: [:0]const u8 =
    \\precision mediump float;
    \\uniform sampler2D u_tex;
    \\uniform vec4 u_color;
    \\uniform float u_opacity;
    \\varying vec2 v_tex_uv;
    \\
    \\void main() {
    \\    float alpha = texture2D(u_tex, v_tex_uv).a * u_color.a * u_opacity;
    \\    gl_FragColor = vec4(u_color.rgb * alpha, alpha);
    \\}
;

pub const all_builtin_sources = [_][:0]const u8{
    quad_vert,
    background_frag,
    shadow_frag,
    blur_down_frag,
    blur_up_frag,
    rounded_blur_frag,
    rounded_tex_frag,
    rounded_tex_oes_frag,
    border_frag,
    blit_frag,
    rect_frag,
    line_frag,
    text_frag,
};

/// Rewrites a user-provided GLSL ES 1.00 fragment shader (`sampler2D`) into
/// an external-texture (`samplerExternalOES`) variant so DMA-BUF windows also
/// receive the custom effect when supported by the GLES2 driver.
pub fn buildCustomOesSource(gpa: std.mem.Allocator, src: []const u8) ![:0]u8 {
    const ext_header = "#extension GL_OES_EGL_image_external : require\n";
    const needs_header = std.mem.indexOf(u8, src, "GL_OES_EGL_image_external") == null;

    const replaced = try std.mem.replaceOwned(u8, gpa, src, "sampler2D", "samplerExternalOES");
    defer gpa.free(replaced);

    if (!needs_header) {
        return gpa.dupeZ(u8, replaced);
    }
    const total_len = ext_header.len + replaced.len;
    const out = try gpa.allocSentinel(u8, total_len, 0);
    @memcpy(out[0..ext_header.len], ext_header);
    @memcpy(out[ext_header.len..total_len], replaced);
    return out;
}
