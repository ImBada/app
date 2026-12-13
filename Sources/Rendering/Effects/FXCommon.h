#pragma once
#include "FXShaderTypes.h"
using namespace metal;

struct FXVertex {
    float4 position [[position]];
    float2 uv;
};

constexpr sampler fxSampler(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler fxMirrorSampler(coord::normalized, address::mirrored_repeat, filter::linear);

// Only for effects with FXDefinition.mipmappedInputWhen, and only when the
// level is 0 whenever the engine skipped mip generation, because the other
// levels then hold stale data. FX inputs and outputs share one size, so the
// minification is known per frame: pass level() or constant gradients
// instead of relying on implicit derivatives.
constexpr sampler fxMipSampler(coord::normalized, address::clamp_to_edge,
                               filter::linear, mip_filter::linear);
// Anisotropic variants take the level from the shorter gradient axis and
// filter along the longer one, up to a 16:1 ratio.
constexpr sampler fxAnisoSampler(coord::normalized, address::clamp_to_edge,
                                 filter::linear, mip_filter::linear, max_anisotropy(16));
constexpr sampler fxAnisoMirrorSampler(coord::normalized, address::mirrored_repeat,
                                       filter::linear, mip_filter::linear, max_anisotropy(16));

// Pyramid effects (FXDefinition.pyramidTexelWhen) sample exactly level(u.level).
// Level 0 holds the frame at half size inside FX_PYRAMID_MARGIN texels of
// clamped edge, then padding. The first scratch pass, which writes level 0,
// finds its frame UV with fxPyramidFrameUV. Later passes read the pyramid at
// their own UV, and the final pass maps frame UV with fxPyramidUV.
constexpr sampler fxLevelSampler(coord::normalized, address::clamp_to_edge,
                                 filter::linear, mip_filter::nearest);

inline float2 fxPyramidFrameUV(float2 position, constant FXUniforms &u) {
    return (position - float(FX_PYRAMID_MARGIN)) * 2.0f / u.resolution;
}

inline float2 fxPyramidUV(texture2d<float> pyramid, float2 uv, constant FXUniforms &u) {
    return (uv * u.resolution * 0.5f + float(FX_PYRAMID_MARGIN))
         / float2(pyramid.get_width(), pyramid.get_height());
}

// Every FX texture, including scratch and history, carries premultiplied RGBA.
// Do color math on straight RGB, then premultiply before blending or storing.
// A mask that changes coverage scales all four channels together.
inline float3 fxStraight(float4 color) {
    return color.a > 0.0 ? color.rgb / color.a : float3(0);
}

inline float4 fxPremultiply(float3 rgb, float alpha) {
    return float4(rgb * alpha, alpha);
}

// Texture 0 is the preceding pass (the effect input for single-pass effects).
// Multi-pass effects also get the original at 1. Feedback reads history at 2.
// Only the final fragment calls this helper. Fold wet alpha into the blend
// equations so only dry RGB needs unpremultiplication, even for a keyer.
inline float4 fxBlend(float4 dry, float4 wet, constant FXUniforms &u) {
    switch (u.blendMode) {
        case 1: wet.rgb = min(wet.rgb + fxStraight(dry) * wet.a, float3(wet.a)); break;
        case 2: wet.rgb *= fxStraight(dry); break;
        case 3: wet.rgb += fxStraight(dry) * (wet.a - wet.rgb); break;
    }
    return mix(dry, wet, u.mix);
}
