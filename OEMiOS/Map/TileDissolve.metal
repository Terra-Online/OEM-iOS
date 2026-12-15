#include <metal_stdlib>
using namespace metal;

struct TileDissolveVertex {
    float4 position [[position]];
    float2 uv;
};

vertex TileDissolveVertex tileDissolveVertex(uint corner [[vertex_id]], constant float4& rect [[buffer(0)]]) {
    const float2 uv = float2(corner & 1, corner >> 1);
    const float2 p = (rect.xy + uv * rect.zw) * float2(2, -2) + float2(-1, 1);
    return {float4(p, 0, 1), uv};
}

constexpr sampler tileSampling(filter::linear, address::clamp_to_edge);

fragment float4 tileDissolveScene(TileDissolveVertex input [[stage_in]], texture2d<float> tile [[texture(0)]],
                                  constant float& brightness [[buffer(0)]]) {
    float4 color = tile.sample(tileSampling, input.uv);
    color.rgb *= brightness;
    return color;
}

fragment float4 tileDissolveMix(TileDissolveVertex input [[stage_in]],
                                texture2d<float> previous [[texture(0)]], texture2d<float> next [[texture(1)]],
                                constant float4& parameters [[buffer(0)]]) {
    const float2 oldUV = input.uv * parameters.yz;
    const float4 oldColor = any(oldUV > 1.0) ? float4(0) : previous.sample(tileSampling, oldUV);
    return mix(oldColor, next.sample(tileSampling, input.uv), parameters.x);
}
