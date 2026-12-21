import Foundation
import QuartzCore
import os

/// The page's latest exact time, readable from any thread. The tab writes it as reports come in;
/// the deck waveform reads it on its render thread.
final class WebBrowserPlaybackClockStore: Sendable {
    private let sample = OSAllocatedUnfairLock<WebBrowserPlaybackClockSample?>(initialState: nil)

    var current: WebBrowserPlaybackClockSample? { sample.withLock { $0 } }

    func set(_ value: WebBrowserPlaybackClockSample?) {
        sample.withLock { $0 = value }
    }
}

/// A linked web video's time. The deck waveform reads it on its render thread at the moment a
/// frame appears; the Deck clock reads it too, so both show the same time.
///
/// The time is the page's exact clock sample, carried forward while the video plays. A seek the
/// tab makes holds the sample at its target until the page reports from there. While a scratch
/// seek waits to be sent, the time is the link's clock, which jumped there already.
final class WebBrowserDeckClock: Sendable {
    /// What the link knows, copied in on the main thread whenever it changes.
    struct LinkState: Equatable, Sendable {
        var hasVideo = false
        var duration: Double = 0
        var playbackRange: PlaybackRange?
        /// The link's own clock: the time last reported (or sought to), from `anchorUptime`.
        var anchorTime: Double = 0
        var anchorUptime: CFTimeInterval = 0
        /// The tab's effective rate, which the page plays at from `rateWallTime`.
        var rate: Double = 1
        var rateWallTime: Double = -.infinity
        /// The time then, carried from the sample read at `rateSampleWallTime` (nil: none ran),
        /// so the rate changes made since that sample add up.
        var rateMediaTime: Double = 0
        var rateSampleWallTime: Double?
        var isPlaying = false
        /// The page loops the video at the range's end (or the video's): see `reading`.
        var isLooping = false
        /// A scratch seek the tab has not been sent yet: the page's time is from before it.
        var followsLink = false
    }

    struct Reading: Equatable {
        let seconds: Double
        /// How fast `seconds` moves on from here; 0 when it holds.
        let rate: Double
    }

    /// An exact time is carried forward this long at most: the page sends one at least every
    /// ~180 ms while its time moves, so past this it has stalled.
    static let maxPreciseExtrapolation: Double = 0.6
    /// The link's clock holds after this long without a report (see `WebBrowserDeckLink`).
    static let maxExtrapolation: CFTimeInterval = 0.8

    /// A frame the Deck's waveform drew: the time it showed for the vsync at `target`, its lead
    /// included, and how fast that time moved.
    struct DrawnFrame: Equatable, Sendable {
        let seconds: Double
        let target: CFTimeInterval
        let rate: Double
    }

    /// A waveform not drawn for this long leaves no frame to keep (a hidden window).
    static let drawnFrameMaxAge: CFTimeInterval = 0.5

    private let link = OSAllocatedUnfairLock(initialState: LinkState())
    /// The waveform's last frame, and the count of times it was forgotten (`forgetDrawnFrame`).
    private struct DrawnState {
        var frame: DrawnFrame?
        var generation = 0
    }

    private let drawn = OSAllocatedUnfairLock(initialState: DrawnState())
    private let samples: WebBrowserPlaybackClockStore

    init(samples: WebBrowserPlaybackClockStore) {
        self.samples = samples
    }

    func update(_ state: LinkState) {
        link.withLock { $0 = state }
    }

    /// A scratch seek the Deck has not sent the tab yet.
    var followsLink: Bool { link.withLock { $0.followsLink } }

    /// Read before the time a frame draws, and passed back to `noteDrawn` with it.
    var drawGeneration: Int { drawn.withLock { $0.generation } }

    /// Notes the time the Deck's waveform drew for the vsync at `target` (render thread). Dropped
    /// if the frame was forgotten since `generation` was read: drawn from an earlier time.
    func noteDrawn(seconds: Double, at target: CFTimeInterval, rate: Double, generation: Int) {
        guard seconds.isFinite, target.isFinite else { return }
        let frame = DrawnFrame(seconds: seconds, target: target, rate: rate.isFinite ? max(0, rate) : 0)
        drawn.withLock { state in
            guard state.generation == generation else { return }
            state.frame = frame
        }
    }

    /// Forgets the frame the waveform drew last, once the video moves elsewhere (a seek, another
    /// source): a pause then keeps no time from before. Call after the move shows in `reading`, so
    /// a frame drawn from before it is dropped.
    func forgetDrawnFrame() {
        drawn.withLock { state in
            state.generation &+= 1
            state.frame = nil
        }
    }

    /// The frame the waveform drew last; nil if it has not drawn one since it was forgotten.
    var lastDrawnFrame: DrawnFrame? { drawn.withLock { $0.frame } }

    /// How close to where a playing video stops (the range end, else the video's end) a pause
    /// keeps the page's own time: resumed this close to it, the page starts over at the in point.
    static let heldTimeEndMargin: Double = 0.05
    /// How far the time a pause keeps may be from the video's time now. A frame draws its lead
    /// ahead (a negative fine offset behind) and eases into each new exact time; further off, the
    /// video moved without the waveform drawing it (the page's own seek bar, while the Deck's
    /// window was hidden), or looped since.
    static let heldTimeMaxDrift: Double = 0.5

    /// Where a pause taking over at `now` keeps the video: where the waveform's frame for the
    /// coming vsync shows it, its lead (`PresentationLatency`) included, so the waveform does
    /// not step back by the lead. Resuming then skips the audio the lead drew ahead, as a local
    /// file's pause does (`PCMAudioEngine.heldPositionLocked`). Nil unless the waveform drew a
    /// running time within `drawnFrameMaxAge`: a held time, or no waveform, keeps the page's.
    /// Nil too within `heldTimeEndMargin` of where the video stops, or `heldTimeMaxDrift` from
    /// its time now; not before the playback range's start (a negative fine offset draws behind).
    func heldTime(at now: CFTimeInterval) -> Double? {
        guard let frame = lastDrawnFrame, frame.rate > 0, now - frame.target <= Self.drawnFrameMaxAge else {
            return nil
        }
        var seconds = frame.seconds + frame.rate * max(0, now - frame.target)
        guard let current = reading(atUptime: now), abs(seconds - current.seconds) <= Self.heldTimeMaxDrift else {
            return nil
        }
        let state = link.withLock { $0 }
        let duration = samples.current.map { $0.duration > 0 ? $0.duration : state.duration } ?? state.duration
        if let limit = Self.limit(from: seconds, playing: true, duration: duration, range: state.playbackRange),
           seconds >= limit - Self.heldTimeEndMargin {
            return nil
        }
        // Paused before the in point, the page would resume from there.
        if let loop = Self.loop(duration: duration, range: state.playbackRange), state.playbackRange != nil {
            seconds = max(seconds, loop.start)
        }
        return max(0, seconds)
    }

    /// The time heard `lead` seconds after `uptime`, for a frame aimed at `uptime` that reaches
    /// the screen that much later (`PresentationLatency`). A negative lead (a negative fine
    /// offset) takes the time back at its rate: the page's time is carried only forward.
    func reading(atUptime uptime: CFTimeInterval, lead: Double) -> Reading? {
        let lead = lead.isFinite ? lead : 0
        guard let reading = reading(atUptime: uptime + max(0, lead)) else { return nil }
        guard lead < 0 else { return reading }
        return Reading(seconds: max(0, reading.seconds + lead * reading.rate), rate: reading.rate)
    }

    /// The video's time at `uptime` (`CACurrentMediaTime`); nil without a video.
    func reading(atUptime uptime: CFTimeInterval) -> Reading? {
        reading(atUptime: uptime, wallTime: Date().timeIntervalSince1970 + (uptime - CACurrentMediaTime()))
    }

    func reading(atUptime uptime: CFTimeInterval, wallTime: Double) -> Reading? {
        let state = link.withLock { $0 }
        guard state.hasVideo else { return nil }
        let base: Double
        var seconds: Double
        var rate: Double
        let plays: Bool
        // The link's length is the page's report, rounded to a tenth of a second.
        var duration = state.duration
        if !state.followsLink, let sample = samples.current {
            if duration > 0, sample.duration > 0 { duration = sample.duration }
            base = sample.mediaTime
            seconds = base
            rate = 0
            let running = sample.isAdvancing ? sample : Self.loopSeek(sample, state: state, duration: duration)
            plays = running != nil
            if let running, let carried = Self.carried(running, state: state, to: wallTime) {
                seconds = carried.seconds
                if wallTime - sample.wallTime < Self.maxPreciseExtrapolation { rate = carried.rate }
            }
        } else {
            base = state.anchorTime
            seconds = base
            rate = 0
            plays = state.isPlaying && !state.followsLink
            if state.isPlaying {
                let elapsed = min(max(0, uptime - state.anchorUptime), Self.maxExtrapolation)
                seconds += elapsed * state.rate
                // A scratch is a run of seeks: each shows at once, like the ones the tab was sent.
                if uptime - state.anchorUptime < Self.maxExtrapolation, !state.followsLink { rate = state.rate }
            }
        }
        if let limit = Self.limit(from: base, playing: plays, duration: duration, range: state.playbackRange),
           seconds >= limit {
            if plays, state.isLooping, let loop = Self.loop(duration: duration, range: state.playbackRange) {
                // The page loops there: the time past the end goes on from the start, as it is
                // heard, rather than wait at the end for the page to report from there. A view
                // drawing ahead (`PresentationLatency`) gets to the end that much before the page
                // does; a video with few frames is looped up to a timeupdate late, and its time
                // read past the end meanwhile.
                seconds = loop.start + (seconds - loop.end).truncatingRemainder(dividingBy: loop.end - loop.start)
            } else {
                seconds = limit
                rate = 0
            }
        }
        return Reading(seconds: max(0, seconds), rate: rate.isFinite ? max(0, rate) : 0)
    }

    /// How close to the loop's start a held time is the page's own loop seek (see `loopSeek`).
    static let loopSeekTolerance: Double = 0.05

    /// A time the page read while it sought to the loop's start, looping a playing video, taken
    /// as running from there; nil for any other held time (paused, starved, a seek VJDeck set).
    /// Held, it would read as a pause until the seek is done: the BPM Clock would run on from
    /// before the loop meanwhile.
    private static func loopSeek(
        _ sample: WebBrowserPlaybackClockSample, state: LinkState, duration: Double
    ) -> WebBrowserPlaybackClockSample? {
        guard sample.isSeeking, state.isPlaying, state.isLooping,
              let loop = loop(duration: duration, range: state.playbackRange),
              abs(sample.mediaTime - loop.start) < loopSeekTolerance else { return nil }
        return WebBrowserPlaybackClockSample(mediaTime: sample.mediaTime, wallTime: sample.wallTime, rate: sample.rate,
                                             isAdvancing: true, duration: sample.duration)
    }

    /// The span a looping video plays over: the playback range, else the whole video. Nil
    /// without a length.
    static func loop(duration: Double, range: PlaybackRange?) -> (start: Double, end: Double)? {
        guard duration > 0 else { return nil }
        let start = (range?.start ?? 0) * duration
        let end = (range?.end ?? 1) * duration
        return end > start ? (start, end) : nil
    }

    /// How far a video's time runs from `base`: the range end while it plays or sits inside the
    /// range (the page loops or stops a playing video there, though it may read a time a little
    /// past it first; only a paused video stays past it), else the video's end. Nil without one.
    static func limit(from base: Double, playing: Bool, duration: Double, range: PlaybackRange?) -> Double? {
        guard duration > 0 else { return nil }
        if let range {
            let end = range.end * duration
            if playing || base <= end + 0.05 { return end }
        }
        return duration
    }

    /// The exact time at `wallTime`, carried from the sample read before it, and the sample's
    /// read time; nil unless the video runs. The link notes it when the Deck changes the rate.
    func carriedTime(atWallTime wallTime: Double) -> (seconds: Double, sampleWallTime: Double)? {
        let state = link.withLock { $0 }
        guard let sample = samples.current, let carried = Self.carried(sample, state: state, to: wallTime) else {
            return nil
        }
        return (carried.seconds, sample.wallTime)
    }

    /// A running sample carried to `wallTime` (for at most `maxPreciseExtrapolation`): at its own
    /// rate, then from the Deck's last rate change at the Deck's rate.
    private static func carried(
        _ sample: WebBrowserPlaybackClockSample, state: LinkState, to wallTime: Double
    ) -> (seconds: Double, rate: Double)? {
        guard sample.isAdvancing, sample.rate.isFinite, sample.rate > 0 else { return nil }
        let end = min(max(wallTime, sample.wallTime), sample.wallTime + maxPreciseExtrapolation)
        let change = state.rateWallTime
        guard change > sample.wallTime, end > change else {
            return (sample.mediaTime(atWallTime: wallTime), sample.rate)
        }
        // Carried from this sample when the rate changed, so the changes before count too; a
        // sample the page read before the change ran at its own rate until then.
        let atChange = state.rateSampleWallTime == sample.wallTime
            ? state.rateMediaTime
            : sample.mediaTime + (change - sample.wallTime) * sample.rate
        return (atChange + (end - change) * state.rate, state.rate)
    }

    /// Carries the time from frame to frame at its rate and eases into each new reading, so a
    /// new exact time from the page (every ~180 ms) bends the waveform's motion instead of
    /// stepping it. A held time, a seek, a loop and a gap between frames show at once.
    struct Smoother {
        /// How quickly a difference from the reading closes.
        static let easingTime: Double = 0.1
        /// A difference this large is a seek, not drift.
        static let snapDistance: Double = 0.25
        /// Behind by this much is a loop or a seek back, not drift: longer than the link's own
        /// clock corrects by, short enough that a playback range over about 0.15 s loops at once.
        static let backwardSnapDistance: Double = 0.095
        /// Frames further apart than this start over from the reading.
        static let maxGap: CFTimeInterval = 0.25

        private var shown: Double?
        private var lastUptime: CFTimeInterval = 0

        mutating func seconds(for reading: Reading, at uptime: CFTimeInterval) -> Double {
            let dt = uptime - lastUptime
            if let shown, dt == 0 { return shown }
            lastUptime = uptime
            guard reading.rate > 0, let shown, dt > 0, dt <= Self.maxGap else {
                self.shown = reading.seconds
                return reading.seconds
            }
            let carried = shown + reading.rate * dt
            let difference = reading.seconds - carried
            guard difference <= Self.snapDistance, difference >= -Self.backwardSnapDistance else {
                self.shown = reading.seconds
                return reading.seconds
            }
            // Eased back by more than it carries on (a slow rate), it holds instead of stepping back.
            let next = max(shown, carried + difference * (1 - exp(-dt / Self.easingTime)))
            self.shown = next
            return next
        }

        mutating func reset() {
            shown = nil
        }
    }
}
