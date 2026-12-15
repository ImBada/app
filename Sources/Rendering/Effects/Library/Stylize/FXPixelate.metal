#include "../../FXCommon.h"

struct FXPixelateParameters {
    FX_SLOT float size;
};

fragment float4 fxPixelate(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           constant FXUniforms &u [[buffer(0)]],
                           constant FXPixelateParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float size = params.size;
    if (size <= 0.0f) return fxBlend(dry, dry, u);
    float2 stepSize = float2(size, size * u.aspect);
    float2 sampleUV = (floor(in.uv / stepSize) + 0.5f) * stepSize;
    return fxBlend(dry, input.sample(fxMirrorSampler, sampleUV), u);
}
