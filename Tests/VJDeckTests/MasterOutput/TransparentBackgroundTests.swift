import CoreVideo
import Metal
import QuartzCore
import Synchronization
import XCTest

/// The background setting: what the decks and Master have where nothing shows, in their Syphon
/// outputs, the app's windows and the fullscreen output.
final class TransparentBackgroundTests: XCTestCase {
    private typealias Frame = MediaFrameSnapshot
    private let clear: [UInt8] = [0, 0, 0, 0]
    private let black: [UInt8] = [0, 0, 0, 255]
    private let red: [UInt8] = [0, 0, 255, 255]
    private let blue: [UInt8] = [255, 0, 0, 255]
    private let white: [UInt8] = [255, 255, 255, 255]
    /// Red at half alpha, premultiplied.
    private let halfRed: [UInt8] = [0, 0, 128, 128]
    private var renderer: MetalRenderer!
    private var master: MasterMixerRenderer!
    private var session: UInt64 = 0

    override func setUpWithError() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        renderer = try XCTUnwrap(MetalRenderer(commandQueue: MetalRenderer.deckCommandQueue))
        master = try XCTUnwrap(MasterMixerRenderer())
        _ = try FXPipelines.shared(device: renderer.device)
        session = master.activate()
    }

    override func tearDown() {
        master?.deactivate(renderSessionID: session)
        master = nil
        renderer = nil
    }

    // MARK: Pictures

    private struct Pixels: Equatable {
        let width: Int
        let bytes: [UInt8]
        subscript(x: Int, y: Int) -> [UInt8] { Array(bytes[(y * width + x) * 4..<(y * width + x) * 4 + 4]) }
        /// As a screen shows it.
        var colors: [UInt8] { bytes.enumerated().filter { $0.offset % 4 != 3 }.map(\.element) }
        var alphas: [UInt8] { stride(from: 3, to: bytes.count, by: 4).map { bytes[$0] } }
    }

    /// A picture whose left half is `left` and right half `right`.
    private func pixelBuffer(_ left: [UInt8], _ right: [UInt8]? = nil, width: Int = 4, height: Int = 4) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let color = x < width / 2 ? left : right ?? left
                for c in 0..<4 { base[y * CVPixelBufferGetBytesPerRow(buffer) + x * 4 + c] = color[c] }
            }
        }
        return buffer
    }

    /// Video without alpha: whatever its fourth byte is, it is opaque.
    private func video(_ left: [UInt8], _ right: [UInt8]? = nil, width: Int = 4, fx: DeckFXOutput? = nil) throws -> Frame {
        let opaque = { (color: [UInt8]) in Array(color.prefix(3)) + [0] }
        return Frame(pixelBuffer: try pixelBuffer(opaque(left), right.map(opaque), width: width),
                     renderState: .identity, sourceID: nil, fxOutput: fx)
    }

    private func still(_ left: [UInt8], _ right: [UInt8]? = nil, revision: Int = 1, fx: DeckFXOutput? = nil) throws -> Frame {
        Frame(pixelBuffer: try pixelBuffer(left, right),
              renderState: MediaRenderState(transform: .identity, isStillImage: true, contentMode: .fit),
              sourceID: MediaRenderSourceID(owner: ObjectIdentifier(self), loadID: 1, revision: revision), fxOutput: fx)
    }

    /// Half white video, as FFmpeg or VideoToolbox decodes it from a file with alpha.
    private func videoWithAlpha(fx: DeckFXOutput? = nil) throws -> Frame {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_4444AYpCbCr16,
                            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        for y in 0..<4 {
            let row = (base + y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt16.self)
            for x in 0..<4 {
                for (c, sample) in [0x8000, 940 << 6, 512 << 6, 512 << 6].enumerated() { row[x * 4 + c] = UInt16(sample) }
            }
        }
        return Frame(pixelBuffer: buffer, renderState: .identity, sourceID: nil, fxOutput: fx)
    }

    private func effects(_ effects: [FXInstance], on background: OutputBackground) -> DeckFXOutput {
        let output = DeckFXOutput(renderer: renderer)
        output.setKeepsSourceAlpha(background == .transparent)
        output.setChain(FXChain(effects))
        return output
    }

    // MARK: Reading

    /// Copies into shared memory: CI's GPU cannot read private textures.
    private func copy(_ texture: MTLTexture, in buffer: MTLCommandBuffer) throws -> () -> Pixels {
        let row = texture.width * 4
        let bytes = try XCTUnwrap(texture.device.makeBuffer(length: row * texture.height, options: .storageModeShared))
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: bytes, destinationOffset: 0,
                  destinationBytesPerRow: row, destinationBytesPerImage: bytes.length)
        blit.endEncoding()
        let width = texture.width
        return { Pixels(width: width, bytes: Array(UnsafeRawBufferPointer(start: bytes.contents(), count: bytes.length))) }
    }

    private func read(_ texture: MTLTexture) throws -> Pixels {
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        let pixels = try copy(texture, in: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        return pixels()
    }

    private func drawable(width: Int, height: Int) throws -> CAMetalDrawable {
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.drawableSize = CGSize(width: width, height: height)
        guard let drawable = layer.nextDrawable() else { throw XCTSkip("No offscreen drawable") }
        return drawable
    }

    /// Master's frame, 8 × 4: a 4 × 4 picture has two empty columns at each side.
    private func render(_ a: Frame?, _ b: Frame? = nil, on background: OutputBackground, crossfade: Float = 0,
                        mode: MasterBlendMode = .crossfade, opacity: Float = 1, chain: FXChain? = nil,
                        layers: [Int: Frame] = [:], stack: MasterLayerStack? = nil, time: Double = 1,
                        toDrawable drawable: CAMetalDrawable? = nil, showsCheckerboard: Bool = false) throws -> Pixels {
        let (buffer, texture) = try XCTUnwrap(master.renderBlended(
            renderSessionID: session, frameA: a, frameB: b, targetTimestamp: time, crossfade: crossfade,
            blendMode: mode.rawValue, opacity: opacity, fxChain: chain, toDrawable: drawable,
            viewSize: CGSize(width: drawable?.texture.width ?? 8, height: drawable?.texture.height ?? 4),
            background: background, showsCheckerboard: showsCheckerboard, layerStack: stack, layerFrames: layers
        ))
        let pixels = try copy(texture, in: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        return pixels()
    }

    private func assertPixel(_ actual: [UInt8], _ expected: [UInt8], _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        for c in 0..<4 where abs(Int(actual[c]) - Int(expected[c])) > 2 {
            return XCTFail("\(message) \(actual) is not \(expected)", file: file, line: line)
        }
    }

    // MARK: Master

    func testMasterIsTransparentWhereNothingShows() throws {
        let picture = try video(red)
        let shown = try render(picture, on: .transparent)
        assertPixel(shown[0, 1], clear, "beside the picture")
        assertPixel(shown[4, 1], red)
        let onBlack = try render(picture, on: .black)
        assertPixel(onBlack[0, 1], black, "beside the picture")
        assertPixel(onBlack[4, 1], red)

        // Fading out leaves nothing, on either side of the fader and between.
        for (a, b, crossfade) in [(picture, nil, Float(0)), (nil, picture, 1)] as [(Frame?, Frame?, Float)] {
            let faded = try render(a, b, on: .transparent, crossfade: crossfade, opacity: 0.5)
            assertPixel(faded[4, 1], halfRed, "Master at half")
            assertPixel(faded[0, 1], clear, "Master at half")
            XCTAssertEqual(Set(try render(a, b, on: .transparent, crossfade: crossfade, opacity: 0).bytes), [0])
            XCTAssertEqual(Set(try render(a, b, on: .black, crossfade: crossfade, opacity: 0).alphas), [255])
        }
        assertPixel(try render(picture, nil, on: .transparent, crossfade: 0.5)[4, 1], halfRed, "half way to an empty deck")
        XCTAssertEqual(Set(try render(nil, on: .transparent).bytes), [0], "two empty decks")
        XCTAssertEqual(Set(try render(picture, on: .transparent, crossfade: 1).bytes), [0], "only the other deck has a picture")
        assertPixel(try render(nil, on: .black)[4, 1], black, "two empty decks")
    }

    func testAKeyerLeavesHoles() throws {
        let keyer = [FXInstance(.lumaKey)]
        for background in OutputBackground.allCases {
            let keyed = try video(black, white, width: 8, fx: effects(keyer, on: background))
            let nothing = background == .transparent ? clear : black
            let alone = try render(keyed, on: background)
            assertPixel(alone[1, 1], nothing, "\(background)")
            assertPixel(alone[6, 1], white, "\(background)")
            let over = try render(keyed, video(blue), on: background)
            assertPixel(over[0, 1], nothing, "beside both, \(background)")
            assertPixel(over[2, 1], blue, "the other deck, \(background)")
            assertPixel(over[6, 1], white, "\(background)")
        }
    }

    /// Whatever the background, a screen shows the same: transparent is what black would have shown.
    func testBothBackgroundsLookTheSameOnBlack() throws {
        let keyer = effects([FXInstance(.lumaKey)], on: .black)
        let pairs: [(String, Frame?, Frame?)] = [
            ("two videos", try video(red, blue, width: 8), try video(white, black, width: 8)),
            ("bars at one side", try video(red, blue), try video(white, black, width: 8)),
            ("bars at both", try video(red, blue), try video(white)),
            ("nothing in B", try video(red, blue), nil),
            ("nothing in A", nil, try video(red, blue)),
            ("a keyer", try video(black, white, width: 8, fx: keyer), try video(blue, red)),
        ]
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.addRegularLayer(name: "Below", source: .deck(3))
        for (name, a, b) in pairs {
            for mode in MasterBlendMode.allCases {
                for crossfade in [Float(0), 0.4, 1] {
                    for (opacity, stack) in [(Float(1), nil), (0.5, nil), (0.5, stack)] as [(Float, MasterLayerStack?)] {
                        if stack != nil && crossfade != 0.4 { continue }
                        let layers = stack == nil ? [:] : [3: try video(blue)]
                        let (onBlack, transparent) = (
                            try render(a, b, on: .black, crossfade: crossfade, mode: mode, opacity: opacity, layers: layers, stack: stack),
                            try render(a, b, on: .transparent, crossfade: crossfade, mode: mode, opacity: opacity, layers: layers, stack: stack)
                        )
                        let what = "\(name), \(mode) at \(crossfade), opacity \(opacity), layers \(stack != nil)"
                        XCTAssertEqual(Set(onBlack.alphas), [255], what)
                        let difference = zip(onBlack.colors, transparent.colors).map { abs(Int($0) - Int($1)) }.max() ?? 0
                        XCTAssertLessThanOrEqual(difference, 2, what)
                        for x in 0..<8 {
                            let pixel = transparent[x, 1]
                            XCTAssertLessThanOrEqual(Int(pixel[0...2].max()!), Int(pixel[3]) + 1, "premultiplied: \(what)")
                        }
                    }
                }
            }
        }
    }

    /// Stills, Syphon frames and video with alpha are transparent themselves.
    func testAPictureKeepsItsOwnTransparency() throws {
        let texture = try XCTUnwrap(renderer.texture(from: pixelBuffer(clear, halfRed)))
        let syphon = Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: texture, syphonFrameID: 1)
        for (name, picture, right) in [("still", try still(clear, halfRed), halfRed), ("Syphon", syphon, halfRed),
                                       ("video", try videoWithAlpha(), [128, 128, 128, 128] as [UInt8])] {
            for opacity in [Float(1), 0.5] {
                let level = { (color: [UInt8]) in color.map { UInt8((Float($0) * opacity).rounded()) } }
                let shown = try render(picture, on: .transparent, opacity: opacity)
                assertPixel(shown[5, 1], level(right), "\(name) at \(opacity)")
                assertPixel(shown[0, 1], clear, "\(name) at \(opacity)")
                let onBlack = try render(picture, on: .black, opacity: opacity)
                XCTAssertEqual(Set(onBlack.alphas), [255], "\(name) at \(opacity)")
                XCTAssertLessThanOrEqual(zip(shown.colors, onBlack.colors).map { abs(Int($0) - Int($1)) }.max()!, 2, name)
            }
            // As a layer it shows what is below, on either background.
            var stack = MasterLayerStack(isEnabled: true)
            _ = stack.addRegularLayer(name: "Below", source: .deck(3))
            for background in OutputBackground.allCases {
                let layered = try render(picture, on: background, layers: [3: video(blue)], stack: stack)
                assertPixel(layered[5, 1], [right[0] + 127, right[1], right[2], 255], "\(name) over a layer, \(background)")
            }
        }
    }

    /// Master goes on without a deck whose frame cannot be converted.
    func testADeckThatCannotBeConvertedShowsNothing() throws {
        let texture = try XCTUnwrap(renderer.texture(from: pixelBuffer(blue)))
        let other = Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: texture, syphonFrameID: 1)
        for deck in [try video(red), try still(red)] {
            master.failsInputConversionForTesting = true
            assertPixel(try render(deck, other, on: .transparent)[4, 1], clear)
            assertPixel(try render(deck, other, on: .transparent, crossfade: 0.5)[4, 1], [128, 0, 0, 128])
            assertPixel(try render(deck, other, on: .transparent, crossfade: 1)[4, 1], blue)
            assertPixel(try render(deck, other, on: .black)[4, 1], black)
            master.failsInputConversionForTesting = false
            assertPixel(try render(deck, other, on: .transparent)[4, 1], red)
        }
    }

    /// A still's canvas can be large: it goes with the still, and while Master is faded out.
    func testASideWithoutAPictureKeepsNoCanvas() throws {
        let (a, b) = (try still(red), try still(blue, revision: 2))
        for background in OutputBackground.allCases {
            _ = try render(a, b, on: background, crossfade: 0.5)
            XCTAssertEqual(master.heldStillCanvasCount, 2, "\(background)")
            _ = try render(nil, b, on: background, crossfade: 0.5)
            XCTAssertEqual(master.heldStillCanvasCount, 1, "\(background)")
            _ = try render(a, b, on: background, crossfade: 0.5, opacity: 0)
            XCTAssertEqual(master.heldStillCanvasCount, 0, "\(background)")
            _ = try render(a, b, on: background, crossfade: 0.5)
            _ = try render(nil, nil, on: background, crossfade: 0.5)
            XCTAssertEqual(master.heldStillCanvasCount, 0, "\(background)")
        }
    }

    /// Master's effects run on the frame with its transparency, or on the black one.
    func testMastersEffectsLeaveTheTransparentPartsAlone() throws {
        let chain = FXChain([FXInstance(.invert)])
        let picture = try video(red)
        let shown = try render(picture, on: .transparent, chain: chain)
        assertPixel(shown[0, 1], clear)
        assertPixel(shown[4, 1], [255, 255, 0, 255])
        assertPixel(try render(picture, on: .black, chain: chain)[0, 1], white)
        // With black, a keyer in Master's own chain is the one thing that leaves holes in its
        // texture. What is published covers them.
        let (buffer, texture) = try XCTUnwrap(master.renderBlended(
            renderSessionID: session, frameA: picture, frameB: nil, targetTimestamp: 2, crossfade: 0,
            fxChain: FXChain([FXInstance(.lumaKey)]), toDrawable: nil, viewSize: CGSize(width: 8, height: 4)
        ))
        buffer.commit()
        XCTAssertEqual(try read(texture)[0, 1], clear)
        XCTAssertEqual(try sampled(XCTUnwrap(MetalRenderer.opaqueView(of: texture)))[0, 1], black)
    }

    /// What a shader reads of `texture`, which a blit does not tell.
    private func sampled(_ texture: MTLTexture) throws -> Pixels {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: texture.width,
                                                                  height: texture.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        let target = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        let encoder = try XCTUnwrap(buffer.makeRenderCommandEncoder(descriptor: pass))
        renderer.encodeRender(encoder: encoder, texture: texture, viewSize: CGSize(width: texture.width, height: texture.height))
        encoder.endEncoding()
        buffer.commit()
        return try read(target)
    }

    // MARK: A deck's effects

    func testADecksEffectsRunOnThePicturesAlpha() throws {
        func encode(_ frame: Frame, at time: Double) throws -> Pixels {
            let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
            let result = try XCTUnwrap(DeckFXOutput.encode(frame, at: time, into: buffer).0)
            let pixels = try copy(result.texture, in: buffer)
            buffer.commit()
            buffer.waitUntilCompleted()
            return pixels()
        }
        let fx = effects([FXInstance(.invert)], on: .transparent)
        let picture = try still(clear, red, fx: fx)
        let shown = try encode(picture, at: 1)
        assertPixel(shown[0, 1], clear)
        assertPixel(shown[3, 1], [255, 255, 0, 255])
        // Master Layers takes the same result: one chain run for every view.
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.addRegularLayer(name: "Below", source: .deck(3))
        let layered = try render(picture, on: .transparent, layers: [3: video(blue)], stack: stack)
        assertPixel(layered[2, 1], blue)
        XCTAssertFalse(fx.hasAlphaLane)
        // The setting counts from the next frame on, also for a picture that stays the same.
        fx.setKeepsSourceAlpha(false)
        assertPixel(try encode(picture, at: 1)[0, 1], white, "black, inverted")
        fx.setKeepsSourceAlpha(true)
        assertPixel(try encode(picture, at: 1)[0, 1], clear)
        // Video with alpha, converted on its way in, and video without.
        assertPixel(try encode(videoWithAlpha(fx: fx), at: 2)[0, 1], [0, 0, 0, 128])
        assertPixel(try encode(video(black, fx: fx), at: 3)[0, 1], white)
    }

    // MARK: Windows and screens

    private let darkSquare: [UInt8] = [19, 19, 19, 255]
    private let lightSquare: [UInt8] = [33, 33, 33, 255]

    func testMastersPreviewShowsACheckerboardAndTheFullscreenOutputBlack() throws {
        let picture = try still(clear, halfRed)
        // 720 rows have 30 squares of 24.
        let preview = try drawable(width: 1280, height: 720)
        _ = try render(picture, on: .transparent, toDrawable: preview, showsCheckerboard: true)
        let window = try read(preview.texture)
        assertPixel(window[8, 8], darkSquare)
        assertPixel(window[36, 8], lightSquare)
        assertPixel(window[36, 36], darkSquare)
        // Half red over a square: x 820 is in the picture's right half.
        assertPixel(window[820, 8], [10, 10, 138, 255])

        let output = try drawable(width: 1280, height: 720)
        _ = try render(picture, on: .transparent, toDrawable: output)
        let screen = try read(output.texture)
        XCTAssertEqual(Array(screen[8, 8].prefix(3)), [0, 0, 0])
        XCTAssertEqual(Array(screen[36, 8].prefix(3)), [0, 0, 0])
        assertPixel(Array(screen[820, 8].prefix(3)) + [0], [0, 0, 128, 0])
    }

    func testADecksViewShowsACheckerboard() throws {
        let gray: [UInt8] = [13, 13, 13, 255]
        func view(_ draw: (CAMetalDrawable, CGSize) throws -> MTLCommandBuffer?) throws -> Pixels {
            let drawable = try drawable(width: 128, height: 64)
            if let buffer = try draw(drawable, CGSize(width: 128, height: 64)) { buffer.commit() }
            return try read(drawable.texture)
        }
        for background in OutputBackground.allCases {
            let (dark, light) = background == .transparent ? (darkSquare, lightSquare) : (gray, gray)
            let empty = try view { drawable, _ in renderer.clearDrawable(drawable, background: background); return nil }
            assertPixel(empty[8, 8], dark, "empty, \(background)")
            assertPixel(empty[24, 8], light, "empty, \(background)")

            // The picture is in the middle 64 columns, its left half transparent.
            let texture = try XCTUnwrap(renderer.texture(from: pixelBuffer(clear, halfRed, width: 64, height: 64)))
            let shown = try view { drawable, size in
                renderer.renderAndGetCommandBuffer(texture: texture, toDrawable: drawable, viewSize: size, background: background)
            }
            assertPixel(shown[8, 8], dark, "beside, \(background)")
            assertPixel(Array(shown[40, 8].prefix(3)) + [255], background == .transparent ? dark : black, "through, \(background)")
            assertPixel(Array(shown[72, 8].prefix(3)) + [255], background == .transparent ? [10, 10, 138, 255] : [0, 0, 128, 255],
                        "half through, \(background)")

            // Video straight from its planes, with and without alpha.
            let pixels = try XCTUnwrap(videoWithAlpha().pixelBuffer)
            let planes = try XCTUnwrap(renderer.yuvPlanes(from: pixels))
            let decoded = try view { drawable, size in
                renderer.renderYUV(planes: planes, toDrawable: drawable, viewSize: size, background: background)
            }
            assertPixel(decoded[8, 8], dark, "beside, \(background)")
            let level: UInt8 = background == .transparent ? 138 : 128
            assertPixel(Array(decoded[72, 8].prefix(3)) + [255], [level, level, level, 255], "\(background)")
        }
    }

    // MARK: Syphon

    /// What an app that receives a Syphon output gets.
    @MainActor
    private final class Receiver {
        let client: SyphonMetalClient
        private let deck: PlayerViewModel?
        private let layer = CAMetalLayer()
        private var time = 1.0

        convenience init(_ deck: PlayerViewModel, device: MTLDevice) throws {
            try self.init(XCTUnwrap(deck.syphonService), drawing: deck, device: device)
        }

        /// Without `deck`, something else draws.
        init(_ service: SyphonOutputService, drawing deck: PlayerViewModel? = nil, device: MTLDevice) throws {
            self.deck = deck
            layer.device = device
            layer.drawableSize = CGSize(width: 64, height: 36)
            let box = Box()
            client = SyphonMetalClient(serverDescription: try XCTUnwrap(service.serverDescription), device: device,
                                       options: nil, newFrameHandler: { _ in box.count.withLock { $0 += 1 } })
            self.box = box
            wait("connected") { service.hasClients }
        }

        private final class Box: Sendable { let count = Mutex(0) }
        private let box: Box

        func wait(_ what: String, until isDone: () -> Bool) {
            let limit = Date().addingTimeInterval(10)
            while !isDone(), Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertTrue(isDone(), what)
        }

        /// Draws the deck's next frame, and waits for it to arrive.
        func next(_ what: String) throws -> MTLTexture {
            let before = box.count.withLock { $0 }
            draw()
            wait(what) { box.count.withLock { $0 } > before }
            return try XCTUnwrap(client.newFrameImage())
        }

        func draw() {
            time += 0.1
            deck?.frameOutput.renderToLayer(layer, targetTimestamp: time)
        }

        func sendsNothingMore() -> Bool {
            let before = box.count.withLock { $0 }
            for _ in 0..<5 { draw() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            return box.count.withLock { $0 } == before
        }
    }

    @MainActor
    func testADeckSendsItsBackground() throws {
        let deck = PlayerViewModel()
        let receiver = try Receiver(deck, device: renderer.device)
        // A Syphon input: red over blue, both half transparent, the way up that Syphon has frames.
        let server = SyphonMetalServer(name: "Test input", device: renderer.device, options: nil)
        let input = SyphonMetalClient(serverDescription: server.serverDescription, device: renderer.device,
                                      options: nil, newFrameHandler: nil)
        defer {
            receiver.client.stop()
            deck.cleanup()
            server.stop()
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 4, height: 4, mipmapped: false)
        let source = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
        source.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0,
                       withBytes: Array(repeating: halfRed, count: 8).flatMap { $0 }
                           + Array(repeating: [128, 0, 0, 128] as [UInt8], count: 8).flatMap { $0 }, bytesPerRow: 16)
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        server.publishFrameTexture(source, on: buffer, imageRegion: NSRect(x: 0, y: 0, width: 4, height: 4), flipped: true)
        buffer.commit()
        buffer.waitUntilCompleted()
        receiver.wait("the input has a frame") { input.newFrameImage() != nil }

        let asReceived = try read(XCTUnwrap(input.newFrameImage()))
        XCTAssertNotEqual(asReceived[0, 0], asReceived[0, 3])
        deck.frameOutput.connectSyphonInput(input)
        for background in OutputBackground.allCases {
            deck.frameOutput.setBackground(background)
            let sent = try read(receiver.next("Syphon input, \(background)"))
            XCTAssertEqual(sent.colors, asReceived.colors, "\(background)")
            XCTAssertEqual(Set(sent.alphas), [background == .transparent ? 128 : 255], "\(background)")
        }

        // A picture without alpha is opaque, whatever its fourth byte is.
        deck.frameOutput.disconnectSyphonInput()
        let tab = UUID()
        defer { WebBrowserSharedFrameStore.shared.removeTab(tab) }
        XCTAssertTrue(deck.connectBrowserInput(tabID: tab, title: "Test"))
        WebBrowserSharedFrameStore.shared.store(try XCTUnwrap(video(red).pixelBuffer), for: tab)
        for background in OutputBackground.allCases {
            deck.frameOutput.setBackground(background)
            XCTAssertEqual(try read(receiver.next("opaque, \(background)"))[1, 1], red, "\(background)")
        }
        // Video with alpha, and the holes of a keyer.
        WebBrowserSharedFrameStore.shared.store(try XCTUnwrap(videoWithAlpha().pixelBuffer), for: tab)
        for background in OutputBackground.allCases {
            deck.frameOutput.setBackground(background)
            let sent = try read(receiver.next("video with alpha, \(background)"))
            assertPixel(sent[1, 1], [128, 128, 128, background == .transparent ? 128 : 255], "\(background)")
        }
        WebBrowserSharedFrameStore.shared.store(try XCTUnwrap(video(black, white).pixelBuffer), for: tab)
        deck.setFXChain(FXChain([FXInstance(.lumaKey)]))
        for background in OutputBackground.allCases {
            deck.frameOutput.setBackground(background)
            let sent = try read(receiver.next("a keyer, \(background)"))
            assertPixel(sent[0, 1], background == .transparent ? clear : black, "\(background)")
            assertPixel(sent[3, 1], white, "\(background)")
        }
        deck.setFXChain(FXChain())

        // Without a picture it sends its background once, and again when that changes.
        deck.disconnectBrowserInput()
        for background in [OutputBackground.black, .transparent, .black] {
            deck.frameOutput.setBackground(background)
            let sent = try read(receiver.next("empty, \(background)"))
            XCTAssertEqual(sent[1, 1], background == .transparent ? clear : black)
            XCTAssertTrue(receiver.sendsNothingMore())
        }
    }

    /// Leaves no value stored after the test. What was stored before it may be the value of another
    /// run at the same time, which shares the stored settings.
    @MainActor
    private func resetSetting() {
        AppSettings.shared.outputBackground = .standard
        UserDefaults.standard.removeObject(forKey: OutputBackground.defaultsKey)
    }

    /// The deck's view, which the display link draws, draws an empty deck again when the setting changes.
    @MainActor
    func testADecksViewDrawsTheSettingsChange() throws {
        defer { resetSetting() }
        AppSettings.shared.outputBackground = .transparent
        let deck = PlayerViewModel()
        let tab = UUID()
        let view = MetalLayerView(frame: NSRect(x: 0, y: 0, width: 64, height: 36))
        view.metalLayer.device = renderer.device
        view.layoutSubtreeIfNeeded()
        view.metalLayer.drawableSize = CGSize(width: 64, height: 36)
        let preview = VideoPreviewView.Coordinator(playerViewModel: deck)
        let receiver = try Receiver(XCTUnwrap(deck.syphonService), device: renderer.device)
        defer {
            preview.stop()
            receiver.client.stop()
            WebBrowserSharedFrameStore.shared.removeTab(tab)
            deck.cleanup()
        }
        XCTAssertTrue(deck.connectBrowserInput(tabID: tab, title: "Test"))
        WebBrowserSharedFrameStore.shared.store(try XCTUnwrap(video(red).pixelBuffer), for: tab)
        preview.start(view: view)
        try expect(red, at: receiver, "the picture")
        deck.disconnectBrowserInput()
        try expect(clear, at: receiver, "empty")
        AppSettings.shared.outputBackground = .black
        try expect(black, at: receiver, "empty, on black")
        AppSettings.shared.outputBackground = .transparent
        try expect(clear, at: receiver, "empty again")
    }

    /// Master's views follow the setting too. Only the window's shows what is transparent.
    @MainActor
    func testMastersViewsFollowTheSetting() throws {
        let restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        let settings = AppSettings.shared
        let resolution = settings.masterResolution
        defer {
            settings.masterResolution = resolution
            restoreMaster()
            resetSetting()
        }
        settings.masterResolution = 720
        settings.outputBackground = .transparent
        PlaylistViewModel.shared.activeDecks = [:]
        let model = MasterOutputViewModel()
        let service = SyphonOutputService(device: renderer.device)
        service.start(name: "TransparentBackgroundTests")
        let views = [MasterPreviewView.Kind.preview, .output].map {
            MasterPreviewView(viewModel: model, renderer: master, syphonService: service, kind: $0)
        }
        defer {
            views.forEach { $0.stop() }
            service.stop()
        }
        let receiver = try Receiver(service, device: renderer.device)
        defer { receiver.client.stop() }
        for background in [OutputBackground.transparent, .black, .transparent] {
            settings.outputBackground = background
            try expect(background == .transparent ? clear : black, at: receiver, "\(background)")
            XCTAssertEqual(views.map(\.showsCheckerboard), [background == .transparent, false], "\(background)")
        }
        // A keyer makes holes in the black, which are not sent either.
        model.setFXChain(FXChain([FXInstance(.lumaKey)]))
        settings.outputBackground = .black
        try expect(black, at: receiver, "a keyer, on black")
    }

    /// Waits for a frame with `color` near its top left corner.
    @MainActor
    private func expect(_ color: [UInt8], at receiver: Receiver, _ what: String) throws {
        var last: [UInt8]?
        receiver.wait(what) {
            last = receiver.client.newFrameImage().flatMap { try? read($0)[1, 1] }
            return last == color
        }
        XCTAssertEqual(last, color, what)
    }

    /// Decks follow the setting, from their start on.
    @MainActor
    func testDecksFollowTheSetting() {
        defer { resetSetting() }
        AppSettings.shared.outputBackground = .transparent
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        XCTAssertEqual(deck.frameOutput.background, .transparent)
        AppSettings.shared.outputBackground = .black
        XCTAssertEqual(deck.frameOutput.background, .black)
        XCTAssertEqual(OutputBackground.stored(), .black)
    }

    func testTheSettingIsTransparentUnlessStoredOtherwise() throws {
        let name = "TransparentBackgroundTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(OutputBackground.stored(in: defaults), .transparent)
        defaults.set("black", forKey: OutputBackground.defaultsKey)
        XCTAssertEqual(OutputBackground.stored(in: defaults), .black)
        defaults.set("plaid", forKey: OutputBackground.defaultsKey)
        XCTAssertEqual(OutputBackground.stored(in: defaults), .transparent)
    }
}
