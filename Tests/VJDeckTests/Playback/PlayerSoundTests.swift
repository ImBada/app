import XCTest

final class PlayerSoundTests: XCTestCase {
    private let sound = PlayerSound(outputDevice: .systemDefault, normalize: false, masterTempo: false)

    override func tearDown() {
        sound.release()
    }

    func testAnEngineWaitsUntilItJoins() {
        let engine = offlineEngine()
        sound.hold(engine)
        XCTAssertNil(sound.engine)
        XCTAssertTrue(sound.waitingEngine === engine)

        sound.join(engine)
        XCTAssertTrue(sound.engine === engine)
        XCTAssertNil(sound.waitingEngine)
    }

    /// The file was closed while its sound was about to join.
    func testAReleasedEngineDoesNotJoin() {
        let engine = offlineEngine()
        sound.hold(engine)
        sound.release()
        sound.join(engine)
        XCTAssertNil(sound.engine)
        XCTAssertNil(sound.waitingEngine)
    }

    func testTakesNoEngineWhileClosed() {
        let engine = offlineEngine()
        sound.isClosed = true
        sound.hold(engine)
        XCTAssertNil(sound.waitingEngine)

        sound.isClosed = false
        sound.hold(engine)
        XCTAssertTrue(sound.waitingEngine === engine)
    }

    func testAFeedCanStartBeforeItsEnd() async {
        let feed = PlayerSound.Feed()
        feed.add(DeckPCM(mono: [Float](repeating: 0, count: 2 * 44_100)), peak: 0)
        await feed.waitUntilItCanStart()
        XCTAssertTrue(feed.isDecoding)
        XCTAssertFalse(feed.isAudible)
        XCTAssertEqual(feed.levelPeak, 1, "Silence is not made louder")

        feed.add(DeckPCM(mono: [Float](repeating: 0.5, count: 3 * 44_100)), peak: 0.5)
        feed.end()
        XCTAssertFalse(feed.isDecoding)
        XCTAssertTrue(feed.isAudible)
        XCTAssertEqual(feed.levelPeak, 0.5)
        XCTAssertEqual(feed.duration, 3)
    }

    /// A sound shorter than what it waits for.
    func testAFeedStartsAtItsEnd() async {
        let feed = PlayerSound.Feed()
        feed.add(DeckPCM(mono: [0.25]), peak: 0.25)
        feed.end()
        await feed.waitUntilItCanStart()
        XCTAssertEqual(feed.samples.count, 1)
    }

    private func offlineEngine() -> PCMAudioEngine {
        let engine = PCMAudioEngine()
        engine.prepareOffline(samples: DeckPCM(mono: [Float](repeating: 0, count: 441)))
        return engine
    }
}
