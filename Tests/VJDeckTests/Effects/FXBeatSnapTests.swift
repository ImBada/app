import AppKit
import Metal
import XCTest

/// Speeds and intervals set in beats (#242): the setting, how it is saved, and effects whose
/// cycles start on the beat.
final class FXBeatSnapTests: XCTestCase {
    private let speed = FXControl.parameter("speed")
    private let interval = FXControl.parameter("interval")

    // MARK: - The setting

    func testPeriodsAreClampedAndTitled() {
        XCTAssertEqual([0.125, 0.25, 0.5, 1, 2, 3, 4, 8, 16].map { FXBeatSnap(every: $0).title },
                       ["⅛ beat", "¼ beat", "½ beat", "1 beat", "2 beats", "3 beats", "1 bar", "2 bars", "4 bars"])
        var snap = FXBeatSnap(every: 0)
        XCTAssertEqual(snap.every, FXAutomation.everyRange.lowerBound)
        snap.every = .nan
        XCTAssertEqual(snap.every, 1)
    }

    func testFiveTimesCanBeSetInBeats() throws {
        var found: [String] = []
        for definition in FXDefinition.all {
            let times = definition.parameters.filter { $0.beats != nil }
            XCTAssertLessThanOrEqual(times.count, 1, definition.id)
            for parameter in times {
                found.append("\(definition.id).\(parameter.id)")
                let choices = try XCTUnwrap(parameter.beats)
                XCTAssertTrue(choices.periods.contains(choices.initial), definition.id)
                XCTAssertEqual(choices.periods, choices.periods.sorted(), definition.id)
                // A shape and a period in beats would be saved under the same key.
                XCTAssertFalse(definition.canAutomate(.parameter(parameter.id)), definition.id)
                XCTAssertNil(definition.patternCount(.parameter(parameter.id)), definition.id)
                switch choices.use {
                case .rate: XCTAssertTrue(definition.animated, "\(definition.id) reads its time")
                case .frameInterval: XCTAssertNotNil(definition.frames, definition.id)
                }
            }
        }
        XCTAssertEqual(Set(found), ["strobe.speed", "glitch.speed", "time-glitch.speed", "echo.interval", "wave-warp.speed"])
        let choices = try XCTUnwrap(FXDefinition.strobe.beatChoices(speed))
        XCTAssertEqual(choices.periods.map(FXAutomation.everyTitle), ["¼", "½", "1", "2", "Bar"])
        XCTAssertEqual(choices.index(nearest: 3), 4)
        XCTAssertEqual(choices.index(nearest: 0.01), 0)
        let echo = try XCTUnwrap(FXDefinition.echo.beatChoices(interval))
        XCTAssertEqual(echo.periods.map(FXAutomation.everyTitle), ["⅛", "¼", "½", "1"])
        XCTAssertNil(FXDefinition.strobe.beatChoices(.mix))
        XCTAssertNil(FXDefinition.timeGlitch.beatChoices(.parameter("delay")))
    }

    // MARK: - Saving

    func testPeriodsRoundTripBesideTheAutomations() throws {
        let instance = FXInstance(.strobe, parameters: ["speed": .slider(12)], automations: [.mix: FXAutomation(shape: .wave)],
                                  snaps: [speed: FXBeatSnap(every: 0.5, isOn: false), .mix: FXBeatSnap(every: 1)])
        XCTAssertEqual(Array(instance.snaps.keys), [speed], "controls that are no time are dropped")
        let data = try JSONEncoder().encode(instance)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try XCTUnwrap(object["automation"] as? [String: [String: Any]])
        XCTAssertEqual(Set(records.keys), ["mix", "speed"])
        XCTAssertEqual(records["speed"]?["every"] as? Double, 0.5)
        XCTAssertEqual(records["speed"]?["on"] as? Bool, false)
        let decoded = try JSONDecoder().decode(FXInstance.self, from: data)
        XCTAssertEqual(decoded.snaps, instance.snaps)
        XCTAssertEqual(decoded.automations, instance.automations)
        XCTAssertTrue(decoded.hasSameContent(as: instance))
        XCTAssertEqual(instance.withNewID().snaps, instance.snaps)
        var changed = instance
        changed.snaps[speed]?.isOn = true
        XCTAssertFalse(changed.hasSameContent(as: instance))
        changed.removeAutomation(speed)
        XCTAssertTrue(changed.snaps.isEmpty)
    }

    func testARecordThisBuildCannotReadIsKeptUntilThePeriodIsSet() throws {
        // A shape has a period too, and a later build may add to this record.
        for record: [String: Any] in [["shape": "pulse", "every": 2, "depth": 0.5, "on": true],
                                      ["every": 2, "swing": 0.6, "on": true], ["on": true]] {
            var instance = try JSONDecoder().decode(FXInstance.self, from: JSONSerialization.data(withJSONObject: [
                "kindID": "strobe", "automation": ["speed": record],
            ]))
            XCTAssertTrue(instance.snaps.isEmpty, "\(record)")
            func saved() throws -> NSDictionary? {
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(instance)) as? [String: Any]
                return (object?["automation"] as? [String: Any])?["speed"] as? NSDictionary
            }
            XCTAssertEqual(try saved(), record as NSDictionary)
            instance.snaps[speed] = FXBeatSnap(every: 1)
            XCTAssertEqual(try saved(), ["on": true, "every": 1])
        }
    }

    // MARK: - Chains

    func testAPeriodReplacesTheSpeedAndTheClockThatStartsWithTheEffect() throws {
        var chain = FXChain([FXInstance(.strobe, snaps: [speed: FXBeatSnap(every: 0.5)])])
        var step = try XCTUnwrap(chain.steps.first)
        XCTAssertEqual(step.cycleBeats, 0.5)
        XCTAssertEqual(step.uniforms.parameters.0.x, 1)
        XCTAssertNil(step.clockID, "its cycles are counted from the BPM Clock's first beat")
        XCTAssertTrue(chain.followsBeat)
        XCTAssertTrue(chain.drawsForEachView)

        chain.effects[0].snaps[speed]?.isOn = false
        step = try XCTUnwrap(chain.steps.first)
        XCTAssertNil(step.cycleBeats)
        XCTAssertEqual(step.uniforms.parameters.0.x, 8, "back to its own value")
        XCTAssertNotNil(step.clockID)
        XCTAssertFalse(chain.followsBeat)

        // Below 0 Wave Warp runs backward, in beats too.
        let index = try XCTUnwrap(FXDefinition.waveWarp.parameters.firstIndex { $0.id == "speed" })
        for (value, rate) in [(Float(-3), Float(-1)), (0, 1), (2, 1)] {
            let warp = FXChain([FXInstance(.waveWarp, parameters: ["speed": .slider(value)],
                                           snaps: [speed: FXBeatSnap(every: 4)])])
            let uniforms = try XCTUnwrap(warp.steps.first).uniforms
            XCTAssertEqual(withUnsafeBytes(of: uniforms.parameters) { $0.bindMemory(to: SIMD4<Float>.self)[index].x }, rate)
        }

        let echo = FXChain([FXInstance(.echo, snaps: [interval: FXBeatSnap(every: 0.25)])])
        XCTAssertEqual(echo.steps.first?.frames?.beats, 0.25)
        XCTAssertNil(echo.steps.first?.cycleBeats)
        XCTAssertTrue(echo.followsBeat)
        XCTAssertFalse(echo.drawsForEachView, "stored frames need playback order")
        XCTAssertNil(FXChain([FXInstance(.echo)]).steps.first?.frames?.beats)
    }

    func testCyclesKeepTheirPhaseAtAnyCountAndBelowZero() {
        func check(_ cycles: Double, _ whole: UInt32, _ fraction: Float, line: UInt = #line) {
            let time = FXProcessor.shaderTime(cycles: cycles)
            XCTAssertEqual(time.seconds, whole, line: line)
            XCTAssertEqual(time.fraction, fraction, accuracy: 1e-6, line: line)
        }
        check(0, 0, 0)
        check(12.25, 12, 0.25)
        check(-0.25, .max, 0.75)
        check(-3, .max - 2, 0)
        check(0.999_999_999_99, 1, 0)
        check(Double(UInt32.max) + 1.5, 0, 0.5)
        check(.nan, 0, 0)
        check(.infinity, 0, 0)
    }

    // MARK: - Rendering

    /// Runs chains on a row of pixels against a clock set by hand.
    private final class Rig {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let processor: FXProcessor
        let clock = BeatClock()
        let start = FXProcessor.timeEpoch + 12
        let input: MTLTexture
        let width: Int
        let height: Int

        init(width: Int = 1, height: Int = 1) throws {
            guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
            self.device = device
            self.width = width
            self.height = height
            _ = try FXPipelines.shared(device: device)
            queue = try XCTUnwrap(device.makeCommandQueue())
            processor = FXProcessor(device: device)
            processor.beatClock = clock
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height,
                                                                      mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = [.shaderRead, .renderTarget]
            input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            fill { _, _ in [32, 96, 192, 255] }
        }

        func fill(_ pixel: (Int, Int) -> [UInt8]) {
            let bytes = (0..<height).flatMap { y in (0..<width).flatMap { pixel($0, y) } }
            input.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: width * 4)
        }

        /// Runs the chain `seconds` in with the clock at `beats`, and returns the picture's rows.
        @discardableResult
        func draw(_ chain: FXChain, at seconds: Double, beats: Double, bpm: Double) throws -> [UInt8] {
            clock.setSource(.free(BeatTimeline(bpm: bpm, anchorTime: start + seconds, beatAtAnchor: beats)))
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let result = processor.process(input: input, chain: chain, targetTimestamp: start + seconds, commandBuffer: buffer)
            let rowBytes = (width * 4 + 255) / 256 * 256
            let readback = try XCTUnwrap(device.makeBuffer(length: rowBytes * height, options: .storageModeShared))
            let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
            blit.copy(from: result, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: width, height: height, depth: 1), to: readback,
                      destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * height)
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
            let base = readback.contents().assumingMemoryBound(to: UInt8.self)
            return (0..<height).flatMap { y in (0..<width * 4).map { base[y * rowBytes + $0] } }
        }
    }

    private let flash: [UInt8] = [255, 255, 255, 255], gap: [UInt8] = [32, 96, 192, 255]

    /// It flashes for the first half of every period, whenever it was turned on, at any tempo.
    func testStrobeFlashesAtTheStartOfEachPeriod() throws {
        let rig = try Rig()
        for every in [0.25, 1, 4] {
            let chain = FXChain([FXInstance(.strobe, snaps: [speed: FXBeatSnap(every: every)])])
            for bpm in [60.0, 174] {
                for period in [-3.0, 0, 1, 5000] {
                    for (phase, expected) in [(0.001, flash), (0.49, flash), (0.51, gap), (0.999, gap)] {
                        let beats = (period + phase) * every
                        XCTAssertEqual(try rig.draw(chain, at: 1, beats: beats, bpm: bpm), expected,
                                       "every \(every), beat \(beats), \(bpm) BPM")
                    }
                }
            }
        }
    }

    /// A new tempo keeps the beat where it is, so the flash goes on, and Off starts the set speed
    /// from its first frame.
    func testStrobeFollowsTheTempoWithoutAJumpAndGoesBackToItsSpeed() throws {
        let rig = try Rig()
        var chain = FXChain([FXInstance(.strobe, parameters: ["speed": .slider(2)], snaps: [speed: FXBeatSnap(every: 1)])])
        XCTAssertEqual(try rig.draw(chain, at: 1, beats: 8.4, bpm: 120), flash)
        XCTAssertEqual(try rig.draw(chain, at: 1.01, beats: 8.43, bpm: 180), flash)
        XCTAssertEqual(try rig.draw(chain, at: 1.05, beats: 8.55, bpm: 180), gap)
        XCTAssertEqual(try rig.draw(chain, at: 1.06, beats: 8.56, bpm: 40), gap)
        chain.effects[0].snaps[speed]?.isOn = false
        XCTAssertEqual(try rig.draw(chain, at: 1.1, beats: 8.6, bpm: 40), flash)
        XCTAssertEqual(try rig.draw(chain, at: 1.4, beats: 8.8, bpm: 40), gap, "0.3 s at 2 Hz")
    }

    /// With a pattern on On/Off, the flashes stay on the beat in the cells it lights.
    func testStrobeKeepsTheBeatInAPattern() throws {
        let rig = try Rig()
        let chain = FXChain([FXInstance(.strobe, patterns: [.on: FXPattern(.cells(0b0111), step: 0.25)],
                                        snaps: [speed: FXBeatSnap(every: 1)])])
        XCTAssertEqual(try [0.1, 0.4, 0.6, 0.9].map { try rig.draw(chain, at: $0, beats: $0, bpm: 60) }, [flash, flash, gap, gap])
    }

    /// Glitch and Time Glitch change on the beat and hold until the next.
    func testGlitchesChangeOnTheBeat() throws {
        for definition in [FXDefinition.glitch, .timeGlitch] {
            let rig = try Rig(width: 64, height: 64)
            rig.fill { x, y in [UInt8(x * 4), UInt8(y * 4), UInt8((x * 7 + y * 13) % 256), 255] }
            let parameters: [String: FXValue] = definition.id == "glitch" ? ["amount": .slider(1)] : ["mode": .dropdown("Block")]
            let chain = FXChain([FXInstance(definition, parameters: parameters, snaps: [speed: FXBeatSnap(every: 0.5)])])
            // Time Glitch shows a different age in each block.
            try rig.draw(chain, at: 0, beats: 0, bpm: 120)
            rig.processor.waitForFrameRings()
            for frame in 1...20 {
                rig.fill { x, y in [UInt8(frame * 12), UInt8((x * 7 + y * 13) % 256), UInt8(x * 4), 255] }
                try rig.draw(chain, at: Double(frame) * 0.02, beats: 0, bpm: 120)
            }
            func picture(_ beats: Double) throws -> [UInt8] { try rig.draw(chain, at: 0.4, beats: beats, bpm: 120) }
            let first = try picture(8.001)
            XCTAssertEqual(try picture(8.499), first, definition.id)
            XCTAssertNotEqual(try picture(8.501), first, definition.id)
            XCTAssertEqual(try picture(8.999), try picture(8.501), definition.id)
        }
    }

    /// Wave Warp goes around once a period, backward for a speed below 0.
    func testWaveWarpGoesAroundOncePerPeriod() throws {
        let rig = try Rig(width: 64, height: 4)
        rig.fill { x, _ in [UInt8(x * 4), UInt8(x * 4), UInt8(x * 4), 255] }
        func picture(_ speedValue: Float, _ beats: Double) throws -> [Int] {
            let chain = FXChain([FXInstance(.waveWarp, parameters: ["amount": .slider(0.1), "speed": .slider(speedValue)],
                                            snaps: [speed: FXBeatSnap(every: 4)])])
            return try rig.draw(chain, at: 1, beats: beats, bpm: 120).map(Int.init)
        }
        func assertClose(_ a: [Int], _ b: [Int], line: UInt = #line) {
            XCTAssertLessThanOrEqual(zip(a, b).map { abs($0 - $1) }.max() ?? 0, 1, line: line)
        }
        assertClose(try picture(1, 1), try picture(1, 5))
        assertClose(try picture(1, 1), try picture(3, 1))
        XCTAssertNotEqual(try picture(1, 1), try picture(1, 3))
        assertClose(try picture(-2, 1), try picture(1, 3))
    }

    // MARK: - Echo

    /// Draws a dot whose place tells the beat, `dots` pixels a beat, and returns where it and its
    /// echoes are, latest first.
    private func echoes(_ rig: Rig, _ chain: FXChain, at seconds: Double, beats: Double, bpm: Double,
                        dots: Double = 40) throws -> [Double] {
        let place = Int((beats * dots).rounded(.down))
        rig.fill { x, _ in x == place ? [255, 255, 255, 255] : [0, 0, 0, 255] }
        let row = try rig.draw(chain, at: seconds, beats: beats, bpm: bpm)
        return (0..<rig.width).filter { row[$0 * 4 + 1] > 128 }.reversed().map { Double($0) / dots }
    }

    private func echo(every: Double) -> FXChain {
        FXChain([FXInstance(.echo, parameters: ["count": .slider(8), "decay": .slider(0), "mode": .dropdown("Lighten")],
                            snaps: [interval: FXBeatSnap(every: every)])])
    }

    /// The echoes are the pictures of the beats before, and change on the beat.
    func testEchoesShowTheBeatsBefore() throws {
        for (bpm, rate) in [(120.0, 60.0), (97, 60), (40, 20)] {
            let rig = try Rig(width: 256)
            let chain = echo(every: 0.5)
            _ = try echoes(rig, chain, at: 0, beats: 0.1, bpm: bpm)
            rig.processor.waitForFrameRings()
            var last: [Double] = []
            var beats = 0.1
            for frame in 1... {
                beats = 0.1 + Double(frame) / rate * bpm / 60
                if beats > 5.3 { break }
                last = try echoes(rig, chain, at: Double(frame) / rate, beats: beats, bpm: bpm)
            }
            // The newest frame is from beat 5; each echo is a period older.
            XCTAssertEqual(last.count, 9, "\(bpm) BPM: \(last)")
            for (index, place) in last.dropFirst().enumerated() {
                // A frame after the beat at the latest, and a dot.
                let beat = 4.5 - Double(index) * 0.5
                XCTAssertGreaterThan(place, beat - 0.026, "\(bpm) BPM: \(last)")
                XCTAssertLessThan(place, beat + bpm / 60 / rate + 0.026, "\(bpm) BPM: \(last)")
            }
        }
    }

    /// Changing the tempo keeps the echoes on the beats, which are then unequal times ago.
    func testEchoesStayOnTheBeatsWhenTheTempoChanges() throws {
        let rig = try Rig(width: 256)
        let chain = echo(every: 1)
        var beats = 0.0, last: [Double] = []
        for frame in 0..<200 {
            let bpm = beats < 3 ? 60.0 : 180
            last = try echoes(rig, chain, at: Double(frame) / 30, beats: beats, bpm: bpm)
            if frame == 0 { rig.processor.waitForFrameRings() }
            beats += bpm / 60 / 30
            if beats > 5.9 { break }
        }
        XCTAssertEqual(last.dropFirst().map { $0.rounded() }.prefix(4), [4, 3, 2, 1])
    }

    /// Runs beats at 120 BPM, 60 frames a second, and returns how many frames were stored.
    private func stored(_ chain: FXChain, _ beats: [Double]) throws -> Int {
        let rig = try Rig()
        try rig.draw(chain, at: -1.0 / 60, beats: beats[0], bpm: 120)
        rig.processor.waitForFrameRings()
        for (frame, beat) in beats.enumerated() { try rig.draw(chain, at: Double(frame) / 60, beats: beat, bpm: 120) }
        return rig.processor.captureCount
    }

    /// Loops, a clock that wavers and one that stands still.
    func testEchoesStoreOneFrameAPeriodWhateverTheClockDoes() throws {
        let chain = echo(every: 1)
        // Two seconds: four beats, the first stored at once.
        let straight = (0..<120).map { 0.01 + Double($0) / 30 }
        XCTAssertEqual(try stored(chain, straight), 4)
        XCTAssertEqual(try stored(chain, straight.map { $0.truncatingRemainder(dividingBy: 1) }), 4, "a loop of one period")
        XCTAssertEqual(try stored(chain, straight.map { $0.truncatingRemainder(dividingBy: 2) }), 4, "of two")
        // Around beat 1, back and forth.
        var wavering = straight
        for (index, beat) in [(30, 1.01), (31, 0.99), (32, 1.01), (33, 0.995), (34, 1.01)] { wavering[index] = beat }
        XCTAssertEqual(try stored(chain, wavering), 4)
        XCTAssertEqual(try stored(chain, straight.map { _ in 0.5 }), 3, "held, it goes on by time")
        XCTAssertEqual(try stored(chain, straight.reversed()), 4, "backward")
    }

    /// Back to its own interval, it stores by time again.
    func testEchoGoesBackToItsInterval() throws {
        let rig = try Rig()
        var chain = echo(every: 1)
        try rig.draw(chain, at: 0, beats: 0, bpm: 120)
        rig.processor.waitForFrameRings()
        for frame in 1..<30 { try rig.draw(chain, at: Double(frame) / 60, beats: Double(frame) / 30, bpm: 120) }
        XCTAssertEqual(rig.processor.captureCount, 1)
        chain.effects[0].snaps[interval]?.isOn = false
        for frame in 30..<60 { try rig.draw(chain, at: Double(frame) / 60, beats: Double(frame) / 30, bpm: 120) }
        XCTAssertEqual(rig.processor.captureCount, 7, "one at once, then one each 100 ms")
        chain.effects[0].snaps[interval]?.isOn = true
        for frame in 60..<90 { try rig.draw(chain, at: Double(frame) / 60, beats: Double(frame) / 30, bpm: 120) }
        XCTAssertEqual(rig.processor.captureCount, 7, "the next one on the beat")
        try rig.draw(chain, at: 1.51, beats: 3.02, bpm: 120)
        XCTAssertEqual(rig.processor.captureCount, 8)
    }
}

/// The settings in the Effects window (#242).
@MainActor
final class FXBeatSnapWindowTests: XCTestCase {
    private let speed = FXControl.parameter("speed")

    func testThePopoverSetsAPeriodAndTheRowShowsIt() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        let id = model.add(.strobe)
        let row = try XCTUnwrap(view.rows.first?.parameters.first)
        let slider = try XCTUnwrap(row.control as? FXSlider)
        XCTAssertEqual(slider.readoutText, "8.0 Hz")
        let popover = FXBeatSnapPopover(model: model, effect: id, control: speed,
                                        target: FXMappingTarget(scope: .master, kindID: "strobe", number: 1, control: speed),
                                        choices: try XCTUnwrap(FXDefinition.strobe.beatChoices(speed)))
        _ = popover.view
        XCTAssertEqual(popover.snaps.state, .off)
        XCTAssertEqual(popover.every.selected, 2)
        XCTAssertNil(model.snap(id, speed), "opening it changes nothing")

        popover.snaps.performClick(nil)
        XCTAssertEqual(model.snap(id, speed), FXBeatSnap(every: 1))
        XCTAssertEqual(slider.readoutText, "1 beat")
        XCTAssertFalse(slider.slider.isEnabled)
        XCTAssertFalse(view.rows[0].isAutomated, "nothing in the row moves")

        popover.snaps.performClick(nil)
        XCTAssertEqual(slider.readoutText, "8.0 Hz")
        XCTAssertTrue(slider.slider.isEnabled)
        // Picking a period turns it on.
        popover.every.changed(1)
        XCTAssertEqual(model.snap(id, speed), FXBeatSnap(every: 0.5))
        XCTAssertEqual(popover.snaps.state, .on)
        XCTAssertEqual(slider.readoutText, "½ beat")
        // A mapping changes the value it goes back to, not the beats shown.
        model.update(id) { $0.parameters["speed"] = .slider(12) }
        row.show(model.chain.effects[0])
        XCTAssertEqual(slider.readoutText, "½ beat")
        model.setSnap(id, speed, FXBeatSnap(every: 0.5, isOn: false))
        XCTAssertEqual(slider.readoutText, "12.0 Hz")
        // Not a time.
        model.setSnap(id, .mix, FXBeatSnap(every: 1))
        XCTAssertNil(model.snap(id, .mix))
    }

    func testMarkersNameThePeriodAndTheReadoutHasRoomForEveryTitle() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        let id = model.add(.echo)
        model.setAutomating(true)
        let interval = FXControl.parameter("interval")
        let marker = try XCTUnwrap(view.rows[0].parameters.flatMap(\.automationMarkers).first { $0.control == interval })
        XCTAssertNil(marker.movingTitle)
        XCTAssertEqual(marker.toolTip?.contains("in beats"), true)
        model.setSnap(id, interval, FXBeatSnap(every: 0.25))
        XCTAssertEqual(marker.movingTitle, "¼ beat")
        for definition in FXDefinition.all {
            for choices in definition.parameters.compactMap(\.beats) {
                for every in choices.periods {
                    let title = FXBeatSnap(every: every).title
                    let width = (title as NSString).size(withAttributes: [.font: FXLook.readoutFont]).width
                    // A label pads its text by 2 points on each side.
                    XCTAssertLessThanOrEqual(width + 4, FXLook.parameterReadoutWidth, title)
                }
            }
        }
    }
}
