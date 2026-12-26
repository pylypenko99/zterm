cbuffer Globals : register(b0) { float2 inv_size; float2 pad; };
Texture2D<float4> atlas : register(t0);

struct Instance {
    int2 pos : POS;
    uint2 size : SIZE;
    uint2 uv : UV;
    uint2 kind : KIND;
    float4 color : COLOR;
    uint id : SV_VertexID;
};
struct Varying {
    float4 pos : SV_Position;
    float2 uv : UV;
    float2 local : LOCAL;
    nointerpolation uint2 kind : KIND;
    nointerpolation float2 size : SIZE;
    nointerpolation float4 color : COLOR;
};

Varying vs(Instance i) {
    float2 corner = float2(i.id & 1, i.id >> 1);
    float2 p = i.pos + corner * i.size;
    Varying o;
    o.pos = float4(p.x * inv_size.x * 2 - 1, 1 - p.y * inv_size.y * 2, 0, 1);
    o.uv = i.uv + corner * i.size;
    // Decorations continue their pattern across cells.
    o.local = float2(p.x, corner.y * i.size.y);
    o.kind = i.kind;
    o.size = i.size;
    o.color = i.color;
    return o;
}

struct Output { float4 color : SV_Target0; float4 cover : SV_Target1; };

Output ps(Varying i) {
    Output o;
    o.color = float4(i.color.rgb, 1);
    float a = i.color.a;
    if (i.kind.x == 1) { // subpixel glyph
        float3 t = atlas.Load(int3(i.uv, 0)).rgb * a;
        o.cover = float4(t, max(t.r, max(t.g, t.b)));
        return o;
    }
    if (i.kind.x == 4) { // color RGBA glyph (emoji)
        float4 px = atlas.Load(int3(i.uv, 0));
        o.color = float4(px.rgb, 1);
        o.cover = px.a * a;
        return o;
    }
    float period = i.kind.y;
    if (i.kind.x == 2) { // curly underline
        float mid = i.size.y * 0.5;
        float thick = max(1, i.size.y * 0.2);
        float y = mid + (mid - thick) * sin(i.local.x * 6.2831853 / period);
        a *= saturate(thick * 0.5 + 0.5 - abs(i.local.y - y));
    } else if (i.kind.x == 3) { // dotted or dashed
        a *= frac(i.local.x / period) < 0.5 ? 1 : 0;
    }
    o.cover = a;
    return o;
}