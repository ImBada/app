#include "../../FXCommon.h"

struct FXTransformParameters {
    FX_SLOT float2 position;
    FX_SLOT float scale;
    FX_SLOT float rotation;
};

fragment float4 fxTransform(FXVertex in [[stage_in]],
                            texture2d<float> input [[texture(0)]],
                            constant FXUniforms &u [[buffer(0)]],
                            constant FXTransformParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv);
    float2 pos = params.position;
    float scale = max(params.scale, 1e-4f);
    float rad = -params.rotation * (3.14159265f / 180.0f);
    float c = cos(rad);
    float s = sin(rad);
    float2 d = in.uv - pos;
    float2 p = float2(d.x * u.aspect, d.y) / scale;
    p = float2(p.x * c - p.y * s, p.x * s + p.y * c);
    float2 sampleUV = float2(p.x / u.aspect, p.y) + 0.5f;
    // Rotation and the aspect round trip keep lengths, so the minification is
    // 1/scale in every direction. The level is exactly 0 when the engine skips
    // mips, and unlike implicit derivatives it stays defined in this branch.
    float lod = scale < 1.0f ? -log2(scale) : 0.0f;
    float4 wet = float4(0.0f);
    if (sampleUV.x >= 0.0f && sampleUV.x <= 1.0f && sampleUV.y >= 0.0f && sampleUV.y <= 1.0f) {
        wet = input.sample(fxMipSampler, sampleUV, level(lod));
    }
    return fxBlend(dry, wet, u);
}
