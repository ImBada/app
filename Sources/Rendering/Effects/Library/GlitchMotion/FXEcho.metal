#include "../../FXCommon.h"

struct FXEchoParameters {
    FX_SLOT float interval;
    FX_SLOT float count;
    FX_SLOT float decay;
    FX_SLOT float mode;
};

// The input with up to eight earlier frames, `interval` seconds apart. Echo
// k is tap k - 1, the stored frame closest to its moment, so echoes step from frame
// to frame instead of smearing, and weigh (1 - decay) times the one before.
// Average divides by the total weight, so a still frame stays as it is.
// Lighten keeps the brightest premultiplied value, like Feedback, so faded
// echoes of a keyed layer lose coverage too.
fragment float4 fxEcho(FXVertex in [[stage_in]],
                       texture2d<float> input [[texture(0)]],
                       texture2d_array<float> stored [[texture(3)]],
                       constant FXUniforms &u [[buffer(0)]],
                       constant FXEchoParameters &params [[buffer(1)]],
                       constant FXFrames &frames [[buffer(2)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    uint count = uint(round(params.count));
    float keep = 1.0f - params.decay;
    float weight = 1.0f;
    float total = 1.0f;
    float4 sum = dry;
    float4 lightest = dry;
    for (uint k = 1; k <= count; k++) {
        weight *= keep;
        float4 echo = stored.sample(fxSampler, in.uv, frames.taps[k - 1], level(0)) * weight;
        sum += echo;
        total += weight;
        lightest = max(lightest, echo);
    }
    return fxBlend(dry, params.mode < 0.5f ? sum / total : lightest, u);
}
