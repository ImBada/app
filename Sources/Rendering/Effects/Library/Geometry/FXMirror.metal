#include "../../FXCommon.h"

struct FXMirrorParameters {
    FX_SLOT float mode;
};

fragment float4 fxMirror(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]],
                         constant FXMirrorParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    int mode = int(params.mode + 0.5f);
    float2 sampleUV = in.uv;
    if (mode == 0 || mode == 2) sampleUV.x = min(sampleUV.x, 1.0f - sampleUV.x);
    if (mode == 1 || mode == 2) sampleUV.y = min(sampleUV.y, 1.0f - sampleUV.y);
    return fxBlend(dry, input.sample(fxSampler, sampleUV), u);
}
