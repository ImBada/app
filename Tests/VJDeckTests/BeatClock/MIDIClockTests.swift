import Combine
import CoreMIDI
import os
import XCTest

final class MIDIClockStreamTests: XCTestCase {
    private typealias Place = MIDIClockStream.Place
    private typealias Event = MIDIClockStream.Event

    /// The events from 0 to `end`, asked for as the sender does: every 20 ms, 50 ms ahead.
    private func run(from start: Double = 0, to end: Double, stream: inout MIDIClockStream,
                     clock: (Double) -> Place) -> [Event] {
        run(from: start, to: end, stream: &stream) { _, time in clock(time) }
    }

    /// `clock` is asked at a moment (its first value) for the place at a time (its second), as a
    /// deck is: it can't tell what will be pressed in between.
    private func run(from start: Double = 0, to end: Double, stream: inout MIDIClockStream,
                     askedClock clock: (Double, Double) -> Place) -> [Event] {
        var events: [Event] = []
        for step in 0..<Int((end - start) / 0.02) {
            let now = start + Double(step) * 0.02
            events += stream.advance(from: now, through: now + 0.05) { clock(now, $0) }
        }
        return events
    }

    private func run(to end: Double, clock: (Double) -> Place) -> [Event] {
        var stream = MIDIClockStream()
        return run(to: end, stream: &stream, clock: clock)
    }

    private func times(_ message: MIDIClockStream.Message, in events: [Event]) -> [Double] {
        events.filter { $0.message == message }.map(\.time)
    }

    private func gaps(_ times: [Double]) -> [Double] {
        zip(times.dropFirst(), times).map { $0 - $1 }
    }

    /// The first tick after each Start: what the receiver takes for bar 1, beat 1.
    private func downbeats(in events: [Event]) -> [Double] {
        events.indices.filter { events[$0].message == .start }.map { events[$0 + 1].time }
    }

    func testTicksRunAtTheTempoAndStartComesOnTheBar() {
        // 120 BPM, picked up at beat 1.3: the next bar line is 2.7 beats on.
        let events = run(to: 10) { Place(beats: 1.3 + $0 * 2, bpm: 120, source: 0) }
        let starts = downbeats(in: events)
        XCTAssertEqual(starts.count, 1)
        XCTAssertEqual(starts[0], 1.35, accuracy: 1e-6)
        XCTAssertTrue(times(.stop, in: events).isEmpty)
        for gap in gaps(times(.tick, in: events)) { XCTAssertEqual(gap, 0.5 / 24, accuracy: 1e-6) }
        // Tick n after Start is on the beat's nth 24th.
        let ticks = times(.tick, in: events).filter { $0 >= starts[0] - 1e-6 }
        XCTAssertEqual(ticks[24 * 8], starts[0] + 4, accuracy: 1e-6)
        // In order, Start just before its tick.
        XCTAssertEqual(events.map(\.time), events.map(\.time).sorted())
    }

    func testATempoChangeCarriesOnWithoutAnotherStart() {
        // 120 BPM, 126 from 5 s on.
        let events = run(to: 20) { time in
            time < 5 ? Place(beats: time * 2, bpm: 120, source: 0)
                : Place(beats: 10 + (time - 5) * 2.1, bpm: 126, source: 1)
        }
        XCTAssertEqual(times(.start, in: events).count, 1)
        let ticks = times(.tick, in: events)
        XCTAssertEqual(gaps(ticks).last!, 60 / 126.0 / 24, accuracy: 1e-5)
    }

    func testANudgeIsFollowedWithoutAnotherStart() {
        // Held 3 s from 5 s on; the BPM the clock gives leaves it out. From Settings' least to
        // more than a jog wheel's most. (At its most, 2x, the 50 ms of ticks already sent can be
        // too far behind.)
        for bpm in [120.0, 174] {
            for rate in [0.5, 0.8, 1.2, 1.35, 1.5] {
                let clock: (Double) -> Place = { time in
                    let nudged = min(max(time - 5, 0), 3)
                    return Place(beats: (time + nudged * (rate - 1)) * bpm / 60, bpm: bpm, source: 0)
                }
                var stream = MIDIClockStream()
                let events = run(to: 20, stream: &stream) { now, time in
                    let speed = now >= 5 && now < 8 ? rate : 1
                    return Place(beats: clock(now).beats + (time - now) * speed * bpm / 60, bpm: bpm, source: 0)
                }
                XCTAssertEqual(times(.start, in: events).count, 1, "\(bpm) at \(rate)")
                // Every tick since Start is still where the clock is.
                let start = downbeats(in: events)[0]
                let ticks = times(.tick, in: events).filter { $0 >= start - 1e-6 }
                for (index, time) in ticks.enumerated() {
                    let beats = clock(time).beats - clock(start).beats
                    XCTAssertEqual(beats, Double(index) / 24, accuracy: 0.26, "\(bpm) at \(rate), \(time)")
                }
                XCTAssertEqual(clock(ticks.last!).beats - clock(start).beats, Double(ticks.count - 1) / 24, accuracy: 0.005)
            }
        }
    }

    func testAPartOfTheTrackAtAnotherTempoIsFollowed() {
        // The grid's one BPM is 128; from 10 s on the beats come at 112, as in a mix.
        let events = run(to: 60) { time in
            Place(beats: time < 10 ? time * 128 / 60 : 10 * 128 / 60 + (time - 10) * 112 / 60, bpm: 128, source: 0)
        }
        XCTAssertEqual(times(.start, in: events).count, 1)
        XCTAssertEqual(gaps(times(.tick, in: events)).last!, 60 / 112.0 / 24, accuracy: 1e-5)
    }

    func testABPMThatChangesWithTheTrackIsTakenAtOnce() {
        // As a deck gives it: the BPM changes along with the beats.
        let events = run(to: 30) { time in
            time < 10 ? Place(beats: time * 128 / 60, bpm: 128, source: 0)
                : Place(beats: 10 * 128 / 60 + (time - 10) * 85 / 60, bpm: 85, source: 0)
        }
        XCTAssertEqual(times(.start, in: events).count, 1)
        assertTempo(events.filter { $0.time > 10.1 }, bpm: 85, within: 0.02, "slower part")
    }

    func testUnevenReadingsHardlyShowInTheTicks() {
        // A web tab's place, off by up to 5 ms either way at each report, five a second.
        var stream = MIDIClockStream()
        let events = run(to: 30, stream: &stream) { now, time in
            let off = 0.005 * sin((now * 5).rounded(.down) * 12.9898)
            return Place(beats: (time + off) * 2, bpm: 120, source: 0)
        }
        XCTAssertEqual(times(.start, in: events).count, 1)
        assertTempo(events, bpm: 120, within: 0.02, "corrections")
    }

    func testAPlaceThatMovesInStepsDoesNotSpeedTheTicksUp() {
        // A platter turned by hand, 1.2x forward or back and forth, read where the hand last put
        // it whatever the time asked for; and a deck without its sound, by 30 fps pictures.
        let turns: [(String, (Double) -> Double)] = [
            ("forward", { time in time + min(max(time - 5, 0), 2) * 0.2 }),
            ("back and forth", { time in time + (time > 5 && time < 7 ? 0.1 * sin((time - 5) * 2 * .pi) : 0) }),
        ]
        for bpm in [120.0, 128, 174] {
            for (name, seconds) in turns {
                var stream = MIDIClockStream()
                let events = run(to: 15, stream: &stream) { now, time in
                    let held = now >= 5 && now < 7
                    let at = held ? seconds(now) : seconds(now) + (time - now)
                    return Place(beats: at * bpm / 60, bpm: bpm, source: 0)
                }
                assertTempo(events, bpm: bpm, within: 0.11, name)
            }
            var stream = MIDIClockStream()
            let events = run(to: 40, stream: &stream) { now, _ in
                Place(beats: (now * 30).rounded(.down) / 30 * bpm / 60, bpm: bpm, source: 0)
            }
            // Its place can be too rough to find a bar line in: then only the ticks go out.
            XCTAssertLessThanOrEqual(times(.start, in: events).count, 1, "\(bpm)")
            assertTempo(events, bpm: bpm, within: 0.11, "no sound")
        }
    }

    func testAScratchRightAfterANudgeDoesNotRunOnAtItsSpeed() {
        // Nudged for a second, then the platter turned to and fro for two: no normal speed between.
        for (bpm, rate) in [(120.0, 1.2), (174, 1.35), (128, 0.8)] {
            var stream = MIDIClockStream()
            let events = run(to: 15, stream: &stream) { now, time in
                let nudged = min(max(now - 5, 0), 1) * (rate - 1)
                let held = now >= 6 && now < 8
                let turned = held ? 0.05 * sin((now - 6) * 2 * .pi) : 0
                let on = held ? 0 : (time - now) * (now >= 5 && now < 6 ? rate : 1)
                return Place(beats: (now + nudged + turned + on) * bpm / 60, bpm: bpm, source: 0)
            }
            XCTAssertEqual(times(.start, in: events).count, 1, "\(bpm)")
            // Once the ticks sent ahead and the speed's few are past.
            assertTempo(events.filter { $0.time > 6.4 && $0.time < 8 }, bpm: bpm, within: 0.12, "scratch")
        }
    }

    /// No quarter beat of ticks is further from `bpm` than this share. One where Start realigned
    /// the ticks is left out.
    private func assertTempo(_ events: [Event], bpm: Double, within share: Double, _ name: String,
                             line: UInt = #line) {
        let starts = downbeats(in: events)
        let ticks = times(.tick, in: events)
        for (first, last) in zip(ticks, ticks.dropFirst(6)) where !starts.contains(where: { $0 > first && $0 <= last }) {
            XCTAssertEqual(60 / ((last - first) * 4), bpm, accuracy: bpm * share, "\(name) at \(bpm), \(first)", line: line)
        }
    }

    func testAVerySlowClockKeepsRunning() {
        let events = run(to: 120) { Place(beats: $0 / 5, bpm: 12, source: 0) }
        XCTAssertEqual(times(.start, in: events).count, 1)
        XCTAssertTrue(times(.stop, in: events).isEmpty)
    }

    func testAGridThatDoesNotKeepItsBPMIsFollowed() {
        // The deck runs 3% faster than its BPM says.
        let events = run(to: 30) { Place(beats: $0 * 2.06, bpm: 120, source: 0) }
        XCTAssertEqual(times(.start, in: events).count, 1)
        let last = times(.tick, in: events).last!
        let beat = last * 2.06 * 24
        // Within a tenth of a beat.
        XCTAssertEqual(beat, beat.rounded(), accuracy: 0.5)
        let ticksSent = Double(times(.tick, in: events).filter { $0 > times(.start, in: events)[0] }.count - 1)
        let startBeat = downbeats(in: events)[0] * 2.06
        XCTAssertEqual(ticksSent / 24, last * 2.06 - startBeat, accuracy: 0.1)
    }

    func testAnotherDeckStartsTheReceiverAgainOnItsNextBar() {
        // At 5 s another deck, half a beat off and on another beat of the bar, at 128 BPM.
        let change = 5.0
        let events = run(to: 15) { time in
            time < change ? Place(beats: time * 2, bpm: 120, source: 0)
                : Place(beats: 101.5 + (time - change) * 128 / 60, bpm: 128, source: 1)
        }
        let starts = downbeats(in: events)
        XCTAssertEqual(starts.count, 2)
        // Its beat 104 is 2.5 beats on.
        XCTAssertEqual(starts[1], change + 2.5 * 60 / 128, accuracy: 1e-6)
        // A running receiver is stopped first, right before.
        let stops = times(.stop, in: events)
        XCTAssertEqual(stops.count, 1)
        XCTAssertLessThan(stops[0], times(.start, in: events)[1])
        XCTAssertGreaterThan(stops[0], starts[1] - 0.005)
        // No two ticks run into each other and none is missing.
        for gap in gaps(times(.tick, in: events)) {
            XCTAssertGreaterThan(gap, 0.39 * 60 / 128 / 24)
            XCTAssertLessThan(gap, 1.6 * 0.5 / 24)
        }
    }

    func testAnotherDeckOnTheSameBeatNeedsNoStart() {
        let events = run(to: 15) { time in
            time < 5 ? Place(beats: time * 2, bpm: 120, source: 0)
                : Place(beats: 90.05 + (time - 5) * 2, bpm: 120, source: 1)
        }
        XCTAssertEqual(times(.start, in: events).count, 1)
    }

    /// 120 BPM up to `loopFrom` seconds, then a loop of `beats` from there until `loopUntil`.
    private func looping(from: Double, until: Double, beats: Double) -> (Double) -> Place {
        { time in
            let beat = time * 2
            guard time >= from else { return Place(beats: beat, bpm: 120, source: 0) }
            let into = min(time, until) * 2 - from * 2
            let looped = from * 2 + into.truncatingRemainder(dividingBy: beats)
            return Place(beats: looped + max(0, time - until) * 2, bpm: 120, source: 0)
        }
    }

    func testALoopOfWholeBarsNeedsNoStart() {
        let events = run(to: 30, clock: looping(from: 4, until: 20, beats: 8))
        XCTAssertEqual(times(.start, in: events).count, 1)
        for gap in gaps(times(.tick, in: events)) { XCTAssertEqual(gap, 0.5 / 24, accuracy: 1e-4) }
    }

    func testAShortLoopKeepsTheTicksAndStartsAgainAfterIt() {
        // One beat, thirteen times: the bar is one beat off after it.
        for (length, until) in [(1.0, 10.5), (0.5, 10.25)] {
            let events = run(to: 20, clock: looping(from: 4, until: until, beats: length))
            let starts = downbeats(in: events)
            XCTAssertEqual(starts.count, 2, "\(length)")
            // Not while it loops, and on a bar line of the track.
            XCTAssertGreaterThan(starts[1], until)
            let beat = looping(from: 4, until: until, beats: length)(starts[1]).beats
            XCTAssertEqual(beat, (beat / 4).rounded() * 4, accuracy: 0.01)
            let looped = times(.tick, in: events).filter { $0 > 4 && $0 < until }
            for gap in gaps(looped) { XCTAssertEqual(gap, 0.5 / 24, accuracy: 0.05 * 0.5 / 24) }
        }
    }

    func testBackwardsTheTicksRunOnForwards() {
        let events = run(to: 20) { time in
            time < 5 ? Place(beats: 40 + time * 2, bpm: 120, source: 0)
                : Place(beats: 50 - (time - 5) * 2, bpm: 120, source: 0)
        }
        XCTAssertEqual(times(.start, in: events).count, 1)
        for gap in gaps(times(.tick, in: events)) { XCTAssertEqual(gap, 0.5 / 24, accuracy: 0.11 * 0.5 / 24) }
    }

    func testStartAskedForInAShortLoopComesOnABeat() {
        // Beat 2 of a bar over and over: no bar line ever comes.
        var stream = MIDIClockStream()
        let events = run(to: 10, stream: &stream) { Place(beats: 1.5 + ($0 * 2).truncatingRemainder(dividingBy: 1), bpm: 120, source: 0) }
        let starts = downbeats(in: events)
        XCTAssertEqual(starts.count, 1)
        XCTAssertLessThan(starts[0], 5)
        XCTAssertEqual((starts[0] * 2 + 0.5).truncatingRemainder(dividingBy: 1), 0, accuracy: 0.02)
    }

    func testResyncStartsAgainEvenOnTheBeat() {
        var stream = MIDIClockStream()
        let clock: (Double) -> Place = { Place(beats: $0 * 2, bpm: 120, source: 0) }
        _ = run(to: 5, stream: &stream, clock: clock)
        stream.requestStart()
        let events = run(from: 5, to: 10, stream: &stream, clock: clock)
        XCTAssertEqual(downbeats(in: events).count, 1)
        XCTAssertEqual(downbeats(in: events)[0], 6, accuracy: 1e-6)
        XCTAssertEqual(times(.stop, in: events).count, 1)
    }

    func testStopComesAfterEveryTickGiven() {
        var stream = MIDIClockStream()
        let clock: (Double) -> Place = { Place(beats: $0 * 2, bpm: 120, source: 0) }
        // Turned off before Start: nothing to stop.
        _ = run(to: 1, stream: &stream) { Place(beats: 0.1 + $0 * 2, bpm: 120, source: 0) }
        XCTAssertTrue(stream.stop(at: 1).isEmpty)
        let events = run(to: 5, stream: &stream, clock: clock)
        let stop = stream.stop(at: 5)
        XCTAssertEqual(stop.map(\.message), [.stop])
        XCTAssertGreaterThan(stop[0].time, events.last!.time)
    }

    func testAfterTheMacSleptTheMissedTicksAreLeftOut() {
        var stream = MIDIClockStream()
        let clock: (Double) -> Place = { Place(beats: $0 * 2, bpm: 120, source: 0) }
        _ = run(to: 5, stream: &stream, clock: clock)
        let events = stream.advance(from: 60, through: 60.04, clock: clock)
        XCTAssertLessThanOrEqual(events.count, 6)
        XCTAssertTrue(events.allSatisfy { $0.time >= 59.99 })
    }

    func testBrokenTemposDoNotStopOrFloodIt() {
        for bpm in [0, -120, Double.nan, .infinity, 1e9] {
            let events = run(to: 2) { Place(beats: $0 * 2, bpm: bpm, source: 0) }
            XCTAssertLessThan(events.count, 3000)
        }
    }

    func testEventListsHoldEveryMessageAtItsTime() {
        let events = (0..<40).map { Event(time: 100 + Double($0) * 0.02, message: $0 == 0 ? .start : .tick) }
        var words: [UInt32] = [], stamps: [UInt64] = []
        MIDIService.withClockEventList(events) { list in
            for packet in list.unsafeSequence() {
                for word in MIDIEventPacket.WordCollection(packet) {
                    words.append(word)
                    stamps.append(packet.pointee.timeStamp)
                }
            }
        }
        XCTAssertEqual(words, [0x10FA_0000] + Array(repeating: 0x10F8_0000, count: 39))
        XCTAssertEqual(stamps, stamps.sorted())
        XCTAssertEqual(Set(stamps).count, 40)
    }
}

@MainActor
final class MIDIClockOutputTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let name = "MIDIClockOutputTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    func testItSendsFromTheStartAndStopsTheReceiver() throws {
        let sent = OSAllocatedUnfairLock<[MIDIClockStream.Event]>(initialState: [])
        let now = CACurrentMediaTime()
        let clock = BeatClock(now: now)
        // The first bar line is 0.2 s away.
        clock.setSource(.free(BeatTimeline(bpm: 150, anchorTime: now, beatAtAnchor: 3.5)))
        let output = MIDIClockOutput(clock: clock, defaults: makeDefaults()) { events in
            sent.withLock { $0 += events }
        }
        XCTAssertTrue(output.isOn)
        let started = expectation(description: "Start and a beat of ticks")
        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            let events = sent.withLock { $0 }
            guard let start = events.firstIndex(where: { $0.message == .start }), events.count > start + 24 else { return }
            timer.invalidate()
            started.fulfill()
        }
        defer { poll.invalidate() }
        wait(for: [started], timeout: 10)
        output.setOn(false)
        let events = sent.withLock { $0 }
        XCTAssertEqual(events.last?.message, .stop)
        XCTAssertEqual(events.map(\.time), events.map(\.time).sorted())
        let start = try XCTUnwrap(events.firstIndex { $0.message == .start })
        // On a bar line: beat 4, or a later one if the queue got going late.
        let beat = clock.reading(at: events[start + 1].time).beats
        XCTAssertEqual(beat, max(4, (beat / 4).rounded() * 4), accuracy: 0.001)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(sent.withLock { $0.count }, events.count)
    }

    /// Its own offset comes on top of automation's, so receivers move with VJDeck's effects.
    func testTheTicksMoveWithAutomationAndTheirOwnOffset() throws {
        let sent = OSAllocatedUnfairLock<[MIDIClockStream.Event]>(initialState: [])
        let now = CACurrentMediaTime()
        let clock = BeatClock(now: now, automationOffset: -0.02)
        clock.setSource(.free(BeatTimeline(bpm: 150, anchorTime: now, beatAtAnchor: 3)))
        let defaults = makeDefaults()
        defaults.set(-0.03, forKey: MIDIClockOutput.offsetKey)
        let started = expectation(description: "Start and its tick")
        started.assertForOverFulfill = false
        let output = MIDIClockOutput(clock: clock, defaults: defaults) { events in
            let isDone = sent.withLock { all in
                all += events
                return all.firstIndex { $0.message == .start }.map { all.count > $0 + 1 } ?? false
            }
            if isDone { started.fulfill() }
        }
        wait(for: [started], timeout: 10)
        output.setOn(false)
        let events = sent.withLock { $0 }
        let start = try XCTUnwrap(events.firstIndex { $0.message == .start })
        let beat = clock.reading(at: events[start + 1].time + 0.05).beats
        XCTAssertEqual(beat, max(4, (beat / 4).rounded() * 4), accuracy: 0.001)
    }

    func testOffAndTheOffsetAreKept() {
        let defaults = makeDefaults()
        let clock = BeatClock()
        let output = MIDIClockOutput(clock: clock, defaults: defaults) { _ in }
        output.setOffset(-0.5)
        XCTAssertEqual(output.offset, -0.1)
        output.setOffset(-0.025)
        // Quitting stops the receivers but not the setting.
        output.stopForTermination()
        let next = MIDIClockOutput(clock: clock, defaults: defaults) { _ in }
        XCTAssertTrue(next.isOn)
        XCTAssertEqual(next.offset, -0.025)
        next.setOn(false)
        XCTAssertFalse(MIDIClockOutput(clock: clock, defaults: defaults) { _ in }.isOn)
    }
}
