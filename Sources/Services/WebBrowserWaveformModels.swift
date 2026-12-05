import Foundation

struct WebBrowserInMemoryFetchResponse: Sendable {
    let data: Data
    let statusCode: Int
    let mimeType: String?
    /// URL that produced the body after redirects; nil means the request URL.
    let finalURL: URL?
    /// Raw `Content-Range` response header, if any.
    let contentRange: String?
    let expectedTotalBytes: Int64

    init(
        data: Data,
        statusCode: Int,
        mimeType: String?,
        finalURL: URL? = nil,
        contentRange: String? = nil,
        expectedTotalBytes: Int64
    ) {
        self.data = data
        self.statusCode = statusCode
        self.mimeType = mimeType
        self.finalURL = finalURL
        self.contentRange = contentRange
        self.expectedTotalBytes = expectedTotalBytes
    }
}

/// A parsed `Content-Range: bytes <start>-<end>/<total|*>` header.
struct HTTPContentRange: Equatable, Sendable {
    let start: Int64
    let end: Int64
    let total: Int64?

    var length: Int64 { end - start + 1 }

    init?(headerValue: String?) {
        guard let headerValue else { return nil }
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst("bytes ".count).trimmingCharacters(in: .whitespaces)
        let rangeAndTotal = spec.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard rangeAndTotal.count == 2 else { return nil }
        let bounds = rangeAndTotal[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]),
              start >= 0, end >= start,
              end < Int64.max else {
            return nil
        }
        let totalText = rangeAndTotal[1]
        let total: Int64?
        if totalText == "*" {
            total = nil
        } else {
            guard let parsedTotal = Int64(totalText), parsedTotal > end else { return nil }
            total = parsedTotal
        }
        self.start = start
        self.end = end
        self.total = total
    }
}

/// Fetches an http(s) resource purely into RAM (zero disk cache, origin-scoped read-only cookies).
typealias WebBrowserInMemoryFetcher = @Sendable (
    _ url: URL,
    _ headers: [String: String],
    _ maxBytes: Int
) async -> WebBrowserInMemoryFetchResponse?

struct WebBrowserObservedManifest: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case hls
        case dash
    }

    let url: URL
    let mimeType: String
    let body: Data
    let headers: [String: String]
    let observedAt: Date

    var kind: Kind? {
        let lowerMime = mimeType.lowercased()
        if lowerMime.contains("mpegurl") { return .hls }
        if lowerMime.contains("dash+xml") { return .dash }

        let lowerPath = url.path.lowercased()
        if lowerPath.hasSuffix(".m3u8") { return .hls }
        if lowerPath.hasSuffix(".mpd") { return .dash }

        if let prefix = (String(data: body.prefix(256), encoding: .utf8)
            ?? String(data: body.prefix(256), encoding: .isoLatin1))?
            .trimmingCharacters(in: .whitespacesAndNewlines) {
            if prefix.hasPrefix("#EXTM3U") { return .hls }
            if prefix.contains("<MPD") { return .dash }
        }
        return nil
    }
}

struct WebBrowserWaveformRequest: Sendable {
    let pageURL: URL
    let mediaSrc: String?
    let browserDuration: Double
    let observedManifests: [WebBrowserObservedManifest]
    let fetcher: WebBrowserInMemoryFetcher?
    let activeSourceID: Int

    init(
        pageURL: URL,
        mediaSrc: String?,
        browserDuration: Double,
        observedManifests: [WebBrowserObservedManifest],
        fetcher: WebBrowserInMemoryFetcher?,
        activeSourceID: Int = 0
    ) {
        self.pageURL = pageURL
        self.mediaSrc = mediaSrc
        self.browserDuration = browserDuration
        self.observedManifests = observedManifests
        self.fetcher = fetcher
        self.activeSourceID = activeSourceID
    }
}

struct WebBrowserWaveformAnalysisResult: Sendable {
    enum Source: Equatable, Sendable {
        case cache
        case browserManifestDASH
        case browserManifestHLS
        case browserDirectMedia
        case ytDLPFallback

        var debugLabel: String {
            switch self {
            case .cache: return "Cache"
            case .browserManifestDASH: return "DASH"
            case .browserManifestHLS: return "HLS"
            case .browserDirectMedia: return "Direct"
            case .ytDLPFallback: return "yt-dlp"
            }
        }
    }

    let waveform: WaveformData
    let source: Source
    let elapsedSeconds: Double

    init(waveform: WaveformData, source: Source, elapsedSeconds: Double = 0) {
        self.waveform = waveform
        self.source = source
        self.elapsedSeconds = elapsedSeconds
    }
}
