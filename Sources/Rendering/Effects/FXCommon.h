#pragma once
#include "FXShaderTypes.h"
using namespace metal;

struct FXVertex {
    float4 position [[position]];
    float2 uv;
};

constexpr sampler fxSampler(coord::normalized, address::clamp_to_edge, filter::linear);

// Texture 0 is the preceding pass (the effect input for single-pass effects).
// Multi-pass effects also get the original at 1. Feedback reads history at 2.
// Only the final fragment calls this helper. A keyer can supply a new wet alpha.
inline float4 fxBlend(float4 dry, float4 wet, constant FXUniforms &u) {
    switch (u.blendMode) {
        case 1: wet.rgb = saturate(dry.rgb + wet.rgb); break;
        case 2: wet.rgb *= dry.rgb; break;
        case 3: wet.rgb = 1.0 - (1.0 - dry.rgb) * (1.0 - wet.rgb); break;
    }
    return mix(dry, wet, u.mix);
}
