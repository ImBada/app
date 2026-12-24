import Combine
import Metal
import XCTest

/// Effects that react to the sound (#131): the levels, how a control moves with them and is
/// saved, and whose sound each tab hears.
final class FXAudioReactionTests: XCTestCase {
    private let radius = FXControl.parameter("radius")
    private static let binDuration = WaveformDetail.baseBinDuration

    /// A track with `low`, `mid` and `high` amplitudes in each bin.
    private static func track(seconds: Double, low: (Double) -> Float = { _ in 0 }, mid: (Double) -> Float = { _ in 0 },
                              high: (Double) -> Float = { _ in 0 }) throws -> WaveformDetail {
        let count = Int(seconds / binDuration)
        func squares(_ amplitude: (Double) -> Float) -> [Float] {
            (0..<count).map { let value = amplitude(Double($0) * binDuration); return value * value }
        }
        let lows = squares(low), mids = squares(mid), highs = squares(high)
        let all = (0..<count).map { lows[$0] + mids[$0] + highs[$0] }
        return try XCTUnwrap(WaveformDetail(duration: seconds, peaks: all.map { min(1, $0.squareRoot() * 1.4) },
                                            meanSquares: all, low: lows, mid: mids, high: highs))
    }

    /// 50 ms of `amplitude` every half second: a kick at 120 BPM.
    private static func hits(_ amplitude: Float) -> (Double) -> Float {
        { $0.truncatingRemainder(dividingBy: 0.5) < 0.05 ? amplitude : 0 }
    }

    // MARK: - Levels

    func testEachBandReadsFullAtItsOwnLoudParts() throws {
        let track = try Self.track(seconds: 20, low: Self.hits(0.4), mid: { _ in 0.02 }, high: Self.hits(0.01))
        func level(_ band: AudioBand, _ seconds: Double) -> Float { track.level(band, at: seconds, fall: 0.07) }
        XCTAssertEqual(level(.low, 5.01), 1, accuracy: 0.03, "a kick")
        XCTAssertEqual(level(.high, 5.01), 1, accuracy: 0.03, "forty times quieter, but as far")
        XCTAssertEqual(level(.mid, 5.3), 1, accuracy: 0.03, "a steady sound stays up")
        XCTAssertEqual(level(.all, 5.01), 1, accuracy: 0.03)
        XCTAssertEqual(level(.all, 5.45), 0.577, accuracy: 0.03, "one band of three")
        XCTAssertLessThan(level(.low, 5.49), 0.01, "back down before the next")

        // The same track at a tenth of the volume reads the same.
        let quiet = try Self.track(seconds: 20, low: Self.hits(0.04), mid: { _ in 0.002 }, high: Self.hits(0.001))
        for band in AudioBand.allCases {
            for seconds in [5.01, 5.1, 5.2, 5.45] {
                XCTAssertEqual(quiet.level(band, at: seconds, fall: 0.18), track.level(band, at: seconds, fall: 0.18),
                               accuracy: 0.06, "\(band) \(seconds)")
            }
        }
    }

    func testNoiseIsNotBlownUpAndSilenceHasNoScale() throws {
        // Highs 60 dB under the bass are left low.
        let track = try Self.track(seconds: 10, low: Self.hits(0.5), high: { _ in 0.0005 })
        XCTAssertLessThan(track.level(.high, at: 5.01, fall: 0.07), 0.15)
        let silent = try Self.track(seconds: 10, low: { _ in 0.0002 })
        XCTAssertNil(silent.bandScale)
        XCTAssertEqual(silent.level(.low, at: 5, fall: 0.07), 0)
        XCTAssertNil(DeckSound(silent).track)
        XCTAssertNotNil(DeckSound(track).track)
        // Peaks alone, as a web video's strip has, are too coarse.
        let peaks = WaveformData(samples: [0.5, 1, 0.5], bands: [], sampleRate: 44_100, duration: 3)
        XCTAssertNil(WaveformDetail(legacy: peaks)?.bandScale)
    }

    func testALevelRisesAtOnceAndFallsAtItsPace() throws {
        let track = try Self.track(seconds: 10, low: { (4..<4.05).contains($0) || (8..<8.05).contains($0) ? 0.5 : 0 })
        XCTAssertEqual(track.level(.low, at: 3.99, fall: 0.18), 0)
        XCTAssertEqual(track.level(.low, at: 4.01, fall: 0.18), 1, accuracy: 0.01, "no attack time")
        for fall in AudioFall.allCases {
            let after = track.level(.low, at: 4.05 + fall.seconds, fall: fall.seconds)
            // Two bins longer than e to the minus one: it holds that long.
            XCTAssertEqual(after, 0.37, accuracy: 0.08, "\(fall)")
            XCTAssertEqual(track.level(.low, at: 4.05 + fall.seconds * 6, fall: fall.seconds), 0, "\(fall) comes to rest")
        }
        // Twice as fast, the track is twice as far on in the same time.
        XCTAssertEqual(track.level(.low, at: 4.05 + 0.36, fall: 0.18, speed: 2),
                       track.level(.low, at: 4.05 + 0.18, fall: 0.18), accuracy: 0.03)
        // Backwards it falls the other way.
        XCTAssertEqual(track.level(.low, at: 3.9, fall: 0.18, speed: -1), 0.6, accuracy: 0.08)
        XCTAssertEqual(track.level(.low, at: 4.2, fall: 0.18, speed: -1), 0)
        for bad in [Double.nan, .infinity, -5] { XCTAssertEqual(track.level(.low, at: bad, fall: 0.18), 0) }
        XCTAssertEqual(track.level(.low, at: 5000, fall: 0.18), 0)
    }

    /// A kick of real samples goes through the analysis that a web video's audio does.
    func testAnalyzedAudioFollowsTheKick() throws {
        let rate = 44_100.0
        let samples = (0..<Int(rate * 6)).map { index -> Float in
            let time = Double(index) / rate
            let since = time.truncatingRemainder(dividingBy: 0.5)
            return Float(sin(2 * .pi * 55 * time) * exp(-since / 0.06) * 0.7)
        }
        let decoded = InMemoryAudioDecoder.DecodedAudio(samples: samples, duration: 6)
        let analyzed = try XCTUnwrap(WebBrowserWaveformService().analyzedAudio(from: decoded))
        let track = try XCTUnwrap(DeckSound(analyzed.referenceAudio.levels).track)
        XCTAssertEqual(track.duration, 6, accuracy: 0.01)
        XCTAssertGreaterThan(track.level(.low, at: 3.02, fall: 0.07), 0.85, "20 ms into a kick")
        XCTAssertLessThan(track.level(.low, at: 3.48, fall: 0.07), 0.15, "just before the next")
        // A 55 Hz tone's level does not shake from bin to bin.
        let steps = (0..<20).map { track.level(.low, at: 3.01 + Double($0) * 0.002, fall: 0.18) }
        XCTAssertLessThan(zip(steps, steps.dropFirst()).map { abs($0 - $1) }.max() ?? 1, 0.15)
        XCTAssertNil(analyzed.waveform.detail, "the strip draws a web video as before")
    }

    /// The cancel can come while the levels are read, after the waveform: a result without them
    /// would be cached, and the video would not be heard when routed again.
    func testACancelledAnalysisGivesNothingToCache() async {
        let samples = (0..<44_100 * 3).map { Float(sin(Double($0) * 0.01)) * 0.5 }
        let gaveNothing = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return WebBrowserWaveformService().analyzedAudio(from: .init(samples: samples, duration: 3)) == nil
        }.value
        XCTAssertTrue(gaveNothing)
    }

    // MARK: - Automations

    func testABandMovesTheControlUpFromTheSetValue() throws {
        let track = try Self.track(seconds: 10, low: Self.hits(0.5))
        let curve = FXAutomationCurve(FXAutomation(shape: .low, fall: .fast, depth: 0.6), base: 0.2, range: 0...1,
                                      whole: false, seed: 0)
        XCTAssertEqual(curve.band.lowerBound, 0.2)
        XCTAssertEqual(curve.band.upperBound, 0.8, accuracy: 0.0001)
        XCTAssertEqual(curve.value(atBeats: 3.7, sound: AudioReading(track: track, seconds: 5.01)), 0.8, accuracy: 0.02)
        XCTAssertEqual(curve.value(atBeats: 0, sound: AudioReading(track: track, seconds: 5.49)), 0.2, accuracy: 0.02,
                       "the beat does not matter")
        XCTAssertEqual(curve.value(atBeats: 0, sound: nil), 0.2, "silence rests at the set value")
        // Stopped on a kick it falls back to the set value.
        let stopped = AudioReading(track: track, seconds: 5.01, silence: 0.07)
        XCTAssertEqual(curve.value(atBeats: 0, sound: stopped), 0.2 + 0.6 * 0.37, accuracy: 0.02)
        let high = FXAutomationCurve(FXAutomation(shape: .low, depth: 1), base: 0.9, range: 0...1, whole: false, seed: 0)
        XCTAssertEqual(high.value(atBeats: 0, sound: AudioReading(track: track, seconds: 5.01)), 1, "cut off at the end")
    }

    func testAChainThatHearsTheSoundDoesNotFollowTheBeat() throws {
        func chain(_ automations: [FXControl: FXAutomation], enabled: Bool = true) -> FXChain {
            FXChain([FXInstance(.blur, enabled: enabled, parameters: ["radius": .slider(0)], automations: automations)])
        }
        let sound = chain([radius: FXAutomation(shape: .low)])
        XCTAssertTrue(sound.hearsSound)
        XCTAssertFalse(sound.followsBeat)
        XCTAssertTrue(sound.isAnimated)
        XCTAssertTrue(sound.drawsForEachView)
        XCTAssertEqual(sound.steps.count, 1, "a radius of 0 can rise")
        let both = chain([radius: FXAutomation(shape: .low), .mix: FXAutomation(shape: .pulse)])
        XCTAssertTrue(both.hearsSound && both.followsBeat)
        let beat = chain([radius: FXAutomation(shape: .pulse)])
        XCTAssertTrue(beat.followsBeat)
        XCTAssertFalse(beat.hearsSound)
        XCTAssertFalse(chain([radius: FXAutomation(shape: .low, isOn: false)]).hearsSound)
        XCTAssertFalse(chain([radius: FXAutomation(shape: .low)], enabled: false).hearsSound)
        // What it hears is ready before the effect turns on.
        XCTAssertTrue(chain([radius: FXAutomation(shape: .low)], enabled: false).listensForSound)
        XCTAssertFalse(chain([radius: FXAutomation(shape: .low, isOn: false)]).listensForSound)
        XCTAssertFalse(chain([radius: FXAutomation(shape: .pulse)]).listensForSound)

        let track = try Self.track(seconds: 10, low: Self.hits(0.5))
        let step = try XCTUnwrap(both.steps.first)
        let uniforms = step.uniforms(atBeats: 0.5, sound: AudioReading(track: track, seconds: 5.01))
        XCTAssertEqual(uniforms.parameters.0.x, 0.05, accuracy: 0.002)
        XCTAssertEqual(uniforms.mix, 1)
        XCTAssertEqual(step.uniforms(atBeats: 0.5).parameters.0.x, 0)
    }

    func testBandsAreSavedAsShapesAndKeepThePeriod() throws {
        var automation = FXAutomation(shape: .pulse, every: 4, depth: 0.25)
        automation.shape = .high
        automation.fall = .slow
        XCTAssertEqual(automation.shortTitle, "♪ High")
        let instance = FXInstance(.blur, automations: [radius: automation])
        let data = try JSONEncoder().encode(instance)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let record = try XCTUnwrap((object["automation"] as? [String: [String: Any]])?["radius"])
        XCTAssertEqual(record["shape"] as? String, "high")
        XCTAssertEqual(record["fall"] as? String, "slow")
        XCTAssertEqual(record["every"] as? Double, 4, "back on a beat shape it keeps its period")
        XCTAssertEqual(try JSONDecoder().decode(FXInstance.self, from: data).automations, [radius: automation])

        // A beat automation is written as before.
        let pulse = try JSONEncoder().encode(FXAutomation(shape: .pulse))
        XCTAssertNil((try JSONSerialization.jsonObject(with: pulse) as? [String: Any])?["fall"])
        // A later build's fall keeps the record as read.
        let later: [String: Any] = ["kindID": "blur", "automation": ["radius": ["shape": "low", "fall": "glacial"]]]
        let kept = try JSONDecoder().decode(FXInstance.self, from: JSONSerialization.data(withJSONObject: later))
        XCTAssertTrue(kept.automations.isEmpty)
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(kept)) as? [String: Any]
        XCTAssertEqual((saved?["automation"] as? [String: [String: String]])?["radius"]?["fall"], "glacial")
    }

    // MARK: - Listening

    /// A deck that plays from `start`, at `anchor`, until it stops.
    private final class FakeDeck: BeatClockDeckReader, @unchecked Sendable {
        var anchor: CFTimeInterval
        let start: Double
        var stoppedAt: CFTimeInterval?

        init(start: Double, at anchor: CFTimeInterval) {
            self.start = start
            self.anchor = anchor
        }

        func playbackSeconds(at time: CFTimeInterval, ahead: Double) -> Double? {
            if let stoppedAt, time >= stoppedAt { return nil }
            return start + time - anchor + ahead
        }

        var rate = 1.0

        func tempo() -> Double { 1 }
        func speed() -> Double { rate }
    }

    func testAStoppedDecksLevelFallsFromWhereItWas() throws {
        let track = try Self.track(seconds: 20, low: Self.hits(0.5))
        let listener = FXAudioListener()
        XCTAssertNil(listener.reading(at: 100))
        let deck = FakeDeck(start: 5, at: 100)
        listener.listen(to: .deck(deck, track))
        guard case .track(_, let seconds, _)? = listener.reading(at: 100, ahead: 0.02)?.sound else {
            return XCTFail("a deck's track")
        }
        XCTAssertEqual(seconds, 5.02, accuracy: 0.0001, "the place heard when the frame shows")
        deck.stoppedAt = 100.03
        XCTAssertEqual(try XCTUnwrap(listener.reading(at: 100.02, ahead: 0.02)).level(.low, fall: .medium), 1, accuracy: 0.02)
        let falling = [100.04, 100.1, 100.3, 100.6].map {
            listener.reading(at: $0, ahead: 0.02)?.level(.low, fall: .medium) ?? 0
        }
        XCTAssertEqual(falling, falling.sorted(by: >), "no jump up")
        XCTAssertGreaterThan(falling[0], 0.8)
        XCTAssertLessThan(falling[3], 0.06, "though the track has kicks there")
        XCTAssertNil(listener.reading(at: 100.02 + FXAudioListener.longestFall + 0.1), "and lets go of the track")

        // Played backwards, a kick falls away before it, not after.
        let backwards = FakeDeck(start: 4.9, at: 100)
        backwards.rate = -1
        let other = FXAudioListener()
        other.listen(to: .deck(backwards, track))
        XCTAssertGreaterThan(try XCTUnwrap(other.reading(at: 100)).level(.low, fall: .medium), 0.4)
        backwards.rate = 1
        XCTAssertLessThan(try XCTUnwrap(other.reading(at: 100)).level(.low, fall: .medium), 0.2)

        // The deck closing does the same.
        deck.stoppedAt = nil
        deck.anchor = 200
        XCTAssertNotNil(listener.reading(at: 200))
        listener.listen(to: nil)
        XCTAssertEqual(try XCTUnwrap(listener.reading(at: 200.18)).silence, 0.18, accuracy: 0.0001)
        for fall in AudioFall.allCases {
            XCTAssertLessThan(exp(-FXAudioListener.longestFall / fall.seconds), Double(WaveformDetail.quietLevel), "\(fall)")
        }
    }

    func testTheProcessorReadsTheSoundHeardWhenTheFrameShows() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        _ = try FXPipelines.shared(device: device)
        // Silent for ten seconds, then loud.
        let track = try Self.track(seconds: 20, low: { $0 >= 10 ? 0.5 : 0 })
        let listener = FXAudioListener()
        let processor = FXProcessor(device: device, audio: listener)
        let clock = BeatClock()
        processor.beatClock = clock
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = [.shaderRead, .renderTarget]
        let input = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        input.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: [32, 96, 192, 255] as [UInt8], bytesPerRow: 4)
        let chain = FXChain([FXInstance(.invert, mix: 0, automations: [.mix: FXAutomation(shape: .low, depth: 1)])])
        let far = 1000.0
        // The sound starts between now and the frame's time, or just after it, for an effect that
        // comes that much early.
        for (start, offset, expected) in [(10 - far - 5, 0, [32, 96, 192]), (10 - far + 5, 0, [223, 159, 63]),
                                          (10 - far - 0.05, 0, [32, 96, 192]), (10 - far - 0.05, -0.1, [223, 159, 63])] {
            clock.automationOffset = offset
            let now = CACurrentMediaTime()
            listener.listen(to: .deck(FakeDeck(start: start, at: now), track))
            let buffer = try XCTUnwrap(queue.makeCommandBuffer())
            let result = processor.process(input: input, chain: chain, targetTimestamp: now + far, commandBuffer: buffer)
            let readback = try XCTUnwrap(device.makeBuffer(length: 256, options: .storageModeShared))
            let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
            blit.copy(from: result, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: readback, destinationOffset: 0,
                      destinationBytesPerRow: 256, destinationBytesPerImage: 256)
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            let pixel = UnsafeBufferPointer(start: readback.contents().assumingMemoryBound(to: UInt8.self), count: 3)
            for channel in 0..<3 { XCTAssertEqual(Int(pixel[channel]), expected[channel], accuracy: 1, "\(start) \(channel)") }
        }
    }
}

/// Whose sound each tab hears (`FXAudioModel`).
@MainActor
final class FXAudioModelTests: XCTestCase {
    private var players: [PlayerViewModel] = []

    override func tearDown() async throws {
        players.forEach { $0.cleanup() }
        players = []
    }

    private func player(playing: Bool = true, sounds: Bool = true, mini: Int? = nil) throws -> PlayerViewModel {
        let player = PlayerViewModel(miniDeckNumber: mini)
        if sounds { player.shownSound = .levels(try track()) }
        player.playbackState = playing ? .playing : .paused
        players.append(player)
        return player
    }

    private func track() throws -> WaveformDetail {
        let bins = [Float](repeating: 0.1, count: 400)
        return try XCTUnwrap(WaveformDetail(duration: 2.3, peaks: bins, meanSquares: bins, low: bins, mid: bins, high: bins))
    }

    /// `@Published` changes reach the model on the next main turn.
    private func turn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { DispatchQueue.main.async { done.resume() } } }
    }

    func testAutoIsTheTabsOwnDeckAndAChoiceIsKeptWhileItsDeckIsClosed() async throws {
        let model = FXAudioModel(master: MasterOutputViewModel())
        let first = try player(), second = try player(playing: false)
        model.updateDecks([1: first, 2: second])
        XCTAssertEqual(model.heardDecks[.deck(1)], 1)
        XCTAssertEqual(model.heardDecks[.deck(2)], 2, "also while it is paused")
        XCTAssertTrue(first.fxAudio.source?.track === first.shownSound.track)

        model.setSource(.deck(2), for: .deck(1))
        XCTAssertEqual(model.heardDecks[.deck(1)], 2)
        XCTAssertTrue(first.fxAudio.source?.track === second.shownSound.track)
        model.updateDecks([1: first])
        XCTAssertNil(model.heardDecks[.deck(1)])
        XCTAssertNil(first.fxAudio.source)
        XCTAssertNil(second.fxAudio.source, "a closed deck hears nothing, and is let go")
        XCTAssertEqual(model.source(for: .deck(1)), .deck(2))
        model.updateDecks([1: first, 2: second])
        XCTAssertEqual(model.heardDecks[.deck(1)], 2)
        model.setSource(.auto, for: .deck(1))
        XCTAssertEqual(model.heardDecks[.deck(1)], 1)

        // Another file, or none.
        let next = try track()
        first.shownSound = .levels(next)
        await turn()
        XCTAssertTrue(first.fxAudio.source?.track === next)
        first.shownSound = .none
        await turn()
        XCTAssertNil(first.fxAudio.source)
        model.updateDecks([:])
    }

    func testMastersAutoIsTheDeckItShowsMostThatSounds() async throws {
        let master = MasterOutputViewModel()
        var time = 100.0
        let model = FXAudioModel(master: master, now: { time })
        let first = try player(), second = try player()
        master.isActive = true
        master.setDeckA(1)
        master.setDeckB(2)
        master.crossfade = 0.2
        model.updateDecks([1: first, 2: second])
        XCTAssertEqual(model.heardDecks[.master], 1)
        XCTAssertTrue(master.fxAudio.source?.track === first.shownSound.track)
        master.crossfade = 0.9
        await turn()
        XCTAssertEqual(model.heardDecks[.master], 2)
        // A silent clip on screen leaves it to the deck that sounds.
        second.shownSound = .none
        await turn()
        XCTAssertEqual(model.heardDecks[.master], 1)
        master.crossfade = 1
        await turn()
        XCTAssertEqual(model.heardDecks[.master], 1, "also when that deck is not shown at all")
        first.playbackState = .paused
        await turn()
        XCTAssertNil(model.heardDecks[.master])

        // With Master Output closed, the deck that started last.
        master.isActive = false
        first.playbackState = .playing
        await turn()
        time += 1
        second.shownSound = .levels(try track())
        second.playbackState = .paused
        await turn()
        XCTAssertEqual(model.heardDecks[.master], 1)
        second.playbackState = .playing
        await turn()
        XCTAssertEqual(model.heardDecks[.master], 2)
        model.setSource(.deck(1), for: .master)
        XCTAssertEqual(model.heardDecks[.master], 1)
        model.updateDecks([:])
    }

    func testAnotherFileOnAPlayingDeckStartsItsPlayRunAgain() async throws {
        var time = 100.0
        let model = FXAudioModel(master: MasterOutputViewModel(), now: { time })
        let first = try player(), second = try player(playing: false)
        model.updateDecks([1: first, 2: second])
        time += 1
        second.playbackState = .playing
        await turn()
        XCTAssertEqual(model.heardDecks[.master], 2, "the deck that started last")
        time += 1
        first.loadedVideoURL = URL(fileURLWithPath: "/tmp/b.mp4")
        await turn()
        XCTAssertEqual(model.heardDecks[.master], 1)
        time += 1
        XCTAssertTrue(second.connectBrowserInput(tabID: UUID()))
        second.playbackState = .playing
        second.shownSound = .levels(try track())
        await turn()
        XCTAssertEqual(model.heardDecks[.master], 2, "or a web tab")
        model.updateDecks([:])
    }

    /// The microphone is on only while a tab that chose it reacts or shows its levels.
    func testTheMicrophoneIsOnOnlyWhileSomethingListensToIt() async throws {
        let master = MasterOutputViewModel()
        let capture = FakeCapture()
        let microphone = FXMicrophone(capture: capture, input: Just(.systemDefault).eraseToAnyPublisher())
        let engine = FXMappingEngine(master: master, liveInputsEnabled: false, microphone: microphone)
        defer { engine.midi.cancelMapping() }
        let first = try player(), second = try player()
        engine.updateDecks([1: first, 2: second])
        let reacts = FXInstance(.blur, automations: [.mix: FXAutomation(shape: .low)])
        engine.set(FXChain([reacts]), for: .deck(1))
        await turn()
        XCTAssertFalse(microphone.isListening, "it hears its deck")
        engine.audio.setSource(.microphone, for: .deck(1))
        XCTAssertTrue(microphone.isListening)
        XCTAssertNil(engine.audio.heardDecks[.deck(1)])
        guard case .microphone(let levels)? = first.fxAudio.source, levels === microphone.levels else {
            return XCTFail("the deck's effects hear the microphone")
        }
        // Off, the effect keeps it ready.
        var off = reacts
        off.enabled = false
        engine.set(FXChain([off]), for: .deck(1))
        await turn()
        XCTAssertTrue(microphone.isListening)
        engine.set(FXChain([FXInstance(.blur)]), for: .deck(1))
        await turn()
        XCTAssertFalse(microphone.isListening)
        XCTAssertFalse(capture.isStarted)

        // Automation mode shows its levels before anything reacts.
        engine.audio.meteredScope = .deck(1)
        XCTAssertTrue(microphone.isListening)
        engine.audio.meteredScope = .deck(2)
        XCTAssertFalse(microphone.isListening)
        engine.audio.meteredScope = nil

        // Master's effects run while Master Output is open.
        engine.audio.setSource(.microphone, for: .master)
        engine.set(FXChain([reacts]), for: .master)
        await turn()
        XCTAssertFalse(microphone.isListening)
        master.isActive = true
        await turn()
        XCTAssertTrue(microphone.isListening)
        engine.audio.setSource(.auto, for: .master)
        XCTAssertFalse(microphone.isListening)

        // A closed deck listens no more.
        engine.audio.setSource(.microphone, for: .deck(1))
        engine.set(FXChain([reacts]), for: .deck(1))
        await turn()
        XCTAssertTrue(microphone.isListening)
        engine.updateDecks([:])
        XCTAssertFalse(microphone.isListening)
        XCTAssertNil(first.fxAudio.source)
    }

    func testAMiniDecksLevelsAreReadOnlyOnceSomethingReacts() async throws {
        let master = MasterOutputViewModel()
        let engine = FXMappingEngine(master: master, liveInputsEnabled: false)
        defer { engine.midi.cancelMapping() }
        let mini = try player(sounds: false, mini: 101)
        mini.shownSound = .unread
        engine.updateDecks([101: mini])
        await turn()
        XCTAssertFalse(mini.needsSound)
        let beat = FXInstance(.blur, automations: [.mix: FXAutomation(shape: .pulse)])
        engine.set(FXChain([beat]), for: .deck(101))
        await turn()
        XCTAssertFalse(mini.needsSound)
        engine.set(FXChain([FXInstance(.blur, automations: [.mix: FXAutomation(shape: .low)])]), for: .deck(101))
        await turn()
        XCTAssertTrue(mini.needsSound)
        engine.set(FXChain(), for: .deck(101))
        await turn()
        XCTAssertFalse(mini.needsSound)
        // Automation mode shows the tab's levels before anything reacts.
        engine.audio.meteredScope = .deck(101)
        XCTAssertTrue(mini.needsSound)
        engine.audio.meteredScope = nil
        XCTAssertFalse(mini.needsSound)
        engine.updateDecks([:])
    }

    func testTheChoiceIsSavedWithTheChainsAndALaterBuildsIsKept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("audio-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        func saved() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        }
        let autosave = FXChainAutosave(url: url, delay: 0)
        let master = MasterOutputViewModel()
        let model = FXAudioModel(master: master, storage: autosave)
        autosave.chainDidChange()
        autosave.flush()
        XCTAssertNil(try saved()["audio"], "Auto everywhere writes nothing new")
        model.setSource(.deck(2), for: .master)
        model.setSource(.deck(103), for: .deck(1))
        model.setSource(.microphone, for: .deck(3))
        autosave.flush()
        XCTAssertEqual(try saved()["audio"] as? [String: String], ["master": "deck2", "deck1": "mini3", "deck3": "mic"])
        XCTAssertEqual(FXAudioModel(master: master, storage: FXChainAutosave(url: url, delay: 0)).source(for: .deck(3)),
                       .microphone)

        try JSONSerialization.data(withJSONObject: ["formatVersion": 1, "chains": [:], "presets": [:],
                                                    "audio": ["master": "deck2", "deck1": "radio"]] as [String: Any]).write(to: url)
        let reopened = FXChainAutosave(url: url, delay: 0)
        let next = FXAudioModel(master: master, storage: reopened)
        XCTAssertEqual(next.source(for: .master), .deck(2))
        XCTAssertEqual(next.source(for: .deck(1)), .auto, "one this build lacks")
        next.setSource(.auto, for: .master)
        reopened.flush()
        XCTAssertEqual(try saved()["audio"] as? [String: String], ["deck1": "radio"])
        next.setSource(.auto, for: .deck(1))
        reopened.flush()
        XCTAssertNil(try saved()["audio"], "until the tab's source is chosen here")
    }
}
