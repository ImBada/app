import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import XCTest

/// A video can be played as soon as it is open; its sound, extracted
/// meanwhile, joins wherever the video is by then.
@MainActor
final class VideoFirstLoadTests: XCTestCase {
    /// Holds a load once the sound is ready, before it joins the video.
    private actor SoundGate {
        private(set) var isHeld = false
        private var isOpen = false
        private var continuation: CheckedContinuation<Void, Never>?

        func hold() async {
            isHeld = true
            if isOpen { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            isOpen = true
            continuation?.resume()
            continuation = nil
        }
    }

    private final class Delegate: VideoPlayerServiceDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _firstFrame: CVPixelBuffer?
        private var _willStartSound = 0
        var firstFrame: CVPixelBuffer? { lock.withLock { _firstFrame } }
        var willStartSound: Int { lock.withLock { _willStartSound } }

        func playerDidLoadVideo(_ item: VideoItem, firstFrame: CVPixelBuffer?, savedRange: PlaybackRange?, loadID: Int) {
            lock.withLock { _firstFrame = firstFrame }
        }
        func playerDidUpdateTime(_ time: CMTime, loadID: Int) {}
        func playerDidChangeState(_ state: PlaybackState, loadID: Int) {}
        #if DEBUG
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, source: VideoFrameSource, loadID: Int) {}
        #else
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, loadID: Int) {}
        #endif
        func playerDidPrepareSound(_ audioURL: URL?, hasSound: Bool, loadID: Int) {}
        @MainActor var onWillStartSound: (() -> Void)?
        func playerWillStartSound(loadID: Int) {
            lock.withLock { _willStartSound += 1 }
            onWillStartSound?()
        }
    }

    /// Calls the engine's render callback every buffer period on its own thread.
    private final class Pump: @unchecked Sendable {
        private let lock = NSLock()
        private var isRunning = true
        private var output: [Float] = []

        init(_ engine: PCMAudioEngine, frames: Int = 512) {
            let thread = Thread { [self] in
                var next = CACurrentMediaTime()
                while lock.withLock({ isRunning }) {
                    let buffer = engine.renderOffline(frameCount: frames)
                    lock.withLock { output += buffer }
                    next += Double(frames) / 44_100
                    let wait = next - CACurrentMediaTime()
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                }
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        func stop() { lock.withLock { isRunning = false } }
        /// The loudest sample since the last call.
        func peak() -> Float {
            lock.withLock {
                defer { output = [] }
                return output.map(abs).max() ?? 0
            }
        }
    }

    private let sound = TestPaths.fixture("core-green-audio.mp4")  // 1 s, 8 fps
    private var pumps: [Pump] = []
    private var player: FFmpegInProcessPlayer!
    private var delegate: Delegate!
    private var gate: SoundGate!
    private var load: Task<Void, Error>?

    override func setUp() async throws {
        try await super.setUp()
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: sound)
    }

    override func tearDown() async throws {
        await gate?.open()
        load?.cancel()
        _ = await load?.result
        pumps.forEach { $0.stop() }
        pumps = []
        player?.cleanup()
        player = nil
        delegate = nil
        FFmpegDecoder.setExecutableForTesting(nil, for: sound)
        try await super.tearDown()
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 5
        while CACurrentMediaTime() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("\(what) did not happen within five seconds")
        throw CancellationError()
    }

    /// The video is ready, and its sound held before it joins.
    private func loadVideoAheadOfItsSound(outputLatency: Double = 0) async throws {
        let settings = AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
            frameCacheMB: 32, timelinePreviewCacheMB: 500
        )
        let player = FFmpegInProcessPlayer(loadID: 1, settingsSnapshot: settings)
        let gate = SoundGate()
        let delegate = Delegate()
        (self.player, self.gate, self.delegate) = (player, gate, delegate)
        player.delegate = delegate
        player.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            engine.setOutputLatencyForTesting(outputLatency)
            return engine
        }
        player.audioReadyGateForTesting = { _ in await gate.hold() }
        let url = sound
        load = Task.detached { try await player.loadVideo(url: url) }
        try await waitUntil("the sound held") { await gate.isHeld }
        XCTAssertEqual(player.state, .paused)
        XCTAssertNil(player.pcmAudio)
    }

    /// Lets the sound join, and plays its output.
    private func letTheSoundIn() async throws {
        let engine = try XCTUnwrap(player.waitingAudioForTesting)
        pumps.append(Pump(engine))
        await gate.open()
    }

    private func waitForTheSound() async throws -> PCMAudioEngine {
        try await waitUntil("the sound joined") { self.player.pcmAudio != nil }
        return try XCTUnwrap(player.pcmAudio)
    }

    // MARK: - Playing

    /// Neither a wait for the output's latency nor a jump, in the loop too.
    func testTheSoundJoinsAPlayingVideoWithoutMovingThePicture() async throws {
        let cases: [(Double, PlaybackRange)] = [(0, .full), (0.15, .full), (0.15, PlaybackRange(start: 0.25, end: 0.45)!)]
        for (latency, range) in cases {
            try await loadVideoAheadOfItsSound(outputLatency: latency)
            let player = try XCTUnwrap(player)
            player.isLooping = true
            player.setPlaybackRange(range)
            let length = range.end - range.start
            player.play()
            try await Task.sleep(for: .milliseconds(130))
            try await letTheSoundIn()

            // Against a clock that runs on from each reading: how far it moved off it.
            var last: (time: CFTimeInterval, position: Double)?
            var largestStep = 0.0
            var samples = 0
            let end = CACurrentMediaTime() + 0.9
            while CACurrentMediaTime() < end {
                let before = CACurrentMediaTime()
                let position = player.frameTimeAndPassForTesting(at: before).seconds
                player.presentFrameForTesting()
                if let last {
                    var step = (position - last.position) - (before - last.time)
                    step -= (step / length).rounded() * length
                    // Not over a stall of this test's own thread or the pump's.
                    if before - last.time < 0.02 { largestStep = max(largestStep, abs(step)) }
                }
                last = (before, position)
                samples += 1
                try await Task.sleep(for: .milliseconds(1))
            }
            print(String(format: "[VideoFirst] latency %.0f ms, loop %.2f s: largest step %.1f ms in %d reads",
                         latency * 1000, length, largestStep * 1000, samples))
            let audio = try await waitForTheSound()
            XCTAssertTrue(audio.isPlaying)
            XCTAssertTrue(audio.hasLoop)
            // A loop without sound restarts a few milliseconds late; a wait for the latency would be 150.
            XCTAssertLessThan(largestStep, 0.06, "latency \(latency), loop \(length)")
            XCTAssertGreaterThan(player.completedLoopCountForTesting, 0, "the video still loops")
            _ = try await load?.value
            player.cleanup()
        }
    }

    func testAPausedVideoKeepsItsPlaceWhenTheSoundJoins() async throws {
        try await loadVideoAheadOfItsSound()
        player.play()
        try await Task.sleep(for: .milliseconds(120))
        player.pause()
        let paused = player.playbackTimeForTesting()
        XCTAssertGreaterThan(paused, 0.05)
        try await letTheSoundIn()
        let audio = try await waitForTheSound()
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(player.playbackTimeForTesting(), paused, accuracy: 1e-6)
        let resumed = CACurrentMediaTime()
        player.play()
        XCTAssertTrue(audio.isPlaying)
        let moved = player.playbackTimeForTesting() - paused
        XCTAssertGreaterThan(moved, -0.001)
        XCTAssertLessThan(moved, CACurrentMediaTime() - resumed + 0.02)
    }

    func testASeekBeforeTheSoundJoinsIsKept() async throws {
        try await loadVideoAheadOfItsSound()
        XCTAssertTrue(player.seek(toNormalized: 0.6))
        try await letTheSoundIn()
        let audio = try await waitForTheSound()
        XCTAssertEqual(audio.currentTime, player.duration.seconds * 0.6, accuracy: 1e-3)
    }

    /// What was set while there was no sound to set it on.
    func testTheSoundTakesTheDecksSettings() async throws {
        try await loadVideoAheadOfItsSound()
        player.isLooping = false
        player.setVolume(0)
        player.setRate(0.5)
        player.play()
        try await letTheSoundIn()
        let audio = try await waitForTheSound()
        XCTAssertEqual(audio.signedRate, 0.5)
        XCTAssertFalse(audio.hasLoop)
        XCTAssertEqual(delegate.willStartSound, 1)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(pumps[0].peak(), 0)
        player.setVolume(1)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertGreaterThan(pumps[0].peak(), 0.01)
    }

    // MARK: - While something holds the position

    func testTheSoundWaitsForAScratchToEnd() async throws {
        try await loadVideoAheadOfItsSound()
        XCTAssertNil(player.startScratch())
        player.scratchSeek(toSeconds: 0.3)
        try await letTheSoundIn()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(player.pcmAudio)
        player.scratchSeek(toSeconds: 0.7)
        player.endScratch()
        player.finalizeScratchPosition()
        let audio = try await waitForTheSound()
        XCTAssertEqual(audio.currentTime, 0.7, accuracy: 1e-3)
    }

    /// The display link shows the clock's time between the moves too.
    func testAScratchWhilePlayingMovesTheClockWithIt() async throws {
        try await loadVideoAheadOfItsSound()
        player.play()
        try await Task.sleep(for: .milliseconds(300))
        for target in [0.2, 0.6, 0.1] {
            let before = CACurrentMediaTime()
            player.scratchSeek(toSeconds: target)
            let time = player.playbackTimeForTesting()
            XCTAssertGreaterThanOrEqual(time, target)
            XCTAssertLessThanOrEqual(time - target, CACurrentMediaTime() - before + 1e-3)
        }
    }

    /// The deck asks for its output right before the sound joins.
    func testTheSoundJoinsAfterTheOutputWasAskedFor() async throws {
        try await loadVideoAheadOfItsSound()
        delegate.onWillStartSound = { [player] in player?.setOutputDevice(nil, onlyIfNeeded: true) }
        player.play()
        try await letTheSoundIn()
        _ = try await waitForTheSound()
    }

    func testTheSoundWaitsForReverseToEndWhereItGot() async throws {
        try await loadVideoAheadOfItsSound()
        XCTAssertTrue(player.seek(toNormalized: 0.9))
        // The keyframes are indexed in the background.
        try await Task.sleep(for: .milliseconds(150))
        player.setRate(-1)
        try await letTheSoundIn()
        try await waitUntil("moved back") {
            self.player.presentFrameForTesting()
            return CMTimeGetSeconds(self.player.currentTime) < 0.6
        }
        XCTAssertNil(player.pcmAudio)
        player.stopReverse()
        let reached = CMTimeGetSeconds(player.currentTime)
        player.setRate(1)
        player.prepareForPlayback()
        let audio = try await waitForTheSound()
        XCTAssertEqual(audio.currentTime, reached, accuracy: 0.01)
    }

    func testAPausedScrubAfterPlayingKeepsTheScrubbedPlace() async throws {
        try await loadVideoAheadOfItsSound()
        player.play()
        try await Task.sleep(for: .milliseconds(150))
        player.pause()
        player.updatePreviewSeek(toSeconds: 0.2)
        try await letTheSoundIn()
        let audio = try await waitForTheSound()
        XCTAssertEqual(audio.currentTime, 0.2, accuracy: 1e-3)
    }

    // MARK: - Without a sound

    /// No output could be started: the video plays on by itself.
    func testTheVideoPlaysOnWhenTheOutputDoesNotStart() async throws {
        try await loadVideoAheadOfItsSound()
        player.cleanup()
        await gate.open()
        _ = await load?.result
        player.makeOfflineAudioEngineForTesting = { _ in PCMAudioEngine() }
        player.audioReadyGateForTesting = nil
        try await player.loadVideo(url: sound)
        player.isLooping = true
        player.play()
        try await waitUntil("looped") {
            self.player.presentFrameForTesting()
            return self.player.completedLoopCountForTesting >= 1
        }
        XCTAssertNil(player.pcmAudio)
        XCTAssertEqual(player.state, .playing)
    }

    func testTearingDownDropsASoundThatHasNotJoined() async throws {
        try await loadVideoAheadOfItsSound()
        weak var engine = player.waitingAudioForTesting
        XCTAssertNotNil(engine)
        XCTAssertNotNil(player.audioURLForTesting)
        player.cleanup()
        await gate.open()
        _ = await load?.result
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(player.pcmAudio)
        XCTAssertNil(player.audioURLForTesting)
        XCTAssertNil(engine)
    }

    // MARK: - Opening

    func testTheFirstFrameComesWithTheVideo() async throws {
        try await loadVideoAheadOfItsSound()
        XCTAssertNotNil(delegate.firstFrame)
    }

    /// The deck puts the saved range back once the video is there, and goes to its start: what was
    /// cut off before it must not show until then.
    func testTheFirstPictureIsTheOneAtTheSavedStart() async throws {
        let video = try await video(ofGrays: [20, 60, 100, 140, 180, 220])
        defer { try? FileManager.default.removeItem(at: video) }
        for (range, gray) in [(nil, 20), (PlaybackRange(start: 0.5, end: 1), 140), (nil, 20)] as [(PlaybackRange?, Int)] {
            WaveformCache.savePlaybackRange(range, for: video)
            let model = PlayerViewModel()
            defer { model.cleanup() }
            var first: CVPixelBuffer?
            let subscription = model.$isVideoLoaded.filter { $0 }.sink { _ in first = model.copyMediaFrameSnapshot().pixelBuffer }
            defer { subscription.cancel() }
            XCTAssertTrue(model.loadVideo(url: video))
            try await waitUntil("the video") { first != nil && model.audioProcessing != .processing }
            XCTAssertEqual(try brightness(XCTUnwrap(first)), gray, accuracy: 12)
            // The deck goes there now, which keeps the picture.
            model.restorePlaybackRange(range)
            XCTAssertEqual(model.normalizedPosition, range?.start ?? 0, accuracy: 0.01)
            XCTAssertEqual(try brightness(XCTUnwrap(model.copyMediaFrameSnapshot().pixelBuffer)), gray, accuracy: 12)
        }
    }

    /// One picture of each gray, for a tenth of a second, all keyframes.
    private func video(ofGrays grays: [UInt8]) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: 64, AVVideoHeightKey: 48
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for (index, gray) in grays.enumerated() {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &made)
            let buffer = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(gray), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            try await waitUntil("the writer") { input.isReadyForMoreMediaData }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(grays.count), timescale: 10))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    /// 0–255, of the middle of the picture.
    private func brightness(_ buffer: CVPixelBuffer) throws -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format != kCVPixelFormatType_32BGRA else {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            return Int(base[24 * CVPixelBufferGetBytesPerRow(buffer) + 32 * 4])
        }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
        let luma = Int(base[24 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + 32])
        return format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? (luma - 16) * 255 / 219 : luma
    }

    /// A file that does not say how long it is waits for its sound to tell.
    func testAFileWithoutADurationTakesItsSounds() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mkv")
        defer { try? FileManager.default.removeItem(at: url) }
        let ffmpeg = try BundledFFmpegForTests.executablePath()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        // Written to a pipe, so the muxer cannot go back to fill it in.
        process.arguments = ["-v", "error", "-i", sound.path, "-c", "copy", "-f", "matroska", "pipe:1"]
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        process.standardOutput = try FileHandle(forWritingTo: url)
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        FFmpegDecoder.setExecutableForTesting(ffmpeg, for: url)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: url) }
        let settings = AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
            frameCacheMB: 32, timelinePreviewCacheMB: 500
        )
        let player = FFmpegInProcessPlayer(loadID: 2, settingsSnapshot: settings)
        self.player = player
        player.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
        try await player.loadVideo(url: url)
        XCTAssertEqual(player.duration.seconds, 1, accuracy: 0.1)
        XCTAssertNotNil(player.pcmAudio)
    }

    // MARK: - The deck

    /// The deck plays the video while it still waits for the sound, and
    /// does not have the waveform decode it a second time meanwhile.
    func testADeckPlaysBeforeItsSoundIsThere() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let gate = SoundGate()
        self.gate = gate
        model.playerService.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
        model.playerService.audioReadyGateForTesting = { _ in await gate.hold() }
        var fallbacks: [URL?] = []
        let subscription = model.$fallbackAudioSourceURL.sink { fallbacks.append($0) }
        defer { subscription.cancel() }
        model.volume = 0.5

        XCTAssertTrue(model.loadVideo(url: sound))
        try await waitUntil("the sound held") { await gate.isHeld }
        try await waitUntil("the video") { model.isVideoLoaded && model.earlyAudioURL != nil }
        XCTAssertEqual(model.audioProcessing, .processing)
        XCTAssertNotNil(model.copyMediaFrameSnapshot().pixelBuffer)
        model.play()
        XCTAssertEqual(model.playbackState, .playing)
        XCTAssertNil(model.playerService.audioCurrentTime)

        await gate.open()
        try await waitUntil("the sound joined") { model.playerService.audioCurrentTime != nil }
        try await waitUntil("done") { model.audioProcessing != .processing }
        XCTAssertEqual(model.audioProcessing, .idle, "it plays: no need to say it is ready")
        XCTAssertEqual(model.playbackState, .playing)
        XCTAssertTrue(model.mediaHasSound)
        XCTAssertTrue(fallbacks.allSatisfy { $0 == nil })
    }
}
