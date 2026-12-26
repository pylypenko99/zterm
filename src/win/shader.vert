#version 450

layout(push_constant) uniform Globals {
    vec2 inv_size;
    float gamma;
    float contrast;
} pc;

layout(location = 0) in ivec2 a_pos;
layout(location = 1) in uvec2 a_size;
layout(location = 2) in uvec2 a_uv;
layout(location = 3) in uvec2 a_kind;
layout(location = 4) in vec4 a_color;

layout(location = 0) out vec2 v_uv;
layout(location = 1) out vec2 v_local;
layout(location = 2) flat out uvec2 v_kind;
layout(location = 3) flat out vec2 v_size;
layout(location = 4) flat out vec4 v_color;

void main() {
    vec2 corner = vec2(float(gl_VertexIndex & 1), float(gl_VertexIndex >> 1));
    vec2 p = vec2(a_pos) + corner * vec2(a_size);
    // Vulkan NDC has +Y pointing down.
    gl_Position = vec4(p.x * pc.inv_size.x * 2.0 - 1.0, p.y * pc.inv_size.y * 2.0 - 1.0, 0.0, 1.0);
    v_uv = vec2(a_uv) + corner * vec2(a_size);
    // Decorations continue their pattern across cells.
    v_local = vec2(p.x, corner.y * float(a_size.y));
    v_kind = a_kind;
    v_size = vec2(a_size);
    v_color = a_color;
}
