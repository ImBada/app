import Foundation

/// A file opened a second time, to decode next to playback: ahead for scratch
/// and scrubbing, for the timeline preview and for a refined scrub.
/// Contexts cross queues by ownership transfer, never by concurrent decoding.
struct AuxiliaryDecodeContext: @unchecked Sendable {
    let formatCtx: UnsafeMutablePointer<AVFormatContext>
    private(set) var codecCtx: UnsafeMutablePointer<AVCodecContext>
    let streamIdx: Int32
    let timeBase: AVRational

    static func open(url: URL) -> AuxiliaryDecodeContext? {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        var cdcCtx: UnsafeMutablePointer<AVCodecContext>?
        defer {
            if cdcCtx != nil { avcodec_free_context(&cdcCtx) }
            if fmtCtx != nil { avformat_close_input(&fmtCtx) }
        }

        guard avformat_open_input(&fmtCtx, url.path, nil, nil) == 0, let openedFmtCtx = fmtCtx else { return nil }
        guard avformat_find_stream_info(openedFmtCtx, nil) >= 0 else { return nil }

        let streamIdx = av_find_best_stream(openedFmtCtx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard streamIdx >= 0 else { return nil }

        let stream = openedFmtCtx.pointee.streams[Int(streamIdx)]!
        let codecParams = stream.pointee.codecpar!
        cdcCtx = openDecoder(codecParams)
        guard let openedCodecCtx = cdcCtx else { return nil }

        let context = AuxiliaryDecodeContext(
            formatCtx: openedFmtCtx,
            codecCtx: openedCodecCtx,
            streamIdx: streamIdx,
            timeBase: stream.pointee.time_base
        )
        fmtCtx = nil
        cdcCtx = nil
        return context
    }

    private static func openDecoder(_ parameters: UnsafeMutablePointer<AVCodecParameters>) -> UnsafeMutablePointer<AVCodecContext>? {
        guard let codec = avcodec_find_decoder(parameters.pointee.codec_id) else { return nil }
        var opened = avcodec_alloc_context3(codec)
        guard let context = opened else { return nil }
        guard avcodec_parameters_to_context(context, parameters) >= 0 else {
            avcodec_free_context(&opened)
            return nil
        }
        // Enable VideoToolbox on auxiliary decode contexts too.
        context.enableVideoToolbox()
        guard avcodec_open2(context, codec, nil) == 0 else {
            avcodec_free_context(&opened)
            return nil
        }
        return context
    }

    /// A decoder that knows nothing of what was decoded before. Flushing leaves VideoToolbox its
    /// reference frames, and an H.264 keyframe in an open GOP does not clear them.
    mutating func renewDecoder() {
        guard let new = Self.openDecoder(formatCtx.pointee.streams[Int(streamIdx)]!.pointee.codecpar) else { return avcodec_flush_buffers(codecCtx) }
        new.pointee.skip_frame = codecCtx.pointee.skip_frame
        var old: UnsafeMutablePointer<AVCodecContext>? = codecCtx
        avcodec_free_context(&old)
        codecCtx = new
    }

    func close() {
        var codecCtx: UnsafeMutablePointer<AVCodecContext>? = self.codecCtx
        var formatCtx: UnsafeMutablePointer<AVFormatContext>? = self.formatCtx
        avcodec_free_context(&codecCtx)
        avformat_close_input(&formatCtx)
    }
}

extension UnsafeMutablePointer where Pointee == AVCodecContext {
    func enableVideoToolbox() {
        var hwDeviceCtx: UnsafeMutablePointer<AVBufferRef>?
        let ret = av_hwdevice_ctx_create(&hwDeviceCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0)
        if ret == 0, let hwCtx = hwDeviceCtx {
            pointee.hw_device_ctx = av_buffer_ref(hwCtx)
            av_buffer_unref(&hwDeviceCtx)
            removeUpperHEVCLayers()
            print("[FFmpegLib] VideoToolbox HW acceleration enabled")
        } else {
            print("[FFmpegLib] VideoToolbox not available, using SW decoding")
        }
    }

    /// Given the parameter sets of an alpha layer too, VideoToolbox takes a
    /// picture in video range for one in full range, and squeezes it once more.
    private func removeUpperHEVCLayers() {
        guard pointee.codec_id == AV_CODEC_ID_HEVC, let extradata = pointee.extradata,
              let smaller = HEVCConfiguration.withoutUpperLayers(
                  UnsafeBufferPointer(start: extradata, count: Int(pointee.extradata_size))
              ) else { return }
        // The bytes after it have to be zero.
        extradata.update(repeating: 0, count: Int(pointee.extradata_size))
        extradata.update(from: smaller, count: smaller.count)
        pointee.extradata_size = Int32(smaller.count)
    }
}
