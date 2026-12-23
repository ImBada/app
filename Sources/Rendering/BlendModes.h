#pragma once
#include <metal_stdlib>

// Blend modes the effects (fxBlend) and the Master layers (masterLayerCompositeFragment) share.
// Both FXBlendMode and MasterLayerBlendMode number them alike; the modes below 4 are each
// shader's own. `base` is what lies beneath (the effect's input, or the layers below) and `top`
// what is laid over it (the effect's output, or the layer). Both are straight colors in 0...1,
// as is the result.
inline float3 blendColor(int mode, float3 base, float3 top) {
    using namespace metal;
    switch (mode) {
        case 4: // Color Burn: white stays white, and black over anything darker is black
            return 1.0f - min((1.0f - base) / max(top, 1e-4f), 1.0f);
        case 5: { // Soft Light, as in the W3C compositing specification
            float3 lift = select(sqrt(base), ((16.0f * base - 12.0f) * base + 4.0f) * base, base <= 0.25f);
            return select(base + (2.0f * top - 1.0f) * (lift - base),
                          base - (1.0f - 2.0f * top) * base * (1.0f - base), top <= 0.5f);
        }
        case 6: // Hard Light
            return select(1.0f - 2.0f * (1.0f - base) * (1.0f - top), 2.0f * base * top, top <= 0.5f);
        case 7: // Difference
            return abs(base - top);
        case 8: // Exclusion
            return base + top - 2.0f * base * top;
        case 9: // Subtract
            return max(base - top, 0.0f);
        case 10: // Divide: black stays black, and anything brighter over black is white
            return min(base / max(top, 1e-4f), 1.0f);
        default:
            return top;
    }
}
