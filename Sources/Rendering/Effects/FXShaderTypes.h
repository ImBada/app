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

typedef struct {
    float mix;
    unsigned int blendMode;
    float time;
    float aspect;
    FXFloat2 resolution;
    float timeResidual; // For fine phase at long uptimes use fract(time) + timeResidual.
    float padding;
    FXFloat4 parameters[FX_PARAMETER_COUNT];
} FXUniforms;
