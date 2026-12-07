import Foundation

/// Represents a byte range (`start...end`, inclusive) for HTTP `Range: bytes=start-end`.
struct MediaByteRange: Equatable, Sendable {
    let offset: Int64
    let length: Int64

    var headerValue: String {
        let safeOffset = max(Int64(0), offset)
        let safeLength = max(Int64(1), length)
        let (end, overflow) = safeOffset.addingReportingOverflow(safeLength - 1)
        return "bytes=\(safeOffset)-\(overflow ? Int64.max : end)"
    }
}

struct MediaMapSegment: Equatable, Sendable {
    let url: URL
    let byteRange: MediaByteRange?
    let encryption: HLSEncryptionKey?
    let mediaSequence: Int

    var asSegmentReference: MediaSegmentReference {
        MediaSegmentReference(
            url: url,
            byteRange: byteRange,
            encryption: encryption,
            mediaSequence: mediaSequence
        )
    }
}

struct MediaSegmentReference: Equatable, Sendable {
    let url: URL
    let byteRange: MediaByteRange?
    let encryption: HLSEncryptionKey?
    let mediaSequence: Int
    let mapSegment: MediaMapSegment?

    init(
        url: URL,
        byteRange: MediaByteRange? = nil,
        encryption: HLSEncryptionKey? = nil,
        mediaSequence: Int = 0,
        mapSegment: MediaMapSegment? = nil
    ) {
        self.url = url
        self.byteRange = byteRange
        self.encryption = encryption
        self.mediaSequence = mediaSequence
        self.mapSegment = mapSegment
    }
}

struct HLSEncryptionKey: Equatable, Sendable {
    let keyURL: URL
    let iv: Data?
}

/// Resolved media track plan produced by HLS/DASH manifest parsers.
struct ResolvedStreamPlan: Equatable, Sendable {
    let isAudioOnly: Bool
    let estimatedBandwidthBps: Int?
    let declaredDuration: Double?
    let initSegment: MediaSegmentReference?
    let segments: [MediaSegmentReference]
}

enum HLSParseResult: Equatable, Sendable {
    case master(audioPlaylistURL: URL?, lowestVariantURL: URL?, lowestVariantBandwidth: Int?, isAudioOnly: Bool)
    case media(ResolvedStreamPlan)
    case liveUnsupported
    case drmProtected
    case invalid
}

enum DASHParseResult: Equatable, Sendable {
    case audioTrack(ResolvedStreamPlan)
    case liveUnsupported
    case drmProtected
    case noAudioTrack
    case invalid
}
