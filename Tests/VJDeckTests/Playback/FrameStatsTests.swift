import XCTest

final class FrameStatsTests: XCTestCase {
    private let period = 1.0 / 60

    func testOffWithoutTheEnvironmentVariable() {
        XCTAssertFalse(FrameStats.isEnabled)
        XCTAssertNil(FrameStats.make("Deck preview"))
    }

    func testDropsAreIntervalsOverOneAndAHalfPeriods() {
        // Two refreshes, then 1.4 periods: one drop, and a late frame that is not.
        let presents = [10, 10 + period, 10 + 3 * period, 10 + 4.4 * period, 10 + 5.4 * period]
        let summary = FrameStats.summary(presents: presents, previous: 0, period: period)
        XCTAssertEqual(summary.drops, 1)
        XCTAssertEqual(summary.intervals[0], period, accuracy: 1e-9)
        XCTAssertEqual(summary.intervals[1], 2 * period, accuracy: 1e-9)
        XCTAssertEqual(summary.intervals[2], 2 * period, accuracy: 1e-9)
    }

    func testTheFirstIntervalStartsAtTheLastPresentOfTheWindowBefore() {
        let summary = FrameStats.summary(presents: [10, 10 + period], previous: 10 - 2 * period, period: period)
        XCTAssertEqual(summary.drops, 1)
        XCTAssertEqual(summary.intervals[2], 2 * period, accuracy: 1e-9)
        let first = FrameStats.summary(presents: [10, 10 + period], previous: 0, period: period)
        // Without one, the window's first present starts no interval.
        XCTAssertEqual(first.drops, 0)
        XCTAssertEqual(first.intervals[2], period, accuracy: 1e-9)
    }

    func testPercentilesUseNearestRank() {
        let values = (1...100).map(Double.init)
        XCTAssertEqual(FrameStats.nearestRank(values, 0.5), 50)
        XCTAssertEqual(FrameStats.nearestRank(values, 0.95), 95)
        XCTAssertEqual(FrameStats.nearestRank(values, 0.99), 99)
        XCTAssertEqual(FrameStats.nearestRank([], 0.5), 0)
    }
}
