#include "../../FXCommon.h"

struct FXBrowserSourceParameters {
    // The page comes as a texture.
    FX_SLOT float page;
    FX_SLOT float2 pageSize;
    FX_SLOT float2 place;
    FX_SLOT float size;
    FX_SLOT float transparent;
    FX_SLOT float scrollBars;
    FX_SLOT float css;
    FX_SLOT float sound;
    FX_SLOT float turningOn;
};

fragment float4 fxBrowserSource(FXVertex in [[stage_in]],
                                texture2d<float> input [[texture(0)]],
                                texture2d<float> page [[texture(5)]],
                                constant FXUniforms &u [[buffer(0)]],
                                constant FXBrowserSourceParameters &params [[buffer(1)]]) {
    float4 dry = input.sample(fxSampler, in.uv, level(0));
    // The largest page that fits in the frame, times Size, in pixels. The texture is the same page
    // at some density of its own.
    float2 shown = params.pageSize * min(u.resolution.x / params.pageSize.x, u.resolution.y / params.pageSize.y) * params.size;
    float2 uv = (in.uv - params.place) * u.resolution / shown + 0.5f;
    // An edge fades over the pixel it crosses.
    float2 inside = saturate((0.5f - abs(uv - 0.5f)) * shown + 0.5f);
    float4 top = page.sample(fxSampler, uv, level(0));
    // What the page leaves clear is white, as in a browser, unless it is to show the picture.
    if (params.transparent == 0) top += float4(1 - top.a);
    top *= inside.x * inside.y;
    // The page alone blends with the picture, which stays as it is around it.
    float4 blended = fxBlended(dry, top, u.blendMode);
    return mix(dry, blended + dry * (1 - blended.a), u.mix);
}
