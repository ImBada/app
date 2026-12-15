#include "../../FXCommon.h"

struct FXChromaKeyParameters {
    FX_SLOT float4 keyColor;
    FX_SLOT float tolerance;
    FX_SLOT float softness;
    FX_SLOT float spill;
    FX_SLOT float invert;
    FX_SLOT float matte;
};

// Rec. 709 Cb and Cr of straight RGB with luma y, each in -0.5...0.5.
inline float2 fxChroma(float3 rgb, float y) {
    return float2((rgb.b - y) / 1.8556f, (rgb.r - y) / 1.5748f);
}

// How far a pixel's color is from the key's, as a share of the key's own
// distance from gray: 0 is the key, and gray, white and black are always 1.
// Chroma grows with brightness, so a shadow on the screen is scaled up to the
// key's brightness, at most four times (a quarter of the key's luma), beyond
// which noise would be scaled too far. A brighter part may be lit brighter,
// which raises its chroma with it, or clipped, which washes it out, so any
// scale from the key's brightness to none is fair there: the one that brings
// the pixel nearest the key counts.
inline float fxKeySeparation(float2 chroma, float y, float2 key, float keyLuma) {
    float keyLengthSquared = dot(key, key);
    // Float rounding leaves a neutral pixel a chroma of about 1e-7, which
    // would put it either side of 1. The smallest 8-bit tint is 0.002.
    if (keyLengthSquared < 0.0004f || dot(chroma, chroma) < 1e-10f) return 1.0f;
    float toKeyBrightness = keyLuma / max(y, 0.25f * keyLuma);
    float nearest = dot(chroma, key) / max(dot(chroma, chroma), 1e-8f);
    float scale = clamp(nearest, toKeyBrightness, max(toKeyBrightness, 1.0f));
    return length(chroma * scale - key) * rsqrt(keyLengthSquared);
}

// Nothing within Tolerance of the key stays, everything beyond Tolerance +
// Softness does. Spill takes the key's hue out of what stays, such as a green
// fringe on hair, and keeps its luma, so a light fringe does not go dark.
fragment float4 fxChromaKey(FXVertex in [[stage_in]],
                            texture2d<float> input [[texture(0)]],
                            constant FXUniforms &u [[buffer(0)]],
                            constant FXChromaKeyParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float3 rgb = fxStraight(dry);
    float y = fxLuma(rgb);
    float2 chroma = fxChroma(rgb, y);
    float3 keyRGB = params.keyColor.rgb;
    float keyLuma = fxLuma(keyRGB);
    float2 key = fxChroma(keyRGB, keyLuma);
    float separation = fxKeySeparation(chroma, y, key, keyLuma);
    float edge = params.tolerance + params.softness;
    // A softness too small to move the edge would make smoothstep divide by zero.
    float keep = edge <= params.tolerance ? step(params.tolerance, separation)
        : smoothstep(params.tolerance, edge, separation);
    bool inverted = params.invert > 0;
    if (inverted) keep = 1.0 - keep;
    if (params.matte > 0) return fxBlend(dry, float4(float3(keep * dry.a), 1.0), u);

    // Inverted, what stays is the key color itself, so there is no spill to take out.
    float keyLengthSquared = dot(key, key);
    if (params.spill > 0 && !inverted && keyLengthSquared > 0.0004f) {
        // Taking away part of the key's own difference from its gray removes
        // that much of its hue from the pixel and leaves the pixel's luma as is.
        float share = max(dot(chroma, key), 0.0) / keyLengthSquared;
        rgb = saturate(rgb - (keyRGB - keyLuma) * share * params.spill);
    }
    return fxBlend(dry, fxPremultiply(rgb, dry.a * keep), u);
}
