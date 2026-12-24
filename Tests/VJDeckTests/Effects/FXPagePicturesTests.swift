import IOSurface
import Metal
import XCTest

/// The pictures of web pages on their way from the browser to the decks and Master.
final class FXPagePicturesTests: XCTestCase {
    private var device: MTLDevice!

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable") }
        self.device = device
    }

    /// A page's picture as the browser hands one over, filled with one color, blue first.
    static func surface(_ width: Int = 16, _ height: Int = 8, _ color: [UInt8] = [0, 0, 255, 255]) throws -> IOSurfaceRef {
        let surface = try XCTUnwrap(IOSurfaceCreate([
            kIOSurfaceWidth: width, kIOSurfaceHeight: height, kIOSurfaceBytesPerElement: 4,
            kIOSurfacePixelFormat: 0x42475241
        ] as CFDictionary))
        IOSurfaceLock(surface, [], nil)
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width { for c in 0..<4 { base[y * IOSurfaceGetBytesPerRow(surface) + x * 4 + c] = color[c] } }
        }
        IOSurfaceUnlock(surface, [], nil)
        return surface
    }

    private func revision(_ feed: FXPageFeed, at moment: Double) -> UInt64? {
        feed.picture(at: moment, density: 1, device: device, now: moment)?.revision
    }

    // MARK: The feed

    func testAReaderGetsTheNewestPictureThatHadCome() throws {
        let feed = FXPageFeed()
        XCTAssertNil(revision(feed, at: 1))
        feed.add(try Self.surface(), at: 1)
        let first = try XCTUnwrap(revision(feed, at: 2))
        XCTAssertEqual(revision(feed, at: 0.5), first, "the first is not kept back")
        feed.add(try Self.surface(), at: 3)
        XCTAssertEqual(revision(feed, at: 2.9), first)
        let second = try XCTUnwrap(revision(feed, at: 3))
        XCTAssertGreaterThan(second, first)
        for time in [4.0, 5, 6] { feed.add(try Self.surface(), at: time) }
        XCTAssertGreaterThan(try XCTUnwrap(revision(feed, at: 3)), second, "the oldest of the last three")
    }

    /// The browser draws into a few surfaces in turn.
    func testASurfaceDrawnAgainIsAnotherPictureOfTheSameTexture() throws {
        let feed = FXPageFeed()
        let surface = try Self.surface()
        feed.add(surface, at: 1)
        let first = try XCTUnwrap(feed.picture(at: 1, density: 1, device: device, now: 1))
        feed.add(surface, at: 2)
        let second = try XCTUnwrap(feed.picture(at: 2, density: 1, device: device, now: 2))
        XCTAssertTrue(first.texture === second.texture)
        XCTAssertNotEqual(first.revision, second.revision)
        XCTAssertEqual([first.texture.width, first.texture.height], [16, 8])
        feed.add(try Self.surface(32, 16), at: 3)
        XCTAssertEqual(feed.picture(at: 3, density: 1, device: device, now: 3)?.texture.width, 32)
    }

    func testABlankPageShowsNothing() throws {
        let feed = FXPageFeed()
        feed.add(try Self.surface(), at: 1)
        feed.isBlank = true
        XCTAssertNil(revision(feed, at: 2))
        feed.add(try Self.surface(), at: 2)
        feed.isBlank = false
        XCTAssertNil(revision(feed, at: 3), "what came meanwhile was of the page before")
        feed.add(try Self.surface(), at: 3)
        XCTAssertNotNil(revision(feed, at: 3))
    }

    func testAPageAtRestIsWokenOnce() throws {
        nonisolated(unsafe) var wakes = 0
        let feed = FXPageFeed { wakes += 1 }
        XCTAssertFalse(feed.wasAsked(since: 0))
        XCTAssertNil(revision(feed, at: 1))
        _ = revision(feed, at: 2)
        XCTAssertEqual(wakes, 1)
        XCTAssertTrue(feed.wasAsked(since: 2))
        XCTAssertFalse(feed.wasAsked(since: 2.1))
        feed.add(try Self.surface(), at: 2)
        feed.rest()
        XCTAssertNil(revision(feed, at: 9), "it does not start with an old picture")
        XCTAssertEqual(wakes, 2)
    }

    // MARK: The store

    private func chain(_ size: SIMD2<Float> = SIMD2(200, 100), scale: Float = 1) -> (chain: FXChain, id: UUID) {
        let effect = FXInstance(.browserSource, parameters: ["page": .text("file:///page.html"), "pageSize": .point(size),
                                                             "size": .slider(scale)])
        return (FXChain([effect]), effect.id)
    }

    /// Decks and Master draw at different points of a refresh. A page's picture that comes in
    /// between must not show in one of them a refresh sooner.
    func testEveryReaderOfARefreshGetsTheSamePicture() throws {
        let (chain, id) = chain()
        let store = FXPageStore(), feed = FXPageFeed()
        store.setFeeds([id: feed])
        func shown(at time: Double) -> UInt64? {
            store.pictures(for: chain, width: 200, height: 100, device: device, now: time)[id]?.revision
        }
        store.setFrame(start: 10, period: 0.01)
        feed.add(try Self.surface(), at: 9.99)
        let old = try XCTUnwrap(shown(at: 10.002))
        feed.add(try Self.surface(), at: 10.004)
        XCTAssertEqual(shown(at: 10.003), old)
        XCTAssertEqual(shown(at: 10.009), old)
        let new = try XCTUnwrap(shown(at: 10.0101))
        XCTAssertGreaterThan(new, old, "from the next refresh on, also before the pages are told of it")
        store.setFrame(start: 10.01, period: 0.01)
        XCTAssertEqual(shown(at: 10.012), new)

        store.setFeeds([:])
        XCTAssertNil(shown(at: 10.02))
    }

    func testThePageIsAskedForAsFineAsItIsShown() throws {
        let store = FXPageStore(), feed = FXPageFeed()
        for (scale, density) in [(Float(1), Float(4)), (0.5, 2)] {
            let (chain, id) = chain(scale: scale)
            store.setFeeds([id: feed])
            // 200 × 100 fits in 800 × 600 four times.
            _ = store.pictures(for: chain, width: 800, height: 600, device: device)
            XCTAssertEqual(feed.takeDensity(), density)
            XCTAssertEqual(feed.takeDensity(), 0)
        }
        let both = chain(scale: 1), small = chain(scale: 0.1)
        store.setFeeds([both.id: feed, small.id: feed])
        _ = store.pictures(for: both.chain, width: 200, height: 100, device: device)
        _ = store.pictures(for: small.chain, width: 200, height: 100, device: device)
        XCTAssertEqual(feed.takeDensity(), 1, "the largest counts")
    }

    // MARK: The density

    func testDensityStepsCoverTheShownSizeWithinTheLimit() {
        for (shown, width, height, step) in [
            (Float(0.1), 1920, 1080, Float(0.5)), (0.5, 1920, 1080, 0.5), (0.6, 1920, 1080, 0.75), (1, 1920, 1080, 1),
            (1.04, 1920, 1080, 1), (1.2, 1920, 1080, 1.5), (2, 1920, 1080, 2),
            // No more pixels than a 4K picture's.
            (4, 1920, 1080, 2), (4, 1280, 720, 3), (2, 3840, 2160, 1), (3, 3840, 3840, 1),
        ] {
            XCTAssertEqual(FXPageDensity.step(for: shown, width: width, height: height), step, "\(shown) \(width) × \(height)")
        }
    }

    /// Each step draws the whole page again, so a drag of Size goes to the last one.
    func testDensityWaitsUntilTheSizeStandsStill() {
        var density = FXPageDensity()
        func update(_ shown: Float, _ time: Double) -> Float {
            _ = density.update(shown: shown, width: 800, height: 600, at: time)
            return density.value
        }
        XCTAssertEqual(update(1.5, 0), 1)
        XCTAssertEqual(update(2, 0.15), 1)
        XCTAssertEqual(update(2, 0.25), 1, "since the last step")
        XCTAssertEqual(update(2, 0.36), 2)
        XCTAssertEqual(update(1, 1), 2)
        XCTAssertEqual(update(0, 2), 2, "nobody shows it")
        XCTAssertEqual(update(1, 2.9), 2)
        XCTAssertEqual(update(1, 3.1), 1)
        XCTAssertEqual(update(2, 4), 1)
        XCTAssertEqual(update(1, 4.1), 1)
        XCTAssertEqual(update(2, 4.25), 1, "a short change starts over")
    }

    func testAPageMadeLargerIsNotDrawnBeyondTheLimit() {
        var density = FXPageDensity()
        for time in [0.0, 1] { _ = density.update(shown: 3, width: 640, height: 360, at: time) }
        XCTAssertEqual(density.value, 3)
        XCTAssertFalse(density.limit(width: 1280, height: 720), "3840 × 2160 is still within it.")
        XCTAssertTrue(density.limit(width: 1920, height: 1080))
        XCTAssertEqual(density.value, 2)
        XCTAssertFalse(density.limit(width: 320, height: 180), "A smaller page grows only once it is shown so.")
        XCTAssertTrue(density.limit(width: 3840, height: 2160))
        XCTAssertEqual(density.value, 1)
    }
}
