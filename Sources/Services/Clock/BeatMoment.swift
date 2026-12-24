import Foundation
import QuartzCore
import os

/// The BPM Clock's count that automation has at one time, and how far on from another a later one is.
private struct BeatSample {
    /// `CACurrentMediaTime` seconds.
    let time: CFTimeInterval
    /// When that count is heard (`BeatClock.automationTime`).
    let heardAt: CFTimeInterval
    /// When the clock was read for it: a frame is asked about well before it shows.
    let readAt: CFTimeInterval
    let beats: Double
    let beatsPerSecond: Double

    /// Beats a count may be off from where it was going and still go on: a nudge, a tempo change
    /// or a grid that is not quite even. More is a jump: a seek, another deck, Resync.
    static let tolerance = 0.1

    /// Close to now a followed deck knows its place, so it is read now and carried on to `time`.
    init(_ clock: BeatClock, at time: CFTimeInterval, now: CFTimeInterval = CACurrentMediaTime()) {
        let heardAt = clock.automationTime(at: time)
        let reading = clock.reading(at: now, ahead: heardAt - now)
        self.time = time
        self.heardAt = heardAt
        readAt = now
        beats = reading.beats
        beatsPerSecond = reading.bpm.isFinite ? max(reading.bpm, 0) / 60 : 0
    }

    /// Beats from `last` to here at this BPM, and how far the count is off that.
    func advance(from last: BeatSample) -> (beats: Double, jump: Double) {
        let advance = (time - last.time) * beatsPerSecond
        return (advance, beats - last.beats - advance)
    }

    /// `jump` without whole `period`s: a loop that goes back four bars goes on as far as a bar is
    /// concerned.
    static func remainder(of jump: Double, period: Double) -> Double {
        jump - period * (jump / period).rounded()
    }
}

/// The next beat or bar of the BPM Clock from when it was made (#243). Everything waiting for it
/// shares one, and asks it for the time each frame shows, so all of it changes in the same frame
/// on every screen. That is `BeatClock.automationOffset` from the beat heard, as for effects that
/// move with it: a new look starts in the frame of its own first beat. Safe from any thread.
///
/// The clock may jump meanwhile, as a followed deck seeks or another deck is followed. The moment
/// is then the next beat or bar of the new count, or at once if the jump landed on one. A deck
/// that loops inside a bar never comes to the next: once it looped for a whole bar, any beat will do.
final class BeatMoment: Sendable {
    private struct State {
        /// Seconds past a loop's start a landing may be. A web tab lands several times each time
        /// round: as its clock goes back, as the page's own seek ends, and at the page's next
        /// report. Frames, drawn ahead, see the later ones that much further on.
        static let landingWindow = 0.4

        var period: Double
        var last: BeatSample
        /// Beats heard while it waits, since the count last jumped other than round a loop.
        var heard: Double = 0
        /// Where the count jumped to. A loop comes back to the same place each time; a jump
        /// elsewhere takes its place.
        var landing: Double?
        /// When it came: known once some time past it was asked about.
        var due: CFTimeInterval?
        /// Something was shown as of `due` or later.
        var isShown = false

        /// Whether `due` is known and `time` is past it.
        mutating func hasCome(at time: CFTimeInterval) -> Bool? {
            guard let due else { return nil }
            if time >= due { isShown = true }
            return time >= due
        }

        mutating func advance(to sample: BeatSample) {
            defer { last = sample }
            guard sample.beatsPerSecond > 0 else {
                // A clock that stands still has no next beat.
                due = sample.time
                return
            }
            let (advance, wholeJump) = sample.advance(from: last)
            if abs(wholeJump) > BeatSample.tolerance {
                if abs(sample.beats - (landing ?? .infinity)) > Self.landingWindow * sample.beatsPerSecond {
                    heard = 0
                    landing = sample.beats
                }
            }
            let isOverdue = heard >= period
            let period = isOverdue ? min(period, 1) : self.period
            let jump = BeatSample.remainder(of: wholeJump, period: period)
            heard += advance
            func phase(_ beats: Double) -> Double { beats - period * (beats / period).rounded(.down) }
            // How far past the moment the sample is.
            let past: Double
            if abs(jump) <= BeatSample.tolerance {
                past = phase(last.beats) + advance + jump - period
            } else {
                // It landed somewhere since the clock was last read, which is before the time that
                // was asked about: frames are drawn ahead.
                let landed = phase(sample.beats)
                let since = (sample.heardAt - min(last.heardAt, last.readAt)) * sample.beatsPerSecond
                past = landed <= since + BeatSample.tolerance ? landed : -1
            }
            if past >= 0 {
                due = max(last.time, sample.time - past / sample.beatsPerSecond)
            } else if isOverdue, heard >= self.period + 1 {
                // Not even a beat comes: the loop is inside one.
                due = sample.time
            }
        }
    }

    private let clock: BeatClock
    private let state: OSAllocatedUnfairLock<State>

    /// `period`: 1 for the next beat, 4 for the next bar, counted from what is heard `now`: a press
    /// just before a beat still gets it, at once where automation is there already. It comes after
    /// `earliest`, which may be a little past `now`.
    init(clock: BeatClock, period: Double, now: CFTimeInterval = CACurrentMediaTime(), after earliest: CFTimeInterval? = nil) {
        self.clock = clock
        let start = max(now + clock.automationOffset, earliest ?? -.infinity)
        state = OSAllocatedUnfairLock(initialState: State(period: period, last: BeatSample(clock, at: start, now: now)))
    }

    /// The time it came, once a time past it was asked about.
    var due: CFTimeInterval? { state.withLock { $0.due } }

    /// Whether frames may show what waited already. `due` can be known ahead (`come(at:)`).
    var hasBegun: Bool {
        let now = CACurrentMediaTime()
        return state.withLock { state in state.isShown || state.due.map { $0 <= now } ?? false }
    }

    /// Whether something that shows at `time` shows what waited for the moment. Asked at `now`.
    func hasCome(at time: CFTimeInterval, now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        let known = state.withLock { state -> Bool? in
            if let come = state.hasCome(at: time) { return come }
            // Not come by a later time, so not by this one.
            return time <= state.last.time ? false : nil
        }
        if let known { return known }
        // Read outside the lock: a followed deck takes locks of its own.
        let sample = BeatSample(clock, at: time, now: now)
        return state.withLock { state in
            if let come = state.hasCome(at: time) { return come }
            guard time > state.last.time else { return false }
            state.advance(to: sample)
            if state.due != nil { state.isShown = true }
            return state.due != nil
        }
    }

    /// Waits for a beat instead of a bar, or the other way round, from where the clock is.
    func setPeriod(_ period: Double) {
        state.withLock { state in
            state.period = period
            state.heard = 0
        }
    }

    /// Comes at `time`, whatever the beat.
    func come(at time: CFTimeInterval = CACurrentMediaTime()) {
        state.withLock { $0.due = min($0.due ?? time, time) }
    }
}

/// Beats heard since a start (#243). The clock's jumps do not count: a loop or another deck
/// leaves out nothing and adds nothing, so what takes four beats takes four beats of the tempo
/// heard, and what starts on a beat ends on one. Safe from any thread.
final class BeatSpan: Sendable {
    private struct State {
        /// The latest time asked about, nil until one is.
        var last: BeatSample?
        var elapsed: Double = 0

        /// The beats to a time no later than the latest one; nil past it.
        func known(at time: CFTimeInterval) -> Double? {
            guard let last, time <= last.time else { return nil }
            return max(0, elapsed - (last.time - time) * last.beatsPerSecond)
        }
    }

    let start: CFTimeInterval
    private let clock: BeatClock
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(clock: BeatClock, start: CFTimeInterval) {
        self.clock = clock
        self.start = start
    }

    /// The beats from the start to `time`, 0 before it.
    func elapsed(at time: CFTimeInterval) -> Double {
        guard time > start else { return 0 }
        if let known = state.withLock({ $0.known(at: time) }) { return known }
        let sample = BeatSample(clock, at: time)
        return state.withLock { state in
            if let known = state.known(at: time) { return known }
            if let last = state.last {
                let (advance, wholeJump) = sample.advance(from: last)
                let jump = BeatSample.remainder(of: wholeJump, period: 1)
                state.elapsed += advance + (abs(jump) <= BeatSample.tolerance ? jump : 0)
            } else {
                state.elapsed = (time - start) * sample.beatsPerSecond
            }
            state.last = sample
            return max(0, state.elapsed)
        }
    }
}
