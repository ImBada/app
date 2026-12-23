import AppKit
import Metal
import QuartzCore
import XCTest

/// The fonts of the effects that show numbers: Countdown, Clock and Time Left.
final class FXSceneFontTests: XCTestCase {
    /// Thin, wide, swashed, old-style, symbol and missing ones.
    private static let fonts = [FXFont.expandedBlack, "System-Light", "HelveticaNeue-UltraLight", "Zapfino", "Georgia-Bold",
                                "HoeflerText-Regular", "Menlo-Regular", "SnellRoundhand", "ZapfDingbatsITC", "AppleColorEmoji",
                                "No Such Font"]

    // MARK: The characters

    /// Whatever the font does, the characters stay in their cells, and the digits in a cap height.
    func testCharactersFitTheirCellsInAnyFont() {
        for font in Self.fonts {
            let sheet = FXClockShapes.sheet(FXText(string: FXClockShapes.characters, font: font), cell: 120)
            let cell = sheet.width / 5
            var top = Int.max, bottom = 0
            for index in 0..<13 {
                var ink = 0, atEdge = false
                for y in 0..<cell {
                    for x in 0..<cell where sheet.values[(index / 5 * cell + y) * sheet.width + index % 5 * cell + x] < 0 {
                        ink += 1
                        atEdge = atEdge || x == 0 || y == 0 || x == cell - 1 || y == cell - 1
                        if index < 10 { top = min(top, y); bottom = max(bottom, y) }
                    }
                }
                XCTAssertGreaterThan(ink, 0, "\(font) \(index)")
                XCTAssertFalse(atEdge, "\(font) \(index)")
            }
            let cap = Double(cell) / FXCountdownShapes.cellHeights
            XCTAssertLessThanOrEqual(Double(bottom - top), cap + 2, font)
            XCTAssertEqual(Double(top + bottom) / 2, Double(cell) / 2, accuracy: 3, "\(font): centered")
            let row = sheet.values.suffix(sheet.width)
            XCTAssertEqual(Set(row.prefix(10)).count, 1, "\(font): the time stays in place")
            XCTAssertTrue(row.prefix(13).allSatisfy { $0 > 0 && $0 < Float(FXCountdownShapes.cellHeights) }, font)
        }
    }

    /// The colons and the minus sign are as heavy as the digits: as drawn for the default font.
    func testTheSheetStatesTheStrokesWeight() {
        func weight(_ font: String) -> Float {
            let sheet = FXClockShapes.sheet(FXText(string: FXClockShapes.characters, font: font), cell: 120)
            return sheet.values[(sheet.height - 1) * sheet.width + 13]
        }
        XCTAssertEqual(weight(FXFont.expandedBlack), 1, accuracy: 0.03, "as it was before it had a font")
        XCTAssertLessThan(weight("System-Light"), 0.6)
        XCTAssertLessThan(weight("System-Light"), weight("System-Bold"))
    }

    /// Two digits of the big count fit the frame, and so does any text.
    func testCountdownFitsTheFrameInAnyFont() {
        for font in Self.fonts {
            // Small cells, as the advances are in cap heights.
            let digits = FXCountdownShapes.glyphs(FXText(string: "0123456789", font: font), cell: 60, widest: 1.05)
            XCTAssertLessThanOrEqual(digits.values.suffix(digits.width).prefix(10).max()!, 1.13, font)
        }
        for (font, string) in [("Zapfino", "HAPPY NEW YEAR"), ("AppleColorEmoji", "새해 복 많이 받으세요")] {
            let field = FXCountdownShapes.text(FXText(string: string, font: font))
            var ink = 0
            for index in field.values.indices where field.values[index] < 0 {
                ink += 1
                let x = index % field.width, y = index / field.width
                guard x > field.width / 20, x < field.width * 19 / 20, y > field.height / 20, y < field.height * 19 / 20 else {
                    XCTFail("\(font) \(string) at \(x), \(y)")
                    break
                }
            }
            XCTAssertGreaterThan(ink, 0, "\(font) \(string)")
        }
    }

    // MARK: The picture

    private final class Rig {
        static let width = 640, height = 360
        let queue: MTLCommandQueue
        let processor: FXProcessor
        let input: MTLTexture
        let copy: MTLTexture

        init(at seconds: Double = 45_296) throws {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
            queue = try XCTUnwrap(device.makeCommandQueue())
            processor = FXProcessor(pipelines: try FXPipelines.shared(device: device))
            processor.timeOfDay = { _ in seconds }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Self.width,
                                                                      height: Self.height, mipmapped: false)
            descriptor.storageMode = .shared
            input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            copy = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            let gray = [[UInt8]](repeating: [90, 90, 90, 255], count: Self.width * Self.height).flatMap { $0 }
            input.replace(region: MTLRegionMake2D(0, 0, Self.width, Self.height), mipmapLevel: 0, withBytes: gray,
                          bytesPerRow: Self.width * 4)
        }

        func frame(_ chain: FXChain, at time: Double) throws -> [UInt8] {
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let result = processor.process(input: input, chain: chain, targetTimestamp: FXProcessor.timeEpoch + 100 + time,
                                           commandBuffer: buffer)
            let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
            blit.copy(from: result, to: copy)
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            var pixels = [UInt8](repeating: 0, count: Self.width * Self.height * 4)
            copy.getBytes(&pixels, bytesPerRow: Self.width * 4, from: MTLRegionMake2D(0, 0, Self.width, Self.height), mipmapLevel: 0)
            return pixels
        }
    }

    private func light(_ frame: [UInt8]) -> Int { stride(from: 0, to: frame.count, by: 4).count { frame[$0 + 1] > 200 } }

    /// A preset's font shows as soon as its characters are drawn, and the default one never flashes
    /// up before. Changing it keeps the one before until then.
    func testNumbersTakeTheChosenFont() throws {
        for definition in [FXDefinition.clock, .timeLeft] {
            let rig = try Rig(), id = UUID()
            func chain(_ font: String?) -> FXChain {
                FXChain([FXInstance(definition, id: id, parameters: ["glow": .slider(0)].merging(font.map { ["font": .text($0)] } ?? [:]) { $1 })])
            }
            let standard = try Rig().frame(chain(nil), at: 0)
            XCTAssertGreaterThan(light(standard), 500, definition.id)

            XCTAssertEqual(light(try rig.frame(chain("Menlo-Regular"), at: 0)), 0, "\(definition.id): not in another font")
            XCTAssertTrue(rig.processor.isAwaitingText)
            let start = CACurrentMediaTime()
            rig.processor.waitForTexts()
            print("[fonts] \(definition.id) characters: \(Int((CACurrentMediaTime() - start) * 1000)) ms")
            let menlo = try rig.frame(chain("Menlo-Regular"), at: 0)
            XCTAssertFalse(rig.processor.isAwaitingText)
            XCTAssertGreaterThan(light(menlo), 200, definition.id)
            XCTAssertLessThan(light(menlo), light(standard), "\(definition.id): thinner")

            XCTAssertEqual(try rig.frame(chain("Zapfino"), at: 0), menlo, "\(definition.id): until the next is drawn")
            rig.processor.waitForTexts()
            XCTAssertNotEqual(try rig.frame(chain("Zapfino"), at: 0), menlo, definition.id)
            XCTAssertEqual(try rig.frame(chain(nil), at: 0), standard, "\(definition.id): the default is always there")
        }
    }

    /// An effect that is off has its text ready, so it shows on the first frame of every press, also
    /// after a long time off, and on the beat a waiting chain takes over.
    func testAnEffectTurnsOnWithItsText() throws {
        for definition in [FXDefinition.clock, .title] {
            let rig = try Rig()
            var effect = FXInstance(definition, enabled: false, parameters: ["glow": .slider(0), "font": .text("Menlo-Bold")])
            if definition.id == "title" { effect.parameters["text"] = .text("GO") }
            let off = FXChain([effect])
            effect.enabled = true
            let on = FXChain([effect])
            rig.processor.prepareHistory(for: off)
            rig.processor.waitForTexts()
            for time in [0, 1, 2 + FXProcessor.idleRelease] {
                let shown = try rig.frame(on, at: time)
                XCTAssertFalse(rig.processor.isAwaitingText, "\(definition.id) \(time)")
                XCTAssertGreaterThan(light(shown), 200, "\(definition.id) \(time)")
                _ = try rig.frame(off, at: time + 0.5)
                rig.processor.releaseIdleTextures(at: FXProcessor.timeEpoch + 100 + time + 1 + FXProcessor.idleRelease)
                rig.processor.waitForPreparedTextures()
                _ = try rig.frame(on, at: time + 0.6)
                rig.processor.waitForPreparedTextures()
            }
            rig.processor.prepareHistory(for: FXChain())
            XCTAssertEqual(rig.processor.textCount, 0, "removed with its effect")

            // Another preset, with an ID of its own, waits while this one runs.
            var other = effect
            other = FXInstance(definition, parameters: effect.parameters)
            let next = FXChain([other]), now = FXChain([FXInstance(.invert)])
            _ = try rig.frame(now, at: 100)
            rig.processor.prepareTexts(forNext: next)
            rig.processor.waitForTexts()
            _ = try rig.frame(FXChain([FXInstance(.invert)]), at: 100.1)
            XCTAssertGreaterThan(light(try rig.frame(next, at: 100.2)), 200, definition.id)
            XCTAssertFalse(rig.processor.isAwaitingText)
            // A view that shows a little earlier still runs the chain before.
            let before = FXChain([FXInstance(definition, parameters: effect.parameters)]), after = FXChain([other])
            rig.processor.prepareTexts(forNext: after)
            _ = try rig.frame(before, at: 100.3)
            rig.processor.waitForTexts()
            for chain in [before, after, before, after] {
                XCTAssertGreaterThan(light(try rig.frame(chain, at: 100.4)), 200, definition.id)
                XCTAssertFalse(rig.processor.isAwaitingText, definition.id)
            }
            let both = rig.processor.textCount
            rig.processor.prepareTexts(forNext: nil)
            XCTAssertEqual(rig.processor.textCount, both / 2, "now the chain's own")
            _ = try rig.frame(after, at: 100.5)
            XCTAssertFalse(rig.processor.isAwaitingText)
        }
    }

    private func deck(loader: FXPipelines.Loader? = nil) throws -> (output: DeckFXOutput, frame: MediaFrameSnapshot, queue: MTLCommandQueue) {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        let renderer = try XCTUnwrap(MetalRenderer(commandQueue: MetalRenderer.deckCommandQueue))
        _ = try FXPipelines.shared(device: renderer.device)
        let output = DeckFXOutput(renderer: renderer, pipelines: loader)
        var pixels: CVPixelBuffer?
        let options = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_32BGRA, options, &pixels)
        let still = MediaRenderState(transform: .identity, isStillImage: true, contentMode: .fill)
        return (output, MediaFrameSnapshot(pixelBuffer: try XCTUnwrap(pixels), renderState: still, sourceID: nil, fxOutput: output),
                renderer.commandQueue)
    }

    private func title(enabled: Bool = true) -> FXInstance {
        FXInstance(.title, enabled: enabled, parameters: ["text": .text("GO"), "font": .text("Menlo-Bold")])
    }

    /// A deck restored at launch gets its chain before the pipelines, and without effects that run
    /// it draws no frame until one turns on.
    func testADeckMakesItsTextsOnceThePipelinesAreCompiled() throws {
        let device = try XCTUnwrap(MetalRenderer.deckCommandQueue?.device)
        let loader = FXPipelines.Loader(device: device)
        let (output, frame, queue) = try deck(loader: loader)
        var effect = title(enabled: false)
        output.setChain(FXChain([effect]))
        XCTAssertEqual(output.textCount, 0)
        loader.finish(.success(try FXPipelines.shared(device: device)))
        XCTAssertEqual(output.textCount, 1)
        output.waitForTexts()
        effect.enabled = true
        output.setChain(FXChain([effect]))
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertNotNil(DeckFXOutput.encode(frame, at: CACurrentMediaTime(), into: buffer).0)
        XCTAssertFalse(output.isAwaitingText)
        buffer.commit()
    }

    /// With the deck's window covered only Layers draws it.
    func testAWaitingChainsTextsAreMadeWhileOnlyLayersDrawsTheDeck() throws {
        let (output, frame, queue) = try deck()
        let clock = BeatClock(), now = CACurrentMediaTime()
        clock.setSource(.free(BeatTimeline(bpm: 120, anchorTime: now, beatAtAnchor: 0)))
        func draw(at time: Double) throws {
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let (results, _) = DeckFXOutput.encode(frames: [frame], reading: 0, at: now + time, into: buffer, preservingAlpha: true)
            XCTAssertNotNil(results[ObjectIdentifier(output)])
            buffer.commit()
        }
        let running = FXChain([FXInstance(.invert)])
        output.setChain(running)
        try draw(at: 0.1)
        output.setChain(running, next: FXChainNext(chain: FXChain([title()]),
                                                   moment: BeatMoment(clock: clock, period: 1, now: now + 0.1)))
        try draw(at: 0.2)
        output.waitForTexts()
        try draw(at: 0.51)
        XCTAssertEqual(output.textCount, 1)
        XCTAssertFalse(output.isAwaitingText)
    }

    /// Nothing draws a deck that is off air with its window covered. A new text is there when it is
    /// shown, and a knob still never waits for a frame being encoded.
    func testATextEditedOffAirIsThereOnTheFirstFrame() throws {
        let (output, frame, queue) = try deck()
        func draw(at time: Double) throws {
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertNotNil(DeckFXOutput.encode(frame, at: time, into: buffer).0)
            buffer.commit()
        }
        let now = CACurrentMediaTime()
        var effects = [FXInstance(.invert)]
        output.setChain(FXChain(effects))
        effects.append(title())
        output.setChain(FXChain(effects))
        output.waitForTexts()
        try draw(at: now + 1)
        XCTAssertFalse(output.isAwaitingText, "added")
        effects[1].parameters["text"] = .text("DJ B")
        output.setChain(FXChain(effects))
        output.waitForTexts()
        try draw(at: now + 2)
        XCTAssertFalse(output.isAwaitingText, "edited")

        let locked = output.lockedChainCount
        effects[1].parameters["size"] = .slider(0.9)
        output.setChain(FXChain(effects))
        XCTAssertEqual(output.lockedChainCount, locked, "a knob")
        try draw(at: now + 3)
        XCTAssertFalse(output.isAwaitingText)

        // A preset waiting for its beat on such a deck.
        let clock = BeatClock()
        clock.setSource(.free(BeatTimeline(bpm: 120, anchorTime: now, beatAtAnchor: 0)))
        output.setChain(FXChain(effects), next: FXChainNext(chain: FXChain([title()]), moment: BeatMoment(clock: clock, period: 1, now: now + 3.1)))
        output.waitForTexts()
        try draw(at: now + 4)
        XCTAssertFalse(output.isAwaitingText, "the preset's")
    }

    /// Without effects that run, no frame follows the edit that ends a wait.
    func testTextsGoWithTheirChain() throws {
        let output = try deck().output
        let clock = BeatClock(), now = CACurrentMediaTime()
        clock.setSource(.free(BeatTimeline(bpm: 60, anchorTime: now, beatAtAnchor: 0)))
        let empty = FXChain()
        func wait(for chain: FXChain) -> FXChainNext {
            FXChainNext(chain: chain, moment: BeatMoment(clock: clock, period: 1000, now: now + 0.1))
        }
        output.setChain(empty, next: wait(for: FXChain([title()])))
        XCTAssertEqual(output.textCount, 1)
        output.setChain(empty)
        XCTAssertEqual(output.textCount, 0, "taken back")

        let shown = FXChain([title()]), none = FXChain()
        output.setChain(shown)
        output.setChain(shown, next: wait(for: none))
        output.releaseIdleTextures()
        XCTAssertEqual(output.textCount, 1)
        output.setChain(none)
        XCTAssertEqual(output.textCount, 0, "the empty one took over")
    }

    /// Turning Quantize off runs the waiting chain at once: no frame has run it before the one
    /// where nothing waits any more.
    func testMasterKeepsTheTextsOfAChainThatStopsWaiting() throws {
        let frame = try deck().frame
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = master.device
        layer.drawableSize = CGSize(width: 64, height: 36)
        let plain = MediaFrameSnapshot(pixelBuffer: frame.pixelBuffer, renderState: .identity, sourceID: nil)
        func draw(_ chain: FXChain, next: FXChain?, at time: Double) throws {
            let (buffer, _) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: plain, frameB: nil, targetTimestamp: time, crossfade: 0, blendMode: 0,
                fxChain: chain, nextFXChain: next, toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            buffer.commit()
        }
        let waiting = FXChain([title()])
        try draw(FXChain([FXInstance(.invert)]), next: waiting, at: 1)
        master.waitForFXTexts()
        try draw(waiting, next: nil, at: 1.1)
        XCTAssertFalse(master.isFXAwaitingText)
    }

    func testCountdownSetsItsNumbersAndTextInTheChosenFont() throws {
        let values: [String: FXValue] = ["length": .slider(3), "bigFrom": .slider(1), "celebration": .toggle(false)]
        let plain = FXChain([FXInstance(.countdown, parameters: values)])
        let chosen = FXChain([FXInstance(.countdown, parameters: values.merging(["font": .text("Menlo-Regular")]) { $1 })])
        let first = try Rig(), second = try Rig()
        _ = try first.frame(plain, at: 0)
        _ = try second.frame(chosen, at: 0)
        let start = CACurrentMediaTime()
        second.processor.waitForTexts()
        print("[fonts] countdown characters and text: \(Int((CACurrentMediaTime() - start) * 1000)) ms")
        for time in [1.5, 2.5, 7] {
            let standard = try first.frame(plain, at: time), menlo = try second.frame(chosen, at: time)
            XCTAssertNotEqual(standard, menlo, "\(time)")
            XCTAssertGreaterThan(light(menlo), 10, "\(time)")
        }
    }

    /// No color is clear, not black.
    func testAClearColorShowsThePicture() throws {
        for definition in [FXDefinition.clock, .timeLeft] {
            let frame = try Rig().frame(FXChain([FXInstance(definition, parameters: ["color": .color(.zero), "glow": .slider(1)])]), at: 0)
            XCTAssertTrue(stride(from: 0, to: frame.count, by: 4).allSatisfy { abs(Int(frame[$0]) - 90) <= 1 }, definition.id)
        }
    }

    func testChosenFontsAreKeptAndCompared() {
        for definition in [FXDefinition.countdown, .clock, .timeLeft] {
            XCTAssertEqual(definition.glyphs([:])?.font, FXFont.expandedBlack, "\(definition.id): as before it had a font")
            XCTAssertEqual(definition.glyphs(["font": .text("Menlo-Regular")])?.font, "Menlo-Regular")
            XCTAssertFalse(FXInstance(definition, parameters: ["font": .text("Menlo-Regular")]).hasSameContent(as: FXInstance(definition)))
        }
    }
}
