import Combine
import CoreGraphics
import Foundation

/// The detected video's `currentTime`, published on its own. It moves several times a second
/// while a video plays; on the tab it would redraw every view that watches the tab, so only the
/// views and the Deck link that need the time watch this.
@MainActor
final class WebBrowserMediaTime: ObservableObject {
    @Published private(set) var seconds: Double = 0

    func update(_ seconds: Double) {
        if self.seconds != seconds { self.seconds = seconds }
    }
}

struct WebBrowserDetectedMedia: Equatable {
    let sourceMode: WebBrowserSourceMode
    let sourceWidth: Int
    let sourceHeight: Int
    let isPlaying: Bool
    let isMuted: Bool
    let volume: Double
    let isLooping: Bool
    let playbackRate: Double
    let currentTime: Double
    let duration: Double
    let isLiveStream: Bool
    let isAdPlaying: Bool
    let sourceCount: Int
    let activeIndex: Int
    let isCORSBlocked: Bool
    var activeSourceID: Int = 0
    var mediaSrc: String = ""

    var resolutionLabel: String? {
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        return "\(sourceWidth)×\(sourceHeight)"
    }

    var isSeekable: Bool {
        sourceMode == .video && !isLiveStream && duration > 0
    }

    func withCurrentTime(_ newTime: Double) -> WebBrowserDetectedMedia {
        WebBrowserDetectedMedia(
            sourceMode: sourceMode,
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            isPlaying: isPlaying,
            isMuted: isMuted,
            volume: volume,
            isLooping: isLooping,
            playbackRate: playbackRate,
            currentTime: newTime,
            duration: duration,
            isLiveStream: isLiveStream,
            isAdPlaying: isAdPlaying,
            sourceCount: sourceCount,
            activeIndex: activeIndex,
            isCORSBlocked: isCORSBlocked,
            activeSourceID: activeSourceID,
            mediaSrc: mediaSrc
        )
    }
}

/// The page's exact playback time and the wall-clock time it was read there. The tracker's
/// `currentTime` is rounded to 0.1 s and arrives late; the Deck's waveform and Auto Sync need
/// milliseconds (`WebBrowserDeckClock` carries it forward).
struct WebBrowserPlaybackClockSample: Equatable {
    /// `<video>.currentTime`, unrounded.
    let mediaTime: Double
    /// When the page read it, in seconds since 1970 (the page's `Date.now()`).
    let wallTime: Double
    let rate: Double
    /// Playing and not seeking or starved, so the time moves on from `mediaTime`.
    let isAdvancing: Bool
    /// `<video>.duration`, unrounded; 0 when unknown or endless.
    var duration: Double = 0
    /// The page read it while the video sought (`<video>.seeking`); never a time VJDeck set.
    var isSeeking = false

    /// The time at `wallTime`: carried on at `rate` while it runs, for at most
    /// `WebBrowserDeckClock.maxPreciseExtrapolation` (past that the page has stalled).
    func mediaTime(atWallTime wallTime: Double) -> Double {
        guard isAdvancing, rate.isFinite, rate > 0 else { return mediaTime }
        let elapsed = min(max(0, wallTime - self.wallTime), WebBrowserDeckClock.maxPreciseExtrapolation)
        return mediaTime + elapsed * rate
    }
}

struct WebBrowserDetectedSourceItem: Identifiable, Equatable {
    static let maxSources = 16
    static let maxAtlasCols = 4
    static let maxAtlasRows = 4
    static let tilePixelWidth = 264
    static let tilePixelHeight = 148

    let id: Int
    let index: Int
    let tileIndex: Int
    let atlasCols: Int
    let atlasRows: Int
    let sourceMode: WebBrowserSourceMode
    let width: Int
    let height: Int
    let isActive: Bool
    let isPlaying: Bool
    let isMuted: Bool
    let isAudible: Bool
    let isPiP: Bool
    let currentTime: Double
    let duration: Double
    let isLiveStream: Bool
    let isCORSBlocked: Bool
    let hasFrame: Bool

    var resolutionLabel: String? {
        guard width > 0, height > 0 else { return nil }
        return "\(width)×\(height)"
    }

    var atlasUVRect: CGRect {
        let cols = max(1, min(Self.maxAtlasCols, atlasCols))
        let rows = max(1, min(Self.maxAtlasRows, atlasRows))
        let clampedTile = max(0, min(tileIndex, cols * rows - 1))
        let col = clampedTile % cols
        let row = clampedTile / cols
        return CGRect(
            x: CGFloat(col) / CGFloat(cols),
            y: CGFloat(row) / CGFloat(rows),
            width: 1.0 / CGFloat(cols),
            height: 1.0 / CGFloat(rows)
        )
    }
}
