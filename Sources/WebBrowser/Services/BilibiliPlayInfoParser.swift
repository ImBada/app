import Foundation

// MARK: - Bilibili Play-Info (JSON) Parser

/// The lowest-bitrate audio track a Bilibili play-info document lists.
struct BilibiliAudioPlan: Equatable, Sendable {
    let trackID: Int?
    let bandwidthBps: Int?
    /// `baseUrl`, then each `backupUrl` (CDN mirrors of the same file); http(s) only, no duplicates.
    let candidateURLs: [URL]
    /// `timelength` (ms), else `dash.duration` (s), of the video the document describes.
    let declaredDuration: Double?
}

/// Reads Bilibili play-info JSON: the page's `window.__playinfo__` and the `playurl` API responses.
/// Regular videos carry `data.dash`; bangumi (PGC) carries `result.dash` or `result.video_info.dash`.
/// Every DASH audio track is one complete fragmented MP4 that the CDN serves only to ranged requests.
enum BilibiliPlayInfoParser {
    static let maxDocumentBytes = 2 * 1024 * 1024

    static func isBilibiliHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "bilibili.com" || host.hasSuffix(".bilibili.com")
    }

    /// `https://api.bilibili.com/.../playurl` (`x/player/wbi/playurl`, `pgc/player/web/playurl`, ...).
    static func isPlayURLAPI(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == "api.bilibili.com"
            && url.path.lowercased().contains("/playurl")
    }

    /// How a play-info observation relates to the video on a page.
    enum Match: Int, Comparable {
        /// Seen on this page: its `__playinfo__`, or a `playurl` request the page made.
        case current = 0
        /// A `playurl` request made on an earlier page for this page's video, e.g. the player's
        /// preload of the next autoplay video, which it reuses instead of asking again.
        case earlierPage = 1

        static func < (lhs: Match, rhs: Match) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// Whether play-info from `sourceURL` (a `playurl` request, or the page URL for `__playinfo__`),
    /// observed while the tab showed `observedPageURL`, describes the video on `pageURL`. Only
    /// Bilibili pages qualify. A request naming another video (`bvid` / `avid` / `ep_id`) never
    /// does; a preload made on this very page is for whatever plays next, so it never does either.
    static func match(sourceURL: URL, observedOn observedPageURL: URL, for pageURL: URL) -> Match? {
        guard isBilibiliHost(pageURL.host) else { return nil }
        guard isPlayURLAPI(sourceURL) else {
            guard isBilibiliHost(sourceURL.host), sourceURL.host?.lowercased() != "api.bilibili.com" else {
                return nil
            }
            return isSameVideoPage(sourceURL, pageURL) ? .current : nil
        }

        let items = queryItems(sourceURL)
        let page = pageIdentity(pageURL)
        let request = VideoIdentity(
            bvid: queryValue(items, "bvid").flatMap(normalizedBVID),
            aid: (queryValue(items, "avid") ?? queryValue(items, "aid")).flatMap { digits($0) },
            episodeID: queryValue(items, "ep_id").flatMap { digits($0) }
        )
        var namesThisVideo = false
        for (lhs, rhs) in [(page.bvid, request.bvid), (page.aid, request.aid), (page.episodeID, request.episodeID)] {
            guard let lhs, let rhs else { continue }
            guard lhs == rhs else { return nil }
            namesThisVideo = true
        }
        let isPreload = queryValue(items, "gaia_source")?.lowercased() == "pre-load"
        if isSameVideoPage(observedPageURL, pageURL) {
            return isPreload ? nil : .current
        }
        guard namesThisVideo else { return nil }
        // Seen on another part of this video: the request names the video but not which part.
        var observed = pageIdentity(observedPageURL)
        observed.part = page.part
        if isBilibiliHost(observedPageURL.host), !observed.isEmpty, observed == page { return nil }
        return .earlierPage
    }

    static func parse(data: Data) -> BilibiliAudioPlan? {
        guard !data.isEmpty, data.count <= maxDocumentBytes,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let code = root["code"] as? NSNumber, code.intValue != 0 { return nil }
        guard let found = dashContainer(in: root),
              let dash = found.container["dash"] as? [String: Any],
              !isTrue(found.container["is_drm"]), !isTrue(found.parent["is_drm"]) else {
            return nil
        }
        let container = found.container

        var tracks = (dash["audio"] as? [[String: Any]]) ?? []
        if tracks.isEmpty {
            // Some documents list only Dolby / Hi-Res FLAC audio.
            if let dolby = (dash["dolby"] as? [String: Any])?["audio"] as? [[String: Any]] {
                tracks.append(contentsOf: dolby)
            }
            if let flac = (dash["flac"] as? [String: Any])?["audio"] as? [String: Any] {
                tracks.append(flac)
            }
        }

        let declaredDuration: Double?
        if let ms = (container["timelength"] as? NSNumber)?.doubleValue, ms.isFinite, ms > 0 {
            declaredDuration = ms / 1000.0
        } else if let seconds = (dash["duration"] as? NSNumber)?.doubleValue, seconds.isFinite, seconds > 0 {
            declaredDuration = seconds
        } else {
            declaredDuration = nil
        }

        // Lowest bandwidth wins; tracks without one rank last, ties keep document order.
        var best: BilibiliAudioPlan?
        for track in tracks {
            let urls = candidateURLs(in: track)
            guard !urls.isEmpty else { continue }
            let bandwidth = (track["bandwidth"] as? NSNumber)?.intValue
            let plan = BilibiliAudioPlan(
                trackID: (track["id"] as? NSNumber)?.intValue,
                bandwidthBps: bandwidth.flatMap { $0 > 0 ? $0 : nil },
                candidateURLs: urls,
                declaredDuration: declaredDuration
            )
            if let current = best,
               (current.bandwidthBps ?? Int.max) <= (plan.bandwidthBps ?? Int.max) {
                continue
            }
            best = plan
        }
        return best
    }

    // MARK: Helpers

    private struct VideoIdentity: Equatable {
        var bvid: String?
        var aid: String?
        var episodeID: String?
        /// 1-based part (`?p=`) of a multi-part video.
        var part: Int = 1

        var isEmpty: Bool { bvid == nil && aid == nil && episodeID == nil }
    }

    /// `/video/BV...`, `/en/video/BV...`, `/video/av...`, `/bangumi/play/ep...`, or a `bvid` query
    /// (playlist pages), plus the `p` part selector.
    private static func pageIdentity(_ url: URL) -> VideoIdentity {
        var identity = VideoIdentity()
        for segment in url.pathComponents {
            if let bvid = normalizedBVID(segment) {
                identity.bvid = bvid
                break
            }
            let lower = segment.lowercased()
            if lower.hasPrefix("av"), let aid = digits(String(lower.dropFirst(2))) {
                identity.aid = aid
                break
            }
            if lower.hasPrefix("ep"), let episodeID = digits(String(lower.dropFirst(2))) {
                identity.episodeID = episodeID
                break
            }
        }
        let items = queryItems(url)
        if identity.isEmpty, let bvid = queryValue(items, "bvid").flatMap(normalizedBVID) {
            identity.bvid = bvid
        }
        if let part = queryValue(items, "p").flatMap({ Int($0) }), part > 0 {
            identity.part = part
        }
        return identity
    }

    /// BV ids are 12 case-sensitive base58 characters ("BV" + 10).
    private static func normalizedBVID(_ raw: String) -> String? {
        guard raw.count == 12, raw.lowercased().hasPrefix("bv") else { return nil }
        let body = raw.dropFirst(2)
        guard body.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return "BV" + body
    }

    private static func digits(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.count <= 20, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = UInt64(raw) else {
            return nil
        }
        return String(value)
    }

    private static func queryItems(_ url: URL) -> [URLQueryItem] {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    }

    private static func queryValue(_ items: [URLQueryItem], _ name: String) -> String? {
        items.first { $0.name.lowercased() == name }?.value
    }

    private static func withoutFragment(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    /// Same video (and part) on both pages, or the same document when either names no video.
    private static func isSameVideoPage(_ lhs: URL, _ rhs: URL) -> Bool {
        guard isBilibiliHost(lhs.host), isBilibiliHost(rhs.host) else { return false }
        let left = pageIdentity(lhs)
        let right = pageIdentity(rhs)
        if left.isEmpty || right.isEmpty {
            return withoutFragment(lhs) == withoutFragment(rhs)
        }
        return left == right
    }

    private static func isTrue(_ value: Any?) -> Bool {
        (value as? Bool) ?? false
    }

    /// The object holding `dash`: `data` (videos), `result` or `result.video_info` (bangumi), or the
    /// root itself, with the object that contains it.
    private static func dashContainer(
        in root: [String: Any]
    ) -> (container: [String: Any], parent: [String: Any])? {
        for key in ["data", "result"] {
            guard let candidate = root[key] as? [String: Any] else { continue }
            if candidate["dash"] is [String: Any] { return (candidate, root) }
            if let videoInfo = candidate["video_info"] as? [String: Any], videoInfo["dash"] is [String: Any] {
                return (videoInfo, candidate)
            }
        }
        if root["dash"] is [String: Any] { return (root, root) }
        return nil
    }

    private static func candidateURLs(in track: [String: Any]) -> [URL] {
        var raw: [String] = []
        for key in ["baseUrl", "base_url"] {
            if let value = track[key] as? String { raw.append(value) }
        }
        for key in ["backupUrl", "backup_url"] {
            if let values = track[key] as? [Any] {
                raw.append(contentsOf: values.compactMap { $0 as? String })
            }
        }
        var seen = Set<String>()
        var urls: [URL] = []
        for value in raw {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  url.host?.isEmpty == false,
                  seen.insert(url.absoluteString).inserted else {
                continue
            }
            urls.append(url)
        }
        return urls
    }
}
