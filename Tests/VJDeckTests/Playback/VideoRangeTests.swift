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
            let (buffer, texture) = try XCTUnwrap(renderer.renderYUVAndGetTexture(
                from: frame, toDrawable: nil, viewSize: CGSize(width: 8, height: 8)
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

    /// The browser exports some pictures as decoded. They have the colors of the browser window, which
    /// are Chromium's for BT.709 video: gray 100 of a file is 111 there. Files keep theirs.
    func testABrowserFrameHasTheColorsOfTheBrowserWindow() throws {
        guard let renderer = MetalRenderer() else { throw XCTSkip("Metal device or shader library is unavailable") }
        func drawn(_ yuv: [Int], leased: Bool) throws -> [Int] {
            let frame = try makeFrame(formats[0], yuv)
            if leased { lease(frame) }
            let (buffer, texture) = try XCTUnwrap(renderer.renderYUVAndGetTexture(
                from: frame, toDrawable: nil, viewSize: CGSize(width: 8, height: 8)
            ))
            buffer.commit()
            return try pixel(of: texture, on: renderer.commandQueue)
        }
        for (luma, file, browser) in [(16, 0, 0), (32, 19, 18), (102, 100, 111), (178, 189, 197), (235, 255, 255)] {
            XCTAssertEqual(try drawn([luma, 128, 128], leased: false)[1], file, accuracy: 1, "file, luma \(luma)")
            XCTAssertEqual(try drawn([luma, 128, 128], leased: true)[1], browser, accuracy: 1, "browser, luma \(luma)")
        }
        // Red of BT.709 outside 0...1 in green and blue, which a power would make NaN.
        let red = try drawn([63, 102, 245], leased: true)
        XCTAssertEqual(red[0], 255)
        XCTAssertLessThan(red[1], 3)
        XCTAssertLessThan(red[2], 3)
    }

    /// The browser's own previews show the frame of the tab, whichever way it was exported.
    func testABrowserPreviewDrawsBothKindsOfFrame() throws {
        guard let renderer = MetalRenderer() else { throw XCTSkip("Metal device or shader library is unavailable") }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.framebufferOnly = false
        layer.drawableSize = CGSize(width: 8, height: 8)
        var rgb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &rgb)
        let gray = try XCTUnwrap(rgb)
        CVPixelBufferLockBaseAddress(gray, [])
        memset(CVPixelBufferGetBaseAddress(gray), 111, CVPixelBufferGetDataSize(gray))
        CVPixelBufferUnlockBaseAddress(gray, [])
        for frame in [gray, try makeFrame(formats[0], [102, 128, 128])] {
            lease(frame)
            guard let drawable = layer.nextDrawable() else { throw XCTSkip("No offscreen drawable") }
            XCTAssertTrue(renderer.render(pixelBuffer: frame, toDrawable: drawable, viewSize: layer.drawableSize))
            for channel in try pixel(of: drawable.texture, on: renderer.commandQueue) {
                XCTAssertEqual(channel, 111, accuracy: 1)
            }
        }
    }

    /// Repainting a frame shows whether it was converted again.
    func testTheDeckConvertsAPausedBrowserFrameOnce() throws {
        guard let renderer = MetalRenderer() else { throw XCTSkip("Metal device or shader library is unavailable") }
        func draw(_ frame: CVPixelBuffer) throws -> Int {
            let (buffer, texture) = try XCTUnwrap(renderer.renderYUVAndGetTexture(
                from: frame, toDrawable: nil, viewSize: CGSize(width: 8, height: 8)
            ))
            buffer.commit()
            return try pixel(of: texture, on: renderer.commandQueue)[1]
        }
        let frame = try makeFrame(formats[0], [235, 128, 128])
        XCTAssertEqual(try draw(frame), 255)
        paint(frame, luma: 16)
        XCTAssertEqual(try draw(frame), 0, "not a browser's: its buffer may hold another picture by now")

        lease(frame)
        XCTAssertEqual(try draw(frame), 0)
        paint(frame, luma: 235)
        XCTAssertEqual(try draw(frame), 0, "the same picture is not converted again")
        lease(frame)
        XCTAssertEqual(try draw(frame), 255, "the next picture, in the same buffer")
    }

    func testMasterConvertsAPausedBrowserFrameOnce() throws {
        guard let master = MasterMixerRenderer() else { throw XCTSkip("Metal device or shader library is unavailable") }
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let size = CGSize(width: 8, height: 8)
        @discardableResult
        func draw(_ frame: CVPixelBuffer) throws -> Int? {
            guard let (buffer, composite) = master.renderBlended(
                renderSessionID: session,
                frameA: MediaFrameSnapshot(pixelBuffer: frame, renderState: .identity, sourceID: nil),
                frameB: nil, targetTimestamp: 1, crossfade: 0, toDrawable: nil, viewSize: size
            ) else { return nil }
            buffer.commit()
            return try pixel(of: composite, on: buffer.commandQueue)[1]
        }
        let first = try makeFrame(formats[0], [235, 128, 128])
        lease(first)
        for _ in 0..<3 { XCTAssertEqual(try draw(first), 255) }
        XCTAssertEqual(master.conversionCount, 1)

        // Dropped after its conversion was encoded, in a buffer that never runs.
        let second = try makeFrame(formats[0], [16, 128, 128])
        lease(second)
        master.failingEncoderPassesForTesting = [.composite]
        XCTAssertNil(try draw(second))
        master.failingEncoderPassesForTesting = []
        XCTAssertEqual(try draw(second), 0)
        XCTAssertEqual(master.conversionCount, 3)
    }

    /// The decoder reuses a picture once it has its lease back, so neither renderer may keep it, nor
    /// give it back while its planes can still be read.
    func testAConvertedBrowserFrameGoesBackToItsDecoder() throws {
        guard let renderer = MetalRenderer() else { throw XCTSkip("Metal device or shader library is unavailable") }
        var released = false
        var planes: YUVPlanes?
        try autoreleasepool {
            let frame = try makeFrame(formats[0], [235, 128, 128])
            lease(frame) { released = true }
            planes = try XCTUnwrap(renderer.yuvPlanes(from: frame))
            let (buffer, _) = try XCTUnwrap(renderer.renderYUVAndGetTexture(
                from: frame, toDrawable: nil, viewSize: CGSize(width: 8, height: 8)
            ))
            buffer.commit()
            buffer.waitUntilCompleted()
        }
        XCTAssertNotNil(planes)
        XCTAssertFalse(released, "the planes hold it")
        planes = nil
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in released }, object: nil)
        wait(for: [returned], timeout: 5)
    }

    private func lease(_ frame: CVPixelBuffer, onReturn: @escaping () -> Void = {}) {
        CVBufferSetAttachment(frame, LeasedFrameTexture.leaseAttachmentKey, DeinitSignal(onReturn), .shouldNotPropagate)
    }

    private func paint(_ frame: CVPixelBuffer, luma: Int32) {
        CVPixelBufferLockBaseAddress(frame, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(frame, 0), luma,
               CVPixelBufferGetBytesPerRowOfPlane(frame, 0) * CVPixelBufferGetHeightOfPlane(frame, 0))
        CVPixelBufferUnlockBaseAddress(frame, [])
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
            // Opaque: `PictureAlphaTests` has what alpha does.
            try fill(CVPixelBufferGetBaseAddress(frame), rows: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(frame),
                     with: [1023] + yuv, perRow: 32)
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
