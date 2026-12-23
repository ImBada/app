#pragma once
#include "FXGlyphs.h"
#include "FXRandom.h"

// The face Clock and Time Left share: a time in one line of digits that light the
// picture around them. Digits and letters come from FXClockShapes.sheet.

// Lengths are in cap heights of the digits.
constant constexpr float clockColonAdvance = 0.46f;
constant constexpr float clockPointAdvance = 0.24f;
constant constexpr float clockMillisecondSize = 0.5f;
constant constexpr float clockLetterSize = 0.42f;
constant constexpr float clockLetterGap = 0.16f;
constant constexpr float clockMinusAdvance = 0.72f;
constant constexpr float clockLightSize = 0.12f;

// The digits after the seconds, cut off rather than rounded: 0 to 999 thousandths.
inline int clockThousandths(FXTime time) {
    return min(int(time.fraction * 1000), 999);
}

// Two round dots.
inline float clockColon(float2 p) {
    return length(float2(p.x, abs(p.y) - 0.24f)) - 0.115f;
}

// The time, set in one line.
struct FXClockLine {
    // Room for a minus sign before the digits, and whether it shows.
    bool sign_room = false;
    bool minus = false;
    // Two digits each, hours without a leading zero in 12-hour.
    int fields[3];
    int field_count;
    bool leading_zero;
    // The digits after the seconds, 0 to 3, and the number they show.
    int decimals;
    int fraction;
    // 10 for A, 11 for P (FXClockShapes.sheet), 0 for none.
    int letter;
};

struct FXClockShape {
    // The distance to the digits and letters, and to the colons.
    float digits = 1e3f;
    float colons = 1e3f;
    // Falls off with the distance to each shape and adds up, so the light has no seams between
    // them as the distance to the closest one does.
    float near = 0;

    void add(float distance, thread float &closest, float strength) {
        closest = min(closest, distance);
        float x = 1 / (max(distance, 0.0f) + clockLightSize);
        near += strength * x * x * x * x;
    }
    // Something like the distance to what is lit, for the light.
    float reach() const { return max(pow(max(near, 1e-8f), -0.25f) - clockLightSize, 0.0f); }
};

// `p` is from the line's center. `colon` is how lit the colons are.
inline FXClockShape clockShape(texture2d<float> sheet, FXClockLine line, float2 p, float colon) {
    float digit = fxGlyphAdvance(sheet, 0);
    float a = fxGlyphAdvance(sheet, line.letter) * clockLetterSize, m = fxGlyphAdvance(sheet, 12) * clockLetterSize;
    bool one_digit = !line.leading_zero && line.fields[0] < 10;
    float width = digit * float(2 * line.field_count - (one_digit ? 1 : 0)) + clockColonAdvance * float(line.field_count - 1);
    float small_digit = digit * clockMillisecondSize;
    if (line.decimals > 0) width += clockPointAdvance + float(line.decimals) * small_digit;
    if (line.sign_room) width += clockMinusAdvance;
    if (line.letter > 0) width += clockLetterGap + a + m;

    FXClockShape shape;
    float x = -0.5f * width;
    if (line.sign_room) {
        float2 q = abs(p - float2(x + 0.5f * clockMinusAdvance - 0.05f, 0)) - float2(0.25f, 0.095f);
        if (line.minus) shape.add(length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f), shape.digits, 1);
        x += clockMinusAdvance;
    }
    for (int i = 0; i < line.field_count; i++) {
        if (i > 0) {
            shape.add(clockColon(p - float2(x + 0.5f * clockColonAdvance, 0)), shape.colons, colon);
            x += clockColonAdvance;
        }
        if (i > 0 || !one_digit) {
            shape.add(fxGlyph(sheet, line.fields[i] / 10, p - float2(x + 0.5f * digit, 0)), shape.digits, 1);
            x += digit;
        }
        shape.add(fxGlyph(sheet, line.fields[i] % 10, p - float2(x + 0.5f * digit, 0)), shape.digits, 1);
        x += digit;
    }
    if (line.decimals > 0) {
        // Smaller, on the digits' baseline.
        float y = 0.5f * (clockMillisecondSize - 1);
        shape.add(length(p - float2(x + 0.5f * clockPointAdvance, -0.42f)) - 0.08f, shape.colons, 1);
        x += clockPointAdvance;
        for (int place = line.decimals == 3 ? 100 : line.decimals == 2 ? 10 : 1; place > 0; place /= 10) {
            float2 q = (p - float2(x + 0.5f * small_digit, y)) / clockMillisecondSize;
            shape.add(fxGlyph(sheet, line.fraction / place % 10, q) * clockMillisecondSize, shape.digits, 1);
            x += small_digit;
        }
    }
    if (line.letter > 0) {
        // On the digits' baseline.
        float y = 0.5f * (clockLetterSize - 1);
        x += clockLetterGap;
        shape.add(fxGlyph(sheet, line.letter, (p - float2(x + 0.5f * a, y)) / clockLetterSize) * clockLetterSize, shape.digits, 1);
        x += a;
        shape.add(fxGlyph(sheet, 12, (p - float2(x + 0.5f * m, y)) / clockLetterSize) * clockLetterSize, shape.digits, 1);
    }
    return shape;
}

// The line over the picture, centered on `center` with digits `size` tall, blended.
inline float4 clockDraw(FXVertex in, texture2d<float> input, texture2d<float> sheet, constant FXUniforms &u,
                        FXClockLine line, float colon, float2 center, float size, float3 color, float glow, float dim) {
    float4 dry = input.sample(fxSampler, in.uv, level(0));
    // The height of the largest 16:9 frame that fits this one, so the time stays in view in a
    // narrower frame.
    float unit = min(u.resolution.y, u.resolution.x * 9.0f / 16.0f) * size;
    float2 p = (in.uv - center) * float2(1, -1) * u.resolution / unit;
    float pixel = 1 / unit;
    FXClockShape shape = clockShape(sheet, line, p, colon);
    float cover = max(smoothstep(pixel, -pixel, shape.digits), smoothstep(pixel, -pixel, shape.colons) * colon);

    // The digits are a lamp: they light the picture, and the haze in front of it. A bright
    // picture gets a shadow instead, or white digits would be lost in it.
    float x = shape.reach();
    float near = 1 / (1 + 90 * x * x), wide = 1 / (1 + pow(3.2f * x, 1.8f));
    float3 c = dry.rgb * (1 - dim);
    float bright = smoothstep(0.25f, 0.85f, fxLuma(c));
    c *= 1 - glow * mix(0.35f, 0.75f, bright) * wide;
    float light = glow * (1 - bright);
    c += c * color * wide * light * 1.4f + color * (0.42f * near + 0.16f * wide) * light;
    // Hides the steps of a wide glow on a dark picture.
    uint at = uint(in.position.x) + (uint(in.position.y) << 16);
    c += (fxRandom(fxHash(at)) - 0.5f) / 255.0f * wide * glow;
    c = saturate(mix(c, color, cover));
    // Its own light covers what is behind it where the picture has gaps.
    return fxBlend(dry, float4(c, max(max(dry.a, cover), max3(c.r, c.g, c.b))), u);
}
