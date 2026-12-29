import Accelerate
import CoreVideo

/// Turns pictures a software decoder gave, in whatever pixel format, into the
/// BGRA ones the deck draws. Each decoding thread has its own.
/// A picture with alpha comes out premultiplied and marked (`hasAlpha`).
final class SoftwareFrameConverter {
    private let width: Int
    private let height: Int
    private var context: UnsafeMutablePointer<SwsContext>?
    /// The width, height, pixel format, color space and range `context` takes.
    private var source: (Int32, Int32, Int32, UInt32, Bool) = (0, 0, 0, 0, false)
    private var pool: CVPixelBufferPool?

    private static let alphaAttachmentKey = "VJDeckPictureHasAlpha" as CFString

    /// Whether the BGRA picture is one of a video that has alpha. Others are opaque, whatever their
    /// fourth byte is.
    static func hasAlpha(_ pixelBuffer: CVPixelBuffer) -> Bool {
        CVBufferCopyAttachment(pixelBuffer, alphaAttachmentKey, nil) != nil
    }

    static func mark(_ pixelBuffer: CVPixelBuffer, hasAlpha: Bool) {
        if hasAlpha {
            CVBufferSetAttachment(pixelBuffer, alphaAttachmentKey, kCFBooleanTrue, .shouldNotPropagate)
        } else {
            // The pools give buffers again with what was attached to them.
            CVBufferRemoveAttachment(pixelBuffer, alphaAttachmentKey)
        }
    }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    }

    deinit {
        sws_freeContext(context)
    }

    /// Whether a compact copy of its samples, as 8-bit 4:2:0 in video range,
    /// is drawn in the same colors: `yuvToRGBFragment` takes all as BT.709.
    static func canKeepSamples(of frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        [AV_PIX_FMT_YUV420P.rawValue, AV_PIX_FMT_NV12.rawValue].contains(frame.pointee.format)
            && colorSpace(of: frame) == AVCOL_SPC_BT709 && frame.pointee.color_range != AVCOL_RANGE_JPEG
    }

    /// What the file says, or else the usual one for the size: BT.709 in HD
    /// and BT.601 below.
    private static func colorSpace(of frame: UnsafeMutablePointer<AVFrame>) -> AVColorSpace {
        guard frame.pointee.colorspace == AVCOL_SPC_UNSPECIFIED else { return frame.pointee.colorspace }
        return frame.pointee.width >= 1280 || frame.pointee.height > 576 ? AVCOL_SPC_BT709 : AVCOL_SPC_SMPTE170M
    }

    func pixelBuffer(from frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let newSource = (frame.pointee.width, frame.pointee.height, frame.pointee.format,
                         Self.colorSpace(of: frame).rawValue, frame.pointee.color_range == AVCOL_RANGE_JPEG)
        if context == nil || newSource != source {
            sws_freeContext(context)
            source = newSource
            context = sws_getContext(
                newSource.0, newSource.1, AVPixelFormat(rawValue: newSource.2),
                Int32(width), Int32(height), AV_PIX_FMT_BGRA,
                Int32(SWS_BILINEAR.rawValue), nil, nil, nil
            )
            // It would take BT.601, and video range but for the "yuvj" formats.
            // Deep RGB goes through YUV, so both ways need the same coefficients.
            if let context, let coefficients = sws_getCoefficients(Int32(newSource.3)) {
                sws_setColorspaceDetails(
                    context, coefficients, newSource.4 ? 1 : context.pointee.src_range,
                    coefficients, 0, 0, 1 << 16, 1 << 16
                )
            }
        }
        guard let context, let pool else { return nil }

        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        guard let pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let data = frame.pointee.data
        let linesize = frame.pointee.linesize
        let planes = [data.0, data.1, data.2, data.3].map { $0.map { UnsafePointer($0) } }
        let strides = [linesize.0, linesize.1, linesize.2, linesize.3]
        let target: [UnsafeMutablePointer<UInt8>?] = [base.assumingMemoryBound(to: UInt8.self), nil, nil, nil]
        let targetStrides = [Int32(CVPixelBufferGetBytesPerRow(pixelBuffer)), 0, 0, 0]
        sws_scale(context, planes, strides, 0, frame.pointee.height, target, targetStrides)
        let hasAlpha = Self.carriesAlpha(AVPixelFormat(rawValue: newSource.2))
        if hasAlpha {
            Self.premultiply(base, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer), width: width, height: height,
                             isStraight: frame.pointee.alpha_mode == AVALPHA_MODE_STRAIGHT)
        }
        Self.mark(pixelBuffer, hasAlpha: hasAlpha)
        return pixelBuffer
    }

    /// Only a plane of its own counts, as ProRes 4444 and FFV1 have. 32-bit RGB may leave its fourth
    /// byte unused, as in uncompressed AVI: a picture with zeros there would vanish.
    private static func carriesAlpha(_ format: AVPixelFormat) -> Bool {
        let needed = UInt64(AV_PIX_FMT_FLAG_ALPHA) | UInt64(AV_PIX_FMT_FLAG_PLANAR)
        return av_pix_fmt_desc_get(format).map { $0.pointee.flags & needed == needed } == true
    }

    /// Unless the file says that its color is not multiplied by its alpha, it counts as multiplied, as
    /// macOS takes video with alpha. Colors above their alpha, which a file made otherwise has, are cut
    /// to it, as `yuvToRGBFragment` does: what the alpha hides stays hidden.
    private static func premultiply(_ base: UnsafeMutableRawPointer, bytesPerRow: Int, width: Int, height: Int,
                                    isStraight: Bool) {
        var picture = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                    rowBytes: bytesPerRow)
        // Both take alpha as the last byte, which it is in BGRA too.
        if isStraight {
            vImagePremultiplyData_RGBA8888(&picture, &picture, vImage_Flags(kvImageNoFlags))
        } else {
            vImageClipToAlpha_RGBA8888(&picture, &picture, vImage_Flags(kvImageNoFlags))
        }
    }
}
