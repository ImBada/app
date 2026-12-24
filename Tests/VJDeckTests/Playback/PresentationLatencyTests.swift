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

    /// A deck's effects are drawn once per frame for every view: while Master draws the deck,
    /// the deck's own view draws them for Master's time, not its own.
    @MainActor
    func testADeckWithEffectsInMasterFollowsMastersLead() throws {
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        let now = CACurrentMediaTime()
        deck.frameOutput.noteMasterLead(0.017, at: now)
        XCTAssertEqual(deck.frameOutput.ownViewLead(0.045, at: now), 0.045, accuracy: 1e-9, "no effects: its own")
        deck.setFXChain(FXChain([FXInstance(.blur)]))
        XCTAssertEqual(deck.frameOutput.ownViewLead(0.045, at: now), 0.045, accuracy: 1e-9,
                       "Master copied its frame but left it past the fader's end")
        let output = try XCTUnwrap(deck.frameOutput.copyDeckFrame(at: now, presentationTime: now).fxOutput)
        output.noteDrawnByMaster(at: now)
        XCTAssertEqual(deck.frameOutput.ownViewLead(0.045, at: now), 0.017, accuracy: 1e-9)
        XCTAssertEqual(deck.frameOutput.ownViewLead(0.045, at: now + 1), 0.045, accuracy: 1e-9,
                       "Master no longer draws it")
        // Beside the BPM Clock, a deck a refresh late shows: its own time.
        deck.setFXChain(FXChain([FXInstance(.blur, automations: [.mix: FXAutomation(shape: .gate)])]))
        output.noteDrawnByMaster(at: now)
        XCTAssertEqual(deck.frameOutput.ownViewLead(0.045, at: now), 0.045, accuracy: 1e-9, "moves with the beat")
    }
}
