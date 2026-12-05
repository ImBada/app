import CoreGraphics
import Foundation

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
