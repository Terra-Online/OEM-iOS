#include <metal_stdlib>
using namespace metal;
struct FacilityVertex { float4 a, b, shape; };
struct FacilityVarying { float4 position [[position]]; float2 uv; float2 xz; float dash; float shape; };
vertex FacilityVarying facilityVertex(uint index [[vertex_id]], uint instance [[instance_id]], device const FacilityVertex* vertices [[buffer(0)]],
                                       constant float4x4& matrix [[buffer(1)]], constant float4& screen [[buffer(2)]]) {
    FacilityVertex v = vertices[screen.w > 0 ? instance : index];
    if (screen.w > 0) {
        float2 corner = float2(index & 1, (index >> 1) * 2.0 - 1.0);
        if (v.shape.z == 0) {
            v.b.w = corner.x == 0 ? v.shape.x : v.b.w;
        } else {
            corner.x = corner.x * 2.0 - 1.0;
        }
        v.shape.xy = corner;
    }
    float4 p = matrix * float4(v.a.xyz, 1);
    float2 uv = v.shape.xy;
    if (v.shape.z == 0) {
        float4 q = matrix * float4(v.b.xyz, 1);
        float2 delta = (q.xy - p.xy) * screen.xy;
        float2 side = float2(-delta.y, delta.x) / max(length(delta), 1e-6);
        p = mix(p, q, v.shape.x);
        p.xy += side * (v.shape.y * v.a.w) / screen.xy;
        uv.x = v.b.w * screen.z;
    } else if (v.shape.z < 4) {
        p.xy += v.shape.xy * v.a.w / screen.xy;
    }
    p.z -= 0.000002;
    return { p, uv, v.a.xz, v.shape.w, v.shape.z };
}
fragment float4 facilityFragment(FacilityVarying v [[stage_in]], constant float4& ink [[buffer(0)]],
                                 constant float& opacity [[buffer(1)]]) {
    float alpha = 1.0;
    float3 color = ink.rgb;
    if (v.shape < 0.5 && v.dash > 0 && fmod(v.uv.x, v.dash) > 4.0) discard_fragment();
    if (v.shape == 1 && abs(v.uv.x) > (1.0 - v.uv.y) * 0.5) discard_fragment();
    if (v.shape == 2 && dot(v.uv, v.uv) > 1) discard_fragment();
    if (v.shape >= 4) {
        float phase = (v.uv.x - v.uv.y) / 1.45;
        float pixel = max(fwidth(phase), 0.001);
        float stripe = 1 - smoothstep(0.22 - pixel * 0.5, 0.22 + pixel * 0.5, abs(fract(phase) - 0.5));
        stripe = mix(stripe, 0.44f, smoothstep(0.25, 0.8, pixel));
        alpha = mix(0.12f, 0.87f, stripe);
        if (v.shape == 4 && min(v.uv.y, 3.2 - v.uv.y) < 0.25) alpha = 1;
        if (ink.w > 0) {
            float phaseTint = dot(v.xz, float2(0.042, 0.030)) + 0.10 * sin(0.072 * v.xz.y);
            float3 hue = 0.5 + 0.5 * cos(6.28318 * (phaseTint + float3(0, 0.667, 0.333)));
            color = mix(color, hue, 0.58f);
        }
    }
    return float4(color, alpha * opacity);
}
