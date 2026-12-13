#include "FXCommon.h"

// One full-screen triangle, top-left UV origin.
vertex FXVertex fxVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv};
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
    float3 rgb = dry.rgb + u.parameters[0].x;
    rgb = (rgb - 0.5) * u.parameters[1].x + 0.5;
    rgb = saturate(mix(float3(fxLuma(rgb)), rgb, u.parameters[2].x));
    if (u.parameters[3].x != 1.0) rgb = pow(rgb, float3(1.0 / u.parameters[3].x));
    if (u.parameters[4].x != 0.0) rgb = fxRotateHue(rgb, u.parameters[4].x);
    return fxBlend(dry, float4(rgb, dry.a), u);
}

fragment float4 fxDuotone(FXVertex in [[stage_in]],
                          texture2d<float> input [[texture(0)]],
                          constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float3 rgb = mix(u.parameters[0].rgb, u.parameters[1].rgb, fxLuma(dry.rgb));
    return fxBlend(dry, float4(rgb, dry.a), u);
}

fragment float4 fxInvert(FXVertex in [[stage_in]],
                         texture2d<float> input [[texture(0)]],
                         constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float3 rgb = 1.0 - dry.rgb;
    if (u.parameters[0].x == 1.0) {
        float y = fxLuma(dry.rgb);
        float target = 1.0 - y;
        float3 chroma = dry.rgb - y;
        // Scale along the same hue to keep the same fraction of the available
        // chroma at the inverted luma. The common y * (1-y) cancels out.
        float low = -min3(chroma.r, chroma.g, chroma.b);
        float high = max3(chroma.r, chroma.g, chroma.b);
        float scale = max(low * target, high * y) / max(max(low * y, high * target), 1e-7f);
        rgb = target + scale * chroma;
    }
    return fxBlend(dry, float4(rgb, dry.a), u);
}

fragment float4 fxPosterize(FXVertex in [[stage_in]],
                            texture2d<float> input [[texture(0)]],
                            constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float intervals = floor(u.parameters[0].x + 0.5) - 1.0;
    float3 rgb = round(dry.rgb * intervals) / intervals;
    return fxBlend(dry, float4(rgb, dry.a), u);
}

fragment float4 fxLumaKey(FXVertex in [[stage_in]],
                          texture2d<float> input [[texture(0)]],
                          constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float y = fxLuma(dry.rgb);
    float threshold = u.parameters[0].x;
    float halfWidth = 0.5 * u.parameters[1].x;
    float mask = halfWidth == 0.0 ? step(threshold, y)
        : smoothstep(threshold - halfWidth, threshold + halfWidth, y);
    float alpha = dry.a * (u.parameters[2].x > 0 ? 1.0 - mask : mask);
    // Transparent black keeps previews and additive Master blends correct
    // without changing how they handle existing Syphon inputs. Retain alpha for receivers.
    return fxBlend(dry, float4(dry.rgb * alpha, alpha), u);
}

#if VJDECK_FX_DEBUG
fragment float4 fxDebugSpot(FXVertex in [[stage_in]],
                            texture2d<float> input [[texture(0)]],
                            constant FXUniforms &u [[buffer(0)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float2 d = abs(in.uv - u.parameters[4].xy) * float2(u.aspect, 1);
    int shape = int(u.parameters[2].x);
    float radius = shape == 1 ? max(d.x, d.y) : shape == 2 ? d.x + d.y : length(d);
    float mask = 1 - smoothstep(u.parameters[0].x, u.parameters[0].x + 0.01, radius);
    if (u.parameters[1].x > 0) mask = 1 - mask;
    float4 tint = u.parameters[3];
    return fxBlend(dry, float4(mix(dry.rgb, tint.rgb, mask * tint.a), dry.a), u);
}
#endif
