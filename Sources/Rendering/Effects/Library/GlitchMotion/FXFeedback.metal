#include "../../FXRandom.h"

struct FXFeedbackParameters {
    FX_SLOT float amount;
    FX_SLOT float zoom;
    FX_SLOT float rotation;
};

constexpr sampler fxPixelSampler(coord::pixel, address::clamp_to_zero, filter::linear);

// Lightens the input with the previous output, faded, zoomed and rotated
// about the frame center, per premultiplied channel. The current frame shows
// at full strength with trails behind it, and keyed layers fade the trails'
// coverage too. Outside the previous frame is transparent. Amount, zoom and
// rotation are per 1/60 s and scale with the history's age, so trails move
// and fade alike at any refresh rate and age 0 changes nothing. Positive zoom
// spreads trails outward, and positive rotation turns them clockwise like
// Transform.
fragment float4 fxFeedback(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           texture2d<float> previous [[texture(2)]],
                           constant FXUniforms &u [[buffer(0)]],
                           constant FXFeedbackParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float frames = u.historyAge * 60.0f;
    // Unlike pow, gives 1 for amount 0 at age 0.
    float fade = exp2(frames * log2(max(params.amount, 1e-6f)));
    float zoom = exp2(frames * log2(1.0f + params.zoom));
    float rad = frames * params.rotation * (3.14159265f / 180.0f);
    // In pixels, so rotation keeps the aspect, and without zoom or rotation
    // each pixel reads exactly its own texel and a still frame never drifts.
    float2 center = u.resolution * 0.5f;
    float2 d = (in.position.xy - center) / zoom;
    if (rad != 0.0f) {
        float c = cos(rad), s = sin(rad);
        d = float2(d.x * c + d.y * s, d.y * c - d.x * s);
    }
    float4 trail = previous.sample(fxPixelSampler, center + d) * fade;
    // Round to 8-bit codes up with the probability of the fraction, so the
    // trail fades by the expected amount at any rate instead of sticking where
    // one frame's fade rounds back to the same code. All four channels share
    // the offset, which keeps RGB within alpha, and the margins absorb float
    // error on exact codes.
    uint2 pixel = uint2(in.position.xy);
    uint seed = fxHash(u.time.seconds) ^ as_type<uint>(u.time.fraction);
    float offset = 0.001f + 0.998f * fxRandom(fxHash(pixel.x, pixel.y, seed));
    trail = floor(trail * 255.0f + offset) / 255.0f;
    return fxBlend(dry, max(dry, trail), u);
}
