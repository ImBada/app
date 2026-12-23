import Foundation
import QuartzCore

/// The playback clock without audio: the time played since the last play,
/// seek, rate change or loop, at the rate. With audio, that leads instead, and
/// this one keeps where playback last started or was moved to.
///
/// The display link, the outputs and the decoders read it on their own
/// threads. The decoder also restarts it for a loop, and the display link moves
/// it in reverse. Every change is one write under one lock, and no other lock
/// is taken under it.
final class WallClock: @unchecked Sendable {
    /// The clock at one moment.
    struct Reading {
        /// A clock running from `start`, since it jumped at `jumpedAt` (a
        /// loop's restart if `restartedLoop`), until a restart of the loop
        /// from `loopStart` to `loopEnd` ended it.
        struct Pass {
            let offset: Double
            let start: CFTimeInterval
            let rate: Double
            let jumpedAt: CFTimeInterval
            let restartedLoop: Bool
            let loopStart: Double
            let loopEnd: Double?
        }

        let offset: Double
        let start: CFTimeInterval
        let paused: Double
        let rate: Double
        let isPlaying: Bool
        /// When the time last jumped (`restart`), and the clock of the
        /// loop pass the jump ended, if it was a loop's restart.
        let jumpedAt: CFTimeInterval
        let passBefore: Pass?

        /// The playback time at `time` (`CACurrentMediaTime` seconds). Before
        /// the last jump, the time it jumped to: as the audio clock holds a
        /// play's or a seek's position until it is heard, nothing from before
        /// it is shown, at a time before the in point or one never played.
        func time(at time: CFTimeInterval) -> Double {
            isPlaying ? offset + (max(time, jumpedAt) - start) * rate : offset + paused
        }

        /// The time at `time`, before a loop's restart, in the pass it ended.
        /// Before that pass began, the time it jumped to, as `time(at:)`; but
        /// a loop's restart began it: an earlier pass of a loop shorter than
        /// the time back. Wrapped into the loop as that restart left it, as is
        /// a time past its end until the decoder restarted it, shown then as
        /// the next pass.
        func timeInPassBefore(at time: CFTimeInterval) -> Double? {
            guard isPlaying, time < jumpedAt, let pass = passBefore else { return nil }
            let from = pass.restartedLoop ? time : max(time, pass.jumpedAt)
            let before = pass.offset + (from - pass.start) * pass.rate
            guard let end = pass.loopEnd, end > pass.loopStart, before < pass.loopStart || before >= end else {
                return before
            }
            let length = end - pass.loopStart
            let into = (before - pass.loopStart).truncatingRemainder(dividingBy: length)
            return pass.loopStart + (into < 0 ? into + length : into)
        }
    }

    private let lock = NSLock()
    private var _offset: Double = 0
    private var start: CFTimeInterval = 0
    private var paused: Double = 0
    private var _rate: Float = 1.0
    /// When the clock last jumped, whether a loop's restart jumped it, and
    /// the clock of the loop pass such a restart ended (`restart`).
    private var jumpedAt: CFTimeInterval = 0
    private var jumpRestartedLoop = false
    private var passBeforeJump: Reading.Pass?

    var rate: Float { lock.withLock { _rate } }

    /// Where it last started or was moved to. Set, the clock is not started again there.
    var offset: Double {
        get { lock.withLock { _offset } }
        set { lock.withLock { _offset = newValue } }
    }

    func reading(isPlaying: Bool) -> Reading {
        lock.withLock {
            Reading(offset: _offset, start: start, paused: paused, rate: Double(_rate), isPlaying: isPlaying,
                    jumpedAt: jumpedAt, passBefore: passBeforeJump)
        }
    }

    /// Starts the clock at `offset` now, and at `rate` if given, in one write.
    /// Between separate writes the threads that read it would take the new
    /// offset with the old start time, a time anywhere in the clip.
    ///
    /// A rate change carries the time on (`continuing`). Anything else (load,
    /// play, stop, a seek, a loop's restart) jumps it, and a view drawing for
    /// before the jump (a negative fine offset) is not given a time carried
    /// back from the new start (`Reading`). `endsPassOf`: the jump is a
    /// loop's restart, and such a time is in the pass it ended, of that loop
    /// (its range then: an edit after the restart applies to the new pass).
    func restart(at offset: Double, rate: Float? = nil, continuing: Bool = false,
                 endsPassOf loop: (start: Double, end: Double?)? = nil) {
        let now = CACurrentMediaTime()
        lock.withLock {
            if !continuing {
                passBeforeJump = loop.map {
                    Reading.Pass(offset: _offset, start: start, rate: Double(_rate),
                                 jumpedAt: jumpedAt, restartedLoop: jumpRestartedLoop,
                                 loopStart: $0.start, loopEnd: $0.end)
                }
                jumpedAt = now
                jumpRestartedLoop = loop != nil
            }
            _offset = offset
            paused = 0
            start = now
            if let rate { _rate = rate }
        }
    }

    /// Moves the clock without starting it over: a scrub or a scratch, which
    /// ends with a seek. Paused, it stands there; else it goes on from there.
    func move(to offset: Double) {
        lock.withLock {
            _offset = offset
            paused = 0
            start = CACurrentMediaTime()
        }
    }

    /// Keeps the time played so far, for readings while not playing.
    func pause() {
        lock.withLock { paused = (CACurrentMediaTime() - start) * Double(_rate) }
    }
}
