import CoreVideo

/// Turns pictures a software decoder gave, in whatever pixel format, into the
/// BGRA ones the deck draws. Each decoding thread has its own.
final class SoftwareFrameConverter {
    private let width: Int
    private let height: Int
    private var context: UnsafeMutablePointer<SwsContext>?
    /// The width, height and pixel format `context` takes.
    private var source: (Int32, Int32, Int32) = (0, 0, 0)
    private var pool: CVPixelBufferPool?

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

    func pixelBuffer(from frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let newSource = (frame.pointee.width, frame.pointee.height, frame.pointee.format)
        if context == nil || newSource != source {
            sws_freeContext(context)
            source = newSource
            context = sws_getContext(
                newSource.0, newSource.1, AVPixelFormat(rawValue: newSource.2),
                Int32(width), Int32(height), AV_PIX_FMT_BGRA,
                Int32(SWS_BILINEAR.rawValue), nil, nil, nil
            )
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
        return pixelBuffer
    }
}
