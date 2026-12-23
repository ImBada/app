import XCTest

final class KeyframeIndexTests: XCTestCase {
    private let index = KeyframeIndex()

    override func tearDown() {
        index.cancel()
    }

    func testFindsTheKeyframeBeforeATime() async throws {
        index.start(url: TestPaths.fixture("core-long-silent.mp4"))
        try await waitForTimes([0, 1.5, 3, 4.5])

        XCTAssertEqual(index.keyframe(before: 5.9, fps: 8), 4.5)
        // Reverse playback asks again with the keyframe it just played.
        XCTAssertEqual(index.keyframe(before: 4.5, fps: 8), 3)
        XCTAssertEqual(index.keyframe(before: 3.005, fps: 8), 1.5)
        XCTAssertEqual(index.keyframe(before: 1.5, fps: 8), 0)
        XCTAssertNil(index.keyframe(before: 0, fps: 8))
    }

    func testStepsBackWhileTheKeyframesAreNotKnown() throws {
        XCTAssertEqual(try XCTUnwrap(index.keyframe(before: 10, fps: 60)), 9, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(index.keyframe(before: 10, fps: 24)), 8, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(index.keyframe(before: 10, fps: 240)), 9.5, accuracy: 1e-9)
        XCTAssertNil(index.keyframe(before: 1, fps: 60))
    }

    func testTheNextFileReplacesTheKeyframes() async throws {
        index.start(url: TestPaths.fixture("core-long-silent.mp4"))
        index.start(url: TestPaths.fixture("core-red-silent.mp4"))
        try await waitForTimes([0])

        index.start(url: TestPaths.fixture("core-long-silent.mp4"))
        try await waitForTimes([0, 1.5, 3, 4.5])
        index.cancel()
        XCTAssertEqual(index.timesForTesting, [])
    }

    private func waitForTimes(_ times: [Double]) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while index.timesForTesting != times {
            guard ContinuousClock.now < deadline else {
                return XCTFail("Got \(index.timesForTesting) instead of \(times)")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
