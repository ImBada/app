import Foundation
import QuartzCore
import os

/// The app's one beat clock: how many beats have passed and at what BPM, for any time. The BPM
/// Clock window shows it, and beat-timed parameters read it from the render thread.
///
/// It follows a deck's beat grid, or runs free from where it was last set (Tap and Hold). The
/// main thread swaps the whole state when the source changes; readers copy it under a lock held
/// for nothing else, then work out the beat from it, so a busy main thread never stops the clock.
///
/// Beats count from bar 1, beat 1 at 0: every multiple of four starts a bar. Following a deck,
/// the count is the deck's place in its track, so bars line up with the track's.
final class BeatClock: @unchecked Sendable {
    static let shared = BeatClock(automationOffset: savedAutomationOffset())

    /// BPM where the clock starts before it has had a source.
    static let defaultBPM: Double = 120

    enum Source {
        /// Tap and Hold: free-running beats.
        case free(BeatTimeline)
        case deck(BeatClockDeckFollow)
    }

    struct Reading: Equatable {
        let beats: Double
        let bpm: Double
    }

    private struct State {
        var source: Source
        var generation = 0
        var automationOffset: Double
    }

    private let state: OSAllocatedUnfairLock<State>

    init(now: CFTimeInterval = CACurrentMediaTime(), automationOffset: Double = 0) {
        let timeline = BeatTimeline(bpm: Self.defaultBPM, anchorTime: now, beatAtAnchor: 0)
        state = OSAllocatedUnfairLock(initialState: State(
            source: .free(timeline), automationOffset: Self.clampedAutomationOffset(automationOffset)))
    }

    /// The beats and BPM where the music is at `time` (`CACurrentMediaTime` seconds): what is
    /// heard then, and what a tap at `time` lands on. Safe from any thread.
    func reading(at time: CFTimeInterval) -> Reading {
        reading(at: time, ahead: 0)
    }

    /// The beats and BPM heard `ahead` seconds after `time`, for a frame aimed at `time`, close to
    /// now, that reaches the screen that much later (`PresentationLatency`). A followed deck is
    /// asked where it is then, so the beat wraps with a loop when the sound does. Safe from any
    /// thread.
    func reading(at time: CFTimeInterval, ahead: Double) -> Reading {
        let ahead = ahead.isFinite ? ahead : 0
        switch source {
        case .free(let timeline):
            return Reading(beats: timeline.beats(at: time + ahead), bpm: timeline.bpm)
        case .deck(let follow):
            return follow.reading(at: time, ahead: ahead)
        }
    }

    var source: Source {
        state.withLock { $0.source }
    }

    /// Goes up each time the source is set, so a jump of the beat can be told from the followed
    /// deck's own (a loop, a seek). Safe from any thread.
    var generation: Int {
        state.withLock { $0.generation }
    }

    func setSource(_ source: Source) {
        state.withLock {
            $0.source = source
            $0.generation += 1
        }
    }

    // MARK: Automation offset

    /// Seconds after the beat is heard that what goes with it acts, set in Settings (Output ›
    /// Automation Timing); below 0, before it. It moves effects that follow the beat or the sound,
    /// changes that wait for Quantize, and MIDI Clock, all alike. What shows the beat itself (the
    /// BPM Clock, waveforms) stays with the sound. Safe from any thread.
    var automationOffset: Double {
        get { state.withLock { $0.automationOffset } }
        set { state.withLock { $0.automationOffset = Self.clampedAutomationOffset(newValue) } }
    }

    /// Early enough that a beat's first frame is never seen after the sound on an ordinary 60 Hz
    /// screen, as a picture feels on the beat when it comes a little before. The sum of
    /// - 8 ms: the wait for the next frame, 0–17 ms;
    /// - 12 ms: the screen itself, which `PresentationLatency` can't see (8 ms to draw down to its
    ///   middle, the rest for the pixels to change);
    /// - 15 ms: how far ahead of the sound the picture should then be, 6–23 ms from beat to beat.
    ///
    /// Rather too early than too late: a picture is noticed 45 ms after its sound, but only 125 ms
    /// before it (ITU-R BT.1359), and the way from the speakers adds 3 ms a metre.
    static let defaultAutomationOffset = -0.035
    static let automationOffsetRange: ClosedRange<Double> = -0.1...0.1
    static let automationOffsetKey = "automationOffset"

    static func clampedAutomationOffset(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return defaultAutomationOffset }
        return min(max(seconds, automationOffsetRange.lowerBound), automationOffsetRange.upperBound)
    }

    static func savedAutomationOffset(in defaults: UserDefaults = .standard) -> Double {
        clampedAutomationOffset(defaults.object(forKey: automationOffsetKey) as? Double ?? defaultAutomationOffset)
    }

    /// When the music that automation at `time` goes with is heard.
    func automationTime(at time: CFTimeInterval) -> CFTimeInterval { time - automationOffset }

    /// The beats automation is at now.
    var automationBeats: Double {
        let now = CACurrentMediaTime()
        return reading(at: now, ahead: automationTime(at: now) - now).beats
    }

    /// Runs free from `time` on at the BPM and beat it has there: following a deck, as if the
    /// deck had played on at its last BPM.
    @discardableResult
    func freeze(at time: CFTimeInterval) -> BeatTimeline {
        let reading = self.reading(at: time)
        let timeline = BeatTimeline(bpm: reading.bpm, anchorTime: time, beatAtAnchor: reading.beats)
        setSource(.free(timeline))
        return timeline
    }

}

/// Free-running beats: the beat at `anchorTime` and how fast they go on from there.
struct BeatTimeline: Equatable, Sendable {
    var bpm: Double
    /// `CACurrentMediaTime` seconds.
    var anchorTime: CFTimeInterval
    var beatAtAnchor: Double

    func beats(at time: CFTimeInterval) -> Double {
        beatAtAnchor + (time - anchorTime) * bpm / 60
    }

    /// The same beats at a new BPM from `time` on: the beat at `time` stays where it is, so the
    /// phase does not jump.
    func withBPM(_ bpm: Double, at time: CFTimeInterval) -> BeatTimeline {
        BeatTimeline(bpm: bpm, anchorTime: time, beatAtAnchor: beats(at: time))
    }
}

/// Where a deck is in its track, read from any thread.
protocol BeatClockDeckReader: AnyObject, Sendable {
    /// The track's time, in seconds of its audio, heard `ahead` seconds after `time`
    /// (`CACurrentMediaTime` seconds, close to now), while it moves on; nil while it holds
    /// (paused, stopped) and without media.
    func playbackSeconds(at time: CFTimeInterval, ahead: Double) -> Double?
    /// The deck's sustained rate: its fader or Auto Sync, not a nudge.
    func tempo() -> Double
    /// How fast the track plays now, a nudge included, for effects that react to its sound (#131);
    /// below 0 backwards.
    func speed() -> Double
}

/// The clock following one deck: its beat is the deck's place on the track's grid.
struct BeatClockDeckFollow {
    let deck: Int
    let reader: BeatClockDeckReader
    let map: BeatMap
    /// ×2 and ÷2 while following this deck.
    let multiplier: Double
    /// Beats taken off so that Resync's beat is the first of a bar, 0..<4.
    let barShift: Double
    /// Where the clock stood when the deck was picked: a deck that holds before it was ever read
    /// moving runs on from there, at its own BPM.
    let fallback: BeatTimeline
    /// The deck's place in its track when it was picked, which tells its BPM until it is read moving.
    var startSeconds: Double = 0
    /// The deck's last place read while it moved. A deck that stops (and may jump to its cue or
    /// in point, or lose its tab) before the main thread picks again plays on from there, so the
    /// clock holds where it was.
    var lastMoving = BeatClockDeckPlace()

    /// The beat heard `ahead` seconds after `time` (see `BeatClock.reading(at:ahead:)`).
    func reading(at time: CFTimeInterval, ahead: Double = 0) -> BeatClock.Reading {
        guard let place = place(at: time, ahead: ahead) else {
            let bpm = map.tempos.bpm(at: startSeconds) * abs(reader.tempo()) * multiplier
            let start = BeatTimeline(bpm: bpm, anchorTime: fallback.anchorTime, beatAtAnchor: fallback.beatAtAnchor)
            return BeatClock.Reading(beats: start.beats(at: time + ahead), bpm: bpm)
        }
        return BeatClock.Reading(beats: map.position(atSeconds: place.seconds) * multiplier - barShift,
                                 bpm: map.tempos.bpm(at: place.seconds) * place.tempo * multiplier)
    }

    /// The count's beat nearest `time` on a beat of the grid, before the bar shift; nil before the
    /// deck was ever read moving. From ×1 up any grid beat; at ÷2 and ÷4 one the count shows
    /// (every second or fourth number). Past a bar of three the numbers skip one, so the nearest
    /// in time is not always the rounded count.
    ///
    /// A deck reads its place only close to `now`: for an earlier `time` (a press handled late)
    /// the place now is carried back at its tempo.
    func nearestBeat(at time: CFTimeInterval, now: CFTimeInterval) -> Double? {
        let readTime = max(time, now)
        guard let place = place(at: readTime, ahead: 0) else { return nil }
        let seconds = place.seconds - (readTime - time) * place.tempo
        let step = multiplier < 1 ? (1 / multiplier).rounded() : 1
        return map.nearestBeatNumber(atSeconds: seconds, multipleOf: step) * multiplier
    }

    /// The deck's place in its track heard `ahead` after `time` and its tempo: read, or carried
    /// on from its last place read moving.
    ///
    /// The last place is the one heard at `time`, not `ahead` of it: one ahead may already be past
    /// a loop's wrap the deck never plays, if it stops in between. Hold would run on from the
    /// loop's start then, a loop's length off the beat the deck stopped on.
    private func place(at time: CFTimeInterval, ahead: Double) -> (seconds: Double, tempo: Double)? {
        let tempo = abs(reader.tempo())
        let heardAt = time + ahead
        if let seconds = reader.playbackSeconds(at: time, ahead: ahead), seconds.isFinite {
            if ahead == 0 {
                lastMoving.note(seconds: seconds, tempo: tempo, at: time)
            } else if let heard = reader.playbackSeconds(at: time, ahead: 0), heard.isFinite {
                lastMoving.note(seconds: heard, tempo: tempo, at: time)
            }
            return (seconds, tempo)
        }
        guard let last = lastMoving.place else { return nil }
        return (last.seconds + (heardAt - last.time) * last.tempo, last.tempo)
    }

    func with(multiplier: Double? = nil, barShift: Double? = nil) -> BeatClockDeckFollow {
        BeatClockDeckFollow(deck: deck, reader: reader, map: map, multiplier: multiplier ?? self.multiplier,
                            barShift: barShift ?? self.barShift, fallback: fallback, startSeconds: startSeconds,
                            lastMoving: lastMoving)
    }
}

/// A followed deck's last place read while it moved, kept for any thread.
final class BeatClockDeckPlace: Sendable {
    struct Place: Equatable {
        /// `CACurrentMediaTime` seconds.
        let time: CFTimeInterval
        /// The track's time then.
        let seconds: Double
        let tempo: Double
    }

    private let state = OSAllocatedUnfairLock<Place?>(initialState: nil)

    var place: Place? { state.withLock { $0 } }

    /// Readers may ask for times out of order; the latest time is kept.
    func note(seconds: Double, tempo: Double, at time: CFTimeInterval) {
        state.withLock { place in
            guard time >= place?.time ?? -.infinity else { return }
            place = Place(time: time, seconds: seconds, tempo: tempo.isFinite ? tempo : 0)
        }
    }
}

/// A beat grid as the clock counts it. Each beat gets a number; every bar line falls on the next
/// multiple of four, so the beat within a bar always matches the grid's bars, also where the
/// analysis found a bar of three or five beats. Beats before the first bar line count back from
/// it; a grid without bars counts from its first beat.
struct BeatMap: Sendable {
    /// The BPM at each place in the track.
    let tempos: BeatTempos
    /// The beats in seconds of the track's audio, ascending.
    let times: [Double]
    /// Each beat's number.
    let numbers: [Double]
    /// The time from one beat to the next at the tempo the track starts and ends at, which carries
    /// the count on before the first beat and after the last.
    private let firstInterval: Double
    private let lastInterval: Double

    init?(_ grid: BeatGrid) {
        self.init(beats: grid.beats, startsBar: grid.beatStartsBar, tempos: grid.tempos)
    }

    init?(beats: [Double], startsBar: [Bool], tempos: BeatTempos) {
        guard let first = beats.first, let last = beats.last, beats.count >= 2,
              startsBar.count == beats.count else { return nil }
        var numbers = [Double](repeating: 0, count: beats.count)
        if let firstBar = startsBar.firstIndex(of: true) {
            for index in 0..<firstBar { numbers[index] = Double(index - firstBar) }
            var number = 0
            for index in firstBar..<beats.count {
                if index > firstBar {
                    number += 1
                    if startsBar[index] { number = (number + 3) / 4 * 4 }
                }
                numbers[index] = Double(number)
            }
        } else {
            for index in beats.indices { numbers[index] = Double(index) }
        }
        times = beats
        self.numbers = numbers
        self.tempos = tempos
        firstInterval = 60 / tempos.bpm(at: first)
        lastInterval = 60 / tempos.bpm(at: last)
    }

    /// The beat number at `seconds` of the track: the last beat's number and how far it is to
    /// the next beat.
    func position(atSeconds seconds: Double) -> Double {
        guard let first = times.first, let last = times.last else { return 0 }
        if seconds < first {
            return numbers[0] - (first - seconds) / firstInterval
        }
        if seconds >= last {
            return numbers[numbers.count - 1] + (seconds - last) / lastInterval
        }
        let low = lastBeat(atOrBefore: seconds)
        let gap = times[low + 1] - times[low]
        let fraction = gap > 0 ? (seconds - times[low]) / gap : 0
        return numbers[low] + fraction
    }

    /// The number of the beat nearest `seconds` in time whose number is a multiple of `step`;
    /// before the first beat and after the last, the count carried on at the tempo there.
    func nearestBeatNumber(atSeconds seconds: Double, multipleOf step: Double = 1) -> Double {
        guard let first = times.first, let last = times.last else { return 0 }
        let lastIndex = times.count - 1
        // The last beat at or before `seconds`, counting the carried-on beats outside the grid.
        let below: Int
        if seconds < first {
            below = Int(((seconds - first) / firstInterval).rounded(.down))
        } else if seconds >= last {
            below = lastIndex + Int(((seconds - last) / lastInterval).rounded(.down))
        } else {
            below = lastBeat(atOrBefore: seconds)
        }
        func beat(_ index: Int) -> (time: Double, number: Double) {
            if index < 0 { return (first + Double(index) * firstInterval, numbers[0] + Double(index)) }
            if index > lastIndex {
                let past = Double(index - lastIndex)
                return (last + past * lastInterval, numbers[lastIndex] + past)
            }
            return (times[index], numbers[index])
        }
        func counts(_ number: Double) -> Bool { number.truncatingRemainder(dividingBy: step) == 0 }
        // A few beats either way always hold one: numbers grow by one or two from beat to beat.
        let span = Int(step) * 2 + 2
        let earlier = (0...span).lazy.map { beat(below - $0) }.first { counts($0.number) }
        let later = (1...span).lazy.map { beat(below + $0) }.first { counts($0.number) }
        switch (earlier, later) {
        case let (earlier?, later?):
            return seconds - earlier.time <= later.time - seconds ? earlier.number : later.number
        case let (earlier?, nil): return earlier.number
        case let (nil, later?): return later.number
        case (nil, nil): return (position(atSeconds: seconds) / step).rounded() * step
        }
    }

    /// The index of the last beat at or before `seconds`, which is inside the grid.
    private func lastBeat(atOrBefore seconds: Double) -> Int {
        var low = 0, high = times.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if times[mid] <= seconds { low = mid } else { high = mid - 1 }
        }
        return low
    }
}

/// Tap tempo: the average of the recent gaps between taps, counted again after a pause.
struct BeatTapTempo: Equatable {
    /// A longer gap starts a new count.
    static let resetGap: Double = 2
    /// Taps kept for the average.
    static let maximumTaps = 9
    static let bpmRange: ClosedRange<Double> = 40...240

    private(set) var times: [CFTimeInterval] = []

    var count: Int { times.count }

    /// Adds a tap at `time` (when its input arrived) and returns the BPM the taps so far give,
    /// nil with a single tap.
    mutating func tap(at time: CFTimeInterval) -> Double? {
        if let last = times.last, time - last > Self.resetGap || time <= last {
            times.removeAll()
        }
        times.append(time)
        if times.count > Self.maximumTaps { times.removeFirst(times.count - Self.maximumTaps) }
        guard times.count >= 2, let first = times.first, let last = times.last else { return nil }
        let interval = (last - first) / Double(times.count - 1)
        guard interval > 0 else { return nil }
        return min(max(60 / interval, Self.bpmRange.lowerBound), Self.bpmRange.upperBound)
    }

    mutating func reset() {
        times.removeAll()
    }
}
