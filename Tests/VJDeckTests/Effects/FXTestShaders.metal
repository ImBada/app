#include "../../../Sources/Rendering/Effects/FXCommon.h"

inline float fxTestSeconds(FXTime time) {
    return float(time.seconds) + time.fraction;
}

// Each scratch pass adds its output width in byte units. The final pass
// verifies that scratch, the original and all uniform blocks are distinct.
fragment float4 fxTestScratch(FXVertex in [[stage_in]],
                              texture2d<float> input [[texture(0)]],
                              constant FXUniforms &u [[buffer(0)]]) {
    float4 value = input.sample(fxSampler, in.uv);
    value.b += (u.resolution.x / 2.0) / 255.0;
    return value;
}

struct FXTestCompositeParameters {
    FX_SLOT float amount;
    FX_SLOT float2 center;
};

fragment float4 fxTestComposite(FXVertex in [[stage_in]],
                                texture2d<float> scratch [[texture(0)]],
                                texture2d<float> original [[texture(1)]],
                                constant FXUniforms &u [[buffer(0)]],
                                constant FXTestCompositeParameters &params [[buffer(1)]]) {
    float4 dry = original.sample(fxSampler, in.uv);
    float4 wet = scratch.sample(fxSampler, in.uv);
    wet.b += float(scratch.get_width()) / 255.0;
    wet.g = params.amount + params.center.y;
    wet.r = (fxTestSeconds(u.time) + u.aspect + u.resolution.y) / 255.0;
    return fxBlend(dry, wet, u);
}

fragment float4 fxTestPrevious(FXVertex in [[stage_in]],
                               texture2d<float> input [[texture(0)]],
                               texture2d<float> previous [[texture(2)]],
                               constant FXUniforms &u [[buffer(0)]]) {
    return fxBlend(input.sample(fxSampler, in.uv), previous.sample(fxSampler, in.uv), u);
}

// Pyramid: a half-size copy into level 0, a copy at u.level, then the final
// pass reads that level at frame UV and reports the level in blue.
fragment float4 fxTestPyramidDown(FXVertex in [[stage_in]],
                                  texture2d<float> input [[texture(0)]],
                                  constant FXUniforms &u [[buffer(0)]]) {
    return input.sample(fxSampler, fxPyramidFrameUV(in.position.xy, u));
}

fragment float4 fxTestPyramidLevel(FXVertex in [[stage_in]],
                                   texture2d<float> input [[texture(0)]],
                                   constant FXUniforms &u [[buffer(0)]]) {
    return input.sample(fxLevelSampler, in.uv, level(float(u.level)));
}

fragment float4 fxTestPyramidFinal(FXVertex in [[stage_in]],
                                   texture2d<float> pyramid [[texture(0)]],
                                   constant FXUniforms &u [[buffer(0)]]) {
    float4 color = pyramid.sample(fxLevelSampler, fxPyramidUV(pyramid, in.uv, u), level(float(u.level)));
    return float4(color.rg, float(u.level) / 8.0f, 1.0f);
}

// Red is the history age over 0.2 s, green the step time over 4 s, and blue
// shows a negative age.
fragment float4 fxTestClock(FXVertex in [[stage_in]],
                            constant FXUniforms &u [[buffer(0)]]) {
    return float4(u.historyAge / 0.2f, fxTestSeconds(u.time) / 4.0f, -u.historyAge * 10.0f, 1.0f);
}

struct FXTestFramesParameters {
    FX_SLOT float age;
};

// Blue is the blue of the stored frame closest to `age` seconds ago, and red
// the number of stored frames.
fragment float4 fxTestFrames(FXVertex in [[stage_in]],
                             texture2d_array<float> stored [[texture(4)]],
                             constant FXTestFramesParameters &params [[buffer(1)]],
                             constant FXFrames &frames [[buffer(2)]]) {
    float4 frame = fxFrame(stored, frames, in.uv, params.age);
    return float4(float(frames.count) / 255.0f, 0.0f, frame.b, 1.0f);
}
