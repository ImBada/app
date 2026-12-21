import XCTest
import CoreMedia

/// Plays a looping file through the real decode thread with an offline audio
/// engine pulled in real time, as an output device would, and looks at the
/// audio around each loop.
final class LoopSeamTests: XCTestCase {
    /// Calls the engine's render callback every buffer period on its own thread
    /// and keeps what it returns.
    private final class RealTimePump {
        private let engine: PCMAudioEngine
        private let frames: Int
        private let lock = NSLock()
        private var output: [Float] = []
        private var running = true
        private var thread: Thread?

        init(engine: PCMAudioEngine, frames: Int = 512) {
            self.engine = engine
            self.frames = frames
        }

        func start() {
            let period = Double(frames) / 44_100
            let thread = Thread { [self] in
                var next = CACurrentMediaTime()
                while lock.withLock({ running }) {
                    let buffer = engine.renderOffline(frameCount: frames)
                    lock.withLock { output.append(contentsOf: buffer) }
                    next += period
                    let wait = next - CACurrentMediaTime()
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                }
            }
            thread.qualityOfService = .userInteractive
            self.thread = thread
            thread.start()
        }

        func stop() -> [Float] {
            lock.withLock { running = false }
            Thread.sleep(forTimeInterval: 0.05)
            return lock.withLock { output }
        }
    }

    /// The longest run of silent samples once the tone has started, in seconds.
    private func longestSilence(in samples: [Float]) -> Double {
        guard let first = samples.firstIndex(where: { abs($0) > 0.01 }),
              let last = samples.lastIndex(where: { abs($0) > 0.01 }) else { return .infinity }
        var longest = 0, run = 0
        for sample in samples[first...last] {
            if abs(sample) < 1e-4 { run += 1; longest = max(longest, run) } else { run = 0 }
        }
        return Double(longest) / 44_100
    }

    /// The largest change between neighbouring samples, over the tone's peak.
    private func largestRelativeStep(in samples: [Float]) -> Float {
        let peak = samples.map { abs($0) }.max() ?? 0
        guard peak > 0 else { return 0 }
        return (zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 0) / peak
    }

    @MainActor
    private func measureLoopSeam(masterTempo: Bool, outputLatency: Double) async throws -> (silence: Double, step: Float, loops: Int) {
        let settings = AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: masterTempo, selectedOutputDevice: .systemDefault,
            frameCacheMB: 32, timelinePreviewCacheMB: 500
        )
        let player = FFmpegInProcessPlayer(loadID: 91, settingsSnapshot: settings)
        defer { player.cleanup() }
        var engine: PCMAudioEngine?
        player.makeOfflineAudioEngineForTesting = { samples in
            let offline = PCMAudioEngine()
            offline.prepareOffline(samples: samples)
            offline.setOutputLatencyForTesting(outputLatency)
            engine = offline
            return offline
        }
        player.isLooping = true
        // CI has no ffmpeg on the path; extract with the bundled one.
        let fixture = TestPaths.fixture("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: fixture)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: fixture) }
        try await player.loadVideo(url: fixture)
        let audio = try XCTUnwrap(engine)
        let pump = RealTimePump(engine: audio)
        player.play()
        pump.start()
        defer { _ = pump.stop() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(6))
        while player.completedLoopCountForTesting < 3 && clock.now < deadline {
            player.presentFrameForTesting()
            try await Task.sleep(for: .milliseconds(5))
        }
        // Let the third loop's start play out before stopping.
        try await Task.sleep(for: .milliseconds(200))
        let output = pump.stop()
        return (longestSilence(in: output), largestRelativeStep(in: output), player.completedLoopCountForTesting)
    }

    /// The audio runs from the loop's end into its start without the gap the
    /// decode loop's reset used to leave, at any output latency, and the
    /// video keeps looping with it.
    func testLoopSeamHasNoGapOrClick() async throws {
        for masterTempo in [false, true] {
            for latency in [0.0, 0.02, 0.15] {
                let result = try await measureLoopSeam(masterTempo: masterTempo, outputLatency: latency)
                print(String(format: "[LoopSeam] masterTempo=%@ latency=%.0fms loops=%d longest silence=%.1fms step=%.3f",
                             masterTempo ? "on" : "off", latency * 1000, result.loops, result.silence * 1000, result.step))
                XCTAssertGreaterThanOrEqual(result.loops, 2)
                XCTAssertLessThan(result.silence, 0.001)
                // A 440 Hz tone changes by at most 6.3% of its peak per sample.
                XCTAssertLessThan(result.step, 0.08)
            }
        }
    }

    /// A real player looping the 1 s 8 fps clip with audio (`range` of it),
    /// played by a real-time pump, once the display link runs (it needs a screen).
    @MainActor
    private func playingClip(loadID: Int, range: PlaybackRange? = nil) async throws
        -> (FFmpegInProcessPlayer, PCMAudioEngine, RealTimePump) {
        let settings = AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
            frameCacheMB: 32, timelinePreviewCacheMB: 500
        )
        let player = FFmpegInProcessPlayer(loadID: loadID, settingsSnapshot: settings)
        var engine: PCMAudioEngine?
        player.makeOfflineAudioEngineForTesting = { samples in
            let offline = PCMAudioEngine()
            offline.prepareOffline(samples: samples)
            engine = offline
            return offline
        }
        player.isLooping = true
        let fixture = TestPaths.fixture("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: fixture)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: fixture) }
        try await player.loadVideo(url: fixture)
        let audio = try XCTUnwrap(engine)
        if let range { player.setPlaybackRange(range) }
        let pump = RealTimePump(engine: audio)
        player.play()
        pump.start()
        let clock = ContinuousClock()
        let linkDeadline = clock.now.advanced(by: .seconds(1))
        while !player.hasDisplayLinkForTesting && clock.now < linkDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if !player.hasDisplayLinkForTesting {
            _ = pump.stop()
            player.cleanup()
            throw XCTSkip("No screen for the display link")
        }
        return (player, audio, pump)
    }

    /// Asks for frames `ahead` of now (behind for a negative value), as a view
    /// drawing for when its frame reaches the screen does, while the deck
    /// loops three times: the time asked and the time of the frame given (nil
    /// for none) with the display link's last frame, for the asks `during`
    /// picks by the time shown and the time heard. Not while the pump stalls
    /// (on a busy machine, as CI's): the clock then holds where the last
    /// render ends, behind what was shown, as no real output does.
    @MainActor
    private func asksAcrossTheLoopSeam(
        ahead: Double, emptyingTheCache: Bool = false, range: PlaybackRange? = nil,
        during window: (_ shown: Double, _ heard: Double) -> Bool
    ) async throws -> (asks: [(shown: Double, pts: Double?, linkPTS: Double?)], loops: Int) {
        let (player, audio, pump) = try await playingClip(loadID: 93, range: range)
        defer { player.cleanup() }
        defer { _ = pump.stop() }
        let clock = ContinuousClock()
        var asks: [(shown: Double, pts: Double?, linkPTS: Double?)] = []
        var lastShown: Double?
        let deadline = clock.now.advanced(by: .seconds(6))
        while player.completedLoopCountForTesting < 3 && clock.now < deadline {
            if emptyingTheCache { player.flushFrameCacheForTesting() }
            let asked = CACurrentMediaTime() + ahead
            let shown = audio.videoFrameTime(at: asked)
            let pts = player.queuedFramePTSForTesting(for: asked)
            defer { lastShown = shown }
            // After the first wrap: the clip's first pass starts no seam.
            if player.completedLoopCountForTesting > 0 || audio.currentTime > 0.5, shown != lastShown,
               window(shown, audio.currentTime) {
                asks.append((shown, pts, player.lastTakenPTSForTesting))
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        return (asks, player.completedLoopCountForTesting)
    }

    /// The 8 fps clip's frame due at `shown`.
    private func dueFrame(at shown: Double) -> Double {
        ((shown + FrameQueue.dueTolerance) * 8).rounded(.down) / 8
    }

    /// While the view is in the next pass and the display link still in the
    /// ending one, until the wrap is heard and the decoder restarts the loop
    /// (it takes the pass's last frame about a frame before that), the next
    /// pass's frames come from the cache, each once its time has come. No
    /// frame would show the display link's, older than the one the view
    /// showed: a step back at every seam.
    @MainActor
    func testAViewAheadOfTheDisplayLinkGetsTheNextPassFromTheCache() async throws {
        let result = try await asksAcrossTheLoopSeam(ahead: 0.2) { shown, heard in shown < 0.3 && heard > 0.5 }
        XCTAssertGreaterThanOrEqual(result.loops, 3)
        XCTAssertGreaterThan(result.asks.count, 10)
        // A few asks race a frame's time or the wrap between reading the clock and the queue.
        let wrong = result.asks.filter { ask in ask.pts.map { abs($0 - dueFrame(at: ask.shown)) > 0.002 } ?? true }
        XCTAssertLessThanOrEqual(wrong.count, 3, "\(wrong)")
    }

    /// A loop longer than the cache keeps only the frames near the playback
    /// position: the ending pass's last frame holds until the loop restarts.
    @MainActor
    func testAViewAheadOfTheDisplayLinkHoldsThePassWithoutTheCache() async throws {
        let result = try await asksAcrossTheLoopSeam(ahead: 0.2, emptyingTheCache: true) { shown, heard in
            shown < 0.3 && heard > 0.5
        }
        XCTAssertGreaterThanOrEqual(result.loops, 3)
        XCTAssertGreaterThan(result.asks.count, 10)
        let wrong = result.asks.filter { ask in ask.pts.map { abs($0 - 0.875) > 0.002 } ?? true }
        XCTAssertLessThanOrEqual(wrong.count, 3, "\(wrong)")
    }

    /// A loop of three frames, shorter than a frame or two from the display
    /// link's frame to the view's in the next pass: the view still gets the
    /// next pass's frame due, or inside the display link's frame that one.
    @MainActor
    func testAShortLoopGivesTheNextPassToAViewAhead() async throws {
        let result = try await asksAcrossTheLoopSeam(ahead: 0.1, range: PlaybackRange(start: 0, end: 0.375)) { _, heard in
            heard < 0.375
        }
        XCTAssertGreaterThanOrEqual(result.loops, 3)
        // A 1 ms sleep takes 7–9 ms on CI's VM, and only some loop turns count as asks.
        XCTAssertGreaterThan(result.asks.count, 20)
        let wrong = result.asks.filter { ask in
            (ask.pts ?? ask.linkPTS).map { abs($0 - dueFrame(at: ask.shown)) > 0.002 } ?? true
        }
        // Each pass the view may get to a frame up to a refresh before the display link.
        // Those wrong asks don't shrink with fewer asks: at least the 5 a 50-ask floor allowed.
        XCTAssertLessThanOrEqual(wrong.count, max(5, result.asks.count / 10), "\(wrong.prefix(40))")
    }

    /// A negative fine offset holds the display link back, here across the
    /// seam after the decoder restarted the loop: it leaves the next pass's
    /// first frames queued for the view, which gets there that much later,
    /// also in a loop longer than the cache.
    @MainActor
    func testAViewBehindTheVsyncFindsTheNextPassQueued() async throws {
        let offset = PresentationLatency.fineOffset
        PresentationLatency.fineOffset = -0.1
        defer { PresentationLatency.fineOffset = offset }
        let result = try await asksAcrossTheLoopSeam(ahead: -0.1, emptyingTheCache: true) { shown, heard in
            shown < 0.3 && heard < 0.5
        }
        XCTAssertGreaterThanOrEqual(result.loops, 3)
        // A 1 ms sleep takes 7–9 ms on CI's VM, and only some loop turns count as asks.
        XCTAssertGreaterThan(result.asks.count, 20)
        // Inside the frame the display link took, the view gets nil and shows
        // that frame. Each pass the view gets to its start up to a refresh
        // before the display link does.
        let wrong = result.asks.filter { ask in
            (ask.pts ?? ask.linkPTS).map { abs($0 - dueFrame(at: ask.shown)) > 0.002 } ?? true
        }
        XCTAssertLessThanOrEqual(wrong.count, max(5, result.asks.count / 8), "\(wrong)")
    }

    /// A loop of two frames, shorter than the stale frame tolerance plus the
    /// hold-back: the display link held back across the seam must still not
    /// take the next pass's first frames, which a view nearer its vsync shows
    /// first. The audio clock tells the pass the held-back time is in.
    @MainActor
    func testAViewBehindTheVsyncInAShortLoopFindsTheNextPassQueued() async throws {
        let offset = PresentationLatency.fineOffset
        PresentationLatency.fineOffset = -0.1
        defer { PresentationLatency.fineOffset = offset }
        let result = try await asksAcrossTheLoopSeam(ahead: -0.05, range: PlaybackRange(start: 0, end: 0.25)) { _, _ in
            true
        }
        XCTAssertGreaterThanOrEqual(result.loops, 3)
        // A 1 ms sleep takes 7–9 ms on CI's VM, and only some loop turns count as asks.
        XCTAssertGreaterThan(result.asks.count, 20)
        let wrong = result.asks.filter { ask in
            (ask.pts ?? ask.linkPTS).map { abs($0 - dueFrame(at: ask.shown)) > 0.002 } ?? true
        }
        XCTAssertLessThanOrEqual(wrong.count, max(5, result.asks.count / 10), "\(wrong.prefix(40))")
    }

    /// Looping turned off just after the decoder restarted the loop: the
    /// held-back display link is still in the pass that ended, which the
    /// audio clock tells by when the wrap was heard, not by the loop it no
    /// longer has. It must not drain the new pass a view nearer its vsync
    /// shows first.
    @MainActor
    func testTurningLoopingOffAfterAWrapKeepsTheNewPassQueued() async throws {
        let offset = PresentationLatency.fineOffset
        PresentationLatency.fineOffset = -0.1
        defer { PresentationLatency.fineOffset = offset }
        let (player, audio, pump) = try await playingClip(loadID: 95)
        defer { player.cleanup() }
        defer { _ = pump.stop() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while player.completedLoopCountForTesting < 1, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(player.completedLoopCountForTesting, 1)
        player.isLooping = false
        var asks: [(shown: Double, pts: Double?, linkPTS: Double?)] = []
        var lastShown: Double?
        let turnedOff = clock.now
        while clock.now < turnedOff.advanced(by: .milliseconds(150)) {
            let asked = CACurrentMediaTime() - 0.05
            let shown = audio.videoFrameTime(at: asked)
            let pts = player.queuedFramePTSForTesting(for: asked)
            // Not while the pump stalls (`asksAcrossTheLoopSeam`).
            if shown != lastShown { asks.append((shown, pts, player.lastTakenPTSForTesting)) }
            lastShown = shown
            try await Task.sleep(for: .milliseconds(1))
        }
        // Each ask takes about 1 ms here, ten or more on a busy machine.
        XCTAssertGreaterThan(asks.count, 10)
        let wrong = asks.filter { ask in
            (ask.pts ?? ask.linkPTS).map { abs($0 - dueFrame(at: ask.shown)) > 0.002 } ?? true
        }
        XCTAssertLessThanOrEqual(wrong.count, 3, "\(wrong.prefix(40))")
    }

    /// The queue starts again at the paused position, which views drawing
    /// ahead had passed: they hold the frame shown while paused until its
    /// time, rather than step back to the paused position's frame.
    @MainActor
    func testResumingHoldsTheFrameShownWhilePaused() async throws {
        let (player, audio, pump) = try await playingClip(loadID: 94)
        defer { player.cleanup() }
        defer { _ = pump.stop() }
        let ahead = 0.2
        // A device's output latency, here as long as the view's lead: nothing
        // is heard that long after play, so the view's time starts again from
        // the paused position, a lead behind the frame it showed.
        audio.setOutputLatencyForTesting(ahead)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        // The deck's own view marks what it shows, presented at the pause.
        while audio.currentTime < 0.3 || audio.currentTime > 0.5, clock.now < deadline {
            _ = player.queuedFramePTSForTesting(for: CACurrentMediaTime() + ahead, marksShown: true)
            try await Task.sleep(for: .milliseconds(1))
        }
        _ = player.queuedFramePTSForTesting(for: CACurrentMediaTime() + ahead, marksShown: true)
        player.pause()
        let shownWhilePaused = try XCTUnwrap(player.shownWhilePausedPTSForTesting)
        XCTAssertGreaterThan(shownWhilePaused, audio.currentTime + 0.05)
        player.play()
        var turns = 0
        var asks = 0
        var stepsBack = 0
        var turnsBeforeDue = 0
        var holds = 0
        let resumed = clock.now
        while clock.now < resumed.advanced(by: .milliseconds(300)) {
            turns += 1
            let asked = CACurrentMediaTime() + ahead
            let shown = audio.videoFrameTime(at: asked)
            let beforeDue = shown < shownWhilePaused - 0.002
            if beforeDue { turnsBeforeDue += 1 }
            if let pts = player.queuedFramePTSForTesting(for: asked) {
                asks += 1
                if pts < shownWhilePaused - 0.002 { stepsBack += 1 }
                if beforeDue, abs(pts - shownWhilePaused) <= 0.002 { holds += 1 }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        // A 1 ms sleep takes 7–9 ms on CI's VM. Most turns get a frame; some
        // find the queue still refilling after play.
        XCTAssertGreaterThan(asks, 10)
        XCTAssertGreaterThan(asks, turns / 4)
        // Before its time the held frame answers, from the second turn on: the
        // display link starts in a task after play. The window is 50–200 ms, so
        // a stall on a busy machine may leave few turns in it.
        XCTAssertGreaterThanOrEqual(holds, (turnsBeforeDue - 1) / 2,
                                    "The frame shown while paused did not answer before its time")
        XCTAssertEqual(stepsBack, 0)
    }

    /// A pause within a lead before a short loop's wrap: the waveform holds
    /// in the next pass, while the display link last took a frame near the
    /// ending pass's end. Resuming must not hold that frame, a pass behind,
    /// until the views' time reaches it. Paused well into the next pass,
    /// where that frame is nearer ahead than back across the loop's end.
    @MainActor
    func testResumingInTheNextPassHoldsNoFrameFromTheEndingPass() async throws {
        let (player, audio, pump) = try await playingClip(loadID: 95, range: PlaybackRange(start: 0, end: 0.375))
        defer { player.cleanup() }
        defer { _ = pump.stop() }
        let ahead = 0.1
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        var paused = false
        while clock.now < deadline {
            let now = CACurrentMediaTime()
            let waveform = audio.displayState(at: now, lead: ahead, deckTempo: 1).seconds
            _ = player.queuedFramePTSForTesting(for: now + ahead, marksShown: true)
            if (0.05..<0.09).contains(waveform), audio.videoFrameTime(at: now) > 0.28 {
                player.pause()
                paused = true
                break
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        guard paused else { throw XCTSkip("never paused within the lead before the wrap") }
        let position = audio.currentTime
        // A stalled pump drops the lead (the clock holds at the last render's end).
        guard position < 0.2 else { throw XCTSkip("the pause did not keep the waveform's place in the next pass") }
        guard let held = player.shownWhilePausedPTSForTesting, held > position + 0.1 else {
            throw XCTSkip("the display link had not kept a frame from the ending pass")
        }
        player.play()
        // Only while the held frame is not yet due does holding it show a pass behind.
        var asksBeforeItsTime = 0
        var wrong: [(shown: Double, pts: Double)] = []
        let resumed = clock.now
        while clock.now < resumed.advanced(by: .milliseconds(200)) {
            let asked = CACurrentMediaTime() + ahead
            let shown = audio.videoFrameTime(at: asked)
            let pts = player.queuedFramePTSForTesting(for: asked)
            // Not a sample a render landed in, between reading the clock and picking.
            let due = dueFrame(at: shown)
            if let pts, due < held - 0.002, dueFrame(at: audio.videoFrameTime(at: asked)) == due {
                asksBeforeItsTime += 1
                if pts == held { wrong.append((shown, pts)) }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        guard asksBeforeItsTime > 20 else { throw XCTSkip("too few frames asked before the held frame's time to tell") }
        XCTAssertEqual(wrong.count, 0, "\(wrong.prefix(20))")
    }

    /// Frames are picked for the vsync they are shown at, a refresh or so
    /// ahead of the audio rendered so far; the deck still stops at a
    /// non-looping out point only once the audio has reached it.
    @MainActor
    func testANonLoopingOutPointStopsWhenTheAudioReachesIt() async throws {
        let settings = AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
            frameCacheMB: 32, timelinePreviewCacheMB: 500
        )
        let player = FFmpegInProcessPlayer(loadID: 92, settingsSnapshot: settings)
        defer { player.cleanup() }
        var engine: PCMAudioEngine?
        player.makeOfflineAudioEngineForTesting = { samples in
            let offline = PCMAudioEngine()
            offline.prepareOffline(samples: samples)
            engine = offline
            return offline
        }
        player.isLooping = false
        let fixture = TestPaths.fixture("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: fixture)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: fixture) }
        try await player.loadVideo(url: fixture)
        let audio = try XCTUnwrap(engine)
        player.setPlaybackRange(PlaybackRange(start: 0, end: 0.5))
        let end = CMTimeGetSeconds(player.duration) * 0.5

        let pump = RealTimePump(engine: audio)
        player.play()
        pump.start()
        defer { _ = pump.stop() }
        var heard = 0.0
        var heardAt = CACurrentMediaTime()
        var unheard = 0.0
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(4))
        while clock.now < deadline {
            if case .stopped = player.state {
                // The audio moved on at most this much between the last
                // reading and the stop: a slow runner's sleeps can be long.
                unheard = CACurrentMediaTime() - heardAt
                break
            }
            heard = audio.currentTime
            heardAt = CACurrentMediaTime()
            // Well ahead of the audio, as a frame for the coming vsync is.
            player.presentFrameForTesting(at: CACurrentMediaTime() + 0.05)
            try await Task.sleep(for: .milliseconds(2))
        }
        guard case .stopped = player.state else { return XCTFail("Expected a stop at the out point") }
        XCTAssertGreaterThan(heard + unheard, end - 512 / 44_100 - 0.003,
                             "stopped before the audio reached the out point")
    }
}
