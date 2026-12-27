import CoreMedia
import Combine
import XCTest

final class PlayerViewModelLifecycleTests: XCTestCase {
    private actor AudioReadyGate {
        let entered: XCTestExpectation
        private(set) var audioURL: URL?
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false

        init(entered: XCTestExpectation) { self.entered = entered }

        func hold(_ url: URL) async {
            audioURL = url
            entered.fulfill()
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func fixture(_ name: String) -> URL {
        TestPaths.fixture(name)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !condition() && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), "Media lifecycle did not settle within three seconds")
    }

    @MainActor
    private func waitForCurrentLoadCompletion(_ model: PlayerViewModel) async -> Bool {
        guard let completion = model.currentLoadCompletionForTesting else {
            XCTFail("No load or teardown task to observe")
            return false
        }
        let finished = expectation(description: "load or teardown task completed")
        // Poll the completion token so cancellation never waits on a stuck loadTask.value.
        let observer = Task {
            while !Task.isCancelled {
                if completion.isComplete {
                    if !Task.isCancelled { finished.fulfill() }
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        let result = await XCTWaiter.fulfillment(of: [finished], timeout: 3)
        observer.cancel()
        await observer.value
        guard result == .completed else {
            XCTFail("Load or teardown task did not finish within three seconds (\(result))")
            return false
        }
        return true
    }

    @MainActor
    private func configureOfflineAudio(_ model: PlayerViewModel, gate: AudioReadyGate) throws {
        let audioFixture = fixture("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: audioFixture)
        model.playerService.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
        model.playerService.audioReadyGateForTesting = { url in await gate.hold(url) }
    }

    @MainActor
    func testReplacementAndUnloadRejectStaleCallbacksFromRealLoadGeneration() async throws {
        let model = PlayerViewModel()
        let red = fixture("core-red-silent.mp4")
        let blue = fixture("core-blue-silent.mp4")
        XCTAssertTrue(model.loadVideo(url: red, displayTitle: "Red"))
        try await waitUntil { model.loadedVideoURL == red }
        XCTAssertEqual(model.frameOutput.copyMediaFrameSnapshot().sourceID?.loadID, 1)

        XCTAssertTrue(model.loadVideo(url: blue, displayTitle: "Blue"))
        try await waitUntil { model.loadedVideoURL == blue }
        XCTAssertEqual(model.frameOutput.copyMediaFrameSnapshot().sourceID?.loadID, 2)

        model.playerDidLoadVideo(VideoItem(url: red, title: "Stale"), firstFrame: nil, saved: nil, loadID: 1)
        model.playerDidUpdateTime(CMTime(seconds: 99, preferredTimescale: 600), loadID: 1)
        model.playerDidPrepareSound(URL(string: "vjdeck-audio:///stale")!, hasSound: true, loadID: 1)
        await Task.yield()
        XCTAssertEqual(model.loadedVideoURL, blue)
        XCTAssertEqual(model.videoTitle, "Blue")
        XCTAssertNotEqual(model.currentTimeSeconds, 99)
        XCTAssertNil(model.earlyAudioURL)
        XCTAssertEqual(model.frameOutput.copyMediaFrameSnapshot().sourceID?.loadID, 2)

        XCTAssertTrue(model.unloadVideo())
        model.playerDidLoadVideo(VideoItem(url: blue, title: "After unload"), firstFrame: nil, saved: nil, loadID: 2)
        await Task.yield()
        XCTAssertFalse(model.isVideoLoaded)
        XCTAssertNil(model.loadedVideoURL)
        XCTAssertNil(model.frameOutput.copyMediaFrameSnapshot().sourceID)
    }

    /// The deck sets its rate as soon as a load ends, while the first frame is still being decoded.
    @MainActor
    func testReadyDeckShowsTheFirstFrameBeforePlaying() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        XCTAssertTrue(model.loadVideo(url: fixture("core-red-silent.mp4"), displayTitle: "Red"))
        try await waitUntil { model.audioProcessing == .ready }
        try await waitUntil { model.frameOutput.copyMediaFrameSnapshot().pixelBuffer != nil }
        XCTAssertEqual(model.playbackState, .paused)
    }

    @MainActor
    func testReadyDeckWithAudioShowsTheFirstFrameAtAChangedRate() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let entered = expectation(description: "audio ready")
        let gate = AudioReadyGate(entered: entered)
        try configureOfflineAudio(model, gate: gate)
        model.setBasePlaybackRate(1.05)
        XCTAssertTrue(model.loadVideo(url: fixture("core-green-audio.mp4"), displayTitle: "Green"))
        await fulfillment(of: [entered], timeout: 3)
        await gate.release()
        try await waitUntil { model.audioProcessing == .ready }
        // The rate fader moves again before the frame arrives.
        model.setBasePlaybackRate(1.02)
        try await waitUntil { model.frameOutput.copyMediaFrameSnapshot().pixelBuffer != nil }
        XCTAssertEqual(model.playbackState, .paused)
    }

    // MARK: Play on Load

    /// Empty defaults of its own, removed after the test.
    private func makeDefaults() throws -> UserDefaults {
        let suite = "PlayerViewModelLifecycleTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    @MainActor
    func testPlayOnLoadPlaysTheNextVideoAndLeavesTheOneThere() async throws {
        let model = PlayerViewModel(defaults: try makeDefaults())
        defer { model.cleanup() }
        let red = fixture("core-red-silent.mp4"), blue = fixture("core-blue-silent.mp4")
        XCTAssertFalse(model.playsOnLoad)
        XCTAssertTrue(model.loadVideo(url: red))
        try await waitUntil { model.audioProcessing == .ready }
        XCTAssertEqual(model.playbackState, .paused)

        model.togglePlaysOnLoad()
        XCTAssertEqual(model.playbackState, .paused, "Only the next video plays")
        XCTAssertTrue(model.loadVideo(url: blue))
        try await waitUntil { model.loadedVideoURL == blue && model.playbackState == .playing }
        try await waitUntil { model.currentTimeSeconds > 0 }

        model.togglePlaysOnLoad()
        XCTAssertEqual(model.playbackState, .playing, "The one playing goes on")
        XCTAssertTrue(model.loadVideo(url: red))
        try await waitUntil { model.loadedVideoURL == red && model.audioProcessing == .ready }
        XCTAssertEqual(model.playbackState, .paused)
    }

    /// A dropped file, whose URL comes later, plays as one opened at once does.
    @MainActor
    func testPlayOnLoadPlaysAReservedLoad() async throws {
        let model = PlayerViewModel(defaults: try makeDefaults())
        defer { model.cleanup() }
        model.togglePlaysOnLoad()
        let request = try XCTUnwrap(model.beginPendingLoad())
        XCTAssertTrue(model.loadVideo(url: fixture("core-red-silent.mp4"), resolving: request))
        try await waitUntil { model.playbackState == .playing }
    }

    @MainActor
    func testPlayOnLoadStartsAtTheInPoint() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("play-on-load-\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: fixture("core-long-silent.mp4"), to: source)
        defer {
            let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
            for suffix in [".json", ".metadata.json"] {
                try? FileManager.default.removeItem(at: cache.appendingPathComponent(WaveformCache.hotCueSourceIdentifier(for: source) + suffix))
            }
            try? FileManager.default.removeItem(at: source)
        }
        WaveformCache.savePlaybackRange(try XCTUnwrap(PlaybackRange(start: 0.5, end: 0.9)), for: source)
        let model = PlayerViewModel(defaults: try makeDefaults())
        defer { model.cleanup() }
        model.togglePlaysOnLoad()
        XCTAssertTrue(model.loadVideo(url: source))
        try await waitUntil { model.playbackState == .playing && model.currentTimeSeconds > 0 }
        XCTAssertGreaterThanOrEqual(model.currentTimeSeconds, model.durationSeconds * 0.5 - 0.01)
        XCTAssertLessThan(model.currentTimeSeconds, model.durationSeconds * 0.9)
    }

    /// Playing a still image turns it.
    @MainActor
    func testPlayOnLoadLeavesAStillImageStill() async throws {
        let image = FileManager.default.temporaryDirectory.appendingPathComponent("play-on-load-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: image) }
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: image)
        let model = PlayerViewModel(defaults: try makeDefaults())
        defer { model.cleanup() }
        model.togglePlaysOnLoad()
        XCTAssertTrue(model.loadVideo(url: image))
        try await waitUntil { model.isStillImage && model.isVideoLoaded }
        XCTAssertEqual(model.playbackState, .paused)
    }

    /// Each deck keeps its own Q, by number, and the Dual Deck window's counts while the deck is in there.
    @MainActor
    func testQuantizeIsKeptForTheDecksNumberAndRestsInTheDualDeckWindow() throws {
        try XCTSkipUnless(PlayerViewModel.supportsQuantize, "Only where decks have a beat grid")
        let defaults = try makeDefaults()
        // One at a time: two open decks have different numbers.
        var model = PlayerViewModel(defaults: defaults)
        defer { model.cleanup() }
        func reopen() {
            model.cleanup()
            model = PlayerViewModel(defaults: defaults)
        }
        let number = model.syphonInstanceNumber
        XCTAssertFalse(model.isQuantized, "off until the user turns it on")
        model.toggleQuantize()
        XCTAssertTrue(model.isQuantized)
        reopen()
        XCTAssertEqual(model.syphonInstanceNumber, number)
        XCTAssertTrue(model.isQuantized, "the next one with its number")
        let miniDeck = PlayerViewModel(miniDeckNumber: 101, defaults: defaults)
        defer { miniDeck.cleanup() }
        XCTAssertFalse(miniDeck.isQuantized)

        model.dualDeckQuantizes = false
        XCTAssertFalse(model.isQuantized)
        model.dualDeckQuantizes = nil
        XCTAssertTrue(model.isQuantized)
        model.toggleQuantize()
        XCTAssertFalse(model.isQuantized)
        reopen()
        XCTAssertFalse(model.isQuantized)
    }

    /// Each deck and mini deck keeps its own, by number.
    @MainActor
    func testPlayOnLoadIsKeptForTheDecksNumber() throws {
        let defaults = try makeDefaults()
        func isOn(_ miniDeck: Int) -> Bool {
            let model = PlayerViewModel(miniDeckNumber: miniDeck, defaults: defaults)
            defer { model.cleanup() }
            return model.playsOnLoad
        }
        for _ in 0..<2 {
            let model = PlayerViewModel(miniDeckNumber: 107, defaults: defaults)
            defer { model.cleanup() }
            let wasOn = model.playsOnLoad
            model.togglePlaysOnLoad()
            XCTAssertEqual(isOn(107), !wasOn)
            XCTAssertFalse(isOn(108))
        }
    }

    @MainActor
    func testAutoSyncNeedsLoadedMedia() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        XCTAssertFalse(model.canAutoSync, "an empty Deck has nothing to match against")

        XCTAssertTrue(model.loadVideo(url: fixture("core-red-silent.mp4"), displayTitle: "Red"))
        try await waitUntil { model.isVideoLoaded }
        XCTAssertTrue(model.canAutoSync)

        XCTAssertTrue(model.unloadVideo())
        XCTAssertFalse(model.canAutoSync)
    }

    @MainActor
    func testPlaybackRangeLimitsSeeksAndKeepsMinimumLength() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let red = fixture("core-red-silent.mp4")
        XCTAssertTrue(model.loadVideo(url: red, displayTitle: "Red"))
        try await waitUntil { model.isVideoLoaded && model.durationSeconds > 0 }
        let minimumLength = PlayerViewModel.minimumPlaybackRangeSeconds / model.durationSeconds

        // Live drag updates are not persisted, so the fixture's cache stays untouched.
        model.setPlaybackRangeEdge(.start, to: 0.4, persist: false)
        XCTAssertEqual(model.playbackRange?.start ?? 0, 0.4, accuracy: 1e-9)
        XCTAssertEqual(model.normalizedPosition, 0.4, accuracy: 1e-6, "Paused playhead moves into the range")
        XCTAssertTrue(model.seek(toNormalized: 0.1))
        XCTAssertEqual(model.normalizedPosition, 0.4, accuracy: 1e-6)

        model.setPlaybackRangeEdge(.end, to: 0.3, persist: false)
        let range = try XCTUnwrap(model.playbackRange)
        XCTAssertEqual(range.end - range.start, minimumLength, accuracy: 1e-9)
        XCTAssertEqual(model.frameOutput.renderSnapshot().playbackRange, range)
        XCTAssertTrue(model.seek(toNormalized: 0.9))
        XCTAssertEqual(model.normalizedPosition, range.end, accuracy: 1e-6)

        model.setPlaybackRangeEdge(.start, to: 0, persist: false)
        XCTAssertNotNil(model.playbackRange)
        model.setPlaybackRangeEdge(.end, to: 1, persist: false)
        XCTAssertNil(model.playbackRange, "Edges moved back to the ends leave no range")
        XCTAssertTrue(model.seek(toNormalized: 0.1))
        XCTAssertEqual(model.normalizedPosition, 0.1, accuracy: 1e-6)

        model.restorePlaybackRange(PlaybackRange(start: 0.5, end: 0.75))
        XCTAssertTrue(model.unloadVideo())
        XCTAssertNil(model.playbackRange)
        XCTAssertNil(model.frameOutput.renderSnapshot().playbackRange)
    }

    @MainActor
    func testCuesOutsidePlaybackRangeActAtTheInPointWithoutBeingMoved() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let red = fixture("core-red-silent.mp4")
        XCTAssertTrue(model.loadVideo(url: red, displayTitle: "Red"))
        try await waitUntil { model.isVideoLoaded && model.durationSeconds > 0 }
        model.restoreCuePoint(0)
        model.setPlaybackRangeEdge(.start, to: 0.5, persist: false)
        XCTAssertEqual(model.normalizedPosition, 0.5, accuracy: 1e-6)

        // At the in point, CUE previews instead of moving the saved cue there.
        model.cuePress()
        XCTAssertTrue(model.isCueHeld)
        XCTAssertEqual(model.cuePoint, 0)
        model.cueRelease()
        XCTAssertFalse(model.isCueHeld)
        XCTAssertEqual(model.cuePoint, 0)
        try await waitUntil { model.playbackState == .paused && abs(model.normalizedPosition - 0.5) < 1e-3 }

        // Playing from the out point starts at the in point, so a cue after
        // the range acts there as well.
        model.setPlaybackRangeEdge(.end, to: 0.9, persist: false)
        let lateCue = model.durationSeconds * 0.95
        model.restoreCuePoint(lateCue)
        model.cuePress()
        XCTAssertTrue(model.isCueHeld)
        model.cueRelease()
        XCTAssertEqual(model.cuePoint ?? 0, lateCue, accuracy: 1e-9)
        try await waitUntil { model.playbackState == .paused && abs(model.normalizedPosition - 0.5) < 1e-3 }

        model.restoreHotCues([0.95])
        model.triggerHotCue(at: 0)
        XCTAssertEqual(model.normalizedPosition, 0.5, accuracy: 1e-6)
        model.pause()
    }

    @MainActor
    func testRapidReplacementAndUnloadDuringLoadLeaveOnlyLatestIntent() async throws {
        let model = PlayerViewModel()
        let red = fixture("core-green-audio.mp4")
        let blue = fixture("core-blue-silent.mp4")
        let gate = AudioReadyGate(entered: expectation(description: "audio engine installed in real player"))
        try configureOfflineAudio(model, gate: gate)
        defer {
            Task { await gate.release() }
            FFmpegDecoder.setExecutableForTesting(nil, for: red)
            model.cleanup()
        }

        XCTAssertTrue(model.loadVideo(url: red, displayTitle: "First"))
        await fulfillment(of: [gate.entered], timeout: 6)
        let oldHandleValue = await gate.audioURL
        let oldHandle = try XCTUnwrap(oldHandleValue)
        let cachedBeforeReplacement = await AudioUtils.extractPCM(from: oldHandle)
        XCTAssertNotNil(cachedBeforeReplacement)
        weak var oldEngine = model.playerService.currentAudioEngineForTesting
        XCTAssertNotNil(oldEngine)

        XCTAssertTrue(model.loadVideo(url: blue, displayTitle: "Second"))
        try await waitUntil { model.expectedLoadIDForTesting == 2 }
        await gate.release()
        try await waitUntil { model.loadedVideoURL == blue }
        guard await waitForCurrentLoadCompletion(model) else { return }
        XCTAssertEqual(model.videoTitle, "Second")
        XCTAssertTrue(model.isVideoLoaded)
        let cachedAfterReplacement = await AudioUtils.extractPCM(from: oldHandle)
        XCTAssertNil(cachedAfterReplacement)
        XCTAssertNil(oldEngine)

        model.playerDidPrepareSound(oldHandle, hasSound: true, loadID: 1)
        await Task.yield()
        XCTAssertNil(model.earlyAudioURL)

        XCTAssertTrue(model.unloadVideo())
        guard await waitForCurrentLoadCompletion(model) else { return }
        XCTAssertNil(model.loadedVideoURL)
        XCTAssertFalse(model.isVideoLoaded)
        XCTAssertNil(model.frameOutput.copyMediaFrameSnapshot().sourceID)
    }

    /// A stopped deck held at Slow plays backwards: effects that react to its sound (#131) need the
    /// direction, which the deck's tempo leaves out.
    @MainActor
    func testTheReadersSpeedIsBelowZeroWhileTheDeckPlaysBackwards() async throws {
        let model = PlayerViewModel()
        let audio = fixture("core-green-audio.mp4")
        let gate = AudioReadyGate(entered: expectation(description: "audio engine installed"))
        try configureOfflineAudio(model, gate: gate)
        defer {
            FFmpegDecoder.setExecutableForTesting(nil, for: audio)
            model.cleanup()
        }
        await gate.release()
        XCTAssertTrue(model.loadVideo(url: audio, displayTitle: "Reverse"))
        await fulfillment(of: [gate.entered], timeout: 6)
        guard await waitForCurrentLoadCompletion(model) else { return }
        try await waitUntil { model.isVideoLoaded && model.playerService.audioCurrentTime != nil }

        let reader = PlayerBeatClockReader(player: model, media: PlayerBeatClockReader.media(of: model), needsAudio: true)
        XCTAssertNil(reader.playbackSeconds(at: CACurrentMediaTime(), ahead: 0), "stopped")
        XCTAssertEqual(reader.speed(), 1)
        model.setRate(0.8)
        XCTAssertEqual(reader.speed(), -1, accuracy: 0.0001)
        XCTAssertNotNil(reader.playbackSeconds(at: CACurrentMediaTime(), ahead: 0))
        XCTAssertEqual(reader.tempo(), 1, "the BPM Clock's tempo has no nudge in it")
        model.setRate(1)
        XCTAssertEqual(reader.speed(), 1)
        XCTAssertNil(reader.playbackSeconds(at: CACurrentMediaTime(), ahead: 0))
    }

    @MainActor
    func testUnloadDuringAudioBearingLoadReleasesPCMOwner() async throws {
        let model = PlayerViewModel()
        let audio = fixture("core-green-audio.mp4")
        let gate = AudioReadyGate(entered: expectation(description: "audio engine installed before unload"))
        try configureOfflineAudio(model, gate: gate)
        defer {
            Task { await gate.release() }
            FFmpegDecoder.setExecutableForTesting(nil, for: audio)
            model.cleanup()
        }

        XCTAssertTrue(model.loadVideo(url: audio, displayTitle: "Unload"))
        await fulfillment(of: [gate.entered], timeout: 6)
        let oldHandleValue = await gate.audioURL
        let oldHandle = try XCTUnwrap(oldHandleValue)
        let cachedBeforeUnload = await AudioUtils.extractPCM(from: oldHandle)
        XCTAssertNotNil(cachedBeforeUnload)
        weak var oldEngine = model.playerService.currentAudioEngineForTesting
        XCTAssertNotNil(oldEngine)

        XCTAssertTrue(model.unloadVideo())
        await gate.release()
        guard await waitForCurrentLoadCompletion(model) else { return }
        let cachedAfterUnload = await AudioUtils.extractPCM(from: oldHandle)
        XCTAssertNil(cachedAfterUnload)
        XCTAssertNil(oldEngine)
        model.playerDidPrepareSound(oldHandle, hasSound: true, loadID: 1)
        await Task.yield()
        XCTAssertNil(model.earlyAudioURL)
        XCTAssertNil(model.loadedVideoURL)
        XCTAssertFalse(model.isVideoLoaded)
        XCTAssertNil(model.frameOutput.copyMediaFrameSnapshot().sourceID)
    }
}

@MainActor
final class PlaybackClockTests: XCTestCase {
    private func notifications(from clock: PlaybackClock, _ body: () -> Void) -> Int {
        var count = 0
        let subscription = clock.changes.sink { count += 1 }
        body()
        subscription.cancel()
        return count
    }

    func testPlaybackNotifiesWhenTheShownSecondChangesAndEveryFourthTick() {
        let clock = PlaybackClock()
        // 00:00 is shown first, then ticks 2–3 stay quiet and tick 4 moves the playhead.
        XCTAssertEqual(notifications(from: clock) {
            for t in [0.1, 0.2, 0.3, 0.4, 0.5] { clock.advance(to: t) }
        }, 2)
        XCTAssertEqual(clock.seconds, 0.5)
        XCTAssertEqual(notifications(from: clock) { clock.advance(to: 1.0) }, 1, "The shown second changed")
    }

    func testPausedClockStaysQuiet() {
        let clock = PlaybackClock()
        clock.jump(to: 2)
        XCTAssertEqual(notifications(from: clock) {
            for _ in 0..<8 { clock.advance(to: 2) }
        }, 0)
    }

    func testViewsReadTheNewTimeWhenNotified() {
        let clock = PlaybackClock()
        var seen: [Double] = []
        let subscription = clock.changes.sink { seen.append(clock.seconds) }
        clock.jump(to: 4)
        clock.advance(to: 5)
        subscription.cancel()
        XCTAssertEqual(seen, [4, 5])
    }

    func testJumpAlwaysNotifies() {
        let clock = PlaybackClock()
        clock.jump(to: 3)
        XCTAssertEqual(notifications(from: clock) { clock.jump(to: 3.1) }, 1)
        XCTAssertEqual(clock.normalizedPosition(duration: 31), 0.1, accuracy: 1e-9)
        XCTAssertEqual(clock.normalizedPosition(duration: 0), 0)
    }

    func testPlaybackTimeDoesNotRedrawTheDeck() {
        let model = PlayerViewModel()
        var deckNotifications = 0
        let subscription = model.objectWillChange.sink { deckNotifications += 1 }
        for tick in 1...120 { model.playbackClock.advance(to: Double(tick) / 60) }
        subscription.cancel()
        XCTAssertEqual(deckNotifications, 0)
        XCTAssertEqual(model.currentTimeSeconds, 2, accuracy: 1e-9)
    }
}
