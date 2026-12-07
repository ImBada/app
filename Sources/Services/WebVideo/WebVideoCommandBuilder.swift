import Foundation
import CryptoKit

enum WebVideoURLValidator {
    private static let youtubeIDPattern = try! NSRegularExpression(
        pattern: "^[A-Za-z0-9_-]{11}$"
    )
    private static let watchHosts: Set<String> = [
        "youtube.com",
        "www.youtube.com",
        "m.youtube.com",
        "music.youtube.com"
    ]

    static func validate(_ input: String) throws -> WebVideoSource {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 2_048,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              let host = components.host?.lowercased(),
              !host.isEmpty,
              let sourceURL = components.url else {
            throw WebVideoDownloadError.invalidURL
        }

        if let videoID = youtubeVideoID(from: components, host: host) {
            return WebVideoSource(
                provider: .youtube,
                sourceURL: sourceURL,
                stableID: videoID
            )
        }

        return WebVideoSource(
            provider: .web,
            sourceURL: sourceURL,
            stableID: stableID(for: sourceURL)
        )
    }

    private static func youtubeVideoID(
        from components: URLComponents,
        host: String
    ) -> String? {
        let pathComponents = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        let videoID: String?

        if watchHosts.contains(host), pathComponents == ["watch"] {
            videoID = components.queryItems?
                .first(where: { $0.name == "v" })?.value
        } else if host == "youtu.be", pathComponents.count == 1 {
            videoID = pathComponents[0]
        } else if watchHosts.contains(host),
                  pathComponents.count == 2,
                  pathComponents[0] == "shorts" {
            videoID = pathComponents[1]
        } else {
            videoID = nil
        }

        return videoID.flatMap { isValidYouTubeID($0) ? $0 : nil }
    }

    private static func isValidYouTubeID(_ value: String) -> Bool {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return youtubeIDPattern.firstMatch(in: value, range: range) != nil
    }

    private static func stableID(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

struct WebVideoToolPaths: Equatable, Sendable {
    let ytDLP: URL
    let deno: URL
    let ffmpeg: URL
}

struct WebVideoCommand: Equatable, Sendable {
    let executableURL: URL
    let arguments: [String]
}

enum WebVideoCommandBuilder {
    static let progressPrefix = "VJDECK_PROGRESS:"
    static let processingPrefix = "VJDECK_PROCESSING:"
    static let resultPrefix = "VJDECK_RESULT:"
    static let supportedVideoCodecFilter = "[vcodec~='^(avc1|h264|vp0?9|av01|av1)']"
    static let supportedAudioCodecFilter = "[acodec~='^(mp4a|aac|opus|vorbis)']"

    /// Ordered fallbacks: stable AVC/AAC at <=30fps first, then progressively
    /// broader choices. Every video-bearing branch retains the <=720 hard cap.
    static let formatSelector = [
        "bestvideo[height<=720][fps<=30][vcodec^=avc1]+bestaudio[ext=m4a][acodec^=mp4a]",
        "bestvideo[height<=720][vcodec^=avc1]+bestaudio[ext=m4a][acodec^=mp4a]",
        "best[height<=720][vcodec^=avc1][acodec^=mp4a]",
        "bestvideo[height<=720]\(supportedVideoCodecFilter)+bestaudio\(supportedAudioCodecFilter)",
        "best[height<=720]\(supportedVideoCodecFilter)\(supportedAudioCodecFilter)"
    ].joined(separator: "/")

    /// Non-YouTube extractors do not always expose dimensions or codec names
    /// before downloading. Prefer known <=720p formats, then allow unknown
    /// metadata so the completed file can be inspected by bundled FFmpeg.
    static let genericFormatSelector = [
        formatSelector,
        "bestvideo[height<=720]+bestaudio",
        "best[height<=720]",
        "bestvideo[height<=?720]+bestaudio",
        "best[height<=?720]"
    ].joined(separator: "/")

    static let singleVideoFilter = "!playlist_id & !is_live & live_status!=?is_upcoming"
    static let rejectedByBreakMatchFilterStatus: Int32 = 101

    static func makeCommand(
        source: WebVideoSource,
        tools: WebVideoToolPaths,
        attemptDirectory: URL
    ) -> WebVideoCommand {
        let progressTemplate = "download:\(progressPrefix)" +
            #"{"downloaded_bytes":%(progress.downloaded_bytes)j,"total_bytes":%(progress.total_bytes)j,"total_bytes_estimate":%(progress.total_bytes_estimate)j,"speed":%(progress.speed)j,"eta":%(progress.eta)j}"#
        let processingTemplate = "postprocess:\(processingPrefix){}"
        let resultTemplate = "after_move:\(resultPrefix)" +
            #"{"filepath":%(filepath)j,"title":%(title)j,"format_id":%(format_id)j,"width":%(width)j,"height":%(height)j,"fps":%(fps)j,"vcodec":%(vcodec)j,"acodec":%(acodec)j}"#

        return WebVideoCommand(
            executableURL: tools.ytDLP,
            arguments: [
                "--no-playlist",
                "--playlist-items", "1",
                "--newline",
                "--ignore-config",
                "--no-plugin-dirs",
                "--no-color",
                "--output-na-placeholder", "null",
                "--progress",
                "--no-simulate",
                "--break-match-filters", singleVideoFilter,
                "--ffmpeg-location", tools.ffmpeg.path,
                "--js-runtimes", "deno:\(tools.deno.path)",
                "--paths", attemptDirectory.path,
                "--output", "%(id)s.%(ext)s",
                "--format", source.provider == .youtube
                    ? formatSelector
                    : genericFormatSelector,
                "--merge-output-format", "mp4/mkv",
                "--progress-template", progressTemplate,
                "--progress-template", processingTemplate,
                "--print", resultTemplate,
                source.sourceURL.absoluteString
            ]
        )
    }
}
