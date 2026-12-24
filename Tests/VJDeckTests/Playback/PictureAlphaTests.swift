import CoreVideo
import Metal
import QuartzCore
import XCTest

/// The transparency of video that has it: premultiplied, and only where its file says so.
final class PictureAlphaTests: XCTestCase {
    // MARK: Software decoders

    /// `pixel`: red, green, blue and alpha of a planar frame, or the bytes of a packed one.
    private func frame(_ format: AVPixelFormat, _ pixel: [UInt8], alphaMode: AVAlphaMode = AVALPHA_MODE_UNSPECIFIED,
                       side: Int32 = 16) throws -> UnsafeMutablePointer<AVFrame> {
        let frame = try XCTUnwrap(av_frame_alloc())
        frame.pointee.format = format.rawValue
        frame.pointee.width = side
        frame.pointee.height = side
        frame.pointee.alpha_mode = alphaMode
        XCTAssertEqual(av_frame_get_buffer(frame, 0), 0)
        if format == AV_PIX_FMT_GBRAP {
            let planes = [frame.pointee.data.2, frame.pointee.data.0, frame.pointee.data.1, frame.pointee.data.3]
            let strides = [frame.pointee.linesize.2, frame.pointee.linesize.0, frame.pointee.linesize.1, frame.pointee.linesize.3]
            for (plane, value) in pixel.enumerated() {
                try XCTUnwrap(planes[plane]).update(repeating: value, count: Int(strides[plane] * side))
            }
            return frame
        }
        let bytes = try XCTUnwrap(frame.pointee.data.0)
        for y in 0..<Int(side) {
            for x in 0..<Int(side) {
                for c in 0..<4 { bytes[y * Int(frame.pointee.linesize.0) + x * 4 + c] = pixel[c] }
            }
        }
        return frame
    }

    /// The first and last pixel (BGRA) of what the converter makes, and whether it is marked.
    private func convert(_ frame: UnsafeMutablePointer<AVFrame>,
                         with converter: SoftwareFrameConverter) throws -> (first: [UInt8], last: [UInt8], hasAlpha: Bool) {
        let picture = try XCTUnwrap(converter.pixelBuffer(from: frame))
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(picture)).assumingMemoryBound(to: UInt8.self)
        let last = 15 * CVPixelBufferGetBytesPerRow(picture) + 15 * 4
        return ((0..<4).map { bytes[$0] }, (0..<4).map { bytes[last + $0] }, SoftwareFrameConverter.hasAlpha(picture))
    }

    func testASoftwareDecodedPictureIsPremultiplied() throws {
        let converter = SoftwareFrameConverter(width: 16, height: 16)
        for (mode, pixel, expected) in [
            // Red, green, blue and alpha, as the file has them, and what is drawn as BGRA.
            (AVALPHA_MODE_UNSPECIFIED, [100, 50, 20, 128] as [UInt8], [20, 50, 100, 128] as [UInt8]),
            (AVALPHA_MODE_PREMULTIPLIED, [100, 50, 20, 128], [20, 50, 100, 128]),
            // Not premultiplied, though the file does not say: nothing brighter than its alpha.
            (AVALPHA_MODE_UNSPECIFIED, [255, 50, 20, 128], [20, 50, 128, 128]),
            (AVALPHA_MODE_UNSPECIFIED, [255, 255, 255, 0], [0, 0, 0, 0]),
            // The file says so.
            (AVALPHA_MODE_STRAIGHT, [255, 100, 20, 128], [10, 50, 128, 128]),
            (AVALPHA_MODE_STRAIGHT, [255, 100, 20, 255], [20, 100, 255, 255]),
        ] {
            var source: UnsafeMutablePointer<AVFrame>? = try frame(AV_PIX_FMT_GBRAP, pixel, alphaMode: mode)
            defer { av_frame_free(&source) }
            let picture = try convert(XCTUnwrap(source), with: converter)
            XCTAssertTrue(picture.hasAlpha)
            for drawn in [picture.first, picture.last] {
                for c in 0..<4 {
                    XCTAssertEqual(Int(drawn[c]), Int(expected[c]), accuracy: 1, "\(pixel), mode \(mode.rawValue): \(drawn)")
                }
            }
        }
    }

    /// The converter's buffers are used again: one that held a picture with alpha says nothing of the next.
    func testAPictureWithoutAlphaIsNotMarked() throws {
        let converter = SoftwareFrameConverter(width: 16, height: 16)
        for _ in 0..<8 {
            var clear: UnsafeMutablePointer<AVFrame>? = try frame(AV_PIX_FMT_GBRAP, [10, 20, 30, 40])
            XCTAssertTrue(try convert(XCTUnwrap(clear), with: converter).hasAlpha)
            av_frame_free(&clear)
            // The fourth byte is no alpha, or may be none: uncompressed AVI leaves zeros there.
            for format in [AV_PIX_FMT_BGR0, AV_PIX_FMT_BGRA] {
                var opaque: UnsafeMutablePointer<AVFrame>? = try frame(format, [10, 20, 30, 0])
                let picture = try convert(XCTUnwrap(opaque), with: converter)
                XCTAssertFalse(picture.hasAlpha)
                XCTAssertEqual(Array(picture.first.prefix(3)), [10, 20, 30])
                av_frame_free(&opaque)
            }
        }
    }

    // MARK: VideoToolbox

    /// White at `alpha` in 16 bits, as VideoToolbox gives ProRes 4444.
    private func packedFrame(luma: UInt16 = 940 << 6, alpha: UInt16) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferMetalCompatibilityKey: true]
        XCTAssertEqual(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_4444AYpCbCr16, attributes as CFDictionary, &created),
                       kCVReturnSuccess)
        let frame = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame))
        for y in 0..<8 {
            let row = (base + y * CVPixelBufferGetBytesPerRow(frame)).assumingMemoryBound(to: UInt16.self)
            for x in 0..<8 {
                for (c, sample) in [alpha, luma, 512 << 6, 512 << 6].enumerated() { row[x * 4 + c] = sample }
            }
        }
        return frame
    }

    private func pixel(of texture: MTLTexture, on queue: MTLCommandQueue) throws -> [Int] {
        let bytes = try XCTUnwrap(queue.device.makeBuffer(length: 256, options: .storageModeShared))
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: texture.width / 2, y: texture.height / 2, z: 0),
                  sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: bytes, destinationOffset: 0,
                  destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        return (0..<4).map { Int(bytes.contents().assumingMemoryBound(to: UInt8.self)[$0]) }
    }

    func testAHardwareDecodedPictureKeepsItsAlpha() throws {
        guard let renderer = MetalRenderer() else { throw XCTSkip("Metal device or shader library is unavailable") }
        for (alpha, expected) in [(UInt16.max, 255), (0x8000, 128), (0, 0)] {
            let picture = try packedFrame(alpha: alpha)
            let snapshot = MediaFrameSnapshot(pixelBuffer: picture, renderState: .identity, sourceID: nil)
            XCTAssertTrue(snapshot.carriesAlpha)
            let (buffer, texture) = try XCTUnwrap(renderer.renderYUVAndGetTexture(
                from: picture, toDrawable: nil, viewSize: CGSize(width: 8, height: 8)
            ))
            buffer.commit()
            // White at that alpha, cut to it: the file did not premultiply.
            for channel in try pixel(of: texture, on: renderer.commandQueue) {
                XCTAssertEqual(channel, expected, accuracy: 2, "alpha \(alpha)")
            }
        }
        // A picture that is premultiplied stays as it is: gray 64 at half alpha.
        let gray = try packedFrame(luma: UInt16((64 + 876 * 64 / 255) << 6), alpha: 0x8000)
        let (buffer, texture) = try XCTUnwrap(renderer.renderYUVAndGetTexture(
            from: gray, toDrawable: nil, viewSize: CGSize(width: 8, height: 8)
        ))
        buffer.commit()
        let drawn = try pixel(of: texture, on: renderer.commandQueue)
        for (channel, expected) in zip(drawn, [64, 64, 64, 128]) { XCTAssertEqual(channel, expected, accuracy: 2, "\(drawn)") }
    }
}
