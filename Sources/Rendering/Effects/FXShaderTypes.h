#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
typedef metal::float2 FXFloat2;
typedef metal::float4 FXFloat4;
#else
#include <simd/simd.h>
typedef simd_float2 FXFloat2;
typedef simd_float4 FXFloat4;
#endif

#define FX_PARAMETER_COUNT 8
// Clamped frame edge around level 0 of a pyramid, in level 0 texels on every
// side: one texel of the deepest level, so each level clamps like the frame.
#define FX_PYRAMID_MARGIN 64

typedef struct {
    float mix;
    unsigned int blendMode;
    float time;
    float aspect;
    FXFloat2 resolution;
    // Pyramid level the scratch passes of the current step render at.
    unsigned int level;
    unsigned int padding;
    FXFloat4 parameters[FX_PARAMETER_COUNT];
} FXUniforms;
