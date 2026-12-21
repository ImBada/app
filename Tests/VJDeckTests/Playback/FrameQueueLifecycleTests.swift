import CoreVideo
import XCTest

final class FrameQueueLifecycleTests: XCTestCase {
    private func frame(_ pts: Double) throws -> DecodedFrame {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        return DecodedFrame(pixelBuffer: try XCTUnwrap(pixelBuffer), pts: pts)
    }

    func testFIFOFullWrapFlushAndResize() throws {
        let queue = FrameQueue(capacity: 4)
        XCTAssertTrue(queue.isEmpty)
        for pts in 0..<4 { XCTAssertTrue(queue.enqueue(try frame(Double(pts)))) }
        XCTAssertTrue(queue.isFull)
        XCTAssertFalse(queue.enqueue(try frame(4)))
        XCTAssertEqual(queue.count, 4)
        XCTAssertEqual(queue.peek()?.pts, 0)
        XCTAssertEqual(queue.dequeue()?.pts, 0)
        XCTAssertEqual(queue.dequeue()?.pts, 1)
        XCTAssertTrue(queue.enqueue(try frame(4)))
        XCTAssertTrue(queue.enqueue(try frame(5)))
        XCTAssertEqual((0..<4).compactMap { _ in queue.dequeue()?.pts }, [2, 3, 4, 5])
        XCTAssertNil(queue.dequeue())

        XCTAssertTrue(queue.enqueue(try frame(6)))
        queue.flush()
        XCTAssertTrue(queue.isEmpty)
        XCTAssertNil(queue.peek())
        XCTAssertTrue(queue.enqueue(try frame(7)))
        queue.resize(capacity: 2)
        XCTAssertEqual(queue.capacity, 4)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertTrue(queue.enqueue(try frame(8)))
        XCTAssertEqual(queue.dequeue()?.pts, 8)
    }

    func testPresentationBoundaryDropsLateFramesAndRetainsFutureFrame() throws {
        let queue = FrameQueue(capacity: 4)
        for pts in [1.0, 1.01, 1.02] { XCTAssertTrue(queue.enqueue(try frame(pts))) }
        XCTAssertNil(queue.dequeueUpTo(pts: 0.997))
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(queue.dequeueUpTo(pts: 0.998)?.pts, 1.0)
        XCTAssertEqual(queue.peek()?.pts, 1.01)
        XCTAssertEqual(queue.dequeueUpTo(pts: 1.018)?.pts, 1.02)
        XCTAssertTrue(queue.isEmpty)
    }

    func testPeekUpToFindsTheFrameDequeueWouldTakeWithoutRemovingIt() throws {
        let queue = FrameQueue(capacity: 4)
        // Start past the ring's end so the peek wraps.
        for pts in [0.0, 0.5] { XCTAssertTrue(queue.enqueue(try frame(pts))) }
        _ = queue.dequeue()
        _ = queue.dequeue()
        for pts in [1.0, 1.01, 1.02, 1.03] { XCTAssertTrue(queue.enqueue(try frame(pts))) }

        XCTAssertNil(queue.peekUpTo(pts: 0.997))
        XCTAssertEqual(queue.peekUpTo(pts: 0.998)?.pts, 1.0)
        XCTAssertEqual(queue.peekUpTo(pts: 1.018)?.pts, 1.02)
        XCTAssertEqual(queue.peekUpTo(pts: 5)?.pts, 1.03)
        XCTAssertEqual(queue.count, 4)

        let peeked = try XCTUnwrap(queue.peekUpTo(pts: 1.018))
        let taken = try XCTUnwrap(queue.dequeueUpTo(pts: 1.018))
        XCTAssertTrue(peeked.pixelBuffer === taken.pixelBuffer)
        XCTAssertEqual(queue.peekUpTo(pts: 1.018)?.pts, nil)
        XCTAssertEqual(queue.peekUpTo(pts: 1.03)?.pts, 1.03)
    }

    /// The deck's own view may show a queued frame before the display link
    /// presents it; when the display link stops, that frame can still be taken.
    func testTakePeekedTakesTheNewestFrameTheDeckViewWasHandedWhileStillQueued() throws {
        let queue = FrameQueue(capacity: 4)
        for pts in [0.0, 0.5] { XCTAssertTrue(queue.enqueue(try frame(pts))) }
        _ = queue.dequeue()
        _ = queue.dequeue()
        for pts in [1.0, 1.01, 1.02, 1.03] { XCTAssertTrue(queue.enqueue(try frame(pts))) }
        XCTAssertNil(queue.takePeeked())

        // Other views' peeks (Master, other displays) do not count.
        XCTAssertEqual(queue.peekUpTo(pts: 1.03)?.pts, 1.03)
        XCTAssertNil(queue.takePeeked())
        XCTAssertEqual(queue.count, 4)

        // The newest frame the deck's view was handed is taken, with the
        // frames before it, across the ring's end.
        XCTAssertEqual(queue.peekUpTo(pts: 1.018, marksShown: true)?.pts, 1.02)
        XCTAssertEqual(queue.peekUpTo(pts: 0.998, marksShown: true)?.pts, 1.0)
        XCTAssertEqual(queue.takePeeked()?.pts, 1.02)
        XCTAssertEqual(queue.count, 1)
        XCTAssertNil(queue.takePeeked())

        // A frame too old to show is not handed out, so it is not taken.
        XCTAssertNil(queue.peekUpTo(pts: 5, oldest: 4, marksShown: true))
        XCTAssertNil(queue.takePeeked())
        XCTAssertEqual(queue.count, 1)

        // The display link already presented it.
        XCTAssertEqual(queue.peekUpTo(pts: 1.03, marksShown: true)?.pts, 1.03)
        XCTAssertEqual(queue.dequeueUpTo(pts: 1.03)?.pts, 1.03)
        XCTAssertTrue(queue.enqueue(try frame(1.04)))
        XCTAssertNil(queue.takePeeked())
        XCTAssertEqual(queue.count, 1)

        // A peek from before a flush (a seek or a loop) never takes the
        // frames queued after it.
        XCTAssertEqual(queue.peekUpTo(pts: 1.04, marksShown: true)?.pts, 1.04)
        queue.flush()
        for pts in [0.0, 0.01] { XCTAssertTrue(queue.enqueue(try frame(pts))) }
        XCTAssertNil(queue.takePeeked())
        XCTAssertEqual(queue.count, 2)
    }

    /// A view drawing ahead of or behind the display link takes the frame due
    /// at its time from the caches: never a later one, however near.
    func testTheCacheGivesTheFrameDueNotTheNearest() throws {
        let cache = BidirectionalFrameCache()
        for pts in [0.0, 0.125, 0.25] {
            cache.insert(CachedFrame(nv12Data: [UInt8](repeating: 0, count: 24), pts: pts, width: 4, height: 4))
        }
        XCTAssertEqual(cache.frame(dueBy: 0.12, oldest: -1)?.pts, 0.0, "0.125 is nearer but not due")
        XCTAssertEqual(cache.frame(dueBy: 0.124, oldest: -1)?.pts, 0.125, "due within the queue's tolerance")
        XCTAssertEqual(cache.frame(dueBy: 0.3, oldest: -1)?.pts, 0.25)
        XCTAssertNil(cache.frame(dueBy: -0.01, oldest: -1))
        XCTAssertNil(cache.frame(dueBy: 0.5, oldest: 0.3), "too old")
        XCTAssertNotNil(cache.frame(dueBy: 0.12, oldest: -1).flatMap(cache.displayPixelBuffer(for:)))
    }

    func testPeekNewestLeavesTheQueueAsItIs() throws {
        let queue = FrameQueue(capacity: 4)
        XCTAssertNil(queue.peekNewest())
        for pts in [1.0, 2.0, 3.0, 4.0] { XCTAssertTrue(queue.enqueue(try frame(pts))) }
        XCTAssertEqual(queue.dequeue()?.pts, 1)
        XCTAssertTrue(queue.enqueue(try frame(5)))
        XCTAssertEqual(queue.peekNewest()?.pts, 5, "across the ring's wrap")
        XCTAssertEqual(queue.count, 4)
    }

    func testSortedCacheRejectsDuplicatesAndEvictsFarthestFromPlayback() {
        let cache = BidirectionalFrameCache()
        cache.resize(byteBudget: 4 * 1024 * 1024)
        cache.updatePosition(10)
        let bytes = [UInt8](repeating: 0, count: 3 * 1024 * 1024)
        for pts in [20.0, 10.0, 0.0] {
            cache.insert(CachedFrame(nv12Data: bytes, pts: pts, width: 4, height: 4))
        }
        XCTAssertEqual(cache.frameCount, 1)
        XCTAssertEqual(cache.currentBytes, bytes.count)
        XCTAssertEqual(cache.frame(nearPTS: 10)?.pts, 10)
        XCTAssertNil(cache.frame(nearPTS: 0))
        cache.insert(CachedFrame(nv12Data: bytes, pts: 10.0005, width: 4, height: 4))
        XCTAssertEqual(cache.frameCount, 1)
        cache.flush()
        XCTAssertEqual(cache.currentBytes, 0)
        XCTAssertNil(cache.range)
    }

    func testOversizedSingleFrameAndOrderedRangeAfterOutOfOrderInsert() {
        let cache = BidirectionalFrameCache()
        cache.resize(byteBudget: 4 * 1024 * 1024)
        let large = CachedFrame(nv12Data: [UInt8](repeating: 0, count: 5 * 1024 * 1024), pts: 4, width: 4, height: 4)
        cache.insert(large)
        XCTAssertEqual(cache.frameCount, 1)
        XCTAssertEqual(cache.currentBytes, large.byteSize)
        cache.flush()
        for pts in [3.0, 1.0, 2.0] {
            cache.insert(CachedFrame(nv12Data: [0], pts: pts, width: 4, height: 4))
        }
        XCTAssertEqual(cache.framesInRange(from: 1.5, to: 3).map(\.pts), [2, 3])
        XCTAssertEqual(cache.range?.start, 1)
        XCTAssertEqual(cache.range?.end, 3)
    }
}
