import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

/// Small pictures of a file for the Clips window, decoded beside playback. Reads the disk and
/// decodes: never on the main thread.
enum ClipPictureReader {
    /// About where the picture of a clip is from unless one was chosen: past a black or faded-in start.
    static func usualTime(duration: Double) -> Double { min(duration * 0.1, 5) }

    /// The file's picture at `time`, in seconds, or at its usual place; nil when it has none.
    static func picture(of url: URL, at time: Double?, fitting size: CGSize) -> CGImage? {
        let kind = MediaFileSupport.kind(for: url)
        guard !kind.isStillVisual else { return stillPicture(of: url, isPDF: kind == .pdf, fitting: size) }
        guard let video = Video(url: url, fitting: size) else { return nil }
        return time.map { video.picture(at: $0) } ?? video.usualPicture()
    }

    /// A longer video's strip is made of its keyframes only.
    static let longestReadThrough = 30.0

    /// `count` pictures spread over a video, in order, each from about the middle of its part. Ends
    /// early once `isWanted` is false. The decoder is needed for playback, so as few frames as
    /// possible are decoded: a keyframe where there is one, and what is between them in a short video.
    static func strip(of url: URL, count: Int, fitting size: CGSize, longestReadThrough: Double = longestReadThrough,
                      isWanted: () -> Bool, each: (_ index: Int, _ time: Double, _ picture: CGImage) -> Void) {
        guard !MediaFileSupport.kind(for: url).isStillVisual, let video = Video(url: url, fitting: size),
              video.duration > 0 else { return }
        video.skipUnreferencedFrames()
        let readsThrough = video.duration <= longestReadThrough
        for index in 0..<count {
            let time = (Double(index) + 0.5) / Double(count) * video.duration
            guard isWanted(), let picture = video.roughPicture(at: time, readsThrough: readsThrough, isWanted: isWanted) else { return }
            each(index, picture.time, picture.image)
        }
    }

    private static func stillPicture(of url: URL, isPDF: Bool, fitting size: CGSize) -> CGImage? {
        guard isPDF else {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(max(size.width, size.height)),
            ] as CFDictionary)
        }
        guard let page = CGPDFDocument(url as CFURL)?.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        let isTurned = page.rotationAngle % 180 != 0
        let fitted = fit(isTurned ? CGSize(width: box.height, height: box.width) : box.size, in: size)
        guard fitted.width >= 1, fitted.height >= 1,
              let context = CGContext(data: nil, width: Int(fitted.width), height: Int(fitted.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let rect = CGRect(origin: .zero, size: fitted)
        context.setFillColor(.white)
        context.fill(rect)
        // `getDrawingTransform` only ever makes a page smaller.
        let scale = max(1, fitted.width / max(isTurned ? box.height : box.width, 1))
        context.scaleBy(x: scale, y: scale)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: fitted.width / scale, height: fitted.height / scale),
                                                     rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    /// The largest even size of the same shape that fits.
    private static func fit(_ size: CGSize, in limit: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = min(limit.width / size.width, limit.height / size.height)
        func even(_ value: CGFloat) -> CGFloat { max(2, (value * scale / 2 + 0.01).rounded(.down) * 2) }
        return CGSize(width: even(size.width), height: even(size.height))
    }

    /// A video that is read from front to back, skipping to the keyframe before each wanted picture.
    private final class Video {
        let duration: Double
        private var context: AuxiliaryDecodeContext
        private let stream: UnsafeMutablePointer<AVStream>
        private let start: Double
        private let size: CGSize
        private lazy var converter = SoftwareFrameConverter(width: Int(size.width), height: Int(size.height))
        private var transfer: VTPixelTransferSession?
        private var packet = av_packet_alloc()
        /// The frame that was read last. At the end of the file it stays.
        private var frame = av_frame_alloc()
        private var next = av_frame_alloc()
        /// When it is shown; nil before the first.
        private var position: Double?
        private var isDraining = false
        private var isAfterSeek = false
        private var hasDecoded = false
        /// The time of the first keyframe after a seek.
        private var earliest: Int64?
        private var lastRough: (time: Double, image: CGImage)?

        init?(url: URL, fitting limit: CGSize) {
            guard let context = AuxiliaryDecodeContext.open(url: url) else { return nil }
            self.context = context
            stream = context.formatCtx.pointee.streams[Int(context.streamIdx)]!
            start = LibavTime.timelineStart(in: context.formatCtx)
            let length = context.formatCtx.pointee.duration
            duration = length > 0 ? Double(length) / Double(AV_TIME_BASE) : 0
            let parameters = stream.pointee.codecpar.pointee
            size = fit(CGSize(width: Int(parameters.width), height: Int(parameters.height)), in: limit)
            if size.width < 2 || size.height < 2 || packet == nil || frame == nil || next == nil { return nil }
        }

        deinit {
            av_packet_free(&packet)
            av_frame_free(&frame)
            av_frame_free(&next)
            if let transfer { VTPixelTransferSessionInvalidate(transfer) }
            context.close()
        }

        /// The picture shown at `time`; the last one of the file after its end.
        func picture(at time: Double) -> CGImage? {
            goBefore(time)
            // A frame right at it can come out a rounding error before.
            while position.map({ $0 < time - 0.002 }) ?? true {
                guard readFrame() else { break }
            }
            return position == nil ? nil : image()
        }

        /// The first keyframe from the usual time on: a hundred clips may be waiting for theirs, and the
        /// way to a time between two keyframes can take hundreds of frames.
        func usualPicture() -> CGImage? {
            skipUnreferencedFrames()
            let time = usualTime(duration: duration)
            let target = timestamp(at: time)
            // Some kinds of file list their keyframes only once they are looked for.
            if avformat_index_get_entries_count(stream) < 2 { _ = seek(to: target, AVSEEK_FLAG_BACKWARD) }
            if let keyframe = avformat_index_get_entry_from_timestamp(stream, target, 0)?.pointee.timestamp,
               // The end may be black as well.
               Double(keyframe) * av_q2d(context.timeBase) - start <= duration * 0.9,
               seek(to: keyframe, 0), readFrame() {
                return image()
            }
            goBefore(time)
            return readOn(to: time, isWanted: { true }) && position != nil ? image() : nil
        }

        /// Reads up to the frame at `time`, leaving at least half of the decoder to the others. False
        /// when it is not wanted any more.
        private func readOn(to time: Double, isWanted: () -> Bool) -> Bool {
            while position.map({ $0 < time - 0.002 }) ?? true {
                guard isWanted() else { return false }
                let began = ContinuousClock.now
                guard readFrame() else { break }
                Thread.sleep(forTimeInterval: (ContinuousClock.now - began) / .seconds(1))
            }
            return true
        }

        /// No other frame needs them, so the ones that are left still come out right.
        func skipUnreferencedFrames() { context.codecCtx.pointee.skip_frame = AVDISCARD_NONREF }

        /// A picture from about `time`, with its own time. If the video is read through: the last keyframe
        /// before it, or the frame at it when that keyframe was passed. Else always the keyframe, which can
        /// be the same again.
        func roughPicture(at time: Double, readsThrough: Bool, isWanted: () -> Bool) -> (time: Double, image: CGImage)? {
            if !readsThrough {
                // Not by the index: not every kind of file has one, or has read it yet.
                _ = seek(to: timestamp(at: time), AVSEEK_FLAG_BACKWARD)
                guard readFrame() else { return lastRough }
            } else if let keyframe = keyframe(before: time), seek(to: keyframe, 0) || position == nil {
                guard readFrame() else { return lastRough }
            } else {
                guard readOn(to: time, isWanted: isWanted) else { return nil }
            }
            guard let position else { return nil }
            if lastRough?.time != position { lastRough = image().map { (position, $0) } }
            return lastRough
        }

        private func timestamp(at time: Double) -> Int64 { Int64(((time + start) / av_q2d(context.timeBase)).rounded()) }

        /// The last keyframe before `time` when that is further on than what comes next. As the index has
        /// it, which can be the time it is decoded, before the one it is shown at: going there takes a seek
        /// without `AVSEEK_FLAG_BACKWARD`, which would find the keyframe before it.
        private func keyframe(before time: Double) -> Int64? {
            guard let entry = avformat_index_get_entry_from_timestamp(stream, timestamp(at: time), AVSEEK_FLAG_BACKWARD) else { return nil }
            let keyframe = Double(entry.pointee.timestamp) * av_q2d(context.timeBase) - start
            return keyframe > (position ?? 0) + 0.05 ? entry.pointee.timestamp : nil
        }

        /// Goes to a keyframe before `time`, the last one where the kind of file allows it. Some, such as
        /// MPEG-TS, are entered anywhere, and the first frame that can be decoded may be a later one.
        private func goBefore(_ time: Double) {
            // The last one is from before the start: the first frame is decoded before it is shown.
            for place in [time, time - 2, time - 10, -1] {
                guard seek(to: timestamp(at: max(place, -1)), AVSEEK_FLAG_BACKWARD) else { return }
                if readFrame(), let position, position <= time + 0.002 { return }
            }
        }

        private func seek(to timestamp: Int64, _ flags: Int32) -> Bool {
            guard av_seek_frame(context.formatCtx, context.streamIdx, timestamp, flags) >= 0 else { return false }
            if stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_H264, hasDecoded {
                context.renewDecoder()
                hasDecoded = false
            } else {
                avcodec_flush_buffers(context.codecCtx)
            }
            position = nil
            isDraining = false
            (isAfterSeek, earliest) = (true, nil)
            return true
        }

        /// Whether a packet is of use after a seek: from the keyframe on, which is not the first packet in
        /// every kind of file. The next ones can be of frames shown before it: they need others from before
        /// it, and without those decoding fails until the next keyframe. Other codecs than these two cope,
        /// and their keyframes are not marked in every kind of file: MPEG-2 in MPEG-TS has none.
        private func isDecodable(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
            let time = packet.pointee.pts
            if isAfterSeek {
                let codec = stream.pointee.codecpar.pointee.codec_id
                let needsKeyframe = codec == AV_CODEC_ID_H264 || codec == AV_CODEC_ID_HEVC
                guard !needsKeyframe || packet.pointee.flags & AV_PKT_FLAG_KEY != 0 else { return false }
                (isAfterSeek, earliest) = (false, time == LibavTime.noPTS ? nil : time)
            }
            guard time != LibavTime.noPTS, let earliest else { return true }
            return time >= earliest
        }

        private func readFrame() -> Bool {
            guard let packet, let next else { return false }
            while true {
                if avcodec_receive_frame(context.codecCtx, next) >= 0 {
                    var time = next.pointee.pts
                    if time == LibavTime.noPTS { time = next.pointee.best_effort_timestamp }
                    guard time != LibavTime.noPTS, let frame else {
                        av_frame_unref(next)
                        continue
                    }
                    av_frame_unref(frame)
                    av_frame_move_ref(frame, next)
                    position = Double(time) * av_q2d(context.timeBase) - start
                    return true
                }
                guard !isDraining else { return false }
                guard av_read_frame(context.formatCtx, packet) >= 0 else {
                    isDraining = true
                    avcodec_send_packet(context.codecCtx, nil)
                    continue
                }
                if packet.pointee.stream_index == context.streamIdx, isDecodable(packet) {
                    avcodec_send_packet(context.codecCtx, packet)
                    hasDecoded = true
                }
                av_packet_unref(packet)
            }
        }

        private func image() -> CGImage? {
            guard let frame else { return nil }
            let small: CVPixelBuffer?
            if frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
                guard let data = frame.pointee.data.3 else { return nil }
                small = shrink(Unmanaged<CVPixelBuffer>.fromOpaque(data).takeUnretainedValue())
            } else {
                small = converter.pixelBuffer(from: frame)
            }
            guard let small else { return nil }
            var image: CGImage?
            VTCreateCGImageFromCVPixelBuffer(small, options: nil, imageOut: &image)
            return image
        }

        private func shrink(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
            if transfer == nil { VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) }
            var small: CVPixelBuffer?
            CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &small)
            guard let transfer, let small, VTPixelTransferSessionTransferImage(transfer, from: buffer, to: small) == noErr else { return nil }
            return small
        }
    }
}
