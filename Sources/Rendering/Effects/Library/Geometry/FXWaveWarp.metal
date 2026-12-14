#include "../../FXCommon.h"

struct FXWaveWarpParameters {
    FX_SLOT float amount;
    FX_SLOT float frequency;
    FX_SLOT float speed;
    FX_SLOT float direction;
};

fragment float4 fxWaveWarp(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           constant FXUniforms &u [[buffer(0)]],
                           constant FXWaveWarpParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float amount = params.amount;
    float freq = params.frequency;
    float speed = params.speed;
    float2 sampleUV = in.uv;
    if (params.direction < 0.5f) {
        sampleUV.x += sin((in.uv.y * freq + u.time * speed) * 6.2831853f) * amount;
    } else {
        sampleUV.y += sin((in.uv.x * freq + u.time * speed) * 6.2831853f) * amount;
    }
    return fxBlend(dry, input.sample(fxMirrorSampler, sampleUV), u);
}
