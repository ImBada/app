#pragma once
#include "FXShaderTypes.h"
#include "../BlendModes.h"
using namespace metal;

struct FXVertex {
    float4 position [[position]];
    float2 uv;
};

constexpr sampler fxSampler(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler fxMirrorSampler(coord::normalized, address::mirrored_repeat, filter::linear);

// Only for effects with FXDefinition.mipmappedInputWhen, and only when the
// level is 0 whenever the engine skipped mip generation, because the other
// levels then hold stale data. FX inputs and outputs share one size, so the
// minification is known per frame: pass level() or constant gradients
// instead of relying on implicit derivatives.
constexpr sampler fxMipSampler(coord::normalized, address::clamp_to_edge,
                               filter::linear, mip_filter::linear);
// Anisotropic variants take the level from the shorter gradient axis and
// filter along the longer one, up to a 16:1 ratio.
constexpr sampler fxAnisoSampler(coord::normalized, address::clamp_to_edge,
                                 filter::linear, mip_filter::linear, max_anisotropy(16));
constexpr sampler fxAnisoMirrorSampler(coord::normalized, address::mirrored_repeat,
                                       filter::linear, mip_filter::linear, max_anisotropy(16));

// Pyramid effects (FXDefinition.pyramidTexelWhen) sample exactly level(u.level).
// Level 0 holds the frame at half size inside FX_PYRAMID_MARGIN texels of
// clamped edge, then padding. The first scratch pass, which writes level 0,
// finds its frame UV with fxPyramidFrameUV. Later passes read the pyramid at
// their own UV, and the final pass maps frame UV with fxPyramidUV.
constexpr sampler fxLevelSampler(coord::normalized, address::clamp_to_edge,
                                 filter::linear, mip_filter::nearest);

inline float2 fxPyramidFrameUV(float2 position, constant FXUniforms &u) {
    return (position - float(FX_PYRAMID_MARGIN)) * 2.0f / u.resolution;
}

inline float2 fxPyramidUV(texture2d<float> pyramid, float2 uv, constant FXUniforms &u) {
    return (uv * u.resolution * 0.5f + float(FX_PYRAMID_MARGIN))
         / float2(pyramid.get_width(), pyramid.get_height());
}

// Clock rates are rounded to 1/65536 Hz, so whole seconds times the rate is an
// exact integer product. Phases and ticks then keep full precision at any
// uptime, and every GPU gets the same bits, so a deck preview and Master match.
// Rates stay within ±32767 Hz.
struct FXCycles {
    // Whole cycles since the clock's zero, wrapping at 2^32.
    uint count;
    // Position in the current cycle, 0 up to, not including, 1.
    float phase;
};

inline FXCycles fxCycles(FXTime time, float rate) {
    int fixedRate = int(rint(clamp(rate, -32767.0f, 32767.0f) * 65536.0f));
    // The 64-bit product of seconds and the 16.16 rate.
    uint low = time.seconds * as_type<uint>(fixedRate);
    int high = mulhi(as_type<int>(time.seconds), fixedRate);
    float cycles = float(low & 0xFFFFu) * (1.0f / 65536.0f)
                 + time.fraction * (float(fixedRate) * (1.0f / 65536.0f));
    float whole = floor(cycles);
    uint count = (as_type<uint>(high) << 16 | low >> 16) + as_type<uint>(int(whole));
    return { count, cycles - whole };
}

// fract(time × rate). Animated effects build motion on this instead of
// multiplying time themselves.
inline float fxPhase(FXTime time, float rate) {
    return fxCycles(time, rate).phase;
}

// Whole periods of the clock at the given rate. A rate of 0 holds period 0.
inline uint fxTick(FXTime time, float rate) {
    return fxCycles(time, rate).count;
}

// Parameters: each effect declares a struct with one FX_SLOT field per parameter,
// in definition order, named by its ID: float for sliders, toggles (0 or 1) and
// dropdowns (the option's index), float2 for points, float4 for colors. Its
// fragments read it as `constant FX<Name>Parameters &params [[buffer(1)]]`, and
// FXLibraryTests checks the names, order and types against the definition.
#define FX_SLOT alignas(16)

// Every FX texture, including scratch and history, carries premultiplied RGBA.
// Do color math on straight RGB, then premultiply before blending or storing.
// A mask that changes coverage scales all four channels together.
inline float3 fxStraight(float4 color) {
    return color.a > 0.0 ? color.rgb / color.a : float3(0);
}

inline float4 fxPremultiply(float3 rgb, float alpha) {
    return float4(rgb * alpha, alpha);
}

// Rec. 709 luma of straight RGB.
inline float fxLuma(float3 rgb) {
    return dot(rgb, float3(0.2126, 0.7152, 0.0722));
}

// Texture 0 is the preceding pass (the effect input for single-pass effects).
// Multi-pass effects also get the original at 1. Feedback reads history at 2.
// Every fragment can read its definition's lookup texture at 3, and an effect
// with FXDefinition.frames reads its stored frames at 4 (FXFrames). Displace
// reads another deck's picture at 5 (FXDefinition.sourceDeckWhen), and Browser
// Source its web page (FXDefinition.webPage). An effect with a text reads its texture at 6 (FXDefinition.textLookup). One with numbers in a chosen
// font reads their sheet at 3 instead (FXDefinition.glyphLookup).
// Only the final fragment calls fxBlend. Fold wet alpha into the blend
// equations so only dry RGB needs unpremultiplication, even for a keyer.
// What an effect draws beyond the picture's own coverage, such as Title on an
// empty deck, has nothing to blend with there and keeps its color.
inline float4 fxBlended(float4 dry, float4 wet, uint blendMode) {
    float3 plain = wet.rgb;
    switch (blendMode) {
        case 1: wet.rgb = min(wet.rgb + fxStraight(dry) * wet.a, float3(wet.a)); break;
        case 2: wet.rgb *= fxStraight(dry); break;
        case 3: wet.rgb += fxStraight(dry) * (wet.a - wet.rgb); break;
        case 0: break;
        default: // The shared modes do not fold: they need straight wet RGB too.
            wet.rgb = blendColor(int(blendMode), saturate(fxStraight(dry)), saturate(fxStraight(wet))) * wet.a;
            break;
    }
    if (blendMode != 0 && wet.a > dry.a) wet.rgb = mix(plain, wet.rgb, dry.a / wet.a);
    return wet;
}

inline float4 fxBlend(float4 dry, float4 wet, constant FXUniforms &u) {
    return mix(dry, fxBlended(dry, wet, u.blendMode), u.mix);
}

// Effects with FXDefinition.frames read their past inputs through these. The
// stored frames may be smaller than the input, so sample them by UV.
// The slice stored closest to `age` seconds ago. Ties go to the newer one.
// Ages ascend, so a binary search with a fixed number of steps finds the
// newest frame at most `age` old. Ages that every pixel reads are cheaper as
// FXFrameHistory.taps, found once on the CPU.
static_assert((FX_FRAME_CAPACITY & (FX_FRAME_CAPACITY - 1)) == 0, "binary search steps");
inline uint fxFrameSlice(constant FXFrames &frames, float age) {
    uint i = 0;
    for (uint step = FX_FRAME_CAPACITY / 2; step > 0; step /= 2) {
        uint next = i + step;
        i = next < frames.count && frames.ages[next] <= age ? next : i;
    }
    uint older = min(i + 1, frames.count - 1);
    return age - frames.ages[i] <= frames.ages[older] - age ? frames.slices[i] : frames.slices[older];
}

inline float4 fxFrame(texture2d_array<float> stored, constant FXFrames &frames, float2 uv, float age) {
    return stored.sample(fxSampler, uv, fxFrameSlice(frames, age), level(0));
}
