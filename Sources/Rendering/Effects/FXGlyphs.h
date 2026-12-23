#pragma once
#include "FXCommon.h"

// Characters as distance fields, from the sheet FXCountdownShapes.glyphs draws
// (FXCountdown.swift): five to a row in square cells, in cap heights, and below
// them a row of texels that starts with each one's advance.

// A cell's side, in cap heights (`cellHeights`).
constant constexpr float fxGlyphCell = 1.7f;

// The distance to character n centered on 0, y up, in cap heights, negative
// inside. Outside its cell it goes on from the cell's edge.
inline float fxGlyph(texture2d<float> sheet, int n, float2 p) {
    float2 q = clamp(p, -fxGlyphCell * 0.495f, fxGlyphCell * 0.495f);
    float2 cell = float2(q.x, -q.y) / fxGlyphCell + 0.5f;
    float side = float(sheet.get_width()) / 5.0f;
    float2 uv = (float2(n % 5, n / 5) + cell) * side / float2(sheet.get_width(), sheet.get_height());
    return sheet.sample(fxSampler, uv, level(0)).r + length(p - q);
}

inline float fxGlyphAdvance(texture2d<float> sheet, int n) {
    return sheet.read(uint2(n, sheet.get_height() - 1)).r;
}
