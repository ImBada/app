import ShazamKit
import XCTest

final class ShazamQueryErrorTrackerTests: XCTestCase {
    func testThreeConsecutiveErrorsWithoutFallbackBecomeFatal() {
        var tracker = ShazamQueryErrorTracker()

        XCTAssertFalse(tracker.recordError(hasFallbackLock: false))
        XCTAssertFalse(tracker.recordError(hasFallbackLock: false))
        XCTAssertTrue(tracker.recordError(hasFallbackLock: false))
        XCTAssertEqual(
            tracker.consecutiveErrors,
            ShazamQueryErrorTracker.failureThreshold
        )
    }

    func testFallbackLockMakesShazamErrorsNonFatalAndResetsHistory() {
        var tracker = ShazamQueryErrorTracker()
        _ = tracker.recordError(hasFallbackLock: false)
        _ = tracker.recordError(hasFallbackLock: false)

        XCTAssertFalse(tracker.recordError(hasFallbackLock: true))
        XCTAssertEqual(tracker.consecutiveErrors, 0)
    }

    func testSuccessfulQueryResetsConsecutiveErrors() {
        var tracker = ShazamQueryErrorTracker()
        _ = tracker.recordError(hasFallbackLock: false)
        _ = tracker.recordError(hasFallbackLock: false)

        tracker.reset()

        XCTAssertFalse(tracker.recordError(hasFallbackLock: false))
        XCTAssertEqual(tracker.consecutiveErrors, 1)
    }
}
