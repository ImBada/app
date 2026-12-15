#include "../../FXCommon.h"

struct FXHalftoneParameters {
    FX_SLOT float size;
    FX_SLOT float angle;
    FX_SLOT float shape;
    FX_SLOT float mode;
    FX_SLOT float softness;
};

// One screen: cells `spacing` pixels apart, turned by `angle` about the frame
// center. Returns the mean of the pixel's cell, read from the mip level the
// cell spans so it holds still while the picture moves, and sets `local` to
// the pixel's place in its cell, -0.5...0.5 on each axis.
inline float4 fxScreenCell(texture2d<float> input, float2 centered, float spacing, float angle,
                           constant FXUniforms &u, thread float2 &local) {
    float2 across = float2(cos(angle), sin(angle));
    float2 down = float2(-across.y, across.x);
    float2 turned = float2(dot(centered, across), dot(centered, down)) / spacing;
    float2 cell = floor(turned) + 0.5f;
    local = turned - cell;
    float2 uv = (cell.x * across + cell.y * down) * spacing / u.resolution + 0.5f;
    return input.sample(fxMipSampler, uv, level(log2(spacing)));
}

// How much of a pixel a dot covers when the dots cover `amount` of their
// cells. Each shape's spot function f(d) is the share of the cell its dot
// covers when it reaches distance d, so a pixel at d is inside while f(d)
// is below the amount. Dividing by f'(d) turns that into a distance from the
// dot's edge, ramped over `edge` cells. Over a cell, f is spread evenly
// across 0...1, so a ramp centred on the amount keeps the cell's mean only
// while it stays inside 0...1: a dot or hole smaller than the ramp narrows it.
inline float fxDotCoverage(float amount, float2 local, uint shape, float edge) {
    if (amount <= 0.0f) return 0.0f;
    if (amount >= 1.0f) return 1.0f;
    float spot, slope;
    if (shape == 1) {
        // Line: a band across the cell.
        float d = abs(local.y);
        spot = 2.0f * d;
        slope = 2.0f;
    } else if (shape == 2) {
        // Square: grows to the cell's sides.
        float d = max(abs(local.x), abs(local.y));
        spot = 4.0f * d * d;
        slope = 8.0f * d;
    } else {
        // Circle: a disk until it meets the cell's sides at 0.5, then the disk
        // less the four caps beyond them, up to the corners at sqrt(0.5).
        float d = length(local);
        spot = M_PI_F * d * d;
        slope = 2.0f * M_PI_F * d;
        if (d > 0.5f) {
            float beyond = acos(0.5f / d);
            spot -= 4.0f * (d * d * beyond - 0.5f * sqrt(d * d - 0.25f));
            slope -= 8.0f * d * beyond;
        }
    }
    float ramp = min(max(slope, 1e-3f) * edge, 2.0f * min(amount, 1.0f - amount));
    return saturate((amount - spot) / ramp + 0.5f);
}

// Mono draws white dots for luma on black. CMYK prints cyan, magenta, yellow
// and black dots on white paper, each screen at its own angle (15°, 75°, 0°
// and 45° at the default Angle). RGB adds red, green and blue dots on black,
// at 15°, 45° and 75°. Angle turns every screen together.
fragment float4 fxHalftone(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           constant FXUniforms &u [[buffer(0)]],
                           constant FXHalftoneParameters &params [[buffer(1)]]) {
    float spacing = max(params.size * u.resolution.y, 1.0f);
    float2 centered = (in.uv - 0.5f) * u.resolution;
    float angle = params.angle * (M_PI_F / 180.0f);
    float apart = M_PI_F / 6.0f;
    uint shape = uint(params.shape);
    // At least a pixel, so edges stay smooth however small the dots.
    float edge = max(1.0f / spacing, 0.5f * params.softness);

    float3 rgb;
    float alpha;
    float2 local;
    if (params.mode == 1) {
        // Each ink from its own screen's cell: K = 1 - max(R, G, B), and
        // each of C, M and Y is what its channel lacks beyond K.
        float angles[4] = { angle - apart, angle + apart, angle - 0.25f * M_PI_F, angle };
        float coverage[4];
        alpha = 0.0f;
        for (int i = 0; i < 4; i++) {
            float4 mean = fxScreenCell(input, centered, spacing, angles[i], u, local);
            float3 color = saturate(fxStraight(mean));
            float black = 1.0f - max(color.r, max(color.g, color.b));
            float3 cmy = black < 1.0f ? (1.0f - color - black) / (1.0f - black) : float3(0.0f);
            float amount = i == 3 ? black : cmy[i];
            coverage[i] = fxDotCoverage(amount, local, shape, edge);
            alpha += 0.25f * mean.a;
        }
        rgb = (1.0f - float3(coverage[0], coverage[1], coverage[2])) * (1.0f - coverage[3]);
    } else if (params.mode == 2) {
        alpha = 0.0f;
        for (int i = 0; i < 3; i++) {
            float4 mean = fxScreenCell(input, centered, spacing, angle + float(i - 1) * apart, u, local);
            rgb[i] = fxDotCoverage(saturate(fxStraight(mean)[i]), local, shape, edge);
            alpha += mean.a / 3.0f;
        }
    } else {
        float4 mean = fxScreenCell(input, centered, spacing, angle, u, local);
        rgb = float3(fxDotCoverage(saturate(fxLuma(fxStraight(mean))), local, shape, edge));
        alpha = mean.a;
    }
    // At Normal and full Mix, fxBlend returns wet exactly even with a dry of
    // 0, so the full-size dry read is skipped, as in Tile.
    float4 dry = u.blendMode != 0 || u.mix < 1.0f ? input.sample(fxSampler, in.uv) : 0.0f;
    return fxBlend(dry, fxPremultiply(rgb, alpha), u);
}
