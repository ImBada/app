#include "FXCommon.h"

// The processor's own passes. Effects live in Library/, one Swift and one Metal
// file each.

// One full-screen triangle, top-left UV origin.
vertex FXVertex fxVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv};
}

// Same-size copy of the external input into a mipmapped texture. Reading
// through the input keeps a swizzled view's opaque alpha, which a blit drops.
fragment float4 fxCopy(FXVertex in [[stage_in]],
                       texture2d<float> input [[texture(0)]]) {
    return input.read(uint2(in.position.xy));
}

// Halves pyramid level u.level into the next with a [1 3 3 1] / 8 filter on
// each axis: four bilinear taps, each three quarters of a source texel from
// the output center. Unlike a 2×2 box, it keeps the centroid of a feature
// narrower than a texel, so a moving thin line glides through every level.
// It adds 3/4 source texel² of variance per level.
fragment float4 fxPyramidReduce(FXVertex in [[stage_in]],
                                texture2d<float> input [[texture(0)]],
                                constant FXUniforms &u [[buffer(0)]]) {
    float lod = float(u.level);
    float2 d = 0.75f / float2(input.get_width(u.level), input.get_height(u.level));
    return 0.25f * (input.sample(fxLevelSampler, in.uv - d, level(lod))
                  + input.sample(fxLevelSampler, in.uv + float2(d.x, -d.y), level(lod))
                  + input.sample(fxLevelSampler, in.uv + float2(-d.x, d.y), level(lod))
                  + input.sample(fxLevelSampler, in.uv + d, level(lod)));
}

// A pyramid effect's first scratch pass (FXPyramid.h): frame texel k averages
// pixels 2k and 2k + 1, so one bilinear tap at their shared corner reads the
// 2×2 box. The margin clamps to the frame edge.
fragment float4 fxPyramidDown(FXVertex in [[stage_in]],
                              texture2d<float> input [[texture(0)]],
                              constant FXUniforms &u [[buffer(0)]]) {
    return input.sample(fxSampler, fxPyramidFrameUV(in.position.xy, u));
}

// Stores a step input in a slice of its frame ring, at the same size or
// halved (FXProcessor.frameSize). Halving lands each output texel on the
// corner of a 2×2 block, so one bilinear tap averages it. Level 0 explicitly:
// a mipmapped input's other levels may be stale.
fragment float4 fxFrameCapture(FXVertex in [[stage_in]],
                               texture2d<float> input [[texture(0)]]) {
    return input.sample(fxSampler, in.uv, level(0));
}
