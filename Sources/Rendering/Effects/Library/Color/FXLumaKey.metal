#include "../../FXCommon.h"

struct FXLumaKeyParameters {
    FX_SLOT float threshold;
    FX_SLOT float softness;
    FX_SLOT float invert;
};

fragment float4 fxLumaKey(FXVertex in [[stage_in]],
                          texture2d<float> input [[texture(0)]],
                          constant FXUniforms &u [[buffer(0)]],
                          constant FXLumaKeyParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float y = fxLuma(fxStraight(dry));
    float threshold = params.threshold;
    float halfWidth = 0.5 * params.softness;
    float mask = halfWidth == 0.0 ? step(threshold, y)
        : smoothstep(threshold - halfWidth, threshold + halfWidth, y);
    float keep = params.invert > 0 ? 1.0 - mask : mask;
    return fxBlend(dry, dry * keep, u);
}
