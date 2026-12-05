import CommonCrypto
import Foundation

extension WebBrowserWaveformService {
    // MARK: - Stream Plan Execution & Segment Fetch

    func executeStreamPlan(
        _ plan: ResolvedStreamPlan,
        headers: [String: String],
        manifestURL: URL,
        browserDuration: Double,
        fetcher: @escaping WebBrowserInMemoryFetcher
    ) async -> WaveformData? {
        guard !Task.isCancelled, !plan.segments.isEmpty else { return nil }

        if let declared = plan.declaredDuration {
            guard declared <= Self.maxDurationSeconds + 15.0 else { return nil }
            let tolerance = max(4.0, browserDuration * 0.12)
            guard abs(declared - browserDuration) <= tolerance else { return nil }
        }
        if let bps = plan.estimatedBandwidthBps, bps > 0 {
            let estimatedBytes = Double(bps) * browserDuration / 8.0
            guard estimatedBytes <= Double(Self.maxAudioPayloadBytes) * 1.15 else { return nil }
        }

        let budget = ByteBudget(limit: Self.maxAudioPayloadBytes)

        // HLS playlists may switch `#EXT-X-MAP` mid-stream. The parser then leaves `initSegment`
        // nil and tags every segment with its own map, so each run decodes with its own init.
        let usesPerSegmentMaps = plan.initSegment == nil && plan.segments.contains { $0.mapSegment != nil }
        var uniqueMaps: [MediaMapSegment] = []
        if usesPerSegmentMaps {
            for segment in plan.segments {
                if let map = segment.mapSegment, !uniqueMaps.contains(map) {
                    uniqueMaps.append(map)
                }
            }
        }

        // Pre-fetch unique AES-128 keys for init sections and media segments first.
        var keyCache: [URL: Data] = [:]
        var refsNeedingKeys: [MediaSegmentReference] = []
        if let initRef = plan.initSegment {
            refsNeedingKeys.append(initRef)
        }
        refsNeedingKeys.append(contentsOf: uniqueMaps.map(\.asSegmentReference))
        refsNeedingKeys.append(contentsOf: plan.segments)

        for ref in refsNeedingKeys {
            if let enc = ref.encryption, keyCache[enc.keyURL] == nil {
                guard !Task.isCancelled else { return nil }
                let keyHeaders = Self.filteredReplayHeaders(
                    headers,
                    manifestURL: manifestURL,
                    targetURL: enc.keyURL
                )
                guard let keyResp = await fetcher(enc.keyURL, keyHeaders, 1024),
                      keyResp.statusCode == 200,
                      keyResp.data.count == kCCKeySizeAES128 else {
                    return nil
                }
                keyCache[enc.keyURL] = keyResp.data
            }
        }
        let keySnapshot = keyCache

        // Fetch initialization sections (e.g. fMP4 init.mp4), decrypting if encrypted.
        var initData: Data?
        if let initRef = plan.initSegment {
            guard let data = await fetchDecryptedSegment(
                initRef,
                keys: keySnapshot,
                baseHeaders: headers,
                manifestURL: manifestURL,
                budget: budget,
                fetcher: fetcher
            ) else {
                return nil
            }
            initData = data
        }
        var mapDatas: [Data] = []
        mapDatas.reserveCapacity(uniqueMaps.count)
        for map in uniqueMaps {
            guard let data = await fetchDecryptedSegment(
                map.asSegmentReference,
                keys: keySnapshot,
                baseHeaders: headers,
                manifestURL: manifestURL,
                budget: budget,
                fetcher: fetcher
            ) else {
                return nil
            }
            mapDatas.append(data)
        }

        // Fetch media segments with bounded concurrency and shared RAM budget.
        let segmentCount = plan.segments.count
        var segmentDatas = Array<Data?>(repeating: nil, count: segmentCount)

        let fetchSucceeded = await withTaskGroup(of: (Int, Data?).self, returning: Bool.self) { group in
            func enqueue(_ idx: Int, into group: inout TaskGroup<(Int, Data?)>) {
                let ref = plan.segments[idx]
                group.addTask {
                    let data = await self.fetchDecryptedSegment(
                        ref,
                        keys: keySnapshot,
                        baseHeaders: headers,
                        manifestURL: manifestURL,
                        budget: budget,
                        fetcher: fetcher
                    )
                    return (idx, data)
                }
            }

            var nextIndex = 0
            let initialBatch = min(Self.maxConcurrentSegmentFetches, segmentCount)
            for _ in 0..<initialBatch {
                enqueue(nextIndex, into: &group)
                nextIndex += 1
            }

            while let (idx, data) = await group.next() {
                guard let data, !Task.isCancelled else {
                    group.cancelAll()
                    return false
                }
                segmentDatas[idx] = data

                if nextIndex < segmentCount {
                    enqueue(nextIndex, into: &group)
                    nextIndex += 1
                }
            }
            return true
        }

        guard fetchSucceeded, !Task.isCancelled else { return nil }
        let orderedSegments = segmentDatas.compactMap { $0 }
        guard orderedSegments.count == segmentCount else { return nil }

        let decodedAudio: InMemoryAudioDecoder.DecodedAudio?
        if usesPerSegmentMaps {
            // Consecutive runs of segments sharing one map decode together with that map.
            var groups: [(initSegment: Data?, segments: [Data])] = []
            var currentMapIndex: Int?
            for (idx, segment) in plan.segments.enumerated() {
                let mapIndex = segment.mapSegment.flatMap { uniqueMaps.firstIndex(of: $0) }
                if groups.isEmpty || mapIndex != currentMapIndex {
                    groups.append((initSegment: mapIndex.map { mapDatas[$0] }, segments: []))
                    currentMapIndex = mapIndex
                }
                groups[groups.count - 1].segments.append(orderedSegments[idx])
            }
            decodedAudio = try? InMemoryAudioDecoder.decodeSegmentGroups(groups)
        } else {
            decodedAudio = try? InMemoryAudioDecoder.decodeSegments(
                initSegment: initData,
                segments: orderedSegments
            )
        }
        guard let decoded = decodedAudio else {
            return nil
        }

        guard Self.isDurationCompatible(decoded: decoded.duration, browser: browserDuration) else {
            return nil
        }
        return WaveformExtractor().generateWaveform(
            from: decoded.samples,
            duration: decoded.duration,
            targetSampleCount: targetSampleCount
        )
    }

    /// Fetches one segment (or init section) and applies AES-128-CBC when it is encrypted.
    private func fetchDecryptedSegment(
        _ ref: MediaSegmentReference,
        keys: [URL: Data],
        baseHeaders: [String: String],
        manifestURL: URL,
        budget: ByteBudget,
        fetcher: WebBrowserInMemoryFetcher
    ) async -> Data? {
        guard let raw = await fetchSegment(
            ref,
            baseHeaders: baseHeaders,
            manifestURL: manifestURL,
            budget: budget,
            fetcher: fetcher
        ) else {
            return nil
        }
        guard let enc = ref.encryption else { return raw }
        guard let key = keys[enc.keyURL] else { return nil }
        return Self.decryptAES128CBC(
            data: raw,
            key: key,
            iv: enc.iv ?? Self.mediaSequenceIV(ref.mediaSequence)
        )
    }

    private func fetchSegment(
        _ ref: MediaSegmentReference,
        baseHeaders: [String: String],
        manifestURL: URL,
        budget: ByteBudget,
        fetcher: WebBrowserInMemoryFetcher
    ) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let remaining = budget.remainingBytes()
        guard remaining > 0 else { return nil }

        var reqHeaders = Self.filteredReplayHeaders(
            baseHeaders,
            manifestURL: manifestURL,
            targetURL: ref.url
        )
        if let byteRange = ref.byteRange {
            if byteRange.offset < 0 || byteRange.length <= 0 || byteRange.length > Int64(remaining) {
                return nil
            }
            reqHeaders["Range"] = byteRange.headerValue
        }

        guard let response = await fetcher(ref.url, reqHeaders, remaining),
              !response.data.isEmpty else {
            return nil
        }

        let payload: Data
        if let byteRange = ref.byteRange {
            switch response.statusCode {
            case 206:
                guard Self.isExactPartialResponse(response, for: byteRange) else { return nil }
                payload = response.data
            case 200:
                // Server ignored `Range`: slice the requested window out of the full body.
                let (end64, overflow) = byteRange.offset.addingReportingOverflow(byteRange.length)
                guard !overflow,
                      byteRange.offset >= 0,
                      end64 <= Int64(response.data.count),
                      let start = Int(exactly: byteRange.offset),
                      let end = Int(exactly: end64) else {
                    return nil
                }
                let startIndex = response.data.index(response.data.startIndex, offsetBy: start)
                let endIndex = response.data.index(response.data.startIndex, offsetBy: end)
                payload = Data(response.data[startIndex..<endIndex])
            default:
                return nil
            }
        } else {
            guard Self.isCompleteResourceResponse(response) else { return nil }
            payload = response.data
        }

        guard !payload.isEmpty, budget.consume(payload.count) else {
            return nil
        }
        return payload
    }

    /// A `206` must carry exactly the requested window: the body length has to match the requested
    /// length, and a `Content-Range` header (when sent) must start at the requested offset.
    static func isExactPartialResponse(
        _ response: WebBrowserInMemoryFetchResponse,
        for byteRange: MediaByteRange
    ) -> Bool {
        guard response.statusCode == 206,
              Int64(response.data.count) == byteRange.length else {
            return false
        }
        guard let rawContentRange = response.contentRange else { return true }
        guard let contentRange = HTTPContentRange(headerValue: rawContentRange) else { return false }
        return contentRange.start == byteRange.offset && contentRange.length == byteRange.length
    }

    /// Whether an un-ranged request got the whole resource: a `200`, or a `206` whose
    /// `Content-Range` spans the full declared size.
    static func isCompleteResourceResponse(_ response: WebBrowserInMemoryFetchResponse) -> Bool {
        switch response.statusCode {
        case 200:
            return true
        case 206:
            guard let contentRange = HTTPContentRange(headerValue: response.contentRange),
                  let total = contentRange.total else {
                return false
            }
            return contentRange.start == 0
                && contentRange.end + 1 == total
                && Int64(response.data.count) == total
        default:
            return false
        }
    }

    // MARK: - AES-128-CBC (Standard HLS VOD Encryption, Non-DRM)

    static func mediaSequenceIV(_ sequence: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        var seq = UInt64(max(0, sequence)).bigEndian
        withUnsafeBytes(of: &seq) { src in
            for i in 0..<8 {
                bytes[8 + i] = src[i]
            }
        }
        return Data(bytes)
    }

    static func decryptAES128CBC(data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128, !data.isEmpty else {
            return nil
        }
        var outBytes = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLength: size_t = 0
        let status = data.withUnsafeBytes { dataPtr in
            key.withUnsafeBytes { keyPtr in
                iv.withUnsafeBytes { ivPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress,
                        key.count,
                        ivPtr.baseAddress,
                        dataPtr.baseAddress,
                        data.count,
                        &outBytes,
                        outBytes.count,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(outBytes.prefix(outLength))
    }

    private final class ByteBudget: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var used: Int = 0

        init(limit: Int) {
            self.limit = limit
        }

        func remainingBytes() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return max(0, limit - used)
        }

        func consume(_ count: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard used + count <= limit else { return false }
            used += count
            return true
        }
    }
}
