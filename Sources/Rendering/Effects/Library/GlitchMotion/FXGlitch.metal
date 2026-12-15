#include "../../FXRandom.h"

struct FXGlitchParameters {
    FX_SLOT float amount;
    FX_SLOT float block;
    FX_SLOT float speed;
};

constexpr sampler fxWrapSampler(coord::normalized, s_address::repeat, t_address::clamp_to_edge,
                                filter::linear);

// Horizontal bands slide sideways and some square blocks split red and blue
// apart. The pattern holds for each 1 / speed seconds of the shared clock.
// Sizes are fractions of the frame height. Offsets are whole pixels, so moved
// content stays sharp, and rows wrap around, so an opaque frame stays opaque.
fragment float4 fxGlitch(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]],
                         constant FXGlitchParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float amount = params.amount;
    float size = params.block;
    uint tick = fxTick(u.time, params.speed);
    float2 uv = in.uv;
    // Up to 60% of bands slide, by up to 30% of the frame height either way.
    uint band = fxHash(tick, uint(in.uv.y / size), 1u);
    if (fxRandom(band) < amount * 0.6f) {
        float shift = (fxRandom(fxHash(band)) - 0.5f) * amount * 0.6f;
        uv.x += round(shift * u.resolution.y) / u.resolution.x;
    }
    // Up to 25% of blocks split, by up to a block size each way.
    uint2 cell = uint2(float2(in.uv.x * u.aspect, in.uv.y) / size);
    uint block = fxHash(tick, cell.x | (cell.y << 16), 2u);
    float4 wet = input.sample(fxWrapSampler, uv);
    if (fxRandom(block) < amount * 0.25f) {
        float split = (0.25f + 0.75f * fxRandom(fxHash(block))) * amount * size;
        float2 d = float2(round(split * u.resolution.y) / u.resolution.x, 0.0f);
        float4 red = input.sample(fxWrapSampler, uv - d);
        float4 blue = input.sample(fxWrapSampler, uv + d);
        wet = float4(red.r, wet.g, blue.b, max3(red.a, wet.a, blue.a));
    }
    return fxBlend(dry, wet, u);
}
