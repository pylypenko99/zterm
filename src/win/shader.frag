#version 450

layout(constant_id = 0) const uint USE_DUAL_SRC = 1u;

layout(push_constant) uniform Globals {
    vec2 inv_size;
    float gamma;
    float contrast;
} pc;

layout(set = 0, binding = 0) uniform sampler2D u_atlas;

layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec2 v_local;
layout(location = 2) flat in uvec2 v_kind;
layout(location = 3) flat in vec2 v_size;
layout(location = 4) flat in vec4 v_color;

layout(location = 0, index = 0) out vec4 out_color;
layout(location = 0, index = 1) out vec4 out_cover;

void main() {
    vec4 col = vec4(v_color.rgb, 1.0);
    float a = v_color.a;
    vec4 cov = vec4(a);

    if (v_kind.x == 1u) { // subpixel glyph
        ivec2 tc = clamp(ivec2(v_uv), ivec2(0), ivec2(2047));
        vec3 cov3 = texelFetch(u_atlas, tc, 0).rgb;
        if (pc.contrast != 1.0) {
            cov3 = pow(max(cov3, vec3(0.0)), vec3(1.0 / max(0.1, pc.contrast)));
        }
        if (pc.gamma > 0.5) {
            float lum = dot(v_color.rgb, vec3(0.299, 0.587, 0.114));
            cov3 = pow(max(cov3, vec3(0.0)), vec3(mix(0.65, 1.0, lum * 0.5)));
        }
        vec3 t = cov3 * a;
        cov = vec4(t, max(t.r, max(t.g, t.b)));
    } else if (v_kind.x == 4u) { // color RGBA glyph (emoji)
        ivec2 tc = clamp(ivec2(v_uv), ivec2(0), ivec2(2047));
        vec4 px = texelFetch(u_atlas, tc, 0);
        col = vec4(px.rgb, 1.0);
        cov = vec4(px.a * a);
    } else {
        float period = max(1.0, float(v_kind.y));
        if (v_kind.x == 2u) { // curly underline
            float mid = v_size.y * 0.5;
            float thick = max(1.0, v_size.y * 0.2);
            float y = mid + (mid - thick) * sin(v_local.x * 6.2831853 / period);
            a *= clamp(thick * 0.5 + 0.5 - abs(v_local.y - y), 0.0, 1.0);
            cov = vec4(a);
        } else if (v_kind.x == 3u) { // dotted or dashed
            a *= fract(v_local.x / period) < 0.5 ? 1.0 : 0.0;
            cov = vec4(a);
        }
    }

    if (USE_DUAL_SRC != 0u) {
        out_color = col;
        out_cover = cov;
    } else {
        out_color = vec4(col.rgb, cov.a);
        out_cover = cov;
    }
}
