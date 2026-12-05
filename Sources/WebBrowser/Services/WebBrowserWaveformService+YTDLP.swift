import Darwin
import Foundation

extension WebBrowserWaveformService {
    // MARK: - Strategy A: Bundled yt-dlp Audio-Only Stdout Pipe

    /// Restricts every format alternative to plain single-file HTTP(S). yt-dlp's fragment
    /// downloaders (DASH/HLS/ISM) stage `-FragN` files on disk even with `--output -`, which would
    /// break the zero-disk guarantee, so fragmented formats are never selected here.
    static let ytDLPStreamingProtocolFilter = "[protocol^=http][protocol!*=dash]"

    /// Rewrites page URLs that yt-dlp's site extractors do not recognize into their canonical form.
    /// Bilibili's English UI serves videos under `/en/video/BV...`, but the BiliBili extractor only
    /// matches `/video/BV...`; the locale path otherwise drops to the generic extractor and fails.
    /// The query is kept (`?p=` selects the part of a multi-part video).
    static func canonicalYTDLPPageURL(_ pageURL: URL) -> URL {
        guard let host = pageURL.host?.lowercased(),
              host == "bilibili.com" || host == "www.bilibili.com",
              var components = URLComponents(url: pageURL, resolvingAgainstBaseURL: false) else {
            return pageURL
        }
        let segments = components.path.split(separator: "/", omittingEmptySubsequences: false)
        // "/en/video/BV..." splits into ["", "en", "video", "BV...", ...].
        guard segments.count >= 4,
              segments[0].isEmpty,
              segments[1].lowercased() == "en",
              segments[2] == "video" else {
            return pageURL
        }
        components.path = "/" + segments.dropFirst(2).joined(separator: "/")
        return components.url ?? pageURL
    }

    /// Which YouTube player clients yt-dlp asks for stream data.
    enum YTDLPClientProfile: Sendable, Equatable {
        /// yt-dlp's own client selection. Used for every non-YouTube site and as the YouTube fallback.
        case standard
        /// Only YouTube's `visionos` client, without HLS manifests. Its responses carry no pre-roll
        /// ads, so yt-dlp skips the `available_at` wait (5-6 s on most popular videos) that the
        /// default `tv_samsung` client imposes, and no Deno JS challenge has to run.
        case youTubeFast
    }

    static let ytDLPYouTubeFastExtractorArguments = "youtube:player_client=visionos;skip=hls"

    /// yt-dlp exits with 101 when it stops on purpose, e.g. `--break-match-filters` rejected a live,
    /// upcoming or over-10-minute video. Another client would be rejected the same way.
    static let ytDLPDownloadCancelledExitStatus: Int32 = 101

    static func isYouTubePageURL(_ url: URL) -> Bool {
        guard var host = url.host?.lowercased() else { return false }
        // A fully qualified name ("www.youtube.com.") reaches the same site.
        if host.hasSuffix(".") {
            host.removeLast()
        }
        return ["youtube.com", "youtu.be", "youtube-nocookie.com"].contains { root in
            host == root || host.hasSuffix("." + root)
        }
    }

    /// Attempt order: YouTube tries the ad-free fast client first, then yt-dlp's defaults for videos
    /// that client cannot serve (age-restricted, region-locked and similar).
    static func ytDLPClientProfiles(for pageURL: URL) -> [YTDLPClientProfile] {
        isYouTubePageURL(pageURL) ? [.youTubeFast, .standard] : [.standard]
    }

    /// Only an extraction or download error is worth another client. A stop we caused (cancel,
    /// timeout, size cap) or a deliberate yt-dlp abort would just repeat.
    static func shouldRetryYTDLPWithNextProfile(after outcome: ProcessStdoutOutcome) -> Bool {
        guard case .failed(let exitStatus) = outcome else { return false }
        return exitStatus > 0 && exitStatus != ytDLPDownloadCancelledExitStatus
    }

    static func fetchYTDLPAudio(
        pageURL: URL,
        run: (YTDLPClientProfile) async -> ProcessStdoutOutcome
    ) async -> Data? {
        let profiles = ytDLPClientProfiles(for: pageURL)
        for (index, profile) in profiles.enumerated() {
            guard !Task.isCancelled else { return nil }
            let outcome = await run(profile)
            if case .output(let data) = outcome {
                return data
            }
            guard index + 1 < profiles.count, shouldRetryYTDLPWithNextProfile(after: outcome) else {
                return nil
            }
        }
        return nil
    }

    static func makeYTDLPArguments(
        pageURL: URL,
        tools: WebVideoToolPaths,
        maxBytes: Int,
        clientProfile: YTDLPClientProfile = .standard
    ) -> [String] {
        let maxMB = max(1, maxBytes / (1024 * 1024))
        let streamable = ytDLPStreamingProtocolFilter
        // Prefer lowest-bitrate fullband Opus first (tiny ~3-4 MB for 10 min, clean 3-band FFT),
        // then any audio-only stream without video, with a bounded fallback for generic extractors
        // that only expose muxed or unknown-codec streams (still capped by --max-filesize & RAM).
        let audioFormat = [
            "worstaudio[vcodec=none][acodec^=opus]\(streamable)",
            "worstaudio[vcodec=none][acodec!=none]\(streamable)",
            "bestaudio[vcodec=none][abr<=96]\(streamable)",
            "bestaudio[vcodec=none]\(streamable)",
            "worst[acodec!=none][filesize<=\(maxMB)M]\(streamable)",
            "best[vcodec=unknown][acodec=unknown]\(streamable)"
        ].joined(separator: "/")

        let clientArguments: [String]
        switch clientProfile {
        case .standard:
            clientArguments = []
        case .youTubeFast:
            clientArguments = ["--extractor-args", ytDLPYouTubeFastExtractorArguments]
        }

        return [
            "--no-playlist",
            "--playlist-items", "1",
            "--ignore-config",
            "--no-plugin-dirs",
            "--no-color",
            "--no-cache-dir",
            "--no-part",
            "--no-update",
            "--quiet",
            "--no-warnings",
            "--socket-timeout", "15",
            // Download through ranged requests. Some CDNs (Bilibili's upos mirrors) reject a plain
            // GET with HTTP 567/403 but serve `Range: bytes=...`, and yt-dlp sends no Range by default.
            "--http-chunk-size", "10M",
            "--break-match-filters", "!is_live & live_status!=?is_upcoming & duration<=?600",
            "--max-filesize", "\(maxMB)M",
            "--js-runtimes", "deno:\(tools.deno.path)"
        ] + clientArguments + [
            "--format", audioFormat,
            "--output", "-",
            canonicalYTDLPPageURL(pageURL).absoluteString
        ]
    }

    /// A root-owned, read-only directory: used as the child's working directory and cache roots so
    /// any stray relative or cache write from yt-dlp or its Deno runtime fails instead of landing on disk.
    static let readOnlyScratchDirectory = URL(fileURLWithPath: "/var/empty", isDirectory: true)

    static func makeYTDLPEnvironment(base: [String: String]) -> [String: String] {
        var environment = base
        let readOnlyPath = readOnlyScratchDirectory.path
        environment["DENO_DIR"] = readOnlyPath
        environment["XDG_CACHE_HOME"] = readOnlyPath
        environment["DENO_NO_UPDATE_CHECK"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        return environment
    }

    static func defaultYTDLPFetcher(pageURL: URL, maxBytes: Int) async -> Data? {
        guard !Task.isCancelled,
              let tools = try? WebVideoToolLocator.bundledTools() else {
            return nil
        }
        var isDirectory: ObjCBool = false
        let readOnlyDirectory = FileManager.default.fileExists(
            atPath: readOnlyScratchDirectory.path,
            isDirectory: &isDirectory
        ) && isDirectory.boolValue ? readOnlyScratchDirectory : nil
        let environment = makeYTDLPEnvironment(base: ProcessInfo.processInfo.environment)
        return await fetchYTDLPAudio(pageURL: pageURL) { clientProfile in
            await captureProcessStdoutInMemory(
                executableURL: tools.ytDLP,
                arguments: makeYTDLPArguments(
                    pageURL: pageURL,
                    tools: tools,
                    maxBytes: maxBytes,
                    clientProfile: clientProfile
                ),
                maxBytes: maxBytes,
                environment: environment,
                currentDirectoryURL: readOnlyDirectory
            )
        }
    }

    /// How an in-memory subprocess capture ended.
    enum ProcessStdoutOutcome: Sendable, Equatable {
        /// Exited with status 0 after writing a non-empty stdout.
        case output(Data)
        /// Exited on its own: a non-zero status, an empty stdout, or -1 for an uncaught signal.
        /// Killing leftover descendants after the leader exited does not change this: the leader's
        /// own exit status still decides the outcome.
        case failed(exitStatus: Int32)
        /// Never launched, or stopped by us: cancellation, timeout, output cap, or a pipe that
        /// stayed open even after the process group was killed.
        case stopped
    }

    static func runProcessStdoutInMemory(
        executableURL: URL,
        arguments: [String],
        maxBytes: Int,
        timeoutSeconds: Double = 45.0,
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        pipeDrainGraceSeconds: Double = 3.0
    ) async -> Data? {
        let outcome = await captureProcessStdoutInMemory(
            executableURL: executableURL,
            arguments: arguments,
            maxBytes: maxBytes,
            timeoutSeconds: timeoutSeconds,
            environment: environment,
            currentDirectoryURL: currentDirectoryURL,
            pipeDrainGraceSeconds: pipeDrainGraceSeconds
        )
        if case .output(let data) = outcome {
            return data
        }
        return nil
    }

    /// Runs a subprocess and captures stdout purely into RAM up to `maxBytes`.
    ///
    /// The child runs in its own process group (Foundation's `Process` makes it the group leader),
    /// and every stop signal targets that whole group so helpers it spawned (e.g. Deno) die with it.
    /// On overflow, wall-clock timeout, or task cancellation the group gets SIGTERM, then SIGKILL.
    /// If descendants keep the stdout pipe open after the leader exits, the group is killed after
    /// `pipeDrainGraceSeconds`; the outcome then follows the leader's exit status, or is `.stopped`
    /// if the pipe still does not close, rather than waiting for EOF indefinitely.
    static func captureProcessStdoutInMemory(
        executableURL: URL,
        arguments: [String],
        maxBytes: Int,
        timeoutSeconds: Double = 45.0,
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        pipeDrainGraceSeconds: Double = 3.0
    ) async -> ProcessStdoutOutcome {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        if let environment {
            process.environment = environment
        }
        if let currentDirectoryURL {
            process.currentDirectoryURL = currentDirectoryURL
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
            var overflowed = false
            var cancelled = false
            var timedOut = false
            var hasStarted = false
            var hasExited = false
            var exitStatus: Int32 = -1
            var shouldTerminate = false
            var terminateSent = false
            var resumed = false
            var pid: pid_t = 0
            var timeoutWorkItem: DispatchWorkItem?
            var killWorkItem: DispatchWorkItem?
        }
        let box = Box()

        // Must be called with `box.lock` held. Signals the child's whole process group.
        func signalProcessGroupLocked(_ signal: Int32) {
            let pid = box.pid
            guard box.hasStarted, pid > 0 else { return }
            if kill(-pid, signal) != 0, !box.hasExited {
                kill(pid, signal)
            }
        }

        // Must be called with `box.lock` held.
        func scheduleTerminateLocked() {
            box.shouldTerminate = true
            guard box.hasStarted, !box.resumed, !box.terminateSent else { return }
            box.terminateSent = true
            signalProcessGroupLocked(SIGTERM)
            let killItem = DispatchWorkItem {
                box.lock.lock()
                box.killWorkItem = nil
                // Escalate while the call is unfinished: either the leader is still running or
                // a descendant is still holding the output pipe open.
                if !box.resumed {
                    signalProcessGroupLocked(SIGKILL)
                }
                box.lock.unlock()
            }
            box.killWorkItem = killItem
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5, execute: killItem)
        }

        return await withTaskCancellationHandler {
            if Task.isCancelled { return .stopped }
            return await withCheckedContinuation { continuation in
                let drainGroup = DispatchGroup()

                // Resumes the continuation exactly once. `drained` means both pipes reached EOF.
                @Sendable func resumeOnce(drained: Bool) {
                    box.lock.lock()
                    guard !box.resumed else {
                        box.lock.unlock()
                        return
                    }
                    box.resumed = true
                    box.timeoutWorkItem?.cancel()
                    box.timeoutWorkItem = nil
                    box.killWorkItem?.cancel()
                    box.killWorkItem = nil
                    let outcome: ProcessStdoutOutcome
                    if !drained || box.overflowed || box.cancelled || box.timedOut {
                        outcome = .stopped
                    } else if box.exitStatus == 0 && !box.data.isEmpty {
                        outcome = .output(box.data)
                    } else {
                        outcome = .failed(exitStatus: box.exitStatus)
                    }
                    box.data = Data()
                    box.lock.unlock()
                    continuation.resume(returning: outcome)
                }

                process.terminationHandler = { proc in
                    box.lock.lock()
                    box.hasExited = true
                    box.exitStatus = proc.terminationReason == .exit ? proc.terminationStatus : -1
                    box.timeoutWorkItem?.cancel()
                    box.timeoutWorkItem = nil
                    box.lock.unlock()

                    drainGroup.notify(queue: .global(qos: .utility)) {
                        try? stdoutPipe.fileHandleForReading.close()
                        try? stderrPipe.fileHandleForReading.close()
                        resumeOnce(drained: true)
                    }

                    // Bounded pipe cleanup: kill lingering descendants that inherited the pipes,
                    // then stop waiting for EOF altogether.
                    let grace = pipeDrainGraceSeconds.isFinite ? max(0.1, pipeDrainGraceSeconds) : 3.0
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) {
                        box.lock.lock()
                        let pending = !box.resumed
                        if pending {
                            signalProcessGroupLocked(SIGKILL)
                        }
                        box.lock.unlock()
                        guard pending else { return }
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
                            resumeOnce(drained: false)
                        }
                    }
                }

                var started = false
                box.lock.lock()
                if Task.isCancelled {
                    box.cancelled = true
                    box.shouldTerminate = true
                }
                if !box.cancelled && !box.shouldTerminate {
                    drainGroup.enter()
                    drainGroup.enter()
                    do {
                        try process.run()
                        box.hasStarted = true
                        box.pid = process.processIdentifier
                        started = true
                        if timeoutSeconds.isFinite && timeoutSeconds > 0 {
                            let timeoutItem = DispatchWorkItem {
                                box.lock.lock()
                                box.timedOut = true
                                scheduleTerminateLocked()
                                box.lock.unlock()
                            }
                            box.timeoutWorkItem = timeoutItem
                            DispatchQueue.global(qos: .utility).asyncAfter(
                                deadline: .now() + timeoutSeconds,
                                execute: timeoutItem
                            )
                        }
                    } catch {
                        drainGroup.leave()
                        drainGroup.leave()
                        started = false
                    }
                }
                box.lock.unlock()

                if !started {
                    process.terminationHandler = nil
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    box.lock.lock()
                    box.resumed = true
                    box.lock.unlock()
                    continuation.resume(returning: .stopped)
                    return
                }

                // Close parent's write ends so EOF arrives promptly if child exits early.
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()

                DispatchQueue.global(qos: .utility).async {
                    defer { drainGroup.leave() }
                    let reader = stdoutPipe.fileHandleForReading
                    while let chunk = (try? reader.read(upToCount: 64 * 1024)), !chunk.isEmpty {
                        box.lock.lock()
                        if box.resumed {
                            // The call already gave up; discard anything a lingering child writes.
                        } else if box.cancelled || box.overflowed || box.timedOut {
                            scheduleTerminateLocked()
                        } else if box.data.count + chunk.count > maxBytes {
                            box.overflowed = true
                            box.data = Data()
                            scheduleTerminateLocked()
                        } else {
                            box.data.append(chunk)
                        }
                        box.lock.unlock()
                    }
                }

                DispatchQueue.global(qos: .utility).async {
                    defer { drainGroup.leave() }
                    let reader = stderrPipe.fileHandleForReading
                    while let chunk = (try? reader.read(upToCount: 16 * 1024)), !chunk.isEmpty {}
                }

                if Task.isCancelled {
                    box.lock.lock()
                    box.cancelled = true
                    scheduleTerminateLocked()
                    box.lock.unlock()
                }
            }
        } onCancel: {
            box.lock.lock()
            box.cancelled = true
            scheduleTerminateLocked()
            box.lock.unlock()
        }
    }
}
