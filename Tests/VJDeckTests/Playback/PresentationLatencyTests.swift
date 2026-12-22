import XCTest

final class PresentationLatencyTests: XCTestCase {
    private var savedOffset = 0.0

    override func setUp() {
        super.setUp()
        savedOffset = PresentationLatency.fineOffset
        PresentationLatency.fineOffset = 0
    }

    override func tearDown() {
        PresentationLatency.fineOffset = savedOffset
        super.tearDown()
    }

    func testTheFirstFramesSetTheLeadAndStallsDontMoveIt() {
        let latency = PresentationLatency(name: "Test")
        latency.add(delay: 0.040)
        XCTAssertEqual(latency.lead(at: 1), 0.040, accuracy: 1e-9)
        for _ in 0..<9 { latency.add(delay: 0.040) }
        // A stalled frame is trimmed off the mean.
        latency.add(delay: 0.2)
        XCTAssertEqual(latency.estimate ?? 0, 0.040, accuracy: 1e-9)
        // Past the range: a glitch, left out.
        latency.add(delay: 0.3)
        latency.add(delay: -0.01)
        XCTAssertEqual(latency.estimate ?? 0, 0.040, accuracy: 1e-9)
    }

    func testTwoAndThreeRefreshesAverage() {
        let latency = PresentationLatency(name: "Test")
        for index in 0..<60 { latency.add(delay: index % 2 == 0 ? 2 / 60 : 3 / 60) }
        XCTAssertEqual(latency.estimate ?? 0, 2.5 / 60, accuracy: 1e-9)
    }

    func testASettledLeadFollowsAChangeSlowly() {
        let latency = PresentationLatency(name: "Test")
        for _ in 0..<60 { latency.add(delay: 0.050) }
        XCTAssertEqual(latency.lead(at: 10), 0.050, accuracy: 1e-9)
        // Full screen: the window's samples all replaced.
        for _ in 0..<60 { latency.add(delay: 0.017) }
        XCTAssertEqual(latency.lead(at: 10.1), 0.048, accuracy: 1e-9)
        var time = 10.1
        for _ in 0..<120 {
            time += 1.0 / 60
            _ = latency.lead(at: time)
        }
        XCTAssertEqual(latency.lead(at: time + 1.0 / 60), 0.017, accuracy: 1e-9)
    }

    func testAfterAGapTheLeadTakesTheEstimateAtOnce() {
        let latency = PresentationLatency(name: "Test")
        for _ in 0..<60 { latency.add(delay: 0.050) }
        _ = latency.lead(at: 10)
        for _ in 0..<60 { latency.add(delay: 0.017) }
        XCTAssertEqual(latency.lead(at: 11), 0.017, accuracy: 1e-9)
    }

    func testANewLayerStartsFromTheLastEstimate() {
        let first = PresentationLatency(name: "First")
        first.add(delay: 0.033)
        let second = PresentationLatency(name: "Second")
        XCTAssertNil(second.estimate)
        XCTAssertEqual(second.lead(at: 1), 0.033, accuracy: 1e-9)
    }

    /// A layer whose frames never show (Master's window behind others) keeps going by the
    /// other layers' latest estimate, not the one there was when it started.
    func testALayerWithoutItsOwnFramesFollowsTheLatestEstimate() {
        let hidden = PresentationLatency(name: "Hidden")
        _ = hidden.lead(at: 1)
        let shown = PresentationLatency(name: "Shown")
        for _ in 0..<60 { shown.add(delay: 0.045) }
        XCTAssertEqual(hidden.lead(at: 100), 0.045, accuracy: 1e-9, "after a gap, at once")
        for _ in 0..<60 { shown.add(delay: 0.017) }
        XCTAssertEqual(hidden.lead(at: 100 + 1.0 / 60), 0.045 - 0.02 / 60, accuracy: 1e-9, "then slowly")
        // Its own frames take over.
        hidden.add(delay: 0.030)
        XCTAssertEqual(hidden.lead(at: 100 + 2.0 / 60), 0.030, accuracy: 1e-9)
    }

    func testTheFineOffsetIsAddedAndHeldToItsRange() {
        let latency = PresentationLatency(name: "Test")
        latency.add(delay: 0.040)
        PresentationLatency.fineOffset = 0.012
        XCTAssertEqual(latency.lead(at: 1), 0.052, accuracy: 1e-9)
        PresentationLatency.fineOffset = -0.05
        XCTAssertEqual(latency.lead(at: 1.02), -0.010, accuracy: 1e-9)
        PresentationLatency.fineOffset = 1
        XCTAssertEqual(PresentationLatency.fineOffset, PresentationLatency.fineOffsetRange.upperBound)
        PresentationLatency.fineOffset = .nan
        XCTAssertEqual(PresentationLatency.fineOffset, 0)
    }

    /// Windows ask for the second refresh after their target, half a refresh early so that
    /// rounding never costs them another one. A slow display's first refresh is late enough.
    func testWindowsAskForTheSameRefresh() {
        for rate in [50.0, 60, 120] {
            let period = 1 / rate
            XCTAssertEqual((PresentationLatency.windowPresentTime(target: 100, period: period) - 100) / period, 1.5,
                           accuracy: 1e-6, "\(rate) Hz")
        }
        for rate in [24.0, 30] {
            let period = 1 / rate
            XCTAssertEqual((PresentationLatency.windowPresentTime(target: 100, period: period) - 100) / period, 0.5,
                           accuracy: 1e-6, "\(rate) Hz")
        }
    }

    /// The system drops timed frames from a layer with nothing on screen yet, and the window
    /// would stay empty: a view asks for a refresh only while its frames show.
    func testAWindowAsksForARefreshOnlyWhileItsFramesShow() {
        let latency = PresentationLatency(name: "test")
        func asks() -> Bool { latency.presentTime(target: 100, period: 1 / 60) != nil }
        XCTAssertFalse(asks(), "a new layer")
        latency.noteFrame(shown: false)
        XCTAssertFalse(asks())
        latency.noteFrame(shown: true)
        XCTAssertEqual(latency.presentTime(target: 100, period: 1 / 60),
                       PresentationLatency.windowPresentTime(target: 100, period: 1 / 60))
        XCTAssertNil(latency.presentTime(target: 100, period: 1 / 60, publishing: true), "feeds Syphon")
        for _ in 1..<PresentationLatency.unshownLimit { latency.noteFrame(shown: false) }
        XCTAssertTrue(asks(), "a few replaced frames")
        latency.noteFrame(shown: true)
        latency.noteFrame(shown: false)
        XCTAssertTrue(asks(), "counted from the last one that showed")
        for _ in 1..<PresentationLatency.unshownLimit { latency.noteFrame(shown: false) }
        XCTAssertFalse(asks(), "off screen")
        latency.noteFrame(shown: true)
        XCTAssertTrue(asks(), "back on screen")
        latency.layerStarted()
        XCTAssertFalse(asks(), "another layer")
    }

    /// The views on one display draw on the same refreshes, whenever they started and whatever
    /// they missed, or their frames would show a refresh apart for as long as both are open.
    func testViewsOfOneDisplayDrawOnTheSameRefreshes() {
        /// The refreshes that start a frame, out of ten seconds' worth.
        func starts(rate: Double, fps: Int, jitter: Double = 0) -> [Int] {
            let count = DisplayRefreshCount()
            return (0..<Int(rate.rounded()) * 10).filter { number in
                let target = 1000 + Double(number) / rate + (number.isMultiple(of: 3) ? jitter : 0)
                let period = 1 / rate + (number.isMultiple(of: 2) ? jitter : -jitter)
                let refresh = count.refresh(target: target, period: period)
                XCTAssertEqual(count.refresh(target: target, period: period), refresh, "another link, same refresh")
                return refresh.startsFrame(fps: fps)
            }
        }
        for jitter in [0, 5e-5] {
            for (rate, fps) in [(120.0, 60), (120, 30), (60, 30), (120, 24), (144, 60), (75, 60)] {
                XCTAssertEqual(starts(rate: rate, fps: fps, jitter: jitter).count, fps * 10, "\(fps) fps at \(rate) Hz")
            }
            for rate in [50, 59.94, 60, 60.05] {
                XCTAssertEqual(starts(rate: rate, fps: 60, jitter: jitter).count, Int(rate.rounded()) * 10,
                               "every refresh at \(rate) Hz")
            }
            let deck = starts(rate: 120, fps: 60, jitter: jitter)
            XCTAssertEqual(Set(zip(deck.dropFirst(), deck).map { $0 - $1 }), [2], "every other refresh")
            XCTAssertTrue(Set(starts(rate: 120, fps: 30, jitter: jitter)).isSubset(of: deck))
        }
    }

    /// A link that fires late, still on the refresh before, neither moves the count back nor
    /// takes another refresh's number.
    func testALateLinkKeepsTheCount() {
        let count = DisplayRefreshCount()
        let first = count.refresh(target: 10, period: 0.01)
        XCTAssertEqual(count.refresh(target: 10.01, period: 0.01).index, first.index + 1)
        XCTAssertEqual(count.refresh(target: 10, period: 0.01).index, first.index)
        XCTAssertEqual(count.refresh(target: 10.05, period: 0.01).index, first.index + 5, "after a gap")
    }

    /// A deck's effects are drawn once per frame for every view: while Master draws the deck,
    /// the deck's own view draws them for Master's time, not its own.
    @MainActor
    func testADeckWithEffectsInMasterFollowsMastersLead() throws {
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        let now = CACurrentMediaTime()
        deck.noteMasterLead(0.017, at: now)
        XCTAssertEqual(deck.ownViewLead(0.045, at: now), 0.045, accuracy: 1e-9, "no effects: its own")
        deck.setFXChain(FXChain([FXInstance(.blur)]))
        XCTAssertEqual(deck.ownViewLead(0.045, at: now), 0.045, accuracy: 1e-9,
                       "Master copied its frame but left it past the fader's end")
        let output = try XCTUnwrap(deck.copyDeckFrame(at: now, presentationTime: now).fxOutput)
        output.noteDrawnByMaster(at: now)
        XCTAssertEqual(deck.ownViewLead(0.045, at: now), 0.017, accuracy: 1e-9)
        XCTAssertEqual(deck.ownViewLead(0.045, at: now + 1), 0.045, accuracy: 1e-9,
                       "Master no longer draws it")
        // Beside the BPM Clock, a deck a refresh late shows: its own time.
        deck.setFXChain(FXChain([FXInstance(.blur, automations: [.mix: FXAutomation(shape: .gate)])]))
        output.noteDrawnByMaster(at: now)
        XCTAssertEqual(deck.ownViewLead(0.045, at: now), 0.045, accuracy: 1e-9, "moves with the beat")
    }
}
