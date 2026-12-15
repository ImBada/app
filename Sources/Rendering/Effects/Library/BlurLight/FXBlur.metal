#include "../../FXPyramid.h"

struct FXBlurParameters {
    FX_SLOT float radius;
};

fragment float4 fxBlurX(FXVertex in [[stage_in]],
                        texture2d<float> input [[texture(0)]],
                        constant FXUniforms &u [[buffer(0)]],
                        constant FXBlurParameters &params [[buffer(1)]]) {
    return fxPyramidGaussian(input, in.uv, float2(1, 0), params.radius * u.resolution.y, u);
}

fragment float4 fxBlurY(FXVertex in [[stage_in]],
                        texture2d<float> input [[texture(0)]],
                        constant FXUniforms &u [[buffer(0)]],
                        constant FXBlurParameters &params [[buffer(1)]]) {
    return fxPyramidGaussian(input, in.uv, float2(0, 1), params.radius * u.resolution.y, u);
}

fragment float4 fxBlur(FXVertex in [[stage_in]],
                       texture2d<float> blurred [[texture(0)]],
                       texture2d<float> original [[texture(1)]],
                       constant FXUniforms &u [[buffer(0)]],
                       constant FXBlurParameters &params [[buffer(1)]]) {
    float4 dry = original.sample(fxSampler, in.uv);
    float4 wet = fxPyramidUpsample(blurred, in.uv, u);
    // Below the floor of the half-size path, fade it in by variance: for
    // small sigma a Gaussian adds sigma² / 2 times the Laplacian, and so
    // does this mix.
    float sigma = params.radius * u.resolution.y;
    if (sigma * sigma < fxPyramidFloor) wet = mix(dry, wet, sigma * sigma / fxPyramidFloor);
    return fxBlend(dry, wet, u);
}
