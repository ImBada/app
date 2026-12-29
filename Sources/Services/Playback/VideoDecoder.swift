import CoreVideo
import Foundation

/// The decoder of a file's video: libavcodec's, on VideoToolbox where that can, or `HapDecoder`. Both
/// take packets and give frames as libavcodec does; HAP frames hold a picture as VideoToolbox's do.
/// Used by one thread at a time.
final class VideoDecoder {
    private var context: UnsafeMutablePointer<AVCodecContext>?
    private let hap: HapDecoder?
    /// The HAP packet sent last, until it is received.
    private var hapFrame: (picture: CVPixelBuffer, pts: Int64, duration: Int64)?

    init(_ parameters: UnsafeMutablePointer<AVCodecParameters>) throws {
        if HapDecoder.canDecode(parameters.pointee) {
            hap = HapDecoder(width: Int(parameters.pointee.width), height: Int(parameters.pointee.height))
            guard hap != nil else { throw FFmpegDecoder.DecoderError.transcodeFailed("This Mac's GPU cannot decode HAP") }
            return
        }
        hap = nil
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id) else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("Codec not found: \(parameters.pointee.codec_id)")
        }
        context = avcodec_alloc_context3(codec)
        guard let context else {
            throw FFmpegDecoder.DecoderError.transcodeFailed("avcodec_alloc_context3 failed")
        }
        var result = avcodec_parameters_to_context(context, parameters)
        guard result >= 0 else {
            close()
            throw FFmpegDecoder.DecoderError.transcodeFailed("avcodec_parameters_to_context failed: \(result)")
        }
        Self.enableVideoToolbox(context)
        result = avcodec_open2(context, codec, nil)
        guard result == 0 else {
            close()
            throw FFmpegDecoder.DecoderError.transcodeFailed("avcodec_open2 failed: \(result)")
        }
    }

    deinit { close() }

    /// Frees it now, on the caller's thread.
    func close() {
        if context != nil { avcodec_free_context(&context) }
        hapFrame = nil
    }

    /// Nil at the end of the file: the frames still held back come out.
    func send(_ packet: UnsafeMutablePointer<AVPacket>?) {
        if let context {
            avcodec_send_packet(context, packet)
        } else if let hap, let packet = packet?.pointee, let data = packet.data, packet.size > 0,
                  // Cut off by an edit list.
                  packet.flags & AV_PKT_FLAG_DISCARD == 0 {
            let pts = packet.pts != LibavTime.noPTS ? packet.pts : packet.dts
            hapFrame = hap.picture(from: UnsafeRawBufferPointer(start: data, count: Int(packet.size))).map { ($0, pts, packet.duration) }
        }
    }

    /// Whether `frame` now has the next one; false when there is none without another packet.
    func receive(_ frame: UnsafeMutablePointer<AVFrame>) -> Bool {
        if let context { return avcodec_receive_frame(context, frame) >= 0 }
        guard let (picture, pts, duration) = hapFrame else { return false }
        hapFrame = nil
        let retained = Unmanaged.passRetained(picture)
        let data = retained.toOpaque().assumingMemoryBound(to: UInt8.self)
        guard let buffer = av_buffer_create(data, MemoryLayout<UnsafeRawPointer>.size, { _, data in
            data.map { Unmanaged<CVPixelBuffer>.fromOpaque($0).release() }
        }, data, 0) else {
            retained.release()
            return false
        }
        av_frame_unref(frame)
        frame.pointee.format = AV_PIX_FMT_VIDEOTOOLBOX.rawValue
        frame.pointee.width = Int32(CVPixelBufferGetWidth(picture))
        frame.pointee.height = Int32(CVPixelBufferGetHeight(picture))
        frame.pointee.buf.0 = buffer
        frame.pointee.data.3 = data
        frame.pointee.pts = pts
        frame.pointee.best_effort_timestamp = pts
        frame.pointee.duration = duration
        return true
    }

    /// Forgets what was sent, for a seek.
    func flush() {
        if let context { avcodec_flush_buffers(context) }
        hapFrame = nil
    }

    /// For when no more is decoded for a while.
    func releaseUnusedPictures() { hap?.releaseUnusedPictures() }

    /// Which frames are not decoded.
    var skippedFrames: AVDiscard {
        get { context?.pointee.skip_frame ?? AVDISCARD_DEFAULT }
        set { context?.pointee.skip_frame = newValue }
    }

    private static func enableVideoToolbox(_ context: UnsafeMutablePointer<AVCodecContext>) {
        var hwDeviceCtx: UnsafeMutablePointer<AVBufferRef>?
        let ret = av_hwdevice_ctx_create(&hwDeviceCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0)
        if ret == 0, let hwCtx = hwDeviceCtx {
            context.pointee.hw_device_ctx = av_buffer_ref(hwCtx)
            av_buffer_unref(&hwDeviceCtx)
            removeUpperHEVCLayers(context)
            print("[FFmpegLib] VideoToolbox HW acceleration enabled")
        } else {
            print("[FFmpegLib] VideoToolbox not available, using SW decoding")
        }
    }

    /// Given the parameter sets of an alpha layer too, VideoToolbox takes a
    /// picture in video range for one in full range, and squeezes it once more.
    private static func removeUpperHEVCLayers(_ context: UnsafeMutablePointer<AVCodecContext>) {
        guard context.pointee.codec_id == AV_CODEC_ID_HEVC, let extradata = context.pointee.extradata,
              let smaller = HEVCConfiguration.withoutUpperLayers(
                  UnsafeBufferPointer(start: extradata, count: Int(context.pointee.extradata_size))
              ) else { return }
        // The bytes after it have to be zero.
        extradata.update(repeating: 0, count: Int(context.pointee.extradata_size))
        extradata.update(from: smaller, count: smaller.count)
        context.pointee.extradata_size = Int32(smaller.count)
    }
}
