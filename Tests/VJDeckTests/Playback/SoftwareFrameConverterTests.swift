import CoreVideo
import XCTest

final class SoftwareFrameConverterTests: XCTestCase {
    private struct Source {
        var format = AV_PIX_FMT_YUV420P
        var colorSpace = AVCOL_SPC_BT709
        var range = AVCOL_RANGE_MPEG
        var width: Int32 = 64
        var height: Int32 = 64
        /// How its samples were really made.
        var isBT601 = false
        var isFullRange = false
        var isKeptCompact = false
    }

    /// Far from black and white, so that a wrong range shows too.
    private static let color = (red: 40.0, green: 180.0, blue: 90.0)

    func testConvertsWithTheColorsTheFileIsIn() throws {
        for source in [
            Source(isKeptCompact: true),
            Source(format: AV_PIX_FMT_YUV444P),
            Source(format: AV_PIX_FMT_YUV420P10LE),
            Source(colorSpace: AVCOL_SPC_SMPTE170M, isBT601: true),
            // Untagged.
            Source(colorSpace: AVCOL_SPC_UNSPECIFIED, range: AVCOL_RANGE_UNSPECIFIED, width: 1280, height: 720, isKeptCompact: true),
            Source(colorSpace: AVCOL_SPC_UNSPECIFIED, width: 720, height: 576, isBT601: true),
            Source(format: AV_PIX_FMT_GBRP10LE, colorSpace: AVCOL_SPC_UNSPECIFIED, range: AVCOL_RANGE_UNSPECIFIED, width: 1280, height: 720),
            Source(range: AVCOL_RANGE_JPEG, isFullRange: true),
            Source(format: AV_PIX_FMT_YUVJ420P, range: AVCOL_RANGE_JPEG, isFullRange: true),
            Source(format: AV_PIX_FMT_YUVJ420P, range: AVCOL_RANGE_UNSPECIFIED, isFullRange: true),
        ] {
            try check(source, with: SoftwareFrameConverter(width: Int(source.width), height: Int(source.height)))
        }
    }

    /// One converter takes what comes, also a file whose colors change on the way.
    func testFollowsAChangeOfColors() throws {
        let converter = SoftwareFrameConverter(width: 64, height: 64)
        try check(Source(isKeptCompact: true), with: converter)
        try check(Source(colorSpace: AVCOL_SPC_SMPTE170M, isBT601: true), with: converter)
        try check(Source(colorSpace: AVCOL_SPC_SMPTE170M, range: AVCOL_RANGE_JPEG, isBT601: true, isFullRange: true), with: converter)
        try check(Source(isKeptCompact: true), with: converter)
    }

    private func check(_ source: Source, with converter: SoftwareFrameConverter) throws {
        var frame: UnsafeMutablePointer<AVFrame>? = try makeFrame(source)
        defer { av_frame_free(&frame) }
        let picture = try XCTUnwrap(frame.flatMap { frame in
            XCTAssertEqual(SoftwareFrameConverter.canKeepSamples(of: frame), source.isKeptCompact, "\(source)")
            return converter.pixelBuffer(from: frame)
        })
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(picture)).assumingMemoryBound(to: UInt8.self)
        for (channel, expected) in [Self.color.blue, Self.color.green, Self.color.red].enumerated() {
            XCTAssertEqual(Double(pixels[channel]), expected, accuracy: 4, "channel \(channel) of \(source)")
        }
    }

    /// The color as the samples of the planes, in 8 bits.
    private func samples(of source: Source) -> [Double] {
        let (red, green, blue) = Self.color
        if source.format == AV_PIX_FMT_GBRP10LE { return [green, blue, red] }
        let (kr, kb) = source.isBT601 ? (0.299, 0.114) : (0.2126, 0.0722)
        let luma = kr * red + (1 - kr - kb) * green + kb * blue
        let cb = (blue - luma) / (2 * (1 - kb))
        let cr = (red - luma) / (2 * (1 - kr))
        if source.isFullRange { return [luma, 128 + cb, 128 + cr] }
        return [16 + luma * 219 / 255, 128 + cb * 224 / 255, 128 + cr * 224 / 255]
    }

    private func makeFrame(_ source: Source) throws -> UnsafeMutablePointer<AVFrame> {
        let frame = try XCTUnwrap(av_frame_alloc())
        frame.pointee.format = source.format.rawValue
        frame.pointee.width = source.width
        frame.pointee.height = source.height
        frame.pointee.colorspace = source.colorSpace
        frame.pointee.color_range = source.range
        XCTAssertEqual(av_frame_get_buffer(frame, 0), 0)
        let isDeep = [AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_GBRP10LE].contains(source.format)
        let hasSmallChroma = ![AV_PIX_FMT_YUV444P, AV_PIX_FMT_GBRP10LE].contains(source.format)
        let data = [frame.pointee.data.0, frame.pointee.data.1, frame.pointee.data.2]
        let strides = [frame.pointee.linesize.0, frame.pointee.linesize.1, frame.pointee.linesize.2]
        for (plane, sample) in samples(of: source).enumerated() {
            let count = Int(strides[plane]) * Int(plane > 0 && hasSmallChroma ? source.height / 2 : source.height)
            let bytes = try XCTUnwrap(data[plane])
            if isDeep {
                bytes.withMemoryRebound(to: UInt16.self, capacity: count / 2) {
                    $0.update(repeating: UInt16((sample * 4).rounded()), count: count / 2)
                }
            } else {
                bytes.update(repeating: UInt8(sample.rounded()), count: count)
            }
        }
        return frame
    }
}
