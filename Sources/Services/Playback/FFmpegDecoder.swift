import Accelerate
import Darwin
import Foundation

/// Utility for FFmpeg-backed audio extraction.
/// Video decoding is handled by FFmpegInProcessPlayer (libavcodec).
final class FFmpegDecoder {
    private static let ioChunkSize = 256 * 1024
    #if VJDECK_TESTING
    private static let executableOverrideLock = NSLock()
    private static var executableOverrides: [URL: String] = [:]
    private static var processStartedHooks: [URL: @Sendable () -> Void] = [:]

    /// One file has several URLs: a bookmark gives /private/var for /var.
    private static func overrideKey(_ url: URL) -> URL { url.resolvingSymlinksInPath() }

    static func setExecutableForTesting(_ path: String?, for url: URL) {
        executableOverrideLock.withLock { executableOverrides[overrideKey(url)] = path }
    }

    static func setProcessStartedHookForTesting(_ hook: (@Sendable () -> Void)?, for url: URL) {
        executableOverrideLock.withLock { processStartedHooks[overrideKey(url)] = hook }
    }
    #endif

    enum DecoderError: Error, LocalizedError {
        case ffmpegNotFound
        case transcodeFailed(String)

        var errorDescription: String? {
            switch self {
            case .ffmpegNotFound: return "ffmpeg not found. Install via: brew install ffmpeg"
            case .transcodeFailed(let msg): return "Transcode failed: \(msg)"
            }
        }
    }

    private static func findFFmpeg(for url: URL) -> String? {
        #if VJDECK_TESTING
        // Never this Mac's own ffmpeg: a test that forgot to set one would pass here and fail on CI, which has none.
        return executableOverrideLock.withLock { executableOverrides[overrideKey(url)] }
        #else
        // Prefer bundled ffmpeg first, then system paths
        let bundled = Bundle.main.path(forResource: "ffmpeg", ofType: nil)
            ?? Bundle.main.path(forAuxiliaryExecutable: "ffmpeg")
        let candidates = [bundled, "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) }
        #endif
    }

    // MARK: - Long Path Support

    /// Open a file by traversing path components with openat(), bypassing
    /// ENAMETOOLONG when a single component exceeds 255 UTF-8 bytes.
    private static func openByComponents(url: URL) -> Int32 {
        let components = url.pathComponents
        guard components.count > 1 else { return -1 }

        var fd: Int32 = Darwin.open("/", O_RDONLY)
        guard fd >= 0 else { return -1 }

        for i in 1..<components.count {
            let next = components[i].withCString { openat(fd, $0, O_RDONLY) }
            Darwin.close(fd)
            guard next >= 0 else { return -1 }
            fd = next
        }
        return fd
    }

    /// Returns a FileHandle via openat() for paths with long components, nil otherwise.
    private static func openForLongPath(url: URL) -> FileHandle? {
        guard url.pathComponents.contains(where: { $0.utf8.count > 200 }) else { return nil }
        let fd = openByComponents(url: url)
        guard fd >= 0 else { return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // MARK: - FFmpeg Process

    /// Configure and run an FFmpeg process, handling long input paths via stdin.
    /// When `stdoutReader` is supplied, stdout is drained through that streaming
    /// reader instead of first collecting the whole pipe into a Data buffer.
    private static func runFFmpeg(
        url: URL,
        stdoutReader: (@Sendable (FileHandle) throws -> DeckPCM)? = nil,
        arguments: (_ inputArg: String) -> [String]
    ) async throws -> (terminationStatus: Int32, stdoutSamples: DeckPCM?, stdoutError: Error?, stderrData: Data) {
        guard let ffmpeg = findFFmpeg(for: url) else { throw DecoderError.ffmpegNotFound }

        let inputHandle = openForLongPath(url: url)
        let inputArg = inputHandle != nil ? "/dev/stdin" : url.path

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = arguments(inputArg)
        if let inputHandle { process.standardInput = inputHandle }

        // Drain captured process output on background queues (blocks until EOF,
        // when the pipe closes as FFmpeg exits). This avoids racing with
        // terminationHandler over the same file descriptors and prevents the
        // pipe buffers from filling up and deadlocking FFmpeg mid-write.
        final class DataBox: @unchecked Sendable {
            var value = Data()
        }
        final class SamplesBox: @unchecked Sendable {
            var value: DeckPCM?
            var error: Error?
        }
        func drain(_ pipe: Pipe, into box: DataBox, done: DispatchSemaphore) {
            DispatchQueue.global(qos: .userInitiated).async {
                box.value = pipe.fileHandleForReading.readDataToEndOfFile()
                done.signal()
            }
        }
        func drainSamples(
            _ pipe: Pipe,
            into box: SamplesBox,
            done: DispatchSemaphore,
            reader: @escaping @Sendable (FileHandle) throws -> DeckPCM
        ) {
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    box.value = try reader(pipe.fileHandleForReading)
                } catch {
                    box.error = error
                    // Keep draining after parser failure so FFmpeg cannot block on
                    // a full stdout pipe before the process exits.
                    discardToEndOfFile(pipe.fileHandleForReading)
                }
                done.signal()
            }
        }

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        let stderrBox = DataBox()
        let stderrDone = DispatchSemaphore(value: 0)
        drain(stderrPipe, into: stderrBox, done: stderrDone)

        let stdoutPipe: Pipe? = stdoutReader != nil ? Pipe() : nil
        let stdoutBox = SamplesBox()
        let stdoutDone = DispatchSemaphore(value: 0)
        if let stdoutPipe, let stdoutReader {
            process.standardOutput = stdoutPipe
            drainSamples(stdoutPipe, into: stdoutBox, done: stdoutDone, reader: stdoutReader)
        }

        return try await withTaskCancellationHandler {
            // Bail immediately if the Task was already cancelled before this
            // handler installed the onCancel — otherwise process.run() below
            // would start an orphan ffmpeg that nobody terminates.
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { proc in
                    _ = inputHandle
                    // Wait for drain work to finish (process exit closes the
                    // write ends, which releases the blocking reads).
                    if stdoutPipe != nil { stdoutDone.wait() }
                    stderrDone.wait()
                    continuation.resume(returning: (proc.terminationStatus, stdoutBox.value, stdoutBox.error, stderrBox.value))
                }
                do {
                    try process.run()
                    #if VJDECK_TESTING
                    executableOverrideLock.withLock { processStartedHooks[overrideKey(url)] }?()
                    #endif
                    // Late-cancel window: if cancel fired between the
                    // checkCancellation above and process.run, terminate now.
                    if Task.isCancelled { process.terminate() }
                } catch {
                    stdoutPipe?.fileHandleForWriting.closeFile()
                    stderrPipe.fileHandleForWriting.closeFile()
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            // Kill the subprocess when the Task is cancelled so callers don't wait
            // for a full extraction after a rapid deck switch.
            if process.isRunning { process.terminate() }
        }
    }

    private static func discardToEndOfFile(_ handle: FileHandle) {
        while true {
            let chunk = autoreleasepool { handle.readData(ofLength: ioChunkSize) }
            if chunk.isEmpty { return }
        }
    }

    // MARK: - Public API

    /// Extract audio to planar stereo float32 PCM piped directly into memory. The returned
    /// URL is a synthetic `vjdeck-audio://` handle used purely as a cache key for
    /// AudioUtils — nothing reads it from disk. Piping to memory avoids both the
    /// temp file (~106 MB per 5-min stereo track) and Apple's AAC decoder path, which on
    /// macOS 14+ synchronously triggers the microphone TCC prompt.
    ///
    /// Output is wrapped in a WAV container because this project's FFmpeg is
    /// built with `--disable-muxers --enable-muxer=mp4 --enable-muxer=ipod
    /// --enable-muxer=wav`, so raw muxers like `f32le` are unavailable. The WAV
    /// header/chunks add only small overhead and are parsed as stdout streams in, so
    /// the full WAV payload is never duplicated as a second in-memory Data blob.
    /// `decoded` hears of each part: all that is there so far, and its peak.
    static func extractAudio(from url: URL, estimatedDuration: Double? = nil,
                             decoded: @escaping DecodedHandler = { _, _ in }) async throws -> URL {
        let samples = try await decodeAudio(from: url, estimatedDuration: estimatedDuration, decoded: decoded)
        let handle = URL(string: "vjdeck-audio:///\(UUID().uuidString)")!
        AudioUtils.putCachedPCM(samples, for: handle)
        return handle
    }

    typealias DecodedHandler = @Sendable (DeckPCM, _ peak: Float) -> Void

    private static func decodeAudio(from url: URL, estimatedDuration: Double?,
                                    decoded: @escaping DecodedHandler) async throws -> DeckPCM {
        print("[FFmpeg] Extracting audio: \(url.lastPathComponent)")

        let result = try await runFFmpeg(url: url, stdoutReader: { handle in
            try WAVFloat32StreamReader.readSamples(from: handle, estimatedDuration: estimatedDuration, decoded: decoded)
        }) { input in
            // Keep mono at unity (forcing -ac 2 attenuates it by 3 dB); FFmpeg
            // mixes anything wider down to stereo.
            ["-i", input, "-vn", "-af", "aformat=channel_layouts=stereo|mono",
             "-ar", "44100", "-c:a", "pcm_f32le", "-f", "wav", "-"]
        }

        guard result.terminationStatus == 0 else {
            let stderr = String(data: result.stderrData, encoding: .utf8) ?? "<non-utf8>"
            print("[FFmpeg] Audio extraction failed (status \(result.terminationStatus))\n\(stderr)")
            throw DecoderError.transcodeFailed("Audio extraction failed")
        }
        if let stdoutError = result.stdoutError {
            throw stdoutError
        }

        guard let samples = result.stdoutSamples, samples.count > 0 else {
            throw DecoderError.transcodeFailed("Audio extraction produced no samples")
        }

        print("[FFmpeg] Audio extraction complete: \(samples.count) frames in memory")
        return samples
    }

    /// Streaming RIFF-WAVE reader for FFmpeg's 44.1kHz float32 output.
    /// It appends data chunk bytes directly into the final Float planes, avoiding
    /// the old peak where stdout existed once as Data and again as [Float].
    private struct WAVFloat32StreamReader {
        private static let riff = [UInt8]("RIFF".utf8)
        private static let rf64 = [UInt8]("RF64".utf8)
        private static let wave = [UInt8]("WAVE".utf8)
        private static let format = [UInt8]("fmt ".utf8)
        private static let data = [UInt8]("data".utf8)

        static func readSamples(from handle: FileHandle, estimatedDuration: Double? = nil,
                                decoded: DecodedHandler = { _, _ in }) throws -> DeckPCM {
            guard let header = try readExact(12, from: handle),
                  matches(header, at: 0, riff) || matches(header, at: 0, rf64),
                  matches(header, at: 8, wave) else {
                throw DecoderError.transcodeFailed("Invalid WAV header from FFmpeg")
            }

            var channels: Int?
            while let chunkHeader = try readExact(8, from: handle) {
                let size = readUInt32LE(chunkHeader, at: 4)

                if matches(chunkHeader, at: 0, format) {
                    guard size >= 16, let format = try readExact(16, from: handle),
                          format[2] == 1 || format[2] == 2, format[3] == 0,
                          format[14] == 32, format[15] == 0 else {
                        throw DecoderError.transcodeFailed("Invalid WAV format from FFmpeg")
                    }
                    channels = Int(format[2])
                    try discardBytes(Int(size) - 16 + Int(size & 1), from: handle)
                    continue
                }
                if matches(chunkHeader, at: 0, data) {
                    guard let channels else { throw DecoderError.transcodeFailed("Missing WAV format") }
                    var accumulator: FloatPCMAccumulator
                    if size == UInt32.max {
                        // Pipes omit the data size. Avoid copying two large planes into
                        // larger ones, allowing for codec padding. Bound untrusted metadata.
                        let duration = estimatedDuration.map { $0.isFinite ? max(0, $0) : 0 } ?? 0
                        accumulator = FloatPCMAccumulator(channels: channels, capacity: Int(min(duration, 4 * 3600) * 44_100) + 8192)
                        try readPayloadToEOF(from: handle, into: &accumulator, decoded: decoded)
                    } else {
                        let byteCount = Int(size)
                        accumulator = FloatPCMAccumulator(channels: channels,
                                                          capacity: byteCount / MemoryLayout<Float>.size / channels)
                        try readPayload(byteCount: byteCount, from: handle, into: &accumulator, decoded: decoded)
                        if size & 1 == 1 {
                            try discardBytes(1, from: handle)
                        }
                        discardToEndOfFile(handle)
                    }
                    return try accumulator.finish()
                }

                let byteCount = Int(size)
                try discardBytes(byteCount + (byteCount & 1), from: handle)
            }

            throw DecoderError.transcodeFailed("WAV data chunk not found")
        }

        private static func readExact(_ byteCount: Int, from handle: FileHandle) throws -> Data? {
            guard byteCount > 0 else { return Data() }

            var result = Data()
            result.reserveCapacity(byteCount)
            while result.count < byteCount {
                let chunk = handle.readData(ofLength: byteCount - result.count)
                if chunk.isEmpty {
                    if result.isEmpty { return nil }
                    throw DecoderError.transcodeFailed("Truncated WAV output from FFmpeg")
                }
                result.append(chunk)
            }
            return result
        }

        private static func readPayload(
            byteCount: Int,
            from handle: FileHandle,
            into accumulator: inout FloatPCMAccumulator,
            decoded: DecodedHandler
        ) throws {
            var remaining = byteCount
            while remaining > 0 {
                let chunk = autoreleasepool { handle.readData(ofLength: min(ioChunkSize, remaining)) }
                if chunk.isEmpty {
                    throw DecoderError.transcodeFailed("Truncated WAV data chunk from FFmpeg")
                }
                accumulator.appendBytes(chunk)
                decoded(accumulator.decoded, accumulator.peak)
                remaining -= chunk.count
            }
        }

        private static func readPayloadToEOF(
            from handle: FileHandle,
            into accumulator: inout FloatPCMAccumulator,
            decoded: DecodedHandler
        ) throws {
            // Drain temporary NSData objects per read, even on long tracks.
            while true {
                let chunk = autoreleasepool { handle.readData(ofLength: ioChunkSize) }
                if chunk.isEmpty { return }
                accumulator.appendBytes(chunk)
                decoded(accumulator.decoded, accumulator.peak)
            }
        }

        private static func discardBytes(_ byteCount: Int, from handle: FileHandle) throws {
            var remaining = byteCount
            while remaining > 0 {
                let chunk = autoreleasepool { handle.readData(ofLength: min(ioChunkSize, remaining)) }
                if chunk.isEmpty {
                    throw DecoderError.transcodeFailed("Truncated WAV chunk from FFmpeg")
                }
                remaining -= chunk.count
            }
        }

        private static func matches(_ bytes: Data, at offset: Int, _ expected: [UInt8]) -> Bool {
            guard offset >= 0, bytes.count >= offset + expected.count else { return false }
            for index in expected.indices where bytes[offset + index] != expected[index] {
                return false
            }
            return true
        }

        private static func readUInt32LE(_ bytes: Data, at offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }
    }

    #if VJDECK_TESTING
    /// Run the production streaming parser against a controlled byte stream.
    static func readWAVSamplesForTesting(from handle: FileHandle, decoded: (DeckPCM, Float) -> Void = { _, _ in }) throws -> DeckPCM {
        try withoutActuallyEscaping(decoded) { try WAVFloat32StreamReader.readSamples(from: handle, decoded: $0) }
    }
    #endif

    private struct FloatPCMAccumulator {
        let channels: Int
        private var buffer: PCMBuffer
        private var count = 0
        /// The loudest sample so far.
        private(set) var peak: Float = 0
        private var pending = Data()
        /// An aligned copy of each stereo chunk, reused, to split from.
        private var interleaved = [Float]()

        /// `capacity`: the frames expected. Too few cost a copy.
        init(channels: Int, capacity: Int) {
            self.channels = channels
            buffer = PCMBuffer(capacity: capacity, isMono: channels == 1)
        }

        /// What is decoded so far.
        var decoded: DeckPCM { DeckPCM(buffer, count: count) }

        private mutating func makeRoom(for frames: Int) {
            guard count + frames > buffer.capacity else { return }
            let larger = PCMBuffer(capacity: max(count + frames, 2 * buffer.capacity), isMono: buffer.isMono)
            larger.left.update(from: buffer.left, count: count)
            if !buffer.isMono { larger.right.update(from: buffer.right, count: count) }
            buffer = larger
        }

        mutating func appendBytes(_ data: Data) {
            // A pipe read can split a frame anywhere, even inside a Float.
            let frameBytes = channels * MemoryLayout<Float>.size
            var chunk = data
            if !pending.isEmpty {
                pending.append(data)
                chunk = pending
                pending = Data()
            }
            let frames = chunk.count / frameBytes
            let remainder = chunk.count % frameBytes
            if remainder > 0 { pending = Data(chunk.suffix(remainder)) }
            guard frames > 0 else { return }
            makeRoom(for: frames)
            let left = buffer.left + count
            let right = buffer.right + count
            chunk.withUnsafeBytes { bytes in
                // Data may be unaligned, including its inline representation,
                // so it is only ever copied as bytes.
                let src = bytes.baseAddress!
                if channels == 1 {
                    UnsafeMutableRawPointer(left).copyMemory(from: src, byteCount: frames * frameBytes)
                    peak = max(peak, vDSP.maximumMagnitude(UnsafeBufferPointer(start: left, count: frames)))
                    return
                }
                if interleaved.count < frames * 2 { interleaved = [Float](repeating: 0, count: frames * 2) }
                interleaved.withUnsafeMutableBufferPointer { pairs in
                    UnsafeMutableRawPointer(pairs.baseAddress!).copyMemory(from: src, byteCount: frames * frameBytes)
                    cblas_scopy(Int32(frames), pairs.baseAddress!, 2, left, 1)
                    cblas_scopy(Int32(frames), pairs.baseAddress! + 1, 2, right, 1)
                    peak = max(peak, vDSP.maximumMagnitude(UnsafeBufferPointer(rebasing: pairs[0..<(frames * 2)])))
                }
            }
            count += frames
        }

        func finish() throws -> DeckPCM {
            guard pending.isEmpty else {
                throw DecoderError.transcodeFailed("WAV data chunk ended mid-frame")
            }
            return decoded
        }
    }

    static func cleanupTempFiles() {
        let tempDir = FileManager.default.temporaryDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil) else { return }
        // Audio is now piped into memory. Remove disk artifacts left by older
        // remux/audio extraction builds.
        for file in files where file.lastPathComponent.contains("_remuxed.mp4")
            || file.lastPathComponent.contains("_audio.m4a")
            || file.lastPathComponent.contains("_audio.wav") {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
