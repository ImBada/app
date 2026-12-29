import CoreMedia
import CoreVideo
import XCTest

/// Decoding ahead around the position of a paused deck.
@MainActor
final class PreDecodeTests: XCTestCase {
    private var player: FFmpegInProcessPlayer!

    override func tearDown() async throws {
        player?.cleanup()
        player = nil
        try await super.tearDown()
    }

    func testRestsOnceTheFramesAroundThePositionAreCached() async throws {
        for name in ["core-b-frames.mp4", "core-b-frames.mkv", "core-open-gop.mp4", "core-mpeg2.ts", "core-10-bit.mp4"] {
            try await loadAndPause(name)
            player.flushFrameCacheForTesting()
            seek(to: 0.5)
            try await waitForRest(name)
            // Up to 1.4 seconds ahead.
            assertCached(frames: 0...56, name)
            player.cleanup()
        }
    }

    /// The decoder holds back the last frames until it is told that there are no more.
    func testTheLastFramesAreCached() async throws {
        try await loadAndPause("core-b-frames.mp4")
        seek(to: 5.9)
        try await waitForRest()
        assertCached(frames: 160...179)
    }

    /// The cache holds 12 frames of this file, fewer than are decoded for a position: those near an
    /// earlier position have dropped the ones that a later one needs.
    func testASmallCacheFollowsSmallMoves() async throws {
        try await loadAndPause("core-b-frames-360p.mp4")
        player.bidirectionalCache.resize(byteBudget: 4 * 1024 * 1024)
        for frame in [90, 96, 84, 91] {
            seek(to: (Double(frame) + 0.1) / 30)
            try await waitForRest()
            XCTAssertLessThan(player.bidirectionalCache.frameCount, 14)
            assertCached(frames: frame - 4...frame + 4, "at \(frame)")
        }
        // Moved while the frames around the position before are decoded.
        for frame in [30, 33, 36, 39] {
            seek(to: (Double(frame) + 0.1) / 30)
            try await Task.sleep(for: .milliseconds(3))
        }
        try await waitForRest()
        assertCached(frames: 35...43, "after a drag")
        // Stopping moves the position too.
        player.play()
        player.stop()
        try await waitForRest()
        assertCached(frames: 0...8, "stopped")
    }

    /// Away and back at the same position while the frames around it are decoded: those decoded for the
    /// other position have dropped some of them.
    func testComingBackWhileTheCacheIsFilledFillsItAgain() async throws {
        try await loadAndPause("core-b-frames-360p.mp4")
        player.bidirectionalCache.resize(byteBudget: 4 * 1024 * 1024)
        // Which of the times falls into the reading depends on how fast it is.
        for away in [10, 20, 30, 40, 60, 80, 100, 140] {
            seek(to: 5)
            try await waitForRest()
            seek(to: 90.1 / 30)
            try await Task.sleep(for: .milliseconds(3))
            seek(to: 96.1 / 30)
            try await Task.sleep(for: .milliseconds(away))
            seek(to: 90.1 / 30)
            try await waitForRest()
            assertCached(frames: 86...94, "away for \(away) ms")
        }
    }

    /// Decoding ahead goes on while a scratched deck plays. A loop and a stop both move to the start, but
    /// playing on drops the frames there in between.
    func testStoppingAfterALoopFillsTheStartAgain() async throws {
        try await loadAndPause("core-b-frames-360p.mp4")
        player.bidirectionalCache.resize(byteBudget: 4 * 1024 * 1024)
        player.setPlaybackRange(PlaybackRange(start: 0, end: 0.5))
        player.isLooping = true
        player.play()
        player.scratchSeek(toSeconds: 2.8)
        player.finalizeScratchPosition()
        let deadline = ContinuousClock.now + .seconds(10)
        while player.completedLoopCountForTesting == 0 || player.playbackTimeForTesting() < 1.5 || player.playbackTimeForTesting() > 2.5 {
            guard ContinuousClock.now < deadline else { return XCTFail("Did not loop") }
            player.presentFrameForTesting()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(player.bidirectionalCache.frame(nearPTS: 0, tolerance: 0.01))
        player.stop()
        try await waitForRest()
        assertCached(frames: 0...8)
    }

    func testALargerCacheIsFilled() async throws {
        try await loadAndPause("core-b-frames-360p.mp4")
        player.bidirectionalCache.resize(byteBudget: 4 * 1024 * 1024)
        seek(to: 3)
        try await waitForRest()
        player.bidirectionalCache.resize(byteBudget: 100 * 1024 * 1024)
        try await waitForRest()
        assertCached(frames: 75...130)
    }

    /// `play` waits for the thread to end, on the main thread.
    func testPlayingDoesNotWaitForARestingThread() async throws {
        try await loadAndPause("core-long-gop.mp4")
        var times: [Double] = []
        for index in 0..<9 {
            seek(to: 0.1)
            try await waitForRest()
            // At any point of the rest.
            try await Task.sleep(for: .milliseconds(index * 7))
            let start = CACurrentMediaTime()
            player.play()
            times.append(CACurrentMediaTime() - start)
            player.pause()
        }
        XCTAssertLessThan(times.sorted()[4], 0.01, "\(times)")
    }

    /// Decoding ahead starts with the first pause.
    private func loadAndPause(_ name: String) async throws {
        player = FFmpegInProcessPlayer(loadID: 1, settingsSnapshot: AppSettingsSnapshot(
            normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault, frameCacheMB: 100, timelinePreviewCacheMB: 16
        ))
        try await player.loadVideo(url: TestPaths.fixture(name))
        player.play()
        try await Task.sleep(for: .milliseconds(50))
        player.pause()
    }

    private func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 6000))
    }

    /// Waits until the frames around the position are cached, and checks that nothing more is decoded.
    private func waitForRest(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !player.isPreDecodingAtRestForTesting {
            guard ContinuousClock.now < deadline else { return XCTFail("Not filled. \(message)", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
        let count = player.preDecodedFrameCountForTesting
        XCTAssertGreaterThan(count, 0, message, file: file, line: line)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(player.preDecodedFrameCountForTesting, count, "Still decoding. \(message)", file: file, line: line)
    }

    private func assertCached(frames: ClosedRange<Int>, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let missing = frames.filter { player.bidirectionalCache.frame(nearPTS: Double($0) / 30, tolerance: 0.01) == nil }
        XCTAssertEqual(missing, [], message, file: file, line: line)
    }
}
