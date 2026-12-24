import Foundation

/// What someone touches on a controller, told from the values it sends first. MIDI does not say
/// whether a CC is a pad, a knob or an endless encoder.
struct InputTouch {
    enum Kind: Equatable {
        case button
        /// A knob or a fader, which send the same.
        case continuous
        /// An endless encoder, which sends its steps.
        case steps(MIDIRelativeMode)
    }

    /// How long the values are watched where the first ones do not tell.
    static let time: UInt64 = 300_000_000
    /// For a single one that a held pad may have sent, or an encoder's first step.
    static let longestTime: UInt64 = 1_000_000_000
    /// One step up or down in each of `stepModes`.
    private static let singleSteps: Set<Double> = [1, 63, 65, 127]
    /// The commonest first: the steps of one direction alone fit two of them. Settings has them all.
    private static let stepModes: [MIDIRelativeMode] = [.twosComplement, .binaryOffset, .signedBit]

    let isOSC: Bool
    /// 0–127 from MIDI, and mostly 0–1 from OSC.
    private(set) var values: [Double]
    let startedAt: UInt64
    private(set) var lastAt: UInt64
    /// It is the coarse half of a 14-bit knob or fader, whose values come again with every fine one.
    var hasFineValues = false

    init(_ value: Double, isOSC: Bool, at time: UInt64) {
        self.isOSC = isOSC
        values = [value]
        startedAt = time
        lastAt = time
    }

    mutating func add(_ value: Double, at time: UInt64) {
        values.append(value)
        lastAt = max(lastAt, time)
    }

    /// Whether the values tell by now what it is.
    func isClear(at time: UInt64) -> Bool {
        if isReleased { return true }
        let elapsed = time > startedAt ? time - startedAt : 0
        guard elapsed >= Self.time else { return false }
        let mayBeMore = !hasFineValues && values.count == 1 && (isOSC ? values[0] == 1 : Self.singleSteps.contains(values[0]))
        return !mayBeMore || elapsed >= Self.longestTime
    }

    /// As far as the values tell.
    var kind: Kind {
        if hasFineValues { return .continuous }
        if isReleased { return .button }
        if let stepMode { return .steps(stepMode) }
        return isOnOff ? .button : .continuous
    }

    private var isOnOff: Bool { values.allSatisfy { $0 == 0 || $0 == (isOSC ? 1 : 127) } }
    /// A pad that went down and up again.
    private var isReleased: Bool { !hasFineValues && values.last == 0 && isOnOff && values.contains { $0 > 0 } }

    /// An encoder sends the same step again and again. A knob does not send a value twice.
    private var stepMode: MIDIRelativeMode? {
        guard !isOSC, zip(values, values.dropFirst()).contains(where: { $0 == $1 && Self.singleSteps.contains($0) }) else { return nil }
        return Self.stepModes.first { mode in values.allSatisfy { abs(mode.delta(for: UInt8($0))) <= 16 } }
    }
}

/// Reads one touch after another while a Dashboard waits for them (#336).
@MainActor
final class InputTouchReader<Source: Hashable> {
    /// An input that was quiet for this long begins a new touch.
    private static var pause: UInt64 { 250_000_000 }
    /// What another input sends within this belongs to the same touch.
    private static var sameTouch: UInt64 { 100_000_000 }
    /// The two halves of a 14-bit value come this close together.
    private static var sameValue: UInt64 { 20_000_000 }

    private struct Reading {
        let source: Source
        /// The input whose fine values this one may carry.
        let coarse: Source?
        var touch: InputTouch
        let done: (InputTouch) -> Void
    }
    private var reading: Reading?
    private var timer: Timer?
    /// What began to send before this goes on from the last touch, or from before all of them.
    private var since: UInt64 = .max
    /// When each input began to send, and when it last did.
    private var streams: [Source: (startedAt: UInt64, lastAt: UInt64)] = [:]
    /// Pads that have been read and are still down. Coming up is not a touch.
    private var held: Set<Source> = []
    /// Those that carry the fine values of another.
    private var fine: Set<Source> = []

    /// Reads what is touched from now on, and forgets what was being read.
    func start(at time: UInt64) {
        endReading()
        since = time
        streams = [:]
    }

    func stop() {
        start(at: .max)
        held = []
        fine = []
    }

    private func endReading() {
        timer?.invalidate()
        timer = nil
        reading = nil
    }

    /// When the input began to send without a pause, for one whose service does not say.
    func streamStart(of source: Source, at time: UInt64) -> UInt64 {
        let last = streams[source]
        let isOngoing = last.map { time <= $0.lastAt + Self.pause } ?? false
        let start = isOngoing ? last?.startedAt ?? time : time
        streams[source] = (start, max(time, last?.lastAt ?? 0))
        return start
    }

    /// A pad went down, which needs no watching.
    func press(_ source: Source, at time: UInt64, startedAt: UInt64, done: () -> Void) {
        guard begins(source, at: time, startedAt: startedAt) else { return }
        since = time
        done()
    }

    /// `done` is called with a new touch once its values tell what it is. `coarse` is the input whose
    /// fine values this one carries, if the two come together.
    func read(_ value: Double, of source: Source, coarse: Source? = nil, isOSC: Bool, at time: UInt64, startedAt: UInt64,
              done: @escaping (InputTouch) -> Void) {
        if held.remove(source) != nil, value == 0 { return }
        if let coarse, reading?.source == coarse, let last = reading?.touch.lastAt, time <= last + Self.sameValue {
            reading?.touch.hasFineValues = true
            fine.insert(source)
        }
        guard !fine.contains(source) else { return }
        if reading?.source == source {
            reading?.touch.add(value, at: time)
        } else {
            let hasFineValues = isFirstHalf(of: source, at: time)
            if hasFineValues {
                endReading()
            } else {
                guard begins(source, at: time, startedAt: startedAt) else { return }
            }
            var touch = InputTouch(value, isOSC: isOSC, at: time)
            touch.hasFineValues = hasFineValues
            reading = Reading(source: source, coarse: coarse, touch: touch, done: done)
            setTimer(after: InputTouch.time)
        }
        if reading?.touch.isClear(at: time) == true { finish() }
    }

    /// Whether the fine values of `source` came first, and are what is being read.
    private func isFirstHalf(of source: Source, at time: UInt64) -> Bool {
        guard let reading, reading.coarse == source, time <= reading.touch.lastAt + Self.sameValue else { return false }
        fine.insert(reading.source)
        return true
    }

    /// Whether what another input sends is a touch of its own. The one being read is over then.
    private func begins(_ source: Source, at time: UInt64, startedAt: UInt64) -> Bool {
        if let touch = reading?.touch {
            // Not what comes along with it, or was there before it.
            guard time > touch.lastAt + Self.sameTouch, startedAt >= Self.end(of: touch) else { return false }
            finish()
        }
        return startedAt >= since
    }

    /// What begins to send from here on is the next touch. Pads can follow each other closely.
    private static func end(of touch: InputTouch) -> UInt64 {
        touch.kind == .button ? touch.lastAt : touch.lastAt + sameTouch
    }

    private func finish() {
        guard let reading else { return }
        endReading()
        let touch = reading.touch
        since = Self.end(of: touch)
        if touch.kind == .button, touch.values.last != 0 { held.insert(reading.source) }
        reading.done(touch)
    }

    private func setTimer(after delay: UInt64) {
        // Also while the menu of the cell is open.
        let timer = Timer(timeInterval: Double(delay) / 1_000_000_000, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.timeIsUp() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func timeIsUp() {
        guard let touch = reading?.touch else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if touch.isClear(at: now) {
            finish()
        } else {
            let end = touch.startedAt + InputTouch.longestTime
            setTimer(after: end > now ? max(end - now, 1_000_000) : 1_000_000)
        }
    }
}
