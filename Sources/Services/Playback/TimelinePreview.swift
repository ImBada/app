import Foundation
import CoreVideo

/// Pictures spread over the whole file, for scrubbing to places playback has
/// not been. Its own thread decodes the file once through, in a context of its
/// own, and keeps as many pictures as the memory budget holds.
final class TimelinePreview: @unchecked Sendable {
    /// How far apart the pictures are, in seconds, and how large.
    private struct Sampling {
        var interval = 0.2
        var width = 0
        var height = 0
        var byteBudget = 0
        var durationSec = 0.0

        /// Spreads what the budget holds over the file.
        mutating func spread(bytesPerPixel: Int) {
            let capacity = max(1, byteBudget / max(1, width * height * bytesPerPixel))
            interval = 1 / min(12, max(0.25, Double(capacity) / durationSec))
        }
    }

    private let cache = TimelinePreviewFrameCache()
    /// Serializes start and stop. Taken before `lock`.
    private let lifecycleLock = NSLock()
    /// Protects everything below. Never held while decoding or waiting.
    private let lock = NSLock()
    private var budgetMB: Int
    private var sampling = Sampling()
    private var thread: Thread?
    private var stoppedSemaphore: DispatchSemaphore?
    /// A thread with another generation stops at its next frame.
    private var generation = 0
    private var _isClosed = false
    #if VJDECK_TESTING
    private var threadStarts = 0
    var threadStartsForTesting: Int { lock.withLock { threadStarts } }
    var pictureCountForTesting: Int { cache.countForTesting }
    var isDecodingForTesting: Bool { lock.withLock { thread != nil } }
    #endif

    init(budgetMB: Int) {
        self.budgetMB = Self.clampedBudgetMB(budgetMB)
    }

    /// While true, `start` does nothing. Set before the last `stop` of a
    /// teardown, so that nothing can start the thread again behind it.
    var isClosed: Bool {
        get { lock.withLock { _isClosed } }
        set { lock.withLock { _isClosed = newValue } }
    }

    /// Whether the budget changed. `configure` and `start` apply it.
    func setBudget(_ newBudgetMB: Int) -> Bool {
        let clamped = Self.clampedBudgetMB(newBudgetMB)
        return lock.withLock {
            guard clamped != budgetMB else { return false }
            budgetMB = clamped
            return true
        }
    }

    /// Spreads what the budget holds over the file.
    func configure(width: Int, height: Int, durationSec: Double) {
        guard width > 0, height > 0, durationSec.isFinite, durationSec > 0 else { return }

        let previewW = Self.evenDimension(width)
        let previewH = Self.evenDimension(height)
        let budgetMB = lock.withLock { self.budgetMB }
        let byteBudget = budgetMB * 1024 * 1024
        cache.resize(byteBudget: byteBudget)

        var sampling = Sampling(width: previewW, height: previewH, byteBudget: byteBudget, durationSec: durationSec)
        sampling.spread(bytesPerPixel: Self.usualBytesPerPixel)
        lock.withLock { self.sampling = sampling }

        #if DEBUG
        print("[FFmpegLib] Timeline preview cache: \(budgetMB)MB @ \(String(format: "%.2f", 1 / sampling.interval))fps (\(previewW)x\(previewH))")
        #endif
    }

    /// Stops the thread and starts a new one on this file, which waits for the
    /// old one to end: reading a slow disk can take it longer than the caller,
    /// the main thread, may wait. The pictures stay: `flush` drops the last file's.
    func start(url: URL) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        guard !isClosed else { return }

        let (generation, previousStopped) = lock.withLock {
            self.generation &+= 1
            return (self.generation, self.stoppedSemaphore)
        }

        let stoppedSemaphore = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self, url, generation] in
            defer {
                if let self {
                    self.lock.withLock {
                        if self.generation == generation {
                            self.thread = nil
                            self.stoppedSemaphore = nil
                        }
                    }
                }
                stoppedSemaphore.signal()
            }

            previousStopped?.wait()
            self?.decodeLoop(url: url, generation: generation)
        }
        thread.name = "FFmpegTimelinePreviewThread"
        thread.qualityOfService = .utility

        lock.withLock {
            self.thread = thread
            self.stoppedSemaphore = stoppedSemaphore
            #if VJDECK_TESTING
            threadStarts += 1
            #endif
        }

        thread.start()
    }

    /// Whether the thread has stopped, waiting for it up to `timeout`.
    func stop(timeout: DispatchTimeInterval) -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        return stopLocked(timeout: timeout)
    }

    func flush() {
        cache.flush()
    }

    #if DEBUG
    func pixelBufferHit(nearPTS pts: Double) -> TimelinePreviewCacheHit? {
        cache.pixelBufferHit(nearPTS: pts, tolerance: lookupTolerance)
    }
    #else
    func pixelBuffer(nearPTS pts: Double) -> CVPixelBuffer? {
        cache.pixelBuffer(nearPTS: pts, tolerance: lookupTolerance)
    }
    #endif

    private var lookupTolerance: Double {
        max(0.05, min(0.25, lock.withLock { sampling.interval } * 0.75))
    }

    // MARK: - Thread

    private func stopLocked(timeout: DispatchTimeInterval) -> Bool {
        let stoppedSemaphore = lock.withLock {
            generation &+= 1
            return self.stoppedSemaphore
        }
        guard let stoppedSemaphore else { return true }

        guard stoppedSemaphore.wait(timeout: .now() + timeout) == .success else {
            print("[FFmpegLib] Timeline preview thread stop timed out")
            return false
        }

        lock.withLock {
            thread = nil
            self.stoppedSemaphore = nil
        }
        return true
    }

    private func isCurrent(_ generation: Int) -> Bool {
        lock.withLock { self.generation == generation }
    }

    private func decodeLoop(url: URL, generation: Int) {
        guard isCurrent(generation), let context = AuxiliaryDecodeContext.open(url: url) else { return }
        defer { context.close() }

        var pkt: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        var frm: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        defer {
            av_packet_free(&pkt)
            av_frame_free(&frm)
        }
        guard let packet = pkt, let frame = frm else { return }

        let timelineStartSeconds = LibavTime.timelineStart(in: context.formatCtx)
        var sampling = lock.withLock { self.sampling }
        guard sampling.width > 0, sampling.height > 0 else { return }
        var interval = max(0.05, sampling.interval)
        let converter = SoftwareFrameConverter(width: sampling.width, height: sampling.height)

        var nextSamplePTS = 0.0
        var inserted = 0
        var decoded = 0
        let batchSize = 120

        while isCurrent(generation) {
            let readRet = av_read_frame(context.formatCtx, packet)
            if readRet < 0 { break }

            if packet.pointee.stream_index != context.streamIdx {
                av_packet_unref(packet)
                continue
            }

            avcodec_send_packet(context.codecCtx, packet)
            av_packet_unref(packet)

            while isCurrent(generation) {
                let recvRet = avcodec_receive_frame(context.codecCtx, frame)
                if recvRet < 0 { break }
                decoded += 1
                if decoded == 1, Self.isKeptAsBGRA(frame) {
                    lock.withLock {
                        guard self.generation == generation else { return }
                        self.sampling.spread(bytesPerPixel: 4)
                        sampling = self.sampling
                    }
                    interval = max(0.05, sampling.interval)
                }

                var rawPTS = frame.pointee.pts
                if rawPTS == LibavTime.noPTS {
                    rawPTS = frame.pointee.best_effort_timestamp
                }
                guard rawPTS != LibavTime.noPTS else {
                    av_frame_unref(frame)
                    continue
                }

                let pts = LibavTime.correctedTimestamp(Double(rawPTS) * av_q2d(context.timeBase) - timelineStartSeconds)
                guard pts.isFinite, pts >= 0 else {
                    av_frame_unref(frame)
                    continue
                }

                if pts + interval * 0.25 >= nextSamplePTS {
                    if !cache.contains(nearPTS: pts, tolerance: interval * 0.45),
                       let cached = Self.capture(frame, pts: pts, width: sampling.width, height: sampling.height, converter: converter) {
                        cache.insert(cached)
                        inserted += 1
                    }
                    while nextSamplePTS <= pts {
                        nextSamplePTS += interval
                    }
                }

                av_frame_unref(frame)

                if decoded % batchSize == 0 {
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
        }

        #if DEBUG
        if inserted > 0 {
            print("[FFmpegLib] Timeline preview cache filled: \(inserted) frames")
        }
        #endif
    }

    // MARK: - Sizes

    private static func evenDimension(_ value: Int) -> Int {
        return max(2, value - (value % 2))
    }

    /// Timeline preview mostly caches VideoToolbox biplanar frames. A
    /// conservative 10-bit/stride estimate, so FPS planning matches real memory
    /// pressure better than the compact 8-bit NV12 fallback size.
    private static let usualBytesPerPixel = 3

    private static func clampedBudgetMB(_ budgetMB: Int) -> Int {
        return max(500, min(4000, budgetMB))
    }

    // MARK: - Frame Capture

    /// A software decoder's picture that the compact 8-bit 4:2:0 copy cannot hold.
    private static func isKeptAsBGRA(_ frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        ![AV_PIX_FMT_VIDEOTOOLBOX, AV_PIX_FMT_NV12, AV_PIX_FMT_YUV420P].contains { $0.rawValue == frame.pointee.format }
    }

    private static func capture(
        _ frame: UnsafeMutablePointer<AVFrame>,
        pts: Double,
        width dstW: Int,
        height dstH: Int,
        converter: SoftwareFrameConverter
    ) -> CachedFrame? {
        guard dstW > 0, dstH > 0, dstW % 2 == 0, dstH % 2 == 0 else { return nil }

        if isKeptAsBGRA(frame) {
            return converter.pixelBuffer(from: frame).map { CachedFrame(pixelBuffer: $0, pts: pts) }
        }

        if frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            guard let cvBuf = frame.pointee.data.3 else { return nil }
            let pixelBuffer = Unmanaged<CVPixelBuffer>.fromOpaque(cvBuf).takeUnretainedValue()
            if CachedFrame.isDirectlyCacheable(pixelBuffer) {
                return CachedFrame(pixelBuffer: pixelBuffer, pts: pts)
            }
            return makeCachedNV12Frame(from: pixelBuffer, pts: pts, width: dstW, height: dstH)
        }

        if frame.pointee.format == AV_PIX_FMT_NV12.rawValue {
            guard let yData = frame.pointee.data.0,
                  let uvData = frame.pointee.data.1 else { return nil }
            return makeCachedNV12FrameFromNV12Planes(
                yData: yData,
                yStride: Int(frame.pointee.linesize.0),
                uvData: uvData,
                uvStride: Int(frame.pointee.linesize.1),
                sourceWidth: Int(frame.pointee.width),
                sourceHeight: Int(frame.pointee.height),
                pts: pts,
                width: dstW,
                height: dstH
            )
        }

        guard let yData = frame.pointee.data.0,
              let uData = frame.pointee.data.1,
              let vData = frame.pointee.data.2 else { return nil }

        return makeCachedNV12FrameFromPlanarYUV420(
            yData: yData,
            yStride: Int(frame.pointee.linesize.0),
            uData: uData,
            uStride: Int(frame.pointee.linesize.1),
            vData: vData,
            vStride: Int(frame.pointee.linesize.2),
            sourceWidth: Int(frame.pointee.width),
            sourceHeight: Int(frame.pointee.height),
            pts: pts,
            width: dstW,
            height: dstH
        )
    }

    private static func makeCachedNV12Frame(
        from pixelBuffer: CVPixelBuffer,
        pts: Double,
        width dstW: Int,
        height dstH: Int
    ) -> CachedFrame? {
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let srcW = CVPixelBufferGetWidth(pixelBuffer)
        let srcH = CVPixelBufferGetHeight(pixelBuffer)
        guard srcW > 0, srcH > 0, CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return nil }

        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

        if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            return makeCachedNV12FrameFromNV12Planes(
                yData: yBase.assumingMemoryBound(to: UInt8.self),
                yStride: yStride,
                uvData: uvBase.assumingMemoryBound(to: UInt8.self),
                uvStride: uvStride,
                sourceWidth: srcW,
                sourceHeight: srcH,
                pts: pts,
                width: dstW,
                height: dstH
            )
        }

        if fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange {
            return makeCachedNV12FrameFromP010Planes(
                yData: yBase.assumingMemoryBound(to: UInt16.self),
                yStridePixels: yStride / MemoryLayout<UInt16>.stride,
                uvData: uvBase.assumingMemoryBound(to: UInt16.self),
                uvStridePixels: uvStride / MemoryLayout<UInt16>.stride,
                sourceWidth: srcW,
                sourceHeight: srcH,
                pts: pts,
                width: dstW,
                height: dstH
            )
        }

        return nil
    }

    private static func makeCachedNV12FrameFromNV12Planes(
        yData: UnsafePointer<UInt8>,
        yStride: Int,
        uvData: UnsafePointer<UInt8>,
        uvStride: Int,
        sourceWidth srcW: Int,
        sourceHeight srcH: Int,
        pts: Double,
        width dstW: Int,
        height dstH: Int
    ) -> CachedFrame? {
        guard srcW > 0, srcH > 0 else { return nil }

        let ySize = dstW * dstH
        let uvSize = ySize / 2
        let nv12 = [UInt8](unsafeUninitializedCapacity: ySize + uvSize) { buffer, count in
            let dst = buffer.baseAddress!
            for row in 0..<dstH {
                let srcY = min(srcH - 1, row * srcH / dstH)
                let srcRow = yData + srcY * yStride
                let dstRow = dst + row * dstW
                for col in 0..<dstW {
                    let srcX = min(srcW - 1, col * srcW / dstW)
                    dstRow[col] = srcRow[srcX]
                }
            }

            let uvDst = dst + ySize
            let srcUVH = max(1, srcH / 2)
            let srcUVW = max(1, srcW / 2)
            let dstUVH = dstH / 2
            let dstUVW = dstW / 2
            for row in 0..<dstUVH {
                let srcY = min(srcUVH - 1, row * srcUVH / max(1, dstUVH))
                let srcRow = uvData + srcY * uvStride
                let dstRow = uvDst + row * dstW
                for col in 0..<dstUVW {
                    let srcX = min(srcUVW - 1, col * srcUVW / max(1, dstUVW))
                    dstRow[col * 2] = srcRow[srcX * 2]
                    dstRow[col * 2 + 1] = srcRow[srcX * 2 + 1]
                }
            }
            count = ySize + uvSize
        }
        return CachedFrame(nv12Data: nv12, pts: pts, width: dstW, height: dstH)
    }

    private static func makeCachedNV12FrameFromP010Planes(
        yData: UnsafePointer<UInt16>,
        yStridePixels: Int,
        uvData: UnsafePointer<UInt16>,
        uvStridePixels: Int,
        sourceWidth srcW: Int,
        sourceHeight srcH: Int,
        pts: Double,
        width dstW: Int,
        height dstH: Int
    ) -> CachedFrame? {
        guard srcW > 0, srcH > 0 else { return nil }

        let ySize = dstW * dstH
        let uvSize = ySize / 2
        let nv12 = [UInt8](unsafeUninitializedCapacity: ySize + uvSize) { buffer, count in
            let dst = buffer.baseAddress!
            for row in 0..<dstH {
                let srcY = min(srcH - 1, row * srcH / dstH)
                let srcRow = yData + srcY * yStridePixels
                let dstRow = dst + row * dstW
                for col in 0..<dstW {
                    let srcX = min(srcW - 1, col * srcW / dstW)
                    dstRow[col] = UInt8(truncatingIfNeeded: srcRow[srcX] >> 8)
                }
            }

            let uvDst = dst + ySize
            let srcUVH = max(1, srcH / 2)
            let srcUVW = max(1, srcW / 2)
            let dstUVH = dstH / 2
            let dstUVW = dstW / 2
            for row in 0..<dstUVH {
                let srcY = min(srcUVH - 1, row * srcUVH / max(1, dstUVH))
                let srcRow = uvData + srcY * uvStridePixels
                let dstRow = uvDst + row * dstW
                for col in 0..<dstUVW {
                    let srcX = min(srcUVW - 1, col * srcUVW / max(1, dstUVW))
                    dstRow[col * 2] = UInt8(truncatingIfNeeded: srcRow[srcX * 2] >> 8)
                    dstRow[col * 2 + 1] = UInt8(truncatingIfNeeded: srcRow[srcX * 2 + 1] >> 8)
                }
            }
            count = ySize + uvSize
        }
        return CachedFrame(nv12Data: nv12, pts: pts, width: dstW, height: dstH)
    }

    private static func makeCachedNV12FrameFromPlanarYUV420(
        yData: UnsafePointer<UInt8>,
        yStride: Int,
        uData: UnsafePointer<UInt8>,
        uStride: Int,
        vData: UnsafePointer<UInt8>,
        vStride: Int,
        sourceWidth srcW: Int,
        sourceHeight srcH: Int,
        pts: Double,
        width dstW: Int,
        height dstH: Int
    ) -> CachedFrame? {
        guard srcW > 0, srcH > 0 else { return nil }

        let ySize = dstW * dstH
        let uvSize = ySize / 2
        let nv12 = [UInt8](unsafeUninitializedCapacity: ySize + uvSize) { buffer, count in
            let dst = buffer.baseAddress!
            for row in 0..<dstH {
                let srcY = min(srcH - 1, row * srcH / dstH)
                let srcRow = yData + srcY * yStride
                let dstRow = dst + row * dstW
                for col in 0..<dstW {
                    let srcX = min(srcW - 1, col * srcW / dstW)
                    dstRow[col] = srcRow[srcX]
                }
            }

            let uvDst = dst + ySize
            let srcUVH = max(1, srcH / 2)
            let srcUVW = max(1, srcW / 2)
            let dstUVH = dstH / 2
            let dstUVW = dstW / 2
            for row in 0..<dstUVH {
                let srcY = min(srcUVH - 1, row * srcUVH / max(1, dstUVH))
                let uRow = uData + srcY * uStride
                let vRow = vData + srcY * vStride
                let dstRow = uvDst + row * dstW
                for col in 0..<dstUVW {
                    let srcX = min(srcUVW - 1, col * srcUVW / max(1, dstUVW))
                    dstRow[col * 2] = uRow[srcX]
                    dstRow[col * 2 + 1] = vRow[srcX]
                }
            }
            count = ySize + uvSize
        }
        return CachedFrame(nv12Data: nv12, pts: pts, width: dstW, height: dstH)
    }
}
