import Foundation
import QuartzCore
import os

/// The frames a second the timecode counts in. Whole rates only, so it never skips frame numbers.
enum TimecodeRate: Int, CaseIterable, Sendable {
    case fps24 = 24
    case fps25 = 25
    case fps30 = 30
    case fps48 = 48
    case fps50 = 50
    case fps60 = 60

    static let standard = TimecodeRate.fps60
}

/// Where the timecode comes from. The raw values are saved: never change them.
enum TimecodeSource: String, CaseIterable, Sendable {
    /// It counts on its own while it runs, from 00:00:00:00 or a typed time.
    case generated
    /// The Mac's clock.
    case timeOfDay
}

/// A frame within a day, hours : minutes : seconds : frames.
struct Timecode: Equatable, Sendable {
    static let secondsPerDay: Double = 86_400

    /// Frames since 00:00:00:00, less than a day's.
    let frame: Int
    let rate: TimecodeRate

    /// The frame `seconds` after 00:00:00:00 is in. Past a day it starts again from 0.
    init(seconds: Double, rate: TimecodeRate) {
        let framesPerDay = Int(Self.secondsPerDay) * rate.rawValue
        let seconds = seconds.isFinite ? seconds.truncatingRemainder(dividingBy: Self.secondsPerDay) : 0
        // A frame's own start comes out a rounding error short of it.
        let count = Int((seconds * Double(rate.rawValue) + 1e-4).rounded(.down))
        frame = (count + framesPerDay) % framesPerDay
        self.rate = rate
    }

    /// A typed time: "HH:MM:SS:FF" with `:`, `;`, `.`, `,` or a space between, or only digits.
    /// Read from the right as in editing software, so "10:00" and "1000" are both ten seconds.
    /// Nil when it is no time at `rate`.
    init?(text: String, rate: TimecodeRate) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || ":;., ".contains($0)) }) else { return nil }
        var fields = text.split(omittingEmptySubsequences: false) { !$0.isNumber }.map(String.init)
        if fields.count == 1 {
            guard text.count <= 8 else { return nil }
            let digits = Array(String(repeating: "0", count: 8 - text.count) + text)
            fields = stride(from: 0, to: 8, by: 2).map { String(digits[$0...$0 + 1]) }
        }
        let values = fields.compactMap { $0.count <= 2 ? Int($0) : nil }
        guard fields.count <= 4, values.count == fields.count else { return nil }
        let all = Array(repeating: 0, count: 4 - values.count) + values
        guard all[0] < 24, all[1] < 60, all[2] < 60, all[3] < rate.rawValue else { return nil }
        frame = ((all[0] * 60 + all[1]) * 60 + all[2]) * rate.rawValue + all[3]
        self.rate = rate
    }

    /// When the frame starts, in seconds after 00:00:00:00.
    var seconds: Double { Double(frame) / Double(rate.rawValue) }

    var text: String {
        let (total, frames) = frame.quotientAndRemainder(dividingBy: rate.rawValue)
        return [total / 3600, total / 60 % 60, total % 60, frames]
            .map { $0 < 10 ? "0\($0)" : "\($0)" }
            .joined(separator: ":")
    }
}

/// The app's one timecode, for any time and from any thread. The Timecode window shows it, and
/// what is timed by it reads it here, whether or not the window is open.
///
/// As with `BeatClock`, the main thread swaps the state when something is set and readers work
/// the time out from a copy, so a busy main thread never stops it.
final class TimecodeClock: @unchecked Sendable {
    static let shared = TimecodeClock()

    private struct State {
        var source: TimecodeSource
        var rate: TimecodeRate
        // Generated, which runs on while Time of Day shows.
        var isRunning = false
        /// Its time at `anchorTime` (`CACurrentMediaTime` seconds): the time it counts on from,
        /// or holds while paused.
        var anchorSeconds: Double = 0
        var anchorTime: CFTimeInterval = 0
        /// The latest moment a frame was drawn for since it was last started or set.
        var drawnFor: CFTimeInterval = -.infinity

        func generatedSeconds(at time: CFTimeInterval) -> Double {
            anchorSeconds + (isRunning ? max(0, time - anchorTime) : 0)
        }
    }

    private let state: OSAllocatedUnfairLock<State>
    /// The local time of day at a `CACurrentMediaTime`, in seconds after midnight.
    private let timeOfDay: @Sendable (CFTimeInterval) -> Double

    init(source: TimecodeSource = .generated, rate: TimecodeRate = .standard,
         timeOfDay: @escaping @Sendable (CFTimeInterval) -> Double = TimecodeClock.localTimeOfDay(at:)) {
        state = OSAllocatedUnfairLock(initialState: State(source: source, rate: rate))
        self.timeOfDay = timeOfDay
    }

    /// The timecode at `time` (`CACurrentMediaTime` seconds). Safe from any thread.
    func timecode(at time: CFTimeInterval) -> Timecode {
        timecode(at: time, in: state.withLock { $0 })
    }

    /// The timecode for a frame that reaches the screen at `time`. A pause stops no earlier than
    /// the last one drawn, so the frames already on their way don't show it running back.
    func timecodeToDraw(at time: CFTimeInterval) -> Timecode {
        let state = state.withLock { state in
            if state.isRunning { state.drawnFor = max(state.drawnFor, time) }
            return state
        }
        return timecode(at: time, in: state)
    }

    /// The time as it runs, for what is timed by it.
    struct Reading {
        let source: TimecodeSource
        let rate: TimecodeRate
        /// Whether it goes on with time: Generated may be paused.
        let isMoving: Bool
        /// Seconds after 00:00:00:00. Generated counts on past a day.
        let seconds: Double
    }

    /// The time at `time` (`CACurrentMediaTime` seconds). Safe from any thread.
    func reading(at time: CFTimeInterval) -> Reading {
        let state = state.withLock { $0 }
        switch state.source {
        case .generated:
            return Reading(source: .generated, rate: state.rate, isMoving: state.isRunning, seconds: state.generatedSeconds(at: time))
        case .timeOfDay:
            return Reading(source: .timeOfDay, rate: state.rate, isMoving: true, seconds: timeOfDay(time))
        }
    }

    private func timecode(at time: CFTimeInterval, in state: State) -> Timecode {
        switch state.source {
        case .generated: return Timecode(seconds: state.generatedSeconds(at: time), rate: state.rate)
        case .timeOfDay: return Timecode(seconds: timeOfDay(time), rate: state.rate)
        }
    }

    func setSource(_ source: TimecodeSource) {
        state.withLock { $0.source = source }
    }

    func setRate(_ rate: TimecodeRate) {
        state.withLock { $0.rate = rate }
    }

    /// Runs Generated from where it is, as of `time`.
    func start(at time: CFTimeInterval) {
        state.withLock { state in
            guard !state.isRunning else { return }
            state.isRunning = true
            state.anchorTime = time
            state.drawnFor = -.infinity
        }
    }

    /// Holds Generated where it is at `time`.
    func pause(at time: CFTimeInterval) {
        state.withLock { state in
            state.anchorSeconds = state.generatedSeconds(at: max(time, state.drawnFor))
            state.isRunning = false
        }
    }

    /// Puts Generated at `seconds` as of `time`; it runs on from there, or holds there.
    func locate(to seconds: Double, at time: CFTimeInterval) {
        state.withLock { state in
            state.anchorSeconds = seconds
            state.anchorTime = time
            state.drawnFor = -.infinity
        }
    }

    // MARK: Time of Day

    /// Read from the Mac's clock and time zone each time, so a change to either shows at once.
    static func localTimeOfDay(at time: CFTimeInterval) -> Double {
        secondsAfterMidnight(Date(timeIntervalSinceNow: time - CACurrentMediaTime()), in: .autoupdatingCurrent)
    }

    /// What a clock in `zone` shows at `date`, also on a day it is set forward or back.
    static func secondsAfterMidnight(_ date: Date, in zone: TimeZone) -> Double {
        (date.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: date)))
            .truncatingRemainder(dividingBy: Timecode.secondsPerDay)
    }
}
