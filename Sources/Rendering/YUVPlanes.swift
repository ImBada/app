import CoreVideo
import Metal

/// A decoded frame's luma and chroma textures, for `yuvToRGBFragment`. The luma texture of a frame
/// with alpha has that in green.
struct YUVPlanes {
    let y: MTLTexture
    let uv: MTLTexture
    private let layout: Layout
    /// A picture the browser exported as its decoder left it. Decks show it in the colors of the
    /// browser window, as they do the ones the browser converted to RGB itself.
    private let matchesBrowser: Bool

    /// How a pixel format keeps its samples.
    private struct Layout {
        /// More than 8 bits, in the high bits of 16.
        var isDeep = false
        var isFullRange = false
        /// Alpha, luma and both chroma samples of a pixel together, rather
        /// than luma in one plane and chroma, of any size, in another.
        /// VideoToolbox gives this only for video that has alpha.
        var isPacked = false

        /// The YUV formats FFmpeg has VideoToolbox decode to.
        init?(_ format: OSType) {
            switch format {
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
                break
            case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
                isFullRange = true
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange,
                 kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
                isDeep = true
            case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                 kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                 kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
                isDeep = true
                isFullRange = true
            case kCVPixelFormatType_4444AYpCbCr16:
                isDeep = true
                isPacked = true
            default:
                return nil
            }
        }
    }

    /// Whether the frame is in one of the formats this takes.
    static func canHold(_ pixelBuffer: CVPixelBuffer) -> Bool {
        Layout(CVPixelBufferGetPixelFormatType(pixelBuffer)) != nil
    }

    /// Whether the frame is one of these and has alpha.
    static func hasAlpha(_ pixelBuffer: CVPixelBuffer) -> Bool {
        Layout(CVPixelBufferGetPixelFormatType(pixelBuffer))?.isPacked == true
    }

    init?(_ pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache) {
        guard let layout = Layout(CVPixelBufferGetPixelFormatType(pixelBuffer)) else { return nil }
        self.layout = layout
        matchesBrowser = LeasedFrameTexture.lease(of: pixelBuffer) != nil

        func texture(_ format: MTLPixelFormat, width: Int, height: Int, plane: Int) -> MTLTexture? {
            var texture: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixelBuffer, nil, format, width, height, plane, &texture
            )
            guard status == kCVReturnSuccess else { return nil }
            // A picture of the browser goes back to its decoder once nothing holds the lease.
            return texture.flatMap(CVMetalTextureGetTexture).flatMap {
                LeasedFrameTexture.holdingLease($0, of: pixelBuffer)
            }
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if layout.isPacked {
            func component(_ red: MTLTextureSwizzle, _ green: MTLTextureSwizzle, of texture: MTLTexture) -> MTLTexture? {
                texture.makeTextureView(
                    pixelFormat: texture.pixelFormat, textureType: .type2D, levels: 0..<1, slices: 0..<1,
                    swizzle: MTLTextureSwizzleChannels(red: red, green: green, blue: .zero, alpha: .one)
                )
            }
            // Alpha, luma, Cb and Cr.
            guard let packed = texture(.rgba16Unorm, width: width, height: height, plane: 0),
                  let y = component(.green, .red, of: packed),
                  let uv = component(.blue, .alpha, of: packed) else { return nil }
            self.y = y
            self.uv = uv
        } else {
            guard let y = texture(layout.isDeep ? .r16Unorm : .r8Unorm, width: width, height: height, plane: 0),
                  let uv = texture(layout.isDeep ? .rg16Unorm : .rg8Unorm,
                                   width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 1),
                                   height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 1), plane: 1) else { return nil }
            self.y = y
            self.uv = uv
        }
    }

    /// `keepsAlpha`: a picture with alpha is drawn premultiplied by it, and otherwise over black.
    func bind(to encoder: MTLRenderCommandEncoder, keepsAlpha: Bool) {
        encoder.setFragmentTexture(y, index: 0)
        encoder.setFragmentTexture(uv, index: 1)
        var levels = levels
        encoder.setFragmentBytes(&levels, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        var matchesBrowser: Int32 = matchesBrowser ? 1 : 0
        encoder.setFragmentBytes(&matchesBrowser, length: MemoryLayout<Int32>.size, index: 1)
        var alphaMode: Int32 = !layout.isPacked ? 0 : keepsAlpha ? 1 : 2
        encoder.setFragmentBytes(&alphaMode, length: MemoryLayout<Int32>.size, index: 2)
    }

    /// Luma offset and scale, then chroma offset and scale. They turn what the
    /// textures give (0...1 over the whole component) into luma from 0 to 1 and
    /// chroma from -0.5 to 0.5. Most video is video range: 8-bit black is 16 and
    /// white 235, chroma 16 to 240.
    private var levels: SIMD4<Float> {
        // Deep samples count as 10-bit ones, whatever is below those bits: what
        // a texture gives for a sample of 1, and how many make an 8-bit one.
        let unit: Float = layout.isDeep ? 64.0 / 65_535 : 1.0 / 255
        let step: Float = layout.isDeep ? 4 : 1
        let highest: Float = layout.isDeep ? 1_023 : 255
        let black = layout.isFullRange ? 0 : 16 * step
        let lumaSpan = layout.isFullRange ? highest : 219 * step
        let chromaSpan = layout.isFullRange ? highest : 224 * step
        return SIMD4(black * unit, 1 / (lumaSpan * unit), 128 * step * unit, 1 / (chromaSpan * unit))
    }
}
