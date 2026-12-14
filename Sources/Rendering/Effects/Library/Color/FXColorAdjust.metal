#include "../../FXCommon.h"

struct FXColorAdjustParameters {
    FX_SLOT float brightness;
    FX_SLOT float contrast;
    FX_SLOT float saturation;
    FX_SLOT float gamma;
    FX_SLOT float hue;
};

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
                              constant FXUniforms &u [[buffer(0)]],
                              constant FXColorAdjustParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    // Brightness offset → contrast about mid-gray → Rec.709 saturation →
    // clamp to the display range → inverse gamma → hue rotation.
    float3 rgb = fxStraight(dry) + params.brightness;
    rgb = (rgb - 0.5) * params.contrast + 0.5;
    rgb = saturate(mix(float3(fxLuma(rgb)), rgb, params.saturation));
    if (params.gamma != 1.0) rgb = pow(rgb, float3(1.0 / params.gamma));
    if (params.hue != 0.0) rgb = fxRotateHue(rgb, params.hue);
    return fxBlend(dry, fxPremultiply(rgb, dry.a), u);
}
