import Foundation
import Metal
import QuartzCore
import os

/// How long after its display link's target time a Metal layer's frames reach the screen, so
/// drawing that moves with the music (video, waveforms, the BPM Clock's beat) can show what is
/// heard when the frame appears rather than when the display link aimed it.
///
/// Each layer measures its own frames, as the delay depends on the path to the screen: a window's
/// frames go through the window server and usually show two or three refreshes after the target,
/// a full-screen layer's one, and more under load. `track` asks Metal when each frame appeared.
/// Windows also ask for the refresh their frames show at (`presentTime`), so those on one
/// display show together and the delay holds still.
/// `lead` is the recent delays' trimmed mean, followed slowly so a change bends the motion instead
/// of stepping it, plus `fineOffset` from Settings for what Metal can't see, such as the display's
/// own processing.
final class PresentationLatency: @unchecked Sendable {
    /// Seconds added to every layer's lead, set in Settings (Output › Display Timing): positive
    /// draws the music further on, for a picture that still shows late; negative, less far.
    static var fineOffset: Double {
        get { offsetStore.withLock { $0 } }
        set { offsetStore.withLock { $0 = clampedOffset(newValue) } }
    }
    static let fineOffsetRange: ClosedRange<Double> = -0.1...0.1
    static let fineOffsetKey = "displayTimingOffset"

    static func clampedOffset(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        return min(max(seconds, fineOffsetRange.lowerBound), fineOffsetRange.upperBound)
    }

    /// The newest delays the estimate comes from: about a second at 60 Hz.
    static let sampleCount = 60
    /// The share of the samples left out at each end before averaging: a stalled frame or a
    /// burst of quick ones doesn't move the estimate.
    static let trimFraction = 0.2
    /// Delays outside this are a stall or a timing glitch, not the path to the screen.
    static let delayRange: ClosedRange<Double> = -0.005...0.25
    /// The furthest a frame can be drawn ahead of its vsync.
    static var longestLead: Double { delayRange.upperBound + fineOffsetRange.upperBound }
    /// Until this many delays have come in, the lead takes the estimate as it is.
    static let settleCount = 8
    /// How fast a settled lead follows the estimate, in seconds per second: while it catches up,
    /// timed drawing runs at most 2 % fast or slow.
    static let maximumSlew = 0.02
    /// Frames further apart than this take the estimate as it is: nothing moved on screen between.
    static let maximumGap: CFTimeInterval = 0.5

    /// When a window's frame drawn for `target` should show, on a display refreshing every
    /// `period`: half a refresh before the second one after `target`, so that one shows it.
    ///
    /// Presented as soon as they are ready, frames show one to three refreshes after their target,
    /// a number each window holds for seconds and then changes on its own. Two is what windows
    /// mostly take anyway and leaves the GPU a refresh to spare, so every window makes it. Three
    /// would hold more drawables than a layer has, at 60 Hz dropping a frame in four. Displays of
    /// about 30 Hz take one: the GPU has time enough, and a second would show late.
    static func windowPresentTime(target: CFTimeInterval, period: CFTimeInterval) -> CFTimeInterval {
        target + period * (period < 1.0 / 40 ? 1.5 : 0.5)
    }

    /// This many frames in a row that never showed: the layer is off screen, or stuck.
    static let unshownLimit = 6

    /// `windowPresentTime` for this view's next frame, or nil to show it as soon as it is ready.
    ///
    /// Nil until a frame shows. The system drops frames early from a layer that has none on
    /// screen, so ones that ask for the second refresh would be gone before it came, every one
    /// of them, and the window would stay empty.
    ///
    /// Nil too while the view's frames also go out over Syphon (`publishing`). When a window gets
    /// covered, the system holds on to frames that ask for a time, and the next drawable takes a
    /// second to come: nobody sees the window meanwhile, but the Syphon output would freeze.
    func presentTime(target: CFTimeInterval, period: CFTimeInterval, publishing: Bool = false) -> CFTimeInterval? {
        guard !publishing, samples.withLock({ $0.shows }) else { return nil }
        return Self.windowPresentTime(target: target, period: period)
    }

    /// Call when the view starts drawing to a layer that is new or was off screen.
    func layerStarted() {
        samples.withLock { $0.shows = false }
    }

    func noteFrame(shown: Bool) {
        samples.withLock {
            $0.unshown = shown ? 0 : $0.unshown + 1
            if shown { $0.shows = true } else if $0.unshown >= Self.unshownLimit { $0.shows = false }
        }
    }

    private static let offsetStore = OSAllocatedUnfairLock(
        initialState: clampedOffset(UserDefaults.standard.double(forKey: fineOffsetKey)))
    /// The last estimate any layer made: where a new layer starts until its own frames show.
    private static let lastEstimate = OSAllocatedUnfairLock<Double?>(initialState: nil)
    private static let logger = Logger(subsystem: "VJDeck", category: "DisplayLatency")

    private struct Samples {
        var delays: [Double] = []
        var next = 0
        var received = 0
        var estimate: Double?
        var logged: Double?
        var loggedAt: CFTimeInterval = -.infinity
        /// Whether the layer's frames reach the screen, and how many in a row did not.
        var shows = false
        var unshown = 0
    }

    private let name: String
    // Written from Metal's presented handlers, read on the render thread.
    private let samples = OSAllocatedUnfairLock(initialState: Samples())
    // Render thread only.
    private var lead: Double?
    private var leadTime: CFTimeInterval = 0

    /// `name` labels the log line written when the estimate moves.
    init(name: String) {
        self.name = name
    }

    /// Measures when `drawable`, drawn for `target`, reaches the screen. Call before presenting it.
    func track(_ drawable: MTLDrawable, target: CFTimeInterval) {
        drawable.addPresentedHandler { [weak self] drawable in
            let shown = drawable.presentedTime
            // 0: the frame never showed (a hidden window, a replaced drawable).
            self?.noteFrame(shown: shown > 0)
            guard shown > 0 else { return }
            self?.add(delay: shown - target, at: shown)
        }
    }

    /// Seconds after `target` that the frame drawn for it shows, `fineOffset` included: draw it
    /// for `target + lead(at: target)`. Render thread only, once per frame.
    func lead(at target: CFTimeInterval) -> Double {
        let (own, settled) = samples.withLock { ($0.estimate, $0.received >= Self.settleCount) }
        // Until its own frames show (a window behind others, or opened before any layer
        // measured), it goes by the latest estimate of any layer, not the one there was when it
        // started: Master's views lend their lead to the decks they draw (`ownViewLead`).
        let borrowed = own == nil ? Self.lastEstimate.withLock { $0 } : nil
        if let estimate = own ?? borrowed {
            let follows = own != nil ? settled : lead != nil
            if let current = lead, follows, target - leadTime <= Self.maximumGap {
                let step = max(0, target - leadTime) * Self.maximumSlew
                lead = current + min(max(estimate - current, -step), step)
            } else {
                lead = estimate
            }
        } else if lead == nil {
            lead = 0
        }
        leadTime = target
        return (lead ?? 0) + Self.fineOffset
    }

    /// The trimmed mean of the recent delays; nil before any came in.
    var estimate: Double? {
        samples.withLock { $0.estimate }
    }

    func add(delay: Double, at time: CFTimeInterval = CACurrentMediaTime()) {
        guard Self.delayRange.contains(delay) else { return }
        let (estimate, log) = samples.withLock { state -> (Double, Bool) in
            if state.delays.count < Self.sampleCount {
                state.delays.append(delay)
            } else {
                state.delays[state.next] = delay
            }
            state.next = (state.next + 1) % Self.sampleCount
            state.received += 1
            let estimate = Self.trimmedMean(state.delays)
            state.estimate = estimate
            // Logged when it settles and when it moves by a few milliseconds, at most every 2 s.
            let moved = state.logged.map { abs($0 - estimate) >= 0.004 } ?? (state.received == Self.settleCount)
            guard moved, time - state.loggedAt >= 2 else { return (estimate, false) }
            state.logged = estimate
            state.loggedAt = time
            return (estimate, true)
        }
        Self.lastEstimate.withLock { $0 = estimate }
        if log {
            Self.logger.notice("\(self.name, privacy: .public): frames show \(estimate * 1000, format: .fixed(precision: 1), privacy: .public) ms after their target")
        }
    }

    static func trimmedMean(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let trim = Int(Double(sorted.count) * trimFraction)
        let kept = sorted[trim..<(sorted.count - trim)]
        return kept.reduce(0, +) / Double(kept.count)
    }
}

extension MTLCommandBuffer {
    /// Shows `drawable` at `time` (`CACurrentMediaTime` seconds) or the first refresh after it that
    /// the frame is ready for; without a time, as soon as it is ready.
    func present(_ drawable: MTLDrawable, at time: CFTimeInterval?) {
        if let time { present(drawable, atTime: time) } else { present(drawable) }
    }
}
