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

// Blends a Feedback step's output (texture 0) over its input (texture 1) when
// its history keeps the output unblended (FXBlendMode.blendsAfterHistory).
fragment float4 fxBlendOver(FXVertex in [[stage_in]],
                            texture2d<float> wet [[texture(0)]],
                            texture2d<float> dry [[texture(1)]],
                            constant FXUniforms &u [[buffer(0)]]) {
    return fxBlend(dry.sample(fxSampler, in.uv), wet.sample(fxSampler, in.uv), u);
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
// halved (FXProcessor.frameSize); u.resolution is the ring's size. Halving
// once lands each output texel on the corner of a 2×2 block, so one bilinear
// tap averages it. Halving more, four taps a quarter texel from the centre
// sit on the corners of the 2×2 blocks of a 4×4 one. Level 0 explicitly: a
// mipmapped input's other levels may be stale.
fragment float4 fxFrameCapture(FXVertex in [[stage_in]],
                               texture2d<float> input [[texture(0)]],
                               constant FXUniforms &u [[buffer(0)]]) {
    if (float(input.get_width()) <= 2.0f * u.resolution.x) {
        return input.sample(fxSampler, in.uv, level(0));
    }
    float2 d = 0.25f / u.resolution;
    return 0.25f * (input.sample(fxSampler, in.uv - d, level(0))
                    + input.sample(fxSampler, in.uv + float2(d.x, -d.y), level(0))
                    + input.sample(fxSampler, in.uv + float2(-d.x, d.y), level(0))
                    + input.sample(fxSampler, in.uv + d, level(0)));
}

// Copies one stored frame, frames.taps[0], into a ring of another size.
fragment float4 fxFrameCopy(FXVertex in [[stage_in]],
                            texture2d_array<float> stored [[texture(4)]],
                            constant FXFrames &frames [[buffer(2)]]) {
    return stored.sample(fxSampler, in.uv, frames.taps[0], level(0));
}
