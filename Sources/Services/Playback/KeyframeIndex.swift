import Foundation

/// The times of a file's keyframes, scanned in the background.
/// Reverse playback decodes one keyframe interval at a time and asks here where
/// the one before starts.
final class KeyframeIndex: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Double] = []  // sorted ascending
    private var task: Task<Void, Never>?
    private var generation = 0

    #if VJDECK_TESTING
    var timesForTesting: [Double] { lock.withLock { times } }
    #endif

    /// Forgets the last file and scans this one.
    func start(url: URL) {
        let generation = reset()
        let task = Task.detached(priority: .utility) { [weak self, url, generation] in
            do {
                let times = try Self.scan(url: url)
                try Task.checkCancellation()
                self?.complete(times, generation: generation)
            } catch is CancellationError {
                return
            } catch {
                self?.fail(generation: generation)
                print("[FFmpegLib] Keyframe index failed: \(error)")
            }
        }

        lock.withLock {
            if self.generation == generation {
                self.task = task
            } else {
                task.cancel()
            }
        }
    }

    func cancel() {
        reset()
    }

    /// The last keyframe more than 10 ms before `time`, or nil if there is none.
    /// While the times are not known, 60 frames back, but 0.5 to 2 seconds, or
    /// nil if that is before the file's start.
    func keyframe(before time: Double, fps: Double) -> Double? {
        lock.lock()
        defer { lock.unlock() }

        guard !times.isEmpty else {
            let fallbackStep = max(0.5, min(2.0, 60.0 / max(1.0, fps)))
            let fallbackPTS = time - fallbackStep
            return fallbackPTS > 0.01 ? max(0, fallbackPTS) : nil
        }

        // Binary search for the largest keyframe time < time
        var lo = 0, hi = times.count - 1
        var result: Double?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if times[mid] < time - 0.01 {
                result = times[mid]
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return result
    }

    @discardableResult
    private func reset() -> Int {
        let (oldTask, newGeneration) = lock.withLock {
            defer { task = nil }
            generation += 1
            times.removeAll()
            return (task, generation)
        }
        oldTask?.cancel()
        return newGeneration
    }

    private func complete(_ keyframes: [Double], generation: Int) {
        let isCurrent = lock.withLock {
            guard self.generation == generation else { return false }
            times = keyframes
            task = nil
            return true
        }
        guard isCurrent else { return }
        print("[FFmpegLib] Keyframe index: \(keyframes.count) keyframes")
    }

    private func fail(generation: Int) {
        lock.withLock {
            guard self.generation == generation else { return }
            task = nil
            times.removeAll()
        }
    }

    private static func scan(url: URL) throws -> [Double] {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?

        var ret = avformat_open_input(&fmtCtx, url.path, nil, nil)
        guard ret == 0, let openedFmtCtx = fmtCtx else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("keyframe avformat_open_input failed: \(ret)")
        }
        defer { avformat_close_input(&fmtCtx) }

        ret = avformat_find_stream_info(openedFmtCtx, nil)
        guard ret >= 0 else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("keyframe avformat_find_stream_info failed: \(ret)")
        }

        let streamIdx = av_find_best_stream(openedFmtCtx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard streamIdx >= 0 else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("keyframe video stream not found")
        }

        let stream = openedFmtCtx.pointee.streams[Int(streamIdx)]!
        let timeBase = stream.pointee.time_base
        let timelineStartSeconds = LibavTime.timelineStart(in: openedFmtCtx)

        func seconds(_ timestamp: Int64) -> Double {
            LibavTime.correctedTimestamp(Double(timestamp) * av_q2d(timeBase) - timelineStartSeconds)
        }
        if let timestamps = HapDecoder.frameTimestamps(of: stream) {
            return timestamps.map(seconds).filter { $0.isFinite && $0 >= 0 }.sorted()
        }

        var keyframes: [Double] = []
        var pkt = av_packet_alloc()
        defer { av_packet_free(&pkt) }
        guard let packet = pkt else { return keyframes }

        // Scan all video packets for keyframes
        while av_read_frame(openedFmtCtx, packet) >= 0 {
            if Task.isCancelled {
                av_packet_unref(packet)
                throw CancellationError()
            }

            if packet.pointee.stream_index == streamIdx,
               packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                let rawPTS = packet.pointee.pts != LibavTime.noPTS ? packet.pointee.pts : packet.pointee.dts
                if rawPTS != LibavTime.noPTS {
                    let pts = seconds(rawPTS)
                    if pts.isFinite && pts >= 0 {
                        keyframes.append(pts)
                    }
                }
            }
            av_packet_unref(packet)
        }

        return keyframes.sorted()
    }
}
