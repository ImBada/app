#include "../../FXRandom.h"

struct FXVHSParameters {
    FX_SLOT float scanlines;
    FX_SLOT float noise;
    FX_SLOT float wobble;
    FX_SLOT float bleed;
};

// FCC YIQ chroma of linear (here premultiplied) RGB, and RGB for a chroma change.
inline float2 fxIQ(float3 rgb) {
    return float2(dot(rgb, float3(0.595716f, -0.274453f, -0.321263f)),
                  dot(rgb, float3(0.211456f, -0.522591f, 0.311135f)));
}

inline float3 fxFromIQ(float2 iq) {
    return float3(dot(iq, float2(0.956296f, 0.621024f)),
                  dot(iq, float2(-0.272122f, -0.647381f)),
                  dot(iq, float2(-1.106989f, 1.704615f)));
}

// A worn tape in one pass of ten taps. Grain, row jitter and tap spacing are
// in 1080-line pixels and change every 1/60 s of the shared clock.
// - Scanlines: 240 per frame height, with a cosine profile averaged over each
//   pixel's height (a sinc factor). A small frame gets an even gray instead of
//   moiré, and the mean brightness is 1 − scanlines / 2 at any resolution.
// - Wobble: rows jitter and sway sideways, and a tracking band rolls down the
//   frame every 11 s with stronger shifts and grain.
// - Color bleed: luma softens and YIQ chroma trails to the right.
fragment float4 fxVHS(FXVertex in [[stage_in]],
                      texture2d<float> input [[texture(0)]],
                      constant FXUniforms &u [[buffer(0)]],
                      constant FXVHSParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float scanlines = params.scanlines, noise = params.noise;
    float wobble = params.wobble, bleed = params.bleed;
    constexpr float line = 1.0f / 1080.0f;
    uint frame = fxTick(u.time, 60.0f);
    uint row = uint(in.uv.y * 1080.0f);
    float center = fxPhase(u.time, 1.0f / 11.0f) * 1.4f - 0.2f;
    float band = saturate(1.0f - abs(in.uv.y - center) * 25.0f);
    float jitter = fxRandom(fxHash(frame, row, 3u)) - 0.5f;
    float sway = sin(6.2831853f * fract(in.uv.y * 2.0f + fxPhase(u.time, 0.3f)));
    float tracking = band * (4.0f + 16.0f * fxRandom(fxHash(frame, row, 4u)));
    float shift = wobble * line * (2.0f * jitter + 1.5f * sway + tracking);
    float2 uv = float2(in.uv.x + shift / u.aspect, in.uv.y);

    float2 dx = float2(bleed * line / u.aspect, 0.0f);
    float4 color = 0.5f * input.sample(fxSampler, uv)
                 + 0.25f * (input.sample(fxSampler, uv - dx) + input.sample(fxSampler, uv + dx));
    // Chroma differences, so no bleed leaves the color exactly as it was.
    float2 base = fxIQ(color.rgb), drift = 0.0f;
    float total = 1.0f;
    for (int k = 1; k <= 6; k++) {
        float w = exp2(-0.5f * float(k));
        drift += (fxIQ(input.sample(fxSampler, uv - dx * (3.0f * float(k))).rgb) - base) * w;
        total += w;
    }
    float3 rgb = color.rgb + fxFromIQ(drift / total);

    float wave = cos(6.2831853f * fract(240.0f * in.uv.y));
    float halfPixel = 3.14159265f * 240.0f / u.resolution.y;
    rgb *= 1.0f - scanlines * 0.5f * (1.0f - wave * sin(halfPixel) / halfPixel);
    uint2 grain = uint2(in.uv * float2(1080.0f * u.aspect, 1080.0f));
    rgb += (fxRandom(fxHash(frame, grain.x, grain.y)) - 0.5f) * (noise + wobble * band) * 0.4f * color.a;
    return fxBlend(dry, float4(clamp(rgb, 0.0f, color.a), color.a), u);
}
