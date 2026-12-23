import CoreVideo
import Metal
import QuartzCore
import XCTest

/// Black, white and red of a decoded frame are drawn as such, whichever range and depth it has.
final class VideoRangeTests: XCTestCase {
    /// Y, Cb and Cr of black, white and BT.709 red.
    private let samples: [(format: OSType, black: [Int], white: [Int], red: [Int])] = [
        (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [16, 128, 128], [235, 128, 128], [63, 102, 240]),
        (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [0, 128, 128], [255, 128, 128], [54, 99, 255]),
        (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, [64, 512, 512], [940, 512, 512], [250, 409, 960]),
        (kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, [0, 512, 512], [1023, 512, 512], [217, 395, 1023]),
    ]

    func testTheDeckDrawsTheWholeRange() throws {
        guard let renderer = MetalRenderer() else { throw XCTSkip("Metal device or shader library is unavailable") }
        try checkEveryFormat { frame in
            let planes = try XCTUnwrap(renderer.texturesNV12(from: frame))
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

    private func checkEveryFormat(_ draw: (CVPixelBuffer) throws -> [Int]) throws {
        for sample in samples {
            for (name, yuv, rgb) in [("black", sample.black, [0, 0, 0]), ("white", sample.white, [255, 255, 255]),
                                     ("red", sample.red, [255, 0, 0])] {
                let drawn = try draw(makeFrame(sample.format, yuv))
                for channel in 0..<3 {
                    XCTAssertEqual(drawn[channel], rgb[channel], accuracy: 2, "\(name) of format \(sample.format): \(drawn)")
                }
            }
        }
    }

    private func makeFrame(_ format: OSType, _ yuv: [Int]) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferMetalCompatibilityKey: true]
        var created: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 8, 8, format, attributes as CFDictionary, &created), kCVReturnSuccess)
        let frame = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let isTenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, plane))
            for y in 0..<CVPixelBufferGetHeightOfPlane(frame, plane) {
                let row = base + y * CVPixelBufferGetBytesPerRowOfPlane(frame, plane)
                for x in 0..<8 {
                    let value = plane == 0 ? yuv[0] : yuv[1 + x % 2]
                    if isTenBit {
                        row.assumingMemoryBound(to: UInt16.self)[x] = UInt16(value << 6)
                    } else {
                        row.assumingMemoryBound(to: UInt8.self)[x] = UInt8(value)
                    }
                }
            }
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
