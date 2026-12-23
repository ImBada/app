#pragma once
#include "FXCommon.h"
#include "FXRandom.h"

// Shapes over the picture, as a lamp: they light the picture, and the haze in front
// of it. A bright picture gets a shadow instead, or white shapes would be lost in it. Clock, Time
// Left and Title share it.
//
// `face` is what the shapes show in this pixel, premultiplied, and `x` something like the distance
// to them, in cap heights. They shine in `color`. Blended.
inline float4 fxLamp(FXVertex in, float4 dry, constant FXUniforms &u, float4 face, float x, float3 color,
                     float glow, float dim) {
    float near = 1 / (1 + 90 * x * x), wide = 1 / (1 + pow(3.2f * x, 1.8f));
    float3 c = dry.rgb * (1 - dim);
    float bright = smoothstep(0.25f, 0.85f, fxLuma(c));
    c *= 1 - glow * mix(0.35f, 0.75f, bright) * wide;
    float light = glow * (1 - bright);
    c += c * color * wide * light * 1.4f + color * (0.42f * near + 0.16f * wide) * light;
    // Hides the steps of a wide glow on a dark picture.
    uint at = uint(in.position.x) + (uint(in.position.y) << 16);
    c += (fxRandom(fxHash(at)) - 0.5f) / 255.0f * wide * glow;
    c = saturate(c * (1 - face.a) + face.rgb);
    // Its own light covers what is behind it where the picture has gaps.
    return fxBlend(dry, float4(c, max(face.a + dry.a * (1 - face.a), max3(c.r, c.g, c.b))), u);
}
