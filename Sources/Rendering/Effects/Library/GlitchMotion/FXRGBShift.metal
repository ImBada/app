#include "../../FXCommon.h"

struct FXRGBShiftParameters {
    FX_SLOT float distance;
    FX_SLOT float angle;
};

// Red moves along the angle and blue against it, by a fraction of the frame
// height. Angles turn clockwise from the right, like Transform. Each channel
// comes from its own premultiplied sample and alpha is their maximum, which
// keeps RGB within alpha. The edge clamps, so an opaque frame stays opaque.
fragment float4 fxRGBShift(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           constant FXUniforms &u [[buffer(0)]],
                           constant FXRGBShiftParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float rad = params.angle * (3.14159265f / 180.0f);
    float2 offset = float2(cos(rad) / u.aspect, sin(rad)) * params.distance;
    float4 red = input.sample(fxSampler, in.uv - offset);
    float4 blue = input.sample(fxSampler, in.uv + offset);
    return fxBlend(dry, float4(red.r, dry.g, blue.b, max3(red.a, dry.a, blue.a)), u);
}
