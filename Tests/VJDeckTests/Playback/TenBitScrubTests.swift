import CoreMedia
import CoreVideo
import XCTest

/// Pictures of a 10-bit file decoded in software, taken from the caches.
@MainActor
final class TenBitScrubTests: XCTestCase {
    private final class Delegate: VideoPlayerServiceDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _shown: [CVPixelBuffer] = []
        var shown: [CVPixelBuffer] {
            get { lock.withLock { _shown } }
            set { lock.withLock { _shown = newValue } }
        }

        func playerDidLoadVideo(_ item: VideoItem, firstFrame: CVPixelBuffer?, saved: SavedMedia?, loadID: Int) {}
        func playerDidUpdateTime(_ time: CMTime, loadID: Int) {}
        func playerDidChangeState(_ state: PlaybackState, loadID: Int) {}
        #if DEBUG
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, source: VideoFrameSource, loadID: Int) {
            lock.withLock { _shown.append(pixelBuffer) }
        }
        #else
        func playerDidOutputPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, loadID: Int) {
            lock.withLock { _shown.append(pixelBuffer) }
        }
        #endif
        func playerDidPrepareSound(_ audioURL: URL?, hasSound: Bool, loadID: Int) {}
        func playerWillStartSound(loadID: Int) {}
    }

    private let service = VideoPlayerService()
    private let delegate = Delegate()

    override func tearDown() async throws {
        service.cleanup()
        try await super.tearDown()
    }

    func testAScrubShowsThePictureThere() async throws {
        service.delegate = delegate
        try await service.loadVideo(
            url: TenBitClip.url, kind: .video, loadID: 1,
            settingsSnapshot: AppSettingsSnapshot(normalizeAudio: false, masterTempo: false, selectedOutputDevice: .systemDefault,
                                                  frameCacheMB: 32, timelinePreviewCacheMB: 500),
            outputDevice: .systemDefault
        )
        // Playing and then pausing fills the cache around the position.
        service.play()
        try await Task.sleep(for: .milliseconds(700))
        service.pause()
        try await Task.sleep(for: .milliseconds(500))

        for frame in [3, 10, 15] {
            delegate.shown = []
            service.seek(to: CMTime(value: Int64(frame), timescale: 30))
            try TenBitClip.check(XCTUnwrap(delegate.shown.first), isNear: frame, within: 1)
        }
    }
}

/// `core-10-bit.mp4`: frame n has the luma 40 + 2n.
enum TenBitClip {
    static var url: URL { TestPaths.fixture("core-10-bit.mp4") }

    static func check(
        _ picture: CVPixelBuffer, isNear frame: Int, within frames: Int, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(picture), kCVPixelFormatType_32BGRA, file: file, line: line)
        XCTAssertEqual(CVPixelBufferGetWidth(picture), 64, file: file, line: line)
        XCTAssertEqual(CVPixelBufferGetHeight(picture), 64, file: file, line: line)
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(picture) else { return XCTFail("No pixels", file: file, line: line) }
        let row = CVPixelBufferGetBytesPerRow(picture)
        // Cb 100 and Cr 160 as BT.601, as an untagged file this small is taken.
        let gray = 1.164 * Double(40 + 2 * frame - 16)
        let expected = [gray - 2.018 * 28, gray + 0.392 * 28 - 0.813 * 32, gray + 1.596 * 32]
        for (x, y) in [(4, 4), (32, 32), (60, 60)] {
            for channel in 0..<3 {
                let value = Double(base.assumingMemoryBound(to: UInt8.self)[y * row + x * 4 + channel])
                XCTAssertEqual(value, min(255, max(0, expected[channel])), accuracy: Double(frames) * 2.4 + 3,
                               "channel \(channel) at \(x), \(y) for frame \(frame)", file: file, line: line)
            }
        }
    }
}
