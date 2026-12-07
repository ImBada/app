import Foundation

// MARK: - HLS (.m3u8) Parser

enum HLSManifestParser {
    static func parse(text: String, baseURL: URL) -> HLSParseResult {
        let cleanedText: String
        if text.unicodeScalars.first == "\u{FEFF}" {
            let afterBOM = text.unicodeScalars.index(after: text.unicodeScalars.startIndex)
            cleanedText = String(text[afterBOM...])
        } else {
            cleanedText = text
        }
        let rawLines = cleanedText.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard rawLines.first(where: { !$0.isEmpty })?.hasPrefix("#EXTM3U") == true else {
            return .invalid
        }

        let isMaster = rawLines.contains {
            $0.hasPrefix("#EXT-X-STREAM-INF:") || $0.hasPrefix("#EXT-X-MEDIA:")
        }
        if isMaster {
            return parseMaster(lines: rawLines, baseURL: baseURL)
        }
        return parseMedia(lines: rawLines, baseURL: baseURL)
    }

    private static func parseMaster(lines: [String], baseURL: URL) -> HLSParseResult {
        struct AudioRendition {
            let url: URL
            let isDefault: Bool
            let isAutoSelect: Bool
            let isDescriptive: Bool
        }
        struct Variant {
            let url: URL
            let bandwidth: Int
            let hasAudioOnly: Bool
        }

        var audioRenditions: [AudioRendition] = []
        var variants: [Variant] = []
        var pendingStreamInf: [String: String]?

        for line in lines where !line.isEmpty {
            if line.hasPrefix("#EXT-X-MEDIA:") {
                let attrs = parseAttributeList(String(line.dropFirst("#EXT-X-MEDIA:".count)))
                if attrs["TYPE"]?.uppercased() == "AUDIO",
                   let uri = attrs["URI"], !uri.isEmpty,
                   let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    let characteristics = (attrs["CHARACTERISTICS"] ?? "").lowercased()
                    let name = (attrs["NAME"] ?? "").lowercased()
                    let isDescriptive = characteristics.contains("describes-video")
                        || name.contains("description")
                    audioRenditions.append(AudioRendition(
                        url: resolved,
                        isDefault: attrs["DEFAULT"]?.uppercased() == "YES",
                        isAutoSelect: attrs["AUTOSELECT"]?.uppercased() == "YES",
                        isDescriptive: isDescriptive
                    ))
                }
            } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingStreamInf = parseAttributeList(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
            } else if !line.hasPrefix("#"), let attrs = pendingStreamInf {
                pendingStreamInf = nil
                guard let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL else { continue }
                let bandwidth = Int(attrs["AVERAGE-BANDWIDTH"] ?? attrs["BANDWIDTH"] ?? "") ?? Int.max
                let codecs = (attrs["CODECS"] ?? "").lowercased()
                let hasVideoRes = attrs["RESOLUTION"] != nil
                let isAudioOnly = !hasVideoRes && !codecs.isEmpty && !codecs.contains("avc")
                    && !codecs.contains("hvc") && !codecs.contains("hev")
                    && !codecs.contains("vp0") && !codecs.contains("vp9")
                    && !codecs.contains("av01")
                variants.append(Variant(url: resolved, bandwidth: bandwidth, hasAudioOnly: isAudioOnly))
            }
        }

        let lowestVariant = variants.min(by: { $0.bandwidth < $1.bandwidth })
        let lowestVariantURL = lowestVariant?.url
        let lowestVariantBandwidth = lowestVariant.flatMap { $0.bandwidth == Int.max ? nil : $0.bandwidth }

        // Prefer dedicated non-descriptive audio rendition (only use descriptive audio if no variants exist).
        let sortedAudio = audioRenditions.sorted { lhs, rhs in
            if lhs.isDescriptive != rhs.isDescriptive { return !lhs.isDescriptive }
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            if lhs.isAutoSelect != rhs.isAutoSelect { return lhs.isAutoSelect }
            return false
        }
        if let bestAudio = sortedAudio.first, (!bestAudio.isDescriptive || variants.isEmpty) {
            return .master(
                audioPlaylistURL: bestAudio.url,
                lowestVariantURL: lowestVariantURL,
                lowestVariantBandwidth: lowestVariantBandwidth,
                isAudioOnly: true
            )
        }

        // Next prefer audio-only STREAM-INF variants if declared.
        if let audioVariant = variants.filter(\.hasAudioOnly).min(by: { $0.bandwidth < $1.bandwidth }) {
            return .master(
                audioPlaylistURL: audioVariant.url,
                lowestVariantURL: lowestVariantURL,
                lowestVariantBandwidth: lowestVariantBandwidth,
                isAudioOnly: true
            )
        }

        // Otherwise choose lowest-bandwidth muxed variant.
        guard let lowest = lowestVariant else {
            return .invalid
        }
        return .master(
            audioPlaylistURL: nil,
            lowestVariantURL: lowest.url,
            lowestVariantBandwidth: lowestVariantBandwidth,
            isAudioOnly: false
        )
    }

    private static func parseMedia(lines: [String], baseURL: URL) -> HLSParseResult {
        var hasEndList = false
        var isVOD = false
        var mediaSequence = 0
        var segmentIndex = 0
        var totalDuration: Double = 0
        var activeMapSegment: MediaMapSegment?
        var segments: [MediaSegmentReference] = []
        var currentEncryption: HLSEncryptionKey?
        var pendingByteRangeSpec: (length: Int64, explicitOffset: Int64?)?
        var lastByteRangeURL: URL?
        var lastByteRangeEnd: Int64 = 0
        var sawExtInf = false

        for line in lines where !line.isEmpty {
            if line == "#EXT-X-ENDLIST" {
                hasEndList = true
            } else if line.hasPrefix("#EXT-X-PLAYLIST-TYPE:") {
                let value = line.dropFirst("#EXT-X-PLAYLIST-TYPE:".count).uppercased()
                if value == "VOD" { isVOD = true }
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let value = String(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count))
                mediaSequence = Int(value) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = parseAttributeList(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (attrs["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    currentEncryption = nil
                } else if method == "AES-128" {
                    if let keyFormat = attrs["KEYFORMAT"],
                       keyFormat.lowercased() != "identity" {
                        return .drmProtected
                    }
                    guard let uri = attrs["URI"], !uri.isEmpty,
                          let keyURL = URL(string: uri, relativeTo: baseURL)?.absoluteURL,
                          let scheme = keyURL.scheme?.lowercased(),
                          scheme == "http" || scheme == "https" else {
                        return .drmProtected
                    }
                    let iv: Data?
                    if let rawIV = attrs["IV"] {
                        guard let parsedIV = parseHexIV(rawIV) else {
                            return .invalid
                        }
                        iv = parsedIV
                    } else {
                        iv = nil
                    }
                    currentEncryption = HLSEncryptionKey(keyURL: keyURL, iv: iv)
                } else {
                    // SAMPLE-AES / SAMPLE-AES-CTR / SAMPLE-AES-CENC = DRM
                    return .drmProtected
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                // RFC 8216 §4.3.2.5 requires an explicit IV when a Media Initialization Section is encrypted.
                if let encryption = currentEncryption, encryption.iv == nil {
                    return .invalid
                }
                let attrs = parseAttributeList(String(line.dropFirst("#EXT-X-MAP:".count)))
                guard let uri = attrs["URI"], !uri.isEmpty,
                      let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL else {
                    return .invalid
                }
                let mapRange: MediaByteRange?
                if let rawRange = attrs["BYTERANGE"] {
                    guard let parsedRange = parseByteRange(rawRange, previousEnd: 0) else {
                        return .invalid
                    }
                    mapRange = parsedRange
                } else {
                    mapRange = nil
                }
                activeMapSegment = MediaMapSegment(
                    url: resolved,
                    byteRange: mapRange,
                    encryption: currentEncryption,
                    mediaSequence: mediaSequence
                )
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let spec = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                guard let parsedSpec = parseByteRangeSpec(spec) else {
                    return .invalid
                }
                pendingByteRangeSpec = parsedSpec
            } else if line.hasPrefix("#EXTINF:") {
                let body = line.dropFirst("#EXTINF:".count)
                let numPart = body.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                if let dur = Double(numPart), dur.isFinite, dur > 0 {
                    totalDuration += dur
                }
                sawExtInf = true
            } else if !line.hasPrefix("#") && sawExtInf {
                sawExtInf = false
                let byteRangeSpec = pendingByteRangeSpec
                pendingByteRangeSpec = nil
                let (seq, seqOverflow) = mediaSequence.addingReportingOverflow(segmentIndex)
                guard !seqOverflow else { return .invalid }
                segmentIndex += 1
                guard let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL else {
                    return .invalid
                }
                let range: MediaByteRange?
                if let spec = byteRangeSpec {
                    let offset: Int64
                    if let explicitOffset = spec.explicitOffset {
                        offset = explicitOffset
                    } else {
                        // RFC 8216 §4.3.2.2: implicit byte-range requires continuity on the exact same resource URI.
                        guard lastByteRangeURL == resolved else {
                            return .invalid
                        }
                        offset = lastByteRangeEnd
                    }
                    let (end, endOverflow) = offset.addingReportingOverflow(spec.length)
                    guard offset >= 0, !endOverflow else {
                        return .invalid
                    }
                    range = MediaByteRange(offset: offset, length: spec.length)
                    lastByteRangeURL = resolved
                    lastByteRangeEnd = end
                } else {
                    range = nil
                    lastByteRangeURL = nil
                }
                segments.append(MediaSegmentReference(
                    url: resolved,
                    byteRange: range,
                    encryption: currentEncryption,
                    mediaSequence: seq,
                    mapSegment: activeMapSegment
                ))
            }
        }

        guard !segments.isEmpty else { return .invalid }
        if !hasEndList && !isVOD {
            return .liveUnsupported
        }
        let sharedInitSegment: MediaSegmentReference?
        if let firstMap = segments.first?.mapSegment,
           segments.allSatisfy({ $0.mapSegment == firstMap }) {
            sharedInitSegment = firstMap.asSegmentReference
        } else {
            sharedInitSegment = nil
        }
        return .media(ResolvedStreamPlan(
            isAudioOnly: false,
            estimatedBandwidthBps: nil,
            declaredDuration: totalDuration.isFinite && totalDuration > 0 ? totalDuration : nil,
            initSegment: sharedInitSegment,
            segments: segments
        ))
    }

    static func parseAttributeList(_ input: String) -> [String: String] {
        var result: [String: String] = [:]
        var idx = input.startIndex
        while idx < input.endIndex {
            while idx < input.endIndex && (input[idx] == "," || input[idx] == " ") {
                idx = input.index(after: idx)
            }
            guard idx < input.endIndex else { break }
            let keyStart = idx
            while idx < input.endIndex && input[idx] != "=" {
                idx = input.index(after: idx)
            }
            guard idx < input.endIndex else { break }
            let key = String(input[keyStart..<idx]).trimmingCharacters(in: .whitespaces)
            idx = input.index(after: idx) // skip '='
            guard idx < input.endIndex else { break }
            let value: String
            if input[idx] == "\"" {
                idx = input.index(after: idx)
                let valStart = idx
                while idx < input.endIndex && input[idx] != "\"" {
                    idx = input.index(after: idx)
                }
                value = String(input[valStart..<idx])
                if idx < input.endIndex { idx = input.index(after: idx) }
            } else {
                let valStart = idx
                while idx < input.endIndex && input[idx] != "," {
                    idx = input.index(after: idx)
                }
                value = String(input[valStart..<idx]).trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    private static func parseByteRangeSpec(_ spec: String) -> (length: Int64, explicitOffset: Int64?)? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first,
              let length = Int64(first),
              length > 0 else {
            return nil
        }
        if parts.count == 2 {
            guard let parsedOffset = Int64(parts[1]),
                  parsedOffset >= 0,
                  !parsedOffset.addingReportingOverflow(length).overflow else {
                return nil
            }
            return (length: length, explicitOffset: parsedOffset)
        }
        return (length: length, explicitOffset: nil)
    }

    private static func parseByteRange(_ spec: String, previousEnd: Int64) -> MediaByteRange? {
        guard let parsed = parseByteRangeSpec(spec) else { return nil }
        let offset = parsed.explicitOffset ?? previousEnd
        guard offset >= 0,
              !offset.addingReportingOverflow(parsed.length).overflow else {
            return nil
        }
        return MediaByteRange(offset: offset, length: parsed.length)
    }

    private static func parseHexIV(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.lowercased().hasPrefix("0x") { hex = String(hex.dropFirst(2)) }
        guard !hex.isEmpty, hex.count <= 32,
              hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }
        if hex.count < 32 {
            hex = String(repeating: "0", count: 32 - hex.count) + hex
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(16)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return Data(bytes)
    }
}
