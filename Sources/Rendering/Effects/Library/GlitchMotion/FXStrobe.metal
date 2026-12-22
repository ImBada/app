#include "../../FXCommon.h"

struct FXStrobeParameters {
    FX_SLOT float speed;
    FX_SLOT float4 color;
};

// Flashes the color over the input's coverage for the first half of each
// cycle, so a keyed deck flashes only its content. The clock starts on the
// first frame drawn after the step appears, so that frame flashes, and speed 0
// holds the flash. Leading by a third of a millisecond keeps frames that land
// on a half cycle, as 30 Hz does at 60 Hz, on its later side despite float
// rounding. Set in beats, cycles are counted from the BPM Clock's first beat
// instead, and the lead is 1/3000 of one.
fragment float4 fxStrobe(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]],
                         constant FXStrobeParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    if (fract(fxPhase(u.time, params.speed) + params.speed / 3000.0f) >= 0.5f) return dry;
    return fxBlend(dry, fxPremultiply(params.color.rgb, dry.a), u);
}
