import CoreAudio
import CoreMedia
import XCTest

final class SyncSessionLifecycleTests: XCTestCase {
    private final class FakeOrchestrator: AudioSyncOrchestrating {
        var latencyCompensation: Double = 0
        var starts = 0
        var stops = 0
        var failureMessages: [String] = []
        var snapshot: AudioSyncActivitySnapshot?
        var streams: [AsyncStream<AudioSyncEvent>.Continuation] = []

        var failingURLs: Set<URL> = []
        /// While set, preparations wait until `finishPreparation(of:)`.
        var holdsPreparations = false
        var preparedURLs: [URL] = []
        private var heldPreparations: [(url: URL, continuation: CheckedContinuation<Void, Never>)] = []

        /// On the main actor, like the tests that read and resume it; a held preparation is
        /// recorded in the same step as its URL.
        @MainActor
        func prepareVideoAudio(url: URL) async -> Bool {
            preparedURLs.append(url)
            if holdsPreparations {
                await withCheckedContinuation { heldPreparations.append((url, $0)) }
            }
            return !failingURLs.contains(url)
        }
        @MainActor
        func finishPreparation(of url: URL) {
            let held = heldPreparations.filter { $0.url == url }
            heldPreparations.removeAll { $0.url == url }
            held.forEach { $0.continuation.resume() }
        }
        func resetPreparedVideoAudio() {}
        func setInputDevice(_ selection: AudioDeviceSelection) {}
        func startListening() async throws -> AsyncStream<AudioSyncEvent> {
            starts += 1
            return AsyncStream { streams.append($0) }
        }
        func updateLocalTrackingEstimate(_ estimate: AudioSyncClockEstimate?) {}
        func activitySnapshot() -> AudioSyncActivitySnapshot? { snapshot }
        func reportRuntimeFailure(_ message: String) {
            failureMessages.append(message)
            streams.last?.yield(.failure(AudioSyncFailure(message)))
        }
        func stopListening() { stops += 1 }
    }

    private final class Commands {
        var seeks: [Double] = []
        var rates: [Float] = []
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .milliseconds(500),
        _ condition: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition() && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Condition did not become true within \(timeout)")
    }

    @MainActor
    func testStartStopRestartRejectsOldEventsAndRestoresRate() async throws {
        let fake = FakeOrchestrator()
        let viewModel = SyncViewModel(orchestrator: fake)
        var rates: [Float] = []
        viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { rates.append($0) })
        try await waitUntil { fake.starts == 1 }
        XCTAssertTrue(viewModel.isListening)
        viewModel.stopSync()
        XCTAssertEqual(rates, [1.0])
        XCTAssertFalse(viewModel.isActive)

        viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { rates.append($0) })
        try await waitUntil { fake.starts == 2 }
        fake.streams[0].yield(.failure(AudioSyncFailure("old session")))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(viewModel.isListening)
        fake.streams[1].yield(.failure(AudioSyncFailure("current session")))
        try await waitUntil { viewModel.isFailed }
        XCTAssertEqual(viewModel.errorMessage, "Auto Sync failed: current session")
        viewModel.stopSync()
        XCTAssertEqual(rates, [1.0, 1.0])
        XCTAssertFalse(viewModel.isActive)
    }

    @MainActor
    func testReferenceAudioIsReadyOnlyAfterItsPreparationSucceeds() async throws {
        let fake = FakeOrchestrator()
        fake.holdsPreparations = true
        let viewModel = SyncViewModel(orchestrator: fake)
        XCTAssertEqual(viewModel.referenceAudio, .none)

        let url = URL(fileURLWithPath: "/tmp/reference.mov")
        viewModel.prepareAudio(url: url)
        XCTAssertEqual(viewModel.referenceAudio, .preparing)
        try await waitUntil { fake.preparedURLs.count == 1 }
        XCTAssertFalse(viewModel.isReferenceReady)

        fake.finishPreparation(of: url)
        try await waitUntil { viewModel.isReferenceReady }

        // The orchestrator keeps this URL's reference; preparing it again keeps Auto Sync usable.
        viewModel.prepareAudio(url: url)
        XCTAssertTrue(viewModel.isReferenceReady)
        try await waitUntil { fake.preparedURLs.count == 2 }
        fake.finishPreparation(of: url)

        viewModel.resetPreparedAudio()
        XCTAssertEqual(viewModel.referenceAudio, .none)
    }

    @MainActor
    func testFailedReferencePreparationIsReported() async throws {
        let fake = FakeOrchestrator()
        let url = URL(fileURLWithPath: "/tmp/silent.mov")
        fake.failingURLs = [url]
        let viewModel = SyncViewModel(orchestrator: fake)
        viewModel.prepareAudio(url: url)
        try await waitUntil { viewModel.referenceAudio == .failed }
        XCTAssertFalse(viewModel.isReferenceReady)
    }

    @MainActor
    func testSupersededPreparationsDoNotChangeTheReferenceState() async throws {
        let fake = FakeOrchestrator()
        fake.holdsPreparations = true
        let viewModel = SyncViewModel(orchestrator: fake)
        let old = URL(fileURLWithPath: "/tmp/old.mov")
        let current = URL(fileURLWithPath: "/tmp/current.mov")
        fake.failingURLs = [current]

        viewModel.prepareAudio(url: old)
        try await waitUntil { fake.preparedURLs.count == 1 }
        viewModel.resetPreparedAudio()
        fake.finishPreparation(of: old)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(viewModel.referenceAudio, .none, "a reset discards the old preparation")

        viewModel.prepareAudio(url: old)
        try await waitUntil { fake.preparedURLs.count == 2 }
        viewModel.prepareAudio(url: current)
        try await waitUntil { fake.preparedURLs.count == 3 }
        fake.finishPreparation(of: current)
        try await waitUntil { viewModel.referenceAudio == .failed }
        fake.finishPreparation(of: old)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(viewModel.referenceAudio, .failed, "the old URL's success arrives too late")
    }

    @MainActor
    func testWatchdogReportsStoppedInputAndStopClearsFailure() async throws {
        let fake = FakeOrchestrator()
        fake.snapshot = AudioSyncActivitySnapshot(
            lastAudioHostTime: 0, lastMatcherHostTime: 0, activeQueryStartedHostTime: nil
        )
        let viewModel = SyncViewModel(
            orchestrator: fake, now: { 10 }, watchdogInterval: .milliseconds(20)
        )
        var rates: [Float] = []
        viewModel.startSync(currentTime: { 0 }, onSeek: { _ in true }, onRateAdjust: { rates.append($0) })
        try await waitUntil { viewModel.isFailed }
        XCTAssertEqual(fake.failureMessages, ["Microphone input stopped delivering audio"])
        viewModel.stopSync()
        XCTAssertEqual(rates, [1.0])
        XCTAssertFalse(viewModel.isFailed)
    }

    @MainActor
    func testRateCommandsCarryTheMatchedTempoWithoutThePhaseCorrection() async throws {
        let fake = FakeOrchestrator()
        let viewModel = SyncViewModel(orchestrator: fake, now: { 100 })
        var commands: [(rate: Float, tempo: Float?)] = []
        viewModel.startSync(currentTime: { 29.9 }, onSeek: { _ in true }, onRateAdjust: { [weak viewModel] rate in
            commands.append((rate, viewModel?.matchedTempo))
        })
        try await waitUntil { fake.streams.count == 1 }
        fake.streams[0].yield(.match(SyncResult(
            confidence: 0.9, frequencySkew: 0, observationHostTime: 100,
            rateAnchorPosition: 30, rateAnchorHostTime: 100, latencyCompensation: 0,
            playbackRateHint: nil, playbackModeHint: .unknown
        )))
        try await waitUntil { !commands.isEmpty }
        // 100 ms behind the audio: the rate catches up, the tempo stays the audio's.
        XCTAssertGreaterThan(commands[0].rate, 1)
        XCTAssertEqual(commands[0].tempo ?? 0, 1, accuracy: 1e-6)

        viewModel.stopSync()
        XCTAssertEqual(commands.last?.rate, 1)
        XCTAssertNil(commands.last?.tempo, "The rate given back follows no external tempo")
    }

    /// Runs one session whose first match puts the external audio at `position`.
    /// A fresh session accepts its first match as is.
    @MainActor
    private func stateAfterMatch(
        at position: Double,
        playhead: Double,
        range: ClosedRange<Double>?,
        duration: Double? = nil,
        commands: Commands
    ) async throws -> (state: SyncState, syncedPosition: Double?) {
        let fake = FakeOrchestrator()
        let viewModel = SyncViewModel(orchestrator: fake, now: { 100 })
        viewModel.startSync(
            currentTime: { playhead },
            playbackRange: { range },
            duration: { duration },
            onSeek: { commands.seeks.append(CMTimeGetSeconds($0)); return true },
            onRateAdjust: { commands.rates.append($0) }
        )
        try await waitUntil { fake.streams.count == 1 }
        fake.streams[0].yield(.match(SyncResult(
            confidence: 0.9, frequencySkew: 0, observationHostTime: 100,
            rateAnchorPosition: position, rateAnchorHostTime: 100, latencyCompensation: 0,
            playbackRateHint: nil, playbackModeHint: .unknown
        )))
        try await waitUntil { !viewModel.isListening }
        let result = (viewModel.state, viewModel.syncedPositionSeconds)
        viewModel.stopSync()
        return result
    }

    @MainActor
    func testMatchesOutsidePlaybackRangeLeaveTheRangeLooping() async throws {
        let outside = Commands()
        let past = try await stateAfterMatch(at: 30, playhead: 15, range: 10...20, commands: outside)
        XCTAssertEqual(past.state, .outsideRange(30))
        XCTAssertEqual(past.syncedPosition, 30, "The sync marker still shows where the audio is")
        XCTAssertEqual(outside.seeks, [])
        XCTAssertEqual(outside.rates.first, 1.0)

        let tail = Commands()
        let lateJump = try await stateAfterMatch(at: 19.8, playhead: 10, range: 10...20, commands: tail)
        XCTAssertEqual(lateJump.state, .outsideRange(19.8), "No jump into the range's last moments")
        XCTAssertEqual(tail.seeks, [])

        let tracking = Commands()
        let nearEnd = try await stateAfterMatch(at: 19.8, playhead: 19.7, range: 10...20, commands: tracking)
        XCTAssertEqual(nearEnd.state, .synced(19.8), "Small drift near the out point is still corrected")
        XCTAssertEqual(tracking.seeks, [])

        let inside = Commands()
        let entered = try await stateAfterMatch(at: 15, playhead: 10, range: 10...20, commands: inside)
        XCTAssertEqual(entered.state, .synced(15))
        XCTAssertEqual(inside.seeks, [15])

        let whole = Commands()
        let noRange = try await stateAfterMatch(at: 30, playhead: 0, range: nil, commands: whole)
        XCTAssertEqual(noRange.state, .synced(30), "A video of unknown length follows the audio anywhere")
        XCTAssertEqual(whole.seeks, [30])
    }

    @MainActor
    func testWithoutARangeMatchesPastTheEndOfTheVideoDoNotSeek() async throws {
        let past = Commands()
        let beyond = try await stateAfterMatch(at: 30, playhead: 5, range: nil, duration: 20, commands: past)
        XCTAssertEqual(beyond.state, .outsideRange(30), "The whole file is the range")
        XCTAssertEqual(beyond.syncedPosition, 30)
        XCTAssertEqual(past.seeks, [])
        XCTAssertEqual(past.rates.first, 1.0)

        let tail = Commands()
        let lateJump = try await stateAfterMatch(at: 19.8, playhead: 5, range: nil, duration: 20, commands: tail)
        XCTAssertEqual(lateJump.state, .outsideRange(19.8), "No jump into the video's last moments")
        XCTAssertEqual(tail.seeks, [])

        let inside = Commands()
        let entered = try await stateAfterMatch(at: 15, playhead: 5, range: nil, duration: 20, commands: inside)
        XCTAssertEqual(entered.state, .synced(15))
        XCTAssertEqual(inside.seeks, [15])

        for unknown in [0, -1, .nan, .infinity] as [Double] {
            let commands = Commands()
            let result = try await stateAfterMatch(at: 30, playhead: 5, range: nil, duration: unknown, commands: commands)
            XCTAssertEqual(result.state, .synced(30), "A length of \(unknown) is not known")
            XCTAssertEqual(commands.seeks, [30])
        }
    }
}
