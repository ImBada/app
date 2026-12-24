import CoreVideo
import Metal
import QuartzCore
import Synchronization
import XCTest

/// Effects on a deck without a picture: those that draw something of their own do so on a
/// transparent canvas of Master's size.
final class EmptyDeckFXTests: XCTestCase {
    private typealias Frame = MediaFrameSnapshot
    private static let width = 64, height = 36
    private let blue: [UInt8] = [255, 0, 0, 255]
    private let red: [UInt8] = [0, 0, 255, 255]
    private let white: [UInt8] = [255, 255, 255, 255]
    private let clear: [UInt8] = [0, 0, 0, 0]
    private var renderer: MetalRenderer!
    private var output: DeckFXOutput!

    override func setUpWithError() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        renderer = try XCTUnwrap(MetalRenderer(commandQueue: MetalRenderer.deckCommandQueue))
        _ = try FXPipelines.shared(device: renderer.device)
        output = DeckFXOutput(renderer: renderer)
        output.setCoverSize(width: Self.width, height: Self.height)
    }

    /// A white bar down the middle of the frame, with nothing at its sides.
    private func bar(enabled: Bool = true, _ parameters: [String: FXValue] = [:]) -> FXInstance {
        FXInstance(.title, enabled: enabled, parameters: [
            "text": .text("I"), "size": .slider(0.8), "glow": .slider(0),
        ].merging(parameters) { $1 })
    }

    private var empty: Frame { Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil, fxOutput: output) }

    private func picture(_ color: [UInt8], fx: DeckFXOutput? = nil) throws -> Frame {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, Self.width, Self.height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        let buffer = try XCTUnwrap(pixels)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        for y in 0..<Self.height {
            for x in 0..<Self.width {
                for c in 0..<4 { base[y * CVPixelBufferGetBytesPerRow(buffer) + x * 4 + c] = color[c] }
            }
        }
        return Frame(pixelBuffer: buffer, renderState: .identity, sourceID: nil, fxOutput: fx)
    }

    private func encode(_ frame: Frame, at time: Double) throws -> DeckFXOutput.Result? {
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        let result = DeckFXOutput.encode(frame, at: time, into: buffer).0
        XCTAssertEqual(buffer.status, result == nil ? .notEnqueued : .enqueued)
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        return result
    }

    private func setChain(_ effects: [FXInstance]) {
        output.setChain(FXChain(effects))
        output.waitForTexts()
    }

    private func bytes(_ texture: MTLTexture) throws -> [UInt8] {
        let row = texture.width * 4
        let bytes = try XCTUnwrap(renderer.device.makeBuffer(length: row * texture.height, options: .storageModeShared))
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: bytes, destinationOffset: 0,
                  destinationBytesPerRow: row, destinationBytesPerImage: row * texture.height)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        return Array(UnsafeRawBufferPointer(start: bytes.contents(), count: bytes.length))
    }

    /// The pixels in the middle, on the bar, and near the left edge.
    private func pixels(_ texture: MTLTexture) throws -> (middle: [UInt8], side: [UInt8]) {
        let bytes = try bytes(texture)
        func pixel(_ x: Int) -> [UInt8] {
            let at = (texture.height / 2 * texture.width + x) * 4
            return Array(bytes[at..<at + 4])
        }
        return (pixel(texture.width / 2), pixel(4))
    }

    // MARK: - Which effects

    /// The definitions say which effects draw where there is nothing. The others must leave a
    /// transparent picture as it is, or an empty deck would miss what they draw.
    func testOnlyEffectsThatSayTheyDrawAloneDrawOnNothing() throws {
        let device = renderer.device
        func texture(_ color: UInt8) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 128, height: 72, mipmapped: false)
            descriptor.usage = [.shaderRead]
            let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            texture.replace(region: MTLRegionMake2D(0, 0, 128, 72), mipmapLevel: 0,
                            withBytes: [UInt8](repeating: color, count: 128 * 72 * 4), bytesPerRow: 128 * 4)
            return texture
        }
        let input = try texture(0), other = try texture(255)
        for definition in FXDefinition.all {
            // At the defaults, and with every slider at either end.
            var settings: [[String: FXValue]] = [[:], [:], [:]]
            for parameter in definition.parameters {
                guard case let .slider(range, _) = parameter.kind else { continue }
                settings[1][parameter.id] = .slider(range.lowerBound)
                settings[2][parameter.id] = .slider(range.upperBound)
            }
            if definition.webPage != nil { for index in settings.indices { settings[index]["page"] = .text("file:///page.html") } }
            for blend in (0...10).compactMap(FXBlendMode.init(rawValue:)) {
                // Those that draw alone need only show it once: an extreme setting may hide them.
                for (index, values) in settings.enumerated() where blend == .normal ? index == 0 || !definition.drawsAlone
                    : index == 0 && !definition.drawsAlone {
                    let processor = FXProcessor(device: device)
                    let chain = FXChain([FXInstance(definition, blendMode: blend, parameters: values)])
                    XCTAssertEqual(chain.drawsAlone, definition.drawsAlone && !chain.steps.isEmpty)
                    var isDrawn = false
                    for tick in 0..<4 {
                        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
                        let result = processor.process(input: input, chain: chain,
                                                       targetTimestamp: FXProcessor.timeEpoch + 100 + Double(tick) * 0.13,
                                                       commandBuffer: buffer, sources: [2: other], ownDeck: 1,
                                                       pages: [chain.effects[0].id: FXPagePicture(texture: other, revision: 1)])
                        buffer.commit()
                        buffer.waitUntilCompleted()
                        processor.waitForFrameRings()
                        if try bytes(result).contains(where: { $0 != 0 }) { isDrawn = true }
                    }
                    XCTAssertEqual(isDrawn, definition.drawsAlone, "\(definition.id), \(blend), settings \(index)")
                }
            }
        }
    }

    func testAChainDrawsAloneWhileSuchAStepRuns() {
        XCTAssertFalse(FXChain([FXInstance(.invert), FXInstance(.strobe)]).drawsAlone)
        XCTAssertTrue(FXChain([FXInstance(.invert), bar()]).drawsAlone)
        XCTAssertFalse(FXChain([FXInstance(.invert), bar(enabled: false)]).drawsAlone)
        XCTAssertFalse(FXChain([FXInstance(.title, mix: 0)]).drawsAlone)
    }

    // MARK: - The canvas

    func testTheCanvasIsTransparentAndOfMastersSize() throws {
        setChain([bar()])
        let result = try XCTUnwrap(encode(empty, at: 1))
        XCTAssertTrue(result.producesAlpha)
        XCTAssertEqual([result.texture.width, result.texture.height], [Self.width, Self.height])
        XCTAssertEqual(try pixels(result.texture).middle, white)
        XCTAssertEqual(try pixels(result.texture).side, clear)
        // Nothing moves: every view shows the same frame.
        XCTAssertEqual(try encode(empty, at: 2)?.revision, result.revision)

        // Whatever a picture's size would depend on.
        output.setKeepsSourceSize(true)
        XCTAssertEqual(try encode(empty, at: 3)?.revision, result.revision)
        setChain([bar(), FXInstance(.transform, parameters: ["scale": .slider(0.9)])])
        output.setCoverSize(width: 96, height: 54)
        let larger = try XCTUnwrap(encode(empty, at: 4))
        XCTAssertEqual([larger.texture.width, larger.texture.height], [96, 54])
        XCTAssertEqual(try pixels(larger.texture).middle, white)
        XCTAssertEqual(try pixels(larger.texture).side, clear)
    }

    /// The deck is as empty as before, and costs nothing.
    func testAChainThatNeedsAPictureDrawsNothing() throws {
        setChain([FXInstance(.invert), FXInstance(.strobe), bar(enabled: false)])
        XCTAssertNil(try encode(empty, at: 1))
        XCTAssertFalse(empty.mayShowWhatIsBehind)
        setChain([FXInstance(.invert), bar()])
        XCTAssertNotNil(try encode(empty, at: 2))
        XCTAssertTrue(empty.mayShowWhatIsBehind)
        XCTAssertFalse(try picture(red, fx: output).mayShowWhatIsBehind)
        setChain([FXInstance(.invert)])
        XCTAssertNil(try encode(empty, at: 3))
    }

    func testAPictureComesAndGoes() throws {
        // The trail of a picture that is gone does not stay.
        setChain([FXInstance(.feedback, parameters: ["amount": .slider(0.98)]), bar()])
        let frame = 1.0 / 60
        XCTAssertEqual(try pixels(XCTUnwrap(encode(empty, at: 1)).texture).side, clear)
        let shown = try XCTUnwrap(encode(picture(red, fx: output), at: 1 + frame))
        XCTAssertFalse(shown.producesAlpha)
        XCTAssertEqual(try pixels(shown.texture).side, red)
        XCTAssertEqual(try pixels(shown.texture).middle, white)
        let gone = try XCTUnwrap(encode(empty, at: 1 + 2 * frame))
        XCTAssertTrue(gone.producesAlpha)
        XCTAssertEqual(try pixels(gone.texture).side, clear)
        XCTAssertEqual(try pixels(gone.texture).middle, white)

        // What the effects draw themselves leaves its trail.
        var title = bar()
        let feedback = FXInstance(.feedback, parameters: ["amount": .slider(0.98)])
        setChain([title, feedback])
        _ = try encode(empty, at: 2)
        title.enabled = false
        let other = bar(["center": .point(SIMD2(0, 0.5))])
        setChain([title, other, feedback])
        let trail = try pixels(XCTUnwrap(encode(empty, at: 2 + frame)).texture).middle
        XCTAssertGreaterThan(trail[0], 200)
        XCTAssertEqual(trail[0], trail[3])
    }

    /// An idle deck's textures are released, and made again without a wait on the render thread.
    func testAnIdleDeckDrawsAgainOnceItsTexturesAreMade() throws {
        setChain([bar()])
        _ = try encode(empty, at: 1)
        setChain([bar(enabled: false)])
        output.releaseIdleTextures(at: CACurrentMediaTime() + 2 * FXProcessor.idleRelease)
        setChain([bar()])
        let time = CACurrentMediaTime() + 100
        XCTAssertNil(try encode(empty, at: time))
        output.waitForPreparedTextures()
        XCTAssertEqual(try pixels(XCTUnwrap(encode(empty, at: time + 0.1)).texture).middle, white)
    }

    /// Quantize: the effect starts on the beat, on a deck that showed nothing until then.
    func testAWaitingEffectStartsOnItsBeat() throws {
        let clock = BeatClock()
        let now = CACurrentMediaTime()
        clock.setSource(.free(BeatTimeline(bpm: 120, anchorTime: now, beatAtAnchor: 0)))
        let other = FXInstance(.invert)
        output.setChain(FXChain([other, bar(enabled: false)]),
                        next: FXChainNext(chain: FXChain([other, bar()]),
                                          moment: BeatMoment(clock: clock, period: 1, now: now + 0.1)))
        output.waitForTexts()
        XCTAssertTrue(output.drawsAlone, "the deck's view goes on drawing")
        XCTAssertNil(try encode(empty, at: now + 0.45))
        XCTAssertNotNil(try encode(empty, at: now + 0.51))
    }

    /// So too after an idle release: its textures are made while it waits.
    func testAWaitingEffectStartsOnItsBeatAfterAnIdleRelease() throws {
        setChain([bar()])
        _ = try encode(empty, at: 1)
        let off = FXChain([bar(enabled: false)])
        output.setChain(off)
        output.releaseIdleTextures(at: CACurrentMediaTime() + 2 * FXProcessor.idleRelease)
        let clock = BeatClock()
        let time = CACurrentMediaTime() + 100
        clock.setSource(.free(BeatTimeline(bpm: 120, anchorTime: time, beatAtAnchor: 0)))
        output.setChain(off, next: FXChainNext(chain: FXChain([bar()]),
                                               moment: BeatMoment(clock: clock, period: 1, now: time + 0.1)))
        output.waitForTexts()
        XCTAssertNil(try encode(empty, at: time + 0.2))
        output.waitForPreparedTextures()
        XCTAssertNotNil(try encode(empty, at: time + 0.51))
    }

    /// There is nothing to blend with: Multiply must not turn the text black.
    func testEveryBlendModeKeepsTheColorsOnNothing() throws {
        func draw(_ blend: FXBlendMode, _ time: Double) throws -> [UInt8] {
            var title = bar(["glow": .slider(1), "color": .color(SIMD4(1, 0.5, 0.2, 1))])
            title.blendMode = blend
            setChain([title])
            return try bytes(XCTUnwrap(encode(empty, at: time)).texture)
        }
        let normal = try draw(.normal, 1)
        XCTAssertTrue(normal.contains { $0 > 200 })
        for mode in UInt32(1)...10 {
            let shown = try draw(XCTUnwrap(FXBlendMode(rawValue: mode)), 1 + Double(mode))
            let difference = zip(normal, shown).map { abs(Int($0) - Int($1)) }.max()
            XCTAssertLessThanOrEqual(try XCTUnwrap(difference), 1, "mode \(mode)")
        }
    }

    /// Over a half transparent picture, half of the color is blended and half is the effect's own.
    func testABlendModeCountsForAsMuchAsThereIsBehind() throws {
        let half = bar(["color": .color(SIMD4(1, 0.5, 0.2, 0.5))])
        var over = bar()
        over.blendMode = .multiply
        setChain([half, over])
        let shown = try pixels(XCTUnwrap(encode(empty, at: 1)).texture).middle
        for (value, expected) in zip(shown, [153, 191, 255, 255]) { XCTAssertEqual(Double(value), Double(expected), accuracy: 3) }
    }

    func testAnotherDeckReadsTheCanvas() throws {
        let reader = DeckFXOutput(renderer: renderer)
        let source = empty
        output.frameSource = { _ in source }
        DeckFXOutput.register(output, as: 2)
        defer { DeckFXOutput.register(output, as: nil) }
        setChain([bar()])
        reader.setChain(FXChain([FXInstance(.displace)]))
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        let (_, _, pictures) = DeckFXOutput.encode(try picture(red, fx: reader), nil, reading: 1 << 2, at: 1, into: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(try pixels(XCTUnwrap(pictures[2])).middle, white)
        XCTAssertEqual(try pixels(XCTUnwrap(pictures[2])).side, clear)
    }

    // MARK: - Master

    private func composite(_ a: Frame?, _ b: Frame?, crossfade: Float, blendMode: Int32 = 1, layers: [Int: Frame] = [:],
                           stack: MasterLayerStack? = nil) throws -> (middle: [UInt8], side: [UInt8]) {
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let (buffer, texture) = try XCTUnwrap(master.renderBlended(
            renderSessionID: session, frameA: a, frameB: b, targetTimestamp: 1, crossfade: crossfade, blendMode: blendMode,
            toDrawable: nil, viewSize: CGSize(width: Self.width, height: Self.height), layerStack: stack, layerFrames: layers
        ))
        buffer.commit()
        buffer.waitUntilCompleted()
        return try pixels(texture)
    }

    func testMasterShowsTheOtherDeckBehind() throws {
        setChain([bar()])
        let other = try picture(blue)
        for (a, b, crossfade) in [(empty, other, Float(0)), (other, empty, 1)] {
            let shown = try composite(a, b, crossfade: crossfade)
            XCTAssertEqual(shown.middle, white)
            XCTAssertEqual(shown.side, blue)
        }
        // Alone it is on black.
        let alone = try composite(empty, nil, crossfade: 0)
        XCTAssertEqual(alone.middle, white)
        XCTAssertEqual(alone.side, [0, 0, 0, 255])
        // Effects that draw nothing leave the deck black, as without them.
        setChain([FXInstance(.invert)])
        XCTAssertEqual(try composite(empty, other, crossfade: 0).side, [0, 0, 0, 255])
    }

    /// Master stays opaque where both decks have gaps.
    func testMasterIsBlackBehindTwoEmptyDecks() throws {
        setChain([bar()])
        let second = DeckFXOutput(renderer: renderer)
        second.setCoverSize(width: Self.width, height: Self.height)
        second.setChain(FXChain([bar()]))
        second.waitForTexts()
        let other = Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil, fxOutput: second)
        for (crossfade, mode) in [(Float(0), Int32(1)), (0.5, 1), (0.5, 2), (0.5, 3), (1, 1)] {
            let shown = try composite(empty, other, crossfade: crossfade, blendMode: mode)
            XCTAssertEqual(shown.middle, white, "\(crossfade), \(mode)")
            XCTAssertEqual(shown.side, [0, 0, 0, 255], "\(crossfade), \(mode)")
        }
    }

    func testMasterLayersShowTheLayersBelow() throws {
        setChain([bar()])
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.addRegularLayer(name: "Below", source: .deck(3))
        let onAB = try composite(empty, nil, crossfade: 0, layers: [3: picture(blue)], stack: stack)
        XCTAssertEqual(onAB.middle, white)
        XCTAssertEqual(onAB.side, blue)
        // The empty deck as a layer of its own, above the A-B mixer.
        stack = MasterLayerStack(isEnabled: true)
        _ = stack.addRegularLayer(name: "Top", source: .deck(4))
        stack.nodes.reverse()
        let onLayer = try composite(picture(red), nil, crossfade: 0, layers: [4: empty], stack: stack)
        XCTAssertEqual(onLayer.middle, white)
        XCTAssertEqual(onLayer.side, red)
    }

    // MARK: - The deck

    @MainActor
    func testADeckWithoutMediaShowsAndSendsItsEffects() throws {
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        XCTAssertFalse(deck.frameOutput.hasPreviewContent)
        deck.setFXChain(FXChain([FXInstance(.invert)]))
        XCTAssertFalse(deck.frameOutput.hasPreviewContent, "nothing to draw")
        deck.setFXChain(FXChain([bar()]))
        XCTAssertTrue(deck.frameOutput.hasPreviewContent)

        let frame = deck.frameOutput.copyDeckFrame(at: 1, presentationTime: 1)
        XCTAssertFalse(frame.hasPicture)
        let result = try XCTUnwrap(encode(frame, at: 1))
        XCTAssertEqual(result.texture.width, AppSettings.shared.masterWidth)
        XCTAssertEqual(result.texture.height, AppSettings.shared.masterResolution)
        deck.setFXChain(FXChain())
        XCTAssertFalse(deck.frameOutput.hasPreviewContent)
    }

    /// Whoever receives a deck's Syphon output keeps its last frame, so the deck clears it once
    /// when it has nothing more to show, at the size it had.
    @MainActor
    func testAnEmptiedDeckClearsItsSyphonOutputOnce() throws {
        let deck = PlayerViewModel()
        deck.frameOutput.setBackground(.transparent)
        let tab = UUID()
        defer {
            deck.cleanup()
            WebBrowserSharedFrameStore.shared.removeTab(tab)
        }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: Self.width, height: Self.height)
        let service = try XCTUnwrap(deck.syphonService)
        let received = Mutex(0)
        let client = SyphonMetalClient(serverDescription: try XCTUnwrap(service.serverDescription), device: renderer.device,
                                       options: nil, newFrameHandler: { _ in received.withLock { $0 += 1 } })
        defer { client.stop() }
        func wait(_ what: String, until isDone: () -> Bool) {
            let limit = Date().addingTimeInterval(10)
            while !isDone(), Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertTrue(isDone(), what)
        }
        wait("connected") { service.hasClients }
        var time = 1.0
        /// Draws a frame, and returns what the receiver has once it got it.
        func draw(_ what: String) throws -> (middle: [UInt8], side: [UInt8]) {
            let before = received.withLock { $0 }
            time += 0.1
            deck.frameOutput.renderToLayer(layer, targetTimestamp: time)
            wait(what) { received.withLock { $0 } > before }
            let texture = try XCTUnwrap(client.newFrameImage())
            XCTAssertEqual([texture.width, texture.height], what.hasPrefix("text") ? [
                AppSettings.shared.masterWidth, AppSettings.shared.masterResolution
            ] : [Self.width, Self.height], what)
            return try pixels(texture)
        }
        func assertNothingMoreIsSent() {
            let before = received.withLock { $0 }
            for _ in 0..<5 {
                time += 0.1
                deck.frameOutput.renderToLayer(layer, targetTimestamp: time)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertEqual(received.withLock { $0 }, before)
        }

        assertNothingMoreIsSent()
        XCTAssertTrue(deck.connectBrowserInput(tabID: tab, title: "Test"))
        WebBrowserSharedFrameStore.shared.store(try XCTUnwrap(picture(blue).pixelBuffer), for: tab)
        XCTAssertEqual(try draw("picture").side, blue)
        deck.disconnectBrowserInput()
        XCTAssertEqual(try draw("picture gone").side, clear)
        assertNothingMoreIsSent()

        deck.setFXChain(FXChain([bar()]))
        // Its text is drawn on another thread.
        let frame = deck.frameOutput.copyDeckFrame(at: time, presentationTime: time)
        try XCTUnwrap(frame.fxOutput).waitForTexts()
        let text = try draw("text")
        XCTAssertEqual(text.middle, white)
        XCTAssertEqual(text.side, clear)
        deck.setFXChain(FXChain())
        XCTAssertEqual(try draw("text gone").middle, clear)
        assertNothingMoreIsSent()
    }
}
