#include <metal_stdlib>
using namespace metal;

// The Web runtime supplies world matrices, material values and object attributes.
// Field order matches DialRenderer.materialUniforms.
struct DialMaterial {
    float4 values[71];
};

struct DialFrame {
    float4x4 viewProjection;
    float4 positionTime;
    float4 viewDirection;
    float4 cameraRight;
    float4 cameraUp;
    float4 resolution;
};

struct DialDraw {
    float4x4 model;
    float3x3 normal;
    uint flags;
    uint shader;
    uint materialID;
};

enum DialShader : uint {
    terrain, vfx, glitch, decoCross, mapDot, watchBlack, hull, glow, erosion, basic
};

enum DialFlags : uint {
    contourFlag = 1 << 0,
    buildingFlag = 1 << 1,
    pointCloudFlag = 1 << 2,
    outlineFlag = 1 << 3,
    nativeOutlineFlag = 1 << 4,
    nativeFlag = 1 << 5,
    wulingZeroAuxFlag = 1 << 6,
    footprintOutlineFlag = 1 << 7
};

struct DialVertex {
    packed_float3 position;
    packed_float3 normal;
    packed_float2 uv;
    packed_float2 uv1;
};

struct DialVaryings {
    float4 position [[position]];
    float3 worldPosition;
    float4 uv;
    float3 objectPosition;
    float3 normal;
    float3 heightAxis;
    float3 auxiliaryNormal;
    float expandedX;
    float4 nativeClip;
};

static float recoveredSmoothstep(float e0, float e1, float x) {
    float d = e1 - e0;
    if (abs(d) < 1e-7) return x >= e0 ? 1.0 : 0.0;
    float t = clamp((x - e0) / d, 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

static float dialHash(float n) { return fract(sin(n) * 43758.5453); }

vertex DialVaryings dialVertex(uint id [[vertex_id]],
                               const device DialVertex *vertices [[buffer(0)]],
                               constant DialFrame &frame [[buffer(1)]],
                               constant DialDraw &draw [[buffer(2)]],
                               constant DialMaterial &material [[buffer(3)]]) {
    DialVertex input = vertices[id];
    DialVaryings out = {};
    float3 position = float3(input.position);
    float2 uv = float2(input.uv);
    float2 uv1 = float2(input.uv1);
    out.objectPosition = position;
    out.uv = float4(uv, uv1);
    if (draw.shader == glitch) {
        float4 st = material.values[40];
        float stripe = floor(uv.y * max(material.values[58].x, 1.0));
        float tick = floor(frame.positionTime.w * 12.0);
        float gate = step(0.82, dialHash(stripe + tick * 17.0));
        position.x += (dialHash(stripe * 3.1 + tick) - 0.5) * material.values[59].x * gate;
        out.uv.xy = uv * st.xy + st.zw;
    } else if (draw.shader == mapDot) {
        float4 st = material.values[39];
        out.uv.xy = uv * st.xy + st.zw;
    }
    out.worldPosition = (draw.model * float4(position, 1.0)).xyz;
    if (draw.shader == terrain) {
        float3x3 basis = float3x3(draw.model[0].xyz, draw.model[1].xyz, draw.model[2].xyz);
        out.normal = normalize(draw.normal * float3(input.normal));
        out.heightAxis = normalize(basis * material.values[0].xyz + float3(1e-9));
        // Native terrain interpolates the unnormalized auxiliary direction.
        float3 auxiliary = basis * float3(uv, -uv1.x);
        out.auxiliaryNormal = (draw.flags & nativeFlag) != 0 ? auxiliary : normalize(auxiliary + float3(1e-9));
        out.nativeClip = frame.viewProjection * float4(out.worldPosition, 1.0);
        if ((draw.flags & pointCloudFlag) != 0) {
            float s = 2.0 * fmod(uv1.y, 2.0) - 1.0;
            float t = uv1.y < 2.0 ? 1.0 : -1.0;
            float3 center = position - float3(s, t, 0.0) * 0.00025;
            float3 expanded = center + float3(t, s, 0.0) * (0.001 * material.values[34].x);
            float3 centerWorld = (draw.model * float4(center, 1.0)).xyz;
            float3 delta = (draw.model * float4(expanded, 1.0)).xyz - centerWorld;
            out.worldPosition = centerWorld - frame.cameraRight.xyz * delta.z + frame.cameraUp.xyz * delta.y
                + normalize(frame.positionTime.xyz - centerWorld) * delta.x;
            out.expandedX = expanded.x;
        }
    } else if (draw.shader == hull) {
        out.normal = float3(input.normal);
    }
    out.position = frame.viewProjection * float4(out.worldPosition, 1.0);
    return out;
}

static float4 finishTerrain(float3 rgb, float alpha) { return float4(rgb * alpha, alpha); }

static float radialVisibility(float3 position, constant DialMaterial &material) {
    if (material.values[1].x != 0.0) return 1.0;
    float4x4 watch = float4x4(material.values[67], material.values[68], material.values[69], material.values[70]);
    float3 local = (watch * float4(position, 1.0)).xyz;
    return recoveredSmoothstep(material.values[2].x, material.values[3].x, length(local.xz));
}

static float terrainEdgeMask(float2 screen, float intensity, float smoothness, bool native) {
    float2 edge = abs(screen * 2.0 - 1.0) * intensity;
    if (native) edge = clamp(edge, 0.0, 1.0);
    float numerator = max(1.0 - dot(edge, edge), 0.0);
    return numerator / max((1.0 - smoothness) * numerator + smoothness, 0.001);
}

static float2 screenUV(DialVaryings in, constant DialFrame &frame) {
    return float2(in.position.x / frame.resolution.x, 1.0 - in.position.y / frame.resolution.y);
}

static float4 terrainColor(DialVaryings in, constant DialFrame &frame, constant DialDraw &draw, constant DialMaterial &material, float4 highlight, texture2d<float> t0, texture2d<float> t1, texture2d<float> t2, sampler s0, sampler s1, sampler s2) {
    const float2 uResolution = frame.resolution.xy;
    const float4x4 uViewProj = frame.viewProjection;
    const float3 uViewDir = frame.viewDirection.xyz;
    const float4 _HDir = material.values[0];
    const float _RegionMapEditor = material.values[1].x;
    const float _Lightness = highlight.x;
    const float _Alpha = highlight.y;
    const float _HeightInterval = material.values[6].x;
    const float _Width = material.values[7].x;
    const float _MinWidth = material.values[8].x;
    const float _ContourSmooth = material.values[9].x;
    const float _ContourFresnelMin = material.values[10].x;
    const float _ContourFresnelMax = material.values[11].x;
    const float _ContourFresnelIntensity = material.values[12].x;
    const float _TerrainFresnelMin = material.values[13].x;
    const float _TerrainFresnelMax = material.values[14].x;
    const float _TerrainNormalSmoothness = material.values[15].x;
    const float4 _MountainFresnelColor = material.values[16];
    const float4 _MountainFresnelColor2 = material.values[17];
    const float _ContourColorIntensity = material.values[18].x;
    const float _TerrainColorIntensity = material.values[19].x;
    const float _TerrainEdgeBlurIntensity = material.values[20].x;
    const float _TerrainEdgeBlurSmoothness = material.values[21].x;
    const float4 _ContourRamp_ST = material.values[22];
    const float _RimMin = material.values[23].x;
    const float _RimMax = material.values[24].x;
    const float4 _InnerColor = material.values[25];
    const float4 _OuterColor = material.values[26];
    const float4 _MinimapBuildingTex_ST = material.values[27];
    const float _EnableAlphaTest = material.values[28].x;
    const float _AlphaClipThreshold = material.values[29].x;
    const float4 _OutlineColor = material.values[30];
    const float4 _ContentColor = material.values[31];
    const float4 _BuildingTex_ST = material.values[32];
    const float4 _PointCloudColor = material.values[33];
    const float _PointDissolveStart = material.values[35].x;
    const float _PointDissolveEnd = material.values[36].x;
    const float uDebugContour = material.values[37].x;
    const float uBrightness = material.values[38].x;
    float radial = radialVisibility(in.worldPosition, material);
    if ((draw.flags & nativeFlag) != 0 ? radial == 0.0 || any(isnan(in.nativeClip.xy / in.nativeClip.w)) : radial < 1e-7) discard_fragment();
    float2 screen = screenUV(in, frame);
    float3 viewWS = normalize(uViewDir);
    float3 heightAxisWS = in.heightAxis;

    if ((draw.flags & contourFlag) != 0) {
        float height = dot(in.objectPosition, _HDir.xyz);
        float phase = fract(height * _HeightInterval);
        float2 rampUV = float2(height, 0.5) * _ContourRamp_ST.xy + _ContourRamp_ST.zw;
        float3 ramp = t0.sample(s0, rampUV).rgb;

        float nh = dot(in.normal, heightAxisWS);
        float slope = sqrt(max(1.0 - nh * nh, 0.0));

        float3 vpRowX = float3(uViewProj[0][0], uViewProj[1][0], uViewProj[2][0]);
        float3 vpRowY = float3(uViewProj[0][1], uViewProj[1][1], uViewProj[2][1]);
        float2 pn = normalize(float2(dot(vpRowX, in.normal), dot(vpRowY, in.normal)) + float2(1e-9));
        float2 q = pn * float2(uResolution.y / uResolution.x, 1.0) * (0.1 * _Width);
        float eps = (1.0 / 3600.0) * _MinWidth;
        float2 rep = float2(abs(q.x) < eps ? -sign(q.x) * eps : 0.0, abs(q.y) < eps ? -sign(q.y) * eps : 0.0);
        float aa = max(length(rep), 0.1 * _Width);
        float cov = clamp((aa * slope - phase) * _ContourSmooth, 0.0, 1.0)
                            + clamp((aa * slope + phase - 1.0) * _ContourSmooth, 0.0, 1.0);

        float facing = recoveredSmoothstep(0.0, 1.0, clamp(dot(viewWS, in.normal), 0.0, 1.0));
        facing = recoveredSmoothstep(_ContourFresnelMin, _ContourFresnelMax, facing);
        cov += _ContourFresnelIntensity * facing;

        float3 auxN = (draw.flags & nativeFlag) != 0 ? normalize(in.auxiliaryNormal + float3(1e-9)) : in.auxiliaryNormal;
        float3 terrainN = mix(auxN, in.normal, _TerrainNormalSmoothness);
        float normalFacing = (draw.flags & wulingZeroAuxFlag) != 0 && dot(in.auxiliaryNormal, in.auxiliaryNormal) == 0.0
                ? 0.0 : clamp(dot(viewWS, terrainN), 0.0, 1.0);
        float tFace = recoveredSmoothstep(_TerrainFresnelMin, _TerrainFresnelMax, normalFacing);
        float3 terrainRGB = mix(_MountainFresnelColor2.rgb * _MountainFresnelColor2.a,
                                                    _MountainFresnelColor.rgb * _MountainFresnelColor.a, tFace);

        float3 rgb = (cov * ramp * _ContourColorIntensity * uBrightness + terrainRGB * _TerrainColorIntensity) * _Lightness;

        float edgeMask = _RegionMapEditor == 0.0 ? 1.0 : terrainEdgeMask(
            screen, _TerrainEdgeBlurIntensity, _TerrainEdgeBlurSmoothness, (draw.flags & nativeFlag) != 0);

        if (uDebugContour > 0.5) {
            float3 dc = float3(0.0);
            if (uDebugContour < 1.5) dc = float3(cov);
            else if (uDebugContour < 2.5) dc = terrainRGB * _TerrainColorIntensity;
            else if (uDebugContour < 3.5) dc = float3(edgeMask);
            else if (uDebugContour < 4.5) dc = float3(clamp(dot(viewWS, terrainN), 0.0, 1.0));
            else dc = float3(phase);
            return float4(dc, 1.0);
        }
        return finishTerrain(rgb, radial * _Alpha * edgeMask);
    }
    if ((draw.flags & buildingFlag) != 0) {
        float facing = clamp(dot(viewWS, in.normal), 0.0, 1.0);
        float sf = facing * facing * (3.0 - 2.0 * facing);
        float dw = max(abs(dfdx(sf)) + abs(dfdy(sf)), 1e-5);
        float rim = recoveredSmoothstep(_RimMin - dw, _RimMax + dw, sf);
        float2 lineUV = screen * _MinimapBuildingTex_ST.xy + _MinimapBuildingTex_ST.zw;
        float lineMask = t1.sample(s1, lineUV).r;
        float3 baseColor = mix(_InnerColor.rgb, _OuterColor.rgb, rim);
        float3 rgb = baseColor * _Lightness + lineMask * rim;
        return finishTerrain(rgb, radial * _Alpha);
    }
    if ((draw.flags & pointCloudFlag) != 0) {
        float denom = _PointDissolveStart - _PointDissolveEnd;
        float tFade = abs(denom) < 1e-7
            ? (in.expandedX <= _PointDissolveEnd ? 1.0 : 0.0)
            : clamp((in.expandedX - _PointDissolveEnd) / denom, 0.0, 1.0);
        float fade = tFade * tFade * (3.0 - 2.0 * tFade);
        return finishTerrain(_PointCloudColor.rgb * _Lightness, radial * _Alpha * fade);
    }
    if ((draw.flags & (nativeOutlineFlag | outlineFlag)) != 0) {
        float4 building = t2.sample(s2, in.uv.xy * _BuildingTex_ST.xy + _BuildingTex_ST.zw);
        if (_EnableAlphaTest > 0.5 && building.a < _AlphaClipThreshold) discard_fragment();
        float3 firstColor = (draw.flags & nativeOutlineFlag) != 0 ? _OutlineColor.rgb : _ContentColor.rgb;
        float3 secondColor = (draw.flags & nativeOutlineFlag) != 0 ? _ContentColor.rgb : _OutlineColor.rgb;
        float3 rgb = (building.a * building.rgb * firstColor
                + clamp(building.a - building.r, 0.0, 1.0) * secondColor) * _Lightness;
        return finishTerrain(rgb, radial * _Alpha * building.a);
    }
    return float4(radial * _Alpha);
}

static float texAlpha(float4 sample, float useRed) { return mix(sample.a, sample.r, clamp(useRed, 0.0, 1.0)); }

static float4 vfxColor(DialVaryings in, constant DialFrame &frame, constant DialDraw &draw, constant DialMaterial &material, texture2d<float> t0, texture2d<float> t1, texture2d<float> t2, sampler s0, sampler s1, sampler s2) {
    const float uTime = frame.positionTime.w;
    const float4 _MainTex_ST = material.values[39];
    const float4 _MaskTex_ST = material.values[40];
    const float4 _DissolveTex_ST = material.values[41];
    const float4 _TintColor = material.values[42];
    const float4 _DissolveEmissiveColor = material.values[43];
    const float4 _MainTexUVSpeed = material.values[44];
    const float4 _MaskTexUVSpeed = material.values[45];
    const float4 _DissolveUVSpeed = material.values[46];
    const float _TintColorIntensity = material.values[47].x;
    const float _TintColorAlpha = material.values[48].x;
    const float _ExpThreshold = material.values[49].x;
    const float _ExpIntensity = material.values[50].x;
    const float _EnableUIMaskTex = material.values[51].x;
    const float _EnableUIDissolve = material.values[52].x;
    const float _UseMainTexAsAlpha = material.values[53].x;
    const float _UseMaskTexAsAlpha = material.values[54].x;
    const float _DissolveScheduleOffset = material.values[55].x;
    const float _DissolveEdgeWidth = material.values[56].x;
    const float _DissolveEdgeIntensity = material.values[57].x;
    float2 mUV = in.uv.xy * _MainTex_ST.xy + _MainTex_ST.zw + _MainTexUVSpeed.xy * uTime;
    float2 kUV = in.uv.xy * _MaskTex_ST.xy + _MaskTex_ST.zw + _MaskTexUVSpeed.xy * uTime;
    float2 dUV = in.uv.xy * _DissolveTex_ST.xy + _DissolveTex_ST.zw + _DissolveUVSpeed.xy * uTime;
    float4 mainS = t0.sample(s0, mUV);
    float mask = texAlpha(t1.sample(s1, kUV), _UseMaskTexAsAlpha);
    float alpha = texAlpha(mainS, _UseMainTexAsAlpha);
    alpha *= mix(1.0, mask, clamp(_EnableUIMaskTex, 0.0, 1.0));

    float3 edge = float3(0.0);
    if (_EnableUIDissolve > 0.5) {
        float dis = t2.sample(s2, dUV).r;
        float w = max(_DissolveEdgeWidth, 1e-4);
        float vis = smoothstep(_DissolveScheduleOffset - w, _DissolveScheduleOffset + w, dis);
        float e = 1.0 - clamp(abs(dis - _DissolveScheduleOffset) / w, 0.0, 1.0);
        alpha *= vis;
        edge = e * _DissolveEmissiveColor.rgb * _DissolveEdgeIntensity;
    }
    float3 rgb = mainS.rgb * _TintColor.rgb * _TintColorIntensity + edge;
    alpha *= _TintColor.a * _TintColorAlpha;
    rgb = clamp(rgb + max(rgb - _ExpThreshold, 0.0) * _ExpIntensity, 0.0, 500.0);
    return float4(rgb, clamp(alpha, 0.0, 1.0));
}

static float4 glitchColor(DialVaryings in, constant DialFrame &frame, constant DialDraw &draw, constant DialMaterial &material, texture2d<float> t0, sampler s0) {
    const float uTime = frame.positionTime.w;
    const float _Amount = material.values[58].x;
    const float4 _Color = material.values[60];
    float mask = t0.sample(s0, in.uv.xy).r;
    float stripe = floor(in.uv.y * max(_Amount, 1.0));
    float pulse = mix(0.35, 1.0, dialHash(stripe + floor(uTime * 12.0)));
    return float4(_Color.rgb, _Color.a * mask * pulse);
}

static float4 crossColor(DialVaryings in, constant DialFrame &frame, constant DialDraw &draw, constant DialMaterial &material, float4 highlight, texture2d<float> t0, sampler s0) {
    const float _Lightness = highlight.x;
    const float _Alpha = highlight.y;
    const float4 _InnerColor = material.values[25];
    const float4 _BuildingTex_ST = material.values[32];
    float mask = t0.sample(s0, in.uv.xy * _BuildingTex_ST.xy + _BuildingTex_ST.zw).a;
    float i = mask * _Alpha * _Lightness;
    return float4(_InnerColor.rgb * i, i);
}

static float4 dotColor(DialVaryings in, constant DialFrame &frame, constant DialDraw &draw, constant DialMaterial &material, texture2d<float> t0, sampler s0) {
    const float4 _Color = material.values[60];
    return t0.sample(s0, in.uv.xy) * _Color;
}

static float4 watchColor(DialVaryings in, constant DialFrame &frame, constant DialDraw &draw, constant DialMaterial &material, texture2d<float> t0, sampler s0) {
    const float4 _BaseColorMap_ST = material.values[61];
    const float4 _BaseColor = material.values[62];
    const float _UseBaseColorMap = material.values[63].x;
    return _BaseColor * mix(float4(1.0), t0.sample(s0, in.uv.xy * _BaseColorMap_ST.xy + _BaseColorMap_ST.zw), clamp(_UseBaseColorMap, 0.0, 1.0));
}

static float4 hullColor(DialVaryings in, constant DialFrame &frame, constant DialDraw &draw, constant DialMaterial &material, float4 highlight, texture2d<float> t0, sampler s0, bool frontFacing) {
    const float3 uViewDir = frame.viewDirection.xyz;
    const float4 _MinimapBuildingTex_ST = material.values[27];
    const float uHover = highlight.z;
    float3 rawFace = cross(dfdx(in.objectPosition), -dfdy(in.objectPosition));
    float faceLen = length(rawFace);
    float smoothLen = length(in.normal);
    float3 fallbackN = faceLen > 1e-8 ? rawFace / faceLen : float3(0.0, 1.0, 0.0);

    float3 smoothN = smoothLen > 1e-8 ? (in.normal / smoothLen) * (frontFacing ? 1.0 : -1.0) : fallbackN;
    float3 faceN = faceLen > 1e-8 ? rawFace / faceLen : smoothN;
    float crease = 1.0 - smoothstep(0.80, 0.97, dot(smoothN, faceN));
    float3 n = normalize(mix(smoothN, faceN, 0.35 + 0.65 * crease));

    float3 hemi = mix(float3(0.2705, 0.2542, 0.2423), float3(0.9131, 0.9387, 1.0), 0.5 + 0.5 * n.y);
    float3 irradiance = 0.94 * hemi
        + 2.36 * float3(1.0, 0.9387, 0.8469) * max(dot(n, normalize(float3(-550., 670., 460.))), 0.0)
        + 0.43 * float3(0.7913, 0.8714, 1.0) * max(dot(n, normalize(float3(450., 260., -540.))), 0.0);

    float3 shade = 0.84 * sqrt(irradiance / 3.14159265);
    float facing = clamp(dot(normalize(draw.normal * n), normalize(uViewDir)), 0.0, 1.0);
    float2 lineUV = screenUV(in, frame) * _MinimapBuildingTex_ST.xy + _MinimapBuildingTex_ST.zw;
    shade += 0.035 * pow(1.0 - facing, 3.0) + 0.10 * t0.sample(s0, lineUV).r;
    shade = mix(shade, float3(0.94, 0.955, 0.97), 0.20 * uHover);
    float alpha = frontFacing ? 0.62 : 0.12;
    return float4(shade * alpha, alpha);
}

fragment float4 dialFragment(DialVaryings in [[stage_in]],
                              constant DialFrame &frame [[buffer(1)]],
                              constant DialDraw &draw [[buffer(2)]],
                              constant DialMaterial &material [[buffer(3)]],
                              constant float4 *highlights [[buffer(4)]],
                              texture2d<float> t0 [[texture(0)]], texture2d<float> t1 [[texture(1)]],
                              texture2d<float> t2 [[texture(2)]],
                              sampler s0 [[sampler(0)]], sampler s1 [[sampler(1)]], sampler s2 [[sampler(2)]],
                              bool frontFacing [[front_facing]]) {
    const float4 highlight = highlights[draw.materialID];
    switch (draw.shader) {
        case terrain: return terrainColor(in, frame, draw, material, highlight, t0, t1, t2, s0, s1, s2);
        case vfx: return vfxColor(in, frame, draw, material, t0, t1, t2, s0, s1, s2);
        case glitch: return glitchColor(in, frame, draw, material, t0, s0);
        case decoCross: return crossColor(in, frame, draw, material, highlight, t0, s0);
        case mapDot: return dotColor(in, frame, draw, material, t0, s0);
        case watchBlack: return watchColor(in, frame, draw, material, t0, s0);
        case hull: return hullColor(in, frame, draw, material, highlight, t0, s0, frontFacing);
        case glow: {
            float3 shape = t0.sample(s0, in.uv.xy).rgb;
            float3 rgb = (draw.flags & footprintOutlineFlag) != 0
                ? shape.r * float3(1.0, .973, .973) + shape.g * float3(1.0, .969, 0.0) * .72
                : shape.b * material.values[65].xyz;
            return float4(rgb * highlight.y, 0.0);
        }
        case erosion:
        case basic: return material.values[66];
    }
    return float4(0.0);
}

struct DialFXAAPosition {
    float4 position [[position]];
    float2 uv;
};

vertex DialFXAAPosition dialFXAAVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return { float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0), uv };
}

static float luma(float3 rgb) { return dot(rgb, float3(.299, .587, .114)); }

fragment float4 dialFXAAFragment(DialFXAAPosition in [[stage_in]], texture2d<float> color [[texture(0)]]) {
    constexpr sampler linearFilter(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 step = 1.0 / float2(color.get_width(), color.get_height());
    float3 n = color.sample(linearFilter, in.uv - float2(0.0, step.y)).rgb;
    float3 s = color.sample(linearFilter, in.uv + float2(0.0, step.y)).rgb;
    float3 e = color.sample(linearFilter, in.uv + float2(step.x, 0.0)).rgb;
    float3 w = color.sample(linearFilter, in.uv - float2(step.x, 0.0)).rgb;
    float3 m = color.sample(linearFilter, in.uv).rgb;
    float ln = luma(n), ls = luma(s), le = luma(e), lw = luma(w), lm = luma(m);
    float low = min(lm, min(min(ln, ls), min(le, lw)));
    float high = max(lm, max(max(ln, ls), max(le, lw)));
    if (high - low < .05 || abs(ln - ls) + abs(le - lw) < .01) return float4(m, 1.0);
    // Convert the Web pass's upward V displacement to Metal's downward V.
    float2 direction = float2(ls - ln, lw - le);
    float reduce = max((ln + ls + le + lw) * .25, 1e-4);
    float2 offset = clamp(direction / (min(abs(direction.x), abs(direction.y)) + reduce), -8.0, 8.0) * step;
    float3 a = color.sample(linearFilter, in.uv + offset).rgb;
    float3 b = color.sample(linearFilter, in.uv - offset).rgb;
    return float4((a + b + m) * (1.0 / 3.0), 1.0);
}
