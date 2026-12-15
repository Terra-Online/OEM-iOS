#include <metal_stdlib>
using namespace metal;
struct Header { uint4 offsets; float4 textureST, colorA, colorB, surfaceStyle, lightStyle; };
struct U { float4 range, tint, options, slice, view, surface, ao; };
struct LayerSurfaceAttribute {
    short2 octNormal;
    uchar aoLocal, aoAll, flags, reserved;
};
static_assert(sizeof(LayerSurfaceAttribute) == 8, "surface attribute stride");
static_assert(__builtin_offsetof(LayerSurfaceAttribute, octNormal) == 0, "octNormal offset");
static_assert(__builtin_offsetof(LayerSurfaceAttribute, aoLocal) == 4, "aoLocal offset");
static_assert(__builtin_offsetof(LayerSurfaceAttribute, aoAll) == 5, "aoAll offset");
static_assert(__builtin_offsetof(LayerSurfaceAttribute, flags) == 6, "flags offset");
static_assert(__builtin_offsetof(LayerSurfaceAttribute, reserved) == 7, "reserved offset");

struct Raster { float4 position [[position]]; float3 world; float elevation; float2 uv; float3 normal; float rimTone; float2 ao; };

float3 decodeLayerNormal(short2 oct) {
    float2 p = float2(oct) / 32767.0;
    float3 n = float3(p, 1.0 - abs(p.x) - abs(p.y));
    n.xy += select(float2(-1), float2(1), n.xy < 0) * saturate(-n.z);
    return normalize(n);
}

vertex Raster layerVertex(uint id [[vertex_id]], uint instance [[instance_id]], device const uchar *bytes [[buffer(0)]],
    constant float4x4 &projection [[buffer(1)]], constant float4x4 *models [[buffer(2)]],
    device const LayerSurfaceAttribute *surface [[buffer(3)]]) {
    float4x4 model = models[instance];
    device const Header &h = *reinterpret_cast<device const Header *>(bytes);
    float4 p = reinterpret_cast<device const float4 *>(bytes + sizeof(Header))[id];
    float4 world = model * float4(p.xyz, 1);
    LayerSurfaceAttribute attribute = surface[id];
    float3 normal = decodeLayerNormal(attribute.octNormal);
    if (attribute.flags & 1) {
        normal = reinterpret_cast<device const packed_float3 *>(bytes + h.offsets.x)[id];
    }
    float2 uv = 0;
    if (h.offsets.y) uv = reinterpret_cast<device const float2 *>(bytes + h.offsets.y)[id];
    float tone = h.offsets.w && id >= h.offsets.w ? (((id - h.offsets.w) & 2) ? .76 : .90) : 1.;
    // Instance transforms are rigid. Non-uniform scale is baked with inverse-transpose normals.
    return {projection * world, world.xyz, p.w, uv * h.textureST.xy + h.textureST.zw,
            (model * float4(normal,0)).xyz, tone, float2(attribute.aoLocal, attribute.aoAll) / 255.0};
}

vertex Raster layerHitVertex(uint id [[vertex_id]], uint instance [[instance_id]], device const uchar *bytes [[buffer(0)]],
    constant float4x4 &projection [[buffer(1)]], constant float4x4 *models [[buffer(2)]]) {
    float4 p = reinterpret_cast<device const float4 *>(bytes + sizeof(Header))[id];
    float4 world = models[instance] * float4(p.xyz, 1);
    return {projection * world, world.xyz, p.w, 0, 0, 1, 1};
}
struct ShadowVertex { float4 position [[position]]; float elevation; };
vertex ShadowVertex layerShadowVertex(uint id [[vertex_id]], device const uchar *bytes [[buffer(0)]],
    constant float4x4 &projection [[buffer(1)]], constant float4x4 &model [[buffer(2)]]) {
    float4 p = reinterpret_cast<device const float4 *>(bytes + sizeof(Header))[id];
    return {projection * model * float4(p.xyz, 1), p.w};
}
fragment void layerShadowFragment(ShadowVertex in [[stage_in]], constant float4 &band [[buffer(0)]]) {
    if (band.z > 0 && (in.elevation < band.x || in.elevation > band.y)) discard_fragment();
}

struct Sprite { float4 world, rect; uint slot; float opacity; float2 padding; };
struct Slot { float4 uv, info; };
struct Billboard { float4 position [[position]]; float2 uv; uint slice [[flat]]; float opacity; };
vertex Billboard layerSpriteVertex(uint vertexID [[vertex_id]], uint id [[instance_id]],
    device const Sprite *sprites [[buffer(0)]], device const Slot *table [[buffer(1)]],
    constant float4x4 &projection [[buffer(2)]], constant float2 &size [[buffer(3)]]) {
    Sprite s=sprites[id]; Slot slot=table[s.slot];
    float2 corner=float2(vertexID & 1,vertexID >> 1);
    float4 clip=projection*s.world;
    clip.xy+=(s.rect.xy+corner*s.rect.zw)*float2(2,-2)/size*clip.w;
    clip.z-=clip.w*.00025;
    return {clip,slot.uv.xy+corner*slot.uv.zw,uint(slot.info.z),s.opacity*slot.info.w};
}
fragment float4 layerSpriteFragment(Billboard in [[stage_in]], texture2d_array<float> atlas [[texture(0)]],
                                      constant float& opacity [[buffer(0)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    float4 c=atlas.sample(smp,in.uv,in.slice);
    // The shared 2D atlas stores premultiplied sRGB bytes in an unorm texture.
    float3 rgb=c.rgb/max(c.a,.0001);
    c.rgb=select(rgb/12.92,pow((rgb+.055)/1.055,2.4),rgb>.04045)*c.a;
    return c * (in.opacity * opacity);
}
bool outsideSlice(Raster in, constant U &u) {
    bool inside=in.elevation>=u.slice.x && in.elevation<=u.slice.y;
    return (u.slice.z>0 && !inside) || (u.slice.z<0 && inside);
}
fragment float4 layerHit(Raster in [[stage_in]], constant U &u [[buffer(1)]]) {
    if(outsideSlice(in,u)) discard_fragment();
    return float4(in.world,u.range.w);
}
float3 linearRGB(float3 s) { return select(s/12.92, pow((s+0.055)/1.055,2.4), s>0.04045); }
int bayer2(int2 p) { return ((p.x ^ p.y) << 1) | p.y; }

constant float3 layerKey = float3(.7790405, .5591929, -.2835474);

float3 layerDirect(float3 light, float3 irradiance, float3 n, float3 view, float3 base, float roughness) {
    float nl = saturate(dot(n, light));
    float3 halfway = light + view;
    if (nl <= 0 || dot(halfway, halfway) <= 1e-8) return 0;
    halfway = normalize(halfway);
    float nv = saturate(dot(n, view));
    float nh = saturate(dot(n, halfway));
    float vh = saturate(dot(view, halfway));
    float a2 = roughness * roughness * roughness * roughness;
    float denominator = nh * nh * (a2 - 1.0) + 1.0;
    float distribution = a2 / (M_PI_F * denominator * denominator);
    float visibility = 0.5 / max(nl * sqrt(nv * nv * (1.0 - a2) + a2)
                              + nv * sqrt(nl * nl * (1.0 - a2) + a2), 1e-6);
    float fresnel = 0.04 + 0.96 * pow(1.0 - vh, 5.0);
    return irradiance * nl * ((1.0 - fresnel) * base / M_PI_F + fresnel * distribution * visibility);
}

float3 layerStudio(float3 n, float3 view, float3 base, float roughness, float theme, float keyVisibility) {
    float3 sky = mix(float3(.42), float3(.31,.31,.315), theme);
    float3 ground = mix(float3(.20,.19,.18), float3(.145,.145,.15), theme);
    float3 key = mix(float3(1,.98,.95) * 2.45, float3(1,.99,.97) * 2.05, theme);
    float3 fill = mix(float3(.95,.98,1) * .32, float3(.94,.97,1) * .22, theme);
    float3 ambient = .96 * base * mix(ground, sky, saturate(.5 + .5 * n.y));
    return ambient + layerDirect(normalize(float3(-.60,.62,.50)), fill, n, view, base, roughness)
        + layerDirect(layerKey, key, n, view, base, roughness) * keyVisibility;
}

float layerContour(float elevation, float spacing, float gradient) {
    float d = abs(fract(elevation / spacing + .5) - .5) * spacing;
    return (1.0 - smoothstep(0.0, clamp(gradient, .22, 1.25), d))
        * smoothstep(.06, .34, gradient) * (1.0 - smoothstep(3.0, 8.0, gradient));
}

struct LayerShadow { float4x4 projection; float4 parameters; };

float layerShadowVisibility(float3 world, float3 geometricNormal, constant LayerShadow &shadow,
                            depth2d<float> map) {
    if (shadow.parameters.w < .5) return 1.0;
    float alignment = dot(geometricNormal, layerKey);
    float grazing = 1.0 - saturate(abs(alignment));
    float texel = shadow.parameters.x;
    float3 towardsLight = alignment < 0 ? -geometricNormal : geometricNormal;
    float3 projection = (shadow.projection * float4(world + towardsLight
        * (min(shadow.parameters.z, .5 * texel) * grazing), 1)).xyz;
    if (projection.z < 0 || projection.z > 1) return 1.0;
    float2 uv = projection.xy * float2(.5, -.5) + .5;
    float bias = (.08 + .20 * grazing) * texel / shadow.parameters.y;
    float receiver = projection.z - bias;
    constexpr sampler pcf(filter::linear, address::clamp_to_edge, compare_func::less_equal);
    constexpr float2 disc[] = {float2(.9238795,.3826834), float2(-.3826834,.9238795),
                              float2(-.9238795,-.3826834), float2(.3826834,-.9238795)};
    float visibility = 0;
    for (uint i = 0; i < 4; ++i) {
        float2 tap = uv + disc[i] * (1.5 / 2048.0);
        visibility += any(tap < 0) || any(tap > 1) ? 1.0 : map.sample_compare(pcf, tap, receiver);
    }
    return .25 * visibility;
}

fragment float4 layerFragment(Raster in [[stage_in]], constant U &u [[buffer(1)]], device const Header &material [[buffer(2)]],
    constant LayerShadow &shadow [[buffer(3)]], texture2d<float> tex [[texture(0)]],
    texture2d<float> effects [[texture(1)]], depth2d<float> shadowMap [[texture(2)]]) {
    if(outsideSlice(in,u)) discard_fragment();
    if (u.slice.w < .999) {
        int2 p = int2(in.position.xy) & 3;
        int rank = 4 * bayer2(p & 1) + bayer2(p >> 1);
        if (u.slice.w < (float(rank) + .5) / 16.) discard_fragment();
    }
    constexpr sampler smp(filter::linear, mip_filter::linear, address::repeat);
    float3 g = cross(dfdy(in.world), dfdx(in.world));
    float3 n = dot(in.normal, in.normal) > .0001 ? normalize(in.normal) : normalize(g);
    float3 geometric = dot(g, g) > 0 ? normalize(g) : n;
    if (u.options.w > 0 && dot(n,u.view.xyz) < 0) n = -n;
    float t=saturate((in.elevation-u.range.x)/max(1.0,u.range.y-u.range.x));
    float3 middle=linearRGB(float3(86,127,186)/255.0);
    float3 color=t<=0.52 ? mix(linearRGB(float3(155,114,172)/255.0),middle,smoothstep(0.0,0.52,t))
        : mix(middle,linearRGB(float3(223,173,101)/255.0),smoothstep(0.52,1.0,t));
    float4 sample = 1;
    if (material.offsets.z) {
        sample = tex.sample(smp,in.uv);
        if (material.offsets.z == 1) sample = float4(sample.rrr, 1);
        else if (material.offsets.z == 2) sample = float4(sample.rrr, sample.g);
    }
    if(u.options.w>0 && material.lightStyle.w<.5) {
        float facing=saturate(dot(n,u.view.xyz));
        float lo=material.lightStyle.x, hi=material.lightStyle.y;
        float ratio=saturate((facing-lo)/(abs(hi-lo)<.00001 ? .00001 : hi-lo));
        float rim=ratio*ratio*(3-2*ratio);
        float3 rgb=mix(material.colorA.rgb,material.colorB.rgb,rim);
        float alpha=material.lightStyle.z;
        if(u.options.w==4) {
            if(sample.a<.05) discard_fragment();
            float3 content=sample.a*sample.rgb, outline=saturate(sample.a-sample.r);
            rgb=u.view.w>.5 ? content*material.colorB.rgb+outline*material.colorA.rgb : content*material.colorA.rgb+outline*material.colorB.rgb;
            if(max(rgb.r,max(rgb.g,rgb.b))<.002) discard_fragment();
            alpha*=sample.a;
        } else if (u.options.w==2 || u.options.w==3) {
            float spacing=max(.3,material.surfaceStyle.x);
            float phase=abs(fract(in.elevation/spacing+0.5)-0.5)*spacing;
            float gradient=fwidth(in.elevation);
            float coverage=(1.-smoothstep(0.,max(.04,gradient),phase))*smoothstep(.008,.14,gradient);
            float3 ramp=effects.sample(smp,float2(t,.5)).rgb;
            rgb=rgb*material.surfaceStyle.y+ramp*(material.surfaceStyle.z*coverage);
        } else {
            float line=effects.sample(smp,in.position.xy/512.).r;
            rgb+=.06*rim*line;
        }
        return float4(linearRGB(saturate(rgb*material.surfaceStyle.w)),alpha);
    }
    if (u.options.x>0.5) color=sample.rgb*linearRGB(u.tint.rgb);
    else {
        float g = fwidth(in.elevation);
        float line12 = layerContour(in.elevation, 12, g);
        float lines = u.surface.w > .5
            ? max(.24 * line12, .42 * layerContour(in.elevation, 60, g)) * mix(1.0, .7, u.options.y)
            : .30 * line12;
        color *= u.range.z * (1.0 - lines);
    }
    float q = u.ao.x < .5 ? 1.0 : u.ao.x < 1.5 ? in.ao.x : in.ao.y;
    float3 base = color * in.rimTone * mix(.60, 1.0, q) * (1.0 - .28 * u.surface.z);
    float visibility = layerShadowVisibility(in.world, geometric, shadow, shadowMap);
    float keyVisibility = mix(1.0, visibility, mix(.72, .58, u.options.y));
    float3 lit = layerStudio(n, u.view.xyz, base, u.surface.x, u.options.y, keyVisibility);
    lit += float3(.34,.19,.05) * u.surface.y * mix(.75, 1.05, u.options.y);
    return float4(saturate(lit), u.options.z * u.tint.a * sample.a);
}

struct LocatorVertex { float4 position, normal; };
struct LocatorUniforms { float4x4 projection, model; float4 color, emissive, material, view; };
struct LocatorRaster { float4 position [[position]]; float3 normal; float opacity; };

vertex LocatorRaster layerLocatorVertex(uint id [[vertex_id]], device const LocatorVertex *vertices [[buffer(0)]],
    constant LocatorUniforms &u [[buffer(1)]]) {
    LocatorVertex v = vertices[id];
    float4 p = u.model * float4(v.position.xyz, 1);
    return {u.projection * p, (u.model * float4(v.normal.xyz, 0)).xyz, v.position.w};
}

// The regional scene's hemispherical light and two directional lights act in
// linear sRGB. Use orthographic view direction for the GGX badge material.
float3 locatorDirect(float3 light, float3 irradiance, float3 normal, float3 view, float3 base,
                     float roughness, float metalness) {
    constexpr float invPi = 0.318309886;
    float3 halfway = normalize(light + view);
    float nl = saturate(dot(normal, light));
    float nv = saturate(dot(normal, view));
    float nh = saturate(dot(normal, halfway));
    float vh = saturate(dot(view, halfway));
    float fresnel = exp2((-5.55473 * vh - 6.98316) * vh);
    float3 f0 = mix(float3(.04), base, metalness);
    float a2 = pow(roughness, 4.);
    float denominator = nh * nh * (a2 - 1.) + 1.;
    float distribution = a2 * invPi / (denominator * denominator);
    float v = .5 / max(nl * sqrt(nv * nv * (1. - a2) + a2)
                      + nv * sqrt(nl * nl * (1. - a2) + a2), 1e-6);
    float3 specular = mix(f0, float3(1.), fresnel) * distribution * v;
    float3 diffuse = base * (1. - metalness) * (1. - mix(.04, 1., fresnel)) * invPi;
    return irradiance * nl * (diffuse + specular);
}

fragment float4 layerLocatorFragment(LocatorRaster in [[stage_in]], constant LocatorUniforms &u [[buffer(0)]]) {
    float3 color = linearRGB(u.color.rgb);
    if (u.material.z > 0.5) {
        float3 n = normalize(in.normal);
        float3 view = normalize(u.view.xyz);
        float roughness = u.material.x, metalness = u.material.y;
        float3 sky = linearRGB(float3(245, 248, 255) / 255.);
        float3 ground = linearRGB(float3(142, 138, 135) / 255.);
        float3 ambient = mix(ground, sky, saturate(.5 * n.y + .5)) * (0.94 * 0.318309886);
        float3 key = linearRGB(float3(255, 248, 237) / 255.) * 2.36;
        float3 fill = linearRGB(float3(230, 240, 255) / 255.) * 0.43;
        color = ambient * color * (1. - metalness) * .96
            + locatorDirect(normalize(float3(-.55, .67, .46)), key, n, view, color, roughness, metalness)
            + locatorDirect(normalize(float3(.45, .26, -.54)), fill, n, view, color, roughness, metalness)
            + linearRGB(u.emissive.rgb) * u.emissive.a;
    }
    return float4(color, u.color.a * in.opacity);
}
