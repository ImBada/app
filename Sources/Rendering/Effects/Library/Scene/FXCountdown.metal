#include "../../FXRandom.h"

struct FXCountdownParameters {
    FX_SLOT float length;
    FX_SLOT float bigFrom;
    FX_SLOT float text;
    FX_SLOT float4 color;
    FX_SLOT float celebration;
    FX_SLOT float dim;
};

// The count is small and centered until bigFrom. From there each second is one
// big number, a lamp in the shape of a digit that lights the picture behind it,
// with an entrance of its own. After the last one the text comes in all at
// once, with fireworks and confetti.
//
// Everything is a function of the time since the effect appeared, so each frame
// draws itself without the ones before. What is soft, the trail a move leaves
// and the haze the lamp lights, comes from a pass at half size. What is sharp is
// drawn in the final pass.

// Digits and text as distance fields (FXCountdownShapes in FXCountdown.swift).
using FXCountdownShapes = texture2d<float>;

struct FXCountdownFrame {
    // From the center, up, in heights of the largest 16:9 frame that fits this one,
    // so everything stays in view in a narrower frame.
    float2 p;
    // The frame's own half size, and a pixel, in the same unit.
    float2 half_size;
    float pixel;
    // Seconds since the effect appeared, and until the text.
    float time;
    float left;
    // The count's number when big numbers begin.
    float big_from;
    // How far around a spark or a flake to mark, 0 when drawing them.
    float margin;
};

static FXCountdownFrame countdownFrame(float2 uv, float pixels, constant FXUniforms &u,
                                       constant FXCountdownParameters &params) {
    FXCountdownFrame f;
    float unit = min(u.resolution.y, u.resolution.x * 9.0f / 16.0f);
    f.half_size = 0.5f * u.resolution / unit;
    f.p = (uv - 0.5f) * float2(2, -2) * f.half_size;
    f.pixel = pixels / unit;
    f.time = float(u.time.seconds) + u.time.fraction;
    // Whole seconds first, so each second starts exactly on time.
    f.left = (rint(params.length) - float(u.time.seconds)) - u.time.fraction;
    f.big_from = rint(params.bigFrom);
    f.margin = 0;
    return f;
}

// Two values from one hash, in 1/65536 steps.
static float2 countdownSplit2(uint hash) {
    return float2(uint2(hash >> 16, hash & 0xFFFFu)) * (1.0f / 65536.0f);
}

// MARK: Shapes

// The distance to a digit, in cap heights. Outside its cell it goes on from the
// cell's edge.
constant constexpr float countdownCell = 1.7f;

static float countdownDigit(FXCountdownShapes shapes, int n, float2 p) {
    float2 q = clamp(p, -countdownCell * 0.495f, countdownCell * 0.495f);
    float2 cell = float2(q.x, -q.y) / countdownCell + 0.5f;
    float side = float(shapes.get_width()) / 5.0f;
    float2 uv = (float2(n % 5, n / 5) + cell) * side / float2(shapes.get_width(), shapes.get_height());
    return shapes.sample(fxSampler, uv, level(0)).r + length(p - q);
}

static float countdownNumber(FXCountdownShapes shapes, int n, float2 p) {
    if (n < 10) return countdownDigit(shapes, max(n, 0), p);
    uint row = shapes.get_width() / 5 * 2;
    int tens = min(n / 10, 9), ones = n % 10;
    float a = shapes.read(uint2(tens, row)).r, b = shapes.read(uint2(ones, row)).r;
    return min(countdownDigit(shapes, tens, p + float2(b * 0.5f, 0)),
               countdownDigit(shapes, ones, p - float2(a * 0.5f, 0)));
}

// The distance to the text, in the frame's unit.
static float countdownText(FXCountdownShapes text, float2 p) {
    constexpr float2 edge = float2(16.0f / 9.0f, 1.0f) * 0.499f;
    float2 q = clamp(p, -edge, edge);
    return text.sample(fxSampler, float2(q.x * 9.0f / 16.0f, -q.y) + 0.5f, level(0)).r + length(p - q);
}

static float countdownCoverage(float distance, float pixel) {
    return smoothstep(pixel, -pixel, distance);
}

// MARK: The big numbers

constant constexpr float countdownSize = 0.84f;

// The distance to big number n, `e` seconds after it came. An earlier e gives
// the trail of whatever move it makes.
static float countdownBig(FXCountdownShapes shapes, int n, float e, float2 p) {
    if (e < 0) return 9;
    constexpr float S = countdownSize;
    float s = S * (1 + 0.03f * e);
    // It draws in before the next one comes.
    if (n != 1) {
        float x = saturate((e - 0.86f) / 0.14f);
        s *= 1 - 0.22f * x * x;
    }
    float k = 1;
    switch (n) {
    case 9: {  // spins up from nothing
        float a = -7 * exp(-e * 7.5f), c = cos(a), sn = sin(a);
        p = float2(c * p.x - sn * p.y, sn * p.x + c * p.y);
        s *= 1 - 0.92f * exp(-e * 9);
        break;
    }
    case 8: {  // halves shoot in from both sides
        float2 w = float2(1.05f * exp(-e * 10), 0);
        return min(max(countdownNumber(shapes, 8, (p + w) / s) * s, -p.y - 0.012f),
                   max(countdownNumber(shapes, 8, (p - w) / s) * s, p.y - 0.012f));
    }
    case 7: {  // drops, and takes the weight once
        float falling = saturate(1 - e / 0.14f);
        float squash = e < 0.14f ? 0 : 0.22f * exp(-(e - 0.14f) * 13);
        float floor_y = -S * 0.5f;
        p.y -= 0.62f * (1 - (1 - falling) * (1 - falling));
        p.y = (p.y - floor_y) / (1 - 0.45f * squash) + floor_y;
        p.x /= 1 + 0.40f * squash;
        break;
    }
    case 6: {  // a wall of them folds into one
        float across = e < 0.13f ? 5 : e < 0.27f ? 3 : 1;
        float te = e < 0.13f ? e : e < 0.27f ? e - 0.13f : e - 0.27f;
        if (across > 1) {
            p = p * across - floor(p * across + 0.5f);
            s = S * (1 + 0.25f * exp(-te * 20));
            return countdownNumber(shapes, n, p / s) * s / across;
        }
        s *= 1 + 0.5f * exp(-te * 12);
        break;
    }
    case 5: {  // torn into strips
        float burst = exp(-e * 4.5f) * 1.5f + (e > 0.5f ? exp(-(e - 0.5f) * 14) * 0.35f : 0);
        uint strip = fxHash(as_type<uint>(int(floor(p.y * 11))), uint(e * 22), 5);
        p.x += (fxRandom(strip) - 0.5f) * burst;
        break;
    }
    case 4: {  // turns around in space
        float a = 9.4248f * exp(-e * 5), c = cos(a), z = 0.75f * sin(a);
        float depth = c - p.x * z;
        if (abs(depth) < 0.04f) depth = depth < 0 ? -0.04f : 0.04f;
        float x = p.x / depth, w = 1 + x * z;
        if (w <= 0.05f) return 0.12f + abs(p.x);
        p = float2(x, p.y * w);
        k = max(abs(c), 0.12f);
        break;
    }
    case 3: {  // spread wide, drawing itself together
        float w = exp(-e * 7);
        s *= 1 + 0.35f * w;
        p *= float2(1 - 0.50f * w, 1 + 0.45f * w);
        break;
    }
    case 2: {  // two of them cross into one
        float apart = exp(-e * 5);
        p.x += 0.09f * apart * sin(p.y * 13 + e * 20);
        float2 w = float2(0.80f * apart, 0);
        return min(countdownNumber(shapes, n, (p - w) / s), countdownNumber(shapes, n, (p + w) / s)) * s;
    }
    case 1: {  // shakes harder and harder, then swallows the frame
        float x = saturate((e - 0.55f) / 0.45f);
        s *= 1 + 2.2f * exp(-e * 11) + 16 * x * x * x * x;
        p += (countdownSplit2(fxHash(uint(e * 60))) - 0.5f) * 0.07f * x;
        p.x += 0.09f * x * s;
        break;
    }
    default:  // 10 and above slam down from huge
        s *= 1 + 3.2f * exp(-e * 9);
    }
    return countdownNumber(shapes, n, p / s) * s * k;
}

// The text's size `e` seconds in: from close to the lens, then a push so slow
// that it is only felt.
static float countdownZoom(float e) {
    return 1 + 1.5f * exp(-e * 6.5f) + 0.05f * (1 - exp(-e * 0.16f));
}

// How the frame takes the hit of a new number: it shakes, and the lens gives.
struct FXCountdownHit {
    float strength;
    // Behind the lens, where the light is, and there with the shake, where the shape is.
    float2 lens;
    float2 shape;
    float2 shake;
};

static FXCountdownHit countdownHit(float2 p, int n, float e) {
    FXCountdownHit h;
    h.strength = exp(-e * 11);
    h.shake = 0.040f * exp(-e * 7.5f) * float2(sin(e * 71 + float(n) * 2), cos(e * 59 + float(n)))
        * (n <= 3 ? 1.4f : 1);
    h.lens = p * (1 - 0.16f * h.strength * dot(p, p));
    h.shape = h.lens - h.shake;
    return h;
}

static FXCountdownHit countdownTextHit(float2 p, float e) {
    FXCountdownHit h;
    h.strength = exp(-e * 6);
    h.shake = 0.012f * exp(-e * 9) * float2(sin(e * 67), cos(e * 53));
    h.lens = p * (1 - 0.13f * h.strength * dot(p, p));
    h.shape = h.lens - h.shake;
    return h;
}

// MARK: Light

// The picture, pushed toward the lens on a hit and blurred the way a zoom blurs.
static float3 countdownPicture(texture2d<float> input, float2 p, float hit, float jitter, FXCountdownFrame f) {
    float2 scale = float2(0.5f, -0.5f) / f.half_size;
    if (hit < 0.03f) return input.sample(fxMirrorSampler, p * scale + 0.5f, level(0)).rgb;
    float3 sum = 0;
    for (int i = 0; i < 7; i++) {
        sum += input.sample(fxMirrorSampler, p * scale / (1 + 0.26f * hit * (float(i) + jitter) / 7) + 0.5f, level(0)).rgb;
    }
    return sum / 7;
}

// What a lamp in the shape of the number does to the room, at `d` from it.
static float3 countdownLamp(float3 picture, float d, float fog, float power, float dark, float3 accent) {
    float x = max(d, 0.0f);
    float near = 1 / (1 + 676 * x * x), wide = 1 / (1 + pow(x * 6.5f, 1.7f));
    float smoke = 0.35f + 1.25f * pow(fog, 1.6f);
    float3 c = picture * (dark + accent * wide * power * 2.6f);      // it lights the picture itself
    c += accent * wide * power * 0.40f * smoke;                      // and the haze in front of it
    c += accent * accent * near * power * 1.5f + accent * near * 0.55f;  // film burns red round a hot edge
    return c;
}

static float3 countdownTrail(float trail, float inside, float3 accent) {
    return (accent * 2.3f + 0.35f) * pow(saturate(trail) * (1 - inside), 1.25f);
}

static float3 countdownDevelop(float3 c) {
    c = 1 - exp(-c * 1.55f);
    return mix(c, c * c * (3 - 2 * c), 0.35f);
}

// Darker toward the corners, as much in a frame of any shape as in a 16:9 one,
// with film grain that changes 24 times a second.
static float3 countdownFinish(float3 c, FXCountdownFrame f, float grain) {
    float2 q = f.p / f.half_size * float2(8.0f / 9.0f, 0.5f);
    c *= 1 - 0.30f * dot(q, q);
    float light = dot(c, float3(0.3f, 0.6f, 0.1f));
    return c + (grain - 0.5f) * 0.075f * (1 - light) * (0.35f + light);
}

// Hot metal: 0 is the set color, 1 white, by way of amber.
static float3 countdownHeat(float k, float3 accent) {
    k = saturate(k);
    float3 amber = mix(accent, float3(1.0f, 0.80f, 0.36f), 0.75f);
    return k < 0.5f ? mix(accent, amber, k * 2) : mix(amber, float3(1), k * 2 - 1);
}

// MARK: Sparks and paper

// They cover little of the frame but take most of the work, so the soft pass
// marks where they are (`marks`: 1 within f.margin of one), and the final pass
// draws them only there.

// Sparks thrown from a point: rays that slow down, droop, burn from white
// through amber, and crackle out. The flash in their middle shows everywhere,
// the rays only when `near`.
template <bool marks>
static float3 countdownBurst(float2 p, float T, uint seed, float size, float life, float3 tint, bool near, FXTime time,
                             FXCountdownFrame f) {
    if (T < 0 || T > life) return 0;
    float r = size * (1 - exp(-T * 3.4f)), w = max(0.0013f, 0.85f * f.pixel);
    p.y += 0.17f * T * T;
    float len = length(p);
    float3 c = marks ? 0 : tint * 0.9f * exp(-T * 9) / (1 + 81 * len * len);
    if (!near) return c;
    float fading = 1 - smoothstep(life * 0.45f, life, T), stretch = 0.07f + 0.60f * exp(-T * 2.7f);
    // The shortest ray reaches sqrt(0.18) of the way.
    if (len > r * 1.05f + 0.01f || len < 0.42f * r * (1 - stretch) - 0.004f - f.margin) return c;
    // Close to the middle the rays are too dense to mark one by one.
    if (marks && len < 0.1f) return 1;
    float turn = atan2(p.y, p.x) / (2 * M_PI_F);
    for (uint ring = 0; ring < 3; ring++) {
        uint key = fxHash(seed * 4 + ring);
        float rays = 34 + 13 * float(ring), a = fract(turn + fxRandom(key)) * rays, ray = floor(a);
        uint hash = fxHash(key + uint(ray));
        float2 h = countdownSplit2(hash);
        float reach = r * sqrt(0.18f + 0.82f * h.x), tail = reach * stretch + 0.004f;
        float along = saturate((len + f.margin - reach + tail) / tail);
        float on = along * along * smoothstep(reach + w, reach - w, len - f.margin);
        // Few pixels are on a ray, so the rest stop here.
        float across = len * (a - ray - 0.5f - (h.y - 0.5f) * 0.55f) * 2 * M_PI_F / rays;
        float thickness = w * (0.55f + 0.75f * along);
        if (on <= 0 || abs(across) > 2.4f * thickness + f.margin) continue;
        if (T >= life * 0.55f && fxRandom(fxHash(hash, fxTick(time, 22), 4)) < 0.45f) continue;
        if (marks) return 1;
        float3 hot = mix(tint, float3(1.0f, 0.96f, 0.88f), saturate(1.1f * exp(-T * 3.6f) + 0.30f * along * along));
        float off = across / thickness;
        c += hot * on * exp(-off * off) * (0.55f + 0.9f * h.y) * fading * 2.4f;
    }
    return c;
}

static float3 countdownPaper(float h, float3 accent) {
    return h < 0.42f ? float3(1.0f, 0.74f, 0.27f) : h < 0.64f ? float3(0.93f, 0.92f, 0.90f)
         : h < 0.93f ? accent : float3(0.24f, 0.46f, 0.70f);
}

static float4 countdownOver(float4 top, float4 under) {
    return top + under * (1 - top.a);
}

// One layer of paper, a flake to a cell of a grid whose origin and scale move.
struct FXCountdownFlakes {
    float2 origin;
    float spread;
    float cell;
    float size;
    // How far out of focus.
    float soft;
    uint seed;
};

static uint countdownFlakeHash(int2 id, uint seed) {
    // A cell of its own for each flake in view: ids stay within 65536 of each other.
    return fxHash(as_type<uint>(id.x) + (as_type<uint>(id.y) << 16) + seed * 0x9E3779B9u);
}

template <bool marks>
static float4 countdownFlake(FXCountdownFlakes layer, int2 id, uint hash, float3 accent, float light,
                             FXCountdownFrame frame) {
    // Size and spin, turn, and place and color.
    float h = float(hash & 1023u) / 1024, g = float(hash >> 10 & 2047u) / 2048, k = float(hash >> 21) / 2048;
    float time = frame.time;
    float2 f = frame.p - layer.origin - (float2(id) + 0.5f) * layer.cell * layer.spread
        - (float2(g, k) - 0.5f) * layer.cell * layer.spread * 0.42f;
    float size = layer.size * (0.75f + 0.5f * k) * min(1.0f, layer.spread * 1.6f);
    // Most of a cell is empty, so most pixels stop here.
    float edge = max(layer.soft, frame.pixel) + frame.margin, reach = size * 1.2f + edge, sway = layer.cell * 0.10f;
    if (abs(f.y) > reach || abs(f.x) > reach + sway) return 0;
    f.x += sway * sin(time * (1.5f + 2 * g) + k * 20);
    float a = 2 * M_PI_F * g + time * (1.2f - 2.4f * k), turn = time * (5 + 7 * h) + g * 30, facing = cos(turn);
    float c = cos(a), s = sin(a);
    f = float2(c * f.x + s * f.y, c * f.y - s * f.x);
    float2 q = abs(f) - float2(size, size * 0.62f * max(abs(facing), 0.08f));
    float d = length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f);
    if (marks) return d < edge ? 1 : 0;
    float alpha = smoothstep(edge, -edge, d) * (layer.soft > 0.004f ? 0.8f : 1);
    float glint = abs(sin(turn + 0.6f));
    glint = pow(glint, 26);
    float3 color = countdownPaper(k, accent) * (facing > 0 ? 1 : 0.62f) * (0.30f + 0.55f * abs(facing) + light * 0.55f)
        + float3(1.0f, 0.95f, 0.85f) * glint * 1.1f;
    return float4(min(color, 1.2f) * alpha, alpha);
}

// Shot from a corner: the grid opens out from it, inside a cone.
template <bool marks>
static float4 countdownCannon(FXCountdownFlakes layer, float2 aim, float3 accent, float light, FXCountdownFrame f) {
    int2 id = int2(floor((f.p - layer.origin) / layer.spread / layer.cell));
    float2 middle = (float2(id) + 0.5f) * layer.cell;
    float len = length(middle);
    if (len > 1.70f || dot(middle, aim) < 0.80f * len) return 0;
    uint hash = countdownFlakeHash(id, layer.seed);
    float h = float(hash & 1023u) / 1024, g = float(hash >> 10 & 2047u) / 2048, k = float(hash >> 21) / 2048;
    if (h < 0.25f || len > 0.35f + 1.35f * g || dot(middle, aim) < (0.80f + 0.10f * k) * len) return 0;
    return countdownFlake<marks>(layer, id, hash, accent, light, f);
}

// Falling: the grid moves down from above the frame.
template <bool marks>
static float4 countdownRain(FXCountdownFlakes layer, float3 accent, float light, FXCountdownFrame f) {
    int2 id = int2(floor((f.p - layer.origin) / layer.cell));
    if ((float(id.y) + 0.5f) * layer.cell < f.half_size.y + 0.06f) return 0;
    uint hash = countdownFlakeHash(id, layer.seed);
    if (!(hash & 512u)) return 0;
    return countdownFlake<marks>(layer, id, hash, accent, light, f);
}

// Paper streamers, curling as they come down. Each has two random values.
constant float2 countdownStreamerRandom[8] = {
    { 0.17f, 0.62f }, { 0.81f, 0.24f }, { 0.44f, 0.90f }, { 0.93f, 0.51f },
    { 0.28f, 0.08f }, { 0.66f, 0.77f }, { 0.05f, 0.36f }, { 0.57f, 0.69f }
};

template <bool marks>
static float4 countdownStreamers(float T, float3 accent, float light, FXCountdownFrame f) {
    float4 c = 0;
    // Until the slowest one, the last to start, has fallen out of the frame.
    if (T < 0 || T > (2 * f.half_size.y + 0.76f) / 0.26f + 0.9f) return c;
    float wide = f.half_size.x * 9 / 8;
    for (uint i = 0; i < 8; i++) {
        float h = countdownStreamerRandom[i].x, g = countdownStreamerRandom[i].y, order = float(i);
        float middle = (-0.86f + 1.72f * (order + 0.5f) / 8) * wide + 0.10f * (g - 0.5f);
        if (abs(f.p.x - middle) > 0.08f + f.margin) continue;
        float speed = 0.26f + 0.22f * h, len = 0.34f + 0.30f * g;
        float y = f.p.y - (f.half_size.y + 0.12f - speed * max(T - g * 0.9f, 0.0f));
        if (y < -f.margin || y > len) continue;
        float curl = y * (30 + 16 * h) + f.time * 2.2f + order * 4;
        float x = middle + 0.05f * sin(y * 6 + f.time * 1.3f + order) + 0.021f * sin(curl);
        if (marks) {
            if (abs(f.p.x - x) < 0.0084f + f.pixel + f.margin) return 1;
            continue;
        }
        float width = 0.0068f * abs(cos(curl * 0.5f + 0.4f)) + 0.0016f;
        float alpha = smoothstep(f.pixel, -f.pixel, abs(f.p.x - x) - width) * smoothstep(0.0f, 0.03f, len - y);
        float3 color = countdownPaper(fract(h * 7), accent) * (0.42f + 0.45f * abs(cos(curl)) + light * 0.4f);
        c = countdownOver(float4(color * alpha, alpha), c);
    }
    return c;
}

// The sparks a big number strikes off as it lands, for 6 once the wall has folded.
template <bool marks>
static float3 countdownStruck(FXCountdownHit hit, int n, float e, bool near, float3 accent, FXTime time,
                              FXCountdownFrame f) {
    bool last = n <= 3;
    float3 tint = mix(accent, float3(1.0f, 0.62f, 0.22f), 0.55f);
    if (n == 6) {
        return countdownBurst<marks>(hit.shape, (e - 0.27f) * 1.25f, 6, 1.05f, 0.9f, tint, near, time, f) * 0.8f;
    }
    return countdownBurst<marks>(hit.shape, e * 1.25f, uint(n), last ? 1.25f : 0.98f, last ? 1.15f : 0.85f, tint, near,
                                 time, f) * (last ? 1.1f : 0.75f);
}

// Three fireworks with the text, then a steady run that thins out. `flash` is
// how much they light the stage.
template <bool marks>
static float3 countdownFireworks(float2 p, float T, bool near, thread float &flash, float3 accent, FXTime time,
                                 FXCountdownFrame f) {
    float3 sky = 0, gold = float3(1.0f, 0.66f, 0.24f);
    for (uint i = 0; i < 3; i++) {
        float2 at = float2((float(i) - 1) * 0.60f, i == 1 ? 0.22f : 0.10f);
        sky += countdownBurst<marks>(p - at, T - 0.05f * float(i), 100 + i, i == 1 ? 1.05f : 0.80f, 2.0f,
                                     i == 1 ? gold : mix(accent, gold, 0.35f), near, time, f);
    }
    int newest = int(floor((T - 0.7f) / 0.46f));
    for (int m = newest; m > newest - 4 && m >= 0; m--) {
        if (m > 21 || (m > 9 && (m & 1) == 0)) continue;
        uint hash = fxHash(uint(m), 9, 0);
        float2 where = countdownSplit2(hash), look = countdownSplit2(fxHash(hash));
        float age = T - 0.7f - float(m) * 0.46f;
        float3 tint = look.x < 0.45f ? gold : look.x < 0.70f ? accent
                    : look.x < 0.86f ? float3(0.95f, 0.90f, 0.82f) : float3(0.30f, 0.55f, 1.0f);
        sky += countdownBurst<marks>(p - float2((where.x - 0.5f) * 1.45f, 0.04f + 0.34f * where.y), age, 200 + uint(m),
                                     0.40f + 0.34f * look.y, 1.75f, tint, near, time, f);
        flash += exp(-age * 7) * 0.12f;
    }
    return sky;
}

// The paper behind the text: cannons from both corners, whose flakes have fallen
// out of the frame after ten seconds, then flakes and streamers falling through
// the light.
template <bool marks>
static float4 countdownPaperBehind(float T, float3 accent, float light, FXCountdownFrame f) {
    float4 c = 0;
    if (T > 0 && T < 10) {
        float open = (1 - exp(-T * 3.6f)) * (1 + 0.05f * T), drop = 0.10f * pow(T, 1.65f);
        for (uint i = 0; i < 2; i++) {
            float side = i == 0 ? -1 : 1;
            float2 origin = float2(side * (f.half_size.x + 0.04f), -f.half_size.y - 0.06f - drop);
            float2 aim = normalize(float2(-side * 0.72f, 1));
            c = countdownOver(countdownCannon<marks>({ origin, open * 1.25f, 0.062f, 0.0105f, 0, 11 + i }, aim, accent,
                                                     light, f), c);
            c = countdownOver(countdownCannon<marks>({ origin, open * 1.55f, 0.090f, 0.0145f, 0, 13 + i }, aim, accent,
                                                     light, f), c);
        }
    }
    float R = T - 0.55f;
    if (R > 0) {
        float2 sway = float2(0.03f * sin(f.time * 0.7f), 0);
        c = countdownOver(c, countdownRain<marks>({ float2(0, -0.15f * R) + sway, 1, 0.075f, 0.0070f, 0, 21 }, accent,
                                                  light, f));
        c = countdownOver(countdownRain<marks>({ float2(0, -0.23f * R) - sway, 1, 0.115f, 0.0115f, 0, 22 }, accent,
                                               light, f), c);
    }
    return countdownOver(countdownStreamers<marks>(T - 0.35f, accent, light, f), c);
}

// A little paper in front of the text, near the lens.
template <bool marks>
static float4 countdownPaperInFront(float T, float3 accent, float light, FXCountdownFrame f) {
    float R = T - 0.55f;
    if (R <= 0) return 0;
    float4 c = countdownRain<marks>({ float2(0.05f * sin(f.time * 0.5f), -0.36f * R), 1, 0.21f, 0.021f, 0.0045f, 23 },
                                    accent, light, f);
    float4 closest = countdownRain<marks>({ float2(-0.04f * sin(f.time * 0.4f), -0.55f * R), 1, 0.52f, 0.050f, 0.020f,
                                            24 }, accent, light, f);
    return countdownOver(closest * 0.85f, c);
}

// MARK: The soft pass

static float countdownNoise(float2 p) {
    float2 cell = floor(p), f = p - cell;
    f = f * f * (3 - 2 * f);
    // Cells stay under a few thousand each way, so each corner has its own number.
    uint at = as_type<uint>(int(cell.x)) + (as_type<uint>(int(cell.y)) << 16);
    return mix(mix(fxRandom(fxHash(at)), fxRandom(fxHash(at + 1)), f.x),
               mix(fxRandom(fxHash(at + 65536)), fxRandom(fxHash(at + 65537)), f.x), f.y);
}

static float countdownFog(float2 p) {
    float sum = 0, weight = 0.5f;
    for (int octave = 0; octave < 4; octave++) {
        sum += weight * countdownNoise(p);
        p = float2(1.6f * p.x - 1.2f * p.y, 1.2f * p.x + 1.6f * p.y) + 3.1f;
        weight *= 0.5f;
    }
    return sum;
}

// Red: one long exposure of the move, brightest where it was last. Green: the
// number before, going past the lens out of focus, and once the text is in, 1
// near paper. Blue: the haze. Alpha: 1 near sparks. The taps of
// the exposure start at another depth in each pixel, and in each frame.
fragment float4 fxCountdownSoft(FXVertex in [[stage_in]],
                                FXCountdownShapes shapes [[texture(3)]],
                                FXCountdownShapes text [[texture(6)]],
                                constant FXUniforms &u [[buffer(0)]],
                                constant FXCountdownParameters &params [[buffer(1)]]) {
    FXCountdownFrame f = countdownFrame(in.uv, 2, u, params);
    if (f.left > f.big_from) return 0;
    // Interleaved gradient noise (Jimenez, "Next Generation Post Processing in Call of
    // Duty", 2014): neighbors differ evenly, so enlarging the pass smooths it out.
    float2 pixel = in.position.xy + 5.588238f * float(fxTick(u.time, 60) & 63);
    float jitter = fract(52.9829189f * fract(dot(pixel, float2(0.06711056f, 0.00583715f))));
    float trail = 0, passing = 0;
    float2 light;
    // Marks what the final pass draws, within about a pixel of this pass.
    float sparks = 0;
    FXCountdownFrame marked = f;
    marked.pixel = 0.5f * f.pixel;
    marked.margin = marked.pixel;
    if (f.left > 0) {
        int n = int(ceil(f.left));
        float e = float(n) - f.left;
        FXCountdownHit hit = countdownHit(f.p, n, e);
        light = hit.lens;
        // Nothing of it shows on the number itself.
        if ((e < 0.62f || n == 1 || e > 0.84f) && countdownBig(shapes, n, e, hit.shape) > -2 * f.pixel) {
            constexpr int taps = 18;
            float sum = 0;
            for (int i = 0; i < taps; i++) {
                float back = (float(i) + jitter) / float(taps), weight = exp(-back * 3.1f);
                trail += weight * countdownCoverage(countdownBig(shapes, n, e - back * 0.17f, hit.shape), f.pixel);
                sum += weight;
            }
            trail /= sum;
        }
        // The count's first number has none before it.
        if (n + 1 <= int(min(f.big_from, rint(params.length))) && e < 0.42f) {
            float gone = e / 0.42f, s = countdownSize * (1 + 7 * e + 9 * e * e), blur = 0.012f + 0.42f * e;
            passing = smoothstep(blur, -blur, countdownNumber(shapes, n + 1, hit.shape / s) * s)
                * (1 - gone) * (1 - gone);
        }
        sparks = countdownStruck<true>(hit, n, e, true, 0, u.time, marked).r;
    } else {
        float e = -f.left;
        FXCountdownHit hit = countdownTextHit(f.p, e);
        light = hit.lens;
        if (params.celebration > 0) {
            float flash = 0;
            sparks = countdownFireworks<true>(hit.lens, e, true, flash, 0, u.time, marked).r;
            passing = countdownPaperBehind<true>(e, 0, 0, marked).a + countdownPaperInFront<true>(e, 0, 0, marked).a;
        }
        float zoom = countdownZoom(e);
        if (e < 0.9f && countdownText(text, hit.shape / zoom) * zoom > -2 * f.pixel) {
            constexpr int taps = 14;
            for (int i = 0; i < taps; i++) {
                float back = (float(i) + jitter) / float(taps), z = e - back * 0.15f;
                if (z < 0) break;
                float zoom = countdownZoom(z);
                trail += 2.2f / float(taps) * exp(-back * 3) * countdownCoverage(countdownText(text, hit.shape / zoom) * zoom, f.pixel);
            }
        }
    }
    float fog = countdownFog(light * 2.3f + float2(f.time * 0.10f, -f.time * 0.16f));
    return float4(saturate(trail), saturate(passing), fog, sparks > 0 ? 1 : 0);
}

// MARK: The final pass

// Until bigFrom: a small number in a thin ring that runs down.
static float3 countdownSmall(texture2d<float> input, FXCountdownShapes shapes, FXCountdownFrame f, float shown,
                             float grain, float3 accent, float length) {
    int n = int(ceil(f.left));
    float e = float(n) - f.left;
    float arriving = smoothstep(0.0f, 0.6f, f.time), going = saturate(1 - (f.left - f.big_from) / 0.40f);
    going *= going;
    float s = 0.085f * (1 + 0.10f * exp(-e * 12)) * (1 - 0.75f * going);
    float around = metal::length(f.p);
    float3 c = countdownPicture(input, f.p, 0, 0, f) * shown * (1 - 0.85f * going);
    c *= 1 - 0.5f * arriving * smoothstep(0.24f, 0.05f, around);
    float d = countdownNumber(shapes, n, f.p / s) * s;
    float share = (f.left - f.big_from) / max(length - f.big_from, 0.001f);
    float angle = fract(atan2(f.p.x, f.p.y) / (2 * M_PI_F));
    float line = countdownCoverage(abs(around - 0.125f * (1 - 0.8f * going)) - 0.0022f, f.pixel) * arriving * (1 - going);
    float glow = max(d, 0.0f) * 34;
    c += accent * (0.10f + 0.12f * exp(-e * 6)) * arriving / (1 + glow * glow);
    c = mix(c, angle < share ? float3(1) : float3(0.35f), line * (angle < share ? 0.9f : 0.4f));
    c = mix(c, float3(1), countdownCoverage(d, f.pixel) * arriving);
    return countdownFinish(c, f, grain);
}

// One second of the big count.
static float3 countdownCount(texture2d<float> input, FXCountdownShapes shapes, FXCountdownFrame f, float4 soft,
                             float shown, float grain, float3 accent, FXTime time) {
    int n = int(ceil(f.left));
    float e = float(n) - f.left;
    bool last = n <= 3;
    FXCountdownHit hit = countdownHit(f.p, n, e);
    float3 picture = countdownPicture(input, hit.lens - hit.shake * 0.5f, hit.strength, grain, f) * shown;
    float d = countdownBig(shapes, n, e, hit.shape);

    // The lamp is not steady after a hit.
    float flicker = fxRandom(fxHash(fxTick(time, 24), 8, 0)) >= 0.72f ? 1 - 0.16f * exp(-e * 2.5f) : 1;
    float power = (0.30f + 1.25f * exp(-e * 5)) * flicker;
    if (last) power *= 0.62f;
    if (n == 6 && e < 0.27f) power *= 0.30f;
    if (n == 1) { float x = saturate((e - 0.5f) / 0.5f); power += 2.2f * x * x * x; }
    float inside = countdownCoverage(d, f.pixel);
    float3 c = countdownLamp(picture, d, soft.b, power, last ? 0.08f : 0.16f, accent);
    c += accent * 0.72f * soft.g;
    c += countdownTrail(soft.r, inside, accent);
    c += countdownStruck<false>(hit, n, e, soft.a > 0, accent, time, f);
    c = countdownFinish(countdownDevelop(c), f, grain);

    // The number: white hot inside, taking the color at its edge, and for the
    // last three cooling to the color. Its channels part toward the corners.
    float off = 0.011f * hit.strength + 0.0012f;
    float3 cover = float3(countdownCoverage(countdownBig(shapes, n, e, hit.shape * (1 - off)), f.pixel), inside,
                          countdownCoverage(countdownBig(shapes, n, e, hit.shape * (1 + off)), f.pixel));
    float3 body = last ? countdownHeat(1.15f * exp(-e * 3.4f), accent)
                       : mix(float3(1.0f, 0.93f, 0.80f), float3(1), smoothstep(0.0f, 0.007f, -d));
    if (n == 1) body = max(body, countdownHeat(smoothstep(0.55f, 0.97f, e), accent));
    return mix(c, body * (1 + (grain - 0.5f) * 0.025f), cover);
}

// The text, and everything that goes off with it.
static float3 countdownEnd(texture2d<float> input, FXCountdownShapes text, FXCountdownFrame f, float4 soft,
                           float shown, float grain, float3 accent, bool celebrates, FXTime time) {
    float T = -f.left;
    FXCountdownHit hit = countdownTextHit(f.p, T);
    float zoom = countdownZoom(T), off = 0.010f * hit.strength + 0.0010f;
    float d = countdownText(text, hit.shape / zoom) * zoom;
    float3 cover = float3(countdownCoverage(countdownText(text, hit.shape * (1 - off) / zoom) * zoom, f.pixel),
                          countdownCoverage(d, f.pixel),
                          countdownCoverage(countdownText(text, hit.shape * (1 + off) / zoom) * zoom, f.pixel));
    float flicker = fxRandom(fxHash(fxTick(time, 24), 8, 0)) >= 0.75f ? 1 - 0.14f * exp(-T * 1.6f) : 1;
    float power = (0.30f + 0.04f * sin(T * 1.9f) + 1.9f * exp(-T * 3.2f)) * flicker;
    float dark = mix(0.10f, 0.34f, smoothstep(0.6f, 3.5f, T));

    float3 sky = 0;
    float flash = 0;
    if (celebrates) sky = countdownFireworks<false>(hit.lens, T, soft.a > 0, flash, accent, time, f);
    float3 picture = countdownPicture(input, hit.lens, hit.strength, grain, f) * shown;
    float3 c = countdownLamp(picture, d, soft.b, power, dark + flash, accent)
        + sky * (0.40f + 0.60f * smoothstep(0.0f, 0.05f, d));
    c += countdownTrail(soft.r, cover.g, accent);
    c = countdownFinish(countdownDevelop(c), f, grain);

    bool paper = celebrates && soft.g > 0;
    float light = 0.25f + 0.9f * hit.strength + flash * 2;
    if (paper) {
        float4 behind = countdownPaperBehind<false>(T, accent, light, f);
        c = c * (1 - behind.a) + behind.rgb;
    }

    // The text, white hot, settling to champagne. A glint crosses it now and then.
    float glint = 0;
    if (T >= 0.9f) {
        float x = (hit.shape.x + hit.shape.y * 0.45f + 1.5f - fmod(T - 0.9f, 3.6f) * 1.5f) * 7;
        glint = exp(-x * x);
    }
    float3 body = mix(float3(1), float3(1.0f, 0.90f, 0.70f), smoothstep(0.3f, 1.8f, T) * 0.85f);
    c = mix(c, mix(body, float3(1), glint), cover);

    if (paper) {
        float4 front = countdownPaperInFront<false>(T, accent, light, f);
        c = c * (1 - front.a) + front.rgb;
    }
    return mix(c, float3(1.0f, 0.985f, 0.96f), saturate(1.15f * exp(-T * 7)));
}

fragment float4 fxCountdown(FXVertex in [[stage_in]],
                            texture2d<float> softPass [[texture(0)]],
                            texture2d<float> input [[texture(1)]],
                            FXCountdownShapes shapes [[texture(3)]],
                            FXCountdownShapes text [[texture(6)]],
                            constant FXUniforms &u [[buffer(0)]],
                            constant FXCountdownParameters &params [[buffer(1)]]) {
    FXCountdownFrame f = countdownFrame(in.uv, 1, u, params);
    float4 dry = input.sample(fxSampler, in.uv, level(0));
    float3 accent = params.color.rgb;
    float shown = 1 - params.dim;
    uint pixel = uint(in.position.x) + (uint(in.position.y) << 16);
    float grain = fxRandom(fxHash(pixel + fxTick(u.time, 24) * 0x9E3779B9u));
    float3 c;
    if (f.left > f.big_from) {
        c = countdownSmall(input, shapes, f, shown, grain, accent, rint(params.length));
    } else {
        float4 soft = softPass.sample(fxSampler, in.uv);
        c = f.left > 0 ? countdownCount(input, shapes, f, soft, shown, grain, accent, u.time)
                       : countdownEnd(input, text, f, soft, shown, grain, accent, params.celebration > 0, u.time);
    }
    c = saturate(c);
    // Its own light covers what is behind it where the picture has gaps.
    return fxBlend(dry, float4(c, max(dry.a, max3(c.r, c.g, c.b))), u);
}
