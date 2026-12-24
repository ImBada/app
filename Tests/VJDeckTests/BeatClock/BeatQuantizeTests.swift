import Combine
import QuartzCore
import XCTest

/// Quantize (#243): presses that wait for a beat or bar, and → A and → B over a number of beats.
@MainActor
final class BeatQuantizeTests: XCTestCase {
    private var start: CFTimeInterval = 0
    private var clock: BeatClock!
    private var quantizer: BeatQuantizer!
    private var defaults: UserDefaults!
    private var restoreMaster: () -> Void = {}
    private var players: [PlayerViewModel] = []
    private static let suite = "BeatQuantizeTests"

    override func setUp() async throws {
        try await super.setUp()
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        // 120 BPM: a beat takes half a second. It is beat 1 of bar 1, and half a beat on.
        start = CACurrentMediaTime()
        clock = BeatClock()
        setClock(bpm: 120, beat: 0.5, at: start)
        quantizer = BeatQuantizer(clock: clock, defaults: defaults)
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        PlaylistViewModel.shared.activeDecks = [:]
    }

    override func tearDown() async throws {
        quantizer = nil
        clock = nil
        defaults.removePersistentDomain(forName: Self.suite)
        for player in players { player.cleanup() }
        players = []
        restoreMaster()
        UserDefaults.standard.removeObject(forKey: "masterOutputFadeBeats")
        try await super.tearDown()
    }

    private func setClock(bpm: Double, beat: Double, at time: CFTimeInterval) {
        clock.setSource(.free(BeatTimeline(bpm: bpm, anchorTime: time, beatAtAnchor: beat)))
    }

    private func setTempo(_ bpm: Double, at time: CFTimeInterval) {
        guard case .free(let timeline) = clock.source else { return XCTFail("not free-running") }
        clock.setSource(.free(timeline.withBPM(bpm, at: time)))
    }

    /// Asks the moment for frames 60 times a second up to `time`, as the renderers do, each
    /// `lead` before it shows.
    @discardableResult
    private func run(_ moment: BeatMoment, from: CFTimeInterval, to time: CFTimeInterval, lead: Double = 0) -> Bool {
        for frame in stride(from: from, to: time, by: 1.0 / 60) { _ = moment.hasCome(at: frame, now: frame - lead) }
        return moment.hasCome(at: time, now: time - lead)
    }

    // MARK: The moment

    func testTheNextBeatOrBarComesOnItsBeat() throws {
        for (period, seconds) in [(1.0, 0.25), (4.0, 1.75)] {
            let moment = BeatMoment(clock: clock, period: period, now: start)
            XCTAssertFalse(moment.hasCome(at: start + seconds - 0.001))
            XCTAssertNil(moment.due)
            XCTAssertTrue(moment.hasCome(at: start + seconds + 0.004))
            XCTAssertEqual(try XCTUnwrap(moment.due), start + seconds, accuracy: 1e-6, "not when it was asked")
            // Another view's frame, which shows a little earlier.
            XCTAssertFalse(moment.hasCome(at: start + seconds - 0.001))
            XCTAssertTrue(moment.hasCome(at: start + seconds + 0.001))
        }
    }

    /// With automation set to act early the change comes that much before the beat is heard, in the
    /// frame where effects that follow the beat are on it.
    func testTheMomentComesWithAutomation() throws {
        for offset in [-0.1, -0.02, 0.05] {
            clock.automationOffset = offset
            setClock(bpm: 120, beat: 0.5, at: start)
            let moment = BeatMoment(clock: clock, period: 4, now: start)
            let due = start + 1.75 + offset
            XCTAssertFalse(run(moment, from: start, to: due - 0.001, lead: 0.05))
            XCTAssertTrue(run(moment, from: due - 0.001, to: due + 0.004, lead: 0.05))
            XCTAssertEqual(try XCTUnwrap(moment.due), due, accuracy: 1e-6)
            // A fade from there is a beat on when automation is.
            XCTAssertEqual(BeatSpan(clock: clock, start: due).elapsed(at: due + 0.5), 1, accuracy: 1e-6)
        }
    }

    /// What counts is what is heard at the press: just before a beat it still gets it, though
    /// automation is past it, and just after it waits for the next.
    func testAPressJustBeforeABeatStillGetsItWithAutomationEarly() throws {
        clock.automationOffset = -0.02
        let bar = start + 1.75
        let before = BeatMoment(clock: clock, period: 4, now: bar - 0.01)
        XCTAssertTrue(before.hasCome(at: bar + 0.03, now: bar - 0.005))
        XCTAssertEqual(try XCTUnwrap(before.due), bar - 0.02, accuracy: 1e-6)
        let after = BeatMoment(clock: clock, period: 4, now: bar + 0.01)
        XCTAssertFalse(run(after, from: bar + 0.02, to: bar + 1.975))
        XCTAssertTrue(run(after, from: bar + 1.975, to: bar + 1.99))
        // A press after one already taken early does not get it again.
        let next = BeatMoment(clock: clock, period: 4, now: bar - 0.01, after: bar - 0.02 + 0.125)
        XCTAssertFalse(next.hasCome(at: bar + 0.15, now: bar + 0.1))
    }

    func testAResyncStillComesInTheNextFrameWithAutomationEarly() throws {
        clock.automationOffset = -0.1
        for lead in [0.02, 0.05, 0.1] {
            setClock(bpm: 174, beat: 1.3, at: start)
            let moment = BeatMoment(clock: clock, period: 4, now: start)
            XCTAssertFalse(run(moment, from: start + lead, to: start + 0.3 + lead, lead: lead))
            setClock(bpm: 174, beat: 0, at: start + 0.304)
            let next = start + 0.3 + 1.0 / 60
            XCTAssertTrue(moment.hasCome(at: next + lead, now: next), "\(lead) s ahead")
        }
    }

    func testATempoChangeMovesTheMomentWithItsBeat() throws {
        let moment = BeatMoment(clock: clock, period: 4, now: start)
        XCTAssertFalse(run(moment, from: start, to: start + 0.75))
        setTempo(240, at: start + 0.75) // Beat 2: two more, now a quarter of a second each.
        XCTAssertFalse(run(moment, from: start + 0.75, to: start + 1.249))
        XCTAssertTrue(run(moment, from: start + 1.249, to: start + 1.26))
        XCTAssertEqual(try XCTUnwrap(moment.due), start + 1.25, accuracy: 1e-6)
    }

    /// A deck that loops one bar comes to its first beat as the loop starts again, though the count
    /// never reaches the next bar.
    func testALoopComesToItsBeat() throws {
        let moment = BeatMoment(clock: clock, period: 4, now: start)
        XCTAssertFalse(run(moment, from: start, to: start + 1.745))
        setClock(bpm: 120, beat: 0, at: start + 1.75) // From beat 4 back to 0.
        XCTAssertTrue(run(moment, from: start + 1.745, to: start + 1.76))
        XCTAssertEqual(try XCTUnwrap(moment.due), start + 1.75, accuracy: 1e-3)
    }

    func testAJumpWaitsForTheNewCountsNextBar() throws {
        let moment = BeatMoment(clock: clock, period: 4, now: start)
        XCTAssertFalse(run(moment, from: start, to: start + 0.5))
        setClock(bpm: 120, beat: 30.5, at: start + 0.5) // Bar 8 starts at beat 32, 1½ beats on.
        XCTAssertFalse(run(moment, from: start + 0.5, to: start + 1.249))
        XCTAssertTrue(run(moment, from: start + 1.249, to: start + 1.26))
        XCTAssertEqual(try XCTUnwrap(moment.due), start + 1.25, accuracy: 1e-6)

        // Resync makes this very moment the first beat of a bar.
        let resynced = BeatMoment(clock: clock, period: 4, now: start + 1.3)
        XCTAssertFalse(resynced.hasCome(at: start + 1.5, now: start + 1.5))
        setClock(bpm: 120, beat: 0, at: start + 1.51)
        XCTAssertTrue(resynced.hasCome(at: start + 1.517, now: start + 1.517))
        XCTAssertEqual(try XCTUnwrap(resynced.due), start + 1.51, accuracy: 1e-6)
    }

    /// Frames are drawn up to about four refreshes before they show, so the last one asked about
    /// shows after the jump. The next one has the change.
    func testAResyncComesInTheNextFrameHoweverFarAheadTheyAreDrawn() throws {
        for bpm in [90.0, 120, 174] {
            for lead in [0.02, 0.05, 0.07, 0.1] {
                setClock(bpm: bpm, beat: 1.3, at: start)
                let moment = BeatMoment(clock: clock, period: 4, now: start)
                XCTAssertFalse(run(moment, from: start + lead, to: start + 0.3 + lead, lead: lead))
                setClock(bpm: bpm, beat: 0, at: start + 0.304)
                let next = start + 0.3 + 1.0 / 60
                XCTAssertTrue(moment.hasCome(at: next + lead, now: next), "\(bpm) BPM, \(lead) s ahead")
                // Half a beat past the first is no landing on it.
                setClock(bpm: bpm, beat: 1.3, at: start)
                let missed = BeatMoment(clock: clock, period: 4, now: start)
                XCTAssertFalse(run(missed, from: start + lead, to: start + 0.3 + lead, lead: lead))
                setClock(bpm: bpm, beat: 0.5, at: start + 0.304)
                XCTAssertFalse(missed.hasCome(at: next + lead, now: next), "\(bpm) BPM, \(lead) s ahead")
            }
        }
    }

    /// One jump, or several, is no loop: the wait goes on to the first beat of the new count's bar,
    /// however long it has been.
    func testAJumpLateInTheWaitStillWaitsForABar() throws {
        for (after, beat, due) in [(2.0, 0.25, 4.0), (3.0, 17.6, 20.0), (3.4, 1.2, 4.0)] {
            setClock(bpm: 120, beat: 0.5, at: start)
            let moment = BeatMoment(clock: clock, period: 4, now: start)
            let jump = start + after / 2
            XCTAssertFalse(run(moment, from: start, to: jump - 0.001, lead: 0.05))
            setClock(bpm: 120, beat: beat, at: jump)
            let expected = jump + (due - beat) / 2
            XCTAssertFalse(run(moment, from: jump + 0.016, to: expected - 0.002, lead: 0.05), "to \(beat)")
            XCTAssertTrue(run(moment, from: expected - 0.002, to: expected + 0.01, lead: 0.05), "to \(beat)")
            XCTAssertEqual(try XCTUnwrap(moment.due), expected, accuracy: 1e-6)
        }
    }

    /// A loop inside a bar never comes to the next one. After a whole bar any beat will do, and a
    /// loop inside a beat does not keep it waiting either.
    func testALoopInsideABarStopsWaitingAfterABar() throws {
        for (from, to, expected) in [(2.0, 3.5, 4.0...7.0), (1.0, 2.0, 4.0...7.0), (0.6, 0.95, 4.0...6.0)] {
            for (seek, late, lead) in Self.webTabLoops {
                setClock(bpm: 120, beat: from, at: start)
                let moment = BeatMoment(clock: clock, period: 4, now: start)
                var time = start
                var passEnd = start + (to - from) / 2
                var steps: [(time: CFTimeInterval, beat: Double, at: CFTimeInterval)] = []
                while time < start + 12, !moment.hasCome(at: time + lead, now: time) {
                    time += 1.0 / 60
                    if time + lead >= passEnd {
                        // The clock goes back in the frame that shows it.
                        setClock(bpm: 120, beat: from, at: passEnd)
                        let seeked = passEnd + seek
                        steps = [(seeked, from, seeked), (seeked + 0.18, from, seeked + late)].filter { _ in seek > 0 }
                        passEnd = seeked + late + (to - from) / 2
                    }
                    if let step = steps.first, time >= step.time {
                        setClock(bpm: 120, beat: step.beat, at: step.at)
                        steps.removeFirst()
                    }
                }
                let beats = (time - start) * 2
                XCTAssertTrue((expected.lowerBound - lead * 2...expected.upperBound + 1.5).contains(beats),
                              "\(from)–\(to), a seek of \(seek) s, \(late) s late, \(lead) s ahead: after \(beats) beats")
            }
        }
    }

    /// A web tab's clock goes back by itself, again once the page's own seek is done, and once
    /// more at the page's next report if it was late to play on: seconds for the seek and for
    /// that, and how far ahead frames are drawn.
    private static let webTabLoops: [(seek: Double, late: Double, lead: Double)] = [0, 0.06, 0.1, 0.2].flatMap { seek in
        [0, 0.06, 0.1].flatMap { late in [0, 0.055, 0.105, 0.2].map { (seek, seek > 0 ? late : 0, $0) } }
    }

    func testTheMomentFollowsAChangeFromBarToBeatAndComesWhenTold() throws {
        let moment = BeatMoment(clock: clock, period: 4, now: start)
        XCTAssertFalse(moment.hasCome(at: start + 0.1))
        moment.setPeriod(1)
        XCTAssertTrue(moment.hasCome(at: start + 0.26))
        XCTAssertEqual(try XCTUnwrap(moment.due), start + 0.25, accuracy: 1e-6)
        let told = BeatMoment(clock: clock, period: 4, now: start)
        told.come(at: start + 0.02)
        XCTAssertFalse(told.hasCome(at: start + 0.01))
        XCTAssertTrue(told.hasCome(at: start + 0.02))
    }

    // MARK: Fades

    /// Four beats are four beats of the tempo heard: at 60 BPM after half of them, the rest takes
    /// twice as long. A jump of the clock neither ends nor lengthens it.
    func testAFadeEndsOnItsBeatWhateverTheTempoDoes() {
        let fade = MasterFade(to: 1, length: .beats(4), clock: clock)
        XCTAssertEqual(fade.value(at: start), 1, "not begun: where it goes")
        fade.begin(from: 0.2, at: start)
        fade.begin(from: 0.9, at: start + 1) // Once begun it stays so.
        XCTAssertEqual(fade.value(at: start - 1), 0.2)
        func value(at time: CFTimeInterval) -> Float { fade.value(at: start + time) }
        for frame in stride(from: 0.0, to: 1, by: 1.0 / 60) { _ = value(at: frame) }
        XCTAssertEqual(value(at: 1), 0.6, accuracy: 1e-4)
        XCTAssertEqual(value(at: 0.99), 0.596, accuracy: 1e-4, "another view, a little earlier")
        setTempo(60, at: start + 1)
        for frame in stride(from: 1.0, to: 2, by: 1.0 / 60) { _ = value(at: frame) }
        XCTAssertEqual(value(at: 2), 0.8, accuracy: 1e-4)
        setClock(bpm: 60, beat: 100.3, at: start + 2)
        for frame in stride(from: 2.0, to: 2.9, by: 1.0 / 60) { _ = value(at: frame) }
        XCTAssertFalse(fade.hasEnded(at: start + 2.99))
        XCTAssertEqual(value(at: 2.99), 0.998, accuracy: 1e-4)
        XCTAssertTrue(fade.hasEnded(at: start + 3.001))
        XCTAssertEqual(value(at: 3.001), 1)
    }

    // MARK: Waiting

    func testWhatWaitsRunsTogetherAtTheBarAndOnlyThen() {
        quantizer.setMode(.bar)
        var ran: [String] = []
        let moment = quantizer.wait(for: .master) { ran.append("master") }
        XCTAssertTrue(quantizer.wait(for: .crossfader) { ran.append("fader") } === moment)
        quantizer.wait(for: .layer(UUID())) { ran.append("layer") }
        quantizer.wait(for: .crossfader) { ran.append("the other way") } // In place of the first.
        quantizer.cancel(.master)
        XCTAssertFalse(quantizer.isWaiting(for: .master))
        quantizer.runIfDue(at: start + 1.74)
        XCTAssertEqual(ran, [])
        quantizer.runIfDue(at: start + 1.76)
        XCTAssertEqual(ran, ["layer", "the other way"])
        XCTAssertNil(quantizer.moment)
        XCTAssertFalse(quantizer.isWaiting(for: .crossfader))
        // The next press waits for the next bar.
        XCTAssertFalse(quantizer.wait(for: .crossfader) {} === moment)
        quantizer.cancel(.crossfader)
        XCTAssertNil(quantizer.moment, "nothing waits")
    }

    /// The bar is taken before it is heard, by automation set early or by a frame drawn ahead. Until
    /// it is heard, presses of other controls still get it (two pads hit together, a button for two
    /// effects); the same one again, and any after it is heard, wait for the next.
    func testPressesJustBeforeABarAllGetIt() throws {
        for (offset, isFrameAhead) in [(-0.035, false), (-0.1, false), (-0.035, true), (0, true), (0.05, true)] {
            let quantizer = BeatQuantizer(clock: clock, defaults: defaults)
            quantizer.setMode(.bar)
            let start = CACurrentMediaTime()
            clock.automationOffset = offset
            setClock(bpm: 120, beat: 0, at: start)
            let bar = start + 2
            var ran: [String] = []
            @discardableResult
            func press(_ key: BeatQuantizer.Key, _ name: String, at time: CFTimeInterval) -> BeatMoment {
                quantizer.settle(at: time)
                return quantizer.wait(for: key, at: time) { ran.append(name) }
            }
            // With a frame ahead: pressed early, and drawn on the bar before the other presses.
            let first = press(.master, "master", at: isFrameAhead ? bar - 0.4 : bar - 0.02)
            if isFrameAhead { XCTAssertTrue(first.hasCome(at: bar + offset + 0.004)) }
            press(.crossfader, "fader", at: bar - 0.02)
            press(.layer(UUID()), "layer", at: bar - 0.01)
            press(.preset(.master), "preset", at: bar - 0.01)
            quantizer.runIfDue(at: max(bar - 0.005, bar + offset + 0.001))
            XCTAssertEqual(ran, ["master", "fader", "layer", "preset"], "offset \(offset)")
            XCTAssertNil(quantizer.moment)
            let again = press(.master, "again", at: bar - 0.004)
            XCTAssertTrue(press(.effect(.master, UUID()), "with it", at: bar - 0.003) === again)
            quantizer.runIfDue(at: bar + 1.9 + offset)
            XCTAssertEqual(ran.count, 4, "offset \(offset)")
            quantizer.runIfDue(at: bar + 2.01 + offset)
            XCTAssertEqual(ran.suffix(2), ["again", "with it"])
            XCTAssertEqual(try XCTUnwrap(again.due), bar + 2 + offset, accuracy: 1e-6)
            // Heard already: for the bar after.
            press(.crossfader, "late", at: bar + 2.02 + max(0, offset))
            quantizer.runIfDue(at: bar + 3.9 + offset)
            XCTAssertEqual(ran.count, 6)
            quantizer.runIfDue(at: bar + 4.01 + offset)
            XCTAssertEqual(ran.last, "late")
        }
    }

    /// The button shows what it will be at once, then turns every half beat.
    func testAWaitingControlTurnsEveryHalfBeat() throws {
        quantizer.setMode(.bar)
        XCTAssertNil(quantizer.showsNext(.master))
        var changes = 0
        let subscription = quantizer.changes.sink { changes += 1 }
        quantizer.wait(for: .master) {}
        XCTAssertEqual(changes, 1)
        let pressed = CACurrentMediaTime()
        XCTAssertEqual(quantizer.showsNext(.master, at: pressed + 0.2), true)
        XCTAssertEqual(quantizer.showsNext(.master, at: pressed + 0.3), false)
        XCTAssertEqual(quantizer.showsNext(.master, at: pressed + 0.6), true)
        quantizer.runIfDue(at: pressed + 0.2)
        XCTAssertEqual(changes, 1)
        quantizer.runIfDue(at: pressed + 0.3)
        XCTAssertEqual(changes, 2)
        quantizer.runIfDue(at: pressed + 2)
        XCTAssertEqual(changes, 3)
        XCTAssertNil(quantizer.showsNext(.master))
        subscription.cancel()
    }

    func testTheButtonGoesRoundIsSavedAndOffRunsWhatWaits() {
        XCTAssertEqual(quantizer.mode, .off)
        quantizer.cycle()
        XCTAssertEqual(quantizer.mode, .beat)
        quantizer.cycle()
        XCTAssertEqual(quantizer.mode, .bar)
        // Without the BPM Clock's window it starts at Off: nothing there could turn it off.
        XCTAssertEqual(BeatQuantizer(clock: clock, defaults: defaults).mode, Ver2Features.isEnabled ? .bar : .off)
        var ran = false
        quantizer.wait(for: .master) { ran = true }
        quantizer.cycle()
        XCTAssertEqual(quantizer.mode, .off)
        XCTAssertTrue(ran)
        XCTAssertNil(quantizer.moment)
    }

    /// With a Display Timing offset below zero frames show times already gone: what waits becomes
    /// the main thread's only once those are past the moment too.
    func testANegativeDisplayOffsetHoldsBackTheMainThreadsTurn() {
        let offset = PresentationLatency.fineOffset
        defer { PresentationLatency.fineOffset = offset }
        PresentationLatency.fineOffset = 0.05
        XCTAssertEqual(BeatQuantizer.shownNow(), CACurrentMediaTime(), accuracy: 0.01)
        PresentationLatency.fineOffset = -0.1
        XCTAssertEqual(BeatQuantizer.shownNow(), CACurrentMediaTime() - 0.1, accuracy: 0.01)
        quantizer.setMode(.bar)
        var ran = false
        quantizer.wait(for: .master) { ran = true }
        quantizer.setMode(.off)
        XCTAssertTrue(ran, "Off still runs it at once")
    }

    // MARK: Master

    private func makeMaster() -> MasterOutputViewModel {
        let master = MasterOutputViewModel(quantizer: quantizer)
        master.crossfade = 0
        master.masterOpacity = 1
        return master
    }

    func testWithoutQuantizeAndAtInstantAPressActsAtOnce() {
        let master = makeMaster()
        XCTAssertEqual(master.fadeBeats, 0)
        master.pressCrossfade(to: 1)
        XCTAssertEqual(master.crossfade, 1)
        XCTAssertEqual(master.renderSnapshot(at: 0).crossfade, 1)
        master.pressMasterToggle()
        XCTAssertEqual(master.masterOpacity, 0)
        XCTAssertEqual(master.renderSnapshot(at: 0).masterOpacity, 0)
        XCTAssertEqual(master.pressLook, .init())
        XCTAssertNil(quantizer.moment)
    }

    /// Frames that show on the bar have both changes, before the main thread makes them its own.
    func testMasterChangesInTheFrameThatShowsOnTheBar() {
        let master = makeMaster()
        quantizer.setMode(.bar)
        master.pressCrossfade(to: 1)
        master.pressMasterToggle()
        XCTAssertEqual(master.pressLook, .init(crossfadeTarget: 1, masterIsOn: false), "what they will be, first")
        let before = master.renderSnapshot(at: start + 1.749)
        XCTAssertEqual(before.crossfade, 0)
        XCTAssertEqual(before.masterOpacity, 1)
        let after = master.renderSnapshot(at: start + 1.751)
        XCTAssertEqual(after.crossfade, 1)
        XCTAssertEqual(after.transitionDirection, 1)
        XCTAssertEqual(after.transitionOrigin, 0)
        XCTAssertEqual(after.masterOpacity, 0)
        XCTAssertEqual(master.renderSnapshot(at: start + 1.749).crossfade, 0, "a screen a little behind")
        XCTAssertEqual(master.crossfade, 0)
        quantizer.runIfDue(at: start + 1.76)
        XCTAssertEqual(master.crossfade, 1)
        XCTAssertEqual(master.masterOpacity, 0)
        XCTAssertEqual(master.pressLook, .init())
        XCTAssertEqual(master.renderSnapshot(at: start + 1.8).crossfade, 1)
    }

    func testAPressAgainOrAHandOnTheFaderEndsTheWait() {
        let master = makeMaster()
        quantizer.setMode(.bar)
        master.pressCrossfade(to: 1)
        master.pressCrossfade(to: 1)
        XCTAssertNil(quantizer.moment)
        XCTAssertNil(master.pressLook.crossfadeTarget)
        // At A already, A takes → B back and waits for nothing.
        master.pressCrossfade(to: 1)
        master.pressCrossfade(to: 0)
        XCTAssertNil(quantizer.moment)
        // The hand.
        master.pressCrossfade(to: 1)
        master.pressMasterToggle()
        master.crossfade = 0.3
        master.masterOpacity = 0.6
        XCTAssertNil(quantizer.moment)
        XCTAssertEqual(master.pressLook, .init())
        XCTAssertEqual(master.renderSnapshot(at: start + 2).crossfade, 0.3)
        XCTAssertEqual(master.renderSnapshot(at: start + 2).masterOpacity, 0.6)
        // On/Off again.
        master.pressMasterToggle()
        master.pressMasterToggle()
        XCTAssertNil(quantizer.moment)
        XCTAssertEqual(master.renderSnapshot(at: start + 2).masterOpacity, 0.6)
    }

    /// Frames are drawn ahead of the beat: once one has the change it stays, and the press that
    /// came too late to take it back waits for the next bar.
    func testAPressAfterTheFirstFrameWithTheChangeIsANewOne() {
        let master = makeMaster()
        let engine = FXMappingEngine(master: master, liveInputsEnabled: false)
        engine.set(FXChain([FXInstance(.invert)]), for: .master)
        let effect = master.fxChain.effects[0].id
        quantizer.setMode(.bar)
        master.pressMasterToggle()
        master.pressCrossfade(to: 1)
        engine.pressOnOff(effect, in: .master)
        XCTAssertEqual(master.renderSnapshot(at: start + 1.76).masterOpacity, 0)
        let first = quantizer.moment
        master.pressMasterToggle()
        XCTAssertFalse(quantizer.moment === first)
        XCTAssertEqual(master.masterOpacity, 0)
        XCTAssertEqual(master.crossfade, 1)
        XCTAssertFalse(master.fxChain.effects[0].enabled)
        for time in [1.77, 3.7] {
            let frame = master.renderSnapshot(at: start + time)
            XCTAssertEqual(frame.masterOpacity, 0)
            XCTAssertEqual(frame.crossfade, 1)
            XCTAssertFalse(frame.fxChain.effects[0].enabled)
        }
        XCTAssertTrue(quantizer.isWaiting(for: .master))
        XCTAssertEqual(master.renderSnapshot(at: start + 3.76).masterOpacity, 1, "the bar after")
    }

    /// → B over four beats from the bar: B exactly four beats after it, though the BPM changes.
    func testAFadeRunsFromTheBarToItsBeat() {
        let master = makeMaster()
        master.fadeBeats = 4
        quantizer.setMode(.bar)
        master.pressCrossfade(to: 1)
        XCTAssertEqual(master.renderSnapshot(at: start + 1.7).crossfade, 0)
        XCTAssertEqual(master.renderSnapshot(at: start + 1.76).crossfade, 0.005, accuracy: 1e-3)
        quantizer.runIfDue(at: start + 1.77)
        XCTAssertEqual(master.pressLook.crossfadeTarget, 1, "lit while it goes there")
        func follow(from: CFTimeInterval, to end: CFTimeInterval) {
            for time in stride(from: from, to: end, by: 1.0 / 60) {
                _ = master.renderSnapshot(at: start + time + 0.02)
                master.followFade(at: start + time)
            }
        }
        follow(from: 1.77, to: 2.75)
        XCTAssertEqual(master.renderSnapshot(at: start + 2.75).crossfade, 0.5, accuracy: 0.01)
        XCTAssertEqual(master.renderSnapshot(at: start + 2.75).transitionOrigin, 0)
        XCTAssertEqual(master.fader.value, 0.5, accuracy: 0.02)
        XCTAssertEqual(master.crossfade, 0.5, accuracy: 0.06, "a little behind, for the BPM Clock's source")
        setTempo(240, at: start + 2.77)
        follow(from: 2.77, to: 3.24)
        XCTAssertLessThan(master.renderSnapshot(at: start + 3.24).crossfade, 1)
        follow(from: 3.24, to: 3.4)
        XCTAssertEqual(master.crossfade, 1)
        XCTAssertEqual(master.fader.value, 1)
        XCTAssertNil(master.pressLook.crossfadeTarget)
        XCTAssertEqual(master.renderSnapshot(at: start + 3.4).crossfade, 1)
    }

    func testAHandOnTheFaderStopsAFadeAndItFollowsTheHand() {
        let master = makeMaster()
        master.fadeBeats = 16
        master.pressCrossfade(to: 1)
        XCTAssertEqual(master.pressLook.crossfadeTarget, 1)
        let now = CACurrentMediaTime()
        XCTAssertEqual(master.renderSnapshot(at: now + 4).crossfade, 0.5, accuracy: 0.01)
        // The other way from where it is, over all sixteen beats.
        master.pressCrossfade(to: 0)
        XCTAssertEqual(master.pressLook.crossfadeTarget, 0)
        XCTAssertGreaterThanOrEqual(master.renderSnapshot(at: now).crossfade, 0)
        master.crossfade = 0.7
        XCTAssertNil(master.pressLook.crossfadeTarget)
        XCTAssertEqual(master.renderSnapshot(at: now + 8).crossfade, 0.7)
        master.followFade(at: now + 8)
        XCTAssertEqual(master.crossfade, 0.7)
    }

    func testLayersShowAndHideOnTheBeatWithTheirDecks() throws {
        let master = makeMaster()
        players = (0..<3).map { _ in PlayerViewModel() }
        master.activate()
        PlaylistViewModel.shared.activeDecks = [1: players[0], 2: players[1], 3: players[2]]
        master.setDeckA(1)
        master.setDeckB(2)
        master.setLayersModeEnabled(true)
        let layer = try XCTUnwrap(master.regularLayer(forDeck: 3)).id
        let mixer = try XCTUnwrap(master.layerStack.nodes.first(where: \.isABMixer)).id
        let layerWasOn = try XCTUnwrap(master.layerStack.node(for: layer)).enabled
        if master.layerStack.node(for: mixer)?.enabled == false { master.setLayerEnabled(id: mixer, enabled: true) }
        quantizer.setMode(.beat)
        master.pressLayerEnabled(id: layer)
        // Without the A-B mix, decks 1 and 2 become layers of their own.
        master.pressLayerEnabled(id: mixer)
        XCTAssertEqual(master.waitingLayerLook(id: layer), !layerWasOn)
        let due = start + 0.25
        let before = master.renderSnapshot(at: due - 0.001)
        XCTAssertEqual(before.layerStack.node(for: layer)?.enabled, layerWasOn)
        XCTAssertNil(before.layerPlayers[1])
        let after = master.renderSnapshot(at: due + 0.001)
        XCTAssertEqual(after.layerStack.node(for: layer)?.enabled, !layerWasOn)
        XCTAssertTrue(after.layerPlayers[1] === players[0])
        // An edit meanwhile is not lost.
        master.setLayerOpacity(id: layer, opacity: 0.4)
        XCTAssertEqual(master.renderSnapshot(at: due + 0.001).layerStack.node(for: layer)?.opacity, 0.4)
        quantizer.runIfDue(at: due + 0.01)
        XCTAssertEqual(master.layerStack.node(for: layer)?.enabled, !layerWasOn)
        XCTAssertEqual(master.layerStack.node(for: layer)?.opacity, 0.4)
        XCTAssertTrue(master.renderSnapshot(at: due + 0.01).layerPlayers[1] === players[0])
        XCTAssertNil(master.waitingLayerLook(id: layer))

        master.pressLayerEnabled(id: layer)
        master.pressLayerEnabled(id: layer)
        XCTAssertNil(quantizer.moment)
        XCTAssertEqual(master.renderSnapshot(at: due + 9).layerStack.node(for: layer)?.enabled, !layerWasOn)
        master.deactivate()
    }

    // MARK: Effects

    private func target(_ kind: String, _ control: FXControl, scope: FXScope = .master) -> FXMappingTarget {
        FXMappingTarget(scope: scope, kindID: kind, number: 1, control: control)
    }

    /// Whether the Master chain's effects run in a frame that shows at `time`.
    private func enabled(_ master: MasterOutputViewModel, at time: CFTimeInterval) -> [Bool] {
        master.renderSnapshot(at: time).fxChain.effects.map(\.enabled)
    }

    func testAnEffectTurnsOnInTheFrameThatShowsOnTheBar() throws {
        let master = makeMaster()
        let engine = FXMappingEngine(master: master, liveInputsEnabled: false)
        let blur = FXInstance(.blur, enabled: false)
        let invert = FXInstance(.invert)
        engine.set(FXChain([blur, invert]), for: .master)
        engine.pressOnOff(blur.id, in: .master)
        XCTAssertEqual(enabled(master, at: 0), [true, true], "at once without Quantize")
        engine.pressOnOff(blur.id, in: .master)

        quantizer.setMode(.bar)
        engine.pressOnOff(blur.id, in: .master)
        engine.apply(.press(.toggle), to: target("invert", .on))
        XCTAssertEqual(engine.waitingOnLook(blur.id, in: .master), true)
        XCTAssertEqual(engine.waitingOnLook(invert.id, in: .master), false)
        XCTAssertEqual(master.fxChain.effects.map(\.enabled), [false, true])
        let due = start + 1.75
        XCTAssertEqual(enabled(master, at: due - 0.001), [false, true])
        XCTAssertEqual(enabled(master, at: due + 0.001), [true, false])
        XCTAssertEqual(enabled(master, at: due - 0.001), [false, true], "a screen a little behind")
        // A knob turned meanwhile moves both.
        engine.apply(.value(0.5), to: target("blur", .mix))
        engine.flush()
        XCTAssertEqual(master.renderSnapshot(at: due - 0.001).fxChain.effects[0].mix, 0.5)
        XCTAssertEqual(master.renderSnapshot(at: due + 0.001).fxChain.effects[0].mix, 0.5)
        var published = 0
        let subscription = engine.published.sink { _ in published += 1 }
        quantizer.runIfDue(at: due + 0.01)
        XCTAssertEqual(published, 1, "both at once")
        XCTAssertEqual(master.fxChain.effects.map(\.enabled), [true, false])
        XCTAssertEqual(master.fxChain.effects[0].mix, 0.5)
        XCTAssertNil(engine.waitingOnLook(blur.id, in: .master))
        subscription.cancel()
    }

    func testPressingAgainAndSentStatesChangeWhatWaits() throws {
        let master = makeMaster()
        let engine = FXMappingEngine(master: master, liveInputsEnabled: false)
        engine.set(FXChain([FXInstance(.invert)]), for: .master)
        let id = master.fxChain.effects[0].id
        let on = target("invert", .on)
        quantizer.setMode(.bar)
        let due = start + 1.75
        engine.pressOnOff(id, in: .master)
        engine.apply(.tap, to: on)
        XCTAssertNil(quantizer.moment, "pressed again")
        engine.apply(.nearest(1), to: on)
        XCTAssertNil(quantizer.moment, "on already")
        engine.apply(.nearest(0), to: on)
        engine.apply(.value(0), to: on)
        XCTAssertTrue(quantizer.isWaiting(for: .effect(.master, id)), "sent twice, it still waits")
        engine.apply(.value(1), to: on)
        XCTAssertNil(quantizer.moment)
        XCTAssertEqual(enabled(master, at: due + 0.001), [true])
        // The hand plays a Hold button: on and off at once.
        engine.pressOnOff(id, in: .master)
        quantizer.setMode(.off)
        XCTAssertEqual(master.fxChain.effects[0].enabled, false, "Off runs what waits")
        quantizer.setMode(.bar)
        engine.apply(.press(.hold), to: on)
        engine.flush()
        XCTAssertEqual(enabled(master, at: 0), [true])
        engine.apply(.release(.hold), to: on)
        engine.flush()
        XCTAssertEqual(enabled(master, at: 0), [false])
        XCTAssertNil(quantizer.moment)
    }

    /// A Hold button held over the bar keeps the effect on, and its release leaves what the press
    /// that waited asked for.
    func testAHoldAcrossTheBarKeepsThePressThatWaited() {
        for turnsOn in [true, false] {
            setClock(bpm: 120, beat: 0.5, at: start)
            quantizer = BeatQuantizer(clock: clock, defaults: defaults)
            let master = makeMaster()
            let engine = FXMappingEngine(master: master, liveInputsEnabled: false)
            engine.set(FXChain([FXInstance(.invert, enabled: !turnsOn)]), for: .master)
            let id = master.fxChain.effects[0].id
            let on = target("invert", .on)
            quantizer.setMode(.bar)
            engine.pressOnOff(id, in: .master)
            engine.apply(.press(.hold), to: on)
            engine.apply(.release(.hold), to: on)
            engine.flush()
            XCTAssertEqual(master.fxChain.effects[0].enabled, !turnsOn, "let go before the bar")
            XCTAssertTrue(quantizer.isWaiting(for: .effect(.master, id)))
            engine.apply(.press(.hold), to: on)
            engine.pressOnOff(id, in: .master)
            XCTAssertNil(quantizer.moment, "pressed again under the held button")
            engine.apply(.release(.hold), to: on)
            engine.flush()
            engine.pressOnOff(id, in: .master)
            engine.apply(.press(.hold), to: on)
            engine.flush()
            XCTAssertEqual(enabled(master, at: start + 1.74), [true])
            XCTAssertEqual(enabled(master, at: start + 1.76), [true])
            quantizer.runIfDue(at: start + 1.76)
            XCTAssertEqual(master.fxChain.effects[0].enabled, true)
            engine.apply(.release(.hold), to: on)
            engine.flush()
            XCTAssertEqual(master.fxChain.effects[0].enabled, turnsOn)
            quantizer.setMode(.off)
        }
    }

    func testAPresetLoadsOnTheBeatAndLeavesWithItsDeck() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-BeatQuantizeTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = FXPresetLibrary(directory: directory.appendingPathComponent("presets"))
        let autosave = FXChainAutosave(url: directory.appendingPathComponent("effect-chains.json"), delay: 60)
        let master = makeMaster()
        let player = PlayerViewModel()
        players = [player]
        let engine = FXMappingEngine(master: master, liveInputsEnabled: false, presets: library, autosave: autosave)
        engine.updateDecks([1: player])
        let wash = try library.save(named: "Wash", chain: FXChain([FXInstance(.blur)]))
        let dark = try library.save(named: "Dark", chain: FXChain([FXInstance(.invert), FXInstance(.glow)]))
        XCTAssertTrue(engine.pressPreset(dark.id, into: .deck(1)))

        quantizer.setMode(.beat)
        XCTAssertFalse(engine.pressPreset(wash.id, into: .deck(1)))
        XCTAssertEqual(engine.waitingPreset(in: .deck(1))?.preset.id, wash.id)
        XCTAssertEqual(engine.currentPreset(for: .deck(1))?.id, dark.id)
        XCTAssertEqual(player.fxChain.effects.count, 2)
        engine.pressPreset(wash.id, into: .deck(1), isPress: false)
        XCTAssertNotNil(quantizer.moment, "a repeated OSC message keeps it")
        quantizer.runIfDue(at: start + 0.26)
        XCTAssertEqual(player.fxChain.effects.map(\.kindID), ["blur"])
        XCTAssertEqual(engine.currentPreset(for: .deck(1))?.id, wash.id)
        XCTAssertFalse(engine.isEdited(.deck(1)))
        XCTAssertNil(engine.waitingPreset(in: .deck(1)))

        engine.pressPreset(dark.id, into: .deck(1))
        engine.pressPreset(dark.id, into: .deck(1))
        XCTAssertNil(quantizer.moment, "chosen again")
        engine.pressPreset(dark.id, into: .deck(1))
        engine.deletePreset(dark.id)
        XCTAssertNil(quantizer.moment, "deleted")
        engine.pressPreset(wash.id, into: .deck(1))
        engine.pressOnOff(player.fxChain.effects[0].id, in: .deck(1))
        engine.updateDecks([:])
        XCTAssertNil(quantizer.moment, "its deck closed")
        FXStorage.flush()
    }

    func testTheEffectsWindowShowsWhatWaits() throws {
        let master = makeMaster()
        let model = EffectsViewModel(master: master)
        let view = EffectsWindowView(model: model)
        model.add(.invert)
        let row = try XCTUnwrap(view.rows.first)
        XCTAssertEqual(row.enabled.title, "ON")
        quantizer.setMode(.bar)
        row.enabled.onPress()
        XCTAssertEqual(row.enabled.title, "OFF", "what it will be shows at once")
        XCTAssertTrue(row.isOn)
        XCTAssertTrue(master.fxChain.effects[0].enabled)
        row.enabled.onPress()
        XCTAssertEqual(row.enabled.title, "ON", "taken back")
        row.enabled.onPress()
        quantizer.runIfDue(at: start + 1.76)
        view.showChainValuesIfPending()
        XCTAssertEqual(row.enabled.title, "OFF")
        XCTAssertFalse(row.isOn)
    }
}
