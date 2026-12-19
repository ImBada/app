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
        XCTAssertNotNil(deck.waveform.cachedHotCuesCallback)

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

    func testCachedHotCuesReachThePlayer() {
        let deck = makeController()
        deck.start()
        let cues: [Double?] = [0.25, nil, nil, nil, nil, nil, nil, 0.75]
        deck.waveform.cachedHotCuesCallback?(cues)
        XCTAssertEqual(deck.player.hotCues, cues)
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
