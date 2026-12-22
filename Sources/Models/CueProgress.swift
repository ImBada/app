import Foundation

/// How far through its list the time is, and what became of each cue. Pure: it is told where time
/// goes, and says what to run.
///
/// Time that flows runs every cue it passes, however far it went since it was last told: a late
/// main thread leaves nothing out. A jump runs nothing: what it lands past is skipped, and what
/// it lands at or before waits.
struct CueProgress: Equatable {
    enum Mark: Equatable {
        case ran
        /// It could not run.
        case failed
        /// Its time went by without it: a jump, its checkbox, or the list not armed.
        case skipped
    }

    /// A cue whose time has come, and where that was.
    struct Due: Equatable {
        let cue: Cue
        let position: Double
    }

    private static let day = Timecode.secondsPerDay
    /// Rounding: a time landed on is its own cue's time.
    static let tolerance = 1e-6

    /// Seconds from the start of the list's first day. It counts on over days.
    private(set) var position: Double = 0
    /// Without one a cue waits.
    private(set) var marks: [UUID: Mark] = [:]

    private static func startOfDay(_ position: Double) -> Double { (position / day).rounded(.down) * day }
    private var startOfDay: Double { Self.startOfDay(position) }
    /// Where in the day it is, as `TimedCue.offset`.
    var offset: Double { position - startOfDay }

    /// Where a cue at `offset` comes, today.
    func position(of offset: Double) -> Double { startOfDay + offset }
    var endOfDay: Double { startOfDay + Self.day }

    /// Time went on to `new`. Returns what to run, in order. A cue passed unarmed or off is skipped.
    mutating func flow(to new: Double, cues: [TimedCue], isArmed: Bool) -> [Due] {
        // A clock set back a little catches up first.
        guard new >= position else { return [] }
        var due: [Due] = []
        while Self.startOfDay(new) > startOfDay {
            pass(to: .infinity, cues, isArmed, &due)
            marks = [:]
            position = endOfDay
        }
        pass(to: new - startOfDay, cues, isArmed, &due)
        position = new
        return due
    }

    private mutating func pass(to end: Double, _ cues: [TimedCue], _ isArmed: Bool, _ due: inout [Due]) {
        for timed in cues where timed.offset <= end + Self.tolerance && marks[timed.cue.id] == nil {
            let runs = isArmed && timed.cue.isOn
            marks[timed.cue.id] = runs ? .ran : .skipped
            if runs { due.append(Due(cue: timed.cue, position: max(position, position(of: timed.offset)))) }
        }
    }

    /// Time jumped to `new`.
    mutating func land(at new: Double, cues: [TimedCue]) {
        if Self.startOfDay(new) != startOfDay { marks = [:] }
        position = new
        for timed in cues {
            if timed.offset >= offset - Self.tolerance {
                marks[timed.cue.id] = nil
            } else if marks[timed.cue.id] == nil {
                marks[timed.cue.id] = .skipped
            }
        }
    }

    /// A cue got a new time, or is new. It waits when that is still to come: later than now, or
    /// with time standing still in a frame that starts at `frame` (an offset), in that frame.
    mutating func place(_ timed: TimedCue, frame: Double?) {
        if timed.offset > offset || timed.offset >= (frame ?? .infinity) - Self.tolerance {
            marks[timed.cue.id] = nil
        } else if marks[timed.cue.id] == nil {
            marks[timed.cue.id] = .skipped
        }
    }

    mutating func mark(_ id: UUID, _ mark: Mark?) { marks[id] = mark }

    func isWaiting(_ timed: TimedCue) -> Bool { timed.cue.isOn && marks[timed.cue.id] == nil }

    /// The next cues to run: all of one time.
    func next(in cues: [TimedCue]) -> [TimedCue] {
        guard let first = cues.first(where: isWaiting) else { return [] }
        return cues.filter { isWaiting($0) && $0.offset <= first.offset + Self.tolerance }
    }
}
