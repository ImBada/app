#pragma once
#include "FXCommon.h"

// Gaussian blurs on the pyramid, for Blur, Glow and any effect that blurs by a
// radius. The first scratch pass writes a 2×2 box of the frame into level 0,
// the engine reduces it to texels of n = 2 << u.level frame pixels, a separable
// Gaussian runs at u.level, and the final pass upsamples with a cubic B-spline.
// Radii are Gaussian sigmas as fractions of the frame height; the definition's
// pyramidTexelWhen returns FXDefinition.blurTexel(sigma). The first pass can be
// fxPyramidDown (FXEngine.metal).

// Gaussian variance, in level texels squared, that brings the whole chain to
// sigma frame pixels. The box adds 1/4 and each reduction 3/4 of its source
// texel², n² / 4 − 3/4 in all, and the B-spline adds n² / 3, so switching
// levels keeps the total. The level choice (sigma ≤ 3 texels, see
// FXDefinition.blurTexel) keeps the result under 9 for the ten texels each
// side the passes read.
inline float fxPyramidVariance(float sigma, uint level) {
    float n = float(2u << level);
    return (sigma * sigma - (n * n / 4.0f - 0.75f) - n * n / 3.0f) / (n * n);
}

// What the half-size path always adds, in frame pixels squared.
constant constexpr float fxPyramidFloor = 0.25f + 4.0f / 3.0f;

// Cubic B-spline in four bilinear taps. Unlike bilinear upsampling, the blur
// it adds does not depend on where a pixel falls between texels, and the
// result has no kinks at texel centers.
inline float4 fxPyramidUpsample(texture2d<float> pyramid, float2 uv, constant FXUniforms &u) {
    float2 size = float2(pyramid.get_width(u.level), pyramid.get_height(u.level));
    float2 t = fxPyramidUV(pyramid, uv, u) * size - 0.5f;
    float2 i = floor(t), f = t - i;
    float2 f2 = f * f, f3 = f2 * f;
    float2 w0 = (1.0f - 3.0f * f + 3.0f * f2 - f3) / 6.0f;
    float2 w1 = (4.0f - 6.0f * f2 + 3.0f * f3) / 6.0f;
    float2 w3 = f3 / 6.0f;
    float2 g0 = w0 + w1, g1 = 1.0f - g0;
    float2 a = (i - 0.5f + w1 / g0) / size, b = (i + 1.5f + w3 / g1) / size;
    float lod = float(u.level);
    return (pyramid.sample(fxLevelSampler, a, level(lod)) * g0.x
          + pyramid.sample(fxLevelSampler, float2(b.x, a.y), level(lod)) * g1.x) * g0.y
         + (pyramid.sample(fxLevelSampler, float2(a.x, b.y), level(lod)) * g0.x
          + pyramid.sample(fxLevelSampler, b, level(lod)) * g1.x) * g1.y;
}

inline float4 fxPyramidGaussian(texture2d<float> input, float2 uv, float2 axis,
                                float sigma, constant FXUniforms &u) {
    float lod = float(u.level);
    float4 sum = input.sample(fxLevelSampler, uv, level(lod));
    float variance = fxPyramidVariance(sigma, u.level);
    if (variance <= 0.0f) return sum;
    float2 texel = axis / float2(input.get_width(u.level), input.get_height(u.level));
    float k = -0.5f / variance;
    float total = 1.0f;
    // Texels i and i + 1 share one bilinear tap.
    for (int i = 1; i < 10; i += 2) {
        float a = exp(k * float(i * i));
        float b = exp(k * float((i + 1) * (i + 1)));
        float w = a + b;
        float2 offset = texel * (float(i) + b / max(w, 1e-30f));
        sum += (input.sample(fxLevelSampler, uv + offset, level(lod))
              + input.sample(fxLevelSampler, uv - offset, level(lod))) * w;
        total += 2.0f * w;
    }
    return sum / total;
}
