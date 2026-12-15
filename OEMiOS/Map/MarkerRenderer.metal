#include <metal_stdlib>
using namespace metal;

struct Instance {
    float4 anchor, extent, paint, motion, effects, hover;
    uint4 artwork, parts;
};
struct Slot { float4 uv, info; };
struct FastInstance {
    float4 anchor, extent, main;
    uint4 artwork;
};
struct Vertex {
    float4 position [[position]];
    float2 local;
    uint instance [[flat]];
};
struct FastVertex {
    float4 position [[position]];
    float4 uv;
    float4 mainBounds [[flat]];
    float4 badgeBounds [[flat]];
    uint2 slices [[flat]];
    half4 paint [[flat]];
};

constexpr sampler sampling(filter::linear, address::clamp_to_edge);
float4 position(float2 pixel, float2 viewport) {
    return float4(pixel / viewport * float2(2, -2) + float2(-1, 1), 0, 1);
}
float2 localPosition(uint corner, float4 extent) {
    return extent.xy + float2(corner & 1, corner >> 1) * extent.zw;
}
float2 badgeCenter(Slot badge, bool count, bool noFrame) {
    const float width = badge.info.x - 10;
    const float x = count ? (noFrame ? 23 : 24) - width * 0.5 : noFrame ? 0 : 23.2 - width * 0.5;
    const float y = count ? (noFrame ? -14 : -15) : noFrame ? -17 : -15.2;
    return float2(x, y);
}
half4 over(half4 color, half4 base) { return color + base * (1.0h - color.a); }
half3 tint(half value) { return mix(half3(248, 248, 248), half3(255, 196, 40), value) / 255.0h; }
half4 filterIcon(half4 color, half grayscale, half invert) {
    const half lightness = dot(color.rgb, half3(0.2126h, 0.7152h, 0.0722h));
    color.rgb = mix(color.rgb, half3(lightness), grayscale);
    color.rgb = mix(color.rgb, color.a - color.rgb, invert);
    return color;
}
float2 vertexUV(Slot slot, float2 local) {
    return slot.uv.xy + (local / max(slot.info.xy, 1.0) + 0.5) * slot.uv.zw;
}
bool containsUV(float4 bounds, float2 uv) {
    return all(uv >= bounds.xy) && all(uv <= bounds.xy + bounds.zw);
}

vertex FastVertex fastVertex(uint corner [[vertex_id]], uint index [[instance_id]],
                             device const FastInstance* instances [[buffer(0)]], constant float2& viewport [[buffer(1)]],
                             device const Slot* slots [[buffer(2)]], constant uint& slotCount [[buffer(3)]]) {
    const FastInstance item = instances[index];
    const Slot main = slots[item.artwork.x < slotCount ? item.artwork.x : 0];
    const float2 local = localPosition(corner, item.extent);
    FastVertex result;
    result.position = position(item.anchor.xy + local, viewport);
    result.uv = float4(vertexUV(main, local - item.main.xy), 0, 0);
    result.mainBounds = main.info.w > 0 ? main.uv : float4(-1, -1, 0, 0);
    result.badgeBounds = 0;
    result.slices = uint2(uint(main.info.z), 0);
    result.paint = half4(half(item.anchor.z), half(item.anchor.w), 0, half(item.main.z));
    if (item.artwork.y != 0 && item.artwork.y < slotCount) {
        const Slot badge = slots[item.artwork.y];
        result.uv.zw = vertexUV(badge, local - float2(0, item.artwork.w ? 0 : -16)
                              - badgeCenter(badge, item.artwork.z, item.artwork.w));
        result.badgeBounds = badge.uv;
        result.slices.y = uint(badge.info.z);
        result.paint.z = half(badge.info.w);
    }
    return result;
}

fragment half4 fastFragment(FastVertex input [[stage_in]], texture2d_array<half> atlas [[texture(0)]]) {
    half4 result = 0;
    if (containsUV(input.mainBounds, input.uv.xy)) {
        result = atlas.sample(sampling, input.uv.xy, input.slices.x);
        if (input.paint.y > 0) result = filterIcon(result, input.paint.y, 0);
        result *= input.paint.w;
    }
    if (input.paint.z > 0 && containsUV(input.badgeBounds, input.uv.zw)) {
        result = over(atlas.sample(sampling, input.uv.zw, input.slices.y), result);
    }
    return result * input.paint.x;
}

vertex Vertex markerVertex(uint corner [[vertex_id]], uint index [[instance_id]],
                           device const Instance* instances [[buffer(0)]], constant float2& viewport [[buffer(1)]]) {
    const Instance item = instances[index];
    const float2 local = localPosition(corner, item.extent);
    return {position(item.anchor.xy + local, viewport), local, index};
}
half4 sprite(texture2d_array<half> atlas, Slot slot, float2 position, float2 size) {
    const float2 uv = position / size + 0.5;
    if (slot.info.w == 0 || any(uv < 0) || any(uv > 1)) return half4(0);
    return atlas.sample(sampling, slot.uv.xy + uv * slot.uv.zw, uint(slot.info.z));
}
fragment half4 markerFragment(Vertex input [[stage_in]], device const Instance* instances [[buffer(0)]],
                              device const Slot* slots [[buffer(1)]], constant uint& slotCount [[buffer(2)]],
                              texture2d_array<half> atlas [[texture(0)]]) {
    const Instance v = instances[input.instance];
    const Slot image = slots[v.artwork.x < slotCount ? v.artwork.x : 0];
    if (v.parts.w == 0) {
        return sprite(atlas, image, input.local, max(image.info.xy, 1.0)) * half(v.anchor.z);
    }

    float2 p = input.local - float2(0, v.anchor.w + v.hover.x);
    half4 result = 0;
    if (v.parts.x != 0 && v.parts.x < slotCount) {
        half4 frame = sprite(atlas, slots[v.parts.x], p, float2(64));
        frame.rgb *= tint(half(v.paint.z));
        result = frame;
        const Slot border = slots[v.parts.y < slotCount ? v.parts.y : 0];
        half4 line = sprite(atlas, border, p, float2(38));
        line.rgb *= tint(half(v.paint.w));
        result = over(line, result);
        if (v.motion.x > 0) {
            const float edge = abs(length(p) - v.motion.y);
            const float aa = max(0.1, fwidth(edge)) * 0.5;
            const float alpha = v.motion.x * (1 - smoothstep(1 - aa, 1 + aa, edge));
            result = over(half4(tint(0) * half(alpha), half(alpha)), result);
        }
    }

    const float size = v.anchor.w == 0 ? 50 : 32;
    const half4 icon = sprite(atlas, image, p, float2(size));
    result = over(filterIcon(icon, half(v.effects.x), half(v.motion.w)) * half(v.paint.x), result);
    if (v.parts.z != 0 && v.parts.z < slotCount) {
        float2 arrow = p;
        if (v.artwork.y != 0 && v.motion.z > 0) {
            const float angle = v.motion.z * 1.57079632679;
            const float c = cos(angle), s = sin(angle);
            arrow = float2(c * p.x - s * p.y, s * p.x + c * p.y);
        } else { arrow.y -= 2 * v.motion.z; }
        half4 pointer = sprite(atlas, slots[v.parts.z], arrow - float2(0, 21.5), float2(22, 19));
        pointer.rgb *= tint(half(v.paint.w));
        result = over(pointer, result);
    }
    if (v.artwork.y != 0 && v.artwork.y < slotCount) {
        const float2 offset = p - float2(36, 0);
        half4 decoration = 0;
        if (v.effects.y > 0) {
            const Slot selection = slots[v.artwork.z < slotCount ? v.artwork.z : 0];
            decoration = sprite(atlas, selection, offset, float2(25 * v.effects.z)) * half(v.effects.y);
        }
        if (v.hover.z > 0) {
            const uint hoverIndex = v.parts.w >> 2;
            const Slot hover = slots[hoverIndex < slotCount ? hoverIndex : 0];
            const half4 highlight = sprite(atlas, hover, offset, float2(30 * v.hover.w)) * half(v.hover.z);
            decoration = over(highlight, decoration);
        }
        const half4 subIcon = sprite(atlas, slots[v.artwork.y], offset, float2(40 * v.hover.y));
        result = over(over(filterIcon(subIcon, half(v.effects.w), 0), decoration) * half(v.paint.y), result);
    }
    if (v.artwork.w != 0 && v.artwork.w < slotCount) {
        const Slot badge = slots[v.artwork.w];
        const bool count = (v.parts.w & 3) == 2;
        const bool noFrame = v.anchor.w == 0;
        result = over(sprite(atlas, badge, p - badgeCenter(badge, count, noFrame), max(badge.info.xy, 1.0)), result);
    }
    return result * half(v.anchor.z);
}
