#include "../../FXCommon.h"

struct FXKaleidoscopeParameters {
    FX_SLOT float segments;
    FX_SLOT float angle;
    FX_SLOT float2 center;
};

fragment float4 fxKaleidoscope(FXVertex in [[stage_in]],
                               texture2d<float> input [[texture(0)]],
                               constant FXUniforms &u [[buffer(0)]],
                               constant FXKaleidoscopeParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float segments = max(2.0f, floor(params.segments + 0.5f));
    float rot = params.angle * (3.14159265f / 180.0f);
    float2 center = params.center;
    float2 d = in.uv - center;
    float2 p = float2(d.x * u.aspect, d.y);
    float r = length(p);
    float sector = 6.2831853f / segments;
    float a = r > 0.0f ? atan2(p.y, p.x) - rot : 0.0f;
    float phase = fract(a / sector);
    float folded = (0.5f - abs(phase - 0.5f)) * sector + rot;
    float2 q = float2(cos(folded), sin(folded)) * r;
    float2 sampleUV = center + float2(q.x / u.aspect, q.y);
    return fxBlend(dry, input.sample(fxMirrorSampler, sampleUV), u);
}
