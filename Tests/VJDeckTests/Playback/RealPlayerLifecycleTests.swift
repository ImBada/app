import CoreMedia
import CoreVideo
import XCTest

final class RealPlayerLifecycleTests: XCTestCase {
    private final class Delegate: VideoPlayerServiceDelegate {
        private let lock = NSLock()
        private var loadedIDs: [Int] = []
        private var outputIDs: [Int] = []
        private var extractedAudioURLs: [URL] = []
        private var mainThreadTime: Double?

        var loads: [Int] { lock.withLock { loadedIDs } }
        var outputs: [Int] { lock.withLock { outputIDs } }
        var audioURLs: [URL] { lock.withLock { extractedAudioURLs } }
        /// The last time a frame a test presented on the main thread reported;
        /// the display link reports from its own thread.
        var timeReportedOnMain: Double? { lock.withLock { mainThreadTime } }

        func playerDidLoadVideo(_ item: VideoItem, firstFrame: CVPixelBuffer?, savedRange: PlaybackRange?, loadID: Int) {
            lock.withLock { loadedIDs.append(loadID) }
        }
        func playerDidUpdateTime(_ time: CMTime, loadID: Int) {
            guard Thread.isMainThread else { return }
            lock.withLock { mainThreadTime = CMTimeGetSeconds(time) }
        }
        func playerDidChangeState(_ state: PlaybackState, loadID: Int) {}
        #if DEBUG
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, source: VideoFrameSource, loadID: Int) {
            lock.withLock { outputIDs.append(loadID) }
        }
        #else
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, loadID: Int) {
            lock.withLock { outputIDs.append(loadID) }
        }
        #endif
        func playerDidPrepareSound(_ audioURL: URL?, hasSound: Bool, loadID: Int) {
            guard let audioURL else { return }
            lock.withLock { extractedAudioURLs.append(audioURL) }
        }
        func playerWillStartSound(loadID: Int) {}
    }

    private let settings = AppSettingsSnapshot(
        normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
        frameCacheMB: 32, timelinePreviewCacheMB: 500
    )

    private func fixture(_ name: String) -> URL {
        TestPaths.fixture(name)
    }

    @MainActor
    private func waitForPlayback(
        _ player: FFmpegInProcessPlayer,
        until complete: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        while !complete() && clock.now < deadline {
            player.presentFrameForTesting()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(complete(), "Playback event did not complete within four seconds")
    }

    func testSilentVideoLoadsSeeksPlaysPausesAndStopsThroughRealService() async throws {
        let service = VideoPlayerService()
        let delegate = Delegate()
        service.delegate = delegate
        defer { service.cleanup() }

        try await service.loadVideo(
            url: fixture("core-red-silent.mp4"), kind: .video, loadID: 11,
            settingsSnapshot: settings, outputDevice: .systemDefault
        )
        guard case .paused = service.state else { return XCTFail("Expected paused after load") }
        XCTAssertGreaterThan(CMTimeGetSeconds(service.duration), 0.5)
        XCTAssertEqual(delegate.loads, [11])
        XCTAssertTrue(delegate.audioURLs.isEmpty)
        XCTAssertTrue(service.seek(toNormalized: 0.5))
        service.play()
        guard case .playing = service.state else { return XCTFail("Expected playing") }
        service.pause()
        guard case .paused = service.state else { return XCTFail("Expected paused") }
        service.stop()
        guard case .stopped = service.state else { return XCTFail("Expected stopped") }
    }

    func testReplacementAndFailureRecoveryKeepLoadIDsDistinct() async throws {
        let service = VideoPlayerService()
        let delegate = Delegate()
        service.delegate = delegate
        defer { service.cleanup() }

        try await service.loadVideo(
            url: fixture("core-red-silent.mp4"), kind: .video, loadID: 21,
            settingsSnapshot: settings, outputDevice: .systemDefault
        )
        try await service.loadVideo(
            url: fixture("core-blue-silent.mp4"), kind: .video, loadID: 22,
            settingsSnapshot: settings, outputDevice: .systemDefault
        )
        XCTAssertEqual(delegate.loads, [21, 22])
        XCTAssertTrue(service.seek(toNormalized: 0.75))
        do {
            try await service.loadVideo(
                url: fixture("missing.mp4"), kind: .video, loadID: 23,
                settingsSnapshot: settings, outputDevice: .systemDefault
            )
            XCTFail("Expected bad media to fail")
        } catch { }
        try await service.loadVideo(
            url: fixture("core-red-silent.mp4"), kind: .video, loadID: 24,
            settingsSnapshot: settings, outputDevice: .systemDefault
        )
        XCTAssertEqual(delegate.loads, [21, 22, 24])
        XCTAssertTrue(service.seek(toNormalized: 0.25))
    }

    @MainActor
    func testSilentVideoStopsAtEOFWhenLoopingIsDisabled() async throws {
        let player = FFmpegInProcessPlayer(loadID: 31, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = false
        try await player.loadVideo(url: fixture("core-red-silent.mp4"))
        player.play()
        try await waitForPlayback(player) {
            if case .stopped = player.state { return true }
            return false
        }
        guard case .stopped = player.state else { return XCTFail("Expected stopped at EOF") }
        XCTAssertEqual(CMTimeGetSeconds(player.currentTime), 0, accuracy: 0.001)
    }

    @MainActor
    func testTurningLoopingOnAfterDecodingEndedResumesPlayback() async throws {
        let player = FFmpegInProcessPlayer(loadID: 39, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = false
        try await player.loadVideo(url: fixture("core-red-silent.mp4"))
        player.play()
        // Main stays busy (as while the Web Browser starts Chromium) while the
        // display link plays to the end, so the queued out-point stop never runs.
        let deadline = Date().addingTimeInterval(4)
        while player.isDecodeThreadActiveForTesting && Date() < deadline {
            player.presentFrameForTesting()
            usleep(5_000)
        }
        XCTAssertFalse(player.isDecodeThreadActiveForTesting, "Expected the decoder to end without looping")
        let starts = player.workerThreadStartCountForTesting

        player.isLooping = true

        guard case .playing = player.state else { return XCTFail("Expected playing after looping turned on") }
        XCTAssertTrue(player.isDecodeThreadActiveForTesting)
        XCTAssertGreaterThan(player.workerThreadStartCountForTesting, starts)
        try await waitForPlayback(player) { player.completedLoopCountForTesting >= 1 }
        XCTAssertGreaterThanOrEqual(player.completedLoopCountForTesting, 1)
    }

    /// Plays with the main thread busy (as while the Web Browser starts Chromium)
    /// until the decoder ends at the out point, so the display link's stop stays queued.
    @MainActor
    private func playToTheEndWhileMainIsBusy(_ player: FFmpegInProcessPlayer) {
        let deadline = Date().addingTimeInterval(4)
        while player.isDecodeThreadActiveForTesting && Date() < deadline {
            player.presentFrameForTesting()
            usleep(5_000)
        }
        player.presentFrameForTesting()
    }

    @MainActor
    func testPauseHandledBeforeAQueuedOutPointStopHoldsItsPosition() async throws {
        let player = FFmpegInProcessPlayer(loadID: 41, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = false
        try await player.loadVideo(url: fixture("core-red-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        player.setPlaybackRange(PlaybackRange(start: 0, end: 1.0 / 3))
        player.play()
        playToTheEndWhileMainIsBusy(player)
        XCTAssertFalse(player.isDecodeThreadActiveForTesting, "Expected the decoder to end at the out point")

        player.pause()
        let pausedAt = player.playbackTimeForTesting()
        try await Task.sleep(for: .milliseconds(100))

        guard case .paused = player.state else { return XCTFail("A queued stop must not undo the pause") }
        XCTAssertEqual(player.playbackTimeForTesting(), pausedAt, accuracy: 0.001, "The pause holds its position")
        // Paused around the out point, not sent back to the in point. The clock can run a little past
        // the out point before the decoder ends on a slow machine, so only the lower side is bounded.
        XCTAssertGreaterThanOrEqual(pausedAt, duration / 3 - 0.05)
    }

    @MainActor
    func testOutPointClearedBeforeAQueuedStopKeepsDecoding() async throws {
        let player = FFmpegInProcessPlayer(loadID: 42, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = false
        try await player.loadVideo(url: fixture("core-red-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        player.setPlaybackRange(PlaybackRange(start: 0, end: 1.0 / 3))
        player.play()
        playToTheEndWhileMainIsBusy(player)
        XCTAssertFalse(player.isDecodeThreadActiveForTesting, "Expected the decoder to end at the out point")

        player.setPlaybackRange(nil)
        try await Task.sleep(for: .milliseconds(100))

        guard case .playing = player.state else { return XCTFail("Expected playing past the cleared out point") }
        XCTAssertTrue(player.isDecodeThreadActiveForTesting)
        XCTAssertGreaterThanOrEqual(player.playbackTimeForTesting(), duration / 3 - 0.05)
    }

    @MainActor
    func testTurningLoopingOnBeforeTheEndKeepsTheRestOfTheClip() async throws {
        let player = FFmpegInProcessPlayer(loadID: 40, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = false
        try await player.loadVideo(url: fixture("core-red-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        player.play()
        // The decoder reaches the file's end well before playback does.
        try await waitForPlayback(player) { player.playbackTimeForTesting() >= duration / 2 }
        let starts = player.workerThreadStartCountForTesting

        player.isLooping = true

        XCTAssertEqual(player.workerThreadStartCountForTesting, starts, "Looping must not restart a clip still playing")
        XCTAssertGreaterThanOrEqual(player.playbackTimeForTesting(), duration / 2)
        try await waitForPlayback(player) { player.completedLoopCountForTesting >= 1 }
        guard case .playing = player.state else { return XCTFail("Expected playing after the loop") }
        XCTAssertGreaterThanOrEqual(player.completedLoopCountForTesting, 1)
    }

    @MainActor
    func testSilentVideoLoopsThroughRealDecodeThread() async throws {
        let player = FFmpegInProcessPlayer(loadID: 32, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = true
        try await player.loadVideo(url: fixture("core-blue-silent.mp4"))
        player.play()
        try await waitForPlayback(player) { player.completedLoopCountForTesting >= 1 }
        guard case .playing = player.state else { return XCTFail("Expected playing after loop") }
        XCTAssertGreaterThanOrEqual(player.completedLoopCountForTesting, 1)
    }

    /// Without audio a frame is picked by the clock at the vsync it is shown
    /// at, not when the display link calls, about a refresh earlier.
    @MainActor
    func testSilentVideoPicksFramesForTheVsyncTheyAreShownAt() async throws {
        let player = FFmpegInProcessPlayer(loadID: 36, settingsSnapshot: settings)
        let delegate = Delegate()
        player.delegate = delegate
        defer { player.cleanup() }
        try await player.loadVideo(url: fixture("core-long-silent.mp4"))
        player.play()
        for _ in 0..<20 {
            // The clock was read between `before` and `after`.
            let before = CACurrentMediaTime()
            let position = player.playbackTimeForTesting()
            let after = CACurrentMediaTime()
            let target = after + 1.0 / 60
            player.presentFrameForTesting(at: target)
            let reported = try XCTUnwrap(delegate.timeReportedOnMain)
            // The reported time is on a 1/600 s grid, here rounded down.
            let grid = 1.0 / 600
            XCTAssertGreaterThanOrEqual(reported, position + (target - after) - grid)
            XCTAssertLessThanOrEqual(reported, position + (target - before) + grid / 2)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A vsync just past a silent loop's out point comes before the decoder
    /// sees the clock there and restarts the loop. It shows the next pass.
    @MainActor
    func testSilentLoopShowsTheNextPassAtAVsyncPastTheOutPoint() async throws {
        let player = FFmpegInProcessPlayer(loadID: 37, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = true
        try await player.loadVideo(url: fixture("core-blue-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        player.play()
        var latest = 0.0
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        while player.completedLoopCountForTesting < 3 && clock.now < deadline {
            player.presentFrameForTesting(at: CACurrentMediaTime() + 1.0 / 60)
            latest = max(latest, CMTimeGetSeconds(player.currentTime))
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(player.completedLoopCountForTesting, 3)
        // On the reported time's 1/600 s grid, a time just before the end rounds to it.
        XCTAssertLessThanOrEqual(latest, duration)
    }

    @MainActor
    func testOutputsTakeASilentLoopsNextPassFromTheCache() async throws {
        let player = FFmpegInProcessPlayer(loadID: 38, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = true
        try await player.loadVideo(url: fixture("core-blue-silent.mp4"))
        player.play()
        let clock = ContinuousClock()
        // Outputs take frames only while the display link runs, which needs a screen.
        let linkDeadline = clock.now.advanced(by: .seconds(1))
        while !player.hasDisplayLinkForTesting && clock.now < linkDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try XCTSkipUnless(player.hasDisplayLinkForTesting, "No screen for the display link")
        var shown = 0
        var missing = 0
        let deadline = clock.now.advanced(by: .seconds(6))
        // A slow sleep can miss a seam's window: run on until one is seen.
        while (player.completedLoopCountForTesting < 3 || shown == 0) && clock.now < deadline {
            let target = CACurrentMediaTime() + 1.0 / 60
            // Both sides: the decoder did not restart the pass in between.
            if player.showsNextPassForTesting(at: target) {
                let frame = player.queuedFrame(for: target)
                if player.showsNextPassForTesting(at: target) {
                    if frame == nil { missing += 1 } else { shown += 1 }
                }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThanOrEqual(player.completedLoopCountForTesting, 3)
        XCTAssertGreaterThan(shown, 0)
        XCTAssertEqual(missing, 0)
    }

    /// A negative fine offset holds the display link back, and a view behind
    /// its vsync asks for a time before the clock's last jump. After a silent
    /// loop's restart that time is in the pass it ended, never before the in
    /// point; after a seek it is the time sought, never one before it: frames
    /// cached from before either would show.
    @MainActor
    func testATimeBeforeASilentClipsClockJumpIsNotCarriedBackFromIt() async throws {
        let player = FFmpegInProcessPlayer(loadID: 43, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = true
        try await player.loadVideo(url: fixture("core-blue-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        let inPoint = duration * 0.5
        player.setPlaybackRange(PlaybackRange(start: 0.5, end: 1))
        player.play()
        var beforeInPoint: [Double] = []
        var inPassBefore = 0
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        while player.completedLoopCountForTesting < 3 && clock.now < deadline {
            player.presentFrameForTesting(at: CACurrentMediaTime() + 1.0 / 60)
            let behind = player.frameTimeAndPassForTesting(at: CACurrentMediaTime() - 0.1)
            if behind.seconds < inPoint - 0.002 { beforeInPoint.append(behind.seconds) }
            if behind.pass < 0 {
                inPassBefore += 1
                XCTAssertGreaterThan(behind.seconds, inPoint)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertGreaterThanOrEqual(player.completedLoopCountForTesting, 3)
        XCTAssertEqual(beforeInPoint, [])
        XCTAssertGreaterThan(inPassBefore, 0)

        let sought = duration * 0.6
        XCTAssertTrue(player.seek(toNormalized: 0.6))
        let behind = player.frameTimeAndPassForTesting(at: CACurrentMediaTime() - 0.05)
        XCTAssertEqual(behind.seconds, sought, accuracy: 0.001)
        XCTAssertEqual(behind.pass, 0)
    }

    /// A silent loop shorter than a view's distance behind its vsync (a
    /// beat roll at double speed, a negative fine offset): times before the
    /// pass that ended are in earlier passes of the loop, never before its in
    /// point. A seek just before the out point is a jump too: a time before
    /// it is the time sought, not one carried back from it.
    @MainActor
    func testTimesBehindAShortSilentLoopStayInTheLoop() async throws {
        let player = FFmpegInProcessPlayer(loadID: 44, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = true
        try await player.loadVideo(url: fixture("core-blue-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        let inPoint = duration * 0.5
        let outPoint = duration * 0.75
        player.setPlaybackRange(PlaybackRange(start: 0.5, end: 0.75))
        player.play()
        player.setRate(2)
        var outside: [Double] = []
        var inPassBefore = 0
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        while player.completedLoopCountForTesting < 8 && clock.now < deadline {
            player.presentFrameForTesting(at: CACurrentMediaTime() + 1.0 / 60)
            let behind = player.frameTimeAndPassForTesting(at: CACurrentMediaTime() - 0.1)
            if behind.pass < 0 {
                inPassBefore += 1
                if behind.seconds < inPoint - 0.002 || behind.seconds > outPoint + 0.002 { outside.append(behind.seconds) }
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertGreaterThanOrEqual(player.completedLoopCountForTesting, 8)
        XCTAssertGreaterThan(inPassBefore, 20)
        XCTAssertEqual(outside, [])

        let sought = duration * 0.72
        let loops = player.completedLoopCountForTesting
        let seekAt = CACurrentMediaTime()
        XCTAssertTrue(player.seek(toNormalized: 0.72))
        let restartDeadline = clock.now.advanced(by: .milliseconds(80))
        while player.completedLoopCountForTesting == loops && clock.now < restartDeadline {
            player.presentFrameForTesting(at: CACurrentMediaTime() + 1.0 / 60)
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThan(player.completedLoopCountForTesting, loops)
        let beforeSeek = player.frameTimeAndPassForTesting(at: seekAt - 0.02)
        XCTAssertEqual(beforeSeek.seconds, sought, accuracy: 0.002)
    }

    /// The out point dragged in just after a silent loop restarted: a time
    /// before the restart is still the end of the pass that ended, not that
    /// time wrapped into the shorter loop the edit made.
    @MainActor
    func testAnOutPointMovedAfterASilentRestartKeepsTheEndedPassWhole() async throws {
        let player = FFmpegInProcessPlayer(loadID: 45, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = true
        try await player.loadVideo(url: fixture("core-blue-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        player.play()
        // 40 ms before the first pass ends: before its restart however late
        // that comes, and in that pass whenever it is asked for.
        let asked = CACurrentMediaTime() + (duration - player.playbackTimeForTesting()) - 0.04
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while player.completedLoopCountForTesting < 1 && clock.now < deadline {
            player.presentFrameForTesting(at: CACurrentMediaTime() + 1.0 / 60)
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThanOrEqual(player.completedLoopCountForTesting, 1)
        player.setPlaybackRange(PlaybackRange(start: 0, end: 0.5))
        let behind = player.frameTimeAndPassForTesting(at: asked)
        XCTAssertEqual(behind.pass, -1)
        XCTAssertEqual(behind.seconds, duration - 0.04, accuracy: 0.01)
    }

    @MainActor
    func testTornDownPlayerIgnoresScrubPauseAndReverseRestarts() async throws {
        let player = FFmpegInProcessPlayer(loadID: 41, settingsSnapshot: settings)
        try await player.loadVideo(url: fixture("core-red-silent.mp4"))
        player.cleanup()
        let startsAfterCleanup = player.workerThreadStartCountForTesting

        // These all used to restart worker threads on freed libav contexts.
        player.scratchSeek(toSeconds: 0.25)
        player.setRate(-1.0)
        player.pause()
        player.stop()
        player.play()
        player.setTimelinePreviewCacheBudget(1000)

        XCTAssertEqual(player.workerThreadStartCountForTesting, startsAfterCleanup)
        if case .playing = player.state { XCTFail("Torn-down player must not resume playback") }
    }

    @MainActor
    func testReloadAfterCleanupStillStartsWorkers() async throws {
        let player = FFmpegInProcessPlayer(loadID: 42, settingsSnapshot: settings)
        defer { player.cleanup() }
        try await player.loadVideo(url: fixture("core-red-silent.mp4"))
        player.cleanup()
        try await player.loadVideo(url: fixture("core-blue-silent.mp4"))
        let startsAfterReload = player.workerThreadStartCountForTesting

        player.scratchSeek(toSeconds: 0.25)
        player.play()

        XCTAssertGreaterThan(player.workerThreadStartCountForTesting, startsAfterReload)
    }

    @MainActor
    func testScrubbingDuringConcurrentCleanupDoesNotRestartWorkers() async throws {
        for iteration in 0..<20 {
            let player = FFmpegInProcessPlayer(loadID: 50 + iteration, settingsSnapshot: settings)
            try await player.loadVideo(url: fixture("core-red-silent.mp4"))

            let cleanupDone = expectation(description: "cleanup \(iteration)")
            DispatchQueue.global(qos: .userInitiated).async {
                player.cleanup()
                cleanupDone.fulfill()
            }
            // Main thread keeps scrubbing while the player tears down on a
            // background thread, mirroring a track load during a scratch.
            for step in 0..<200 {
                player.scratchSeek(toSeconds: Double(step % 10) * 0.05)
                if step % 25 == 0 { player.pause() }
            }
            await fulfillment(of: [cleanupDone], timeout: 5)

            let startsAfterCleanup = player.workerThreadStartCountForTesting
            player.scratchSeek(toSeconds: 0.1)
            XCTAssertEqual(player.workerThreadStartCountForTesting, startsAfterCleanup)
        }
    }

    /// The waveform's and the BPM Clock's display links read the audio engine
    /// each frame while a load installs it and a cleanup releases it. The
    /// Thread Sanitizer reports the race if the reference loses its lock.
    func testAudioEngineCanBeReadWhileItIsInstalledAndReleased() async throws {
        let player = FFmpegInProcessPlayer(loadID: 80, settingsSnapshot: settings)
        player.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
        let audioFixture = fixture("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: audioFixture)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: audioFixture) }

        let lock = NSLock()
        var stopped = false
        var sawEngine = false
        let readersDone = DispatchGroup()
        for _ in 0..<2 {
            DispatchQueue.global(qos: .userInteractive).async(group: readersDone) {
                while !lock.withLock({ stopped }) {
                    guard let audio = player.pcmAudio else { continue }
                    let now = CACurrentMediaTime()
                    _ = audio.displayState(at: now, deckTempo: 1)
                    _ = audio.playingVideoFrameTime(at: now)
                    lock.withLock { sawEngine = true }
                }
            }
        }
        defer {
            lock.withLock { stopped = true }
            readersDone.wait()
        }

        for _ in 0..<5 {
            try await player.loadVideo(url: audioFixture)
            XCTAssertNotNil(player.pcmAudio)
            player.cleanup()
            XCTAssertNil(player.pcmAudio)
        }
        XCTAssertTrue(lock.withLock { sawEngine }, "The readers never reached an engine")
    }

    @MainActor
    func testSilentVideoStartsAndLoopsWithinPlaybackRange() async throws {
        let player = FFmpegInProcessPlayer(loadID: 33, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = true
        try await player.loadVideo(url: fixture("core-blue-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        player.setPlaybackRange(PlaybackRange(start: 1.0 / 3, end: 2.0 / 3))
        let start = duration / 3
        let end = duration * 2 / 3

        player.play()
        XCTAssertEqual(player.playbackTimeForTesting(), start, accuracy: 0.05)
        var earliest = Double.infinity
        var latest = -Double.infinity
        try await waitForPlayback(player) {
            let time = player.playbackTimeForTesting()
            earliest = min(earliest, time)
            latest = max(latest, time)
            return player.completedLoopCountForTesting >= 2
        }
        guard case .playing = player.state else { return XCTFail("Expected playing after range loop") }
        XCTAssertGreaterThanOrEqual(earliest, start - 0.01)
        XCTAssertLessThan(latest, end + 0.1)
    }

    @MainActor
    func testSilentVideoStopsAtPlaybackRangeEndAndReturnsToInPoint() async throws {
        let player = FFmpegInProcessPlayer(loadID: 34, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = false
        try await player.loadVideo(url: fixture("core-red-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        player.setPlaybackRange(PlaybackRange(start: 1.0 / 3, end: 2.0 / 3))

        XCTAssertTrue(player.seek(toNormalized: 0.9))
        XCTAssertEqual(player.playbackTimeForTesting(), duration * 2 / 3, accuracy: 0.001)
        player.play()
        XCTAssertEqual(player.playbackTimeForTesting(), duration / 3, accuracy: 0.05)
        try await waitForPlayback(player) {
            if case .stopped = player.state { return true }
            return false
        }
        guard case .stopped = player.state else { return XCTFail("Expected stopped at the out point") }
        XCTAssertEqual(CMTimeGetSeconds(player.currentTime), duration / 3, accuracy: 0.001)
    }

    @MainActor
    func testOutPointMovedBehindThePlayheadLoopsInsteadOfStalling() async throws {
        let player = FFmpegInProcessPlayer(loadID: 35, settingsSnapshot: settings)
        defer { player.cleanup() }
        player.isLooping = true
        try await player.loadVideo(url: fixture("core-long-silent.mp4"))
        let duration = CMTimeGetSeconds(player.duration)
        player.play()
        try await waitForPlayback(player) { player.playbackTimeForTesting() >= 1 }

        // The decoder has already queued frames past the new out point.
        player.setPlaybackRange(PlaybackRange(start: 0, end: 0.125))
        try await waitForPlayback(player) { player.completedLoopCountForTesting >= 1 }
        guard case .playing = player.state else { return XCTFail("Expected playing after the loop") }
        XCTAssertLessThan(player.playbackTimeForTesting(), duration * 0.125)
    }
}
