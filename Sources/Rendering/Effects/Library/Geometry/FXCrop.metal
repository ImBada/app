#include "../../FXCommon.h"

struct FXCropParameters {
    FX_SLOT float left;
    FX_SLOT float right;
    FX_SLOT float top;
    FX_SLOT float bottom;
};

fragment float4 fxCrop(FXVertex in [[stage_in]],
                       texture2d<float> input [[texture(0)]],
                       constant FXUniforms &u [[buffer(0)]],
                       constant FXCropParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    // What is kept, in pixels.
    float2 start = float2(params.left, params.top) * u.resolution;
    float2 end = (1.0f - float2(params.right, params.bottom)) * u.resolution;
    // The share of this pixel inside it on each axis, so an edge moves smoothly
    // between pixels. Nothing is left once two opposite sides meet.
    float2 pixel = in.position.xy;
    float2 inside = max(saturate(pixel - start + 0.5f) + saturate(end - pixel + 0.5f) - 1.0f, 0.0f);
    return fxBlend(dry, dry * (inside.x * inside.y), u);
}
