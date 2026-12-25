import Combine
import XCTest

/// A deck playing at a fixed rate from `startTime`, for the clock's deck readers.
private final class FakeDeckReader: BeatClockDeckReader, @unchecked Sendable {
    var startTime: CFTimeInterval
    var startSeconds: Double
    var rate: Double
    var isPlaying = true
    var hasMedia = true
    /// A loop from 0: the place wraps back at its end.
    var loopLength: Double?
    private(set) var askedTimes: [CFTimeInterval] = []

    init(startTime: CFTimeInterval, startSeconds: Double = 0, rate: Double = 1) {
        self.startTime = startTime
        self.startSeconds = startSeconds
        self.rate = rate
    }

    func pause(at time: CFTimeInterval) {
        isPlaying = false
    }

    func playbackSeconds(at time: CFTimeInterval, ahead: Double) -> Double? {
        askedTimes.append(time)
        guard hasMedia, isPlaying else { return nil }
        let seconds = startSeconds + (time + ahead - startTime) * rate
        return loopLength.map { seconds.truncatingRemainder(dividingBy: $0) } ?? seconds
    }

    func tempo() -> Double { rate }
    func speed() -> Double { rate }
}

/// Beats every half second from 0 (120 BPM), a bar every four beats.
private func evenMap(beats: Int = 64, bpm: Double = 120) -> BeatMap {
    let interval = 60 / bpm
    let times = (0..<beats).map { Double($0) * interval }
    return BeatMap(beats: times, startsBar: times.indices.map { $0 % 4 == 0 }, tempos: BeatTempos(bpm: bpm))!
}

final class BeatClockTests: XCTestCase {
    // MARK: Beat map

    func testBeatNumbersPutEveryBarOnAMultipleOfFour() throws {
        let times = (0..<20).map { 1.0 + 0.5 * Double($0) }
        // A pickup of two beats, a bar of four, one of three, one of five, then fours.
        let bars: Set<Int> = [2, 6, 9, 14, 18]
        let map = try XCTUnwrap(BeatMap(beats: times, startsBar: times.indices.map(bars.contains),
                                        tempos: BeatTempos(bpm: 120)))
        XCTAssertEqual(map.numbers, [-2, -1, 0, 1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 16, 17, 18, 19, 20, 21])
        // Halfway from the first bar's first beat to its second.
        XCTAssertEqual(map.position(atSeconds: 2.25), 0.5, accuracy: 1e-9)
        // Before the first beat and after the last, the count carries on at the usual interval.
        XCTAssertEqual(map.position(atSeconds: 0.5), -3, accuracy: 1e-9)
        XCTAssertEqual(map.position(atSeconds: 10.75), 21.5, accuracy: 1e-9)
        // On a beat exactly, its own number.
        XCTAssertEqual(map.position(atSeconds: 5.5), 8, accuracy: 1e-9)
    }

    func testBeatsWithoutBarsCountFromTheFirstBeat() throws {
        let map = try XCTUnwrap(BeatMap(beats: [0.3, 0.8, 1.3], startsBar: [false, false, false],
                                        tempos: BeatTempos(bpm: 120)))
        XCTAssertEqual(map.numbers, [0, 1, 2])
        XCTAssertEqual(map.position(atSeconds: 1.05), 1.5, accuracy: 1e-9)
    }

    func testBeatMapComesFromTheGridsBeatsWithoutBarsOnNoBeat() throws {
        // The bar at 2.27 misses every beat: the strip draws it as a line, the clock skips it.
        let grid = try XCTUnwrap(BeatGrid(bpm: 120, beats: [0, 0.5, 1, 1.5, 2, 2.5, 3], bars: [0, 2, 2.27]))
        XCTAssertEqual(grid.times.count, 8)
        XCTAssertEqual(grid.beats, [0, 0.5, 1, 1.5, 2, 2.5, 3])
        XCTAssertEqual(grid.beatStartsBar, [true, false, false, false, true, false, false])
        let map = try XCTUnwrap(BeatMap(grid))
        XCTAssertEqual(map.numbers, [0, 1, 2, 3, 4, 5, 6])
        XCTAssertNil(BeatMap(beats: [1], startsBar: [true], tempos: BeatTempos(bpm: 120)))
    }

    func testTheBPMChangesWithTheTrackAndHoldKeepsIt() throws {
        // 120 BPM for 32 beats, 16 s, then 90.
        let beats = BeatTemposTests.beats([(120, 32), (90, 32)])
        let bars = stride(from: 0, to: beats.count, by: 4).map { beats[$0] }
        let map = try XCTUnwrap(BeatGrid(bpm: 110, beats: beats, bars: bars).flatMap(BeatMap.init))
        let reader = FakeDeckReader(startTime: 0, rate: 1.1)
        let clock = BeatClock(now: 0)
        clock.setSource(.deck(BeatClockDeckFollow(deck: 1, reader: reader, map: map, multiplier: 2, barShift: 0,
                                                  fallback: BeatTimeline(bpm: 100, anchorTime: 0, beatAtAnchor: 0))))
        XCTAssertEqual(clock.reading(at: 14).bpm, 120 * 1.1 * 2, accuracy: 1e-6)
        XCTAssertEqual(clock.reading(at: 15).bpm, 90 * 1.1 * 2, accuracy: 1e-6)
        // The beats run at the BPM shown, also past the last one.
        for time in [2.0, 20, 60] {
            let reading = clock.reading(at: time)
            XCTAssertEqual((clock.reading(at: time + 0.01).beats - reading.beats) * 6000, reading.bpm, accuracy: 1e-3)
        }
        reader.pause(at: 60)
        XCTAssertEqual(clock.freeze(at: 60).bpm, 90 * 1.1 * 2, accuracy: 1e-6)

        // Picked in the slower part before it moves (a web tab that still loads there).
        let loading = FakeDeckReader(startTime: 0)
        loading.hasMedia = false
        let start = BeatTimeline(bpm: 100, anchorTime: 0, beatAtAnchor: 0)
        let follow = BeatClockDeckFollow(deck: 1, reader: loading, map: map, multiplier: 1, barShift: 0,
                                         fallback: start, startSeconds: 20)
        clock.setSource(.deck(follow.with(multiplier: 2)))
        XCTAssertEqual(clock.reading(at: 1).bpm, 180, accuracy: 1e-6)
    }

    // MARK: Free-running

    func testTimelineKeepsItsBeatWhenTheBPMChanges() {
        let timeline = BeatTimeline(bpm: 120, anchorTime: 10, beatAtAnchor: 4)
        XCTAssertEqual(timeline.beats(at: 11), 6, accuracy: 1e-9)
        let faster = timeline.withBPM(180, at: 11)
        XCTAssertEqual(faster.beats(at: 11), 6, accuracy: 1e-9)
        XCTAssertEqual(faster.beats(at: 12), 9, accuracy: 1e-9)
    }

    func testTapTempoAveragesRecentTapsAndStartsAgainAfterAPause() {
        var taps = BeatTapTempo()
        XCTAssertNil(taps.tap(at: 100))
        XCTAssertEqual(taps.tap(at: 100.5) ?? 0, 120, accuracy: 1e-9)
        XCTAssertEqual(taps.tap(at: 101.0) ?? 0, 120, accuracy: 1e-9)
        XCTAssertEqual(taps.tap(at: 101.52) ?? 0, 60 / (1.52 / 3), accuracy: 1e-9)
        // More than two seconds since the last tap: a new count.
        XCTAssertNil(taps.tap(at: 104))
        XCTAssertEqual(taps.count, 1)
        // Out of range, held to it.
        XCTAssertEqual(taps.tap(at: 104.1) ?? 0, BeatTapTempo.bpmRange.upperBound)
        // Only the latest taps count.
        var many = BeatTapTempo()
        for index in 0..<20 { _ = many.tap(at: Double(index) * 0.5) }
        XCTAssertEqual(many.count, BeatTapTempo.maximumTaps)
    }

    func testAReadingAheadRunsTheBeatOnAtItsBPM() {
        let clock = BeatClock(now: 0)
        XCTAssertEqual(clock.reading(at: 1).beats, 2, accuracy: 1e-9)
        XCTAssertEqual(clock.reading(at: 1, ahead: 0.25).beats, 2.5, accuracy: 1e-9)
        XCTAssertEqual(clock.reading(at: 1, ahead: 0.25).bpm, 120, accuracy: 1e-9)

        // A deck is asked, at the frame's target, where it is heard the lead later.
        let reader = FakeDeckReader(startTime: 0, startSeconds: 10, rate: 1.05)
        clock.setSource(.deck(BeatClockDeckFollow(deck: 1, reader: reader, map: evenMap(), multiplier: 1,
                                                  barShift: 0, fallback: BeatTimeline(bpm: 120, anchorTime: 0,
                                                                                      beatAtAnchor: 0))))
        XCTAssertEqual(clock.reading(at: 2, ahead: -0.25).beats, 24.2 - 0.25 * 126 / 60, accuracy: 1e-9)
        XCTAssertEqual(Set(reader.askedTimes), [2])
    }

    func testAReadingAheadWrapsWithTheDecksLoop() {
        let clock = BeatClock(now: 0)
        // A 2 s loop at 120 BPM: four beats, then back to beat 0.
        let reader = FakeDeckReader(startTime: 0)
        reader.loopLength = 2
        clock.setSource(.deck(BeatClockDeckFollow(deck: 1, reader: reader, map: evenMap(), multiplier: 1,
                                                  barShift: 0, fallback: BeatTimeline(bpm: 120, anchorTime: 0,
                                                                                      beatAtAnchor: 0))))
        XCTAssertEqual(clock.reading(at: 1.98, ahead: 0.04).beats, 0.04, accuracy: 1e-9)
        XCTAssertEqual(BeatClockBeatState(beats: clock.reading(at: 1.98, ahead: 0.04).beats).cell, 0)
    }

    func testHoldRunsOnFromTheBeatHeardNotOneReadAheadPastALoop() {
        let clock = BeatClock(now: 0)
        // A 1.75 s loop at 120 BPM: three and a half beats, so a wrap moves the bar's phase.
        let reader = FakeDeckReader(startTime: 0)
        reader.loopLength = 1.75
        clock.setSource(.deck(BeatClockDeckFollow(deck: 1, reader: reader, map: evenMap(), multiplier: 1,
                                                  barShift: 0, fallback: BeatTimeline(bpm: 120, anchorTime: 0,
                                                                                      beatAtAnchor: 0))))
        // Drawn ahead past the wrap, then paused before the deck gets there.
        XCTAssertEqual(clock.reading(at: 1.73, ahead: 0.04).beats, 0.04, accuracy: 1e-9)
        reader.pause(at: 1.73)
        clock.freeze(at: 1.73)
        XCTAssertEqual(clock.reading(at: 1.73).beats, 3.46, accuracy: 1e-9)
        XCTAssertEqual(clock.reading(at: 2.73).beats, 5.46, accuracy: 1e-9)
    }

    func testTheBeatStateNamesTheBarBeatAndSixteenth() {
        let first = BeatClockBeatState(beats: 0)
        XCTAssertEqual(first.position, "1 : 1 : 1")
        XCTAssertEqual(first.cell, 0)
        let later = BeatClockBeatState(beats: 21.8)
        XCTAssertEqual(later.position, "6 : 2 : 4")
        XCTAssertEqual(later.cell, 5)
        XCTAssertEqual(later.fraction, 0.8, accuracy: 1e-9)
        // Before beat 1 (a pickup), counted back from bar 1.
        let pickup = BeatClockBeatState(beats: -0.5)
        XCTAssertEqual(pickup.position, "0 : 4 : 3")
        XCTAssertEqual(pickup.cell, 15)
        XCTAssertEqual(BeatClockBeatState(beats: .nan).position, "1 : 1 : 1")
    }

    func testTheBeatIsRedrawnWhenItsPieMovesTwoDegreesOrStartsOver() {
        let drawn = BeatClockBeatState(beats: 4.5)
        XCTAssertTrue(BeatClockBeatState(beats: 4.504).looksLike(drawn))
        XCTAssertFalse(BeatClockBeatState(beats: 4.51).looksLike(drawn))
        XCTAssertFalse(BeatClockBeatState(beats: 4.499).looksLike(drawn))
        XCTAssertFalse(BeatClockBeatState(beats: 5.0).looksLike(BeatClockBeatState(beats: 4.999)))
    }

    // MARK: Following a deck

    func testFollowingADeckCountsItsGridAndBPMAtItsRate() {
        let clock = BeatClock(now: 0)
        let reader = FakeDeckReader(startTime: 0, startSeconds: 10, rate: 1.05)
        let follow = BeatClockDeckFollow(deck: 1, reader: reader, map: evenMap(), multiplier: 1, barShift: 0,
                                         fallback: BeatTimeline(bpm: 120, anchorTime: 0, beatAtAnchor: 0))
        clock.setSource(.deck(follow))
        let reading = clock.reading(at: 2)
        XCTAssertEqual(reading.bpm, 126, accuracy: 1e-9)
        // 12.1 s into a track with a beat every half second.
        XCTAssertEqual(reading.beats, 24.2, accuracy: 1e-9)

        // ×2 doubles both; a bar shift moves where bars start.
        clock.setSource(.deck(follow.with(multiplier: 2, barShift: 1)))
        let doubled = clock.reading(at: 2)
        XCTAssertEqual(doubled.bpm, 252, accuracy: 1e-9)
        XCTAssertEqual(doubled.beats, 47.4, accuracy: 1e-9)

        // A deck that loses its media (a tab let go) plays on from its last place read moving.
        reader.hasMedia = false
        XCTAssertEqual(clock.reading(at: 2).beats, 47.4, accuracy: 1e-9)
        XCTAssertEqual(clock.reading(at: 3).beats, (12.1 + 1.05) * 2 * 2 - 1, accuracy: 1e-9)
        XCTAssertEqual(clock.reading(at: 3).bpm, 252, accuracy: 1e-9)

        // Never read moving, it runs on from where the clock was when it was picked, at the
        // deck's BPM.
        let still = FakeDeckReader(startTime: 0, rate: 1.05)
        still.hasMedia = false
        clock.setSource(.deck(BeatClockDeckFollow(deck: 2, reader: still, map: evenMap(), multiplier: 1, barShift: 0,
                                                  fallback: BeatTimeline(bpm: 100, anchorTime: 0, beatAtAnchor: 1))))
        XCTAssertEqual(clock.reading(at: 2).beats, 1 + 2 * 126 / 60, accuracy: 1e-9)
        XCTAssertEqual(clock.reading(at: 2).bpm, 126, accuracy: 1e-9)
    }

    func testTheNearestBeatIsOneTheCountShows() throws {
        // A bar of three: the beats count 0, 1, 2, then 4.
        let times = (0..<12).map { Double($0) * 0.5 }
        let map = try XCTUnwrap(BeatMap(beats: times,
                                        startsBar: times.indices.map { [0, 3, 7, 11].contains($0) },
                                        tempos: BeatTempos(bpm: 120)))
        XCTAssertEqual(Array(map.numbers.prefix(5)), [0, 1, 2, 4, 5])
        XCTAssertEqual(map.position(atSeconds: 1.4), 2.8, accuracy: 1e-9)
        XCTAssertEqual(map.nearestBeatNumber(atSeconds: 1.4), 4)
        XCTAssertEqual(map.nearestBeatNumber(atSeconds: 1.2), 2)
        XCTAssertEqual(map.nearestBeatNumber(atSeconds: -0.6), -1)
        XCTAssertEqual(map.nearestBeatNumber(atSeconds: 6.4), map.numbers[11] + 2)
        // Every second number: 2 at 1.0 s and 4 at 1.5 s; every fourth: 0 at 0 s and 4.
        XCTAssertEqual(map.nearestBeatNumber(atSeconds: 1.4, multipleOf: 2), 4)
        XCTAssertEqual(map.nearestBeatNumber(atSeconds: 1.1, multipleOf: 2), 2)
        XCTAssertEqual(map.nearestBeatNumber(atSeconds: 0.7, multipleOf: 4), 0)
        XCTAssertEqual(map.nearestBeatNumber(atSeconds: 0.8, multipleOf: 4), 4)
        XCTAssertEqual(map.nearestBeatNumber(atSeconds: -1.1, multipleOf: 2), -2)

        let reader = FakeDeckReader(startTime: 0, startSeconds: 1.4)
        let follow = BeatClockDeckFollow(deck: 1, reader: reader, map: map, multiplier: 1, barShift: 0,
                                         fallback: BeatTimeline(bpm: 120, anchorTime: 0, beatAtAnchor: 0))
        XCTAssertEqual(follow.nearestBeat(at: 0, now: 0), 4)
        XCTAssertEqual(follow.with(multiplier: 2).nearestBeat(at: 0, now: 0), 8)
        // ÷2 counts every other beat: the nearest of those in time, past the skipped number.
        XCTAssertEqual(follow.with(multiplier: 0.5).nearestBeat(at: 0, now: 0), 2)
        XCTAssertEqual(follow.with(multiplier: 0.25).nearestBeat(at: 0, now: 0), 1)

        // A press handled 0.4 s late: the deck is read now and carried back, at 1.0 s beat 2.
        let late = FakeDeckReader(startTime: 0, startSeconds: 1.0)
        let lateFollow = BeatClockDeckFollow(deck: 1, reader: late, map: map, multiplier: 1, barShift: 0,
                                             fallback: BeatTimeline(bpm: 120, anchorTime: 0, beatAtAnchor: 0))
        XCTAssertEqual(lateFollow.nearestBeat(at: 0, now: 0.4), 2)
        XCTAssertEqual(late.askedTimes, [0.4])

        reader.hasMedia = false
        XCTAssertNil(BeatClockDeckFollow(deck: 1, reader: reader, map: map, multiplier: 1, barShift: 0,
                                         fallback: BeatTimeline(bpm: 120, anchorTime: 0, beatAtAnchor: 0))
            .nearestBeat(at: 0, now: 0))
    }

    func testFreezingADeckRunsOnFromItsLastBeat() {
        let clock = BeatClock(now: 0)
        let reader = FakeDeckReader(startTime: 0, startSeconds: 0, rate: 1)
        clock.setSource(.deck(BeatClockDeckFollow(deck: 1, reader: reader, map: evenMap(bpm: 128), multiplier: 1,
                                                  barShift: 0, fallback: BeatTimeline(bpm: 120, anchorTime: 0,
                                                                                      beatAtAnchor: 0))))
        let before = clock.reading(at: 3)
        // CUE: the deck pauses and jumps back before the main thread freezes the clock.
        reader.pause(at: 3)
        reader.startSeconds = -100
        clock.freeze(at: 3)
        XCTAssertEqual(clock.reading(at: 3).beats, before.beats, accuracy: 1e-9)
        XCTAssertEqual(clock.reading(at: 4).beats, before.beats + 128 / 60, accuracy: 1e-9)
        XCTAssertEqual(clock.reading(at: 4).bpm, 128, accuracy: 1e-9)
    }

    // MARK: Auto

    private typealias Rules = BeatClockSourceRules

    private func decks(_ numbers: [Int], grid: Set<Int>? = nil, startedAt: [Int: Double] = [:]) -> [Rules.Deck] {
        numbers.map { number in
            Rules.Deck(number: number, canBeFollowed: grid?.contains(number) ?? true, playStartedAt: startedAt[number] ?? 0)
        }
    }

    private func abVisibility(_ fader: Double, a: Int? = 1, b: Int? = 2, open: Set<Int> = [1, 2]) -> [Int: Rules.Visibility] {
        Rules.visibility(layersEnabled: false, stack: MasterLayerStack(), deckA: a, deckB: b, crossfade: fader,
                         openDecks: open)
    }

    func testTheABFaderHandsOverOnlyPastTheHysteresis() {
        let open = decks([1, 2])
        var current: Int?
        func pick(_ fader: Double) -> Int? {
            current = Rules.autoPick(decks: open, visibility: abVisibility(fader), current: current, now: 10).deck
            return current
        }
        XCTAssertEqual(pick(0.12), 1)
        XCTAssertEqual(Rules.autoPick(decks: open, visibility: abVisibility(0.12), current: 1, now: 10).reason,
                       "Deck 1 · A 88%")
        XCTAssertEqual(pick(0.5), 1)
        XCTAssertEqual(pick(0.55), 1)
        XCTAssertEqual(pick(0.56), 2)
        XCTAssertEqual(pick(0.5), 2)
        XCTAssertEqual(pick(0.45), 2)
        XCTAssertEqual(pick(0.44), 1)
        // From nothing, the middle goes to A, the higher of the two.
        XCTAssertEqual(Rules.autoPick(decks: open, visibility: abVisibility(0.5), current: nil, now: 10).deck, 1)
    }

    func testAnEmptyBSlotHasNoCandidate() {
        let open = decks([1])
        let visibility = abVisibility(0.9, b: nil, open: [1])
        XCTAssertEqual(Rules.autoPick(decks: open, visibility: visibility, current: nil, now: 0),
                       .init(deck: 1, reason: "Deck 1 · A 10%"))
        XCTAssertEqual(Rules.autoPick(decks: open, visibility: abVisibility(1, b: nil, open: [1]), current: 1, now: 0),
                       .init(deck: nil, reason: "Hold · none visible"))
    }

    func testAShownDeckWithoutAGridGivesWayToTheNextShownOne() {
        // Deck 3, a Syphon input on top at full opacity, over the A-B layer showing deck 1.
        let stack = MasterLayerStack(isEnabled: true, nodes: [
            .regular(MasterRegularLayer(name: "Syphon", source: .deck(3))),
            .abMixer(MasterABLayer(opacity: 0.8)),
        ])
        let visibility = Rules.visibility(layersEnabled: true, stack: stack, deckA: 1, deckB: 2, crossfade: 0,
                                          openDecks: [1, 2, 3])
        XCTAssertEqual(visibility[3], .init(weight: 1, order: 0, role: .layer))
        XCTAssertEqual(visibility[1]?.weight ?? 0, 0.8, accuracy: 1e-6)
        XCTAssertEqual(visibility[2]?.weight, 0)
        let pick = Rules.autoPick(decks: decks([1, 2, 3], grid: [1, 2]), visibility: visibility, current: nil, now: 0)
        XCTAssertEqual(pick, .init(deck: 1, reason: "Deck 1 · A 80%"))
    }

    func testLayersMultiplyTheirGroupsAndAnOffGroupHidesThem() {
        let stack = MasterLayerStack(isEnabled: true, nodes: [
            .group(MasterGroupLayer(name: "Off", enabled: false, children: [
                .regular(MasterRegularLayer(name: "D4", source: .deck(4))),
            ])),
            .group(MasterGroupLayer(name: "Half", opacity: 0.5, children: [
                .regular(MasterRegularLayer(name: "D3", source: .deck(3), opacity: 0.6)),
                .abMixer(MasterABLayer()),
            ])),
        ])
        let visibility = Rules.visibility(layersEnabled: true, stack: stack, deckA: 1, deckB: 2, crossfade: 0.25,
                                          openDecks: [1, 2, 3, 4])
        XCTAssertEqual(visibility[4]?.weight, 0)
        XCTAssertEqual(visibility[3]?.weight ?? 0, 0.3, accuracy: 1e-6)
        XCTAssertEqual(visibility[1]?.weight ?? 0, 0.375, accuracy: 1e-6)
        XCTAssertEqual(visibility[2]?.weight ?? 0, 0.125, accuracy: 1e-6)
        XCTAssertEqual(Rules.autoPick(decks: decks([1, 2, 3, 4]), visibility: visibility, current: nil, now: 0),
                       .init(deck: 1, reason: "Deck 1 · A 38%"))
        // Layers off: only A and B, by the fader, whatever the layers say.
        let plain = Rules.visibility(layersEnabled: false, stack: stack, deckA: 1, deckB: 2, crossfade: 0.25,
                                     openDecks: [1, 2, 3, 4])
        XCTAssertEqual(Set(plain.keys), [1, 2])
    }

    func testEqualLayersGoToTheHigherOne() {
        let stack = MasterLayerStack(isEnabled: true, nodes: [
            .regular(MasterRegularLayer(name: "D4", source: .deck(4), opacity: 0.7)),
            .regular(MasterRegularLayer(name: "D3", source: .deck(3), opacity: 0.7)),
            .abMixer(MasterABLayer(enabled: false)),
        ])
        let visibility = Rules.visibility(layersEnabled: true, stack: stack, deckA: 1, deckB: 2, crossfade: 0.5,
                                          openDecks: [1, 2, 3, 4])
        XCTAssertEqual(Rules.autoPick(decks: decks([1, 2, 3, 4]), visibility: visibility, current: nil, now: 0),
                       .init(deck: 4, reason: "Deck 4 · layer 70%"))
    }

    func testALayerThatShowsNothingGivesNoPlaceInTheOrder() {
        // The A-B layer is off above two equal layers, Deck 2's over Deck 1's: Deck 2 is higher.
        let stack = MasterLayerStack(isEnabled: true, nodes: [
            .abMixer(MasterABLayer(enabled: false)),
            .regular(MasterRegularLayer(name: "D2", source: .deck(2), opacity: 0.7)),
            .regular(MasterRegularLayer(name: "D1", source: .deck(1), opacity: 0.7)),
        ])
        let visibility = Rules.visibility(layersEnabled: true, stack: stack, deckA: 1, deckB: 2, crossfade: 0.5,
                                          openDecks: [1, 2])
        XCTAssertEqual(Rules.autoPick(decks: decks([1, 2]), visibility: visibility, current: nil, now: 0),
                       .init(deck: 2, reason: "Deck 2 · layer 70%"))
    }

    func testWithMasterClosedTheDeckThatLastPlayedFiveSecondsIsFollowed() {
        let open = decks([1, 2, 3], startedAt: [1: 0, 2: 3, 3: 100])
        XCTAssertEqual(Rules.autoPick(decks: open, visibility: nil, current: nil, now: 4.9),
                       .init(deck: nil, reason: "Hold · none played 5 s"))
        XCTAssertEqual(Rules.autoPick(decks: open, visibility: nil, current: nil, now: 7.5).deck, 1)
        XCTAssertEqual(Rules.autoPick(decks: open, visibility: nil, current: 1, now: 8.1),
                       .init(deck: 2, reason: "Deck 2 · latest play"))
        // Deck 2 stops: back to deck 1, still playing.
        let stopped = [Rules.Deck(number: 1, canBeFollowed: true, playStartedAt: 0),
                       Rules.Deck(number: 2, canBeFollowed: false, playStartedAt: nil)]
        XCTAssertEqual(Rules.autoPick(decks: stopped, visibility: nil, current: 2, now: 9).deck, 1)
    }

    // MARK: Mapping

    func testTheClockHasItsOwnMappingStoreAndActions() {
        XCTAssertEqual(MIDIMappingStore.forDeck(MIDIMappingStore.clockDeck).deck, MIDIMappingStore.clockDeck)
        XCTAssertFalse(MiniDeckNumbers.isMini(MIDIMappingStore.clockDeck))
        XCTAssertEqual(MIDIAction.Category.clock.actions,
                       [.clockTap, .clockHalf, .clockDouble, .clockDown, .clockUp, .clockResync, .clockQuantize])
        // The raw values name saved mappings.
        XCTAssertEqual(MIDIAction.Category.clock.actions.map(\.rawValue),
                       ["Tap Tempo", "Half BPM", "Double BPM", "BPM Down", "BPM Up", "Resync", "Quantize"])
        for action in MIDIAction.Category.clock.actions {
            XCTAssertFalse(action.isContinuous)
            XCTAssertFalse(MIDIAction.Category.transport.actions.contains(action))
        }
    }
}

@MainActor
final class BeatClockModelTests: XCTestCase {
    private var time: CFTimeInterval = 1000
    private var restoreMaster: (() -> Void)?

    override func setUp() {
        super.setUp()
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
    }

    override func tearDown() {
        restoreMaster?()
        restoreMaster = nil
        super.tearDown()
    }

    private func grid(bpm: Double) -> BeatGrid {
        let interval = 60 / bpm
        let beats = (0..<200).map { Double($0) * interval }
        return BeatGrid(bpm: bpm, beats: beats, bars: stride(from: 0, to: beats.count, by: 4).map { beats[$0] })!
    }

    private func makeModel(players: [Int: PlayerViewModel], master: MasterOutputViewModel,
                           clock: BeatClock) -> (BeatClockModel, CurrentValueSubject<[Int: PlayerViewModel], Never>) {
        let decks = CurrentValueSubject<[Int: PlayerViewModel], Never>(players)
        let model = BeatClockModel(clock: clock, master: master, decks: decks.eraseToAnyPublisher(), midi: nil,
                                   now: { [unowned self] in self.time })
        return (model, decks)
    }

    func testAutoFollowsTheShownDeckHoldsWhenItStopsAndTapTakesOver() {
        let deck1 = PlayerViewModel()
        let deck2 = PlayerViewModel()
        defer { deck1.cleanup(); deck2.cleanup() }
        deck1.shownBeatGrid = grid(bpm: 124)
        deck2.shownBeatGrid = grid(bpm: 128)
        for deck in [deck1, deck2] {
            deck.isVideoLoaded = true
            deck.playbackState = .playing
        }
        PlaylistViewModel.shared.activeDecks = [1: deck1, 2: deck2]
        let master = MasterOutputViewModel()
        master.deckA = 1
        master.deckB = 2
        master.crossfade = 0.2
        master.activate()
        let clock = BeatClock(now: time)
        let (model, _) = makeModel(players: [1: deck1, 2: deck2], master: master, clock: clock)

        XCTAssertEqual(model.status.followed, 1)
        XCTAssertEqual(model.status.reason, "Deck 1 · A 80%")
        XCTAssertEqual(model.status.tiles.map(\.number), [1, 2])
        XCTAssertEqual(model.status.tiles.first?.role, .a)
        XCTAssertEqual(model.status.tiles.last?.status, .bpm(128))
        XCTAssertTrue(model.status.tiles.first?.isFollowed ?? false)

        master.crossfade = 0.55
        model.update()
        XCTAssertEqual(model.status.followed, 1)
        master.crossfade = 0.6
        // ×2 right after the fader moves (one OSC bundle) reaches the deck the fader picks, and
        // holds for this deck only.
        model.multiply(by: 2)
        XCTAssertEqual(model.status.followed, 2)
        XCTAssertEqual(model.status.multiplier, 2)
        // Stopped: the next shown deck, without the multiplier; then Hold.
        deck2.playbackState = .paused
        time += 1
        model.update()
        XCTAssertEqual(model.status.followed, 1)
        XCTAssertEqual(model.status.reason, "Deck 1 · A 40%")
        XCTAssertEqual(model.status.multiplier, 1)
        XCTAssertEqual(model.status.tiles.last?.status, .paused)
        deck1.playbackState = .paused
        model.update()
        XCTAssertNil(model.status.followed)
        XCTAssertEqual(model.status.reason, "Hold · none visible")
        guard case .free = clock.source else { return XCTFail("Hold runs free") }
        XCTAssertTrue(model.status.adjustsBPM)
        model.nudge(by: 1)

        // A tap switches to Tap, which Auto no longer overrides.
        deck1.playbackState = .playing
        model.tap(at: time)
        model.tap(at: time + 0.5)
        XCTAssertEqual(model.status.mode, .tap)
        XCTAssertEqual(model.status.reason, "Tap · 2 taps")
        XCTAssertEqual(clock.reading(at: time + 0.5).bpm, 120, accuracy: 1e-9)
        XCTAssertEqual(clock.reading(at: time + 0.5).beats.truncatingRemainder(dividingBy: 1), 0, accuracy: 1e-9)

        // Resync in Tap: now is bar 1, beat 1.
        model.resync(at: time + 2)
        XCTAssertEqual(clock.reading(at: time + 2).beats, 0, accuracy: 1e-9)
        master.deactivate()
    }

    func testADecksBPMFollowsItsPlaceInTheTrack() {
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        let beats = BeatTemposTests.beats([(120, 32), (90, 32)])
        deck.shownBeatGrid = BeatGrid(bpm: 110, beats: beats, bars: [])
        deck.isVideoLoaded = true
        deck.playbackState = .playing
        PlaylistViewModel.shared.activeDecks = [1: deck]
        let (model, _) = makeModel(players: [1: deck], master: MasterOutputViewModel(), clock: BeatClock(now: time))
        XCTAssertEqual(model.playingBPM(ofDeck: 1) ?? 0, 120, accuracy: 1e-6)
        deck.playbackClock.jump(to: 20)
        XCTAssertEqual(model.playingBPM(ofDeck: 1) ?? 0, 90, accuracy: 1e-6)
        XCTAssertNil(model.playingBPM(ofDeck: 2))

        // The window's tile takes it with each frame, without a new status.
        let view = BeatClockWindowView(model: model)
        XCTAssertEqual(view.tileBPMs.first??.rounded(), 90)
        deck.playbackClock.jump(to: 2)
        view.step(at: time)
        XCTAssertEqual(view.tileBPMs.first??.rounded(), 120)
    }

    func testAPinnedDeckHoldsWithoutABPMAndClosingItReturnsToAuto() {
        let deck1 = PlayerViewModel()
        let deck3 = PlayerViewModel()
        defer { deck1.cleanup(); deck3.cleanup() }
        deck1.shownBeatGrid = grid(bpm: 124)
        deck1.playbackState = .playing
        PlaylistViewModel.shared.activeDecks = [1: deck1, 3: deck3]
        let master = MasterOutputViewModel()
        let clock = BeatClock(now: time)
        let (model, decks) = makeModel(players: [1: deck1, 3: deck3], master: master, clock: clock)

        // Master Output closed, nothing has played five seconds yet.
        XCTAssertEqual(model.status.reason, "Hold · none played 5 s")
        XCTAssertNil(model.status.tiles.first?.visibility)
        XCTAssertEqual(model.status.tiles.last?.status, .empty)
        time += 5
        model.update()
        XCTAssertEqual(model.status.reason, "Deck 1 · latest play")

        model.select(.deck(3))
        XCTAssertEqual(model.status.reason, "Hold · Deck 3 no BPM")
        XCTAssertNil(model.status.followed)
        decks.send([1: deck1])
        model.update()
        XCTAssertEqual(model.status.mode, .auto)
        XCTAssertEqual(model.status.followed, 1)
        XCTAssertEqual(model.status.tiles.map(\.number), [1])
    }

    func testBPMStepsNeverGoTheOtherWayOutsideTheRange() {
        // Hold from a followed 128 BPM deck at ×4 runs at 512, above the free range.
        XCTAssertEqual(BeatClockModel.steppedBPM(512, to: 512.1), 512)
        XCTAssertEqual(BeatClockModel.steppedBPM(512, to: 511.9), 511.9, accuracy: 1e-9)
        XCTAssertEqual(BeatClockModel.steppedBPM(512, to: 1024), 512)
        XCTAssertEqual(BeatClockModel.steppedBPM(15, to: 14.9), 15)
        XCTAssertEqual(BeatClockModel.steppedBPM(15, to: 30), 30)
        // Inside the range a step stops at its end.
        XCTAssertEqual(BeatClockModel.steppedBPM(300, to: 600), 480)
        XCTAssertEqual(BeatClockModel.steppedBPM(30, to: 15), 20)
        XCTAssertEqual(BeatClockModel.steppedBPM(128, to: 128.1), 128.1, accuracy: 1e-9)
    }

    func testANewFileStartsThePlayCountAgain() {
        let deck1 = PlayerViewModel()
        defer { deck1.cleanup() }
        deck1.shownBeatGrid = grid(bpm: 124)
        deck1.playbackState = .playing
        deck1.loadedVideoURL = URL(fileURLWithPath: "/tmp/a.mp4")
        PlaylistViewModel.shared.activeDecks = [1: deck1]
        let master = MasterOutputViewModel()
        let (model, _) = makeModel(players: [1: deck1], master: master, clock: BeatClock(now: time))
        time += 4
        deck1.loadedVideoURL = URL(fileURLWithPath: "/tmp/b.mp4")
        model.update()
        time += 4
        model.update()
        XCTAssertNil(model.status.followed)
        time += 1.5
        model.update()
        XCTAssertEqual(model.status.followed, 1)
    }

    func testWindowFitsFourDecksAtItsMinimumWidth() {
        let players = (1...4).map { _ in PlayerViewModel() }
        defer { players.forEach { $0.cleanup() } }
        let open = Dictionary(uniqueKeysWithValues: zip(1...4, players))
        PlaylistViewModel.shared.activeDecks = open
        let (model, _) = makeModel(players: open, master: MasterOutputViewModel(), clock: BeatClock(now: time))
        let view = BeatClockWindowView(model: model)
        view.frame = NSRect(x: 0, y: 0, width: BeatClockWindowView.minimumWidth,
                            height: BeatClockWindowView.contentHeight(showsDecks: true))
        view.layoutSubtreeIfNeeded()
        let frames = view.layoutFrames
        XCTAssertLessThanOrEqual(frames.picker.maxX + 6, frames.settings.minX)
        XCTAssertEqual(frames.picker.width, frames.pickerPreferredWidth, accuracy: 0.5)
        XCTAssertLessThanOrEqual(frames.lastButton.maxX + 4, frames.mapping.minX)
        XCTAssertLessThanOrEqual(frames.mapping.maxX, view.bounds.width)
        XCTAssertEqual(frames.tiles.count, 4)
        XCTAssertLessThanOrEqual(frames.tiles.last?.maxX ?? .infinity, view.bounds.width - 8 + 0.5)
        XCTAssertLessThanOrEqual(frames.position.maxX, frames.pie.minX)
    }
}
