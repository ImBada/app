import CoreVideo
import Metal
import QuartzCore
import XCTest

final class DeckFXOutputTests: XCTestCase {
    private typealias Frame = MediaFrameSnapshot
    private var renderer: MetalRenderer!
    private var output: DeckFXOutput!

    override func setUpWithError() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal unavailable") }
        renderer = try XCTUnwrap(MetalRenderer(commandQueue: MetalRenderer.deckCommandQueue))
        _ = try FXPipelines.shared(device: renderer.device)
        output = DeckFXOutput(renderer: renderer)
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

    func testFramesPassThroughUncachedUntilPipelinesFinishCompiling() throws {
        let loader = FXPipelines.Loader(device: renderer.device)
        output = DeckFXOutput(renderer: renderer, pipelines: loader)
        output.setChain(FXChain([FXInstance(.invert)]))
        let input = frame(try pixels())
        let cb = try command()
        XCTAssertNil(DeckFXOutput.encode(input, at: 1, into: cb).0)
        XCTAssertEqual(cb.status, .notEnqueued)
        loader.finish(.success(try FXPipelines.shared(device: renderer.device)))
        // The same pixel buffer is processed once the pipelines are ready.
        XCTAssertEqual(try topBlue(encode(input, at: 1).texture), 223)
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

    /// A value edit, as a mapped knob makes, never waits for a frame being
    /// encoded: the next encode applies it. A new history layout, or an edit
    /// that leaves no steps, applies at once.
    func testOnlyLayoutEditsWaitForTheEncodeLock() throws {
        let input = frame(try pixels())
        var chain = FXChain([FXInstance(.invert)])
        output.setChain(chain)
        XCTAssertEqual(output.lockedChainCount, 1)
        let first = try encode(input)
        chain.effects[0].mix = 0.5
        output.setChain(chain)
        XCTAssertEqual(output.lockedChainCount, 1, "a value edit")
        XCTAssertEqual(try encode(input, at: 20).revision, first.revision + 1, "the next encode applies it")
        chain.effects[0].enabled = false
        output.setChain(chain)
        XCTAssertEqual(output.lockedChainCount, 2, "no steps left")
        chain.effects[0].enabled = true
        output.setChain(chain)
        XCTAssertEqual(output.lockedChainCount, 2, "steps again, same layout")
        chain.effects.append(FXInstance(.feedback))
        output.setChain(chain)
        XCTAssertEqual(output.lockedChainCount, 3, "a new history")
    }

    func testAnimatedChainReusesWithinATickWithoutSlidingTheWindow() throws {
        output.setChain(FXChain([FXInstance(animatedInvert)]))
        let input = frame(try pixels())
        let first = try encode(input)
        XCTAssertEqual(try encode(input, at: 1.012).revision, first.revision)
        XCTAssertEqual(try encode(input, at: 1.013).revision, first.revision + 1, "measured from the draw")
        XCTAssertEqual(try encode(input, at: 1.024).revision, first.revision + 1)
        XCTAssertEqual(try encode(input, at: 1.009).revision, first.revision + 1, "an earlier vsync")
        XCTAssertEqual(try encode(input, at: 1.013 + 1.0 / 60).revision, first.revision + 2, "one view at 60 Hz")
    }

    /// Each view's frame runs the chain of its own time (#243): one that shows on the beat has the
    /// next chain, one that shows a refresh earlier not yet.
    func testTheNextChainTakesOverInTheFrameThatShowsOnItsBeat() throws {
        let beatClock = BeatClock()
        let now = CACurrentMediaTime()
        beatClock.setSource(.free(BeatTimeline(bpm: 120, anchorTime: now, beatAtAnchor: 0)))
        var input = frame(try pixels())
        func next(_ chain: FXChain) -> FXChainNext {
            FXChainNext(chain: chain, moment: BeatMoment(clock: beatClock, period: 1, now: now + 0.1))
        }
        func isDrawn(at time: Double) throws -> Bool {
            let cb = try command()
            let result = DeckFXOutput.encode(input, at: now + time, into: cb).0
            if result != nil {
                cb.commit()
                cb.waitUntilCompleted()
            }
            return result != nil
        }
        var off = FXChain([FXInstance(.invert, enabled: false)])
        var on = off
        on.effects[0].enabled = true
        output.setChain(off, next: next(on))
        XCTAssertEqual(try [0.45, 0.501, 0.49, 0.51].map(isDrawn), [false, true, false, true])
        // The main thread's turn: nothing changes.
        output.setChain(on)
        XCTAssertTrue(try isDrawn(at: 0.52))
        output.setChain(on, next: next(off))
        XCTAssertEqual(try [0.45, 0.501, 0.49, 0.51].map(isDrawn), [true, false, true, false])
        // Taken back.
        output.setChain(on, next: next(off))
        output.setChain(on)
        XCTAssertTrue(try isDrawn(at: 0.51))

        // A trail begun is not dropped for a view a little behind.
        output = DeckFXOutput(renderer: renderer)
        input = frame(try pixels())
        off = FXChain([FXInstance(.feedback, enabled: false)])
        on = off
        on.effects[0].enabled = true
        output.setChain(off, next: next(on))
        XCTAssertEqual(try [0.45, 0.501, 0.49].map(isDrawn), [false, true, true])
    }

    /// The deck's window and Master can reach their screens a refresh apart. A
    /// chain that moves with the beat draws for each view's time, the earlier
    /// one after the later one too.
    func testABeatAutomatedChainDrawsForEachViewsTime() throws {
        let gate = [FXControl.mix: FXAutomation(shape: .gate)]
        output.setChain(FXChain([FXInstance(.invert, automations: gate)]))
        XCTAssertTrue(output.drawsForEachView)
        let input = frame(try pixels())
        let ahead = try encode(input, at: 1.050)
        let behind = try encode(input, at: 1.033)
        XCTAssertEqual(behind.revision, ahead.revision + 1, "not the picture a refresh ahead")
        XCTAssertEqual(try encode(input, at: 1.034).revision, behind.revision, "the same refresh")
        XCTAssertEqual(try encode(input, at: 1.032).revision, behind.revision, "the same refresh")
        XCTAssertEqual(try encode(input, at: 1.033 + 1.0 / 120).revision, behind.revision + 1, "a refresh at 120 Hz")
        XCTAssertEqual(try encode(input, at: 1.033).revision, behind.revision + 2, "a refresh at 120 Hz")

        // Layers draws a still's alpha on a lane of its own, by the same rule.
        let still = Frame(pixelBuffer: try bgraPixels(width: 4, height: 4, top: top, bottom: bottom),
                          renderState: MediaRenderState(transform: .identity, isStillImage: true, contentMode: .fill),
                          sourceID: nil, fxOutput: output)
        func layered(at time: Double) throws -> UInt64 {
            let cb = try command()
            let (results, _) = DeckFXOutput.encode(frames: [still], reading: 0, at: time, into: cb, preservingAlpha: true)
            cb.commit()
            cb.waitUntilCompleted()
            return try XCTUnwrap(results[ObjectIdentifier(output)]).revision
        }
        let layeredAhead = try layered(at: 2.050)
        XCTAssertTrue(output.hasAlphaLane)
        XCTAssertEqual(try layered(at: 2.049), layeredAhead, "the same refresh")
        XCTAssertGreaterThan(try layered(at: 2.033), layeredAhead, "not the picture a refresh ahead")

        // Frames in playback order matter more to an effect that keeps them.
        output.setChain(FXChain([FXInstance(.invert, automations: gate), FXInstance(historyInvert)]))
        XCTAssertFalse(output.drawsForEachView)
        // One that reads another deck would step that deck out of order.
        output.setChain(FXChain([FXInstance(.invert, automations: gate)] + displace(from: 2).effects))
        XCTAssertFalse(output.drawsForEachView)
        output.setChain(FXChain([FXInstance(animatedInvert)]))
        XCTAssertFalse(output.drawsForEachView, "nothing on the beat")
        output.setChain(FXChain([FXInstance(.invert, enabled: false, automations: gate)]))
        XCTAssertFalse(output.drawsForEachView, "bypassed")
    }

    /// The fullscreen output on another display asks for the frame due at its
    /// vsync, which can be one the deck shows only at its next vsync. With an
    /// effect that keeps earlier frames, a view drawing an earlier vsync
    /// afterwards gets that newer result instead of drawing its older frame
    /// over it, so the effect never sees frames out of order; the deck's next
    /// vsync brings the same frame.
    func testEarlierVsyncGetsTheNewerResultInsteadOfDrawingItsOlderFrame() throws {
        output.setChain(FXChain([FXInstance(historyInvert)]))
        let older = frame(try pixels(top: 32))
        let newer = frame(try pixels(top: 120))
        let deck = try encode(older, at: 1)
        let ahead = try encode(newer, at: 1.010)
        XCTAssertEqual(ahead.revision, deck.revision + 1)
        let late = try encode(older, at: 1.005)
        XCTAssertEqual(late.revision, ahead.revision)
        XCTAssertEqual(try topBlue(late.texture), 255 - 120)
        XCTAssertEqual(try encode(newer, at: 1 + 1.0 / 60).revision, ahead.revision)
        XCTAssertEqual(try encode(older, at: 2).revision, ahead.revision + 1, "a pause shows the deck's frame")
    }

    /// Without such an effect, order does not matter: a view drawing an
    /// earlier vsync gets its own frame, as on a display that asks less far
    /// ahead (a 120 Hz deck screen beside a 60 Hz output).
    func testWithoutHistoryAnEarlierVsyncDrawsItsOwnFrame() throws {
        output.setChain(FXChain([FXInstance(animatedInvert)]))
        let older = frame(try pixels(top: 32))
        let newer = frame(try pixels(top: 120))
        let deck = try encode(older, at: 1)
        XCTAssertEqual(try encode(newer, at: 1.010).revision, deck.revision + 1)
        let own = try encode(older, at: 1.005)
        XCTAssertEqual(own.revision, deck.revision + 2)
        XCTAssertEqual(try topBlue(own.texture), 255 - 32)
    }

    /// A result drawn before a chain edit or a new size limit is not handed to
    /// an earlier vsync: that view draws with the chain as it is now.
    func testEarlierVsyncAfterAnEditDrawsWithTheNewChain() throws {
        output.setChain(FXChain([FXInstance(historyInvert)]))
        let older = frame(try pixels(top: 32))
        let newer = frame(try pixels(top: 120))
        let ahead = try encode(newer, at: 1.010)
        output.setChain(FXChain([FXInstance(historyInvert)]))
        XCTAssertEqual(try encode(older, at: 1.005).revision, ahead.revision + 1)
    }

    /// A Syphon frame taken by a view of an earlier vsync is not drawn then,
    /// but the next later request still finds a new frame ID and draws it.
    func testSyphonFrameTakenForAnEarlierVsyncIsDrawnNext() throws {
        output.setChain(FXChain([FXInstance(historyInvert)]))
        let source = try XCTUnwrap(renderer.texture(from: try pixels()))
        var input = Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil,
                          syphonTexture: source, syphonFrameID: 1, fxOutput: output)
        let first = try encode(input, at: 1.010)
        input.syphonFrameID = 2
        XCTAssertEqual(try encode(input, at: 1.005).revision, first.revision)
        XCTAssertEqual(try encode(input, at: 1 + 1.0 / 60).revision, first.revision + 1)
    }

    /// The deck's view and a fullscreen output on two 60 Hz displays whose
    /// vsyncs differ in phase each ask for the frame due at their own vsync.
    /// A chain that keeps earlier frames, with a 60 fps clip, wherever its
    /// frames change against either vsync, still draws once per refresh,
    /// never an older frame than the last one drawn, and each view gets a
    /// frame no older than its own.
    func testTwoDisplaysOfDifferentPhaseDrawOncePerRefreshInPlaybackOrder() throws {
        let frames = try (0..<12).map { frame(try pixels(top: UInt8(10 + 20 * $0))) }
        for phase in [0.005, 0.008, 0.010, 0.012] {
            for change in [0.001, 0.004, 0.009, 0.011, 0.015] {
                output = DeckFXOutput(renderer: renderer)
                output.setChain(FXChain([FXInstance(historyInvert)]))
                let clip = frames.map {
                    Frame(pixelBuffer: $0.pixelBuffer, renderState: .identity, sourceID: nil, fxOutput: output)
                }
                // Frame k is due from `change` after the deck's vsync k.
                func due(at time: Double) -> Int { max(0, Int(((time - 1 - change) * 60).rounded(.down))) }
                var revisions: Set<UInt64> = []
                var drawn = 0
                for refresh in 0..<10 {
                    for time in [1 + Double(refresh) / 60, 1 + Double(refresh) / 60 + phase] {
                        let asked = due(at: time)
                        let result = try encode(clip[asked], at: time)
                        let shown = Int((Double(245 - Int(try topBlue(result.texture))) / 20).rounded())
                        XCTAssertGreaterThanOrEqual(shown, drawn, "phase \(phase), change \(change)")
                        XCTAssertGreaterThanOrEqual(shown, asked, "phase \(phase), change \(change)")
                        drawn = shown
                        revisions.insert(result.revision)
                    }
                }
                XCTAssertLessThanOrEqual(revisions.count, 11, "phase \(phase), change \(change)")
            }
        }
    }

    /// A deck screen at 120 Hz asks half a 60 Hz refresh ahead and a 60 Hz
    /// output a whole one, both 60 times a second, the output first. Without
    /// history each view gets exactly its own frame. With it, frames are drawn
    /// in playback order and the deck's view is at most one frame early.
    func testDisplaysOfDifferentRefreshRatesShareFramesByHistory() throws {
        let frames = try (0..<12).map { frame(try pixels(top: UInt8(10 + 20 * $0))) }
        for keeps in [false, true] {
            for change in [0.001, 0.004, 0.009, 0.013] {
                output = DeckFXOutput(renderer: renderer)
                output.setChain(FXChain([FXInstance(keeps ? historyInvert : animatedInvert)]))
                let clip = frames.map {
                    Frame(pixelBuffer: $0.pixelBuffer, renderState: .identity, sourceID: nil, fxOutput: output)
                }
                func due(at time: Double) -> Int { max(0, Int(((time - 1 - change) * 60).rounded(.down))) }
                var drawn = 0
                var lastRevision: UInt64 = 0
                for tick in 0..<10 {
                    let now = 1 + Double(tick) / 60
                    for time in [now + 1.0 / 60, now + 1.0 / 120] {
                        let asked = due(at: time)
                        let result = try encode(clip[asked], at: time)
                        let shown = Int((Double(245 - Int(try topBlue(result.texture))) / 20).rounded())
                        let label = "history \(keeps), change \(change), time \(time)"
                        if keeps {
                            XCTAssertGreaterThanOrEqual(shown, asked, label)
                            XCTAssertLessThanOrEqual(shown, asked + 1, label)
                            if result.revision != lastRevision {
                                XCTAssertGreaterThanOrEqual(shown, drawn, label)
                                drawn = shown
                            }
                        } else {
                            XCTAssertEqual(shown, asked, label)
                        }
                        lastRevision = result.revision
                    }
                }
            }
        }
    }

    func testMasterReservesTwoActiveDecksAndHandlesDuplicateRouting() throws {
        let other = DeckFXOutput(renderer: renderer)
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

    func testDeckSourcesEnterFXOpaqueForStraightAlphaBGRAAndSyphon() throws {
        output.setChain(FXChain([FXInstance(.colorAdjust)]))
        let transparent: [UInt8] = [32, 96, 192, 0]
        let translucent: [UInt8] = [48, 128, 224, 64]
        let pb = try bgraPixels(width: 8, height: 4, top: transparent, bottom: translucent)

        let bgra = try encode(frame(pb))
        try assertPixel(bgra.texture, x: 0, y: 0, equals: [32, 96, 192, 255])
        try assertPixel(bgra.texture, x: 0, y: 3, equals: [48, 128, 224, 255])

        let syphonSource = try XCTUnwrap(renderer.texture(from: pb))
        let syphonFrame = Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil,
                                syphonTexture: syphonSource, syphonFrameID: 1, fxOutput: output)
        let syphon = try encode(syphonFrame)
        // Syphon flips vertically before entering FX, so bottom row becomes top.
        try assertPixel(syphon.texture, x: 0, y: 0, equals: [48, 128, 224, 255])
        try assertPixel(syphon.texture, x: 0, y: 3, equals: [32, 96, 192, 255])
    }

    func testMipmappedFirstStepKeepsStraightAlphaBGRAOpaque() throws {
        // Tile as the first step copies the swizzled view before its mips.
        // A blit would read the stored alpha and bring the translucency back.
        output.setChain(FXChain([FXInstance(.tile)]))
        let translucent: [UInt8] = [48, 128, 224, 64]
        let pb = try bgraPixels(width: 8, height: 4, top: translucent, bottom: translucent)
        let tiled = try encode(frame(pb))
        for (x, y) in [(0, 0), (3, 1), (4, 2), (7, 3)] {
            try assertPixel(tiled.texture, x: x, y: y, equals: [48, 128, 224, 255])
        }
        XCTAssertEqual(output.fxCopyCount, 1)
        XCTAssertEqual(output.fxMipmapCount, 1)
    }

    func testConvertedSourcesGetMipsInPlaceWithoutACopy() throws {
        output.setChain(FXChain([FXInstance(.tile, parameters: ["columns": .slider(1), "rows": .slider(1)])]))
        let nv12 = frame(try pixels(format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        let identity = try encode(nv12)
        XCTAssertGreaterThan(output.conversionLevels, 1)
        XCTAssertEqual(output.fxMipmapCount, 0)
        // Read now: the next encode reuses the processor's textures.
        let cb = try command()
        let top = try readTopPixel(identity.texture, into: cb)
        cb.commit()
        cb.waitUntilCompleted()
        let flat = Array(UnsafeBufferPointer(start: top.contents().assumingMemoryBound(to: UInt8.self), count: 4))

        output.setChain(FXChain([FXInstance(.tile, parameters: ["columns": .slider(4), "rows": .slider(2)])]))
        let tiled = try encode(nv12)
        XCTAssertEqual(output.fxCopyCount, 0)
        XCTAssertEqual(output.fxMipmapCount, 1)
        for (x, y) in [(0, 0), (1, 1), (2, 2), (7, 3)] {
            try assertPixel(tiled.texture, x: x, y: y, equals: flat)
        }

        // Dropping the last mip-capable effect reallocates once the next
        // encode applies the edit.
        output.setChain(FXChain([FXInstance(.invert)]))
        _ = try encode(nv12)
        XCTAssertEqual(output.conversionLevels, 1)
    }

    func testNV12AndP010ConvertAtSourceSizeBeforeInvert() throws {
        output.setChain(FXChain([FXInstance(.invert)]))
        // The same sample is darker in video range, whose black is 16.
        for (format, blue) in [(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 223),
                               (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 236)] {
            let result = try encode(frame(pixels(format: format)))
            XCTAssertEqual(result.texture.width, 8)
            XCTAssertEqual(result.texture.height, 4)
            XCTAssertEqual(result.texture.pixelFormat, .bgra8Unorm)
            XCTAssertEqual(Int(try topBlue(result.texture)), blue, accuracy: 2)
        }
    }

    /// An emptied chain releases the effects' textures and the conversion
    /// texture once they have been idle for `FXProcessor.idleRelease`. The
    /// next effect gets them made off the render thread, and the deck shows
    /// its frames plain meanwhile. Times are real, like the timer's.
    func testIdleDeckReleasesItsTexturesAndPreparesTheNextOnes() throws {
        let nv12 = frame(try pixels(format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        let start = CACurrentMediaTime()
        output.setChain(FXChain([FXInstance(.invert)]))
        XCTAssertEqual(Int(try topBlue(encode(nv12, at: start).texture)), 223, accuracy: 2)
        XCTAssertFalse(output.isReleaseScheduled)
        let held = output.heldBytes
        output.setChain(FXChain())
        XCTAssertTrue(output.isReleaseScheduled)
        output.releaseIdleTextures(at: start + FXProcessor.idleRelease - 0.01)
        XCTAssertEqual(output.heldBytes, held)
        XCTAssertTrue(output.isReleaseScheduled, "checks again when the time is up")
        output.releaseIdleTextures(at: start + FXProcessor.idleRelease)
        XCTAssertEqual(output.heldBytes, 0)

        output.setChain(FXChain([FXInstance(.invert)]))
        let cb = try command()
        XCTAssertNil(DeckFXOutput.encode(nv12, at: start + 1, into: cb).0, "plain until the textures are ready")
        XCTAssertEqual(cb.status, .notEnqueued)
        output.waitForPreparedTextures()
        XCTAssertEqual(Int(try topBlue(encode(nv12, at: start + 1 + 1.0 / 60).texture)), 223, accuracy: 2)
        XCTAssertEqual(output.heldBytes, held)
        XCTAssertEqual(output.conversionLevels, 1)
    }

    /// A deck without effects keeps its conversion texture while another
    /// deck's effects read it, and releases it once they stop.
    func testConversionForReadersIsReleasedOnceTheyStop() throws {
        _ = source(output, deck: 1, frame: nil)
        let bgra = frame(try bgraPixels(width: 8, height: 4, top: white, bottom: white))
        let yuv = frame(try pixels(format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        func read(_ frame: Frame, at time: TimeInterval) throws -> MTLTexture? {
            let cb = try command()
            let pictures = DeckFXOutput.encode(frame, nil, reading: 1 << 1, at: time, into: cb).2
            cb.commit()
            cb.waitUntilCompleted()
            return pictures[1]
        }
        let start = CACurrentMediaTime()
        XCTAssertNotNil(try read(bgra, at: start))
        XCTAssertEqual(output.heldBytes, 0, "a BGRA frame needs no conversion")
        XCTAssertNotNil(try read(yuv, at: start + 1))
        let held = output.heldBytes
        XCTAssertGreaterThan(held, 0)
        XCTAssertTrue(output.isReleaseScheduled)
        output.releaseIdleTextures(at: start + 1 + FXProcessor.idleRelease - 0.01)
        XCTAssertEqual(output.heldBytes, held)
        output.releaseIdleTextures(at: start + 1 + FXProcessor.idleRelease)
        XCTAssertEqual(output.heldBytes, 0)
        XCTAssertNil(try read(yuv, at: start + 40), "no picture until the texture is ready")
        output.waitForPreparedTextures()
        let picture = try XCTUnwrap(read(yuv, at: start + 40 + 1.0 / 60))
        XCTAssertEqual(Int(try topBlue(picture)), 32, accuracy: 2)
        XCTAssertEqual(output.heldBytes, held)
    }

    /// While an idle deck's textures are made again, decks reading it keep
    /// getting its plain picture, as they did while its chain had no steps.
    func testReadersKeepThePlainPictureWhileTexturesArePrepared() throws {
        let bgra = frame(try pixels())
        _ = source(output, deck: 1, frame: bgra)
        func read(at time: TimeInterval) throws -> (own: DeckFXOutput.Result?, picture: MTLTexture?) {
            let cb = try command()
            let (own, _, pictures) = DeckFXOutput.encode(bgra, nil, reading: 1 << 1, at: time, into: cb)
            cb.commit()
            cb.waitUntilCompleted()
            return (own, pictures[1])
        }
        let start = CACurrentMediaTime()
        output.setChain(FXChain([FXInstance(.invert)]))
        XCTAssertEqual(Int(try topBlue(XCTUnwrap(read(at: start).picture))), 223, accuracy: 2)
        output.setChain(FXChain())
        XCTAssertEqual(Int(try topBlue(XCTUnwrap(read(at: start + 1).picture))), 32, accuracy: 2)
        output.releaseIdleTextures(at: start + FXProcessor.idleRelease)
        XCTAssertEqual(output.heldBytes, 0)

        output.setChain(FXChain([FXInstance(.invert)]))
        let preparing = try read(at: start + 40)
        XCTAssertNil(preparing.own, "the deck shows its frames plain")
        XCTAssertEqual(Int(try topBlue(XCTUnwrap(preparing.picture))), 32, accuracy: 2)
        output.waitForPreparedTextures()
        let ready = try read(at: start + 40 + 1.0 / 60)
        XCTAssertEqual(Int(try topBlue(XCTUnwrap(ready.own).texture)), 223, accuracy: 2)
        XCTAssertEqual(Int(try topBlue(XCTUnwrap(ready.picture))), 223, accuracy: 2)
    }

    /// A paused clip reuses its result without converting or running its
    /// chain again. What made the result still counts as used.
    func testReusedResultsKeepTheirTexturesInUse() throws {
        let yuv = frame(try pixels(format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        _ = source(output, deck: 1, frame: yuv)
        func read(at time: TimeInterval) throws -> (own: DeckFXOutput.Result?, picture: MTLTexture?) {
            let cb = try command()
            let (own, _, pictures) = DeckFXOutput.encode(yuv, nil, reading: 1 << 1, at: time, into: cb)
            cb.commit()
            cb.waitUntilCompleted()
            return (own, pictures[1])
        }
        let start = CACurrentMediaTime()
        // Without effects, the reused result is the conversion.
        let first = try XCTUnwrap(read(at: start).picture)
        let held = output.heldBytes
        XCTAssertTrue(try XCTUnwrap(read(at: start + 20).picture) === first)
        output.releaseIdleTextures(at: start + FXProcessor.idleRelease + 1)
        XCTAssertEqual(output.heldBytes, held, "a deck reading it still uses it")

        // With effects, turning them off releases nothing for a while.
        output.setChain(FXChain([FXInstance(.invert)]))
        let processed = try XCTUnwrap(read(at: start + 21).own)
        let withEffects = output.heldBytes
        XCTAssertTrue(try XCTUnwrap(read(at: start + 50).own).texture === processed.texture)
        output.setChain(FXChain())
        XCTAssertEqual(Int(try topBlue(XCTUnwrap(read(at: start + 55).picture))), 32, accuracy: 2)
        XCTAssertEqual(output.heldBytes, withEffects)
        output.setChain(FXChain([FXInstance(.invert)]))
        XCTAssertEqual(Int(try topBlue(XCTUnwrap(read(at: start + 56).own).texture)), 223, accuracy: 2)
    }

    func testInputSizeCoversTheLimitAndNeverGrows() {
        let hd = UInt64(1920) << 32 | 1080
        XCTAssertTrue(DeckFXOutput.inputSize(width: 3840, height: 2160, limit: hd) == (1920, 1080))
        // Portrait covers the frame's width, as Fill draws it.
        XCTAssertTrue(DeckFXOutput.inputSize(width: 2160, height: 3840, limit: hd) == (1920, 3413))
        XCTAssertTrue(DeckFXOutput.inputSize(width: 1280, height: 720, limit: hd) == (1280, 720))
        // Larger on one axis only: shrinking would leave the other short of Master.
        XCTAssertTrue(DeckFXOutput.inputSize(width: 3840, height: 1000, limit: hd) == (3840, 1000))
        XCTAssertTrue(DeckFXOutput.inputSize(width: 3840, height: 2160, limit: 0) == (3840, 2160))
    }

    func testLargerSourcesShrinkToMasterUnlessSyphonReceivesTheDeck() throws {
        output.setChain(FXChain([FXInstance(.invert)]))
        output.setCoverSize(width: 4, height: 2)
        let bgraPixels = try pixels()
        let bgra = frame(bgraPixels)
        let nv12 = frame(try pixels(format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        let syphon = Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil,
                           syphonTexture: try XCTUnwrap(renderer.texture(from: bgraPixels)),
                           syphonFrameID: 1, fxOutput: output)
        for (input, top) in [(bgra, 223), (nv12, 223), (syphon, 63)] {
            let result = try encode(input)
            XCTAssertEqual(result.texture.width, 4)
            XCTAssertEqual(result.texture.height, 2)
            XCTAssertEqual(Int(try topBlue(result.texture)), top, accuracy: 2)
        }

        // A receiver gets the source size; the same frame is drawn again.
        let shrunk = try encode(syphon, at: 2)
        output.setKeepsSourceSize(true)
        let full = try encode(syphon, at: 2)
        XCTAssertEqual(full.revision, shrunk.revision + 1)
        XCTAssertEqual(full.texture.width, 8)
        XCTAssertEqual(full.texture.height, 4)

        output.setKeepsSourceSize(false)
        output.setCoverSize(width: 16, height: 8)
        XCTAssertEqual(try encode(bgra, at: 3).texture.width, 8)
    }

    func testRoundedShrinkLeavesNoUndefinedEdge() throws {
        // 10 × 6 covering 4 × 2 rounds to 4 × 2, an aspect off by 1/6 of a row.
        output.setChain(FXChain([FXInstance(.invert)]))
        output.setCoverSize(width: 4, height: 2)
        let color: [UInt8] = [32, 96, 192, 255]
        let result = try encode(frame(bgraPixels(width: 10, height: 6, top: color, bottom: color)))
        XCTAssertEqual(result.texture.width, 4)
        XCTAssertEqual(result.texture.height, 2)
        for y in 0..<2 {
            for x in 0..<4 { try assertPixel(result.texture, x: x, y: y, equals: [223, 159, 63, 255]) }
        }
    }

    func testChainThatCanZoomInKeepsTheSourceSize() throws {
        output.setCoverSize(width: 4, height: 2)
        output.setChain(FXChain([FXInstance(.invert), FXInstance(.transform, enabled: false)]))
        XCTAssertEqual(try encode(frame(pixels())).texture.width, 8)
        output.setChain(FXChain([FXInstance(.invert)]))
        XCTAssertEqual(try encode(frame(pixels()), at: 2).texture.width, 4)
    }

    func testStillRedrawsWhenMasterResolutionChanges() throws {
        let id = MediaRenderSourceID(owner: ObjectIdentifier(self), loadID: 1, revision: 1)
        let still = Frame(pixelBuffer: try pixels(),
                          renderState: MediaRenderState(transform: .identity, isStillImage: true, contentMode: .fill),
                          sourceID: id, fxOutput: output)
        output.setChain(FXChain([FXInstance(.invert)]))
        let first = try encode(still)
        XCTAssertEqual(first.texture.width, 8)
        output.setCoverSize(width: 4, height: 2)
        let smaller = try encode(still, at: 10)
        XCTAssertEqual(smaller.revision, first.revision + 1)
        XCTAssertEqual(smaller.texture.width, 4)
        XCTAssertEqual(try encode(still, at: 11).revision, smaller.revision)
    }

    func testStillFXIgnoresTheTransformAndTracksSourceRevision() throws {
        let id = MediaRenderSourceID(owner: ObjectIdentifier(self), loadID: 1, revision: 1)
        let pb = try pixels()
        var state = MediaRenderState(transform: .identity, isStillImage: true, contentMode: .fill)
        func still() -> Frame {
            Frame(pixelBuffer: pb, renderState: state, sourceID: id, fxOutput: output)
        }
        output.setChain(FXChain([FXInstance(.invert)]))
        let first = try encode(still())
        XCTAssertEqual(try encode(still(), at: 10).revision, first.revision)
        state.transform = MediaRenderTransform(rotationRadians: 0.1, zoomScale: 1.5, isMirroredHorizontally: true)
        XCTAssertEqual(try encode(still(), at: 11).revision, first.revision)
        let nextID = MediaRenderSourceID(owner: id.owner, loadID: 1, revision: 2)
        let next = Frame(pixelBuffer: pb, renderState: state, sourceID: nextID, fxOutput: output)
        XCTAssertEqual(try encode(next, at: 11).revision, first.revision + 1)
    }

    func testStillCanvasesFollowTheTransformWhileReusingFX() throws {
        let id = MediaRenderSourceID(owner: ObjectIdentifier(self), loadID: 1, revision: 1)
        let pb = try pixels()
        var transform = MediaRenderTransform.identity
        func still() -> Frame {
            Frame(pixelBuffer: pb, renderState: MediaRenderState(transform: transform, isStillImage: true,
                                                                 contentMode: .fit),
                  sourceID: id, fxOutput: output)
        }
        output.setChain(FXChain([FXInstance(.invert)]))
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)
        // Draws like the deck preview, then Master, and returns the FX revision.
        func draw(top expected: UInt8, line: UInt = #line) throws -> UInt64 {
            let frame = still()
            let cb = try command()
            let result = try XCTUnwrap(DeckFXOutput.encode(frame, at: 1, into: cb).0)
            let (_, canvas) = try XCTUnwrap(renderer.renderStillImageAndGetTexture(
                texture: result.texture, toDrawable: try XCTUnwrap(layer.nextDrawable()),
                viewSize: layer.drawableSize, transform: transform,
                sourceID: try XCTUnwrap(frame.sourceID(for: result)), contentMode: .fit, into: cb
            ))
            cb.commit()
            try assertPixel(canvas, x: 4, y: 1, equals: [expected, 255, 255, 255], line: line)
            let (masterCB, composite) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: frame, frameB: nil, targetTimestamp: 1, crossfade: 0,
                toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            masterCB.commit()
            try assertPixel(composite, x: 4, y: 1, equals: [expected, 255, 255, 255], line: line)
            return result.revision
        }
        let first = try draw(top: 223)
        // A half turn puts the inverted bottom rows (63) on top.
        transform.rotationRadians = .pi
        XCTAssertEqual(try draw(top: 63), first)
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
        XCTAssertNil(player.frameOutput.copyDeckFrame(at: 1, presentationTime: 1).fxOutput)
        player.setFXChain(FXChain([FXInstance(.invert)]))
        let input = player.frameOutput.copyDeckFrame(at: 1, presentationTime: 1)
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
        player.frameOutput.renderToLayer(layer, targetTimestamp: 1)
        XCTAssertEqual(try encode(input).revision, 1)
        player.setFXChain(FXChain())
        XCTAssertNil(player.frameOutput.copyDeckFrame(at: 2, presentationTime: 2).fxOutput)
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
        XCTAssertEqual(try render(0.5, 0, invert), 0, "opacity 0 stays black")
        XCTAssertEqual(master.fxEncoderCount, 6, "the chain still runs at opacity 0")
        XCTAssertEqual(master.conversionCount, 9)
    }

    /// Master bypass must restart Strobe and Feedback in both the preview and
    /// fullscreen renderers, even while neither draws between the two edits.
    @MainActor
    func testMasterEditsPrepareEveryRendererWhileItDrawsNothing() throws {
        let viewModel = MasterOutputViewModel()
        let renderers = [try XCTUnwrap(MasterMixerRenderer()), try XCTUnwrap(MasterMixerRenderer())]
        renderers.forEach(viewModel.attachFXRenderer)
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 16, height: 8)
        var strobe = FXInstance(.strobe)
        func render(_ master: MasterMixerRenderer, at time: Double) throws -> UInt8 {
            let session = master.activate()
            defer { master.deactivate(renderSessionID: session) }
            let (cb, final) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: nil, frameB: nil, targetTimestamp: time,
                crossfade: 0, fxChain: viewModel.renderSnapshot().fxChain,
                toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            cb.commit()
            return try topBlue(final)
        }

        viewModel.setFXChain(FXChain([strobe]))
        for master in renderers {
            XCTAssertEqual(try render(master, at: 12.07), 255, "first frame flashes")
            XCTAssertEqual(try render(master, at: 12.07 + 1.0 / 16), 0)
        }
        strobe.enabled = false
        viewModel.setFXChain(FXChain([strobe]))
        strobe.enabled = true
        viewModel.setFXChain(FXChain([strobe]))
        // Without the restart, the clock started at 12.07 is off here.
        for master in renderers {
            XCTAssertEqual(try render(master, at: 13.07 + 1.0 / 16), 255)
        }
    }

    /// #128: a mapped knob sweeping a Master value publishes up to 120 chains a
    /// second. Those take no renderer lock. Edits that change which effects
    /// keep trails or clocks still do, so they restart while Master draws nothing.
    @MainActor
    func testMasterValueEditsTakeNoRendererLock() throws {
        let viewModel = MasterOutputViewModel()
        let master = try XCTUnwrap(MasterMixerRenderer())
        viewModel.attachFXRenderer(master)
        XCTAssertEqual(master.fxPrepareCount, 1, "a new renderer always prepares")
        var chain = FXChain([FXInstance(.blur), FXInstance(.feedback), FXInstance(.strobe)])
        func publish(_ expected: Int, _ message: String, line: UInt = #line) {
            viewModel.setFXChain(chain)
            XCTAssertEqual(master.fxPrepareCount, expected, message, line: line)
        }
        publish(2, "new effects")
        chain.effects[0].set(.parameter("radius"), to: 0.05)
        publish(2, "a parameter")
        chain.effects[1].mix = 0.5
        chain.effects[2].blendMode = .add
        publish(2, "Mix and blend")
        chain.effects[0].enabled = false
        publish(2, "bypassing an effect without trails or clock")
        chain.effects[1].enabled = false
        publish(3, "bypassing Feedback")
        chain.effects[1].enabled = true
        publish(4, "Feedback back on")
        chain.effects[2].mix = 0
        publish(5, "Strobe at Mix 0")
        chain.effects[2].mix = 1
        publish(6, "Strobe back")
        chain.effects.swapAt(1, 2)
        publish(6, "reordering keeps trails and clocks, as the processor tests check")
        chain.effects.append(FXInstance(.feedback, enabled: false))
        publish(7, "a bypassed Feedback still keeps storage")
        viewModel.attachFXRenderer(master)
        XCTAssertEqual(master.fxPrepareCount, 8, "attaching again prepares")

        // Mix 0 and back restarts Strobe like bypass does, and a value edit in
        // between frames does not.
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 16, height: 8)
        func render(at time: Double) throws -> UInt8 {
            let session = master.activate()
            defer { master.deactivate(renderSessionID: session) }
            let (cb, final) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: nil, frameB: nil, targetTimestamp: time,
                crossfade: 0, fxChain: viewModel.renderSnapshot().fxChain,
                toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            cb.commit()
            return try topBlue(final)
        }
        var strobe = FXInstance(.strobe)
        viewModel.setFXChain(FXChain([strobe]))
        XCTAssertEqual(try render(at: 12.07), 255, "first frame flashes")
        XCTAssertEqual(try render(at: 12.07 + 1.0 / 16), 0)
        strobe.blendMode = .screen
        viewModel.setFXChain(FXChain([strobe]))
        XCTAssertEqual(try render(at: 13.07 + 1.0 / 16), 0, "a value edit keeps the clock")
        strobe.mix = 0
        viewModel.setFXChain(FXChain([strobe]))
        strobe.mix = 1
        viewModel.setFXChain(FXChain([strobe]))
        XCTAssertEqual(try render(at: 14.07 + 1.0 / 16), 255, "Mix 0 restarts the clock")
    }

    /// #128: Master's composite gets mips while its chain may need them, so a
    /// first Tile builds them in place instead of drawing a copy, with the
    /// same pixels as the copy.
    func testMasterCompositeGetsMipsInPlaceWithoutACopy() throws {
        var pb: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]]
        CVPixelBufferCreate(nil, 16, 8, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pb)
        let gradient = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(gradient, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(gradient))
        for y in 0..<8 {
            let row = (base + y * CVPixelBufferGetBytesPerRow(gradient)).assumingMemoryBound(to: UInt32.self)
            for x in 0..<16 { row[x] = 0xff000000 | UInt32(x * 16) << 16 | UInt32(y * 32) << 8 | UInt32((x * y * 7) % 256) }
        }
        CVPixelBufferUnlockBaseAddress(gradient, [])
        let deck = Frame(pixelBuffer: gradient, renderState: .identity, sourceID: nil)

        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 64, height: 32)
        func render(_ chain: FXChain?) throws -> MTLTexture {
            let (cb, final) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: deck, frameB: nil, targetTimestamp: 1, crossfade: 0,
                fxChain: chain, toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            cb.commit()
            cb.waitUntilCompleted()
            XCTAssertEqual(cb.status, .completed)
            return final
        }
        func contents(_ texture: MTLTexture) throws -> [UInt8] {
            let length = texture.width * texture.height * 4
            let bytes = try XCTUnwrap(renderer.device.makeBuffer(length: length, options: .storageModeShared))
            let cb = try command()
            let blit = try XCTUnwrap(cb.makeBlitCommandEncoder())
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: bytes,
                      destinationOffset: 0, destinationBytesPerRow: texture.width * 4, destinationBytesPerImage: length)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            return Array(UnsafeBufferPointer(start: bytes.contents().assumingMemoryBound(to: UInt8.self), count: length))
        }

        // The copy path: the composite without FX, in a plain texture.
        let composite = try render(nil)
        XCTAssertEqual(composite.mipmapLevelCount, 1)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 32,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead, .renderTarget]
        let plain = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
        let copy = try command()
        let blit = try XCTUnwrap(copy.makeBlitCommandEncoder())
        blit.copy(from: composite, to: plain)
        blit.endEncoding()
        let tile = FXChain([FXInstance(.tile, parameters: ["columns": .slider(5), "rows": .slider(3)])])
        let processor = FXProcessor(device: renderer.device)
        let reference = processor.process(input: plain, chain: tile, targetTimestamp: 1, commandBuffer: copy)
        copy.commit()
        copy.waitUntilCompleted()
        XCTAssertEqual(processor.copyCount, 1)
        let expected = try contents(reference)

        let tiled = try render(tile)
        let mipmapped = try XCTUnwrap(master.compositeForTesting)
        XCTAssertGreaterThan(mipmapped.mipmapLevelCount, 1)
        XCTAssertEqual(master.fxCopyCount, 0)
        XCTAssertEqual(master.fxMipmapCount, 1)
        XCTAssertEqual(try contents(tiled), expected)
        _ = try render(tile)
        XCTAssertTrue(master.compositeForTesting === mipmapped, "the same need keeps the texture")

        // Dropping the last mip-capable effect reallocates without levels.
        _ = try render(FXChain([FXInstance(.invert)]))
        XCTAssertEqual(master.compositeForTesting?.mipmapLevelCount, 1)
        XCTAssertEqual(master.fxCopyCount, 0)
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
            // Master reserves the buffer's place itself, so the status no longer
            // shows whether a deck producer encoded; the revision below does.
            XCTAssertEqual(cb.status, .enqueued)
            cb.commit()
            cb.waitUntilCompleted()
        }
        // The first visible request must still be the producer.
        XCTAssertEqual(try encode(hidden).revision, 1)
        XCTAssertEqual(master.conversionCount, 0)
    }

    func testMasterKeyedDeckShowsOtherDeckAcrossEndpointsCrossfadeAdditionAndBars() throws {
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)

        let dark: [UInt8] = [16, 16, 16, 255]
        let bright: [UInt8] = [180, 200, 150, 255]
        let colorB: [UInt8] = [40, 80, 100, 255]

        output.setChain(FXChain([FXInstance(.lumaKey)]))
        let keyedA = frame(try bgraPixels(width: 8, height: 4, top: dark, bottom: bright))
        let opaqueB = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: colorB, bottom: colorB),
                            renderState: .identity, sourceID: nil)

        func render(_ a: Frame?, _ b: Frame?, crossfade: Float, blendMode: Int32 = 1,
                    opacity: Float = 1) throws -> MTLTexture {
            let (cb, composite) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: a, frameB: b, targetTimestamp: 1,
                crossfade: crossfade, blendMode: blendMode, opacity: opacity,
                toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            cb.commit()
            cb.waitUntilCompleted()
            XCTAssertEqual(cb.status, .completed)
            return composite
        }

        // Crossfade 0 (fast path): keyed top of A reveals B; bright bottom stays A.
        let atZero = try render(keyedA, opaqueB, crossfade: 0)
        try assertPixel(atZero, x: 4, y: 0, equals: [40, 80, 100, 255])
        try assertPixel(atZero, x: 4, y: 3, equals: [180, 200, 150, 255])

        // Crossfade 0.5 in Crossfade mode: keyed top shows full B, not half B.
        let crossfadeMid = try render(keyedA, opaqueB, crossfade: 0.5, blendMode: 1)
        try assertPixel(crossfadeMid, x: 4, y: 0, equals: [40, 80, 100, 255])
        try assertPixel(crossfadeMid, x: 4, y: 3, equals: [110, 140, 125, 255])

        // Addition mode across endpoints and midpoint: keyed top stays full B without double-counting.
        let addMid = try render(keyedA, opaqueB, crossfade: 0.5, blendMode: 2)
        try assertPixel(addMid, x: 4, y: 0, equals: [40, 80, 100, 255])
        try assertPixel(addMid, x: 4, y: 3, equals: [220, 255, 250, 255])

        let addQuarter = try render(keyedA, opaqueB, crossfade: 0.25, blendMode: 2)
        try assertPixel(addQuarter, x: 4, y: 0, equals: [40, 80, 100, 255])
        try assertPixel(addQuarter, x: 4, y: 3, equals: [200, 228, 200, 255])

        let addThreeQuarter = try render(keyedA, opaqueB, crossfade: 0.75, blendMode: 2)
        try assertPixel(addThreeQuarter, x: 4, y: 0, equals: [40, 80, 100, 255])
        try assertPixel(addThreeQuarter, x: 4, y: 3, equals: [130, 168, 175, 255])

        let addHalfOpacity = try render(keyedA, opaqueB, crossfade: 0, blendMode: 2, opacity: 0.5)
        try assertPixel(addHalfOpacity, x: 4, y: 0, equals: [20, 40, 50, 255])
        try assertPixel(addHalfOpacity, x: 4, y: 3, equals: [90, 100, 75, 255])

        // Crossfade 1 with keyed B: keyed top of B reveals opaque A.
        let atOneKeyedB = try render(opaqueB, keyedA, crossfade: 1)
        try assertPixel(atOneKeyedB, x: 4, y: 0, equals: [40, 80, 100, 255])
        try assertPixel(atOneKeyedB, x: 4, y: 3, equals: [180, 200, 150, 255])

        // Both decks keyed (A keys dark top; B keys bright bottom): each fills the other's hole.
        let otherFX = DeckFXOutput(renderer: renderer)
        otherFX.setChain(FXChain([FXInstance(.lumaKey, parameters: ["invert": .toggle(true)])]))
        let darkB: [UInt8] = [40, 80, 100, 255] // luma ~0.31 -> kept by inverted key
        let brightB: [UInt8] = [230, 230, 230, 255] // keyed out by inverted key
        let keyedB = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: darkB, bottom: brightB),
                           renderState: .identity, sourceID: nil, fxOutput: otherFX)
        for (fade, mode) in [(Float(0), Int32(1)), (0.5, 1), (0.5, 2), (1, 1)] {
            let result = try render(keyedA, keyedB, crossfade: fade, blendMode: mode)
            try assertPixel(result, x: 4, y: 0, equals: [40, 80, 100, 255])
            try assertPixel(result, x: 4, y: 3, equals: [180, 200, 150, 255])
        }

        // Letterbox/pillarbox bars of a keyed deck reveal the other deck on every path.
        let squareKeyedA = frame(try bgraPixels(width: 4, height: 4, top: bright, bottom: bright))
        for (fade, mode) in [(Float(0), Int32(1)), (0.5, 1), (0.5, 2)] {
            let result = try render(squareKeyedA, opaqueB, crossfade: fade, blendMode: mode)
            try assertPixel(result, x: 0, y: 2, equals: [40, 80, 100, 255])
        }
    }

    /// In a dark cell of its pattern a keyer keys nothing, so the bars are black as when it is
    /// off, and the other deck is back with the next lit cell.
    func testBarsRevealTheOtherDeckOnlyInAKeyersLitCells() throws {
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)

        let start = CACurrentMediaTime()
        BeatClock.shared.setSource(.free(BeatTimeline(bpm: 120, anchorTime: start, beatAtAnchor: 0)))
        defer { BeatClock.shared.setSource(.free(BeatTimeline(bpm: BeatClock.defaultBPM, anchorTime: 0, beatAtAnchor: 0))) }
        output.setChain(FXChain([FXInstance(.lumaKey, patterns: [.on: FXPattern(.cells(FXPattern.alternating))])]))
        let bright: [UInt8] = [180, 200, 150, 255], colorB: [UInt8] = [40, 80, 100, 255]
        let squareA = frame(try bgraPixels(width: 4, height: 4, top: bright, bottom: bright))
        let wideB = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: colorB, bottom: colorB),
                          renderState: .identity, sourceID: nil)
        for (beats, bar) in [(0.5, colorB), (1.5, [0, 0, 0, 255]), (2.5, colorB)] {
            let (cb, composite) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: squareA, frameB: wideB, targetTimestamp: start + beats / 2,
                crossfade: 0, blendMode: 1, opacity: 1,
                toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            cb.commit()
            cb.waitUntilCompleted()
            XCTAssertEqual(cb.status, .completed)
            try assertPixel(composite, x: 0, y: 2, equals: bar)
            try assertPixel(composite, x: 4, y: 2, equals: bright)
        }
    }

    func testMasterOpaqueDecksKeepOutputBarsAndEndpointCulling() throws {
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)

        let fxA = DeckFXOutput(renderer: renderer)
        let fxB = DeckFXOutput(renderer: renderer)
        fxA.setChain(FXChain([FXInstance(.invert)]))
        fxB.setChain(FXChain([FXInstance(.invert)]))

        // 4x4 square A in an 8x4 Master viewport produces pillarbox bars on columns 0..<2 and 6..<8.
        let rawA: [UInt8] = [200, 155, 105, 255] // inverted -> [55, 100, 150, 255]
        let rawB: [UInt8] = [155, 215, 235, 255] // inverted -> [100, 40, 20, 255]
        let a = Frame(pixelBuffer: try bgraPixels(width: 4, height: 4, top: rawA, bottom: rawA),
                      renderState: .identity, sourceID: nil, fxOutput: fxA)
        let b = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: rawB, bottom: rawB),
                      renderState: .identity, sourceID: nil, fxOutput: fxB)
        let plainB = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: rawB, bottom: rawB),
                           renderState: .identity, sourceID: nil)

        func render(_ left: Frame?, _ right: Frame?, crossfade: Float, blendMode: Int32 = 1) throws -> MTLTexture {
            let (cb, composite) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: left, frameB: right, targetTimestamp: 1,
                crossfade: crossfade, blendMode: blendMode,
                toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            cb.commit()
            cb.waitUntilCompleted()
            XCTAssertEqual(cb.status, .completed)
            return composite
        }

        // At crossfade 0 with opaque A, B is culled and A's pillarbox bar stays opaque black.
        let atZero = try render(a, b, crossfade: 0)
        try assertPixel(atZero, x: 4, y: 2, equals: [55, 100, 150, 255])
        try assertPixel(atZero, x: 0, y: 2, equals: [0, 0, 0, 255])
        let zeroWithPlainB = try render(a, plainB, crossfade: 0)
        try assertPixel(zeroWithPlainB, x: 4, y: 2, equals: [55, 100, 150, 255])
        XCTAssertEqual(master.conversionCount, 0)

        // B's FX was never encoded at crossfade 0; encoding it now yields revision 1.
        let cbB = try command()
        let firstB = DeckFXOutput.encode(b, at: 1, into: cbB).0
        cbB.commit()
        cbB.waitUntilCompleted()
        XCTAssertEqual(firstB?.revision, 1)

        // Crossfade 0.5 Crossfade & Addition with two opaque decks match existing opaque math.
        let midCrossfade = try render(a, b, crossfade: 0.5, blendMode: 1)
        try assertPixel(midCrossfade, x: 4, y: 2, equals: [78, 70, 85, 255])
        try assertPixel(midCrossfade, x: 0, y: 2, equals: [50, 20, 10, 255])

        let midAddition = try render(a, b, crossfade: 0.5, blendMode: 2)
        try assertPixel(midAddition, x: 4, y: 2, equals: [155, 140, 170, 255])
        try assertPixel(midAddition, x: 0, y: 2, equals: [100, 40, 20, 255])

        // At crossfade 1 with opaque B, A is culled (plain A is not converted).
        let plainA = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: rawA, bottom: rawA),
                           renderState: .identity, sourceID: nil)
        let atOne = try render(plainA, b, crossfade: 1)
        try assertPixel(atOne, x: 4, y: 2, equals: [100, 40, 20, 255])
        XCTAssertEqual(master.conversionCount, 0)
    }

    func testMasterTransformIdentityKeepsCullingAndShrunkTransformShowsPiP() throws {
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)

        let colorA: [UInt8] = [180, 200, 150, 255]
        let colorB: [UInt8] = [40, 80, 100, 255]
        output.setChain(FXChain([FXInstance(.transform)]))
        let a = frame(try bgraPixels(width: 8, height: 4, top: colorA, bottom: colorA))
        let b = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: colorB, bottom: colorB),
                      renderState: .identity, sourceID: nil)

        // Identity Transform does not produce alpha, so B is culled at crossfade 0.
        let (cbIdentity, identityOut) = try XCTUnwrap(master.renderBlended(
            renderSessionID: session, frameA: a, frameB: b, targetTimestamp: 1,
            crossfade: 0, blendMode: 1, toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
        ))
        cbIdentity.commit()
        cbIdentity.waitUntilCompleted()
        try assertPixel(identityOut, x: 0, y: 0, equals: colorA)
        XCTAssertEqual(master.conversionCount, 0)

        // Shrunk Transform produces alpha, revealing B around the edges at crossfade 0.
        output.setChain(FXChain([FXInstance(.transform, parameters: ["scale": .slider(0.5)])]))
        let (cbShrunk, shrunkOut) = try XCTUnwrap(master.renderBlended(
            renderSessionID: session, frameA: a, frameB: b, targetTimestamp: 1,
            crossfade: 0, blendMode: 1, toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
        ))
        cbShrunk.commit()
        cbShrunk.waitUntilCompleted()
        try assertPixel(shrunkOut, x: 0, y: 0, equals: colorB)
        try assertPixel(shrunkOut, x: 4, y: 2, equals: colorA)
        XCTAssertEqual(master.conversionCount, 1)
    }

    private var animatedInvert: FXDefinition {
        var animated = FXDefinition.invert
        animated.animated = true
        return animated
    }

    /// Invert keeping its previous output, like Feedback, without blending it in.
    private var historyInvert: FXDefinition {
        var keeping = FXDefinition.invert
        keeping.needsPreviousFrame = true
        return keeping
    }

    // MARK: - Decks that read other decks

    /// Counts the frames a deck hands to the decks that read it.
    private final class Source: @unchecked Sendable {
        var frame: Frame?
        var calls = 0
    }

    private func source(_ output: DeckFXOutput, deck: Int, frame: Frame?) -> Source {
        let source = Source()
        source.frame = frame
        output.frameSource = { _ in
            source.calls += 1
            return source.frame
        }
        DeckFXOutput.register(output, as: deck)
        addTeardownBlock { DeckFXOutput.register(output, as: nil) }
        return source
    }

    /// Moves the picture up by half its height where the source deck is
    /// white, so the top shows the bottom.
    private func displace(from deck: Int) -> FXChain {
        FXChain([FXInstance(.displace, parameters: [
            "source": .dropdown("Deck \(deck)"), "amount": .slider(0.5), "angle": .slider(90),
        ])])
    }

    private let top: [UInt8] = [40, 80, 100, 255]
    private let bottom: [UInt8] = [180, 200, 150, 255]
    private let white: [UInt8] = [255, 255, 255, 255]

    func testDeckReadsAnotherDeckThatNothingElseDraws() throws {
        let other = DeckFXOutput(renderer: renderer)
        let deck2 = source(other, deck: 2, frame: Frame(
            pixelBuffer: try bgraPixels(width: 4, height: 4, top: white, bottom: white),
            renderState: .identity, sourceID: nil, fxOutput: other
        ))
        output.setChain(displace(from: 2))
        let input = frame(try bgraPixels(width: 8, height: 4, top: top, bottom: bottom))
        let result = try encode(input)
        // The top shows the bottom, though Deck 2 has no effects and no window drew it.
        try assertPixel(result.texture, x: 4, y: 0, equals: bottom)
        XCTAssertEqual(deck2.calls, 1)
        // Deck 2's picture did not change, so its readers reuse their result.
        XCTAssertEqual(try encode(input).revision, result.revision)
        deck2.frame = Frame(pixelBuffer: try bgraPixels(width: 4, height: 4, top: white, bottom: white),
                            renderState: .identity, sourceID: nil, fxOutput: other)
        // A new picture is read from the next tick on.
        XCTAssertEqual(try encode(input).revision, result.revision)
        XCTAssertEqual(try encode(input, at: 2).revision, result.revision + 1)
    }

    /// The decks Master draws note it, a deck its chains read included: that
    /// deck's own view then draws for Master's time, so the chain runs once.
    func testMasterNotesTheDecksItDrawsAndTheDecksTheyRead() throws {
        let other = DeckFXOutput(renderer: renderer)
        _ = source(other, deck: 2, frame: Frame(
            pixelBuffer: try bgraPixels(width: 4, height: 4, top: white, bottom: white),
            renderState: .identity, sourceID: nil, fxOutput: other
        ))
        output.setChain(displace(from: 2))
        let input = frame(try bgraPixels(width: 8, height: 4, top: top, bottom: bottom))
        // A deck's own view draws them for itself.
        _ = try encode(input)
        XCTAssertFalse(output.drawnByMaster(since: 0))
        XCTAssertFalse(other.drawnByMaster(since: 0))
        let cb = try command()
        _ = DeckFXOutput.encode(input, nil, reading: 0, at: 2, into: cb, byMasterAt: 5)
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertTrue(output.drawnByMaster(since: 5))
        XCTAssertTrue(other.drawnByMaster(since: 5))
        XCTAssertFalse(other.drawnByMaster(since: 5.1))
    }

    func testEmptyOrMissingSourceDeckLeavesThePictureAlone() throws {
        let other = DeckFXOutput(renderer: renderer)
        let deck2 = source(other, deck: 2, frame: nil)
        output.setChain(displace(from: 2))
        let input = frame(try bgraPixels(width: 8, height: 4, top: top, bottom: bottom))
        try assertPixel(try encode(input).texture, x: 4, y: 0, equals: top)
        XCTAssertEqual(deck2.calls, 1)
        // A deck loaded later is read from then on.
        deck2.frame = Frame(pixelBuffer: try bgraPixels(width: 4, height: 4, top: white, bottom: white),
                            renderState: .identity, sourceID: nil, fxOutput: other)
        try assertPixel(try encode(input, at: 2).texture, x: 4, y: 0, equals: bottom)
        // Deck 3 is not open.
        output.setChain(displace(from: 3))
        try assertPixel(try encode(input, at: 3).texture, x: 4, y: 0, equals: top)
    }

    func testChainsThatReadNoDeckNeverTouchOtherDecks() throws {
        let other = DeckFXOutput(renderer: renderer)
        let deck2 = source(other, deck: 2, frame: Frame(
            pixelBuffer: try bgraPixels(width: 4, height: 4, top: white, bottom: white),
            renderState: .identity, sourceID: nil, fxOutput: other
        ))
        output.setChain(FXChain([FXInstance(.invert)]))
        _ = try encode(frame(try pixels()))
        // Reading Deck 2 at Amount 0 is no step at all.
        output.setChain(FXChain([FXInstance(.displace, parameters: ["source": .dropdown("Deck 2"), "amount": .slider(0)])]))
        let cb = try command()
        XCTAssertNil(DeckFXOutput.encode(frame(try pixels()), at: 2, into: cb).0)
        XCTAssertEqual(cb.status, .notEnqueued)
        XCTAssertEqual(deck2.calls, 0)
    }

    func testDeckReadingItselfReadsItsInput() throws {
        let deck1 = source(output, deck: 1, frame: nil)
        output.setChain(FXChain([FXInstance(.displace, parameters: [
            "source": .dropdown("Deck 1"), "amount": .slider(0.5), "angle": .slider(90),
        ])]))
        // Its white top half moves up, which brings the bottom half up into it.
        let result = try encode(frame(try bgraPixels(width: 8, height: 4, top: white, bottom: bottom)))
        try assertPixel(result.texture, x: 4, y: 1, equals: bottom)
        XCTAssertEqual(deck1.calls, 0)
    }

    func testDecksReadingEachOtherFollowOneFrameLateWithoutDeadlock() throws {
        let other = DeckFXOutput(renderer: renderer)
        _ = source(output, deck: 1, frame: nil)
        _ = source(other, deck: 2, frame: nil)
        output.setChain(displace(from: 2))
        other.setChain(displace(from: 1))
        let a = frame(try bgraPixels(width: 8, height: 4, top: top, bottom: bottom))
        let b = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: white, bottom: white),
                      renderState: .identity, sourceID: nil, fxOutput: other)

        // Deck 1 draws Deck 2 first. Deck 2 then reads Deck 1's last frame,
        // none yet, so only Deck 1 moves.
        let first = try command()
        let (deckA, deckB) = DeckFXOutput.encode(a, b, at: 1, into: first)
        first.commit()
        first.waitUntilCompleted()
        XCTAssertEqual(first.status, .completed)
        try assertPixel(try XCTUnwrap(deckA).texture, x: 4, y: 0, equals: bottom)
        try assertPixel(try XCTUnwrap(deckB).texture, x: 4, y: 3, equals: white)

        // Each deck's own display link, on its own thread, many times over.
        let group = DispatchGroup()
        let queue = renderer.commandQueue
        for (index, frame) in [a, b].enumerated() {
            DispatchQueue.global().async(group: group) {
                for tick in 0..<200 {
                    guard let buffer = queue.makeCommandBuffer() else { continue }
                    let time = 2 + Double(tick) / 60 + Double(index) / 240
                    if DeckFXOutput.encode(frame, at: time, into: buffer).0 != nil || buffer.status == .enqueued {
                        buffer.commit()
                    }
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 20), .success)
        let last = try command()
        last.commit()
        last.waitUntilCompleted()
        XCTAssertEqual(last.status, .completed)
    }

    func testDecksReadingEachOtherStepOnceATickHoweverManyWindowsDrawThem() throws {
        let other = DeckFXOutput(renderer: renderer)
        _ = source(output, deck: 1, frame: nil)
        _ = source(other, deck: 2, frame: nil)
        output.setChain(displace(from: 2))
        other.setChain(displace(from: 1))
        let a = frame(try bgraPixels(width: 8, height: 4, top: top, bottom: bottom))
        let b = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: white, bottom: white),
                      renderState: .identity, sourceID: nil, fxOutput: other)
        func encode(_ first: Frame, _ second: Frame, at time: Double) throws -> (UInt64, UInt64) {
            let cb = try command()
            let (left, right) = DeckFXOutput.encode(first, second, at: time, into: cb)
            cb.commit()
            cb.waitUntilCompleted()
            return (try XCTUnwrap(left).revision, try XCTUnwrap(right).revision)
        }
        _ = try encode(a, b, at: 1)
        let (deck1, deck2) = try encode(a, b, at: 2)
        // Deck 2's window, Master and a fullscreen output, in the same tick.
        let (again2, again1) = try encode(b, a, at: 2 + 1.0 / 240)
        XCTAssertEqual(again1, deck1)
        XCTAssertEqual(again2, deck2)
        let (later1, later2) = try encode(a, b, at: 2 - 1.0 / 240)
        XCTAssertEqual(later1, deck1)
        XCTAssertEqual(later2, deck2)
        // The next tick steps the loop once more.
        let (next1, next2) = try encode(a, b, at: 3)
        XCTAssertEqual(next1, deck1 + 1)
        XCTAssertEqual(next2, deck2 + 1)
    }

    func testTurningAKnobInALoopKeepsTheOtherDeckBent() throws {
        let other = DeckFXOutput(renderer: renderer)
        _ = source(output, deck: 1, frame: nil)
        _ = source(other, deck: 2, frame: nil)
        output.setChain(displace(from: 2))
        other.setChain(displace(from: 1))
        let a = frame(try bgraPixels(width: 8, height: 4, top: white, bottom: white))
        let b = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: top, bottom: bottom),
                      renderState: .identity, sourceID: nil, fxOutput: other)
        func encode(at time: Double) throws -> DeckFXOutput.Result {
            let cb = try command()
            let (_, deck2) = DeckFXOutput.encode(a, b, at: time, into: cb)
            cb.commit()
            cb.waitUntilCompleted()
            return try XCTUnwrap(deck2)
        }
        _ = try encode(at: 1)
        try assertPixel(try encode(at: 2).texture, x: 4, y: 0, equals: bottom)
        // Deck 1's Angle moves; Deck 2 still reads Deck 1's last frame.
        output.setChain(FXChain([FXInstance(.displace, parameters: [
            "source": .dropdown("Deck 2"), "amount": .slider(0.5), "angle": .slider(80),
        ])]))
        try assertPixel(try encode(at: 3).texture, x: 4, y: 0, equals: bottom)
    }

    func testDeckThatEmptiesInALoopLeavesNoOldPictureBehind() throws {
        let other = DeckFXOutput(renderer: renderer)
        _ = source(output, deck: 1, frame: nil)
        _ = source(other, deck: 2, frame: nil)
        output.setChain(displace(from: 2))
        other.setChain(displace(from: 1))
        let a = frame(try bgraPixels(width: 8, height: 4, top: white, bottom: white))
        let b = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: top, bottom: bottom),
                      renderState: .identity, sourceID: nil, fxOutput: other)
        let first = try command()
        _ = DeckFXOutput.encode(a, b, at: 1, into: first)
        first.commit()
        first.waitUntilCompleted()

        // Deck 1 unloads but keeps its effects, and Master still shows it.
        let empty = Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil, fxOutput: output)
        let second = try command()
        let (deckA, deckB) = DeckFXOutput.encode(empty, b, at: 2, into: second)
        second.commit()
        second.waitUntilCompleted()
        XCTAssertNil(deckA)
        try assertPixel(try XCTUnwrap(deckB).texture, x: 4, y: 0, equals: top)
    }

    func testDeckShownWithoutEffectsStillGivesItsPictureToReaders() throws {
        _ = source(output, deck: 1, frame: nil)
        // Its effects were removed after Master copied the frame.
        let a = frame(try bgraPixels(width: 8, height: 4, top: white, bottom: white))
        let cb = try command()
        let (left, _, pictures) = DeckFXOutput.encode(a, nil, reading: 1 << 1, at: 1, into: cb)
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertNil(left)
        try assertPixel(try XCTUnwrap(pictures[1]), x: 4, y: 0, equals: white)
    }

    func testMasterChainReadsADeck() throws {
        let master = try XCTUnwrap(MasterMixerRenderer())
        let session = master.activate()
        defer { master.deactivate(renderSessionID: session) }
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.drawableSize = CGSize(width: 8, height: 4)
        let other = DeckFXOutput(renderer: renderer)
        let deck2 = source(other, deck: 2, frame: Frame(
            pixelBuffer: try bgraPixels(width: 4, height: 4, top: white, bottom: white),
            renderState: .identity, sourceID: nil, fxOutput: other
        ))
        let a = Frame(pixelBuffer: try bgraPixels(width: 8, height: 4, top: top, bottom: bottom),
                      renderState: .identity, sourceID: nil)
        func render(opacity: Float) throws -> MTLTexture {
            let (cb, composite) = try XCTUnwrap(master.renderBlended(
                renderSessionID: session, frameA: a, frameB: nil, targetTimestamp: 1, crossfade: 0,
                opacity: opacity, fxChain: displace(from: 2),
                toDrawable: try XCTUnwrap(layer.nextDrawable()), viewSize: layer.drawableSize
            ))
            cb.commit()
            cb.waitUntilCompleted()
            XCTAssertEqual(cb.status, .completed)
            return composite
        }
        try assertPixel(try render(opacity: 1), x: 4, y: 0, equals: bottom)
        XCTAssertEqual(deck2.calls, 1)
        // Black Master reads no deck.
        _ = try render(opacity: 0)
        XCTAssertEqual(deck2.calls, 1)
    }

    // MARK: - GPU fixtures

    private func bgraPixels(width: Int, height: Int, top: [UInt8], bottom: [UInt8]) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pb)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        for y in 0..<height {
            let row = (base + y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
            let pixel = y < height / 2 ? top : bottom
            for x in 0..<width {
                for c in 0..<4 { row[x * 4 + c] = pixel[c] }
            }
        }
        return buffer
    }

    private func assertPixel(_ texture: MTLTexture, x: Int, y: Int, equals expected: [UInt8],
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let cb = try command()
        let bytes = try XCTUnwrap(renderer.device.makeBuffer(length: 256, options: .storageModeShared))
        let blit = try XCTUnwrap(cb.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: x, y: y, z: 0),
                  sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: bytes, destinationOffset: 0,
                  destinationBytesPerRow: 256, destinationBytesPerImage: 256)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertEqual(cb.status, .completed, file: file, line: line)
        let actual = bytes.contents().assumingMemoryBound(to: UInt8.self)
        for c in 0..<4 {
            XCTAssertEqual(Int(actual[c]), Int(expected[c]), accuracy: 1, file: file, line: line)
        }
    }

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
