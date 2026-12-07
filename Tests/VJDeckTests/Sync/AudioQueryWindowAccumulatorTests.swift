import ShazamKit
import XCTest

final class AudioQueryWindowAccumulatorTests: XCTestCase {
    func testAcquisitionWindowsGrowBeforeReachingFullDuration() {
        var accumulator = AudioQueryWindowAccumulator(
            sampleRate: 20,
            minimumWindowSeconds: 1.25,
            windowSeconds: 2,
            strideSeconds: 0.25
        )

        append(Array(0..<25).map(Float.init), endHostTime: 1.25, to: &accumulator)
        guard let first = accumulator.takeWindowIfReady() else {
            return XCTFail("Expected a 1.25-second acquisition window")
        }
        XCTAssertEqual(first.samples.values.count, 25)
        XCTAssertEqual(first.startHostTime, 0, accuracy: 0.0001)
        accumulator.recycleWindowSamples(first.samples)

        append(Array(25..<30).map(Float.init), endHostTime: 1.5, to: &accumulator)
        guard let second = accumulator.takeWindowIfReady() else {
            return XCTFail("Expected a growing 1.5-second acquisition window")
        }
        XCTAssertEqual(second.samples.values, Array(0..<30).map(Float.init))
        XCTAssertEqual(second.startHostTime, 0, accuracy: 0.0001)
    }

    func testProducesFixedWindowWithExactHostTimes() {
        var accumulator = AudioQueryWindowAccumulator(
            sampleRate: 10,
            windowSeconds: 2,
            strideSeconds: 1
        )

        append(Array(0..<10).map(Float.init), endHostTime: 1, to: &accumulator)
        XCTAssertNil(accumulator.takeWindowIfReady())
        append(Array(10..<20).map(Float.init), endHostTime: 2, to: &accumulator)

        let window = accumulator.takeWindowIfReady()
        XCTAssertEqual(window?.startHostTime ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(window?.endHostTime ?? -1, 2, accuracy: 0.0001)
        XCTAssertEqual(window?.samples.values, Array(0..<20).map(Float.init))
    }

    func testSubsequentWindowsUseConfiguredStrideAndOverlap() {
        var accumulator = AudioQueryWindowAccumulator(
            sampleRate: 10,
            windowSeconds: 2,
            strideSeconds: 1
        )
        append(Array(0..<20).map(Float.init), endHostTime: 2, to: &accumulator)
        let firstWindow = accumulator.takeWindowIfReady()
        if let sampleBuffer = firstWindow?.samples {
            accumulator.recycleWindowSamples(sampleBuffer)
        }
        append(Array(20..<30).map(Float.init), endHostTime: 3, to: &accumulator)

        let window = accumulator.takeWindowIfReady()
        XCTAssertEqual(window?.startHostTime ?? -1, 1, accuracy: 0.0001)
        XCTAssertEqual(window?.samples.values, Array(10..<30).map(Float.init))
    }

    func testTimestampDiscontinuityResetsPartialWindow() {
        var accumulator = AudioQueryWindowAccumulator(
            sampleRate: 10,
            windowSeconds: 2,
            strideSeconds: 1
        )
        append(Array(repeating: 1, count: 10), endHostTime: 1, to: &accumulator)
        append(Array(repeating: 2, count: 10), endHostTime: 5, to: &accumulator)

        XCTAssertNil(accumulator.takeWindowIfReady())
    }

    func testDefaultStrideProducesNextWindowAfterQuarterSecond() {
        var accumulator = AudioQueryWindowAccumulator(sampleRate: 20)
        append(Array(repeating: 1, count: 40), endHostTime: 2, to: &accumulator)
        guard let firstWindow = accumulator.takeWindowIfReady() else {
            return XCTFail("Expected initial query window")
        }
        accumulator.recycleWindowSamples(firstWindow.samples)

        append(Array(repeating: 2, count: 4), endHostTime: 2.2, to: &accumulator)
        XCTAssertNil(accumulator.takeWindowIfReady())
        append(Array(repeating: 3, count: 1), endHostTime: 2.25, to: &accumulator)
        XCTAssertNotNil(accumulator.takeWindowIfReady())
    }

    func testCheckedOutBufferCanBeRecycledAfterTimestampDiscontinuity() {
        var accumulator = AudioQueryWindowAccumulator(
            sampleRate: 10,
            windowSeconds: 2,
            strideSeconds: 1
        )
        append(Array(repeating: 1, count: 20), endHostTime: 2, to: &accumulator)
        guard let firstWindow = accumulator.takeWindowIfReady() else {
            return XCTFail("Expected initial query window")
        }

        append(Array(repeating: 2, count: 10), endHostTime: 5, to: &accumulator)
        accumulator.recycleWindowSamples(firstWindow.samples)
        append(Array(repeating: 3, count: 10), endHostTime: 6, to: &accumulator)

        let recoveredWindow = accumulator.takeWindowIfReady()
        XCTAssertEqual(recoveredWindow?.startHostTime ?? -1, 4, accuracy: 0.0001)
        XCTAssertEqual(
            recoveredWindow?.samples.values,
            Array(repeating: 2, count: 10) + Array(repeating: 3, count: 10)
        )
    }

    private func append(
        _ samples: [Float],
        endHostTime: TimeInterval,
        to accumulator: inout AudioQueryWindowAccumulator
    ) {
        samples.withUnsafeBufferPointer {
            accumulator.append(samples: $0, bufferEndHostTime: endHostTime)
        }
    }
}
