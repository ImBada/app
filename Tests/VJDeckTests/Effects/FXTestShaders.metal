#include "../../../Sources/Rendering/Effects/FXCommon.h"

// Each scratch pass adds its output width in byte units. The final pass
// verifies that scratch, the original and all uniform blocks are distinct.
fragment float4 fxTestScratch(FXVertex in [[stage_in]],
                              texture2d<float> input [[texture(0)]],
                              constant FXUniforms &u [[buffer(0)]]) {
    float4 value = input.sample(fxSampler, in.uv);
    value.b += (u.resolution.x / 2.0) / 255.0;
    return value;
}

fragment float4 fxTestComposite(FXVertex in [[stage_in]],
                                texture2d<float> scratch [[texture(0)]],
                                texture2d<float> original [[texture(1)]],
                                constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = original.sample(fxSampler, in.uv);
    float4 wet = scratch.sample(fxSampler, in.uv);
    wet.b += float(scratch.get_width()) / 255.0;
    wet.g = u.parameters[0].x + u.parameters[1].y;
    wet.r = (u.time + u.aspect + u.resolution.y) / 255.0;
    return fxBlend(dry, wet, u);
}

fragment float4 fxTestPrevious(FXVertex in [[stage_in]],
                               texture2d<float> input [[texture(0)]],
                               texture2d<float> previous [[texture(2)]],
                               constant FXUniforms &u [[buffer(0)]]) {
    return fxBlend(input.sample(fxSampler, in.uv), previous.sample(fxSampler, in.uv), u);
}
