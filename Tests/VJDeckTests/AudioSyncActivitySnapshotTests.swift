import ShazamKit
import XCTest

final class AudioSyncActivitySnapshotTests: XCTestCase {
    func testHealthyRecentAudioAndMatcherActivity() {
        let snapshot = AudioSyncActivitySnapshot(
            lastAudioHostTime: 11,
            lastMatcherHostTime: 8,
            activeQueryStartedHostTime: nil
        )

        XCTAssertEqual(
            snapshot.liveness(
                at: 12,
                audioTimeout: 2.5,
                matcherTimeout: 6,
                matcherFailureTimeout: 12,
                queryTimeout: 4
            ),
            .healthy
        )
    }

    func testMatcherStallIsDetectedWhileAudioContinues() {
        let snapshot = AudioSyncActivitySnapshot(
            lastAudioHostTime: 11.5,
            lastMatcherHostTime: 5,
            activeQueryStartedHostTime: nil
        )

        XCTAssertEqual(
            snapshot.liveness(
                at: 12,
                audioTimeout: 2.5,
                matcherTimeout: 6,
                matcherFailureTimeout: 12,
                queryTimeout: 4
            ),
            .matcherStalled
        )
    }

    func testAudioStallTakesPriority() {
        let snapshot = AudioSyncActivitySnapshot(
            lastAudioHostTime: 9,
            lastMatcherHostTime: 11,
            activeQueryStartedHostTime: nil
        )

        XCTAssertEqual(
            snapshot.liveness(
                at: 12,
                audioTimeout: 2.5,
                matcherTimeout: 6,
                matcherFailureTimeout: 12,
                queryTimeout: 4
            ),
            .audioStalled
        )
    }

    func testActiveQueryTimeoutIsDetected() {
        let snapshot = AudioSyncActivitySnapshot(
            lastAudioHostTime: 11.5,
            lastMatcherHostTime: 10,
            activeQueryStartedHostTime: 7
        )

        XCTAssertEqual(
            snapshot.liveness(
                at: 12,
                audioTimeout: 2.5,
                matcherTimeout: 6,
                matcherFailureTimeout: 12,
                queryTimeout: 4
            ),
            .queryTimedOut
        )
    }

    func testMatcherStallEscalatesToTimeout() {
        let snapshot = AudioSyncActivitySnapshot(
            lastAudioHostTime: 19.5,
            lastMatcherHostTime: 7,
            activeQueryStartedHostTime: nil
        )

        XCTAssertEqual(
            snapshot.liveness(
                at: 20,
                audioTimeout: 2.5,
                matcherTimeout: 6,
                matcherFailureTimeout: 12,
                queryTimeout: 4
            ),
            .matcherTimedOut
        )
    }

    func testCaptureRestartPausesAudioAndMatcherChecksButNotQueryTimeout() {
        func liveness(_ snapshot: AudioSyncActivitySnapshot) -> AudioSyncLiveness {
            snapshot.liveness(
                at: 100,
                audioTimeout: 2.5,
                matcherTimeout: 6,
                matcherFailureTimeout: 12,
                queryTimeout: 4
            )
        }

        XCTAssertEqual(liveness(AudioSyncActivitySnapshot(
            lastAudioHostTime: 0, lastMatcherHostTime: 0, activeQueryStartedHostTime: nil,
            captureRestartInProgress: true
        )), .healthy)
        XCTAssertEqual(liveness(AudioSyncActivitySnapshot(
            lastAudioHostTime: 0, lastMatcherHostTime: 0, activeQueryStartedHostTime: 90,
            captureRestartInProgress: true
        )), .queryTimedOut)
        XCTAssertEqual(liveness(AudioSyncActivitySnapshot(
            lastAudioHostTime: 0, lastMatcherHostTime: 0, activeQueryStartedHostTime: nil
        )), .audioStalled)
    }

    func testCancelledShazamRemainsVisibleWithoutFallbackLock() {
        XCTAssertEqual(
            AudioSyncQueryActivity.oldestActiveStart(
                cpuQueryStart: nil,
                shazamQueryStart: 5,
                shazamCancellationRequested: true,
                hasFallbackLock: false
            ),
            5
        )
    }

    func testCancelledShazamIsIgnoredWhileFallbackIsLocked() {
        XCTAssertNil(
            AudioSyncQueryActivity.oldestActiveStart(
                cpuQueryStart: nil,
                shazamQueryStart: 5,
                shazamCancellationRequested: true,
                hasFallbackLock: true
            )
        )
    }
}
