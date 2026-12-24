import Combine
import Foundation
import QuartzCore
import os

/// → A or → B on its way (#243): the crossfader goes to that end over a number of the BPM Clock's
/// beats, or for a cue over seconds. Over beats its place comes from the beats heard since it began, so it ends on its beat whatever the
/// tempo does meanwhile. Each view asks where it is when its frame shows. Safe from any thread.
final class MasterFade: Sendable {
    private struct Start {
        let from: Float
        let span: BeatSpan
    }

    /// 0 goes there at once.
    enum Length: Equatable {
        case beats(Double)
        case seconds(Double)

        var isInstant: Bool {
            switch self {
            case .beats(let length), .seconds(let length): return length <= 0
            }
        }
    }

    let target: Float
    let length: Length
    private let clock: BeatClock
    private let start = OSAllocatedUnfairLock<Start?>(initialState: nil)

    init(to target: Float, length: Length, clock: BeatClock) {
        self.target = target
        self.length = length
        self.clock = clock
    }

    /// Begins it at `time` with the fader at `from`; once begun it stays so. A frame that shows
    /// after its beat may begin it before the main thread does.
    func begin(from: Float, at time: CFTimeInterval) {
        start.withLock { start in
            if start == nil { start = Start(from: from, span: BeatSpan(clock: clock, start: time)) }
        }
    }

    /// Where the fader was when it began.
    var from: Float { start.withLock { $0?.from } ?? target }

    /// 0…1 of the way at `time`.
    private func progress(at time: CFTimeInterval) -> Double {
        guard let span = start.withLock({ $0?.span }), time >= span.start else { return 0 }
        switch length {
        case .beats(let beats) where beats > 0: return min(1, span.elapsed(at: time) / beats)
        case .seconds(let seconds) where seconds > 0: return min(1, (time - span.start) / seconds)
        default: return 1
        }
    }

    func value(at time: CFTimeInterval) -> Float {
        let progress = progress(at: time)
        if progress >= 1 { return target }
        let from = self.from
        return from + (target - from) * Float(progress)
    }

    func hasEnded(at time: CFTimeInterval) -> Bool { progress(at: time) >= 1 }
}

/// Where the crossfader's knob is. A fade moves it every frame, so it is apart from
/// `MasterOutputViewModel`, whose `crossfade` follows only a few times a second: just the knob
/// redraws at that rate.
@MainActor
final class MasterFaderPosition: ObservableObject {
    @Published fileprivate(set) var value: Float = 0.5

    func show(_ value: Float) {
        if value != self.value { self.value = value }
    }
}
