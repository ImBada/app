import ShazamKit
import XCTest

final class PlaybackSeekFailureTrackerTests: XCTestCase {
    func testThirdConsecutiveSeekFailureBecomesFatal() {
        var tracker = PlaybackSeekFailureTracker()

        XCTAssertFalse(tracker.recordFailure())
        XCTAssertFalse(tracker.recordFailure())
        XCTAssertTrue(tracker.recordFailure())
        XCTAssertEqual(
            tracker.consecutiveFailures,
            PlaybackSeekFailureTracker.failureThreshold
        )
    }

    func testSuccessfulSeekResetsFailureHistory() {
        var tracker = PlaybackSeekFailureTracker()
        _ = tracker.recordFailure()
        _ = tracker.recordFailure()

        tracker.reset()

        XCTAssertFalse(tracker.recordFailure())
        XCTAssertEqual(tracker.consecutiveFailures, 1)
    }
}
