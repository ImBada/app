#include "../../FXLamp.h"

struct FXTitleParameters {
    // Drawn from its texture, both of them.
    FX_SLOT float text;
    FX_SLOT float font;
    FX_SLOT float2 center;
    FX_SLOT float size;
    FX_SLOT float4 color;
    FX_SLOT float outline;
    FX_SLOT float4 outlineColor;
    FX_SLOT float glow;
    FX_SLOT float dim;
};

constant constexpr float titleLightDivisor = 4;
// The widest outline, in cap heights. Within the field's margin (FXTitleShapes.margin).
constant constexpr float titleOutlineWidth = 0.25f;

// The text (FXTitleShapes.sheet), in cap heights. Distances are negative inside the letters.
struct FXTitleSheet {
    texture2d<float> texture;
    float texels;
    float2 center;
    // The field's size in texels.
    float2 size;

    FXTitleSheet(texture2d<float> texture) : texture(texture) {
        uint row = texture.get_height() - 1;
        texels = texture.read(uint2(0, row)).r;
        center = float2(texture.read(uint2(1, row)).r, texture.read(uint2(2, row)).r);
        size = float2(texture.get_width(), texture.read(uint2(3, row)).r);
    }

    // To the letters' edge, and softened, for their light. Outside the field they go on from its edge.
    float2 distances(float2 p) const {
        float2 at = (p - center) * float2(1, -1) * texels + 0.5f * size;
        float2 q = clamp(at, 0.5f, size - 0.5f);
        float2 small = clamp(q / titleLightDivisor, 0.5f, ceil(size / titleLightDivisor) - 0.5f);
        float2 whole = float2(texture.get_width(), texture.get_height());
        return float2(texture.sample(fxSampler, q / whole, level(0)).r,
                      texture.sample(fxSampler, (small + float2(0, size.y)) / whole, level(0)).r) + length(at - q) / texels;
    }
};

fragment float4 fxTitle(FXVertex in [[stage_in]],
                        texture2d<float> input [[texture(0)]],
                        texture2d<float> text [[texture(6)]],
                        constant FXUniforms &u [[buffer(0)]],
                        constant FXTitleParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv, level(0));
    // As in Clock: the height of the largest 16:9 frame that fits this one.
    float unit = min(u.resolution.y, u.resolution.x * 9.0f / 16.0f) * params.size;
    float2 p = (in.uv - params.center) * float2(1, -1) * u.resolution / unit;
    float pixel = 1 / unit;

    // Negative inside the letters. The outline goes on outward from their edge.
    float2 d = FXTitleSheet(text).distances(p);
    float width = params.outline * titleOutlineWidth;
    float letters = smoothstep(pixel, -pixel, d.x), cover = smoothstep(pixel, -pixel, d.x - width);
    float4 color = params.color, outline = params.outlineColor;
    // Each in its own place, so the picture shows through clear letters and not the outline.
    float4 face = float4(color.rgb, 1) * color.a * letters + float4(outline.rgb, 1) * outline.a * (cover - letters);
    // The letters light the picture, and as far as they are clear the outline does, inward too.
    float rest = (1 - color.a) * outline.a * saturate(width / pixel), power = color.a + rest;
    float3 light = (color.rgb * color.a + outline.rgb * rest) / max(power, 1e-4f);
    // It starts outside the outline, as far as that shows.
    float x = max(max(d.y - width * outline.a, -d.y * (1 - color.a)), 0.0f);
    return fxLamp(in, dry, u, face, x, light, params.glow * power, params.dim);
}
