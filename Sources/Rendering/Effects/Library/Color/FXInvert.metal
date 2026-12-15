#include "../../FXCommon.h"

struct FXInvertParameters {
    FX_SLOT float channel;
};

fragment float4 fxInvert(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]],
                         constant FXInvertParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float3 straight = fxStraight(dry);
    float3 rgb = 1.0 - straight;
    if (params.channel == 1.0) {
        float y = fxLuma(straight);
        float target = 1.0 - y;
        float3 chroma = straight - y;
        // Scale along the same hue to keep the same fraction of the available
        // chroma at the inverted luma. The common y * (1-y) cancels out.
        float low = -min3(chroma.r, chroma.g, chroma.b);
        float high = max3(chroma.r, chroma.g, chroma.b);
        float scale = max(low * target, high * y) / max(max(low * y, high * target), 1e-7f);
        rgb = target + scale * chroma;
    }
    return fxBlend(dry, fxPremultiply(rgb, dry.a), u);
}
