#version 450

layout(push_constant) uniform ImgParams {
    vec2 inv_size;
    vec2 dst_pos;
    vec2 dst_size;
    vec2 uv0;
    vec2 uv1;
} pc;

layout(location = 0) out vec2 v_uv;

void main() {
    vec2 corner = vec2(float(gl_VertexIndex & 1), float(gl_VertexIndex >> 1));
    vec2 p = pc.dst_pos + corner * pc.dst_size;
    // Vulkan NDC has +Y pointing down.
    gl_Position = vec4(p.x * pc.inv_size.x * 2.0 - 1.0, p.y * pc.inv_size.y * 2.0 - 1.0, 0.0, 1.0);
    v_uv = mix(pc.uv0, pc.uv1, corner);
}
