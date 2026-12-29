import Foundation

/// A file opened a second time, to decode next to playback: ahead for scratch
/// and scrubbing, for the timeline preview and for a refined scrub.
/// Contexts cross queues by ownership transfer, never by concurrent decoding.
struct AuxiliaryDecodeContext: @unchecked Sendable {
    let formatCtx: UnsafeMutablePointer<AVFormatContext>
    private(set) var decoder: VideoDecoder
    let streamIdx: Int32
    let timeBase: AVRational

    static func open(url: URL) -> AuxiliaryDecodeContext? {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        defer {
            if fmtCtx != nil { avformat_close_input(&fmtCtx) }
        }

        guard avformat_open_input(&fmtCtx, url.path, nil, nil) == 0, let openedFmtCtx = fmtCtx else { return nil }
        guard avformat_find_stream_info(openedFmtCtx, nil) >= 0 else { return nil }

        let streamIdx = av_find_best_stream(openedFmtCtx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard streamIdx >= 0 else { return nil }

        let stream = openedFmtCtx.pointee.streams[Int(streamIdx)]!
        guard let decoder = try? VideoDecoder(stream.pointee.codecpar) else { return nil }

        let context = AuxiliaryDecodeContext(
            formatCtx: openedFmtCtx,
            decoder: decoder,
            streamIdx: streamIdx,
            timeBase: stream.pointee.time_base
        )
        fmtCtx = nil
        return context
    }

    /// A decoder that knows nothing of what was decoded before. Flushing leaves VideoToolbox its
    /// reference frames, and an H.264 keyframe in an open GOP does not clear them.
    mutating func renewDecoder() {
        guard let new = try? VideoDecoder(formatCtx.pointee.streams[Int(streamIdx)]!.pointee.codecpar) else { return decoder.flush() }
        new.skippedFrames = decoder.skippedFrames
        decoder.close()
        decoder = new
    }

    func close() {
        var formatCtx: UnsafeMutablePointer<AVFormatContext>? = self.formatCtx
        decoder.close()
        avformat_close_input(&formatCtx)
    }
}
