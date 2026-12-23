import XCTest

final class WallClockTests: XCTestCase {
    private let clock = WallClock()

    func testRunsFromItsStartAtItsRate() {
        clock.restart(at: 10, rate: 2)
        let reading = clock.reading(isPlaying: true)
        XCTAssertEqual(reading.time(at: reading.start + 3), 16, accuracy: 1e-6)
        // Before the jump, the time it jumped to.
        XCTAssertEqual(reading.time(at: reading.start - 3), 10, accuracy: 1e-6)
        XCTAssertNil(reading.timeInPassBefore(at: reading.start - 3), "A seek ends no pass")
    }

    func testAPauseHoldsTheTimePlayed() {
        clock.restart(at: 10, rate: 4)
        let start = clock.reading(isPlaying: true).start
        let before = CACurrentMediaTime()
        clock.pause()
        let after = CACurrentMediaTime()
        let held = clock.reading(isPlaying: false).time(at: 0)
        XCTAssertGreaterThanOrEqual(held, 10 + (before - start) * 4)
        XCTAssertLessThanOrEqual(held, 10 + (after - start) * 4)

        // A scrub while paused puts it there.
        clock.move(to: 3)
        XCTAssertEqual(clock.reading(isPlaying: false).time(at: 0), 3)
        XCTAssertEqual(clock.offset, 3)
    }

    /// A rate change is no jump: times before it are carried back, at the new rate.
    func testARateChangeCarriesTheTimeOn() {
        clock.restart(at: 0)
        let jumpedAt = clock.reading(isPlaying: true).jumpedAt
        while CACurrentMediaTime() <= jumpedAt {}
        clock.restart(at: 5, rate: 2, continuing: true)

        let reading = clock.reading(isPlaying: true)
        XCTAssertEqual(clock.rate, 2)
        XCTAssertEqual(reading.jumpedAt, jumpedAt)
        XCTAssertGreaterThan(reading.start, jumpedAt)
        XCTAssertLessThan(reading.time(at: jumpedAt), 5)
    }

    func testATimeBeforeALoopsRestartIsInThePassItEnded() throws {
        clock.restart(at: 2)
        clock.restart(at: 2, endsPassOf: (2, 6))
        clock.restart(at: 2, endsPassOf: (2, 6))

        // The pass before began at 2 and ends as it began: a second earlier is
        // a second before the end of the pass before that.
        let reading = clock.reading(isPlaying: true)
        let before = try XCTUnwrap(reading.timeInPassBefore(at: reading.jumpedAt - 1))
        let played = reading.jumpedAt - (try XCTUnwrap(reading.passBefore)).start
        XCTAssertEqual(before, 5 + played, accuracy: 1e-6)
        XCTAssertNil(reading.timeInPassBefore(at: reading.jumpedAt))
        XCTAssertNil(clock.reading(isPlaying: false).timeInPassBefore(at: reading.jumpedAt - 1))

        // A seek forgets it.
        clock.restart(at: 3)
        let after = clock.reading(isPlaying: true)
        XCTAssertNil(after.timeInPassBefore(at: after.jumpedAt - 1))
    }
}
