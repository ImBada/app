#include "../../FXCommon.h"

struct FXDisplaceParameters {
    FX_SLOT float source;
    FX_SLOT float amount;
    FX_SLOT float mode;
    FX_SLOT float angle;
};

fragment float4 fxDisplace(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           texture2d<float> map [[texture(3)]],
                           constant FXUniforms &u [[buffer(0)]],
                           constant FXDisplaceParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    // The other deck may differ in size and shape: both are read by frame UV.
    float4 source = map.sample(fxSampler, in.uv);
    // Transparent areas count as mid gray, which pushes nothing.
    float3 value = source.rgb + 0.5f * (1.0f - source.a);
    float angle = params.angle * (M_PI_F / 180.0f);
    float2 axis = float2(cos(angle), sin(angle));
    // Right and up on screen, before turning by Angle.
    float2 push;
    if (params.mode < 0.5f) {
        push = axis * (fxLuma(value) * 2.0f - 1.0f);
    } else {
        float2 rg = value.rg * 2.0f - 1.0f;
        push = float2(rg.x * axis.x - rg.y * axis.y, rg.x * axis.y + rg.y * axis.x);
    }
    // The picture moves along the push, so each pixel reads from behind it.
    // Amount is a fraction of the frame height; UV y grows downward.
    float2 offset = float2(push.x / u.aspect, -push.y) * params.amount;
    return fxBlend(dry, input.sample(fxMirrorSampler, in.uv - offset), u);
}
