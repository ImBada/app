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

/// A Bilibili play-info JSON document seen in a tab. Bilibili plays through MSE and lists its DASH
/// streams in JSON rather than an MPD: the page's server-rendered `window.__playinfo__` (posted by
/// the tracker script; `sourceURL` is then the page URL) or a captured
/// `https://api.bilibili.com/.../playurl` response (`sourceURL` is that API request).
struct WebBrowserObservedPlayInfo: Equatable, Sendable {
    let sourceURL: URL
    /// The tab's address when it was seen. The player fetches the next video's play-info ahead of
    /// time and reuses it after the SPA navigation, so this can differ from the page it serves.
    let pageURL: URL
    let body: Data
    let observedAt: Date

    func match(for page: URL) -> BilibiliPlayInfoParser.Match? {
        BilibiliPlayInfoParser.match(sourceURL: sourceURL, observedOn: pageURL, for: page)
    }
}

struct WebBrowserWaveformRequest: Sendable {
    let pageURL: URL
    let mediaSrc: String?
    let browserDuration: Double
    let observedManifests: [WebBrowserObservedManifest]
    let observedPlayInfos: [WebBrowserObservedPlayInfo]
    let fetcher: WebBrowserInMemoryFetcher?
    let activeSourceID: Int
    /// Videos the page reports; with several, a blob source is not saved (`WebBrowserVideoIdentity`).
    let sourceCount: Int

    init(
        pageURL: URL,
        mediaSrc: String?,
        browserDuration: Double,
        observedManifests: [WebBrowserObservedManifest],
        observedPlayInfos: [WebBrowserObservedPlayInfo] = [],
        fetcher: WebBrowserInMemoryFetcher?,
        activeSourceID: Int = 0,
        sourceCount: Int = 1
    ) {
        self.pageURL = pageURL
        self.mediaSrc = mediaSrc
        self.browserDuration = browserDuration
        self.observedManifests = observedManifests
        self.observedPlayInfos = observedPlayInfos
        self.fetcher = fetcher
        self.activeSourceID = activeSourceID
        self.sourceCount = sourceCount
    }
}

struct WebBrowserWaveformAnalysisResult: Sendable {
    enum Source: Equatable, Sendable {
        case cache
        case browserManifestDASH
        case browserManifestHLS
        case browserDirectMedia
        case browserBilibili
        case ytDLPFallback

        var debugLabel: String {
            switch self {
            case .cache: return "Cache"
            case .browserManifestDASH: return "DASH"
            case .browserManifestHLS: return "HLS"
            case .browserDirectMedia: return "Direct"
            case .browserBilibili: return "Bilibili"
            case .ytDLPFallback: return "yt-dlp"
            }
        }
    }

    let waveform: WaveformData
    /// The decoded audio, for Auto Sync. Nil for a cached waveform whose audio was evicted.
    let referenceAudio: WebBrowserReferenceAudio?
    let source: Source
    let elapsedSeconds: Double

    init(
        waveform: WaveformData,
        referenceAudio: WebBrowserReferenceAudio? = nil,
        source: Source,
        elapsedSeconds: Double = 0
    ) {
        self.waveform = waveform
        self.referenceAudio = referenceAudio
        self.source = source
        self.elapsedSeconds = elapsedSeconds
    }

    init(analyzed: WebBrowserAnalyzedAudio, source: Source, elapsedSeconds: Double = 0) {
        self.init(
            waveform: analyzed.waveform,
            referenceAudio: analyzed.referenceAudio,
            source: source,
            elapsedSeconds: elapsedSeconds
        )
    }
}

/// A web video's whole audio track decoded in RAM (44.1 kHz mono, the format Auto Sync matches
/// against). Compared by identity: each decode is a new reference. Never written to disk.
final class WebBrowserReferenceAudio: Sendable {
    let samples: [Float]
    /// The audio's levels, as a file's waveform has them.
    let levels: WaveformDetail?

    init(samples: [Float], levels: WaveformDetail? = nil) {
        self.samples = samples
        self.levels = levels
    }

    var duration: Double {
        Double(samples.count) / Double(InMemoryAudioDecoder.outputSampleRate)
    }
}

/// What one successful decode yields: the waveform to draw and the audio it was drawn from.
struct WebBrowserAnalyzedAudio: Sendable {
    let waveform: WaveformData
    let referenceAudio: WebBrowserReferenceAudio
}
