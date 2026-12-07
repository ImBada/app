import Foundation

/// Names a web video so its saved waveform and cues are found again in a later session.
///
/// Unlike the in-memory waveform key, it leaves out what changes between visits or sessions:
/// the page's tracking and start-time query items, a YouTube video's playlist context, the
/// page script's source number, and a direct media address's signing and expiry query items.
struct WebBrowserVideoIdentity: Equatable {
    /// `youtube:<id>`, or the page address without volatile parts (`pageIdentity(_:)`).
    let page: String
    /// A direct http(s) media address without its signing items; empty for blob/MSE sources.
    let media: String
    let duration: Double

    /// Reports within this many seconds of each other are the same video (players refine the
    /// length while loading).
    static let durationTolerance: Double = 2.0

    /// Nil for a page that is not on the web, a duration that is not a finite, positive number, or
    /// a page that plays several videos with nothing stable to tell them apart: a blob source
    /// among `sourceCount > 1` on a page that is not a YouTube video page (a feed, for example).
    init?(pageURL: URL, mediaSrc: String?, duration: Double, sourceCount: Int = 1) {
        guard duration.isFinite, duration > 0, duration < Double(Int.max / 2),
              let page = Self.pageIdentity(pageURL) else { return nil }
        let isYouTubeVideo = Self.youTubeVideoID(pageURL) != nil
        let media = isYouTubeVideo ? "" : Self.mediaIdentity(mediaSrc)
        if media.isEmpty && !isYouTubeVideo && sourceCount > 1 { return nil }
        self.page = page
        self.media = media
        self.duration = duration
    }

    /// The file name key a new save uses: the length rounded to whole seconds.
    var storageKey: String {
        key(roundedDuration: Int(duration.rounded()))
    }

    /// Keys to look a saved video up under, nearest first: every rounded length within
    /// `durationTolerance`, since the same video may have reported a slightly different one.
    var lookupKeys: [String] {
        let lowest = max(0, Int((duration - Self.durationTolerance).rounded()))
        let highest = Int((duration + Self.durationTolerance).rounded())
        guard lowest <= highest else { return [storageKey] }
        return (lowest...highest)
            .sorted { abs(Double($0) - duration) < abs(Double($1) - duration) }
            .map { key(roundedDuration: $0) }
    }

    func isSameVideo(as other: WebBrowserVideoIdentity) -> Bool {
        page == other.page && media == other.media
            && abs(duration - other.duration) <= Self.durationTolerance
    }

    private func key(roundedDuration: Int) -> String {
        "v1|\(page)|\(media)|\(roundedDuration)"
    }

    /// `youtube:<id>` for a YouTube video page (watch, shorts, embed, live, youtu.be), else the
    /// lowercased host without `www.`, the port, the path, and the query without tracking or
    /// start-time items, sorted. The scheme is left out: http and https show the same video.
    static func pageIdentity(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let rawHost = components.host?.lowercased(), !rawHost.isEmpty else { return nil }
        if let videoID = youTubeVideoID(url) {
            return "youtube:\(videoID)"
        }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let port = components.port.map { ":\($0)" } ?? ""
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let query = (components.percentEncodedQueryItems ?? [])
            .filter { !isVolatileQueryName($0.name) }
            .map { item in item.value.map { "\(item.name)=\($0)" } ?? item.name }
            .sorted()
            .joined(separator: "&")
        return query.isEmpty ? "\(host)\(port)\(path)" : "\(host)\(port)\(path)?\(query)"
    }

    /// The 11-character video ID of a YouTube video page, or nil.
    static func youTubeVideoID(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let host = components.host?.lowercased() else { return nil }
        let pathParts = components.path.split(separator: "/").map(String.init)
        let candidate: String?
        if host == "youtu.be" || host == "www.youtu.be" {
            candidate = pathParts.first
        } else if isYouTubeHost(host) {
            if pathParts.first == "watch" {
                candidate = components.queryItems?.first(where: { $0.name == "v" })?.value
            } else if pathParts.count >= 2, ["shorts", "embed", "live", "v"].contains(pathParts[0]) {
                candidate = pathParts[1]
            } else {
                candidate = nil
            }
        } else {
            candidate = nil
        }
        guard let candidate, isYouTubeVideoID(candidate) else { return nil }
        return candidate
    }

    /// Path words that sit where an ID would but pick a playlist or a channel's stream
    /// (`/embed/videoseries?list=…`, `/embed/live_stream?channel=…`).
    private static let reservedYouTubePathNames: Set<String> = ["videoseries", "live_stream"]

    private static func isYouTubeHost(_ host: String) -> Bool {
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return ["youtube.com", "m.youtube.com", "music.youtube.com", "youtube-nocookie.com"].contains(bareHost)
    }

    private static func isYouTubeVideoID(_ value: String) -> Bool {
        value.count == 11 && !reservedYouTubePathNames.contains(value.lowercased()) && value.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" || $0 == "_"
        }
    }

    /// Query items that only record where a visit came from or where playback starts.
    private static func isVolatileQueryName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "t" || VJDeckMediaPageIdentity.isTrackingQueryName(lower)
    }

    /// Host, path and query of a direct http(s) media address, without tracking, `t` and known
    /// signing and expiry items, which change between loads. Empty for
    /// blob/MSE sources, whose address changes on every load. An unknown signing item only makes
    /// the video miss its saved state; it never merges two videos.
    private static func mediaIdentity(_ mediaSrc: String?) -> String {
        guard let url = WebBrowserWaveformService.directHTTPMediaURL(from: mediaSrc),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let host = components.host?.lowercased() else { return "" }
        let port = components.port.map { ":\($0)" } ?? ""
        let query = (components.percentEncodedQueryItems ?? [])
            .filter { !isVolatileQueryName($0.name) && !isSigningQueryName($0.name) }
            .map { item in item.value.map { "\(item.name)=\($0)" } ?? item.name }
            .sorted()
            .joined(separator: "&")
        let path = "\(host)\(port)\(components.percentEncodedPath)"
        return query.isEmpty ? path : "\(path)?\(query)"
    }

    private static let signingQueryNames: Set<String> = [
        "token", "auth", "auth_key", "authkey", "signature", "sig", "sign", "hmac",
        "expires", "expire", "expiry", "exp", "e", "ttl", "st", "validfrom", "validto",
        "policy", "key-pair-id", "hdnts", "hdnea", "__gda__", "wmsauthsign", "ip", "ipbits",
        "sparams", "lsparams", "lsig", "nonce", "ts", "timestamp",
    ]

    /// CDN URL signing and expiry items (AWS, Google, Akamai, CloudFront and the like). Anything
    /// that may pick content (`start`, `end`, `range`, a session) is kept.
    private static func isSigningQueryName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return signingQueryNames.contains(lower)
            || ["x-amz-", "x-goog-", "x-oss-", "x-cos-", "cf_"].contains { lower.hasPrefix($0) }
    }
}
