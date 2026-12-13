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

#if VJDECK_FX_DEBUG
fragment float4 fxDebugSpot(FXVertex in [[stage_in]],
                            texture2d<float> input [[texture(0)]],
                            constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float2 d = abs(in.uv - u.parameters[4].xy) * float2(u.aspect, 1);
    int shape = int(u.parameters[2].x);
    float radius = shape == 1 ? max(d.x, d.y) : shape == 2 ? d.x + d.y : length(d);
    float mask = 1 - smoothstep(u.parameters[0].x, u.parameters[0].x + 0.01, radius);
    if (u.parameters[1].x > 0) mask = 1 - mask;
    float4 tint = u.parameters[3];
    return fxBlend(dry, float4(mix(dry.rgb, tint.rgb, mask * tint.a), dry.a), u);
}
#endif
