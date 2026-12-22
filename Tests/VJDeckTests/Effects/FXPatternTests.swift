import Metal
import XCTest

/// Beat patterns (#241) of On/Off, checkboxes and dropdowns: the cells and options, how they are
/// saved, and how a chain runs them.
final class FXPatternTests: XCTestCase {
    private let mirror = FXControl.parameter("mirror")
    private let shape = FXControl.parameter("shape")

    // MARK: - Cells and options

    /// At a step of one beat the cells are the BPM Clock window's; at a quarter all 16 pass in a bar.
    func testCellsFollowTheClock() {
        for beats in [-17.2, -1, -0.01, 0, 0.99, 1, 15.9, 16, 1234.5] {
            XCTAssertEqual(FXPattern.cellIndex(atBeats: beats, step: 1), BeatClockBeatState(beats: beats).cell, "\(beats)")
        }
        XCTAssertEqual((0..<17).map { FXPattern.cellIndex(atBeats: Double($0) * 0.25, step: 0.25) }, Array(0..<16) + [0])
        XCTAssertEqual(FXPattern.cellIndex(atBeats: 63.9, step: 4), 15)
        XCTAssertEqual(FXPattern.cellIndex(atBeats: .nan, step: 1), 0)
        XCTAssertEqual(FXPattern.cellIndex(atBeats: -.infinity, step: 1), 0)
    }

    /// Lit cells hold the opposite of the set value, whichever that is.
    func testACheckboxIsTheOppositeOfItsSetValueInLitCells() {
        func values(base: Bool) -> [Float] {
            let effect = FXInstance(.tile, parameters: ["mirror": .toggle(base)],
                                    patterns: [mirror: FXPattern(.cells(FXPattern.alternating))])
            let curve = effect.patternCurve(for: mirror)!
            return (0..<4).map { curve.value(atBeats: Double($0) + 0.5) }
        }
        XCTAssertEqual(values(base: false), [1, 0, 1, 0], "on at beats 1 and 3")
        XCTAssertEqual(values(base: true), [0, 1, 0, 1], "on at beats 2 and 4")
    }

    func testNextGoesOnFromWhereTheOptionWasSet() {
        let curve = FXPatternCurve(FXPattern(.options(.next), step: 4), base: 1, count: 3, start: 9)
        XCTAssertEqual([8, 11.9, 12, 16, 20].map { curve.value(atBeats: $0) }, [1, 1, 2, 0, 1])
        XCTAssertEqual(curve.value(atBeats: 7), 0, "the clock can go back")
        XCTAssertEqual(curve.values, [0, 1, 2])
    }

    func testRandomNeverShowsAnOptionTwiceInARow() {
        for count in [2, 3, 4, 7] {
            for seed: UInt64 in 0..<4 {
                let curve = FXPatternCurve(FXPattern(.options(.random)), base: 1, count: count, start: 5, seed: seed)
                XCTAssertEqual(curve.value(atBeats: 5.5), 1, "the set option shows when it is set")
                let shown = (-200..<200).map { Int(curve.value(atBeats: Double($0) + 0.3)) }
                XCTAssertEqual(shown, (-200..<200).map { Int(curve.value(atBeats: Double($0) + 0.9)) })
                for (before, after) in zip(shown, shown.dropFirst()) { XCTAssertNotEqual(before, after) }
                XCTAssertEqual(Set(shown), Set(0..<count), "\(count) options, seed \(seed)")
            }
        }
    }

    func testALitRunStartsWithItsFirstCell() {
        // Cells 15, 0 and 1 are lit: one run across the end.
        let curve = FXPatternCurve(FXPattern(.cells(0b1000_0000_0000_0011), step: 0.5), base: 1, count: 2)
        for (beats, since) in [(7.6, 0.1), (8.0, 0.5), (8.75, 1.25)] {
            let run = curve.litRun(atBeats: beats)
            XCTAssertEqual(run.first, 15)
            XCTAssertEqual(run.beats, since, accuracy: 1e-9)
        }
        XCTAssertEqual(curve.litRun(atBeats: 16.2).first, 31)
        XCTAssertEqual(curve.litRun(atBeats: 0.1).first, -1)
        XCTAssertEqual(curve.litRun(atBeats: 0.1).beats, 0.6, accuracy: 1e-9)
        let run = curve.litRun(atBeats: 8)
        XCTAssertTrue(run.goesOn(from: 15))
        XCTAssertTrue(run.goesOn(from: 31), "a loop took the clock back")
        XCTAssertFalse(run.goesOn(from: -1), "the pass before")
        XCTAssertFalse(run.goesOn(from: 17), "other cells")
    }

    func testEditingAndTitles() {
        var pattern = FXPattern(.cells(0))
        pattern.setLit(0, true)
        pattern.setLit(15, true)
        pattern.setLit(16, true)
        XCTAssertEqual(pattern.cells, 0x8001)
        pattern.setLit(0, false)
        XCTAssertFalse(pattern.isLit(0))
        XCTAssertTrue(pattern.isLit(15))
        XCTAssertEqual(FXPattern(.cells(1), step: 0.25).shortTitle, "Steps · ¼")
        XCTAssertEqual(FXPattern(.options(.random), step: 4).shortTitle, "Random · Bar")
        XCTAssertEqual(FXPattern.stepChoices.map { FXPattern(.cells(1), step: $0).stepIndex }, [0, 1, 2, 3])
        XCTAssertEqual(FXPattern(.cells(1), step: 2).stepIndex, 2, "a step in between shows the nearest choice")
        XCTAssertEqual(FXPattern(.cells(1), step: .nan).step, 1)
    }

    func testWhichControlsTakeAPattern() {
        XCTAssertEqual(FXDefinition.tile.defaultPattern(mirror), FXPattern(.cells(FXPattern.alternating)))
        XCTAssertEqual(FXDefinition.blur.defaultPattern(.on), FXPattern(.cells(FXPattern.alternating)))
        XCTAssertEqual(FXDefinition.halftone.defaultPattern(shape), FXPattern(.options(.next), step: 4))
        for definition in FXDefinition.all {
            XCTAssertEqual(definition.patternCount(.on), 2)
            XCTAssertNil(definition.patternCount(.mix))
            for parameter in definition.parameters {
                let control = FXControl.parameter(parameter.id)
                XCTAssertFalse(definition.canAutomate(control) && definition.patternCount(control) != nil, "one or the other")
            }
        }
        let effect = FXInstance(.halftone, patterns: [shape: FXPattern(.cells(1)), .mix: FXPattern(.cells(1)),
                                                      .on: FXPattern(.options(.next))])
        XCTAssertTrue(effect.patterns.isEmpty, "patterns a control cannot run are dropped")
    }

    // MARK: - Saving

    func testPatternsAreSavedBesideTheShapes() throws {
        let effect = FXInstance(.halftone, automations: [.mix: FXAutomation(shape: .gate)], patterns: [
            .on: FXPattern(.cells(0b1_0001), step: 0.5), shape: FXPattern(.options(.random), step: 4, isOn: false),
        ])
        let data = try JSONEncoder().encode(effect)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try XCTUnwrap(object["automation"] as? [String: [String: Any]])
        XCTAssertEqual(Set(records.keys), ["mix", "on", "shape"])
        XCTAssertEqual(records["on"]?["cells"] as? String, "1000100000000000", "from the first cell")
        XCTAssertEqual(records["shape"]?["order"] as? String, "random")
        let decoded = try JSONDecoder().decode(FXInstance.self, from: data)
        XCTAssertEqual(decoded.patterns, effect.patterns)
        XCTAssertEqual(decoded.automations, effect.automations)
        XCTAssertTrue(decoded.hasSameContent(as: effect))
        XCTAssertEqual(effect.withNewID().patterns, effect.patterns)
        var changed = effect
        changed.patterns[.on]?.setLit(3, true)
        XCTAssertFalse(changed.hasSameContent(as: effect))
        // Where the pattern was started belongs to the clock now running.
        var started = effect
        started.startPattern(shape, atBeats: 7)
        started.startPattern(.on, atBeats: 7)
        XCTAssertEqual(started.patternStarts, [shape: 7])
        XCTAssertTrue(started.hasSameContent(as: effect))
    }

    func testPatternsFromALaterBuildAreKeptUntilThatControlIsSet() throws {
        let record: [String: Any] = ["kindID": "halftone", "automation": [
            "on": ["cells": "101"], "shape": ["order": "shuffle"], "mode": ["cells": "1010101010101010"],
            "mix": ["shape": "wave"],
        ]]
        var effect = try JSONDecoder().decode(FXInstance.self, from: JSONSerialization.data(withJSONObject: record))
        XCTAssertTrue(effect.patterns.isEmpty)
        XCTAssertEqual(effect.automations, [.mix: FXAutomation(shape: .wave)])
        func saved() throws -> [String: [String: Any]] {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(effect)) as? [String: Any]
            return try XCTUnwrap(object?["automation"] as? [String: [String: Any]])
        }
        XCTAssertEqual(Set(try saved().keys), ["on", "shape", "mode", "mix"])
        effect.patterns[.on] = FXPattern(.cells(1))
        XCTAssertEqual(try saved()["on"]?["cells"] as? String, "1000000000000000")
        XCTAssertEqual(try saved()["shape"]?["order"] as? String, "shuffle")
        effect.removeAutomation(.on)
        effect.removeAutomation(shape)
        XCTAssertEqual(Set(try saved().keys), ["mode", "mix"], "Remove forgets the later build's too")
    }

    // MARK: - Chains

    func testACheckboxPatternMovesItsSlotAndConditionsHoldForBothValues() throws {
        let chain = FXChain([FXInstance(.tile, patterns: [mirror: FXPattern(.cells(1))])])
        let step = try XCTUnwrap(chain.steps.first)
        XCTAssertTrue(chain.isAnimated)
        XCTAssertTrue(chain.drawsForEachView)
        let slot = try XCTUnwrap(FXDefinition.tile.parameters.firstIndex { $0.id == "mirror" })
        func value(_ beats: Double) -> Float {
            withUnsafeBytes(of: step.uniforms(atBeats: beats).parameters) { $0.bindMemory(to: SIMD4<Float>.self)[slot].x }
        }
        XCTAssertEqual([0.5, 1.5, 16.5].map(value), [1, 0, 1])

        // Show Matte is opaque; the key it covers half the time is not.
        let still = FXChain([FXInstance(.chromaKey, parameters: ["matte": .toggle(true)])])
        XCTAssertFalse(still.producesAlpha)
        let blinking = FXChain([FXInstance(.chromaKey, parameters: ["matte": .toggle(true)],
                                           patterns: [.parameter("matte"): FXPattern(.cells(1))])])
        XCTAssertTrue(blinking.producesAlpha)
        let off = FXChain([FXInstance(.chromaKey, parameters: ["matte": .toggle(true)],
                                      patterns: [.parameter("matte"): FXPattern(.cells(1), isOn: false)])])
        XCTAssertFalse(off.producesAlpha)
        XCTAssertFalse(off.isAnimated)

        // With its cells all alike it sets the checkbox and moves nothing.
        for (cells, matte) in [(UInt16.max, false), (0, true)] {
            let fixed = FXChain([FXInstance(.chromaKey, parameters: ["matte": .toggle(true)],
                                            patterns: [.parameter("matte"): FXPattern(.cells(cells))])])
            XCTAssertFalse(fixed.isAnimated)
            XCTAssertFalse(fixed.followsBeat)
            XCTAssertEqual(fixed.producesAlpha, !matte)
            let same = FXChain([FXInstance(.chromaKey, parameters: ["matte": .toggle(matte)])])
            withUnsafeBytes(of: try XCTUnwrap(fixed.steps.first).uniforms.parameters) { fixed in
                withUnsafeBytes(of: same.steps[0].uniforms.parameters) { XCTAssertTrue(fixed.elementsEqual($0)) }
            }
        }
    }

    func testOnOffsPatternRunsOnlyWhileTheEffectIsOn() throws {
        func chain(enabled: Bool = true, _ cells: UInt16) -> FXChain {
            FXChain([FXInstance(.invert, enabled: enabled, patterns: [.on: FXPattern(.cells(cells))])])
        }
        let gated = chain(1)
        XCTAssertEqual(gated.steps.count, 1)
        XCTAssertTrue(gated.followsBeat)
        XCTAssertTrue(gated.isAnimated)
        XCTAssertTrue(chain(enabled: false, 1).steps.isEmpty, "Off wins over the pattern")
        XCTAssertTrue(chain(0).steps.isEmpty, "no lit cell never runs")
        let lit = chain(.max)
        XCTAssertNil(lit.steps.first?.gate)
        XCTAssertFalse(lit.isAnimated, "every cell lit is simply on")
        XCTAssertEqual(lit.steps.count, 1)
    }

    /// A Source that changes reads every deck it comes to.
    func testAMovingSourceReadsEachDeck() throws {
        let source = FXControl.parameter("source")
        XCTAssertEqual(FXChain([FXInstance(.displace)]).sourceDecks, 1 << 2)
        let chain = FXChain([FXInstance(.displace, patterns: [source: FXPattern(.options(.next))])])
        XCTAssertEqual(chain.sourceDecks, 0b11110)
        let step = try XCTUnwrap(chain.steps.first)
        XCTAssertEqual((0..<5).map { step.sourceDeck(with: step.uniforms(atBeats: Double($0))) }, [2, 3, 4, 1, 2])
    }

    // MARK: - Rendering

    private struct Rig {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let processor: FXProcessor
        let clock = BeatClock()
        let start = FXProcessor.timeEpoch + 12
        let input: MTLTexture

        /// Runs the chain `seconds` in, `beats` into the count, and returns the result with its
        /// commands run.
        func draw(_ chain: FXChain, at seconds: Double, beats: Double, bpm: Double) throws -> MTLTexture {
            clock.setSource(.free(BeatTimeline(bpm: bpm, anchorTime: start + seconds, beatAtAnchor: beats)))
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let result = processor.process(input: input, chain: chain, targetTimestamp: start + seconds, commandBuffer: buffer)
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
            return result
        }

        /// At 60 BPM: a beat is a second.
        func draw(_ chain: FXChain, atBeats beats: Double) throws -> MTLTexture {
            try draw(chain, at: beats, beats: beats, bpm: 60)
        }

        func pixel(_ chain: FXChain, atBeats beats: Double) throws -> [UInt8] {
            try pixel(draw(chain, atBeats: beats))
        }

        func pixel(_ texture: MTLTexture) throws -> [UInt8] {
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let readback = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
            let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: readback,
                      destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            return Array(UnsafeBufferPointer(start: readback.contents().assumingMemoryBound(to: UInt8.self), count: 4))
        }
    }

    private func rig() throws -> Rig {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        _ = try FXPipelines.shared(device: device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .renderTarget]
        let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        input.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: [UInt8]([32, 96, 192, 255]), bytesPerRow: 4)
        let rig = Rig(device: device, queue: try XCTUnwrap(device.makeCommandQueue()), processor: FXProcessor(device: device),
                      input: input)
        rig.processor.beatClock = rig.clock
        return rig
    }

    func testTheEffectShowsOnlyInLitCells() throws {
        let rig = try rig()
        let chain = FXChain([FXInstance(.invert, patterns: [.on: FXPattern(.cells(FXPattern.alternating))])])
        let version = chain.version
        XCTAssertEqual(try rig.pixel(chain, atBeats: 0.1), [223, 159, 63, 255])
        XCTAssertTrue(try rig.draw(chain, atBeats: 1.1) === rig.input, "a dark cell passes the picture through")
        XCTAssertEqual(try rig.pixel(chain, atBeats: 2.1), [223, 159, 63, 255])
        XCTAssertEqual(chain.version, version, "no cell sets the chain up again")
        // The next effect goes on with what the resting one passes.
        let pair = FXChain([FXInstance(.invert, patterns: [.on: FXPattern(.cells(1))]), FXInstance(.invert)])
        XCTAssertEqual(try rig.pixel(pair, atBeats: 3.1), [223, 159, 63, 255])
        XCTAssertEqual(try rig.pixel(pair, atBeats: 16.1), [32, 96, 192, 255])
    }

    /// Stored frames go on in dark cells, and Feedback's trail does not.
    func testRestingEffectsKeepPastInputsButNotATrail() throws {
        let rig = try rig()
        let echo = FXChain([FXInstance(.echo, patterns: [.on: FXPattern(.cells(1))])])
        _ = try rig.draw(echo, atBeats: 1.1)
        rig.processor.waitForFrameRings()
        for frame in 0..<6 { _ = try rig.draw(echo, atBeats: 1.2 + Double(frame) * 0.1) }
        XCTAssertEqual(rig.processor.captureCount, 6, "one frame each 100 ms while it rests")

        let trail = FXChain([FXInstance(.feedback, patterns: [.on: FXPattern(.cells(0b11), step: 0.25)])])
        let other = try self.rig()
        _ = try other.draw(trail, atBeats: 0.1)
        _ = try other.draw(trail, atBeats: 0.2)
        let textures = other.processor.textureCount
        _ = try other.draw(trail, atBeats: 0.6)
        XCTAssertFalse(other.processor.hasTrailForTesting)
        _ = try other.draw(trail, atBeats: 4.1)
        XCTAssertTrue(other.processor.hasTrailForTesting)
        XCTAssertEqual(other.processor.textureCount, textures, "its storage is kept")
    }

    /// A trail ends with its run of lit cells also when nothing was drawn in the dark ones, as on
    /// a deck Master faded out meanwhile. A loop that takes the clock back into the run keeps it.
    func testATrailDoesNotComeBackInTheNextRun() throws {
        func pixels(from beats: Double, to beatsAfter: Double, after seconds: Double = 0.1) throws -> [UInt8] {
            let rig = try rig()
            let chain = FXChain([FXInstance(.feedback, parameters: ["amount": .slider(0.9)],
                                            patterns: [.on: FXPattern(.cells(0b0101), step: 1)])])
            _ = try rig.draw(chain, at: 0.4, beats: beats, bpm: 120)
            rig.input.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: [UInt8]([0, 0, 0, 255]), bytesPerRow: 4)
            return try rig.pixel(rig.draw(chain, at: 0.4 + seconds, beats: beatsAfter, bpm: 120))
        }
        XCTAssertEqual(try pixels(from: 0.8, to: 2.1, after: 0.65), [0, 0, 0, 255])
        XCTAssertEqual(try pixels(from: 0.8, to: 16.1, after: 0.9), [0, 0, 0, 255], "the same cells a pass later")
        XCTAssertGreaterThan(try pixels(from: 0.8, to: 0.9)[2], 0, "the same run goes on with it")
        XCTAssertGreaterThan(try pixels(from: 16.8, to: 0.1)[2], 0, "and so does one a loop goes back to")
    }

    /// Turning off a cell already played moves where the run starts, but the effect never stopped.
    func testATrailGoesOnWhenEarlierCellsAreEdited() throws {
        let rig = try rig()
        var chain = FXChain([FXInstance(.feedback, parameters: ["amount": .slider(0.9)],
                                        patterns: [.on: FXPattern(.cells(0x00FF))])])
        _ = try rig.draw(chain, at: 2.75, beats: 5.5, bpm: 120)
        rig.input.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: [UInt8]([0, 0, 0, 255]), bytesPerRow: 4)
        chain.effects[0].patterns[.on]?.setLit(2, false)
        XCTAssertGreaterThan(try rig.pixel(rig.draw(chain, at: 2.767, beats: 5.534, bpm: 120))[2], 0)
    }

    /// Strobe flashes as a cell lights, whenever the effect was turned on.
    func testStrobeStartsAgainWithEachLitRun() throws {
        let rig = try rig()
        // Half a second lit, half dark, at 1 Hz: without the restart, beat 1.5 falls in the gap.
        let chain = FXChain([FXInstance(.strobe, parameters: ["speed": .slider(1)],
                                        patterns: [.on: FXPattern(.cells(0b1001), step: 0.5)])])
        XCTAssertEqual(try rig.pixel(chain, atBeats: 0.01), [255, 255, 255, 255])
        XCTAssertEqual(try rig.pixel(chain, atBeats: 0.6), [32, 96, 192, 255])
        XCTAssertEqual(try rig.pixel(chain, atBeats: 1.51), [255, 255, 255, 255])
        // Turned on in the middle of a lit run, it flashes at once.
        let late = FXChain([FXInstance(.strobe, parameters: ["speed": .slider(1)],
                                       patterns: [.on: FXPattern(.cells(0b0111), step: 0.5)])])
        XCTAssertEqual(try rig.pixel(late, atBeats: 8.7), [255, 255, 255, 255])
    }

    /// A deck's loop that comes back to the same lit cell flashes each time.
    func testStrobeStartsAgainInALoop() throws {
        let rig = try rig()
        // Two beats at 120 BPM and 0.6 Hz: the second pass falls in the first flash's gap.
        let chain = FXChain([FXInstance(.strobe, parameters: ["speed": .slider(0.6)],
                                        patterns: [.on: FXPattern(.cells(FXPattern.alternating))])])
        XCTAssertEqual(try rig.pixel(rig.draw(chain, at: 0.1, beats: 0.2, bpm: 120)), [255, 255, 255, 255])
        XCTAssertEqual(try rig.pixel(rig.draw(chain, at: 0.6, beats: 1.2, bpm: 120)), [32, 96, 192, 255])
        XCTAssertEqual(try rig.pixel(rig.draw(chain, at: 1.1, beats: 0.2, bpm: 120)), [255, 255, 255, 255])
    }

    /// A keyer in a dark cell keys nothing, but an echo after it still shows frames it keyed.
    func testAlphaFollowsTheStepsThatRan() throws {
        let rig = try rig()
        let keyer = FXInstance(.lumaKey, patterns: [.on: FXPattern(.cells(FXPattern.alternating))])
        func alpha(_ chain: FXChain, atBeats beats: Double) throws -> Bool {
            _ = try rig.draw(chain, atBeats: beats)
            // Echo and Time Glitch show their stored frames once those textures, made elsewhere, are here.
            rig.processor.waitForFrameRings()
            return rig.processor.producedAlpha
        }
        let alone = FXChain([keyer, FXInstance(.invert)])
        XCTAssertEqual(try [0.5, 1.5, 2.5].map { try alpha(alone, atBeats: $0) }, [true, false, true])
        for later in [FXDefinition.echo, .timeGlitch, .feedback] {
            let chain = FXChain([keyer, FXInstance(later)])
            XCTAssertEqual(try [4.5, 5.5].map { try alpha(chain, atBeats: $0) }, [true, true], later.id)
            let before = FXChain([FXInstance(later), keyer])
            XCTAssertEqual(try [6.5, 7.5].map { try alpha(before, atBeats: $0) }, [true, false], later.id)
        }
        XCTAssertFalse(try alpha(FXChain([]), atBeats: 8.5))
    }

    /// A loop that comes back into the middle of a run lights the effect there, not at the beat
    /// the run would have begun on: at 0.6 Hz that is in the gap on every pass.
    func testStrobeStartsWhereALoopEntersARun() throws {
        let rig = try rig()
        let chain = FXChain([FXInstance(.strobe, parameters: ["speed": .slider(0.6)],
                                        patterns: [.on: FXPattern(.cells(0b0111))])])
        // From beat 2 at 120 BPM: cell 2 is lit, and the one or three cells after it are dark.
        var start = 0.0
        for beats in [2.0, 2, 2, 4, 4, 4] {
            XCTAssertEqual(try rig.pixel(rig.draw(chain, at: start + 0.01, beats: 2.02, bpm: 120)), [255, 255, 255, 255])
            for dark in stride(from: 1.1, to: beats, by: 0.4) {
                XCTAssertEqual(try rig.pixel(rig.draw(chain, at: start + dark / 2, beats: 2 + dark, bpm: 120)),
                               [32, 96, 192, 255])
            }
            start += beats / 2
        }
    }

    /// Removing the pattern in a dark cell turns the effect on, so it flashes at once. In a lit
    /// cell it was on all along, and goes on.
    func testStrobeFlashesWhenItsPatternIsRemovedInTheDark() throws {
        let rig = try rig()
        let flash: [UInt8] = [255, 255, 255, 255], gap: [UInt8] = [32, 96, 192, 255]
        var chain = FXChain([FXInstance(.strobe, parameters: ["speed": .slider(1)],
                                        patterns: [.on: FXPattern(.cells(FXPattern.alternating))])])
        XCTAssertEqual(try rig.pixel(chain, atBeats: 0), flash)
        XCTAssertEqual(try rig.pixel(chain, atBeats: 1.3), gap, "dark")
        chain.effects[0].patterns = [:]
        XCTAssertEqual(try rig.pixel(chain, atBeats: 1.6), flash)
        XCTAssertEqual(try rig.pixel(chain, atBeats: 2.2), gap, "0.6 s since then")
        chain.effects[0].patterns = [.on: FXPattern(.cells(FXPattern.alternating))]
        XCTAssertEqual(try rig.pixel(chain, atBeats: 4.1), flash)
        chain.effects[0].patterns = [:]
        XCTAssertEqual(try rig.pixel(chain, atBeats: 4.7), gap, "0.7 s since the beat")
    }

    /// Two views draw a little apart, so one can see a run end before the other: the later one
    /// goes on with the start the effect had, here when it was turned on in the middle of the run.
    func testAViewBehindKeepsStrobesPhasePastTheEndOfARun() throws {
        let rig = try rig()
        let chain = FXChain([FXInstance(.strobe, parameters: ["speed": .slider(2.5)],
                                        patterns: [.on: FXPattern(.cells(FXPattern.alternating))])])
        func pixel(_ seconds: Double) throws -> [UInt8] {
            try rig.pixel(rig.draw(chain, at: seconds, beats: seconds * 2, bpm: 120))
        }
        let flash: [UInt8] = [255, 255, 255, 255], gap: [UInt8] = [32, 96, 192, 255]
        XCTAssertEqual(try pixel(0.2), flash)
        XCTAssertEqual(try pixel(0.45), gap)
        XCTAssertEqual(try pixel(0.503), gap, "dark")
        XCTAssertEqual(try pixel(0.495), gap, "0.295 s since it was turned on, not 0.495 s since the beat")
        XCTAssertEqual(try pixel(1.005), flash, "the next run starts on the beat")
        XCTAssertEqual(try pixel(0.996), gap, "dark, drawn after the other view's first lit frame")
        XCTAssertEqual(try pixel(1.18), flash)
        XCTAssertEqual(try pixel(1.25), gap)

        // Added just before a run ends, the view ahead sees only the dark cell first.
        let added = FXChain([FXInstance(.strobe, parameters: ["speed": .slider(1)],
                                        patterns: [.on: FXPattern(.cells(FXPattern.alternating))])])
        XCTAssertEqual(try rig.pixel(rig.draw(added, at: 5.503, beats: 11.006, bpm: 120)), gap, "dark")
        XCTAssertEqual(try rig.pixel(rig.draw(added, at: 5.495, beats: 10.99, bpm: 120)), flash)
    }

    /// A new BPM keeps the beat where it is, so it must not move a running Strobe either.
    func testStrobeKeepsItsPhaseWhenTheBPMChanges() throws {
        let rig = try rig()
        let chain = FXChain([FXInstance(.strobe, parameters: ["speed": .slider(1)],
                                        patterns: [.on: FXPattern(.cells(0b101), step: 4)])])
        _ = try rig.draw(chain, at: 0, beats: 0, bpm: 120)
        // The second lit bar, from beat 8: 0.75 s in, in the gap.
        XCTAssertEqual(try rig.pixel(rig.draw(chain, at: 4.1, beats: 8.2, bpm: 120)), [255, 255, 255, 255])
        XCTAssertEqual(try rig.pixel(rig.draw(chain, at: 4.75, beats: 9.5, bpm: 120)), [32, 96, 192, 255])
        XCTAssertEqual(try rig.pixel(rig.draw(chain, at: 4.76, beats: 9.5, bpm: 240)), [32, 96, 192, 255])
    }
}
