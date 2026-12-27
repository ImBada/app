import AppKit
import Combine
import XCTest

/// What the Dual Deck window's Q does to a deck in it: jumps go on with the beat, points go on beats.
@MainActor
final class DualDeckQuantizeTests: XCTestCase {
    /// Another place than the fixture's for each test: hot cues and the like are kept by file.
    private var file: URL!
    private var pump: RealTimePump?
    private var player: PlayerViewModel!
    /// 120 BPM , the first beat at 0.1 s.
    private let interval = 0.5, firstBeat = 0.1

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        file = FileManager.default.temporaryDirectory.appendingPathComponent("quantize-\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: TestPaths.fixture("core-long-gop-audio.mp4"), to: file)
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: file)
    }

    override func tearDown() async throws {
        pump?.stop()
        pump = nil
        player?.cleanup()
        player = nil
        FFmpegDecoder.setExecutableForTesting(nil, for: file)
        let key = WaveformCache.hotCueSourceIdentifier(for: file), cache = WaveformCache.beatGridFile(for: file).deletingLastPathComponent()
        for saved in (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
        where saved.lastPathComponent.hasPrefix(key) {
            try? FileManager.default.removeItem(at: saved)
        }
        try? FileManager.default.removeItem(at: file)
        try await super.tearDown()
    }

    /// The deck with its file, sound and grid, and Q on.
    private func load(outputLatency: Double = 0.1) async throws {
        player = PlayerViewModel()
        player.playerService.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            engine.setOutputLatencyForTesting(outputLatency)
            return engine
        }
        player.isLooping = true
        XCTAssertTrue(player.loadVideo(url: file, displayTitle: "Quantize"))
        try await waitUntil("the file and its sound") {
            self.player.loadedVideoURL == self.file && self.player.playerService.audioRate != nil
        }
        XCTAssertEqual(player.durationSeconds, 2.5, accuracy: 0.01, "five beats, so a loop keeps the beat")
        let beats = (0..<Int(player.durationSeconds / interval)).map { firstBeat + Double($0) * interval }
        player.shownBeatGrid = BeatGrid(bpm: 120, beats: beats, bars: [])
        player.dualDeckQuantizes = true
        pump = RealTimePump(try XCTUnwrap(player.playerService.currentAudioEngineForTesting))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 10
        while CACurrentMediaTime() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("\(what) did not come within ten seconds")
        throw CancellationError()
    }

    private func play() async throws {
        player.play()
        // Past the output's latency, where the time stands.
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(player.playbackState, .playing)
    }

    private func heard(at time: CFTimeInterval) throws -> Double {
        try XCTUnwrap(player.playerService.playingAudioTime(at: time).seconds)
    }

    /// How far two places are from being equally far from their beats, in seconds.
    private func apart(_ one: Double, _ other: Double) -> Double {
        let beats = (one - other) / interval
        return abs(beats - beats.rounded()) * interval
    }

    /// `jump` keeps the beat, right away and once it is heard.
    private func assertKeepsTheBeat(near target: Double, rate: Double = 1, _ jump: () -> Void, line: UInt = #line) async throws {
        let before = CACurrentMediaTime()
        let playing = try heard(at: before)
        jump()
        let after = CACurrentMediaTime()
        let landed = try heard(at: after)
        XCTAssertEqual(landed, target, accuracy: interval / 2 + 0.02 + (after - before) * rate, line: line)
        XCTAssertEqual(apart(landed - after * rate, playing - before * rate), 0, accuracy: 0.003, "right away", line: line)
        try await Task.sleep(for: .milliseconds(200))
        let later = CACurrentMediaTime()
        XCTAssertEqual(apart(try heard(at: later) - later * rate, playing - before * rate), 0, accuracy: 0.003, "heard", line: line)
    }

    func testAHotCueJumpGoesOnWithTheBeat() async throws {
        try await load()
        player.restoreHotCues([2.03 / player.durationSeconds])
        try await play()
        try await assertKeepsTheBeat(near: 2.03) { player.triggerHotCue(at: 0) }
        XCTAssertEqual(player.playbackState, .playing)
        player.setBasePlaybackRate(1.06)
        // The output still plays at the old rate for its latency.
        try await Task.sleep(for: .milliseconds(250))
        player.restoreHotCues([1.27 / player.durationSeconds])
        try await assertKeepsTheBeat(near: 1.27, rate: 1.06) { player.triggerHotCue(at: 0) }
    }

    func testAPausedJumpAndOneWithoutAGridLandRightThere() async throws {
        try await load()
        player.jump(toNormalized: 0.4)
        XCTAssertEqual(player.normalizedPosition, 0.4, accuracy: 1e-6)
        try await play()
        XCTAssertTrue(player.jumpInStep(toNormalized: 0.4))
        player.shownBeatGrid = nil
        XCTAssertFalse(player.jumpInStep(toNormalized: 0.4))
        player.jump(toNormalized: 0.4)
        XCTAssertEqual(player.normalizedPosition, 0.4, accuracy: 1e-6)
    }

    func testWithoutQNothingMovesToABeat() async throws {
        try await load()
        player.dualDeckQuantizes = false
        player.jump(toNormalized: 0.43)
        XCTAssertEqual(player.positionOnBeat(0.43, for: .start), 0.43)
        player.triggerHotCue(at: 2)
        XCTAssertEqual(player.hotCues[2] ?? 0, 0.43, accuracy: 1e-6)
        try await play()
        XCTAssertFalse(player.jumpInStep(toNormalized: 0.4))
    }

    func testAJumpStaysInThePlaybackRange() async throws {
        try await load()
        let length = player.durationSeconds
        player.restorePlaybackRange(PlaybackRange(start: 1.1 / length, end: 2.1 / length))
        try await play()
        for target in [1.1, 1.5, 2.09] {
            XCTAssertTrue(player.jumpInStep(toNormalized: target / length))
            XCTAssertGreaterThanOrEqual(player.normalizedPosition * length, 1.1 - 1e-6)
            XCTAssertLessThan(player.normalizedPosition * length, 2.1)
        }
    }

    // MARK: Points

    func testHotCuesAndTheCuePointAreSetOnBeats() async throws {
        try await load()
        let length = player.durationSeconds
        player.seek(toNormalized: 1.7 / length)
        player.triggerHotCue(at: 3)
        XCTAssertEqual((player.hotCues[3] ?? 0) * length, 1.6, accuracy: 1e-3)

        player.cuePress()
        XCTAssertEqual(player.cuePoint ?? 0, 1.6, accuracy: 1e-3)
        XCTAssertEqual(player.normalizedPosition * length, 1.6, accuracy: 2e-3, "the next press plays from it")
        XCTAssertFalse(player.isCueHeld)
        player.cuePress()
        XCTAssertTrue(player.isCueHeld)
        player.cueRelease()
    }

    /// The beat nearest the end of a loop is its out point, where nothing can start.
    func testPointsSetByTheEdgesOfARangeGoOnABeatInIt() async throws {
        try await load()
        let length = player.durationSeconds
        func hotCue(in range: (Double, Double), at seconds: Double) -> Double {
            player.restorePlaybackRange(PlaybackRange(start: range.0 / length, end: range.1 / length))
            player.seek(toNormalized: seconds / length)
            player.restoreHotCues([])
            player.removeHotCue(at: 0)
            player.triggerHotCue(at: 0)
            return (player.hotCues[0] ?? 0) * length
        }
        XCTAssertEqual(hotCue(in: (1.1, 2.1), at: 2.05), 1.1, accuracy: 1e-3, "the loop's one again")
        XCTAssertEqual(hotCue(in: (1.3, 2.1), at: 2.05), 1.6, accuracy: 1e-3, "the loop starts on no beat")
        XCTAssertEqual(hotCue(in: (1.3, 2.1), at: 1.31), 1.6, accuracy: 1e-3)
        // Edges set by ear, 20 ms after their beats.
        XCTAssertEqual(hotCue(in: (1.12, 2.12), at: 1.12), 1.12, accuracy: 1e-3, "not a beat late")
        XCTAssertEqual(hotCue(in: (1.12, 2.12), at: 1.2), 1.12, accuracy: 1e-3)
        XCTAssertEqual(hotCue(in: (1.12, 2.12), at: 2.05), 1.12, accuracy: 1e-3)
        // And 30 ms before them: the beat is in the loop.
        XCTAssertEqual(hotCue(in: (1.07, 2.07), at: 2.03), 1.1, accuracy: 1e-3)
        XCTAssertEqual(hotCue(in: (1.07, 2.07), at: 1.08), 1.1, accuracy: 1e-3)
        player.isLooping = false
        XCTAssertEqual(hotCue(in: (1.1, 2.1), at: 2.05), 1.6, accuracy: 1e-3, "it stops there")
        XCTAssertEqual(hotCue(in: (1.1, 2.1005), at: 2.1005), 1.6, accuracy: 1e-3)
    }

    /// Brackets dragged ahead of a playing deck leave it playing on towards them.
    func testAHotCueSetOnTheWayToTheRangeGoesOnABeatToo() async throws {
        try await load()
        let length = player.durationSeconds
        try await play()
        player.restorePlaybackRange(PlaybackRange(start: 1.6 / length, end: 2.1 / length))
        XCTAssertLessThan(player.normalizedPosition * length, 1.3)
        player.triggerHotCue(at: 0)
        let beats = ((player.hotCues[0] ?? 0) * length - firstBeat) / interval
        XCTAssertEqual(beats, beats.rounded(), accuracy: 0.002)
        XCTAssertLessThan(beats, 2.5)
    }

    func testRangeEdgesGoOnBeatsAWholeBeatApart() async throws {
        try await load()
        let length = player.durationSeconds
        func edge(_ seconds: Double, _ edge: PlaybackRange.Edge) -> Double { player.positionOnBeat(seconds / length, for: edge) * length }
        XCTAssertEqual(edge(1.2, .start), 1.1, accuracy: 1e-6)
        XCTAssertEqual(edge(1.4, .end), 1.6, accuracy: 1e-6)
        XCTAssertEqual(player.positionOnBeat(0, for: .start), 0, "the ends of the file stay in reach")
        XCTAssertEqual(player.positionOnBeat(1, for: .end), 1)
        player.restorePlaybackRange(PlaybackRange(start: 1.1 / length, end: 2.1 / length))
        XCTAssertEqual(edge(1.15, .end), 1.6, accuracy: 1e-6)
        XCTAssertEqual(edge(0.6, .end), 1.6, accuracy: 1e-6)
        XCTAssertEqual(edge(2.05, .start), 1.6, accuracy: 1e-6)
    }

    // MARK: The timeline

    private func makeBar() -> DeckOverviewBarView {
        let bar = DeckOverviewBarView(player: player, sync: SyncViewModel(), waveform: Just<WaveformData?>(nil).eraseToAnyPublisher())
        bar.frame = NSRect(x: 0, y: 0, width: 200, height: DeckOverviewBarView.height)
        bar.reconcile()
        return bar
    }

    func testAClickOnTheTimelineJumpsOnceAndGoesOnWithTheBeat() async throws {
        try await load()
        let bar = makeBar()
        try await play()
        let target = 0.5 * player.durationSeconds
        try await assertKeepsTheBeat(near: target) { bar.beginDrag(atX: 100) }
        // Held for a moment, a pixel off: it does not jump back.
        let before = CACurrentMediaTime(), playing = try heard(at: before)
        bar.continueDrag(toX: 101)
        bar.endDrag(atX: 101)
        let after = CACurrentMediaTime()
        XCTAssertEqual(try heard(at: after) - after, playing - before, accuracy: 0.003)
        XCTAssertNil(bar.dragPosition)
    }

    func testADragOnTheTimelineKeepsTheBeatAllAlong() async throws {
        try await load()
        let bar = makeBar()
        try await play()
        let length = player.durationSeconds
        bar.beginDrag(atX: 60)
        for x in [80, 110, 130] as [CGFloat] {
            try await assertKeepsTheBeat(near: Double(x) / 200 * length) { bar.continueDrag(toX: x) }
        }
        try await assertKeepsTheBeat(near: 0.4 * length) { bar.endDrag(atX: 80) }
        XCTAssertEqual(player.playbackState, .playing)
    }

    func testRightClickMarkersGoOnBeats() async throws {
        try await load()
        let length = player.durationSeconds
        let bar = makeBar()
        func click(at seconds: Double) { bar.rightClick(atX: seconds / length * bar.bounds.width) }
        player.restoreMarkers([])
        player.restorePlaybackRange(PlaybackRange(start: 0.6 / length, end: 1.6 / length))
        click(at: 1.27)
        XCTAssertEqual(player.markers.count, 1)
        XCTAssertEqual((player.markers.first ?? 0) * length, 1.1, accuracy: 1e-6)
        click(at: 1.27)
        XCTAssertEqual(player.markers, [], "a second click takes it away again")
        // Past the end of the loop it stays by the click, and does not go to the loop's start.
        click(at: 1.75)
        XCTAssertEqual((player.markers.first ?? 0) * length, 1.6, accuracy: 1e-6)
        player.dualDeckQuantizes = false
        click(at: 0.93)
        XCTAssertEqual((player.markers.first ?? 0) * length, 0.93, accuracy: 1e-6)
        // The waveform's is at the playhead.
        player.dualDeckQuantizes = true
        player.restoreMarkers([])
        player.seek(toNormalized: 1.27 / length)
        player.toggleMarker(at: player.normalizedPosition)
        XCTAssertEqual((player.markers.first ?? 0) * length, 1.1, accuracy: 1e-6)
        // Of two within its 2 s, the one at the playhead goes.
        player.restoreMarkers([0.6 / length, 1.1 / length, 1.6 / length])
        player.toggleMarker(at: 1.1 / length)
        XCTAssertEqual(player.markers.map { ($0 * length * 10).rounded() }, [6, 16])
    }

    func testABracketDragGoesOnBeatsUnlessAMarkerIsNearer() async throws {
        let magnetic = AppSettings.shared.markerMagnetic
        AppSettings.shared.markerMagnetic = true
        defer { AppSettings.shared.markerMagnetic = magnetic }
        try await load()
        let length = player.durationSeconds
        let bar = makeBar()
        let width = Double(bar.bounds.width)
        bar.beginDrag(atX: 1)
        bar.continueDrag(toX: 1.25 / length * width)
        XCTAssertEqual((player.playbackRange?.start ?? 0) * length, 1.1, accuracy: 1e-6)
        player.restoreMarkers([1.25 / length])
        bar.endDrag(atX: 1.26 / length * width)
        XCTAssertEqual((player.playbackRange?.start ?? 0) * length, 1.25, accuracy: 1e-6)
    }
}
