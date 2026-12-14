#include "../../FXCommon.h"

struct FXPosterizeParameters {
    FX_SLOT float levels;
};

fragment float4 fxPosterize(FXVertex in [[stage_in]],
                            texture2d<float> input [[texture(0)]],
                            constant FXUniforms &u [[buffer(0)]],
                            constant FXPosterizeParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float intervals = floor(params.levels + 0.5) - 1.0;
    float3 rgb = round(fxStraight(dry) * intervals) / intervals;
    return fxBlend(dry, fxPremultiply(rgb, dry.a), u);
}
