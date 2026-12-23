import CoreMedia
import CoreVideo
import XCTest

/// A paused deck held on the slow nudge plays backwards.
@MainActor
final class ReversePlaybackTests: XCTestCase {
    /// What was shown, by the position reported with it and the gray of the picture.
    private final class Delegate: VideoPlayerServiceDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _shown: [(seconds: Double, gray: Int)] = []
        var shown: [(seconds: Double, gray: Int)] {
            get { lock.withLock { _shown } }
            set { lock.withLock { _shown = newValue } }
        }

        func playerDidLoadVideo(_ item: VideoItem, firstFrame: CVPixelBuffer?, saved: SavedMedia?, loadID: Int) {}
        func playerDidUpdateTime(_ time: CMTime, loadID: Int) {}
        func playerDidChangeState(_ state: PlaybackState, loadID: Int) {}
        #if DEBUG
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, source: VideoFrameSource, loadID: Int) {
            show(pixelBuffer, at: time)
        }
        #else
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, loadID: Int) {
            show(pixelBuffer, at: time)
        }
        #endif
        func playerDidPrepareSound(_ audioURL: URL?, hasSound: Bool, loadID: Int) {}
        func playerWillStartSound(loadID: Int) {}

        private func show(_ buffer: CVPixelBuffer, at time: CMTime) {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            // The luma, or the converted picture's as video range.
            let isPlanar = CVPixelBufferIsPlanar(buffer)
            let base = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
            let row = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
            guard let base else { return }
            let value = Int(base.assumingMemoryBound(to: UInt8.self)[24 * row + 32 * (isPlanar ? 1 : 4)])
            lock.withLock { _shown.append((time.seconds, isPlanar ? value : 16 + value * 219 / 255)) }
        }
    }

    /// Calls the engine's render callback every buffer period on its own thread.
    private final class Pump: @unchecked Sendable {
        private let lock = NSLock()
        private var isRunning = true

        init(_ engine: PCMAudioEngine) {
            let thread = Thread { [self] in
                var next = CACurrentMediaTime()
                while lock.withLock({ isRunning }) {
                    _ = engine.renderOffline(frameCount: 512)
                    next += 512.0 / 44_100
                    let wait = next - CACurrentMediaTime()
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                }
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        func stop() { lock.withLock { isRunning = false } }
    }

    private let service = VideoPlayerService()
    private let delegate = Delegate()
    private var pump: Pump?

    override func tearDown() async throws {
        pump?.stop()
        service.cleanup()
        try await super.tearDown()
    }

    /// The 200 frames follow one keyframe, more than are kept at once, and the last two leave
    /// the decoder only at the file's end.
    func testShowsEveryFrameOfALongKeyframeInterval() async throws {
        try await load("core-long-gop.mp4")
        service.seek(toNormalized: 1)
        delegate.shown = []
        service.startScrub(rate: -1)
        let deadline = ContinuousClock.now + .seconds(10)
        while (delegate.shown.last?.seconds ?? 1) > 0 {
            guard ContinuousClock.now < deadline else { return XCTFail("Only got to \(delegate.shown)") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(delegate.shown.map { Int(($0.seconds * 240).rounded()) }, Array((0..<200).reversed()))
    }

    /// Releasing the nudge leaves the deck paused, where nothing moves.
    func testReleasingTheNudgeStopsTheDisplayLink() async throws {
        try await load("core-long-gop.mp4")
        service.seek(toNormalized: 1)
        service.startScrub(rate: -1)
        let deadline = ContinuousClock.now + .seconds(1)
        while !service.hasDisplayLinkForTesting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try XCTSkipUnless(service.hasDisplayLinkForTesting, "No screen for the display link")
        service.stopScrub()
        XCTAssertFalse(service.hasDisplayLinkForTesting)
    }

    /// The sound sets the position; the picture must be the one there.
    func testThePictureFollowsTheSoundBackwards() async throws {
        let url = TestPaths.fixture("core-long-gop-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: url)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: url) }
        service.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
        try await load("core-long-gop-audio.mp4")
        pump = Pump(try XCTUnwrap(service.currentAudioEngineForTesting))
        for rate in [-1, -2.5] as [Float] {
            service.seek(to: CMTime(value: 24, timescale: 10))
            delegate.shown = []
            service.startScrub(rate: rate)
            try await Task.sleep(for: .milliseconds(rate == -1 ? 1500 : 600))
            let shown = delegate.shown
            delegate.shown = []
            service.stopScrub()
            // However far the pictures had got, the one at the position stays.
            let released = try XCTUnwrap(delegate.shown.last)
            XCTAssertEqual(Double(released.gray - 20) / 60, released.seconds, accuracy: 0.1)

            XCTAssertGreaterThan(shown.count, 10)
            let furthest = shown.map { abs(Double($0.gray - 20) / 60 - $0.seconds) }.max() ?? 0
            // The sound goes on that much during a stall of the display link.
            XCTAssertLessThan(furthest, 0.25 * Double(abs(rate)), "at \(rate): \(shown)")
            XCTAssertLessThan(try XCTUnwrap(shown.last).seconds, 1.2, "went through more than one round")
        }

        // The sound gets to the in point during the first round, which ends 60 frames back.
        service.setPlaybackRange(PlaybackRange(start: 0.4, end: 1))
        service.seek(to: CMTime(value: 24, timescale: 10))
        delegate.shown = []
        service.startScrub(rate: -50)
        try await Task.sleep(for: .milliseconds(1000))
        service.stopScrub()
        let last = try XCTUnwrap(delegate.shown.last)
        XCTAssertEqual(last.seconds, 1, accuracy: 0.001)
        XCTAssertEqual(Double(last.gray - 20), 60, accuracy: 2)
    }

    private func load(_ name: String) async throws {
        service.delegate = delegate
        try await service.loadVideo(
            url: TestPaths.fixture(name), kind: .video, loadID: 1,
            settingsSnapshot: AppSettingsSnapshot(normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
                                                  frameCacheMB: 32, timelinePreviewCacheMB: 500),
            outputDevice: .systemDefault
        )
        // The keyframes are indexed in the background.
        try await Task.sleep(for: .milliseconds(150))
    }
}
