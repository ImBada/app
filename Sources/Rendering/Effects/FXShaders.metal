#include "FXCommon.h"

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

inline float fxLuma(float3 rgb) {
    return dot(rgb, float3(0.2126, 0.7152, 0.0722));
}

// Rotate HSV hue in turns, keeping the channel minimum and maximum fixed.
inline float3 fxRotateHue(float3 rgb, float degrees) {
    float hi = max3(rgb.r, rgb.g, rgb.b);
    float lo = min3(rgb.r, rgb.g, rgb.b);
    float range = hi - lo;
    if (range == 0.0) return rgb;
    float sector = hi == rgb.r ? (rgb.g - rgb.b) / range
                 : hi == rgb.g ? (rgb.b - rgb.r) / range + 2.0
                               : (rgb.r - rgb.g) / range + 4.0;
    float hue = sector / 6.0 + degrees / 360.0;
    float3 wave = abs(fract(hue + float3(0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0);
    return lo + range * saturate(wave - 1.0);
}

fragment float4 fxColorAdjust(FXVertex in [[stage_in]],
                              texture2d<float> input [[texture(0)]],
                              constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    // Brightness offset → contrast about mid-gray → Rec.709 saturation →
    // clamp to the display range → inverse gamma → hue rotation.
    float3 rgb = fxStraight(dry) + u.parameters[0].x;
    rgb = (rgb - 0.5) * u.parameters[1].x + 0.5;
    rgb = saturate(mix(float3(fxLuma(rgb)), rgb, u.parameters[2].x));
    if (u.parameters[3].x != 1.0) rgb = pow(rgb, float3(1.0 / u.parameters[3].x));
    if (u.parameters[4].x != 0.0) rgb = fxRotateHue(rgb, u.parameters[4].x);
    return fxBlend(dry, fxPremultiply(rgb, dry.a), u);
}

fragment float4 fxDuotone(FXVertex in [[stage_in]],
                          texture2d<float> input [[texture(0)]],
                          constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float3 rgb = mix(u.parameters[0].rgb, u.parameters[1].rgb, fxLuma(fxStraight(dry)));
    return fxBlend(dry, fxPremultiply(rgb, dry.a), u);
}

fragment float4 fxInvert(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float3 straight = fxStraight(dry);
    float3 rgb = 1.0 - straight;
    if (u.parameters[0].x == 1.0) {
        float y = fxLuma(straight);
        float target = 1.0 - y;
        float3 chroma = straight - y;
        // Scale along the same hue to keep the same fraction of the available
        // chroma at the inverted luma. The common y * (1-y) cancels out.
        float low = -min3(chroma.r, chroma.g, chroma.b);
        float high = max3(chroma.r, chroma.g, chroma.b);
        float scale = max(low * target, high * y) / max(max(low * y, high * target), 1e-7f);
        rgb = target + scale * chroma;
    }
    return fxBlend(dry, fxPremultiply(rgb, dry.a), u);
}

fragment float4 fxPosterize(FXVertex in [[stage_in]],
                            texture2d<float> input [[texture(0)]],
                            constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float intervals = floor(u.parameters[0].x + 0.5) - 1.0;
    float3 rgb = round(fxStraight(dry) * intervals) / intervals;
    return fxBlend(dry, fxPremultiply(rgb, dry.a), u);
}

fragment float4 fxLumaKey(FXVertex in [[stage_in]],
                          texture2d<float> input [[texture(0)]],
                          constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float y = fxLuma(fxStraight(dry));
    float threshold = u.parameters[0].x;
    float halfWidth = 0.5 * u.parameters[1].x;
    float mask = halfWidth == 0.0 ? step(threshold, y)
        : smoothstep(threshold - halfWidth, threshold + halfWidth, y);
    float keep = u.parameters[2].x > 0 ? 1.0 - mask : mask;
    return fxBlend(dry, dry * keep, u);
}

fragment float4 fxTransform(FXVertex in [[stage_in]],
                            texture2d<float> input [[texture(0)]],
                            constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float2 pos = u.parameters[0].xy;
    float scale = max(u.parameters[1].x, 1e-4f);
    float rad = -u.parameters[2].x * (3.14159265f / 180.0f);
    float c = cos(rad);
    float s = sin(rad);
    float2 d = in.uv - pos;
    float2 p = float2(d.x * u.aspect, d.y) / scale;
    p = float2(p.x * c - p.y * s, p.x * s + p.y * c);
    float2 sampleUV = float2(p.x / u.aspect, p.y) + 0.5f;
    // Rotation and the aspect round trip keep lengths, so the minification is
    // 1/scale in every direction. The level is exactly 0 when the engine skips
    // mips, and unlike implicit derivatives it stays defined in this branch.
    float lod = scale < 1.0f ? -log2(scale) : 0.0f;
    float4 wet = float4(0.0f);
    if (sampleUV.x >= 0.0f && sampleUV.x <= 1.0f && sampleUV.y >= 0.0f && sampleUV.y <= 1.0f) {
        wet = input.sample(fxMipSampler, sampleUV, level(lod));
    }
    return fxBlend(dry, wet, u);
}

fragment float4 fxMirror(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    int mode = int(u.parameters[0].x + 0.5f);
    float2 sampleUV = in.uv;
    if (mode == 0 || mode == 2) sampleUV.x = min(sampleUV.x, 1.0f - sampleUV.x);
    if (mode == 1 || mode == 2) sampleUV.y = min(sampleUV.y, 1.0f - sampleUV.y);
    return fxBlend(dry, input.sample(fxSampler, sampleUV), u);
}

fragment float4 fxKaleidoscope(FXVertex in [[stage_in]],
                               texture2d<float> input [[texture(0)]],
                               constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float segments = max(2.0f, floor(u.parameters[0].x + 0.5f));
    float rot = u.parameters[1].x * (3.14159265f / 180.0f);
    float2 center = u.parameters[2].xy;
    float2 d = in.uv - center;
    float2 p = float2(d.x * u.aspect, d.y);
    float r = length(p);
    float sector = 6.2831853f / segments;
    float a = r > 0.0f ? atan2(p.y, p.x) - rot : 0.0f;
    float phase = fract(a / sector);
    float folded = (0.5f - abs(phase - 0.5f)) * sector + rot;
    float2 q = float2(cos(folded), sin(folded)) * r;
    float2 sampleUV = center + float2(q.x / u.aspect, q.y);
    return fxBlend(dry, input.sample(fxMirrorSampler, sampleUV), u);
}

fragment float4 fxTile(FXVertex in [[stage_in]],
                       texture2d<float> input [[texture(0)]],
                       constant FXUniforms &u [[buffer(0)]]) {
    float2 count = max(float2(1.0f), floor(float2(u.parameters[0].x, u.parameters[1].x) + 0.5f));
    // 1 × 1 is the identity, and the engine skipped mips for it.
    if (count.x * count.y <= 1.0f) {
        float4 dry = input.sample(fxSampler, in.uv);
        return fxBlend(dry, dry, u);
    }
    // At Normal and full Mix, fxBlend returns wet exactly even with a dry of 0,
    // so the full-size dry read beside the mip reads is skipped. The branch is
    // on uniforms, so every pixel takes the same side.
    float4 dry = u.blendMode != 0 || u.mix < 1.0f ? input.sample(fxSampler, in.uv) : 0.0f;
    float2 scaled = in.uv * count;
    // Each output pixel spans count.x by count.y input texels. Constant
    // gradients of the unwrapped coordinate avoid the jumps fract() would put
    // in derivatives at tile seams. Anisotropic filtering takes the level
    // from the shorter axis, so 3 × 1 keeps its full vertical resolution.
    gradient2d footprint(float2(count.x / u.resolution.x, 0.0f), float2(0.0f, count.y / u.resolution.y));
    float4 wet = u.parameters[2].x > 0.0f
        ? input.sample(fxAnisoMirrorSampler, scaled, footprint)
        : input.sample(fxAnisoSampler, fract(scaled), footprint);
    return fxBlend(dry, wet, u);
}

fragment float4 fxWaveWarp(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float amount = u.parameters[0].x;
    float freq = u.parameters[1].x;
    float speed = u.parameters[2].x;
    float2 sampleUV = in.uv;
    if (u.parameters[3].x < 0.5f) {
        sampleUV.x += sin((in.uv.y * freq + u.time * speed) * 6.2831853f) * amount;
    } else {
        sampleUV.y += sin((in.uv.x * freq + u.time * speed) * 6.2831853f) * amount;
    }
    return fxBlend(dry, input.sample(fxMirrorSampler, sampleUV), u);
}

fragment float4 fxPixelate(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float size = u.parameters[0].x;
    if (size <= 0.0f) return fxBlend(dry, dry, u);
    float2 stepSize = float2(size, size * u.aspect);
    float2 sampleUV = (floor(in.uv / stepSize) + 0.5f) * stepSize;
    return fxBlend(dry, input.sample(fxMirrorSampler, sampleUV), u);
}

// MARK: Blur · Light
//
// Blur and Glow run on the pyramid. The first scratch pass writes a 2×2 box
// of the frame into level 0, the engine reduces it to texels of n = 2 << u.level
// frame pixels, a separable Gaussian runs at u.level, and the final pass
// upsamples with a cubic B-spline. Radii are Gaussian sigmas as fractions of
// the frame height.

// Gaussian variance, in level texels squared, that brings the whole chain to
// sigma frame pixels. The box adds 1/4 and each reduction 3/4 of its source
// texel², n² / 4 − 3/4 in all, and the B-spline adds n² / 3, so switching
// levels keeps the total. The level choice (sigma ≤ 3 texels, see
// FXDefinition.blurTexel) keeps the result under 9 for the ten texels each
// side the passes read.
inline float fxPyramidVariance(float sigma, uint level) {
    float n = float(2u << level);
    return (sigma * sigma - (n * n / 4.0f - 0.75f) - n * n / 3.0f) / (n * n);
}

// What the half-size path always adds, in frame pixels squared.
constant float fxPyramidFloor = 0.25f + 4.0f / 3.0f;

// Cubic B-spline in four bilinear taps. Unlike bilinear upsampling, the blur
// it adds does not depend on where a pixel falls between texels, and the
// result has no kinks at texel centers.
inline float4 fxPyramidUpsample(texture2d<float> pyramid, float2 uv, constant FXUniforms &u) {
    float2 size = float2(pyramid.get_width(u.level), pyramid.get_height(u.level));
    float2 t = fxPyramidUV(pyramid, uv, u) * size - 0.5f;
    float2 i = floor(t), f = t - i;
    float2 f2 = f * f, f3 = f2 * f;
    float2 w0 = (1.0f - 3.0f * f + 3.0f * f2 - f3) / 6.0f;
    float2 w1 = (4.0f - 6.0f * f2 + 3.0f * f3) / 6.0f;
    float2 w3 = f3 / 6.0f;
    float2 g0 = w0 + w1, g1 = 1.0f - g0;
    float2 a = (i - 0.5f + w1 / g0) / size, b = (i + 1.5f + w3 / g1) / size;
    float lod = float(u.level);
    return (pyramid.sample(fxLevelSampler, a, level(lod)) * g0.x
          + pyramid.sample(fxLevelSampler, float2(b.x, a.y), level(lod)) * g1.x) * g0.y
         + (pyramid.sample(fxLevelSampler, float2(a.x, b.y), level(lod)) * g0.x
          + pyramid.sample(fxLevelSampler, b, level(lod)) * g1.x) * g1.y;
}

inline float4 fxPyramidGaussian(texture2d<float> input, float2 uv, float2 axis,
                                float sigma, constant FXUniforms &u) {
    float lod = float(u.level);
    float4 sum = input.sample(fxLevelSampler, uv, level(lod));
    float variance = fxPyramidVariance(sigma, u.level);
    if (variance <= 0.0f) return sum;
    float2 texel = axis / float2(input.get_width(u.level), input.get_height(u.level));
    float k = -0.5f / variance;
    float total = 1.0f;
    // Texels i and i + 1 share one bilinear tap.
    for (int i = 1; i < 10; i += 2) {
        float a = exp(k * float(i * i));
        float b = exp(k * float((i + 1) * (i + 1)));
        float w = a + b;
        float2 offset = texel * (float(i) + b / max(w, 1e-30f));
        sum += (input.sample(fxLevelSampler, uv + offset, level(lod))
              + input.sample(fxLevelSampler, uv - offset, level(lod))) * w;
        total += 2.0f * w;
    }
    return sum / total;
}

// Frame texel k averages pixels 2k and 2k + 1, so one bilinear tap at their
// shared corner reads the 2×2 box. The margin clamps to the frame edge.
fragment float4 fxBlurDown(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           constant FXUniforms &u [[buffer(0)]]) {
    return input.sample(fxSampler, fxPyramidFrameUV(in.position.xy, u));
}

fragment float4 fxBlurX(FXVertex in [[stage_in]],
                        texture2d<float> input [[texture(0)]],
                        constant FXUniforms &u [[buffer(0)]]) {
    return fxPyramidGaussian(input, in.uv, float2(1, 0), u.parameters[0].x * u.resolution.y, u);
}

fragment float4 fxBlurY(FXVertex in [[stage_in]],
                        texture2d<float> input [[texture(0)]],
                        constant FXUniforms &u [[buffer(0)]]) {
    return fxPyramidGaussian(input, in.uv, float2(0, 1), u.parameters[0].x * u.resolution.y, u);
}

fragment float4 fxBlur(FXVertex in [[stage_in]],
                       texture2d<float> blurred [[texture(0)]],
                       texture2d<float> original [[texture(1)]],
                       constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = original.sample(fxSampler, in.uv);
    float4 wet = fxPyramidUpsample(blurred, in.uv, u);
    // Below the floor of the half-size path, fade it in by variance: for
    // small sigma a Gaussian adds sigma² / 2 times the Laplacian, and so
    // does this mix.
    float sigma = u.parameters[0].x * u.resolution.y;
    if (sigma * sigma < fxPyramidFloor) wet = mix(dry, wet, sigma * sigma / fxPyramidFloor);
    return fxBlend(dry, wet, u);
}

// Thresholds every frame pixel before the 2×2 average, so lines one or two
// pixels wide keep their energy in the pyramid. Brightness is the largest
// straight channel, so saturated colors glow too.
fragment float4 fxGlowExtract(FXVertex in [[stage_in]],
                              texture2d<float> input [[texture(0)]],
                              constant FXUniforms &u [[buffer(0)]]) {
    int2 last = int2(input.get_width(), input.get_height()) - 1;
    int2 frame = (int2(in.position.xy) - FX_PYRAMID_MARGIN) * 2;
    uint2 p = uint2(clamp(frame, 0, last)), q = uint2(clamp(frame + 1, 0, last));
    float threshold = u.parameters[0].x;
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
                        constant FXUniforms &u [[buffer(0)]]) {
    return fxPyramidGaussian(input, in.uv, float2(1, 0), u.parameters[2].x * u.resolution.y, u);
}

fragment float4 fxGlowY(FXVertex in [[stage_in]],
                        texture2d<float> input [[texture(0)]],
                        constant FXUniforms &u [[buffer(0)]]) {
    return fxPyramidGaussian(input, in.uv, float2(0, 1), u.parameters[2].x * u.resolution.y, u);
}

// Adds the premultiplied glow, so it carries the coverage it came from and
// RGB never exceeds alpha.
fragment float4 fxGlow(FXVertex in [[stage_in]],
                       texture2d<float> glow [[texture(0)]],
                       texture2d<float> original [[texture(1)]],
                       constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = original.sample(fxSampler, in.uv);
    float4 light = fxPyramidUpsample(glow, in.uv, u);
    return fxBlend(dry, min(dry + light * u.parameters[1].x, 1.0f), u);
}

// Sobel on straight luma. Taps sit one 1080-line pixel apart, so lines take
// the same share of the frame at any resolution. Lines in the line color over
// black keep the input's coverage; Add or Screen lays them over the image.
fragment float4 fxEdgeDetect(FXVertex in [[stage_in]],
                             texture2d<float> input [[texture(0)]],
                             constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float2 d = float2(1.0f / u.aspect, 1.0f) / 1080.0f;
    float l[9];
    for (int i = 0; i < 9; i++) {
        float2 offset = float2(float(i % 3) - 1.0f, float(i / 3) - 1.0f) * d;
        l[i] = i == 4 ? 0.0f : fxLuma(fxStraight(input.sample(fxSampler, in.uv + offset)));
    }
    float gx = (l[2] + 2.0f * l[5] + l[8]) - (l[0] + 2.0f * l[3] + l[6]);
    float gy = (l[6] + 2.0f * l[7] + l[8]) - (l[0] + 2.0f * l[1] + l[2]);
    // A full black-to-white step gives 4.
    float edge = saturate(length(float2(gx, gy)) * 0.25f * u.parameters[0].x);
    return fxBlend(dry, fxPremultiply(u.parameters[1].rgb * edge, dry.a), u);
}

// MARK: Glitch · Motion
//
// Distances are fractions of the frame height. Random patterns hash the shared
// clock with integer PCG, which gives the same bits on every GPU and at any
// uptime, unlike sin-based hashes, so a deck preview and Master match.

// PCG hash (Jarzynski and Olano, "Hash Functions for GPU Rendering", 2020).
inline uint fxHash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

inline uint fxHash(uint a, uint b, uint c) {
    return fxHash(a ^ fxHash(b ^ fxHash(c)));
}

// Uniform in [0, 1).
inline float fxRandom(uint hash) {
    return float(hash >> 8) * (1.0f / 16777216.0f);
}

// Whole periods of the clock at the given rate. A rate of 0 holds period 0.
inline uint fxTick(float time, float rate) {
    return as_type<uint>(int(floor(time * rate)));
}

// Red moves along the angle and blue against it. Angles turn clockwise from
// the right, like Transform. Each channel comes from its own premultiplied
// sample and alpha is their maximum, which keeps RGB within alpha. The edge
// clamps, so an opaque frame stays opaque.
fragment float4 fxRGBShift(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float rad = u.parameters[1].x * (3.14159265f / 180.0f);
    float2 offset = float2(cos(rad) / u.aspect, sin(rad)) * u.parameters[0].x;
    float4 red = input.sample(fxSampler, in.uv - offset);
    float4 blue = input.sample(fxSampler, in.uv + offset);
    return fxBlend(dry, float4(red.r, dry.g, blue.b, max3(red.a, dry.a, blue.a)), u);
}

constexpr sampler fxWrapSampler(coord::normalized, s_address::repeat, t_address::clamp_to_edge,
                                filter::linear);

// Horizontal bands slide sideways and some square blocks split red and blue
// apart. The pattern holds for each 1 / speed seconds of the shared clock.
// Offsets are whole pixels, so moved content stays sharp, and rows wrap
// around, so an opaque frame stays opaque.
fragment float4 fxGlitch(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float amount = u.parameters[0].x;
    float size = u.parameters[1].x;
    uint tick = fxTick(u.time, u.parameters[2].x);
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
                      constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float scanlines = u.parameters[0].x, noise = u.parameters[1].x;
    float wobble = u.parameters[2].x, bleed = u.parameters[3].x;
    constexpr float line = 1.0f / 1080.0f;
    uint frame = fxTick(u.time, 60.0f);
    uint row = uint(in.uv.y * 1080.0f);
    float center = fract(u.time / 11.0f) * 1.4f - 0.2f;
    float band = saturate(1.0f - abs(in.uv.y - center) * 25.0f);
    float jitter = fxRandom(fxHash(frame, row, 3u)) - 0.5f;
    float sway = sin(6.2831853f * fract(in.uv.y * 2.0f + u.time * 0.3f));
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
                           constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float frames = u.historyAge * 60.0f;
    // Unlike pow, gives 1 for amount 0 at age 0.
    float fade = exp2(frames * log2(max(u.parameters[0].x, 1e-6f)));
    float zoom = exp2(frames * log2(1.0f + u.parameters[1].x));
    float rad = frames * u.parameters[2].x * (3.14159265f / 180.0f);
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
    float offset = 0.001f + 0.998f * fxRandom(fxHash(pixel.x, pixel.y, as_type<uint>(u.time)));
    trail = floor(trail * 255.0f + offset) / 255.0f;
    return fxBlend(dry, max(dry, trail), u);
}

// Flashes the color over the input's coverage for the first half of each
// cycle, so a keyed deck flashes only its content. The clock starts on the
// first frame drawn after the step appears, so that frame flashes, and speed 0
// holds the flash. Leading by 1% of a cycle keeps frames that land on a half
// cycle, as 30 Hz does at 60 Hz, on its later side despite float rounding.
fragment float4 fxStrobe(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    if (fract(u.time * u.parameters[0].x + 0.01f) >= 0.5f) return dry;
    return fxBlend(dry, fxPremultiply(u.parameters[1].rgb, dry.a), u);
}
