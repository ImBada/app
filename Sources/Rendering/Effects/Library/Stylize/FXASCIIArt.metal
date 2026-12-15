#include "../../FXCommon.h"

struct FXASCIIArtParameters {
    FX_SLOT float size;
    FX_SLOT float characters;
    FX_SLOT float color;
    FX_SLOT float background;
    FX_SLOT float invert;
};

// Cells run from the top left, one character of the atlas each: Cell size of
// the frame height tall, as wide as the font's full block. A cell's character
// carries its mean brightness by its ink, so every color draws at full
// brightness: Original takes the cell's hue at its brightest. Behind the
// characters, Background shows that much of the picture itself.
fragment float4 fxASCIIArt(FXVertex in [[stage_in]],
                           texture2d<float> input [[texture(0)]],
                           texture2d_array<float> glyphs [[texture(3)]],
                           constant FXUniforms &u [[buffer(0)]],
                           constant FXASCIIArtParameters &params [[buffer(1)]]) {
    float cellHeight = max(params.size * u.resolution.y, 1.0f);
    float2 cellPixels = float2(cellHeight * float(glyphs.get_width()) / float(glyphs.get_height()), cellHeight);
    float2 position = in.uv * u.resolution;
    float2 cell = floor(position / cellPixels);
    // The mean at the cell's center, the same for every pixel of the cell, so
    // moving pictures do not make it flicker. At the mip level of the cell's
    // width, linear filtering reaches its height too. A fixed level costs
    // less than anisotropic gradients (docs/effects-performance.md).
    float4 mean = input.sample(fxMipSampler, (cell + 0.5f) * cellPixels / u.resolution, level(log2(cellPixels.x)));
    float3 rgb = fxStraight(mean);
    float tone = saturate(fxLuma(rgb));
    if (params.invert > 0) tone = 1.0f - tone;
    uint slice = uint(params.characters) * FX_ASCII_TONES
               + min(uint(tone * float(FX_ASCII_TONES)), uint(FX_ASCII_TONES - 1));
    // A cell has the atlas's shape, so one level fits both axes.
    float ink = glyphs.sample(fxMipSampler, position / cellPixels - cell, slice,
                              level(log2(float(glyphs.get_height()) / cellHeight))).r;

    // Original fades to white in the darkest cells, whose hue is mostly
    // noise. Only Invert draws characters there.
    float brightest = max(rgb.r, max(rgb.g, rgb.b));
    float3 color = params.color == 1 ? float3(1.0f)
                 : params.color == 2 ? float3(0.2f, 1.0f, 0.4f)
                 : mix(float3(1.0f), rgb / max(brightest, 1e-3f), saturate(8.0f * brightest));
    // At Normal, full Mix and no background, fxBlend returns wet exactly even
    // with a dry of 0, so the full-size dry read is skipped. The branch is on
    // uniforms, so every pixel takes the same side.
    bool readsDry = u.blendMode != 0 || u.mix < 1.0f || params.background > 0;
    float4 dry = readsDry ? input.sample(fxSampler, in.uv) : 0.0f;
    // Between the characters: black, or Background's share of the picture
    // with its own alpha.
    float4 gap = mix(float4(0.0f, 0.0f, 0.0f, mean.a), dry, params.background);
    return fxBlend(dry, mix(gap, fxPremultiply(color, mean.a), ink), u);
}
