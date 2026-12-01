#include <metal_stdlib>
using namespace metal;
struct Header { uint4 offsets; float4 textureST, colorA, colorB, surfaceStyle, lightStyle; };
struct U { float4 range, tint, options, slice, view; };
struct Raster { float4 position [[position]]; float3 world; float elevation; float2 uv; float3 normal; };
vertex Raster layerVertex(uint id [[vertex_id]], uint instance [[instance_id]], device const uchar *bytes [[buffer(0)]],
    constant float4x4 &projection [[buffer(1)]], constant float4x4 *models [[buffer(2)]]) {
    float4x4 model = models[instance];
    device const Header &h = *reinterpret_cast<device const Header *>(bytes);
    float4 p = reinterpret_cast<device const float4 *>(bytes + sizeof(Header))[id];
    float4 world = model * float4(p.xyz, 1);
    float3 normal = 0;
    float2 uv = 0;
    if (h.offsets.x) normal = reinterpret_cast<device const packed_float3 *>(bytes + h.offsets.x)[id];
    if (h.offsets.y) uv = reinterpret_cast<device const float2 *>(bytes + h.offsets.y)[id];
    return {projection * world, world.xyz, p.w, uv * h.textureST.xy + h.textureST.zw, (model * float4(normal,0)).xyz};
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

fragment float4 layerFragment(Raster in [[stage_in]], constant U &u [[buffer(1)]], device const Header &material [[buffer(2)]], texture2d<float> tex [[texture(0)]], texture2d<float> effects [[texture(1)]]) {
    if(outsideSlice(in,u)) discard_fragment();
    if (u.slice.w < .999) {
        int2 p = int2(in.position.xy) & 3;
        int rank = 4 * bayer2(p & 1) + bayer2(p >> 1);
        if (u.slice.w < (float(rank) + .5) / 16.) discard_fragment();
    }
    constexpr sampler smp(filter::linear, mip_filter::linear, address::repeat);
    float3 n=normalize(cross(dfdy(in.world),dfdx(in.world)));
    if (dot(in.normal,in.normal)>0.0001) n=normalize(in.normal);
    if (dot(n,u.view.xyz)<0) n=-n;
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
        float g=fwidth(in.elevation);
        float d=abs(fract(in.elevation/12.0+0.5)-0.5)*12.0;
        float contour=(1.0-smoothstep(0.0,clamp(g,0.22,1.25),d))*smoothstep(0.06,0.34,g)*(1.0-smoothstep(3.0,8.0,g));
        color*=u.range.z*(1.0-0.3*contour);
    }
    float3 sky=mix(float3(0.91,0.94,1.0),float3(0.41,0.52,0.76),u.options.y);
    float3 key=mix(float3(1,.94,.85),float3(.64,.74,1),u.options.y);
    float hemisphere=mix(.20,.34,saturate(n.y*.5+.5));
    float sun=max(dot(n,normalize(float3(-.55,.67,.46))),0.);
    float fill=max(dot(n,normalize(float3(.45,.26,-.54))),0.);
    float3 lit=color*(sky*hemisphere + key*(.75*sun) + float3(.10,.12,.14)*fill);
    return float4(lit,u.options.z*u.tint.a*sample.a);
}
