#include "../../FXRandom.h"

struct FXTimeGlitchParameters {
    FX_SLOT float mode;
    FX_SLOT float delay;
    FX_SLOT float block;
    FX_SLOT float speed;
};

// Shows parts of the picture from earlier moments, up to `delay` seconds
// back. RGB takes red, green and blue from now, half the delay and the full
// delay, in that order at speed 0 and in a new order each 1 / speed seconds.
// Block gives each square block, sized as a fraction of the frame height,
// its own delay, drawn again each period. Like Glitch, it follows the shared
// clock, so a deck preview and Master match.
fragment float4 fxTimeGlitch(FXVertex in [[stage_in]],
                             texture2d<float> input [[texture(0)]],
                             texture2d_array<float> stored [[texture(3)]],
                             constant FXUniforms &u [[buffer(0)]],
                             constant FXTimeGlitchParameters &params [[buffer(1)]],
                             constant FXFrames &frames [[buffer(2)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    uint tick = fxTick(u.time, params.speed);
    float4 wet;
    if (params.mode < 0.5f) {
        // Shares of the delay for red, green and blue, one of six orders.
        constexpr float3 orders[6] = {
            float3(0, 0.5, 1), float3(0, 1, 0.5), float3(0.5, 0, 1),
            float3(0.5, 1, 0), float3(1, 0, 0.5), float3(1, 0.5, 0),
        };
        float3 shares = orders[params.speed > 0.0f ? fxHash(tick, 0u, 3u) % 6u : 0u];
        // Taps 0 and 1 are the frames closest to half and the full delay.
        float4 middle = stored.sample(fxSampler, in.uv, frames.taps[0], level(0));
        float4 full = stored.sample(fxSampler, in.uv, frames.taps[1], level(0));
        float4 red = shares.r == 0.0f ? dry : shares.r < 1.0f ? middle : full;
        float4 green = shares.g == 0.0f ? dry : shares.g < 1.0f ? middle : full;
        float4 blue = shares.b == 0.0f ? dry : shares.b < 1.0f ? middle : full;
        wet = float4(red.r, green.g, blue.b, max3(red.a, green.a, blue.a));
    } else {
        uint2 cell = uint2(float2(in.uv.x * u.aspect, in.uv.y) / params.block);
        float share = fxRandom(fxHash(tick, cell.x | (cell.y << 16), 4u));
        wet = fxFrame(stored, frames, in.uv, share * params.delay);
    }
    return fxBlend(dry, wet, u);
}
