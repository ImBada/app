#include "FXCommon.h"

// One full-screen triangle, top-left UV origin.
vertex FXVertex fxVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv};
}

fragment float4 fxInvert(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    return fxBlend(dry, float4(1.0 - dry.rgb, dry.a), u);
}
