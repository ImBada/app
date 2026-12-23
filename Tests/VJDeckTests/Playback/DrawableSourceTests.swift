import CoreVideo
import Metal
import QuartzCore
import XCTest

final class DrawableSourceTests: XCTestCase {
    private func layer(width: Int = 16) throws -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        layer.drawableSize = CGSize(width: width, height: 8)
        return layer
    }

    /// A window that gets covered: while `covered`, its layer's `nextDrawable` blocks.
    private final class Window: @unchecked Sendable {
        private let condition = NSCondition()
        private var covered = false
        private(set) var requests = 0

        func setCovered(_ value: Bool) {
            condition.lock()
            covered = value
            condition.broadcast()
            condition.unlock()
        }

        func nextDrawable(of layer: CAMetalLayer) -> CAMetalDrawable? {
            condition.lock()
            requests += 1
            while covered { condition.wait() }
            condition.unlock()
            return layer.nextDrawable()
        }
    }

    /// Renders until a drawable comes.
    private func firstDrawable(_ source: DrawableSource, _ layer: CAMetalLayer) -> CAMetalDrawable? {
        let deadline = Date(timeIntervalSinceNow: 10)
        while Date() < deadline {
            if let drawable = source.next(from: layer, publishing: true) { return drawable }
        }
        return nil
    }

    func testAPublishingRendererGoesOnWhileItsWindowIsCovered() throws {
        let layer = try layer()
        let window = Window()
        let source = DrawableSource(request: window.nextDrawable)
        XCTAssertNotNil(firstDrawable(source, layer))
        window.setCovered(true)
        let requests = window.requests
        // Blocked for good here: every call returning shows that none waits for the drawable.
        for _ in 0..<10 { XCTAssertNil(source.next(from: layer, publishing: true)) }
        window.setCovered(false)
        XCTAssertNotNil(firstDrawable(source, layer), "drawn in the window again")
        XCTAssertEqual(window.requests, requests + 1, "with the one drawable asked for meanwhile")
    }

    func testAWindowAloneWaitsForItsDrawable() throws {
        let layer = try layer()
        let window = Window()
        let source = DrawableSource(request: window.nextDrawable)
        window.setCovered(true)
        XCTAssertNil(source.next(from: layer, publishing: true))
        // The receiver left while the request still waits.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { window.setCovered(false) }
        XCTAssertNotNil(source.next(from: layer, publishing: false))
        XCTAssertEqual(window.requests, 1, "never two requests at once")
        XCTAssertNotNil(source.next(from: layer, publishing: false))
        XCTAssertEqual(window.requests, 2)
    }

    /// A drawable that came after its frame gave up can be older than a resize.
    func testALateDrawableOfAnOldSizeIsDropped() throws {
        let layer = try layer()
        let window = Window()
        let source = DrawableSource(request: window.nextDrawable)
        window.setCovered(true)
        XCTAssertNil(source.next(from: layer, publishing: true))
        window.setCovered(false)
        Thread.sleep(forTimeInterval: 0.3)
        layer.drawableSize = CGSize(width: 32, height: 8)
        XCTAssertEqual(firstDrawable(source, layer)?.texture.width, 32)
    }

    /// The deck view stops drawing an empty deck once its window shows it empty, so it must know
    /// when a covered window missed that frame.
    @MainActor
    func testADeckTellsWhetherItsWindowGotTheFrame() throws {
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        let layer = try layer()
        layer.device = try XCTUnwrap(deck.renderer).device
        XCTAssertFalse(deck.renderToLayer(layer, targetTimestamp: 1, drawables: DrawableSource(request: { _ in nil })))
        XCTAssertTrue(deck.renderToLayer(layer, targetTimestamp: 2))
    }

    /// Without drawables nothing else holds the renderer back when the GPU is behind.
    func testWindowlessFramesWaitForTheGPU() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let gate = try XCTUnwrap(device.makeSharedEvent())
        let source = DrawableSource()
        var buffers: [MTLCommandBuffer] = []
        for _ in 0..<DrawableSource.maxWindowlessFrames {
            XCTAssertTrue(source.takesWindowlessFrame)
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            buffer.encodeWaitForEvent(gate, value: 1)
            source.trackWindowlessFrame(buffer)
            buffer.commit()
            buffers.append(buffer)
        }
        XCTAssertFalse(source.takesWindowlessFrame)
        gate.signaledValue = 1
        buffers.forEach { $0.waitUntilCompleted() }
        XCTAssertTrue(source.takesWindowlessFrame)
    }

    /// A frame for Syphon alone is the picture a window's frame is.
    func testFramesWithoutADrawableDrawTheSamePicture() throws {
        let renderer = try XCTUnwrap(MetalRenderer())
        let layer = try layer()
        layer.device = renderer.device
        layer.framebufferOnly = false
        func plane(_ format: MTLPixelFormat, _ width: Int, _ height: Int, _ bytes: [UInt8]) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                      height: height, mipmapped: false)
            let texture = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes,
                            bytesPerRow: bytes.count / height)
            return texture
        }
        func pixels(_ texture: MTLTexture) throws -> [UInt8] {
            let length = texture.width * texture.height * 4
            let copy = try XCTUnwrap(renderer.device.makeBuffer(length: length, options: .storageModeShared))
            let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
            let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: copy,
                      destinationOffset: 0, destinationBytesPerRow: texture.width * 4, destinationBytesPerImage: length)
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            return Array(UnsafeRawBufferPointer(start: copy.contents(), count: length))
        }
        var created: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferMetalCompatibilityKey: true]
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attributes as CFDictionary, &created)
        let frame = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(frame, [])
        for (plane, bytes) in [(0..<16).map { UInt8(40 + $0 * 10) }, [90, 160, 120, 130, 200, 60, 128, 128]].enumerated() {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, plane))
            for row in 0..<bytes.count / 4 {
                memcpy(base + row * CVPixelBufferGetBytesPerRowOfPlane(frame, plane), Array(bytes[row * 4..<row * 4 + 4]), 4)
            }
        }
        CVPixelBufferUnlockBaseAddress(frame, [])
        let planes = try XCTUnwrap(renderer.yuvPlanes(from: frame))
        let still = try plane(.bgra8Unorm, 4, 4, (0..<64).map { UInt8($0 * 3) })
        let source = MediaRenderSourceID(owner: ObjectIdentifier(self), loadID: 1, revision: 0)

        var results: [[[UInt8]]] = []
        for drawable in [try XCTUnwrap(layer.nextDrawable()), nil] {
            let (yuvBuffer, yuv) = try XCTUnwrap(renderer.renderYUVAndGetTexture(
                planes: planes, toDrawable: drawable, viewSize: layer.drawableSize))
            yuvBuffer.commit()
            renderer.releaseStillImageResources()
            let next = drawable == nil ? nil : try XCTUnwrap(layer.nextDrawable())
            let (stillBuffer, canvas) = try XCTUnwrap(renderer.renderStillImageAndGetTexture(
                texture: still, toDrawable: next, viewSize: layer.drawableSize, transform: .identity, sourceID: source))
            stillBuffer.commit()
            results.append([try pixels(yuv), try pixels(canvas)])
        }
        XCTAssertEqual(results[0], results[1])
        XCTAssertNotNil(renderer.renderAndGetCommandBuffer(texture: still, toDrawable: nil, viewSize: layer.drawableSize))
    }
}
