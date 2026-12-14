#include "../../FXCommon.h"

struct FXDuotoneParameters {
    FX_SLOT float4 shadows;
    FX_SLOT float4 highlights;
};

fragment float4 fxDuotone(FXVertex in [[stage_in]],
                          texture2d<float> input [[texture(0)]],
                          constant FXUniforms &u [[buffer(0)]],
                          constant FXDuotoneParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float3 rgb = mix(params.shadows.rgb, params.highlights.rgb, fxLuma(fxStraight(dry)));
    return fxBlend(dry, fxPremultiply(rgb, dry.a), u);
}
