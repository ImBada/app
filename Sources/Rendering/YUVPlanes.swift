import CoreVideo
import Metal

/// A decoded frame's luma and chroma textures, for `yuvToRGBFragment`.
struct YUVPlanes {
    let y: MTLTexture
    let uv: MTLTexture
    /// The frame's pixel format, one that `MetalRenderer.isNV12` takes.
    let format: OSType

    func bind(to encoder: MTLRenderCommandEncoder) {
        encoder.setFragmentTexture(y, index: 0)
        encoder.setFragmentTexture(uv, index: 1)
        var levels = Self.levels(for: format)
        encoder.setFragmentBytes(&levels, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
    }

    /// Luma offset and scale, then chroma offset and scale. They turn what the
    /// textures give (0...1 over the whole component) into luma from 0 to 1 and
    /// chroma from -0.5 to 0.5. Most video is video range: 8-bit black is 16 and
    /// white 235, chroma 16 to 240.
    static func levels(for format: OSType) -> SIMD4<Float> {
        let isFullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let isTenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        // What a texture gives for a sample of 1. 10-bit samples are in the
        // high bits of 16, and four of their steps make an 8-bit one.
        let unit: Float = isTenBit ? 64.0 / 65_535 : 1.0 / 255
        let step: Float = isTenBit ? 4 : 1
        let highest: Float = isTenBit ? 1_023 : 255
        let black = isFullRange ? 0 : 16 * step
        let lumaSpan = isFullRange ? highest : 219 * step
        let chromaSpan = isFullRange ? highest : 224 * step
        return SIMD4(black * unit, 1 / (lumaSpan * unit), 128 * step * unit, 1 / (chromaSpan * unit))
    }
}
