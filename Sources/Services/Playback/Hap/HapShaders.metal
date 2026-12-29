#include <metal_stdlib>
using namespace metal;

vertex float4 hapVertex(uint vertexID [[vertex_id]]) {
    // One triangle that covers the picture.
    return float4(vertexID == 1 ? 3.0 : -1.0, vertexID == 2 ? 3.0 : -1.0, 0.0, 1.0);
}

/// `kind`: a `HapFrame.TextureFormat`. The picture comes out premultiplied. `alpha` is only read
/// when `hasAlphaTexture`.
fragment float4 hapFragment(float4 position [[position]],
                            texture2d<float> picture [[texture(0)]],
                            texture2d<float> alpha [[texture(1)]],
                            constant uint &kind [[buffer(0)]],
                            constant uint &hasAlphaTexture [[buffer(1)]]) {
    const uint2 at = uint2(position.xy);
    const float4 texel = picture.read(at);
    float4 color;
    switch (kind) {
    case 0x1:
        color = float4(texel.rrr, 1.0);
        break;
    case 0xB:
        color = float4(texel.rgb, 1.0);
        break;
    case 0xF: {
        const float scale = texel.b * (255.0 / 8.0) + 1.0;
        const float co = (texel.r - 128.0 / 255.0) / scale;
        const float cg = (texel.g - 128.0 / 255.0) / scale;
        color = float4(saturate(float3(texel.a + co - cg, texel.a + cg, texel.a - co - cg)), 1.0);
        break;
    }
    default:
        color = texel;
        break;
    }
    if (hasAlphaTexture != 0) color.a = alpha.read(at).r;
    return float4(color.rgb * color.a, color.a);
}
