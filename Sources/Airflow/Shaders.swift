import Foundation

/// Metal shading language source, compiled at launch.
/// Kept as a string so the app bundle needs no .metallib resource lookup.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4x4 viewProj;
    float4x4 model;
    float4x4 normalMat;
    float4   cameraPos;
    float4   lightDir;
    float4   params;   // x=valMin y=valMax z=time w=lineWidth
    float4   params2;  // x=animate y=surfaceMode z=exposure w=lineOpacity
    float4   params3;  // x=bloomAmount y=aspect z=fresnel w=animSpeed
};

struct SurfVert { packed_float3 pos; packed_float3 nrm; float val; };
struct LineVert { packed_float3 pos; packed_float3 tan; float speed; float arc; float side; };

// ---------- colour map ----------
// 256-entry LUT uploaded from Swift so the palette is data, not code.
static inline float4 mapColour(constant float4* lut, float t) {
    t = clamp(t, 0.0, 1.0) * 255.0;
    uint i = uint(floor(t));
    uint j = min(i + 1u, 255u);
    return mix(lut[i], lut[j], t - float(i));
}

// ================= background =================
struct FSIn { float4 pos [[position]]; float2 uv; };

vertex FSIn bgVS(uint vid [[vertex_id]]) {
    // fullscreen triangle
    float2 p[3] = { float2(-1,-3), float2(-1,1), float2(3,1) };
    FSIn o;
    o.pos = float4(p[vid], 1.0, 1.0);
    o.uv  = p[vid] * 0.5 + 0.5;
    return o;
}

fragment float4 bgFS(FSIn in [[stage_in]]) {
    // soft vertical gradient with a subtle radial vignette
    float y = in.uv.y;
    float3 top = float3(0.045, 0.055, 0.075);
    float3 bot = float3(0.012, 0.014, 0.020);
    float3 c = mix(bot, top, smoothstep(0.0, 1.0, y));
    float2 d = in.uv - 0.5;
    c *= 1.0 - 0.55 * dot(d, d);
    return float4(c, 1.0);
}

// ================= surface =================
struct SOut {
    float4 pos [[position]];
    float3 wpos;
    float3 nrm;
    float  val;
};

vertex SOut surfVS(uint vid [[vertex_id]],
                   const device SurfVert* v [[buffer(0)]],
                   constant Uniforms& U [[buffer(1)]]) {
    SurfVert s = v[vid];
    float4 wp = U.model * float4(s.pos, 1.0);
    SOut o;
    o.wpos = wp.xyz;
    o.pos  = U.viewProj * wp;
    o.nrm  = normalize((U.normalMat * float4(s.nrm, 0.0)).xyz);
    o.val  = s.val;
    return o;
}

fragment float4 surfFS(SOut in [[stage_in]],
                       constant Uniforms& U [[buffer(1)]],
                       constant float4* lut [[buffer(2)]]) {
    float3 N = normalize(in.nrm);
    float3 V = normalize(U.cameraPos.xyz - in.wpos);
    if (dot(N, V) < 0.0) N = -N;              // two-sided
    float3 L = normalize(-U.lightDir.xyz);
    float3 H = normalize(L + V);

    float3 base;
    if (U.params2.y > 0.5) {
        base = float3(0.88, 0.87, 0.85);      // neutral studio material
    } else {
        float t = (in.val - U.params.x) / max(U.params.y - U.params.x, 1e-6);
        base = mapColour(lut, t).rgb;
    }

    float ndl  = max(dot(N, L), 0.0);
    float spec = pow(max(dot(N, H), 0.0), 48.0) * 0.32;
    // hemispherical ambient keeps the shadow side readable
    float hemi = 0.5 + 0.5 * N.y;
    float3 amb = mix(float3(0.045,0.050,0.065), float3(0.16,0.17,0.19), hemi);
    float fres = pow(1.0 - max(dot(N, V), 0.0), 3.0) * U.params3.z;

    float3 c = base * (amb + ndl * 0.85) + spec + fres * float3(0.35,0.45,0.65);
    return float4(c, 1.0);
}

// ================= streamlines =================
struct LOut {
    float4 pos [[position]];
    float3 col;
    float  glow;
};

vertex LOut lineVS(uint vid [[vertex_id]],
                   const device LineVert* v [[buffer(0)]],
                   constant Uniforms& U [[buffer(1)]],
                   constant float4* lut [[buffer(2)]]) {
    LineVert lv = v[vid];
    float3 p = float3(lv.pos);
    float3 t = normalize(float3(lv.tan));
    float3 toCam = normalize(U.cameraPos.xyz - p);
    float3 side = cross(t, toCam);
    float sl = length(side);
    side = sl > 1e-5 ? side / sl : float3(0,1,0);

    p += side * (lv.side * U.params.w);

    LOut o;
    o.pos = U.viewProj * (U.model * float4(p, 1.0));

    float t01 = (lv.speed - U.params.x) / max(U.params.y - U.params.x, 1e-6);
    o.col = mapColour(lut, t01).rgb;

    // travelling pulse along arc length so the flow reads as moving
    float g = 1.0;
    if (U.params2.x > 0.5) {
        float phase = lv.arc * 6.0 - U.params.z * U.params3.w;
        float pulse = fract(phase);
        g = 0.62 + 0.85 * pow(1.0 - abs(pulse * 2.0 - 1.0), 5.0);
    }
    o.glow = g;
    return o;
}

fragment float4 lineFS(LOut in [[stage_in]], constant Uniforms& U [[buffer(1)]]) {
    return float4(in.col * in.glow, U.params2.w);
}

// ================= bloom =================
fragment float4 brightFS(FSIn in [[stage_in]],
                         texture2d<float> src [[texture(0)]],
                         constant Uniforms& U [[buffer(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 c = src.sample(s, in.uv).rgb;
    float l = dot(c, float3(0.2126, 0.7152, 0.0722));
    float k = smoothstep(0.55, 1.35, l);
    return float4(c * k, 1.0);
}

fragment float4 blurFS(FSIn in [[stage_in]],
                       texture2d<float> src [[texture(0)]],
                       constant float2& dir [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float w[5] = { 0.227027, 0.194594, 0.121621, 0.054054, 0.016216 };
    float3 acc = src.sample(s, in.uv).rgb * w[0];
    for (int i = 1; i < 5; ++i) {
        acc += src.sample(s, in.uv + dir * float(i)).rgb * w[i];
        acc += src.sample(s, in.uv - dir * float(i)).rgb * w[i];
    }
    return float4(acc, 1.0);
}

// ACES-ish filmic curve — keeps the bright cores from clipping to flat white.
static inline float3 tonemap(float3 x) {
    const float a = 2.51, b = 0.03, c = 2.43, d = 0.59, e = 0.14;
    return clamp((x * (a * x + b)) / (x * (c * x + d) + e), 0.0, 1.0);
}

fragment float4 compositeFS(FSIn in [[stage_in]],
                            texture2d<float> scene [[texture(0)]],
                            texture2d<float> bloom [[texture(1)]],
                            constant Uniforms& U [[buffer(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 c = scene.sample(s, in.uv).rgb;
    c += bloom.sample(s, in.uv).rgb * U.params3.x;
    c *= U.params2.z;                       // exposure
    c = tonemap(c);
    c = pow(c, float3(1.0 / 2.2));          // to sRGB
    return float4(c, 1.0);
}
"""
