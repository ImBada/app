import Foundation

enum WebVideoToolLocator {
    static func bundledTools(in bundle: Bundle = .main) throws -> WebVideoToolPaths {
        let helpersDirectory = bundle.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
        guard let resourcesDirectory = bundle.resourceURL else {
            throw WebVideoDownloadError.toolMissing("FFmpeg")
        }
        // yt-dlp's onedir build: the yt-dlp_macos launcher runs the Python runtime in _internal/
        // beside it. It sits in Resources because codesign rejects the runtime's data files in Helpers.
        let ytDLPDirectory = resourcesDirectory.appendingPathComponent("yt-dlp", isDirectory: true)
        let tools = WebVideoToolPaths(
            ytDLP: ytDLPDirectory.appendingPathComponent("yt-dlp_macos"),
            deno: helpersDirectory.appendingPathComponent("deno"),
            ffmpeg: resourcesDirectory.appendingPathComponent("ffmpeg")
        )
        try validateExecutable(tools.ytDLP, named: "yt-dlp")
        try validateDirectory(ytDLPDirectory.appendingPathComponent("_internal", isDirectory: true), named: "yt-dlp")
        try validateExecutable(tools.deno, named: "Deno")
        try validateExecutable(tools.ffmpeg, named: "FFmpeg")
        return tools
    }

    private static func validateExecutable(_ url: URL, named name: String) throws {
        guard FileManager.default.fileExists(atPath: url.path),
              FileManager.default.isExecutableFile(atPath: url.path) else {
            throw WebVideoDownloadError.toolMissing(name)
        }
    }

    private static func validateDirectory(_ url: URL, named name: String) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw WebVideoDownloadError.toolMissing(name)
        }
    }
}

struct WebVideoDownloadService: Sendable {
    typealias MediaValidator = @Sendable (URL) async -> Bool

    private let cache: WebVideoCache
    private let runner: WebVideoProcessRunner
    private let suppliedTools: WebVideoToolPaths?
    private let mediaValidator: MediaValidator?

    init(
        cache: WebVideoCache = .shared,
        runner: WebVideoProcessRunner = WebVideoProcessRunner(),
        tools: WebVideoToolPaths? = nil,
        mediaValidator: MediaValidator? = nil
    ) {
        self.cache = cache
        self.runner = runner
        self.suppliedTools = tools
        self.mediaValidator = mediaValidator
    }

    func download(
        urlString: String,
        onStateChange: @escaping @Sendable (WebVideoDownloadState) -> Void
    ) async throws -> WebVideoDownloadResult {
        onStateChange(.validating)
        let source = try WebVideoURLValidator.validate(urlString)
        try Task.checkCancellation()
        if let cached = await cache.lookup(source, acquiringLease: true) {
            do {
                try Task.checkCancellation()
            } catch {
                if let lease = cached.cacheLease {
                    cache.releaseLease(lease)
                }
                throw error
            }
            return cached
        }

        try Task.checkCancellation()
        let tools = try suppliedTools ?? WebVideoToolLocator.bundledTools()
        let attemptDirectory = try await cache.createAttemptDirectory()
        let reportedResult = LockedReportedResult()
        var resultLease: WebVideoCacheLease?

        do {
            let command = WebVideoCommandBuilder.makeCommand(
                source: source,
                tools: tools,
                attemptDirectory: attemptDirectory
            )
            let output = try await runner.run(command: command) { line in
                guard let event = WebVideoOutputParser.parse(line: line) else { return }
                switch event {
                case .progress(let progress):
                    onStateChange(.downloading(progress))
                case .processing:
                    onStateChange(.processing)
                case .result(let result):
                    reportedResult.value = result
                }
            }
            try Task.checkCancellation()

            guard output.terminationStatus == 0 else {
                #if DEBUG
                if !output.stderr.isEmpty {
                    print("[Web Video] yt-dlp failed (\(output.terminationStatus))\n\(output.stderr)")
                }
                #endif
                throw Self.mapDownloaderFailure(
                    output.stderr,
                    terminationStatus: output.terminationStatus
                )
            }
            guard let report = reportedResult.value else {
                throw WebVideoDownloadError.invalidOutput
            }
            let requiresMetadataProbe = try Self.validateReportedMetadata(
                report,
                provider: source.provider
            )

            let downloadedURL = URL(fileURLWithPath: report.filePath)
            let canOpen: Bool
            if let mediaValidator {
                canOpen = await mediaValidator(downloadedURL)
            } else {
                canOpen = await validateWithBundledFFmpeg(
                    downloadedURL,
                    tools: tools,
                    attemptDirectory: attemptDirectory,
                    requiresMetadataProbe: requiresMetadataProbe
                )
            }
            try Task.checkCancellation()
            guard canOpen else {
                throw WebVideoDownloadError.invalidOutput
            }

            let result = try await cache.commit(
                source: source,
                reportedResult: report,
                attemptDirectory: attemptDirectory,
                acquiringLease: true
            )
            resultLease = result.cacheLease
            _ = try? await cache.enforceLimit(
                maximumBytes: WebVideoCachePolicy.currentMaximumBytes()
            )
            try Task.checkCancellation()
            resultLease = nil
            return result
        } catch {
            if let resultLease {
                cache.releaseLease(resultLease)
            }
            try? await cache.discardAttemptDirectory(attemptDirectory)
            if error is CancellationError {
                throw CancellationError()
            }
            if let knownError = error as? WebVideoDownloadError {
                throw knownError
            }
            throw WebVideoDownloadError.invalidOutput
        }
    }

    private func validateWithBundledFFmpeg(
        _ mediaURL: URL,
        tools: WebVideoToolPaths,
        attemptDirectory: URL,
        requiresMetadataProbe: Bool
    ) async -> Bool {
        let validationOutput = attemptDirectory
            .appendingPathComponent(".vjdeck-validation.mkv")
        let command = WebVideoCommand(
            executableURL: tools.ffmpeg,
            arguments: [
                "-hide_banner",
                "-loglevel", requiresMetadataProbe ? "info" : "error",
                "-i", mediaURL.path,
                "-map", "0:v:0",
                "-c", "copy",
                "-t", "0.1",
                "-f", "matroska",
                "-y", validationOutput.path
            ]
        )
        defer { try? FileManager.default.removeItem(at: validationOutput) }
        guard let output = try? await runner.run(
            command: command,
            onStdoutLine: { _ in }
        ), output.terminationStatus == 0,
              let values = try? validationOutput.resourceValues(forKeys: [
                .isRegularFileKey,
                .fileSizeKey
              ]),
              values.isRegularFile == true,
              (values.fileSize ?? 0) > 0 else { return false }

        if requiresMetadataProbe {
            guard let mediaInfo = WebVideoFFmpegOutputParser.mediaInfo(from: output.stderr),
                  mediaInfo.width > 0,
                  mediaInfo.height > 0,
                  mediaInfo.height <= 720,
                  Self.isSupportedVideoCodec(mediaInfo.videoCodec),
                  mediaInfo.audioCodec.map({ Self.isSupportedAudioCodec($0) }) ?? true else {
                return false
            }
        }
        return true
    }

    private static func validateReportedMetadata(
        _ report: WebVideoReportedResult,
        provider: WebVideoProvider
    ) throws -> Bool {
        var requiresProbe = false

        if let height = report.height {
            guard height > 0, height <= 720 else {
                throw WebVideoDownloadError.invalidOutput
            }
        } else {
            requiresProbe = true
        }

        if let videoCodec = availableCodec(report.videoCodec) {
            guard isSupportedVideoCodec(videoCodec) else {
                throw WebVideoDownloadError.invalidOutput
            }
        } else {
            requiresProbe = true
        }

        if let audioCodec = availableCodec(report.audioCodec) {
            guard isSupportedAudioCodec(audioCodec) else {
                throw WebVideoDownloadError.invalidOutput
            }
        } else {
            requiresProbe = true
        }

        guard provider == .web || !requiresProbe else {
            throw WebVideoDownloadError.invalidOutput
        }
        return requiresProbe
    }

    private static func availableCodec(_ codec: String?) -> String? {
        guard let codec = codec?.lowercased(),
              !codec.isEmpty,
              codec != "none",
              codec != "unknown" else { return nil }
        return codec
    }

    private static func mapDownloaderFailure(
        _ stderr: String,
        terminationStatus: Int32
    ) -> WebVideoDownloadError {
        if terminationStatus == WebVideoCommandBuilder.rejectedByBreakMatchFilterStatus {
            return .unsupportedURLType
        }
        let message = stderr.lowercased()
        if message.contains("does not pass filter")
            || message.contains("is_live")
            || message.contains("is_upcoming") {
            return .unsupportedURLType
        }
        if message.contains("requested format is not available")
            || message.contains("no video formats found") {
            return .noCompatibleFormat
        }
        if message.contains("private video")
            || message.contains("video unavailable")
            || message.contains("age-restricted")
            || message.contains("sign in to confirm")
            || message.contains("members-only") {
            return .videoUnavailable
        }
        if message.contains("postprocess")
            || message.contains("post-process")
            || message.contains("merg") && message.contains("error") {
            return .postProcessingFailed
        }
        return .networkFailure
    }

    private static func isSupportedVideoCodec(_ codec: String?) -> Bool {
        guard let codec = codec?.lowercased() else { return false }
        return ["avc1", "h264", "vp9", "vp09", "av1", "av01"].contains {
            codec.hasPrefix($0)
        }
    }

    private static func isSupportedAudioCodec(_ codec: String?) -> Bool {
        guard let codec = codec?.lowercased() else { return false }
        return ["mp4a", "aac", "opus", "vorbis"].contains {
            codec.hasPrefix($0)
        }
    }
}

private final class LockedReportedResult: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: WebVideoReportedResult?

    var value: WebVideoReportedResult? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}
