#include "../../FXPyramid.h"

struct FXGlowParameters {
    FX_SLOT float threshold;
    FX_SLOT float intensity;
    FX_SLOT float radius;
};

// Thresholds every frame pixel before the 2×2 average, so lines one or two
// pixels wide keep their energy in the pyramid. Brightness is the largest
// straight channel, so saturated colors glow too.
fragment float4 fxGlowExtract(FXVertex in [[stage_in]],
                              texture2d<float> input [[texture(0)]],
                              constant FXUniforms &u [[buffer(0)]],
                              constant FXGlowParameters &params [[buffer(1)]]) {
    int2 last = int2(input.get_width(), input.get_height()) - 1;
    int2 frame = (int2(in.position.xy) - FX_PYRAMID_MARGIN) * 2;
    uint2 p = uint2(clamp(frame, 0, last)), q = uint2(clamp(frame + 1, 0, last));
    float threshold = params.threshold;
    float4 sum = 0.0f;
    for (uint i = 0; i < 4; i++) {
        float4 color = input.read(uint2(i & 1 ? q.x : p.x, i & 2 ? q.y : p.y));
        float3 straight = fxStraight(color);
        sum += color * smoothstep(threshold, threshold + 0.2f, max3(straight.r, straight.g, straight.b));
    }
    return sum * 0.25f;
}

fragment float4 fxGlowX(FXVertex in [[stage_in]],
                        texture2d<float> input [[texture(0)]],
                        constant FXUniforms &u [[buffer(0)]],
                        constant FXGlowParameters &params [[buffer(1)]]) {
    return fxPyramidGaussian(input, in.uv, float2(1, 0), params.radius * u.resolution.y, u);
}

fragment float4 fxGlowY(FXVertex in [[stage_in]],
                        texture2d<float> input [[texture(0)]],
                        constant FXUniforms &u [[buffer(0)]],
                        constant FXGlowParameters &params [[buffer(1)]]) {
    return fxPyramidGaussian(input, in.uv, float2(0, 1), params.radius * u.resolution.y, u);
}

// Adds the premultiplied glow, so it carries the coverage it came from and
// RGB never exceeds alpha.
fragment float4 fxGlow(FXVertex in [[stage_in]],
                       texture2d<float> glow [[texture(0)]],
                       texture2d<float> original [[texture(1)]],
                       constant FXUniforms &u [[buffer(0)]],
                       constant FXGlowParameters &params [[buffer(1)]]) {
    float4 dry = original.sample(fxSampler, in.uv);
    float4 light = fxPyramidUpsample(glow, in.uv, u);
    return fxBlend(dry, min(dry + light * params.intensity, 1.0f), u);
}
