import CoreVideo
import Metal
import QuartzCore
import XCTest

final class DeckFXOutputTests: XCTestCase {
    private typealias Frame = PlayerViewModel.MediaFrameSnapshot
    private var renderer: MetalRenderer!
    private var output: DeckFXOutput!

    override func setUpWithError() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        renderer = try XCTUnwrap(MetalRenderer(commandQueue: MetalRenderer.deckCommandQueue))
        output = try DeckFXOutput(renderer: renderer)
    }

    private func frame(_ pixels: CVPixelBuffer) -> Frame {
        Frame(pixelBuffer: pixels, renderState: .identity, sourceID: nil, fxOutput: output)
    }

    private func command() throws -> MTLCommandBuffer {
        try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
    }

    private func encode(_ frame: Frame, at time: Double = 1) throws -> DeckFXOutput.Result {
        let cb = try command()
        let result = DeckFXOutput.encode(frame, at: time, into: cb).0
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertEqual(cb.status, .completed)
        return try XCTUnwrap(result)
    }

    func testEmptyAndBypassedChainsLeaveCommandBufferUntouched() throws {
        let input = frame(try pixels())
        let cb = try command()
        XCTAssertNil(DeckFXOutput.encode(input, at: 1, into: cb).0)
        output.setChain(FXChain([FXInstance(.invert, mix: 0), FXInstance(.invert, enabled: false)]))
        XCTAssertNil(DeckFXOutput.encode(input, at: 2, into: cb).0)
        XCTAssertEqual(cb.status, .notEnqueued)
    }

    func testTwoConsumersReuseUntilNewPixelBufferOrVersion() throws {
        let input = frame(try pixels())
        var chain = FXChain([FXInstance(.invert)])
        output.setChain(chain)
        let first = try encode(input)
        let cached = try encode(input, at: 20)
        XCTAssertTrue(cached.texture === first.texture)
        XCTAssertEqual(cached.revision, first.revision)
        chain.effects[0].mix = 0.5
        output.setChain(chain)
        XCTAssertEqual(try encode(input, at: 20).revision, first.revision + 1)
        XCTAssertEqual(try encode(frame(pixels()), at: 20).revision, first.revision + 2)
    }

    func testAnimatedChainReusesHalfFrameWithoutSlidingTheWindow() throws {
        var animated = FXDefinition.invert
        animated.animated = true
        output.setChain(FXChain([FXInstance(animated)]))
        let input = frame(try pixels())
        let first = try encode(input)
        XCTAssertEqual(try encode(input, at: 1.007).revision, first.revision)
        XCTAssertEqual(try encode(input, at: 1.010).revision, first.revision + 1)
        XCTAssertEqual(try encode(input, at: 1.009).revision, first.revision + 1)
    }

    func testMasterReservesTwoActiveDecksAndHandlesDuplicateRouting() throws {
        let other = try DeckFXOutput(renderer: renderer)
        let chain = FXChain([FXInstance(.invert)])
        output.setChain(chain)
        other.setChain(chain)
        let a = frame(try pixels())
        let b = Frame(pixelBuffer: try pixels(top: 120), renderState: .identity, sourceID: nil, fxOutput: other)
        let master = try XCTUnwrap(MasterMixerRenderer())
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let (cb, composite) = try XCTUnwrap(master.renderBlended(
            renderSessionID: session, frameA: a, frameB: b, targetTimestamp: 1,
            crossfade: 0.5, blendMode: 1, toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
        ))
        cb.commit()
        XCTAssertEqual(Int(try topBlue(composite)), 179, accuracy: 1)
        let reversed = try command()
        let (right, left) = DeckFXOutput.encode(b, a, at: 1, into: reversed)
        reversed.commit()
        XCTAssertEqual(left?.revision, 1)
        XCTAssertEqual(right?.revision, 1)
        XCTAssertFalse(left?.texture === right?.texture)
        let duplicate = try command()
        let (first, second) = DeckFXOutput.encode(a, a, at: 1, into: duplicate)
        duplicate.commit()
        duplicate.waitUntilCompleted()
        XCTAssertEqual(first?.revision, 1)
        XCTAssertTrue(first?.texture === second?.texture)
    }

    func testReservedOrderSurvivesReverseCommitsAndNextFrameReuse() throws {
        output.setChain(FXChain([FXInstance(.invert), FXInstance(.invert), FXInstance(.invert)]))
        let input = frame(try pixels())
        let producer = try command()
        let reader = try command()
        let next = try command()
        let first = DeckFXOutput.encode(input, at: 1, into: producer).0
        let cached = DeckFXOutput.encode(input, at: 1, into: reader).0
        XCTAssertEqual(first?.revision, cached?.revision)
        let readback = try readTopPixel(try XCTUnwrap(cached?.texture), into: reader)
        let replacement = DeckFXOutput.encode(frame(try pixels(top: 120)), at: 2, into: next).0
        XCTAssertTrue(replacement?.texture === first?.texture)
        next.commit()
        reader.commit()
        producer.commit()
        next.waitUntilCompleted()
        XCTAssertEqual(next.status, .completed)
        XCTAssertEqual(readback.contents().load(as: UInt8.self), 223)
    }

    func testSyphonFlipsBeforeInvertAndFrameSerialInvalidatesReusedTexture() throws {
        output.setChain(FXChain([FXInstance(.invert)]))
        let pb = try pixels()
        let source = try XCTUnwrap(renderer.texture(from: pb))
        var input = Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil,
                          syphonTexture: source, syphonFrameID: 1, fxOutput: output)
        let first = try encode(input)
        XCTAssertEqual(try topBlue(first.texture), 63) // 255 - bottom row (192)
        XCTAssertEqual(try encode(input).revision, first.revision)
        input.syphonFrameID += 1
        XCTAssertEqual(try encode(input).revision, first.revision + 1)
        XCTAssertEqual(try topBlue(encode(frame(pb)).texture), 223) // upright BGRA
    }

    func testNV12AndP010ConvertAtSourceSizeBeforeInvert() throws {
        output.setChain(FXChain([FXInstance(.invert)]))
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                       kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange] {
            let result = try encode(frame(pixels(format: format)))
            XCTAssertEqual(result.texture.width, 8)
            XCTAssertEqual(result.texture.height, 4)
            XCTAssertEqual(result.texture.pixelFormat, .bgra8Unorm)
            XCTAssertEqual(Int(try topBlue(result.texture)), 223, accuracy: 2)
        }
    }

    func testStillCacheTracksSourceTransformRotationAndDownstreamCanvasRevision() throws {
        let id = MediaRenderSourceID(owner: ObjectIdentifier(self), loadID: 1, revision: 1)
        let pb = try pixels()
        var state = MediaRenderState(transform: .identity, isStillImage: true, contentMode: .fill)
        func still(rotating: Bool = false) -> Frame {
            Frame(pixelBuffer: pb, renderState: state, sourceID: id, isRotating: rotating, fxOutput: output)
        }
        output.setChain(FXChain([FXInstance(.invert)]))
        let first = try encode(still())
        XCTAssertEqual(try encode(still(), at: 10).revision, first.revision)
        state.transform.zoomScale = 1.5
        let zoomed = try encode(still(), at: 10)
        XCTAssertNotEqual(still().sourceID(for: first), still().sourceID(for: zoomed))
        state.transform.rotationRadians = 0.1
        let rotating = try encode(still(rotating: true), at: 11)
        state.transform.rotationRadians = 0.101
        XCTAssertEqual(try encode(still(rotating: true), at: 11.001).revision, rotating.revision)
        state.transform.rotationRadians = 0.12
        XCTAssertEqual(try encode(still(rotating: true), at: 11.017).revision, rotating.revision + 1)
        let nextID = MediaRenderSourceID(owner: id.owner, loadID: 1, revision: 2)
        let next = Frame(pixelBuffer: pb, renderState: state, sourceID: nextID, fxOutput: output)
        XCTAssertEqual(try encode(next, at: 11.017).revision, rotating.revision + 2)
    }

    @MainActor
    func testMasterProducesUprightBrowserFXWhilePreviewIdleThenDeckReuses() throws {
        let player = PlayerViewModel()
        let tab = UUID()
        defer {
            player.cleanup()
            WebBrowserSharedFrameStore.shared.removeTab(tab)
        }
        XCTAssertTrue(player.connectBrowserInput(tabID: tab, title: "Test"))
        WebBrowserSharedFrameStore.shared.store(try pixels(), for: tab)
        XCTAssertNil(player.copyDeckFrame(at: 1, presentationTime: 1).fxOutput)
        player.setFXChain(FXChain([FXInstance(.invert)]))
        let input = player.copyDeckFrame(at: 1, presentationTime: 1)
        let master = try XCTUnwrap(MasterMixerRenderer())
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let (cb, composite) = try XCTUnwrap(master.renderBlended(
            renderSessionID: session, frameA: nil, frameB: input, targetTimestamp: 1,
            crossfade: 1, toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
        ))
        XCTAssertTrue(cb.commandQueue === player.renderer?.commandQueue)
        cb.commit()
        XCTAssertEqual(try topBlue(composite), 223)
        player.renderToLayer(layer, targetTimestamp: 1)
        XCTAssertEqual(try encode(input).revision, 1)
        player.setFXChain(FXChain())
        XCTAssertNil(player.copyDeckFrame(at: 2, presentationTime: 2).fxOutput)
    }

    func testMasterFXRunsAfterBlendAndOpacityOnEveryOutputPath() throws {
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let a = Frame(pixelBuffer: try pixels(), renderState: .identity, sourceID: nil)
        let b = Frame(pixelBuffer: try pixels(top: 120), renderState: .identity, sourceID: nil)
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 16, height: 8)
        let invert = FXChain([FXInstance(.invert)])
        func render(_ fade: Float, _ opacity: Float, _ chain: FXChain) throws -> UInt8 {
            let (cb, final) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: a, frameB: b, targetTimestamp: 1,
                crossfade: fade, blendMode: 1, opacity: opacity, fxChain: chain,
                toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            cb.commit()
            XCTAssertEqual(final.width, 16)
            XCTAssertEqual(final.height, 8)
            return try topBlue(final)
        }

        XCTAssertEqual(try render(0, 1, FXChain()), 32)
        XCTAssertEqual(try render(1, 1, FXChain([FXInstance(.invert, enabled: false)])), 120)
        XCTAssertEqual(master.fxEncoderCount, 0)
        XCTAssertEqual(master.conversionCount, 2)
        XCTAssertEqual(try render(0, 1, invert), 223)
        XCTAssertEqual(try render(1, 1, invert), 135)
        XCTAssertEqual(try render(0.5, 1, invert), 179)
        XCTAssertEqual(try render(0.5, 0.5, invert), 217)
        XCTAssertEqual(try render(0, 0.5, invert), 239)
        XCTAssertEqual(try render(0.5, 0, invert), 255)
        XCTAssertEqual(master.fxEncoderCount, 6)
        XCTAssertEqual(master.conversionCount, 9)
    }

    func testMasterSkipsFXOnHiddenDecksAndBothWhenBlack() throws {
        output.setChain(FXChain([FXInstance(.invert)]))
        let hidden = frame(try pixels())
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)
        for fade: Float in [0, 1, 0.5] {
            let (cb, _) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: fade == 0 ? nil : hidden, frameB: fade == 1 ? nil : hidden,
                targetTimestamp: 1, crossfade: fade, opacity: fade == 0.5 ? 0 : 0.5,
                toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            XCTAssertEqual(cb.status, .notEnqueued)
            cb.commit()
            cb.waitUntilCompleted()
        }
        // The first visible request must still be the producer.
        XCTAssertEqual(try encode(hidden).revision, 1)
        XCTAssertEqual(master.conversionCount, 0)
    }

    // MARK: - GPU fixtures

    private func pixels(top: UInt8 = 32, format: OSType = kCVPixelFormatType_32BGRA) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]]
        CVPixelBufferCreate(nil, 8, 4, format, attributes as CFDictionary, &pb)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if format == kCVPixelFormatType_32BGRA {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            for y in 0..<4 {
                let row = (base + y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt32.self)
                for x in 0..<8 { row[x] = 0xff000000 | UInt32(y < 2 ? top : 192) }
            }
        } else {
            for plane in 0...1 {
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
                let value = plane == 0 ? top : 128
                for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                    let row = base + y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                    if format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange {
                        for x in 0..<8 { row.assumingMemoryBound(to: UInt16.self)[x] = UInt16(value) << 8 }
                    } else {
                        memset(row, Int32(value), 8)
                    }
                }
            }
        }
        return buffer
    }

    private func readTopPixel(_ texture: MTLTexture, into cb: MTLCommandBuffer) throws -> MTLBuffer {
        let bytes = try XCTUnwrap(renderer.device.makeBuffer(length: 256, options: .storageModeShared))
        let blit = try XCTUnwrap(cb.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: bytes, destinationOffset: 0,
                  destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        blit.endEncoding()
        return bytes
    }

    private func topBlue(_ texture: MTLTexture) throws -> UInt8 {
        let cb = try command()
        let bytes = try readTopPixel(texture, into: cb)
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertEqual(cb.status, .completed)
        return bytes.contents().load(as: UInt8.self)
    }
}
