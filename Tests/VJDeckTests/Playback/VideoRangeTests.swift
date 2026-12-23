import CoreVideo
import Metal
import QuartzCore
import XCTest

/// Black, white and red of a decoded frame are drawn as such, whatever its range, depth and chroma size.
final class VideoRangeTests: XCTestCase {
    private struct Format {
        let type: OSType
        var isDeep = false
        var isFullRange = false

        /// Y, Cb and Cr, from 8-bit video range ones.
        func samples(_ yuv: [Double]) -> [Int] {
            let highest: Double = isDeep ? 1023 : 255
            return yuv.enumerated().map { index, value in
                let isLuma = index == 0
                guard isFullRange else { return Int((value * (isDeep ? 4 : 1)).rounded()) }
                let full = isLuma ? (value - 16) / 219 * highest : (value - 128) / 224 * highest + (isDeep ? 512 : 128)
                return Int(min(highest, full).rounded())
            }
        }
    }

    private let formats = [
        Format(type: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        Format(type: kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange),
        Format(type: kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange),
        Format(type: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, isFullRange: true),
        Format(type: kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, isFullRange: true),
        Format(type: kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, isFullRange: true),
        Format(type: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, isDeep: true),
        Format(type: kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, isDeep: true),
        Format(type: kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, isDeep: true),
        Format(type: kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, isDeep: true),
        Format(type: kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, isDeep: true),
        Format(type: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, isDeep: true, isFullRange: true),
        Format(type: kCVPixelFormatType_422YpCbCr10BiPlanarFullRange, isDeep: true, isFullRange: true),
        Format(type: kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, isDeep: true, isFullRange: true),
        Format(type: kCVPixelFormatType_4444AYpCbCr16, isDeep: true),
    ]

    func testTheDeckDrawsTheWholeRange() throws {
        guard let renderer = MetalRenderer() else { throw XCTSkip("Metal device or shader library is unavailable") }
        try checkEveryFormat { frame in
            let planes = try XCTUnwrap(renderer.yuvPlanes(from: frame))
            let (buffer, texture) = try XCTUnwrap(renderer.renderYUVAndGetTexture(
                planes: planes, toDrawable: nil, viewSize: CGSize(width: 8, height: 8)
            ))
            buffer.commit()
            return try self.pixel(of: texture, on: renderer.commandQueue)
        }
    }

    func testMasterDrawsTheWholeRange() throws {
        guard let renderer = MetalRenderer(), let master = MasterMixerRenderer() else {
            throw XCTSkip("Metal device or shader library is unavailable")
        }
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 8)
        try checkEveryFormat { frame in
            guard let drawable = layer.nextDrawable() else { throw XCTSkip("No offscreen drawable") }
            let (buffer, composite) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session,
                frameA: MediaFrameSnapshot(pixelBuffer: frame, renderState: .identity, sourceID: nil),
                frameB: nil, targetTimestamp: 1, crossfade: 0, toDrawable: drawable, viewSize: layer.drawableSize
            ))
            buffer.commit()
            buffer.waitUntilCompleted()
            return try self.pixel(of: composite, on: renderer.commandQueue)
        }
    }

    /// Otherwise a scrub decodes every picture again.
    func testTheCachesKeepEveryFormat() throws {
        for format in formats {
            XCTAssertTrue(try CachedFrame.isDirectlyCacheable(makeFrame(format, format.samples([16, 128, 128]))), "\(format.type)")
        }
    }

    private func checkEveryFormat(_ draw: (CVPixelBuffer) throws -> [Int]) throws {
        for format in formats {
            // BT.709.
            for (name, yuv, rgb) in [("black", [16, 128, 128], [0, 0, 0]), ("white", [235, 128, 128], [255, 255, 255]),
                                     ("red", [62.6, 102.3, 240], [255, 0, 0])] as [(String, [Double], [Int])] {
                let drawn = try draw(makeFrame(format, format.samples(yuv)))
                for channel in 0..<3 {
                    XCTAssertEqual(drawn[channel], rgb[channel], accuracy: 2, "\(name) of format \(format.type): \(drawn)")
                }
            }
        }
    }

    private func makeFrame(_ format: Format, _ yuv: [Int]) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferMetalCompatibilityKey: true]
        var created: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 8, 8, format.type, attributes as CFDictionary, &created), kCVReturnSuccess)
        let frame = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }

        func fill(_ base: UnsafeMutableRawPointer?, rows: Int, bytesPerRow: Int, with samples: [Int], perRow: Int) throws {
            let base = try XCTUnwrap(base)
            for y in 0..<rows {
                let row = base + y * bytesPerRow
                for x in 0..<perRow {
                    let sample = samples[x % samples.count]
                    if format.isDeep {
                        row.assumingMemoryBound(to: UInt16.self)[x] = UInt16(sample << 6)
                    } else {
                        row.assumingMemoryBound(to: UInt8.self)[x] = UInt8(sample)
                    }
                }
            }
        }
        if !CVPixelBufferIsPlanar(frame) {
            // Half transparent.
            try fill(CVPixelBufferGetBaseAddress(frame), rows: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(frame),
                     with: [512] + yuv, perRow: 32)
            return frame
        }
        for (plane, samples) in [[yuv[0]], [yuv[1], yuv[2]]].enumerated() {
            try fill(CVPixelBufferGetBaseAddressOfPlane(frame, plane), rows: CVPixelBufferGetHeightOfPlane(frame, plane),
                     bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(frame, plane), with: samples,
                     perRow: CVPixelBufferGetWidthOfPlane(frame, plane) * samples.count)
        }
        return frame
    }

    /// Red, green and blue at the middle.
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
        let bgra = bytes.contents().assumingMemoryBound(to: UInt8.self)
        return [Int(bgra[2]), Int(bgra[1]), Int(bgra[0])]
    }
}
