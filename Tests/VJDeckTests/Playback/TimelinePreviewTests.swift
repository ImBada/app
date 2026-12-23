import XCTest

final class TimelinePreviewTests: XCTestCase {
    private let preview = TimelinePreview(budgetMB: 500)

    override func tearDown() {
        XCTAssertTrue(preview.stop(timeout: .seconds(5)))
    }

    /// Six seconds at 8 fps: the budget holds every picture.
    func testKeepsPicturesFromTheWholeFile() async throws {
        preview.configure(width: 32, height: 32, durationSec: 6)
        preview.start(url: longClip)
        try await waitForPictures(48)

        for time in [0, 3, 5.875] {
            let picture = try XCTUnwrap(picture(near: time), "at \(time)")
            XCTAssertEqual(CVPixelBufferGetWidth(picture), 32)
            XCTAssertEqual(CVPixelBufferGetHeight(picture), 32)
        }
        XCTAssertNil(picture(near: 7))

        preview.flush()
        XCTAssertNil(picture(near: 3))
    }

    /// A budget too small for every picture spreads them out.
    func testALongerFileHasItsPicturesFurtherApart() async throws {
        // 128,000 pictures of this size fit, over twice as many seconds.
        preview.configure(width: 32, height: 32, durationSec: 256_000)
        preview.start(url: longClip)
        // One every 2 seconds, each taken up to a quarter of that early.
        try await waitForPictures(4)
        for time in [0, 1.5, 3.5, 5.5] { XCTAssertNotNil(picture(near: time), "at \(time)") }
        for time in [0.75, 2.5, 4.5] { XCTAssertNil(picture(near: time), "at \(time)") }
    }

    /// Software decoded 10-bit pictures are kept in BGRA.
    func testKeepsPicturesOfATenBitFile() async throws {
        preview.configure(width: 64, height: 64, durationSec: 2)
        preview.start(url: TenBitClip.url)
        try await waitForPictures(24)
        for frame in [0, 30, 55] {
            try TenBitClip.check(XCTUnwrap(picture(near: Double(frame) / 30)), isNear: frame, within: 3)
        }
    }

    /// They take more memory each, so fewer fit: 32,000, two a second here.
    func testSpreadsThePicturesOfATenBitFileFurtherApart() async throws {
        preview.configure(width: 64, height: 64, durationSec: 16_000)
        preview.start(url: TenBitClip.url)
        try await waitForPictures(5)
    }

    /// Another budget while a slow disk holds up the thread: nobody waits for it, and the new
    /// thread takes over once it ends.
    func testStartsAgainOnceAThreadHeldUpByItsFileEnds() async throws {
        let pipe = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        defer { try? FileManager.default.removeItem(at: pipe) }
        preview.configure(width: 32, height: 32, durationSec: 6)
        preview.start(url: pipe)
        // Opens once the thread is reading, which then waits for what is written.
        var writer = open(pipe.path, O_WRONLY | O_NONBLOCK)
        let deadline = ContinuousClock.now + .seconds(10)
        while writer < 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            writer = open(pipe.path, O_WRONLY | O_NONBLOCK)
        }
        XCTAssertGreaterThanOrEqual(writer, 0)

        let asked = ContinuousClock.now
        preview.start(url: longClip)
        preview.start(url: longClip)
        XCTAssertLessThan(ContinuousClock.now - asked, .milliseconds(300))
        XCTAssertTrue(preview.isDecodingForTesting)
        XCTAssertEqual(preview.pictureCountForTesting, 0)

        close(writer)
        try await waitForPictures(48)
    }

    func testDoesNotStartWhileClosed() {
        preview.configure(width: 32, height: 32, durationSec: 6)
        preview.isClosed = true
        preview.start(url: longClip)
        XCTAssertEqual(preview.threadStartsForTesting, 0)

        preview.isClosed = false
        preview.start(url: longClip)
        XCTAssertEqual(preview.threadStartsForTesting, 1)
    }

    func testOnlyAnotherBudgetCountsAsAChange() {
        XCTAssertFalse(preview.setBudget(500))
        XCTAssertFalse(preview.setBudget(100), "Below the smallest budget, which it already has")
        XCTAssertTrue(preview.setBudget(1000))
        XCTAssertFalse(preview.setBudget(1000))
        XCTAssertTrue(preview.setBudget(9000))
        XCTAssertFalse(preview.setBudget(4000), "The largest budget")
    }

    /// A deck's teardown flushes the cache on its own thread while a scrub looks up a picture. Without
    /// a lock around the pixel buffer pool this crashed within a second or two.
    func testLooksUpPicturesWhileTheCacheIsFlushed() {
        let cache = TimelinePreviewFrameCache()
        let frame = CachedFrame(nv12Data: [UInt8](repeating: 100, count: 64 * 64 * 3 / 2), pts: 1, width: 64, height: 64)
        let end = ContinuousClock.now + .seconds(2)
        let flushing = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: flushing) {
            while ContinuousClock.now < end { cache.flush() }
        }
        var found = 0
        while ContinuousClock.now < end {
            cache.insert(frame)
            #if DEBUG
            let picture = cache.pixelBufferHit(nearPTS: 1, tolerance: 0.1)?.pixelBuffer
            #else
            let picture = cache.pixelBuffer(nearPTS: 1, tolerance: 0.1)
            #endif
            if picture != nil { found += 1 }
        }
        flushing.wait()
        XCTAssertGreaterThan(found, 0)
    }

    private var longClip: URL { TestPaths.fixture("core-long-silent.mp4") }

    private func picture(near time: Double) -> CVPixelBuffer? {
        #if DEBUG
        preview.pixelBufferHit(nearPTS: time)?.pixelBuffer
        #else
        preview.pixelBuffer(nearPTS: time)
        #endif
    }

    /// Waits until the thread is through the file.
    private func waitForPictures(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while preview.isDecodingForTesting {
            guard ContinuousClock.now < deadline else { return XCTFail("The thread did not end") }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(preview.pictureCountForTesting, count)
    }
}
