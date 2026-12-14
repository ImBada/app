#include "../../FXCommon.h"

struct FXTileParameters {
    FX_SLOT float columns;
    FX_SLOT float rows;
    FX_SLOT float mirror;
};

fragment float4 fxTile(FXVertex in [[stage_in]],
                       texture2d<float> input [[texture(0)]],
                       constant FXUniforms &u [[buffer(0)]],
                       constant FXTileParameters &params [[buffer(1)]]) {
    float2 count = max(float2(1.0f), floor(float2(params.columns, params.rows) + 0.5f));
    // 1 × 1 is the identity, and the engine skipped mips for it.
    if (count.x * count.y <= 1.0f) {
        float4 dry = input.sample(fxSampler, in.uv);
        return fxBlend(dry, dry, u);
    }
    // At Normal and full Mix, fxBlend returns wet exactly even with a dry of 0,
    // so the full-size dry read beside the mip reads is skipped. The branch is
    // on uniforms, so every pixel takes the same side.
    float4 dry = u.blendMode != 0 || u.mix < 1.0f ? input.sample(fxSampler, in.uv) : 0.0f;
    float2 scaled = in.uv * count;
    // Each output pixel spans count.x by count.y input texels. Constant
    // gradients of the unwrapped coordinate avoid the jumps fract() would put
    // in derivatives at tile seams. Anisotropic filtering takes the level
    // from the shorter axis, so 3 × 1 keeps its full vertical resolution.
    gradient2d footprint(float2(count.x / u.resolution.x, 0.0f), float2(0.0f, count.y / u.resolution.y));
    float4 wet = params.mirror > 0.0f
        ? input.sample(fxAnisoMirrorSampler, scaled, footprint)
        : input.sample(fxAnisoSampler, fract(scaled), footprint);
    return fxBlend(dry, wet, u);
}
