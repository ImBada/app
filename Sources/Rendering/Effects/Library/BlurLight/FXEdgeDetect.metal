#include "../../FXCommon.h"

struct FXEdgeDetectParameters {
    FX_SLOT float strength;
    FX_SLOT float4 color;
};

// Sobel on straight luma. Taps sit one 1080-line pixel apart, so lines take
// the same share of the frame at any resolution. Lines in the line color over
// black keep the input's coverage; Add or Screen lays them over the image.
fragment float4 fxEdgeDetect(FXVertex in [[stage_in]],
                             texture2d<float> input [[texture(0)]],
                             constant FXUniforms &u [[buffer(0)]],
                             constant FXEdgeDetectParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float2 d = float2(1.0f / u.aspect, 1.0f) / 1080.0f;
    float l[9];
    for (int i = 0; i < 9; i++) {
        float2 offset = float2(float(i % 3) - 1.0f, float(i / 3) - 1.0f) * d;
        l[i] = i == 4 ? 0.0f : fxLuma(fxStraight(input.sample(fxSampler, in.uv + offset)));
    }
    float gx = (l[2] + 2.0f * l[5] + l[8]) - (l[0] + 2.0f * l[3] + l[6]);
    float gy = (l[6] + 2.0f * l[7] + l[8]) - (l[0] + 2.0f * l[1] + l[2]);
    // A full black-to-white step gives 4.
    float edge = saturate(length(float2(gx, gy)) * 0.25f * params.strength);
    return fxBlend(dry, fxPremultiply(params.color.rgb * edge, dry.a), u);
}
