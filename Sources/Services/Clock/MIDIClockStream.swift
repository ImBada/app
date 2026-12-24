import QuartzCore

/// The MIDI Clock messages that carry the BPM Clock's beat to other apps: 24 ticks a beat, and
/// Start where bar 1, beat 1 is.
///
/// Ticks can't jump, the BPM Clock can: a loop, a seek, another deck. So the ticks run on as fast
/// as the clock last did and are only pulled gently toward its beat. Where they are off by more than that,
/// Start is sent again on the clock's next bar line, and the receiver counts from there.
///
/// It only works out what to send when, from the clock it is given; `MIDIClockSender` runs it.
struct MIDIClockStream {
    /// The status bytes.
    enum Message: UInt8 {
        case tick = 0xF8
        case start = 0xFA
        case stop = 0xFC
    }

    struct Event: Equatable {
        /// `CACurrentMediaTime` seconds.
        let time: CFTimeInterval
        let message: Message
    }

    /// The BPM Clock at one moment.
    struct Place {
        let beats: Double
        let bpm: Double
        /// Another number once the clock's source was set anew (`BeatClock.generation`).
        let source: Int
    }

    static let ticksPerBeat = 24
    private static let beatsPerBar: Double = 4
    private static let ticksPerBar = ticksPerBeat * 4
    private static let bpmRange: ClosedRange<Double> = 1...2000
    /// Off the clock by more than this many beats, the ticks are not pulled but started again.
    private static let largestPull = 0.25
    /// The share of their speed the ticks run faster or slower to get back on the beat.
    private static let pullLimit = 0.1
    /// Beats the clock may be off its own BPM from tick to tick before it counts as a jump; less
    /// than playing backwards is (two ticks, 0.083).
    private static let jump = 0.06
    /// How much of a new speed the ticks take on with each tick: a nudge's within a few, while a
    /// small step in a deck's place is spread over them.
    private static let speedShare = 0.2
    private static let speedRange: ClosedRange<Double> = 0.4...2.5
    /// Past this late (the Mac slept), the ticks that were missed are not made up for.
    private static let longestDelay: CFTimeInterval = 0.1
    /// How long a Start that was asked for waits for a bar line before any beat will do: a short
    /// loop in the middle of a bar never gets to one.
    private static let longestWaitForBar: Double = 8

    private struct Tick {
        let time: CFTimeInterval
        /// Its number in the bar as the receiver counts it, 0..<96.
        let number: Int
        let place: Place
    }

    private var last: Tick?
    private var isStarted = false
    /// Start is due whether or not the ticks are on the clock's beat.
    private var needsStart = true
    private var isOffTheBar = false
    /// How many beats the clock has run on since it last jumped. A loop shorter than a bar jumps
    /// again before the next Start would be right, so Start waits for a whole bar without one. A
    /// new source is taken as it is, at once.
    private var steadyBeats = Double.infinity
    private var beatsWaited: Double = 0
    /// How fast the clock runs against its own BPM, which leaves out a nudge and a part of the
    /// track that is faster or slower than the rest.
    private var speed: Double = 1
    /// The share of the speed the next tick comes sooner by.
    private var pull: Double = 0

    /// Sends Start on the next bar line even if the receiver should already be on the beat.
    mutating func requestStart() {
        needsStart = true
        steadyBeats = .infinity
        beatsWaited = 0
    }

    /// What is to be sent up to `end`, after what was given before. `clock` tells the BPM Clock's
    /// place at a time.
    mutating func advance(from now: CFTimeInterval, through end: CFTimeInterval,
                          clock: (CFTimeInterval) -> Place) -> [Event] {
        if let last, now - last.time > Self.longestDelay + Self.tickLength(at: last.place.bpm) {
            self.last = nil
            requestStart()
        }
        var events: [Event] = []
        var tick = last ?? firstTick(at: now, clock: clock)
        while true {
            let tickLength = Self.tickLength(at: tick.place.bpm) / speed
            let next = tick.time + tickLength / (1 + pull)
            if let line = startLine(after: tick, before: next + tickLength / 2, tickLength: tickLength, clock: clock) {
                guard line.time <= end else { break }
                // Start comes just before the tick it starts from. Receivers may ignore one while
                // they run, so Stop goes first.
                let gap = min(0.001, tickLength * 0.15)
                if isStarted { events.append(Event(time: line.time - gap * 2, message: .stop)) }
                events.append(Event(time: line.time - gap, message: .start))
                events.append(Event(time: line.time, message: .tick))
                tick = line
                isStarted = true
                needsStart = false
                isOffTheBar = false
                steadyBeats = .infinity
                pull = 0
                continue
            }
            guard next <= end else { break }
            events.append(Event(time: next, message: .tick))
            // The last tick's place was read a while ago: read again now, the two tell how fast
            // the clock runs and nothing else.
            let before = clock(tick.time)
            let place = clock(next)
            let number = (tick.number + 1) % Self.ticksPerBar
            note(place, before: before, after: tick, elapsed: next - tick.time, number: number)
            tick = Tick(time: next, number: number, place: place)
        }
        last = tick
        return events
    }

    /// Stop, after every tick already given. Nothing if the receiver was never started.
    mutating func stop(at now: CFTimeInterval) -> [Event] {
        let time = max(now, (last?.time ?? now) + 0.0005)
        let events = isStarted ? [Event(time: time, message: .stop)] : []
        self = MIDIClockStream()
        return events
    }

    /// The clock's own place as a tick that need not be sent: the ones after it are on the beat.
    private func firstTick(at now: CFTimeInterval, clock: (CFTimeInterval) -> Place) -> Tick {
        let place = clock(now)
        let ticks = place.beats * Double(Self.ticksPerBeat)
        let whole = ticks.rounded(.down)
        let bpm = Self.usable(place.bpm)
        let bar = Double(Self.ticksPerBar)
        let inBar = (whole.truncatingRemainder(dividingBy: bar) + bar).truncatingRemainder(dividingBy: bar)
        return Tick(time: now - (ticks - whole) / Double(Self.ticksPerBeat) * 60 / bpm, number: Int(inBar),
                    place: Place(beats: whole / Double(Self.ticksPerBeat), bpm: place.bpm, source: place.source))
    }

    /// Compares the clock at the tick numbered `number` with the ticks. `before` is its place at
    /// `tick`, read together with `place`.
    private mutating func note(_ place: Place, before: Place, after tick: Tick, elapsed: Double, number: Int) {
        let ran = elapsed * Self.usable(tick.place.bpm) / 60
        let moved = Self.wrapped(place.beats - tick.place.beats, to: Self.beatsPerBar)
        beatsWaited = needsStart ? beatsWaited + ran : 0
        if place.source != tick.place.source {
            steadyBeats = .infinity
            speed = 1
        } else if abs(moved - ran) > Self.jump {
            steadyBeats = 0
        } else {
            steadyBeats += ran
            // One read as standing still moves in steps: a scratch, or a deck without its sound.
            // Those are no speed, nor is one read across a jump.
            let run = Self.wrapped(place.beats - before.beats, to: Self.beatsPerBar)
            if run > 0, abs(run - ran) <= Self.jump, before.source == place.source {
                let new = min(max(run / ran, Self.speedRange.lowerBound), Self.speedRange.upperBound)
                speed += (new - speed) * Self.speedShare
            }
        }
        // A place that stands still tells no speed: back to the clock's own BPM, or a scratch right
        // after a nudge would run on at the nudge's.
        if place.source == before.source, place.beats == before.beats {
            speed += (1 - speed) * Self.speedShare
        }
        let error = Self.wrapped(place.beats - Double(number) / Double(Self.ticksPerBeat), to: Self.beatsPerBar)
        isOffTheBar = abs(error) > Self.largestPull
        let beatError = Self.wrapped(error, to: 1)
        // Half the way back a beat. Right after a jump the next one may undo it: not before a beat.
        pull = steadyBeats >= 1 && abs(beatError) <= Self.largestPull
            ? min(max(beatError * 0.5, -Self.pullLimit), Self.pullLimit) : 0
    }

    /// The tick on the clock's next bar line, if Start is due there and it comes before `end`.
    private func startLine(after tick: Tick, before end: CFTimeInterval, tickLength: Double,
                           clock: (CFTimeInterval) -> Place) -> Tick? {
        guard needsStart || isOffTheBar else { return nil }
        let anyBeat = needsStart && beatsWaited >= Self.longestWaitForBar
        // The jump was noted up to a tick after it.
        guard anyBeat || steadyBeats >= Self.beatsPerBar - 0.1 else { return nil }
        let step = anyBeat ? 1 : Self.beatsPerBar
        let beatLength = tickLength * Double(Self.ticksPerBeat)
        let line = ((tick.place.beats / step).rounded(.down) + 1) * step
        let time = tick.time + (line - tick.place.beats) * beatLength
        // One this close was passed up at the tick before: too soon after it.
        guard time < end, time - tick.time >= tickLength * 0.4 else { return nil }
        let place = clock(time)
        // Where the clock really is then: a loop may have gone back to its start, on a bar line too.
        let error = Self.wrapped(line - place.beats, to: step)
        guard abs(error) < Self.jump else { return nil }
        let exact = max(time + error * beatLength, tick.time + tickLength * 0.4)
        return Tick(time: exact, number: 0,
                    place: Place(beats: place.beats + error, bpm: place.bpm, source: place.source))
    }

    /// The seconds from tick to tick.
    private static func tickLength(at bpm: Double) -> Double {
        60 / usable(bpm) / Double(ticksPerBeat)
    }

    private static func usable(_ bpm: Double) -> Double {
        bpm.isFinite ? min(max(bpm, bpmRange.lowerBound), bpmRange.upperBound) : BeatClock.defaultBPM
    }

    /// `value` less whole `length`s, within half a `length` of 0.
    private static func wrapped(_ value: Double, to length: Double) -> Double {
        value - (value / length).rounded() * length
    }
}
