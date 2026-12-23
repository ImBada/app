import Combine
import XCTest

/// The deck's wiring: MIDI actions, playlist registration, reactions to model changes, teardown.
@MainActor
final class DeckControllerTests: XCTestCase {
    private var controllers: [DeckController] = []

    override func tearDown() {
        controllers.forEach { $0.stop() }
        controllers = []
        super.tearDown()
    }

    /// Never touches a microphone.
    private final class IdleOrchestrator: AudioSyncOrchestrating {
        var latencyCompensation: Double = 0
        func prepareVideoAudio(url: URL) async -> Bool { false }
        func resetPreparedVideoAudio() {}
        func setInputDevice(_ selection: AudioDeviceSelection) {}
        func startListening() async throws -> AsyncStream<AudioSyncEvent> { AsyncStream { $0.finish() } }
        func updateLocalTrackingEstimate(_ estimate: AudioSyncClockEstimate?) {}
        func activitySnapshot() -> AudioSyncActivitySnapshot? { nil }
        func reportRuntimeFailure(_ message: String) {}
        func stopListening() {}
    }

    private func makeController() -> DeckController {
        let controller = DeckController(
            sync: SyncViewModel(orchestrator: IdleOrchestrator(), inputDevice: Empty().eraseToAnyPublisher()),
            midi: MIDIViewModel(deck: 1, liveInputsEnabled: false)
        )
        controllers.append(controller)
        return controller
    }

    private func nextTurn() {
        let turn = expectation(description: "next main-queue turn")
        DispatchQueue.main.async { turn.fulfill() }
        wait(for: [turn], timeout: 1)
    }

    func testStartRegistersTheDeckAndStopLetsGo() {
        let deck = makeController()
        let number = deck.player.syphonInstanceNumber
        XCTAssertNil(deck.midi.onAction)

        deck.start()
        XCTAssertTrue(PlaylistViewModel.shared.sortedDeckNumbers.contains(number))
        XCTAssertNotNil(deck.midi.onAction)
        XCTAssertNotNil(deck.midi.onCCValue)

        deck.stop()
        XCTAssertFalse(PlaylistViewModel.shared.sortedDeckNumbers.contains(number))
        XCTAssertNil(deck.midi.onAction)
        XCTAssertNil(deck.midi.onActionRelease)
        XCTAssertNil(deck.midi.onCCValue)
        XCTAssertNil(deck.midi.onRelativeCCValue)
        XCTAssertNil(deck.midi.onFeedbackSyncRequested)
    }

    func testMIDIActionsAndFadersDriveThePlayer() {
        let deck = makeController()
        deck.start()
        let player = deck.player

        let looping = player.isLooping
        deck.midi.onAction?(.loopToggle)
        XCTAssertEqual(player.isLooping, !looping)
        deck.midi.onAction?(.muteToggle)
        XCTAssertTrue(player.isMuted)

        player.setBasePlaybackRate(1.2)
        deck.midi.onAction?(.playbackRateReset)
        XCTAssertEqual(player.basePlaybackRate, DeckPlaybackRate.defaultRate)

        deck.midi.onCCValue?(.volume, 0.3)
        XCTAssertEqual(player.volume, 0.3, accuracy: 0.0001)
        deck.midi.onCCValue?(.playbackRate, 1)
        XCTAssertEqual(player.basePlaybackRate,
                       DeckPlaybackRate.rate(forNormalizedPosition: 1, in: AppSettings.shared.playbackRateRange))
    }

    /// A copy of the fixture under a name of its own, and what the cache keeps of it.
    private func savedFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("deck-saved-\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: TestPaths.fixture("core-long-silent.mp4"), to: url)
        addTeardownBlock {
            WaveformCache.clearHotCueSessionForTesting(for: url)
            let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
            for suffix in [".json", ".metadata.json"] {
                try? FileManager.default.removeItem(at: cache.appendingPathComponent(WaveformCache.hotCueSourceIdentifier(for: url) + suffix))
            }
            try? FileManager.default.removeItem(at: url)
        }
        WaveformCache.saveWaveform(WaveformData(samples: [0.2, 0.8], bands: [], sampleRate: 44_100, duration: 2), for: url)
        WaveformCache.saveMarkers([0.3], for: url)
        WaveformCache.saveCuePoint(0.4, for: url)
        WaveformCache.savePlaybackRange(PlaybackRange(start: 0.25, end: 0.75), for: url)
        WaveformCache.mutateHotCue(at: 7, mutation: .assignIfEmpty(0.6), for: url)
        // As after a relaunch: from the file.
        WaveformCache.clearHotCueSessionForTesting(for: url)
        return url
    }

    /// Decoding what is kept of a file takes milliseconds: once a load, and never on the main thread.
    func testWhatIsKeptOfAFileIsReadOnceOffTheMainThread() async throws {
        let url = try savedFile()
        let deck = makeController()
        deck.start()
        let registry = MiniDeckRegistry()
        let number = try XCTUnwrap(registry.reserveNumber())
        let mini = MiniDeckController(number: number, registry: registry, player: PlayerViewModel(miniDeckNumber: number),
                                      midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        mini.start()
        defer { mini.stop() }
        for player in [deck.player, mini.player] {
            WaveformCache.entryReadsForTesting = []
            XCTAssertTrue(player.loadVideo(url: url))
            try await waitUntilReady(player)
            // The deck's own turns after the load.
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(WaveformCache.entryReadsForTesting, [false], "read once, not on the main thread")
            XCTAssertEqual(player.markers, [0.3])
            XCTAssertEqual(player.cuePoint, 0.4)
            XCTAssertEqual(player.hotCues, [nil, nil, nil, nil, nil, nil, nil, 0.6])
            XCTAssertEqual(player.playbackRange, PlaybackRange(start: 0.25, end: 0.75))
            XCTAssertEqual(player.normalizedPosition, 0.25, accuracy: 0.01)
        }
        XCTAssertEqual(deck.waveform.waveformData?.samples.count, 2)
    }

    /// Another deck gave the file a hot cue after it was read here, and before the video was there.
    func testAHotCueEditedWhileTheFileOpensStays() async throws {
        let url = try savedFile()
        let player = makeController().player
        let read = WaveformCache.loadSaved(for: url)
        XCTAssertTrue(player.loadVideo(url: url, checksLength: false))
        XCTAssertFalse(player.isVideoLoaded)
        WaveformCache.mutateHotCue(at: 0, mutation: .assignIfEmpty(0.1), for: url)
        var shown: [[Double?]] = []
        let subscription = player.$hotCues.sink { shown.append($0) }
        defer { subscription.cancel() }
        // What was read before the edit; the load's own reading may have it already.
        player.playerDidLoadVideo(VideoItem(url: url), firstFrame: nil, saved: read, loadID: try XCTUnwrap(player.currentLoadID()))
        try await waitUntilReady(player)
        XCTAssertEqual(player.hotCues, [0.1, nil, nil, nil, nil, nil, nil, 0.6])
        XCTAssertTrue(shown.allSatisfy { $0[0] == 0.1 }, "\(shown)")
    }

    /// The deck shows none of what is kept of the file yet: an edit must not take its place.
    func testEditsWhileAFileOpensLeaveWhatIsKeptOfIt() async throws {
        let url = try savedFile()
        let player = makeController().player
        XCTAssertTrue(player.loadVideo(url: url, checksLength: false))
        XCTAssertFalse(player.isVideoLoaded)
        player.toggleMarker(at: 0.9)
        player.commitPlaybackRange()
        try await waitUntilReady(player)
        XCTAssertEqual(player.markers, [0.3])
        XCTAssertEqual(player.playbackRange, PlaybackRange(start: 0.25, end: 0.75))
        let kept = WaveformCache.loadSaved(for: url)
        XCTAssertEqual(kept.markers, [0.3])
        XCTAssertEqual(kept.playbackRange, PlaybackRange(start: 0.25, end: 0.75))
        player.toggleMarker(at: 0.9)
        XCTAssertEqual(WaveformCache.loadSaved(for: url).markers, [0.3, 0.9])
    }

    private func waitUntilReady(_ player: PlayerViewModel) async throws {
        let deadline = Date().addingTimeInterval(5)
        while player.audioProcessing != .ready, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(player.isVideoLoaded)
    }

    func testUnloadingTheVideoClearsTheWaveform() {
        let deck = makeController()
        deck.player.isVideoLoaded = true
        deck.start()
        deck.waveform.waveformData = WaveformData(samples: [0.5], bands: [], sampleRate: 48_000, duration: 1)

        deck.player.isVideoLoaded = false
        XCTAssertNotNil(deck.waveform.waveformData, "the deck reacts on the next turn, as SwiftUI's onChange did")
        nextTurn()
        XCTAssertNil(deck.waveform.waveformData)
    }

    func testALoadThatReplacesAnUnfinishedOneClearsItsWaveform() {
        let deck = makeController()
        deck.start()
        let audio = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        deck.player.earlyAudioURL = audio
        nextTurn()
        XCTAssertEqual(deck.waveform.currentSourceURL, audio, "the clip's audio came before the clip loaded")

        // A still image replaces it before the clip reported itself loaded: `isVideoLoaded` only rises.
        deck.player.earlyAudioURL = nil
        deck.player.isVideoLoaded = true
        nextTurn()
        XCTAssertNil(deck.waveform.currentSourceURL)
        XCTAssertNil(deck.waveform.waveformData)
    }

    func testANewSyphonNumberMovesTheDecksRegistration() {
        let deck = makeController()
        deck.start()
        let old = deck.player.syphonInstanceNumber
        let new = old + 20
        deck.player.syphonInstanceNumber = new
        nextTurn()
        XCTAssertTrue(PlaylistViewModel.shared.sortedDeckNumbers.contains(new))
        XCTAssertFalse(PlaylistViewModel.shared.sortedDeckNumbers.contains(old))
        deck.stop()
        XCTAssertFalse(PlaylistViewModel.shared.sortedDeckNumbers.contains(new))
    }
}
