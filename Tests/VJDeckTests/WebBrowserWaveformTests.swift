import CommonCrypto
import XCTest

final class WebBrowserWaveformTests: XCTestCase {

    // MARK: - Synthetic In-Memory WAV Fixture Helper

    /// Builds a valid RIFF WAVE PCM16 buffer purely in RAM (zero disk writes).
    private static func makeWAVData(
        durationSeconds: Double,
        sampleRate: Int = 44_100,
        channels: Int = 1,
        frequencyHz: Double = 440.0
    ) -> Data {
        let frameCount = Int(durationSeconds * Double(sampleRate))
        let bytesPerSample = 2
        let blockAlign = channels * bytesPerSample
        let dataByteCount = frameCount * blockAlign
        let riffChunkSize = 36 + dataByteCount

        var data = Data(capacity: 44 + dataByteCount)
        func appendASCII(_ str: String) { data.append(contentsOf: str.utf8) }
        func appendUInt32LE(_ val: UInt32) {
            var le = val.littleEndian
            data.append(Data(bytes: &le, count: 4))
        }
        func appendUInt16LE(_ val: UInt16) {
            var le = val.littleEndian
            data.append(Data(bytes: &le, count: 2))
        }

        appendASCII("RIFF")
        appendUInt32LE(UInt32(riffChunkSize))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32LE(16)
        appendUInt16LE(1) // PCM
        appendUInt16LE(UInt16(channels))
        appendUInt32LE(UInt32(sampleRate))
        appendUInt32LE(UInt32(sampleRate * blockAlign))
        appendUInt16LE(UInt16(blockAlign))
        appendUInt16LE(16)
        appendASCII("data")
        appendUInt32LE(UInt32(dataByteCount))

        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            // Mix low (120Hz), mid (1000Hz), high (6000Hz) for 3-band FFT testing.
            let sample = 0.4 * sin(2.0 * .pi * frequencyHz * t)
                + 0.25 * sin(2.0 * .pi * 120.0 * t)
                + 0.15 * sin(2.0 * .pi * 6000.0 * t)
            let pcm = Int16(max(-32767.0, min(32767.0, sample * 32767.0)))
            var le = pcm.littleEndian
            for _ in 0..<channels {
                data.append(Data(bytes: &le, count: 2))
            }
        }
        return data
    }

    private static func encryptAES128CBC(data: Data, key: Data, iv: Data) -> Data {
        var outBytes = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var outLength: size_t = 0
        let status = data.withUnsafeBytes { dataPtr in
            key.withUnsafeBytes { keyPtr in
                iv.withUnsafeBytes { ivPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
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
        precondition(status == kCCSuccess)
        return Data(outBytes.prefix(outLength))
    }

    // MARK: - InMemoryAudioDecoder Tests

    func testInMemoryDecoderDecodesStereoResampledToMono44100() throws {
        let wav = Self.makeWAVData(durationSeconds: 1.5, sampleRate: 22_050, channels: 2)
        let decoded = try InMemoryAudioDecoder.decodeMonoPCM(from: wav)
        XCTAssertEqual(decoded.duration, 1.5, accuracy: 0.05)
        XCTAssertGreaterThan(decoded.samples.count, 60_000)
        XCTAssertTrue(decoded.samples.contains(where: { abs($0) > 0.1 }))
    }

    func testInMemoryDecoderRejectsEmptyAndCorruptInput() {
        XCTAssertThrowsError(try InMemoryAudioDecoder.decodeMonoPCM(from: Data()))
        XCTAssertThrowsError(try InMemoryAudioDecoder.decodeMonoPCM(from: Data("not audio".utf8)))
    }

    func testInMemoryDecoderEnforcesMaxDurationLimit() {
        let wav = Self.makeWAVData(durationSeconds: 2.0, sampleRate: 44_100, channels: 1)
        XCTAssertThrowsError(
            try InMemoryAudioDecoder.decodeMonoPCM(from: wav, maxDurationSeconds: 0.5)
        ) { error in
            XCTAssertEqual(error as? InMemoryAudioDecoder.DecodeError, .durationExceeded)
        }
    }

    func testInMemoryDecoderDecodesStandaloneSegmentsFallback() throws {
        let part1 = Self.makeWAVData(durationSeconds: 0.8)
        let part2 = Self.makeWAVData(durationSeconds: 0.7)
        let decoded = try InMemoryAudioDecoder.decodeSegments(segments: [part1, part2])
        XCTAssertEqual(decoded.duration, 1.5, accuracy: 0.05)
        XCTAssertGreaterThan(decoded.samples.count, 60_000)
    }

    // MARK: - HLSManifestParser Tests

    func testHLSMasterPrefersDefaultNonDescriptiveAudioRendition() {
        let base = URL(string: "https://cdn.example.com/vod/master.m3u8")!
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Audio Description",CHARACTERISTICS="public.accessibility.describes-video",URI="audio_desc.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",DEFAULT=YES,URI="audio_en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,AUDIO="aud"
        video_720.m3u8
        """
        let parsed = HLSManifestParser.parse(text: text, baseURL: base)
        XCTAssertEqual(
            parsed,
            .master(
                audioPlaylistURL: URL(string: "https://cdn.example.com/vod/audio_en.m3u8")!,
                lowestVariantURL: URL(string: "https://cdn.example.com/vod/video_720.m3u8")!,
                lowestVariantBandwidth: 2_500_000,
                isAudioOnly: true
            )
        )
    }

    func testHLSBOMShortIVEncryptedInitAndDescriptiveFallback() {
        let base = URL(string: "https://cdn.example.com/vod/master.m3u8")!
        // Master with only descriptive audio falls back to lowest muxed variant instead of audio description.
        let descriptiveOnlyMaster = "\u{FEFF}#EXTM3U\n" + """
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Audio Description",CHARACTERISTICS="public.accessibility.describes-video",URI="desc.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=320000,RESOLUTION=426x240,AUDIO="aud"
        240p.m3u8
        """
        XCTAssertEqual(
            HLSManifestParser.parse(text: descriptiveOnlyMaster, baseURL: base),
            .master(
                audioPlaylistURL: nil,
                lowestVariantURL: URL(string: "https://cdn.example.com/vod/240p.m3u8")!,
                lowestVariantBandwidth: 320_000,
                isAudioOnly: false
            )
        )

        // Media playlist with UTF-8 BOM, short hex IV=0x1, and encrypted #EXT-X-MAP init section.
        let media = "\u{FEFF}#EXTM3U\n" + """
        #EXT-X-MEDIA-SEQUENCE:5
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x1
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:2.0,
        seg.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let plan) = HLSManifestParser.parse(text: media, baseURL: base) else {
            return XCTFail("Expected valid media plan with BOM and short hex IV")
        }
        var expectedIV = Data(repeating: 0, count: 16)
        expectedIV[15] = 1
        XCTAssertEqual(plan.initSegment?.encryption?.iv, expectedIV)
        XCTAssertEqual(plan.segments.first?.encryption?.iv, expectedIV)

        // Non-identity KEYFORMAT on AES-128 is flagged as DRM.
        let nonIdentityKey = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,KEYFORMAT="com.apple.streamingkeydelivery",URI="https://cdn.example.com/k"
        #EXTINF:2.0,
        seg.ts
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(HLSManifestParser.parse(text: nonIdentityKey, baseURL: base), .drmProtected)
    }

    func testHLSMasterFallsBackToLowestBandwidthVariantWhenNoSeparateAudio() {
        let base = URL(string: "https://cdn.example.com/vod/master.m3u8")!
        let text = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720
        720p.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=250000,RESOLUTION=426x240
        240p.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=854x480
        480p.m3u8
        """
        let parsed = HLSManifestParser.parse(text: text, baseURL: base)
        XCTAssertEqual(
            parsed,
            .master(
                audioPlaylistURL: nil,
                lowestVariantURL: URL(string: "https://cdn.example.com/vod/240p.m3u8")!,
                lowestVariantBandwidth: 250_000,
                isAudioOnly: false
            )
        )
    }

    func testHLSMediaParsesMapByteRangeAES128AndRejectsLiveOrDRM() {
        let base = URL(string: "https://cdn.example.com/vod/audio.m3u8")!
        let vod = """
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:10
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x0000000000000000000000000000000A
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="512@0"
        #EXTINF:4.5,
        #EXT-X-BYTERANGE:1000@512
        seg.m4s
        #EXTINF:3.5,
        #EXT-X-BYTERANGE:1200
        seg.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let plan) = HLSManifestParser.parse(text: vod, baseURL: base) else {
            return XCTFail("Expected VOD media plan")
        }
        XCTAssertEqual(plan.declaredDuration ?? 0, 8.0, accuracy: 0.01)
        XCTAssertEqual(plan.initSegment?.url.absoluteString, "https://cdn.example.com/vod/init.mp4")
        XCTAssertEqual(plan.initSegment?.byteRange, MediaByteRange(offset: 0, length: 512))
        XCTAssertEqual(plan.segments.count, 2)
        XCTAssertEqual(plan.segments[0].byteRange, MediaByteRange(offset: 512, length: 1000))
        XCTAssertEqual(plan.segments[1].byteRange, MediaByteRange(offset: 1512, length: 1200))
        XCTAssertEqual(plan.segments[0].mediaSequence, 10)
        XCTAssertEqual(plan.segments[1].mediaSequence, 11)
        XCTAssertEqual(plan.segments[0].encryption?.keyURL.absoluteString, "https://cdn.example.com/vod/key.bin")

        // Live playlist (no EXT-X-ENDLIST, not VOD)
        let live = """
        #EXTM3U
        #EXTINF:4.0,
        seg1.ts
        """
        XCTAssertEqual(HLSManifestParser.parse(text: live, baseURL: base), .liveUnsupported)

        // DRM playlist (SAMPLE-AES)
        let drm = """
        #EXTM3U
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://fairplay"
        #EXTINF:4.0,
        seg1.ts
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(HLSManifestParser.parse(text: drm, baseURL: base), .drmProtected)
    }

    // MARK: - DASHManifestParser Tests

    func testDASHISO8601DurationParsing() {
        XCTAssertEqual(DASHManifestParser.parseISO8601Duration("PT3M45.5S") ?? 0, 225.5, accuracy: 0.001)
        XCTAssertEqual(DASHManifestParser.parseISO8601Duration("PT1H2M3S") ?? 0, 3723.0, accuracy: 0.001)
        XCTAssertNil(DASHManifestParser.parseISO8601Duration("invalid"))
    }

    func testDASHSelectsLowestBandwidthAudioSegmentTemplate() {
        let base = URL(string: "https://cdn.example.com/dash/manifest.mpd")!
        let mpd = """
        <?xml version="1.0"?>
        <MPD type="static" mediaPresentationDuration="PT12S">
          <Period>
            <AdaptationSet mimeType="video/mp4">
              <Representation id="v1" bandwidth="4000000">
                <BaseURL>video.mp4</BaseURL>
              </Representation>
            </AdaptationSet>
            <AdaptationSet mimeType="audio/mp4">
              <SegmentTemplate timescale="1000" duration="4000" startNumber="1" initialization="$RepresentationID$/init.m4s" media="$RepresentationID$/seg-$Number%03d$.m4s" />
              <Representation id="a128" bandwidth="128000" />
              <Representation id="a48" bandwidth="48000" />
            </AdaptationSet>
          </Period>
        </MPD>
        """
        guard case .audioTrack(let plan) = DASHManifestParser.parse(data: Data(mpd.utf8), baseURL: base) else {
            return XCTFail("Expected DASH audio plan")
        }
        XCTAssertTrue(plan.isAudioOnly)
        XCTAssertEqual(plan.estimatedBandwidthBps, 48_000)
        XCTAssertEqual(plan.declaredDuration ?? 0, 12.0, accuracy: 0.01)
        XCTAssertEqual(plan.initSegment?.url.absoluteString, "https://cdn.example.com/dash/a48/init.m4s")
        XCTAssertEqual(plan.segments.map(\.url.absoluteString), [
            "https://cdn.example.com/dash/a48/seg-001.m4s",
            "https://cdn.example.com/dash/a48/seg-002.m4s",
            "https://cdn.example.com/dash/a48/seg-003.m4s"
        ])
    }

    func testDASHDetectsDRMAndDynamicLive() {
        let base = URL(string: "https://cdn.example.com/dash/manifest.mpd")!
        let drmMPD = """
        <MPD type="static" mediaPresentationDuration="PT60S">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/>
              <Representation id="a1" bandwidth="64000"><BaseURL>audio.m4a</BaseURL></Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        XCTAssertEqual(DASHManifestParser.parse(data: Data(drmMPD.utf8), baseURL: base), .drmProtected)

        let liveMPD = """
        <MPD type="dynamic">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <Representation id="a1" bandwidth="64000"><BaseURL>live.m4a</BaseURL></Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        XCTAssertEqual(DASHManifestParser.parse(data: Data(liveMPD.utf8), baseURL: base), .liveUnsupported)
    }

    func testDASHSegmentTimelineOpenEndedRepeatMinusOneAndTemplateOverrides() {
        let base = URL(string: "https://cdn.example.com/dash/manifest.mpd")!
        let mpd = """
        <MPD type="static" mediaPresentationDuration="PT12S">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <SegmentTemplate timescale="48000" startNumber="5" />
              <Representation id="a1" bandwidth="64000">
                <SegmentTemplate timescale="1" startNumber="1" media="$$seg$$-$Number%03d$.m4s">
                  <SegmentTimeline>
                    <S t="0" d="4" r="-1" />
                  </SegmentTimeline>
                </SegmentTemplate>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        guard case .audioTrack(let plan) = DASHManifestParser.parse(data: Data(mpd.utf8), baseURL: base) else {
            return XCTFail("Expected DASH audio plan for r=-1 SegmentTimeline")
        }
        XCTAssertEqual(plan.segments.map(\.url.absoluteString), [
            "https://cdn.example.com/dash/$seg$-001.m4s",
            "https://cdn.example.com/dash/$seg$-002.m4s",
            "https://cdn.example.com/dash/$seg$-003.m4s"
        ])
    }

    // MARK: - WebBrowserWaveformService Strategy Tests

    func testEligibilityRejectsOverTenMinutesLiveAndAds() {
        XCTAssertTrue(WebBrowserWaveformService.isEligible(duration: 600, isLive: false, isAdPlaying: false, isVideo: true))
        XCTAssertFalse(WebBrowserWaveformService.isEligible(duration: 600.1, isLive: false, isAdPlaying: false, isVideo: true))
        XCTAssertFalse(WebBrowserWaveformService.isEligible(duration: 120, isLive: true, isAdPlaying: false, isVideo: true))
        XCTAssertFalse(WebBrowserWaveformService.isEligible(duration: 15, isLive: false, isAdPlaying: true, isVideo: true))
        XCTAssertFalse(WebBrowserWaveformService.isEligible(duration: 120, isLive: false, isAdPlaying: false, isVideo: false))
    }

    func testServicePrefersObservedDASHOverYTDLPAndCachesInMemoryOnly() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let mpdURL = URL(string: "https://stream.example.com/video/manifest.mpd")!
        let audioURL = URL(string: "https://stream.example.com/video/audio48.wav")!
        let mpdXML = """
        <MPD type="static" mediaPresentationDuration="PT2S">
          <Period>
            <AdaptationSet mimeType="audio/wav">
              <Representation id="a48" bandwidth="48000">
                <BaseURL>audio48.wav</BaseURL>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """

        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var fetchCount = 0
            var ytDLPCount = 0
        }
        let counter = Counter()

        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                counter.lock.withLock { counter.ytDLPCount += 1 }
                return wav
            },
            targetSampleCount: 200
        )

        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            counter.lock.withLock { counter.fetchCount += 1 }
            guard url == audioURL else { return nil }
            return WebBrowserInMemoryFetchResponse(
                data: wav,
                statusCode: 200,
                mimeType: "audio/wav",
                expectedTotalBytes: Int64(wav.count)
            )
        }

        let manifest = WebBrowserObservedManifest(
            url: mpdURL,
            mimeType: "application/dash+xml",
            body: Data(mpdXML.utf8),
            headers: ["Referer": "https://stream.example.com/watch"],
            observedAt: Date()
        )
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://stream.example.com/watch")!,
            mediaSrc: "blob:https://stream.example.com/abc",
            browserDuration: 2.0,
            observedManifests: [manifest],
            fetcher: fetcher
        )

        let first = await service.analyze(request)
        XCTAssertEqual(first?.source, .browserManifestDASH)
        XCTAssertEqual(first?.waveform.samples.count, 200)
        XCTAssertEqual(counter.lock.withLock { counter.ytDLPCount }, 0)
        XCTAssertEqual(counter.lock.withLock { counter.fetchCount }, 1)

        // Second call hits in-memory session cache without fetching again.
        let second = await service.analyze(request)
        XCTAssertEqual(second?.source, .cache)
        XCTAssertEqual(second?.waveform, first?.waveform)
        XCTAssertEqual(counter.lock.withLock { counter.fetchCount }, 1)
    }

    func testServiceDecryptsAES128HLSInMemoryWithoutYTDLP() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let key = Data(repeating: 0x5A, count: 16)
        let iv = WebBrowserWaveformService.mediaSequenceIV(7)
        let encrypted = Self.encryptAES128CBC(data: wav, key: key, iv: iv)

        let m3u8URL = URL(string: "https://hls.example.com/audio.m3u8")!
        let keyURL = URL(string: "https://hls.example.com/key.bin")!
        let segURL = URL(string: "https://hls.example.com/seg7.wav")!
        let m3u8 = """
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:7
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        #EXTINF:1.5,
        seg7.wav
        #EXT-X-ENDLIST
        """

        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp should not run when HLS succeeds")
                return nil
            },
            targetSampleCount: 150
        )

        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            if url == keyURL {
                return WebBrowserInMemoryFetchResponse(data: key, statusCode: 200, mimeType: nil, expectedTotalBytes: 16)
            }
            if url == segURL {
                return WebBrowserInMemoryFetchResponse(
                    data: encrypted,
                    statusCode: 200,
                    mimeType: "audio/wav",
                    expectedTotalBytes: Int64(encrypted.count)
                )
            }
            return nil
        }

        let manifest = WebBrowserObservedManifest(
            url: m3u8URL,
            mimeType: "application/vnd.apple.mpegurl",
            body: Data(m3u8.utf8),
            headers: [:],
            observedAt: Date()
        )
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://hls.example.com/player")!,
            mediaSrc: "blob:https://hls.example.com/xyz",
            browserDuration: 1.5,
            observedManifests: [manifest],
            fetcher: fetcher
        )

        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserManifestHLS)
        XCTAssertEqual(result?.waveform.samples.count, 150)
    }

    func testServiceUsesDirectHTTPMediaBeforeYTDLP() async {
        let wav = Self.makeWAVData(durationSeconds: 1.8)
        let directURL = URL(string: "https://files.example.com/clip.wav")!

        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp should not run when direct media succeeds")
                return nil
            },
            targetSampleCount: 180
        )

        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            guard url == directURL else { return nil }
            return WebBrowserInMemoryFetchResponse(
                data: wav,
                statusCode: 200,
                mimeType: "audio/wav",
                expectedTotalBytes: Int64(wav.count)
            )
        }

        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://files.example.com/page")!,
            mediaSrc: directURL.absoluteString,
            browserDuration: 1.8,
            observedManifests: [],
            fetcher: fetcher
        )

        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserDirectMedia)
        XCTAssertEqual(result?.waveform.samples.count, 180)
    }

    func testServiceFallsBackToYTDLPForBlobProprietaryStreamAndChecksDuration() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in wav },
            targetSampleCount: 200
        )

        let matching = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!,
            mediaSrc: "blob:https://www.youtube.com/1234",
            browserDuration: 2.0,
            observedManifests: [],
            fetcher: nil
        )
        let ok = await service.analyze(matching)
        XCTAssertEqual(ok?.source, .ytDLPFallback)
        XCTAssertEqual(ok?.waveform.samples.count, 200)

        // Duration mismatch (e.g., wrong track returned for SPA/feed page) is discarded.
        let mismatched = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://www.youtube.com/watch?v=othervideo1")!,
            mediaSrc: "blob:https://www.youtube.com/5678",
            browserDuration: 45.0,
            observedManifests: [],
            fetcher: nil
        )
        let rejected = await service.analyze(mismatched)
        XCTAssertNil(rejected)
    }

    func testDRMManifestSkipsYTDLPFallback() async {
        let mpdURL = URL(string: "https://drm.example.com/manifest.mpd")!
        let drmMPD = """
        <MPD type="static" mediaPresentationDuration="PT30S">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/>
              <Representation id="a1" bandwidth="64000"><BaseURL>audio.m4a</BaseURL></Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp fallback should be skipped for confirmed DRM")
                return nil
            }
        )
        let manifest = WebBrowserObservedManifest(
            url: mpdURL,
            mimeType: "application/dash+xml",
            body: Data(drmMPD.utf8),
            headers: [:],
            observedAt: Date()
        )
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://drm.example.com/watch")!,
            mediaSrc: "blob:https://drm.example.com/1",
            browserDuration: 30.0,
            observedManifests: [manifest],
            fetcher: { _, _, _ in nil }
        )
        let result = await service.analyze(request)
        XCTAssertNil(result)
    }

    func testYTDLPCommandEnforcesZeroDiskAndAudioOnlyBounds() {
        let tools = WebVideoToolPaths(
            ytDLP: URL(fileURLWithPath: "/app/Contents/Helpers/yt-dlp"),
            deno: URL(fileURLWithPath: "/app/Contents/Helpers/deno"),
            ffmpeg: URL(fileURLWithPath: "/app/Contents/Resources/ffmpeg")
        )
        let args = WebBrowserWaveformService.makeYTDLPArguments(
            pageURL: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!,
            tools: tools,
            maxBytes: 25 * 1024 * 1024
        )
        XCTAssertTrue(args.contains("--no-cache-dir"))
        XCTAssertTrue(args.contains("--no-part"))
        XCTAssertTrue(args.contains("--socket-timeout"))
        XCTAssertTrue(args.contains("-"))
        XCTAssertTrue(args.contains("25M"))
        XCTAssertTrue(args.contains(where: { $0.contains("duration<=?600") }))
        XCTAssertTrue(args.contains(where: { $0.contains("vcodec=none") }))
    }

    func testServiceStripsCrossOriginAuthHeadersAndSlicesByteRange200OK() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let prefixPad = Data(repeating: 0x00, count: 64)
        let suffixPad = Data(repeating: 0x00, count: 32)
        let fullBody = prefixPad + wav + suffixPad

        let m3u8URL = URL(string: "https://app.example.com/vod/audio.m3u8")!
        let cdnSegURL = URL(string: "https://cdn-other.example.net/media/blob.wav")!
        let m3u8 = """
        #EXTM3U
        #EXTINF:1.5,
        #EXT-X-BYTERANGE:\(wav.count)@\(prefixPad.count)
        \(cdnSegURL.absoluteString)
        #EXT-X-ENDLIST
        """

        final class HeaderRecorder: @unchecked Sendable {
            let lock = NSLock()
            var captured: [String: String] = [:]
        }
        let recorder = HeaderRecorder()

        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp should not run")
                return nil
            },
            targetSampleCount: 150
        )

        let fetcher: WebBrowserInMemoryFetcher = { url, headers, _ in
            guard url == cdnSegURL else { return nil }
            recorder.lock.withLock { recorder.captured = headers }
            // Simulate a server ignoring Range and returning 200 OK with full file.
            return WebBrowserInMemoryFetchResponse(
                data: fullBody,
                statusCode: 200,
                mimeType: "audio/wav",
                expectedTotalBytes: Int64(fullBody.count)
            )
        }

        let manifest = WebBrowserObservedManifest(
            url: m3u8URL,
            mimeType: "application/vnd.apple.mpegurl",
            body: Data(m3u8.utf8),
            headers: [
                "Authorization": "Bearer secret-token",
                "Origin": "https://app.example.com",
                "Referer": "https://app.example.com/watch"
            ],
            observedAt: Date()
        )
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://app.example.com/watch")!,
            mediaSrc: "blob:https://app.example.com/1",
            browserDuration: 1.5,
            observedManifests: [manifest],
            fetcher: fetcher
        )

        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserManifestHLS)
        XCTAssertEqual(result?.waveform.samples.count, 150)

        let sentHeaders = recorder.lock.withLock { recorder.captured }
        XCTAssertNil(sentHeaders["Authorization"])
        XCTAssertNil(sentHeaders["Origin"])
        XCTAssertEqual(sentHeaders["Referer"], "https://app.example.com/watch")
    }

    func testServicePrefersHLSMasterOverMediaPlaylistAndReusesObservedSubPlaylist() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let masterURL = URL(string: "https://hls.example.com/master.m3u8")!
        let audioListURL = URL(string: "https://hls.example.com/audio.m3u8")!
        let videoListURL = URL(string: "https://hls.example.com/video_1080p.m3u8")!
        let audioSegURL = URL(string: "https://hls.example.com/audio.wav")!

        let masterText = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Main",DEFAULT=YES,URI="audio.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,AUDIO="a"
        video_1080p.m3u8
        """
        let audioText = """
        #EXTM3U
        #EXTINF:1.5,
        audio.wav
        #EXT-X-ENDLIST
        """
        let videoText = """
        #EXTM3U
        #EXTINF:1.5,
        video_only.bin
        #EXT-X-ENDLIST
        """

        final class FetchLog: @unchecked Sendable {
            let lock = NSLock()
            var urls: [URL] = []
        }
        let log = FetchLog()

        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 150)
        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            log.lock.withLock { log.urls.append(url) }
            if url == audioSegURL {
                return WebBrowserInMemoryFetchResponse(data: wav, statusCode: 200, mimeType: "audio/wav", expectedTotalBytes: Int64(wav.count))
            }
            return nil
        }

        let now = Date()
        let manifests = [
            WebBrowserObservedManifest(url: masterURL, mimeType: "application/vnd.apple.mpegurl", body: Data(masterText.utf8), headers: [:], observedAt: now.addingTimeInterval(-2)),
            WebBrowserObservedManifest(url: audioListURL, mimeType: "application/vnd.apple.mpegurl", body: Data(audioText.utf8), headers: [:], observedAt: now.addingTimeInterval(-1)),
            // Newer video media playlist must NOT be tried ahead of master.
            WebBrowserObservedManifest(url: videoListURL, mimeType: "application/vnd.apple.mpegurl", body: Data(videoText.utf8), headers: [:], observedAt: now)
        ]

        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://hls.example.com/watch")!,
            mediaSrc: "blob:https://hls.example.com/1",
            browserDuration: 1.5,
            observedManifests: manifests,
            fetcher: fetcher
        )
        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserManifestHLS)
        // Reused observed audio.m3u8 without fetching video_only.bin or re-fetching audio.m3u8.
        XCTAssertEqual(log.lock.withLock { log.urls }, [audioSegURL])
    }

    func testDirectMediaAllowsUpTo128MiBCap() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let directURL = URL(string: "https://v.animethemes.moe/AoNoHakoS2-OP1v2.webm")!
        final class CapBox: @unchecked Sendable {
            let lock = NSLock()
            var requestedMaxBytes = 0
        }
        let capBox = CapBox()

        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 150)
        let fetcher: WebBrowserInMemoryFetcher = { url, _, maxBytes in
            guard url == directURL else { return nil }
            capBox.lock.withLock { capBox.requestedMaxBytes = maxBytes }
            return WebBrowserInMemoryFetchResponse(data: wav, statusCode: 200, mimeType: "audio/wav", expectedTotalBytes: Int64(wav.count))
        }
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://animethemes.moe/anime/ao_no_hako_season_2/OP1v2")!,
            mediaSrc: directURL.absoluteString,
            browserDuration: 1.5,
            observedManifests: [],
            fetcher: fetcher
        )
        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserDirectMedia)
        XCTAssertEqual(capBox.lock.withLock { capBox.requestedMaxBytes }, 128 * 1024 * 1024)
        XCTAssertEqual(WebBrowserWaveformService.maxAudioPayloadBytes, 50 * 1024 * 1024)
    }

    @MainActor
    func testFragmentJumpAndMinorDurationJitterPreserveLoadedWaveform() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200)
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[98] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 98)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange("https://example.com/watch?v=1", for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 0.5, "duration": 2.0, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://example.com/1"
        ], for: tab.id)

        let deadline = Date().addingTimeInterval(3.0)
        while deck.browserWaveformData == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let revAfterLoad = tab.waveformRevision
        XCTAssertGreaterThan(revAfterLoad, 0)

        // Fragment jump (#t=1) and minor duration jitter (2.0 -> 2.1) must keep waveform intact.
        browser.handleAddressChange("https://example.com/watch?v=1#t=1", for: tab.id)
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 1.0, "duration": 2.1, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://example.com/1"
        ], for: tab.id)
        try? await Task.sleep(for: .milliseconds(40))

        XCTAssertEqual(tab.waveformRevision, revAfterLoad)
        XCTAssertNotNil(deck.browserWaveformData)
    }

    // MARK: - Tab + DeckLink + PlayerViewModel Integration

    @MainActor
    func testRoutedTabPopulatesDeckWaveformAndUpdatesMetalRenderPosition() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in wav },
            targetSampleCount: 200
        )
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[99] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 99)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange("https://www.youtube.com/watch?v=dQw4w9WgXcQ", for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))

        // Report a 2-second video playing at 1.0s.
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": false, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 1.0, "duration": 2.0, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://www.youtube.com/test"
        ], for: tab.id)

        // Wait for background analysis + deck link refresh.
        let deadline = Date().addingTimeInterval(3.0)
        while deck.browserWaveformData == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(deck.browserWaveformData?.samples.count, 200)
        XCTAssertFalse(deck.isBrowserWaveformLoading)
        XCTAssertEqual(deck.renderSnapshot().normalizedPosition, 0.5, accuracy: 0.05)

        // Ad playback hides waveform; navigation clears it.
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 2.0, "duration": 15.0, "isLive": false,
            "isAdPlaying": true, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://www.youtube.com/ad"
        ], for: tab.id)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(deck.browserWaveformData)
    }

    // MARK: - Review Hardening: Manifest Parsers

    func testHLSParserRejectsMalformedRangesAndSequenceOverflowWithoutTrapping() {
        let base = URL(string: "https://cdn.example.com/vod/audio.m3u8")!
        let emptyRange = """
        #EXTM3U
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:
        seg.ts
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(HLSManifestParser.parse(text: emptyRange, baseURL: base), .invalid)

        let rangeOverflow = """
        #EXTM3U
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:10@9223372036854775800
        seg.ts
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(HLSManifestParser.parse(text: rangeOverflow, baseURL: base), .invalid)

        let sequenceOverflow = """
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:9223372036854775807
        #EXTINF:4.0,
        a.ts
        #EXTINF:4.0,
        b.ts
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(HLSManifestParser.parse(text: sequenceOverflow, baseURL: base), .invalid)

        // RFC 8216 §4.3.2.2: an offset-less BYTERANGE continues only the same resource.
        let implicitRangeOnOtherURI = """
        #EXTM3U
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:100@0
        a.ts
        #EXTINF:4.0,
        #EXT-X-BYTERANGE:100
        b.ts
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(HLSManifestParser.parse(text: implicitRangeOnOtherURI, baseURL: base), .invalid)

        // RFC 8216 §4.3.2.5: an AES-128 encrypted EXT-X-MAP needs an explicit IV.
        let encryptedMapWithoutIV = """
        #EXTM3U
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:4.0,
        a.m4s
        #EXT-X-ENDLIST
        """
        XCTAssertEqual(HLSManifestParser.parse(text: encryptedMapWithoutIV, baseURL: base), .invalid)
    }

    func testHLSMapChangeMidPlaylistTagsEachSegmentWithItsOwnInit() {
        let base = URL(string: "https://cdn.example.com/vod/audio.m3u8")!
        let switching = """
        #EXTM3U
        #EXT-X-MAP:URI="init-a.mp4"
        #EXTINF:4.0,
        a1.m4s
        #EXTINF:4.0,
        a2.m4s
        #EXT-X-DISCONTINUITY
        #EXT-X-MAP:URI="init-b.mp4"
        #EXTINF:4.0,
        b1.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let plan) = HLSManifestParser.parse(text: switching, baseURL: base) else {
            return XCTFail("Expected VOD media plan")
        }
        XCTAssertNil(plan.initSegment, "A playlist-wide init would decode b1 with init-a")
        XCTAssertEqual(
            plan.segments.map { $0.mapSegment?.url.lastPathComponent },
            ["init-a.mp4", "init-a.mp4", "init-b.mp4"]
        )

        let shared = """
        #EXTM3U
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:4.0,
        a1.m4s
        #EXTINF:4.0,
        a2.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let sharedPlan) = HLSManifestParser.parse(text: shared, baseURL: base) else {
            return XCTFail("Expected VOD media plan")
        }
        XCTAssertEqual(sharedPlan.initSegment?.url.lastPathComponent, "init.mp4")
    }

    func testDASHRejectsMultiPeriodAndOverflowingTemplatesWithoutTrapping() {
        let base = URL(string: "https://cdn.example.com/dash/manifest.mpd")!
        let multiPeriod = """
        <?xml version="1.0"?>
        <MPD type="static" mediaPresentationDuration="PT16S">
          <Period id="p1" duration="PT8S">
            <AdaptationSet mimeType="audio/mp4">
              <SegmentTemplate timescale="1000" duration="4000" startNumber="1" initialization="init.m4s" media="seg-$Number$.m4s" />
              <Representation id="a" bandwidth="48000" />
            </AdaptationSet>
          </Period>
          <Period id="p2" duration="PT8S">
            <AdaptationSet mimeType="audio/mp4">
              <SegmentTemplate timescale="1000" duration="4000" startNumber="1" initialization="init.m4s" media="seg-$Number$.m4s" />
              <Representation id="a" bandwidth="48000" />
            </AdaptationSet>
          </Period>
        </MPD>
        """
        XCTAssertEqual(DASHManifestParser.parse(data: Data(multiPeriod.utf8), baseURL: base), .invalid)

        // Segment count far beyond the cap must bail out before any Double -> Int conversion.
        let hugeCount = """
        <?xml version="1.0"?>
        <MPD type="static" mediaPresentationDuration="PT2562047788015H">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <SegmentTemplate timescale="1000000" duration="1" startNumber="1" initialization="init.m4s" media="seg-$Number$.m4s" />
              <Representation id="a" bandwidth="48000" />
            </AdaptationSet>
          </Period>
        </MPD>
        """
        if case .audioTrack = DASHManifestParser.parse(data: Data(hugeCount.utf8), baseURL: base) {
            XCTFail("An unbounded SegmentTemplate must not produce a plan")
        }

        let numberOverflow = """
        <?xml version="1.0"?>
        <MPD type="static" mediaPresentationDuration="PT8S">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <SegmentTemplate timescale="1000" duration="4000" startNumber="9223372036854775807" initialization="init.m4s" media="seg-$Number$.m4s" />
              <Representation id="a" bandwidth="48000" />
            </AdaptationSet>
          </Period>
        </MPD>
        """
        if case .audioTrack = DASHManifestParser.parse(data: Data(numberOverflow.utf8), baseURL: base) {
            XCTFail("An overflowing $Number$ must not produce a plan")
        }

        let rangeOverflow = """
        <?xml version="1.0"?>
        <MPD type="static" mediaPresentationDuration="PT8S">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <Representation id="a" bandwidth="48000">
                <SegmentList>
                  <Initialization sourceURL="init.mp4" range="0-9223372036854775807" />
                  <SegmentURL media="seg1.m4s" />
                </SegmentList>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        if case .audioTrack = DASHManifestParser.parse(data: Data(rangeOverflow.utf8), baseURL: base) {
            XCTFail("An overflowing byte range must not produce a plan")
        }
    }

    // MARK: - Review Hardening: Response Validation

    func testContentRangeParsingAndPartialResponseValidation() {
        XCTAssertEqual(
            HTTPContentRange(headerValue: "bytes 100-199/1000"),
            HTTPContentRange(headerValue: " bytes 100-199/1000 ")
        )
        let parsed = HTTPContentRange(headerValue: "bytes 100-199/*")
        XCTAssertEqual(parsed?.start, 100)
        XCTAssertEqual(parsed?.length, 100)
        XCTAssertNil(parsed?.total)
        XCTAssertNil(HTTPContentRange(headerValue: "bytes */1000"))
        XCTAssertNil(HTTPContentRange(headerValue: "bytes 200-100/1000"))
        XCTAssertNil(HTTPContentRange(headerValue: "bytes 0-999/500"))
        XCTAssertNil(HTTPContentRange(headerValue: "items 0-9/10"))

        let requested = MediaByteRange(offset: 100, length: 100)
        let body = Data(repeating: 1, count: 100)
        func response(_ status: Int, _ contentRange: String?, _ data: Data = body) -> WebBrowserInMemoryFetchResponse {
            WebBrowserInMemoryFetchResponse(
                data: data,
                statusCode: status,
                mimeType: nil,
                contentRange: contentRange,
                expectedTotalBytes: 1000
            )
        }
        XCTAssertTrue(WebBrowserWaveformService.isExactPartialResponse(response(206, "bytes 100-199/1000"), for: requested))
        XCTAssertTrue(WebBrowserWaveformService.isExactPartialResponse(response(206, nil), for: requested))
        XCTAssertFalse(WebBrowserWaveformService.isExactPartialResponse(response(206, "bytes 0-99/1000"), for: requested))
        XCTAssertFalse(WebBrowserWaveformService.isExactPartialResponse(response(206, "bytes 100-149/1000"), for: requested))
        XCTAssertFalse(WebBrowserWaveformService.isExactPartialResponse(
            response(206, "bytes 100-199/1000", Data(repeating: 1, count: 60)),
            for: requested
        ))

        XCTAssertTrue(WebBrowserWaveformService.isCompleteResourceResponse(response(200, nil)))
        XCTAssertTrue(WebBrowserWaveformService.isCompleteResourceResponse(response(206, "bytes 0-99/100")))
        XCTAssertFalse(WebBrowserWaveformService.isCompleteResourceResponse(response(206, "bytes 0-99/1000")))
        XCTAssertFalse(WebBrowserWaveformService.isCompleteResourceResponse(response(206, nil)))
        XCTAssertFalse(WebBrowserWaveformService.isCompleteResourceResponse(response(404, nil)))

        XCTAssertEqual(WebBrowserWaveformService.inMemoryFetchTimeoutSeconds(forMaxBytes: 0), 15, accuracy: 0.001)
        XCTAssertEqual(
            WebBrowserWaveformService.inMemoryFetchTimeoutSeconds(forMaxBytes: WebBrowserWaveformService.maxAudioPayloadBytes),
            40,
            accuracy: 0.001
        )
        XCTAssertEqual(WebBrowserWaveformService.inMemoryFetchTimeoutSeconds(forMaxBytes: Int.max), 120, accuracy: 0.001)
    }

    func testServiceRejectsMismatchedPartialSegmentButAcceptsExactOne() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let m3u8URL = URL(string: "https://hls.example.com/audio.m3u8")!
        let segURL = URL(string: "https://hls.example.com/all.wav")!
        let m3u8 = """
        #EXTM3U
        #EXTINF:1.5,
        #EXT-X-BYTERANGE:\(wav.count)@0
        all.wav
        #EXT-X-ENDLIST
        """
        let manifest = WebBrowserObservedManifest(
            url: m3u8URL,
            mimeType: "application/vnd.apple.mpegurl",
            body: Data(m3u8.utf8),
            headers: [:],
            observedAt: Date()
        )

        func analyze(contentRange: String) async -> WebBrowserWaveformAnalysisResult? {
            let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 150)
            let fetcher: WebBrowserInMemoryFetcher = { url, headers, _ in
                guard url == segURL, headers["Range"] == "bytes=0-\(wav.count - 1)" else { return nil }
                return WebBrowserInMemoryFetchResponse(
                    data: wav,
                    statusCode: 206,
                    mimeType: "audio/wav",
                    contentRange: contentRange,
                    expectedTotalBytes: Int64(wav.count)
                )
            }
            return await service.analyze(WebBrowserWaveformRequest(
                pageURL: URL(string: "https://hls.example.com/player")!,
                mediaSrc: "blob:https://hls.example.com/a",
                browserDuration: 1.5,
                observedManifests: [manifest],
                fetcher: fetcher
            ))
        }

        let shifted = await analyze(contentRange: "bytes 10-\(wav.count + 9)/\(wav.count + 10)")
        XCTAssertNil(shifted, "A 206 for a different window must not be decoded")
        let exact = await analyze(contentRange: "bytes 0-\(wav.count - 1)/\(wav.count)")
        XCTAssertEqual(exact?.source, .browserManifestHLS)
    }

    func testRedirectedHLSSubPlaylistResolvesSegmentsAgainstFinalURL() async {
        let wav = Self.makeWAVData(durationSeconds: 1.5)
        let masterURL = URL(string: "https://www.example.com/master.m3u8")!
        let requestedSubURL = URL(string: "https://www.example.com/sub/audio.m3u8")!
        let finalSubURL = URL(string: "https://cdn.example.net/edge/audio.m3u8")!
        let finalSegmentURL = URL(string: "https://cdn.example.net/edge/seg.wav")!
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=64000,CODECS="mp4a.40.2"
        sub/audio.m3u8
        """
        let sub = """
        #EXTM3U
        #EXTINF:1.5,
        seg.wav
        #EXT-X-ENDLIST
        """
        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            if url == requestedSubURL {
                return WebBrowserInMemoryFetchResponse(
                    data: Data(sub.utf8),
                    statusCode: 200,
                    mimeType: "application/vnd.apple.mpegurl",
                    finalURL: finalSubURL,
                    expectedTotalBytes: Int64(sub.utf8.count)
                )
            }
            if url == finalSegmentURL {
                return WebBrowserInMemoryFetchResponse(
                    data: wav,
                    statusCode: 200,
                    mimeType: "audio/wav",
                    expectedTotalBytes: Int64(wav.count)
                )
            }
            return nil
        }
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 150)
        let result = await service.analyze(WebBrowserWaveformRequest(
            pageURL: URL(string: "https://www.example.com/watch")!,
            mediaSrc: "blob:https://www.example.com/a",
            browserDuration: 1.5,
            observedManifests: [WebBrowserObservedManifest(
                url: masterURL,
                mimeType: "application/vnd.apple.mpegurl",
                body: Data(master.utf8),
                headers: [:],
                observedAt: Date()
            )],
            fetcher: fetcher
        ))
        XCTAssertEqual(result?.source, .browserManifestHLS)
    }

    func testServiceDecodesEachHLSMapRunWithItsOwnInitSection() async {
        // WAV header = "init section", PCM body = "media segment": only the matching header
        // makes each run decode to its full length.
        let wavA = Self.makeWAVData(durationSeconds: 1.0, frequencyHz: 440)
        let wavB = Self.makeWAVData(durationSeconds: 1.5, frequencyHz: 880)
        let headerA = Data(wavA.prefix(44)), bodyA = Data(wavA.dropFirst(44))
        let headerB = Data(wavB.prefix(44)), bodyB = Data(wavB.dropFirst(44))
        let base = "https://hls.example.com/vod/"
        let responses: [String: Data] = [
            base + "init-a.wav": headerA,
            base + "a.pcm": bodyA,
            base + "init-b.wav": headerB,
            base + "b.pcm": bodyB
        ]
        let m3u8 = """
        #EXTM3U
        #EXT-X-MAP:URI="init-a.wav"
        #EXTINF:1.0,
        a.pcm
        #EXT-X-MAP:URI="init-b.wav"
        #EXTINF:1.5,
        b.pcm
        #EXT-X-ENDLIST
        """
        let fetcher: WebBrowserInMemoryFetcher = { url, _, _ in
            guard let data = responses[url.absoluteString] else { return nil }
            return WebBrowserInMemoryFetchResponse(
                data: data,
                statusCode: 200,
                mimeType: nil,
                expectedTotalBytes: Int64(data.count)
            )
        }
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 150)
        let result = await service.analyze(WebBrowserWaveformRequest(
            pageURL: URL(string: "https://hls.example.com/player")!,
            mediaSrc: "blob:https://hls.example.com/a",
            browserDuration: 2.5,
            observedManifests: [WebBrowserObservedManifest(
                url: URL(string: base + "audio.m3u8")!,
                mimeType: "application/vnd.apple.mpegurl",
                body: Data(m3u8.utf8),
                headers: [:],
                observedAt: Date()
            )],
            fetcher: fetcher
        ))
        XCTAssertEqual(result?.source, .browserManifestHLS)
        XCTAssertEqual(result?.waveform.duration ?? 0, 2.5, accuracy: 0.05)
    }

    // MARK: - Review Hardening: Cache Clearing

    func testClearDuringAnalysisRejectsStaleCacheStoreAndNotifies() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        final class ServiceRef: @unchecked Sendable {
            var service: WebBrowserWaveformService?
        }
        let ref = ServiceRef()
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                // The user clears browsing data while yt-dlp is still running.
                ref.service?.clearSessionCache()
                return wav
            },
            targetSampleCount: 200
        )
        ref.service = service

        let notified = expectation(forNotification: WebBrowserWaveformService.cacheDidClearNotification, object: service)
        let pageURL = URL(string: "https://example.com/watch?v=clear")!
        let result = await service.analyze(WebBrowserWaveformRequest(
            pageURL: pageURL,
            mediaSrc: "blob:https://example.com/1",
            browserDuration: 2.0,
            observedManifests: [],
            fetcher: nil,
            activeSourceID: 1
        ))
        await fulfillment(of: [notified], timeout: 1.0)
        XCTAssertEqual(result?.source, .ytDLPFallback)
        XCTAssertNil(
            service.cachedWaveform(pageURL: pageURL, mediaSrc: "blob:https://example.com/1", duration: 2.0, activeSourceID: 1),
            "A result computed across a clear must not repopulate the cache"
        )
    }

    @MainActor
    func testCacheClearDropsOpenTabWaveformAndBlobSwapReanalyzes() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200)
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[97] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 97)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        func report(blob: String) {
            browser.handleTrackerMessage([
                "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
                "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
                "playbackRate": 1.0, "currentTime": 0.5, "duration": 2.0, "isLive": false,
                "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
                "corsBlocked": false, "mediaSrc": blob
            ], for: tab.id)
        }

        browser.handleAddressChange("https://example.com/watch?v=blob", for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(blob: "blob:https://example.com/first")
        let deadline = Date().addingTimeInterval(3.0)
        while tab.waveformData == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(tab.waveformData)

        // Same <video>, same duration, new MSE blob: a different stream, so analysis restarts.
        let revBeforeSwap = tab.waveformRevision
        report(blob: "blob:https://example.com/second")
        XCTAssertGreaterThan(tab.waveformRevision, revBeforeSwap)

        let swapDeadline = Date().addingTimeInterval(3.0)
        while tab.waveformData == nil && Date() < swapDeadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(tab.waveformData)

        // Clearing the cache drops the waveform the open tab (and its Decks) are showing.
        service.clearSessionCache()
        XCTAssertNil(tab.waveformData)
        XCTAssertFalse(tab.isLoadingWaveform)
    }

    // MARK: - Review Hardening: yt-dlp Subprocess

    func testYTDLPCanonicalizesBilibiliLocaleURLAndUsesRangedRequests() {
        func canonical(_ raw: String) -> String {
            WebBrowserWaveformService.canonicalYTDLPPageURL(URL(string: raw)!).absoluteString
        }
        // The BiliBili extractor only matches /video/BV...; /en/video/ falls to the generic one.
        XCTAssertEqual(
            canonical("https://www.bilibili.com/en/video/BV1Tt4y1A7Lj/?spm_id_from=333.337.search-card.all.click"),
            "https://www.bilibili.com/video/BV1Tt4y1A7Lj/?spm_id_from=333.337.search-card.all.click"
        )
        XCTAssertEqual(
            canonical("https://bilibili.com/en/video/BV1Tt4y1A7Lj?p=2"),
            "https://bilibili.com/video/BV1Tt4y1A7Lj?p=2",
            "The part selector must survive"
        )
        let untouched = [
            "https://www.bilibili.com/video/BV1Tt4y1A7Lj/",
            "https://www.bilibili.com/en/anime/",
            "https://www.youtube.com/en/video/abc",
            "https://example.com/en/video/BV1Tt4y1A7Lj"
        ]
        for raw in untouched {
            XCTAssertEqual(canonical(raw), raw)
        }

        let tools = WebVideoToolPaths(
            ytDLP: URL(fileURLWithPath: "/app/Contents/Helpers/yt-dlp"),
            deno: URL(fileURLWithPath: "/app/Contents/Helpers/deno"),
            ffmpeg: URL(fileURLWithPath: "/app/Contents/Resources/ffmpeg")
        )
        let args = WebBrowserWaveformService.makeYTDLPArguments(
            pageURL: URL(string: "https://www.bilibili.com/en/video/BV1Tt4y1A7Lj/")!,
            tools: tools,
            maxBytes: 50 * 1024 * 1024
        )
        XCTAssertEqual(args.last, "https://www.bilibili.com/video/BV1Tt4y1A7Lj/")
        // Bilibili's CDN answers a Range-less GET with HTTP 567/403.
        guard let chunkIndex = args.firstIndex(of: "--http-chunk-size"), chunkIndex + 1 < args.count else {
            return XCTFail("Missing --http-chunk-size")
        }
        XCTAssertEqual(args[chunkIndex + 1], "10M")
    }

    func testYTDLPOnlySelectsSingleFileHTTPFormatsAndUsesReadOnlyDirectories() {
        let tools = WebVideoToolPaths(
            ytDLP: URL(fileURLWithPath: "/app/Contents/Helpers/yt-dlp"),
            deno: URL(fileURLWithPath: "/app/Contents/Helpers/deno"),
            ffmpeg: URL(fileURLWithPath: "/app/Contents/Resources/ffmpeg")
        )
        let args = WebBrowserWaveformService.makeYTDLPArguments(
            pageURL: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!,
            tools: tools,
            maxBytes: 50 * 1024 * 1024
        )
        guard let formatIndex = args.firstIndex(of: "--format"), formatIndex + 1 < args.count else {
            return XCTFail("Missing --format")
        }
        let alternatives = args[formatIndex + 1].split(separator: "/")
        XCTAssertFalse(alternatives.isEmpty)
        for alternative in alternatives {
            XCTAssertTrue(
                alternative.hasSuffix(WebBrowserWaveformService.ytDLPStreamingProtocolFilter),
                "Fragmented (DASH/HLS) formats stage -FragN files on disk: \(alternative)"
            )
        }
        XCTAssertTrue(args.contains("--no-update"))

        let environment = WebBrowserWaveformService.makeYTDLPEnvironment(base: ["PATH": "/usr/bin", "DENO_DIR": "/tmp/x"])
        XCTAssertEqual(environment["PATH"], "/usr/bin")
        XCTAssertEqual(environment["DENO_DIR"], "/var/empty")
        XCTAssertEqual(environment["XDG_CACHE_HOME"], "/var/empty")
        XCTAssertEqual(environment["DENO_NO_UPDATE_CHECK"], "1")
    }

    func testYTDLPYouTubeFastProfilePinsAdFreeClientWithoutHLS() {
        let tools = WebVideoToolPaths(
            ytDLP: URL(fileURLWithPath: "/app/Contents/Resources/yt-dlp/yt-dlp_macos"),
            deno: URL(fileURLWithPath: "/app/Contents/Helpers/deno"),
            ffmpeg: URL(fileURLWithPath: "/app/Contents/Resources/ffmpeg")
        )
        let pageURL = URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!
        let fast = WebBrowserWaveformService.makeYTDLPArguments(
            pageURL: pageURL,
            tools: tools,
            maxBytes: 50 * 1024 * 1024,
            clientProfile: .youTubeFast
        )
        guard let extractorIndex = fast.firstIndex(of: "--extractor-args"), extractorIndex + 1 < fast.count else {
            return XCTFail("Missing --extractor-args")
        }
        XCTAssertEqual(fast[extractorIndex + 1], "youtube:player_client=visionos;skip=hls")
        XCTAssertEqual(fast.last, pageURL.absoluteString)
        guard let formatIndex = fast.firstIndex(of: "--format"), formatIndex + 1 < fast.count else {
            return XCTFail("Missing --format")
        }
        for alternative in fast[formatIndex + 1].split(separator: "/") {
            XCTAssertTrue(alternative.hasSuffix(WebBrowserWaveformService.ytDLPStreamingProtocolFilter))
        }

        let standard = WebBrowserWaveformService.makeYTDLPArguments(
            pageURL: pageURL,
            tools: tools,
            maxBytes: 50 * 1024 * 1024
        )
        XCTAssertFalse(standard.contains("--extractor-args"))
        XCTAssertEqual(
            fast.filter { $0 != "--extractor-args" && $0 != "youtube:player_client=visionos;skip=hls" },
            standard
        )
    }

    func testYTDLPClientProfilesTryFastClientOnlyForYouTube() {
        let youTube = [
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://m.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://music.youtube.com/watch?v=dQw4w9WgXcQ",
            "https://youtube.com/shorts/abcdefghijk",
            "https://youtu.be/dQw4w9WgXcQ",
            "https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ",
            "https://www.youtube.com./watch?v=dQw4w9WgXcQ"
        ]
        for raw in youTube {
            XCTAssertEqual(
                WebBrowserWaveformService.ytDLPClientProfiles(for: URL(string: raw)!),
                [.youTubeFast, .standard],
                raw
            )
        }
        let others = [
            "https://www.bilibili.com/video/BV1Tt4y1A7Lj/",
            "https://vimeo.com/76979871",
            "https://notyoutube.com/watch?v=dQw4w9WgXcQ",
            "https://youtube.com.example.net/watch?v=dQw4w9WgXcQ"
        ]
        for raw in others {
            XCTAssertEqual(WebBrowserWaveformService.ytDLPClientProfiles(for: URL(string: raw)!), [.standard], raw)
        }
    }

    func testYTDLPFallsBackToStandardClientsOnlyAfterExtractionErrors() async {
        typealias Outcome = WebBrowserWaveformService.ProcessStdoutOutcome
        let youTube = URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!
        let payload = Data("audio".utf8)

        func run(
            _ pageURL: URL,
            _ outcomes: [WebBrowserWaveformService.YTDLPClientProfile: Outcome]
        ) async -> (Data?, [WebBrowserWaveformService.YTDLPClientProfile]) {
            var attempts: [WebBrowserWaveformService.YTDLPClientProfile] = []
            let data = await WebBrowserWaveformService.fetchYTDLPAudio(pageURL: pageURL) { profile in
                attempts.append(profile)
                return outcomes[profile] ?? .stopped
            }
            return (data, attempts)
        }

        var (data, attempts) = await run(youTube, [.youTubeFast: .output(payload), .standard: .output(Data())])
        XCTAssertEqual(data, payload)
        XCTAssertEqual(attempts, [.youTubeFast])

        // e.g. an age-restricted video the visionos client cannot serve.
        (data, attempts) = await run(youTube, [.youTubeFast: .failed(exitStatus: 1), .standard: .output(payload)])
        XCTAssertEqual(data, payload)
        XCTAssertEqual(attempts, [.youTubeFast, .standard])

        // --break-match-filters rejected the video (live or over 10 minutes): no second attempt.
        (data, attempts) = await run(youTube, [.youTubeFast: .failed(exitStatus: 101), .standard: .output(payload)])
        XCTAssertNil(data)
        XCTAssertEqual(attempts, [.youTubeFast])

        // Cancelled, timed out or over the size cap: retrying would only repeat it.
        (data, attempts) = await run(youTube, [.youTubeFast: .stopped, .standard: .output(payload)])
        XCTAssertNil(data)
        XCTAssertEqual(attempts, [.youTubeFast])

        (data, attempts) = await run(youTube, [.youTubeFast: .failed(exitStatus: 0), .standard: .output(payload)])
        XCTAssertNil(data)
        XCTAssertEqual(attempts, [.youTubeFast])

        (data, attempts) = await run(youTube, [.youTubeFast: .failed(exitStatus: 1), .standard: .failed(exitStatus: 1)])
        XCTAssertNil(data)
        XCTAssertEqual(attempts, [.youTubeFast, .standard])

        let bilibili = URL(string: "https://www.bilibili.com/video/BV1Tt4y1A7Lj/")!
        (data, attempts) = await run(bilibili, [.standard: .failed(exitStatus: 1)])
        XCTAssertNil(data)
        XCTAssertEqual(attempts, [.standard])
    }

    func testSubprocessCaptureReportsExitStatusSeparatelyFromStops() async {
        let shell = URL(fileURLWithPath: "/bin/sh")
        let ok = await WebBrowserWaveformService.captureProcessStdoutInMemory(
            executableURL: shell,
            arguments: ["-c", "echo ok"],
            maxBytes: 1024
        )
        XCTAssertEqual(ok, .output(Data("ok\n".utf8)))

        let failed = await WebBrowserWaveformService.captureProcessStdoutInMemory(
            executableURL: shell,
            arguments: ["-c", "echo partial; exit 3"],
            maxBytes: 1024
        )
        XCTAssertEqual(failed, .failed(exitStatus: 3))

        // A descendant holding stdout open is killed after the grace period; the leader's own
        // exit status still decides the outcome (so a yt-dlp error remains retryable).
        let orphanMarker = "sleep 30.7314"
        let failedWithOrphan = await WebBrowserWaveformService.captureProcessStdoutInMemory(
            executableURL: shell,
            arguments: ["-c", "echo partial; \(orphanMarker) & exit 3"],
            maxBytes: 1024,
            timeoutSeconds: 20,
            pipeDrainGraceSeconds: 0.3
        )
        XCTAssertEqual(failedWithOrphan, .failed(exitStatus: 3))
        let orphanGone = await Self.waitUntilProcessGone(matching: orphanMarker)
        XCTAssertTrue(orphanGone)

        let overflow = await WebBrowserWaveformService.captureProcessStdoutInMemory(
            executableURL: shell,
            arguments: ["-c", "head -c 4096 /dev/zero; exit 1"],
            maxBytes: 1024
        )
        XCTAssertEqual(overflow, .stopped)

        let timedOut = await WebBrowserWaveformService.captureProcessStdoutInMemory(
            executableURL: shell,
            arguments: ["-c", "sleep 30.7313; exit 1"],
            maxBytes: 1024,
            timeoutSeconds: 0.3,
            pipeDrainGraceSeconds: 0.5
        )
        XCTAssertEqual(timedOut, .stopped)
    }

    private static func isProcessRunning(matching pattern: String) -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", pattern]
        pgrep.standardOutput = FileHandle.nullDevice
        pgrep.standardError = FileHandle.nullDevice
        guard (try? pgrep.run()) != nil else { return false }
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }

    private static func waitUntilProcessGone(matching pattern: String, timeout: TimeInterval = 3.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isProcessRunning(matching: pattern) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !isProcessRunning(matching: pattern)
    }

    func testSubprocessKillsDescendantsHoldingStdoutAfterLeaderExits() async {
        let marker = "sleep 30.7311"
        let start = Date()
        let output = await WebBrowserWaveformService.runProcessStdoutInMemory(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "\(marker) & echo ok"],
            maxBytes: 1024,
            timeoutSeconds: 20,
            pipeDrainGraceSeconds: 0.3
        )
        XCTAssertLessThan(Date().timeIntervalSince(start), 5.0, "Must not wait for the orphan's EOF")
        XCTAssertEqual(output.flatMap { String(data: $0, encoding: .utf8) }, "ok\n")
        let gone = await Self.waitUntilProcessGone(matching: marker)
        XCTAssertTrue(gone, "The orphaned descendant must be killed with the process group")
    }

    func testSubprocessTimeoutTerminatesWholeProcessGroup() async {
        let marker = "sleep 30.7312"
        let start = Date()
        let output = await WebBrowserWaveformService.runProcessStdoutInMemory(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "\(marker) & wait"],
            maxBytes: 1024,
            timeoutSeconds: 0.3,
            pipeDrainGraceSeconds: 0.5
        )
        XCTAssertNil(output)
        XCTAssertLessThan(Date().timeIntervalSince(start), 6.0)
        let gone = await Self.waitUntilProcessGone(matching: marker)
        XCTAssertTrue(gone, "Timeout must stop the child's descendants, not just the leader")
    }

    func testSubprocessRunsInReadOnlyDirectoryWithOverriddenEnvironment() async {
        let readOnly = WebBrowserWaveformService.readOnlyScratchDirectory
        let probeName = "vjdeck-waveform-write-probe-\(UUID().uuidString)"
        let blocked = await WebBrowserWaveformService.runProcessStdoutInMemory(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo x > \(probeName) && echo wrote"],
            maxBytes: 1024,
            currentDirectoryURL: readOnly
        )
        XCTAssertNil(blocked, "Relative writes from the child must fail")
        XCTAssertFalse(FileManager.default.fileExists(atPath: readOnly.appendingPathComponent(probeName).path))

        let env = await WebBrowserWaveformService.runProcessStdoutInMemory(
            executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: [],
            maxBytes: 64 * 1024,
            environment: WebBrowserWaveformService.makeYTDLPEnvironment(base: ["PATH": "/usr/bin:/bin"]),
            currentDirectoryURL: readOnly
        )
        let envText = env.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertTrue(envText.contains("DENO_DIR=/var/empty"))
        XCTAssertTrue(envText.contains("XDG_CACHE_HOME=/var/empty"))
    }
}

// MARK: - Bilibili Play-Info (Browser-Native Path)

/// Fixtures are sanitized: fake hosts, ids and signatures, never real signed CDN URLs.
extension WebBrowserWaveformTests {
    private static let bilibiliPage = URL(string: "https://www.bilibili.com/video/BV1xx411c7mD/")!

    private enum BilibiliShape {
        case video   // `data.dash` (window.__playinfo__, x/player/wbi/playurl)
        case pgc     // `result.dash` (pgc/player/web/playurl)
        case pgcV2   // `result.video_info.dash` (pgc/player/web/v2/playurl, bangumi __playinfo__)
    }

    private static func bilibiliTrack(
        id: Int,
        bandwidth: Int?,
        base: String?,
        backups: [String] = [],
        spelling: String = "camel"
    ) -> [String: Any] {
        var track: [String: Any] = ["id": id, "codecs": "mp4a.40.2", "mimeType": "audio/mp4"]
        if let bandwidth { track["bandwidth"] = bandwidth }
        if spelling == "camel" || spelling == "both" {
            if let base { track["baseUrl"] = base }
            track["backupUrl"] = backups
        }
        if spelling == "snake" || spelling == "both" {
            if let base { track["base_url"] = base }
            track["backup_url"] = backups
        }
        return track
    }

    private static func bilibiliPlayInfo(
        _ shape: BilibiliShape = .video,
        code: Int = 0,
        timelengthMs: Int? = 2_000,
        dashDurationSeconds: Int? = 3,
        audio: [[String: Any]]?,
        dashExtras: [String: Any] = [:],
        containerExtras: [String: Any] = [:]
    ) -> Data {
        var dash: [String: Any] = [
            "video": [["id": 32, "baseUrl": "https://video.example.com/v.m4s", "bandwidth": 900_000]],
            "audio": audio.map { $0 as Any } ?? NSNull(),
            "dolby": ["type": 0, "audio": NSNull()],
            "flac": NSNull()
        ]
        if let dashDurationSeconds { dash["duration"] = dashDurationSeconds }
        dash.merge(dashExtras) { _, new in new }
        var container: [String: Any] = ["quality": 32, "format": "flv480", "dash": dash]
        if let timelengthMs { container["timelength"] = timelengthMs }
        container.merge(containerExtras) { _, new in new }
        let root: [String: Any]
        switch shape {
        case .video:
            root = ["code": code, "message": "0", "data": container]
        case .pgc:
            root = ["code": code, "message": "success", "result": container]
        case .pgcV2:
            root = ["code": code, "message": "success", "result": ["video_info": container]]
        }
        return try! JSONSerialization.data(withJSONObject: root)
    }

    private static func bilibiliAPIURL(bvid: String = "BV1xx411c7mD", extra: String = "") -> URL {
        URL(string: "https://api.bilibili.com/x/player/wbi/playurl?avid=1&bvid=\(bvid)&cid=2&qn=0&fnval=4048\(extra)")!
    }

    /// 206 carrying the whole file, as Bilibili's CDN answers a range covering it.
    private static func fullRangeResponse(_ data: Data) -> WebBrowserInMemoryFetchResponse {
        WebBrowserInMemoryFetchResponse(
            data: data,
            statusCode: 206,
            mimeType: "video/mp4",
            contentRange: "bytes 0-\(data.count - 1)/\(data.count)",
            expectedTotalBytes: Int64(data.count)
        )
    }

    private final class BilibiliFetchLog: @unchecked Sendable {
        let lock = NSLock()
        private(set) var requests: [(url: URL, headers: [String: String], maxBytes: Int)] = []

        func append(_ url: URL, _ headers: [String: String], _ maxBytes: Int) {
            lock.withLock { requests.append((url, headers, maxBytes)) }
        }

        var urls: [URL] { lock.withLock { requests.map(\.url) } }
        var all: [(url: URL, headers: [String: String], maxBytes: Int)] { lock.withLock { requests } }
    }

    /// Answers like Bilibili's CDN: nothing without a bounded `Range` from byte 0 and a Bilibili
    /// `Referer` (HTTP 567 / 403 there, which the in-memory fetcher reports as no data). Its Akamai
    /// mirrors reject the open-ended `bytes=0-`.
    private static func bilibiliCDNFetcher(
        serving files: [URL: Data],
        log: BilibiliFetchLog
    ) -> WebBrowserInMemoryFetcher {
        { url, headers, maxBytes in
            log.append(url, headers, maxBytes)
            guard headers["Range"] == "bytes=0-\(WebBrowserWaveformService.maxAudioPayloadBytes - 1)",
                  let referer = headers["Referer"],
                  URL(string: referer).map({ BilibiliPlayInfoParser.isBilibiliHost($0.host) }) == true,
                  let data = files[url] else {
                return nil
            }
            return fullRangeResponse(data)
        }
    }

    func testBilibiliPlayInfoParserPicksLowestBandwidthAudioAndItsMirrors() throws {
        let low = "https://mirror-a.example.com/1000-1-30216.m4s?sig=fixture"
        let lowBackup = "https://mirror-b.example.net/1000-1-30216.m4s?sig=fixture"
        let tracks = [
            Self.bilibiliTrack(id: 30280, bandwidth: 130_604, base: "https://mirror-a.example.com/1000-1-30280.m4s"),
            Self.bilibiliTrack(
                id: 30216,
                bandwidth: 67_538,
                base: low,
                backups: [lowBackup, "ftp://mirror-c.example.com/a.m4s", "not a url", low]
            ),
            Self.bilibiliTrack(id: 30232, bandwidth: 130_604, base: "https://mirror-a.example.com/1000-1-30232.m4s")
        ]
        let plan = try XCTUnwrap(BilibiliPlayInfoParser.parse(
            data: Self.bilibiliPlayInfo(timelengthMs: 92_074, dashDurationSeconds: 93, audio: tracks)
        ))
        XCTAssertEqual(plan.trackID, 30216)
        XCTAssertEqual(plan.bandwidthBps, 67_538)
        XCTAssertEqual(plan.candidateURLs.map(\.absoluteString), [low, lowBackup], "Base first, http(s) only, deduped")
        XCTAssertEqual(plan.declaredDuration ?? 0, 92.074, accuracy: 0.0001, "timelength (ms) wins over dash.duration")

        // The real documents carry both spellings; snake_case alone works too.
        for spelling in ["both", "snake"] {
            let track = Self.bilibiliTrack(id: 30216, bandwidth: 67_538, base: low, backups: [lowBackup], spelling: spelling)
            let parsed = try XCTUnwrap(BilibiliPlayInfoParser.parse(data: Self.bilibiliPlayInfo(audio: [track])), spelling)
            XCTAssertEqual(parsed.candidateURLs.map(\.absoluteString), [low, lowBackup], spelling)
        }

        // No timelength: dash.duration (s). Neither: unknown.
        let noTimelength = try XCTUnwrap(BilibiliPlayInfoParser.parse(
            data: Self.bilibiliPlayInfo(timelengthMs: nil, dashDurationSeconds: 93, audio: tracks)
        ))
        XCTAssertEqual(noTimelength.declaredDuration, 93)
        let noDuration = try XCTUnwrap(BilibiliPlayInfoParser.parse(
            data: Self.bilibiliPlayInfo(timelengthMs: nil, dashDurationSeconds: nil, audio: tracks)
        ))
        XCTAssertNil(noDuration.declaredDuration)

        // A track without bandwidth sorts after one with it; a track without usable URLs is skipped.
        let mixed = [
            Self.bilibiliTrack(id: 1, bandwidth: nil, base: "https://mirror-a.example.com/unknown.m4s"),
            Self.bilibiliTrack(id: 2, bandwidth: 10, base: "data:audio/mp4;base64,AAAA"),
            Self.bilibiliTrack(id: 3, bandwidth: 200_000, base: "http://mirror-a.example.com/known.m4s")
        ]
        let mixedPlan = try XCTUnwrap(BilibiliPlayInfoParser.parse(data: Self.bilibiliPlayInfo(audio: mixed)))
        XCTAssertEqual(mixedPlan.trackID, 3)
        XCTAssertEqual(mixedPlan.candidateURLs.map(\.absoluteString), ["http://mirror-a.example.com/known.m4s"])
    }

    func testBilibiliPlayInfoParserReadsBangumiShapesAndRejectsInvalidDocuments() throws {
        let track = Self.bilibiliTrack(id: 30216, bandwidth: 68_752, base: "https://mirror-a.example.com/pgc-30216.m4s")

        for shape in [BilibiliShape.pgc, .pgcV2] {
            let plan = try XCTUnwrap(
                BilibiliPlayInfoParser.parse(data: Self.bilibiliPlayInfo(shape, timelengthMs: 120_500, audio: [track])),
                "\(shape)"
            )
            XCTAssertEqual(plan.trackID, 30216)
            XCTAssertEqual(plan.declaredDuration ?? 0, 120.5, accuracy: 0.0001)
        }

        // Dolby / Hi-Res FLAC only when the regular audio list is missing.
        let dolbyOnly = try XCTUnwrap(BilibiliPlayInfoParser.parse(data: Self.bilibiliPlayInfo(
            audio: nil,
            dashExtras: [
                "dolby": ["type": 1, "audio": [Self.bilibiliTrack(id: 30250, bandwidth: 448_000, base: "https://mirror-a.example.com/ec3.m4s")]],
                "flac": ["display": true, "audio": Self.bilibiliTrack(id: 30251, bandwidth: 900_000, base: "https://mirror-a.example.com/flac.m4s")]
            ]
        )))
        XCTAssertEqual(dolbyOnly.trackID, 30250)

        let invalid: [(String, Data)] = [
            ("not JSON", Data("<html>window.__playinfo__=</html>".utf8)),
            ("empty", Data()),
            ("JSON array", Data("[1,2]".utf8)),
            ("API error", Self.bilibiliPlayInfo(code: -404, audio: [track])),
            ("no audio tracks", Self.bilibiliPlayInfo(audio: [])),
            ("null audio, no dolby/flac", Self.bilibiliPlayInfo(audio: nil)),
            ("no usable URL", Self.bilibiliPlayInfo(audio: [Self.bilibiliTrack(id: 1, bandwidth: 1, base: "blob:https://www.bilibili.com/1")])),
            ("missing URLs", Self.bilibiliPlayInfo(audio: [Self.bilibiliTrack(id: 1, bandwidth: 1, base: nil)])),
            ("DRM", Self.bilibiliPlayInfo(.pgc, audio: [track], containerExtras: ["is_drm": true])),
            ("durl only", try JSONSerialization.data(withJSONObject: [
                "code": 0, "data": ["timelength": 2_000, "durl": [["url": "https://mirror-a.example.com/a.mp4"]]]
            ])),
            ("dash not an object", try JSONSerialization.data(withJSONObject: ["code": 0, "data": ["dash": "x"]])),
            ("oversized", Data(repeating: 0x20, count: BilibiliPlayInfoParser.maxDocumentBytes + 1))
        ]
        for (name, data) in invalid {
            XCTAssertNil(BilibiliPlayInfoParser.parse(data: data), name)
        }
    }

    func testBilibiliPlayInfoMustDescribeThePageVideo() {
        typealias Match = BilibiliPlayInfoParser.Match
        func match(_ source: String, on observedPage: String? = nil, for page: String) -> Match? {
            BilibiliPlayInfoParser.match(
                sourceURL: URL(string: source)!,
                observedOn: URL(string: observedPage ?? page)!,
                for: URL(string: page)!
            )
        }
        let page = "https://www.bilibili.com/en/video/BV1xx411c7mD/?spm_id_from=333.788.recommend_more_video.0"
        let previous = "https://www.bilibili.com/video/BV1yy411c7mE/"
        let api = Self.bilibiliAPIURL().absoluteString
        let preload = Self.bilibiliAPIURL(extra: "&gaia_source=pre-load").absoluteString
        XCTAssertLessThan(Match.current, Match.earlierPage)

        // playurl requested on this page: this video, not another one, not the preload of what plays
        // next, only api.bilibili.com over https.
        XCTAssertEqual(match(api, for: page), .current)
        XCTAssertNil(match(Self.bilibiliAPIURL(bvid: "BV1yy411c7mE").absoluteString, for: page))
        XCTAssertNil(match(preload, for: page))
        XCTAssertNil(match("https://api.example.com/x/player/wbi/playurl?bvid=BV1xx411c7mD", for: page))
        XCTAssertNil(match("http://api.bilibili.com/x/player/wbi/playurl?bvid=BV1xx411c7mD", for: page))
        XCTAssertTrue(BilibiliPlayInfoParser.isPlayURLAPI(URL(string: "https://api.bilibili.com/pgc/player/web/v2/playurl?ep_id=1")!))
        XCTAssertFalse(BilibiliPlayInfoParser.isPlayURLAPI(URL(string: "https://upos.example.com/a.m4s?gen=playurlv3")!))

        // Requested on an earlier page: only when it names this video, like the autoplay preload the
        // player reuses after the SPA navigation.
        XCTAssertEqual(match(preload, on: previous, for: page), .earlierPage)
        XCTAssertEqual(match(api, on: previous, for: page), .earlierPage)
        XCTAssertNil(match(
            Self.bilibiliAPIURL(bvid: "BV1zz411c7mF", extra: "&gaia_source=pre-load").absoluteString,
            on: previous,
            for: page
        ))
        XCTAssertNil(match("https://api.bilibili.com/x/player/wbi/playurl?cid=2&fnval=4048", on: previous, for: page), "Names no video")
        XCTAssertNil(match(
            preload,
            on: "https://www.bilibili.com/video/BV1xx411c7mD/?p=1",
            for: "https://www.bilibili.com/video/BV1xx411c7mD/?p=2"
        ), "From another part of the same video: which part is unknown")

        // Bangumi episodes and av ids.
        let episode = "https://www.bilibili.com/bangumi/play/ep327107"
        XCTAssertEqual(match("https://api.bilibili.com/pgc/player/web/playurl?ep_id=327107&fnval=4048", for: episode), .current)
        XCTAssertNil(match("https://api.bilibili.com/pgc/player/web/playurl?ep_id=327108&fnval=4048", for: episode))
        XCTAssertEqual(match(
            "https://api.bilibili.com/pgc/player/web/playurl?ep_id=327108&gaia_source=pre-load",
            on: episode,
            for: "https://www.bilibili.com/bangumi/play/ep327108"
        ), .earlierPage, "Next episode's preload")
        XCTAssertEqual(match("https://api.bilibili.com/pgc/player/web/playurl?ep_id=1", for: "https://www.bilibili.com/bangumi/play/ss33622"), .current)
        XCTAssertEqual(match("https://api.bilibili.com/x/player/playurl?avid=170001&cid=1", for: "https://www.bilibili.com/video/av170001/"), .current)
        XCTAssertNil(match("https://api.bilibili.com/x/player/playurl?avid=170002&cid=1", for: "https://www.bilibili.com/video/av170001/"))

        // window.__playinfo__: posted with the page URL it was rendered for.
        XCTAssertEqual(match("https://www.bilibili.com/video/BV1xx411c7mD/", for: page), .current, "Locale / query differences keep the video")
        XCTAssertNil(match(previous, on: previous, for: page), "Stale after SPA navigation")
        XCTAssertNil(match(
            "https://www.bilibili.com/video/BV1xx411c7mD/?p=1",
            for: "https://www.bilibili.com/video/BV1xx411c7mD/?p=2"
        ), "Another part of a multi-part video")
        XCTAssertEqual(match(
            "https://www.bilibili.com/list/watchlater?bvid=BV1xx411c7mD&oid=1",
            for: "https://www.bilibili.com/list/watchlater?bvid=BV1xx411c7mD&oid=1#t=3"
        ), .current)

        // Only Bilibili pages use this path.
        XCTAssertNil(match(api, for: "https://example.com/video/BV1xx411c7mD/"))
        XCTAssertNil(match("https://example.com/video/BV1xx411c7mD/", for: "https://example.com/video/BV1xx411c7mD/"))
    }

    func testServiceUsesBilibiliPlayInfoWithRangeAndRefererBeforeYTDLP() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let lowURL = URL(string: "https://mirror-a.example.com/1000-1-30216.m4s?sig=fixture")!
        let highURL = URL(string: "https://mirror-a.example.com/1000-1-30280.m4s?sig=fixture")!
        let log = BilibiliFetchLog()
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp must not run when the Bilibili play-info path succeeds")
                return nil
            },
            targetSampleCount: 200
        )
        let playInfo = WebBrowserObservedPlayInfo(
            sourceURL: Self.bilibiliPage,
            pageURL: Self.bilibiliPage,
            body: Self.bilibiliPlayInfo(audio: [
                Self.bilibiliTrack(id: 30280, bandwidth: 130_604, base: highURL.absoluteString),
                Self.bilibiliTrack(id: 30216, bandwidth: 67_538, base: lowURL.absoluteString)
            ]),
            observedAt: Date()
        )
        let request = WebBrowserWaveformRequest(
            pageURL: Self.bilibiliPage,
            mediaSrc: "blob:https://www.bilibili.com/5b675bc9",
            browserDuration: 2.0,
            observedManifests: [],
            observedPlayInfos: [playInfo],
            fetcher: Self.bilibiliCDNFetcher(serving: [lowURL: wav, highURL: wav], log: log)
        )

        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .browserBilibili)
        XCTAssertEqual(result?.source.debugLabel, "Bilibili")
        XCTAssertEqual(result?.waveform.samples.count, 200)
        XCTAssertEqual(log.urls, [lowURL], "Only the lowest-bitrate track is fetched")
        let sent = log.all.first
        XCTAssertEqual(sent?.headers["Range"], "bytes=0-52428799", "Whole file within the 50 MiB cap")
        XCTAssertEqual(sent?.headers["Referer"], Self.bilibiliPage.absoluteString)
        XCTAssertEqual(sent?.maxBytes, WebBrowserWaveformService.maxAudioPayloadBytes)

        let cached = await service.analyze(request)
        XCTAssertEqual(cached?.source, .cache)
        XCTAssertEqual(log.urls.count, 1)
    }

    func testBilibiliFallsBackToBackupMirrorWhenBaseURLFails() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let baseURL = URL(string: "https://mirror-a.example.com/1000-1-30216.m4s?sig=fixture")!
        let truncatedURL = URL(string: "https://mirror-b.example.net/1000-1-30216.m4s?sig=fixture")!
        let backupURL = URL(string: "https://mirror-c.example.org/1000-1-30216.m4s?sig=fixture")!
        let log = BilibiliFetchLog()
        let fetcher: WebBrowserInMemoryFetcher = { url, headers, maxBytes in
            log.append(url, headers, maxBytes)
            guard headers["Range"] == WebBrowserWaveformService.bilibiliAudioRangeHeader,
                  headers["Referer"] != nil else {
                return nil
            }
            switch url {
            case baseURL:
                return nil // e.g. HTTP 403 from this mirror
            case truncatedURL:
                // A 206 that is not the whole file fails the existing completeness check.
                let part = wav.prefix(100)
                return WebBrowserInMemoryFetchResponse(
                    data: Data(part),
                    statusCode: 206,
                    mimeType: "video/mp4",
                    contentRange: "bytes 0-99/\(wav.count)",
                    expectedTotalBytes: Int64(wav.count)
                )
            case backupURL:
                return Self.fullRangeResponse(wav)
            default:
                return nil
            }
        }
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp must not run when a backup mirror works")
                return nil
            },
            targetSampleCount: 120
        )
        let playInfo = WebBrowserObservedPlayInfo(
            sourceURL: Self.bilibiliAPIURL(),
            pageURL: Self.bilibiliPage,
            body: Self.bilibiliPlayInfo(audio: [Self.bilibiliTrack(
                id: 30216,
                bandwidth: 67_538,
                base: baseURL.absoluteString,
                backups: [truncatedURL.absoluteString, backupURL.absoluteString],
                spelling: "snake"
            )]),
            observedAt: Date()
        )
        let result = await service.analyze(WebBrowserWaveformRequest(
            pageURL: Self.bilibiliPage,
            mediaSrc: "blob:https://www.bilibili.com/1",
            browserDuration: 2.0,
            observedManifests: [],
            observedPlayInfos: [playInfo],
            fetcher: fetcher
        ))
        XCTAssertEqual(result?.source, .browserBilibili)
        XCTAssertEqual(result?.waveform.samples.count, 120)
        XCTAssertEqual(log.urls, [baseURL, truncatedURL, backupURL])
    }

    func testStaleBilibiliPlayInfoIsRejectedAndNewestWins() async {
        let twoSeconds = Self.makeWAVData(durationSeconds: 2.0)
        let fiveSeconds = Self.makeWAVData(durationSeconds: 5.0)
        let staleURL = URL(string: "https://mirror-a.example.com/stale-30216.m4s?sig=fixture")!
        let currentURL = URL(string: "https://mirror-a.example.com/current-30216.m4s?sig=fixture")!
        let olderURL = URL(string: "https://mirror-a.example.com/older-30216.m4s?sig=fixture")!
        let now = Date()
        func playInfo(_ url: URL, timelengthMs: Int?, dashSeconds: Int?, age: TimeInterval) -> WebBrowserObservedPlayInfo {
            WebBrowserObservedPlayInfo(
                sourceURL: Self.bilibiliPage,
                pageURL: Self.bilibiliPage,
                body: Self.bilibiliPlayInfo(
                    timelengthMs: timelengthMs,
                    dashDurationSeconds: dashSeconds,
                    audio: [Self.bilibiliTrack(id: 30216, bandwidth: 67_538, base: url.absoluteString)]
                ),
                observedAt: now.addingTimeInterval(-age)
            )
        }
        func request(_ infos: [WebBrowserObservedPlayInfo], fetcher: @escaping WebBrowserInMemoryFetcher) -> WebBrowserWaveformRequest {
            WebBrowserWaveformRequest(
                pageURL: Self.bilibiliPage,
                mediaSrc: "blob:https://www.bilibili.com/\(UUID().uuidString)",
                browserDuration: 2.0,
                observedManifests: [],
                observedPlayInfos: infos,
                fetcher: fetcher
            )
        }

        // A declared duration that does not match the playing video is skipped without any fetch.
        final class Calls: @unchecked Sendable {
            let lock = NSLock()
            var ytDLP = 0
        }
        let calls = Calls()
        let declaredLog = BilibiliFetchLog()
        let ytDLPNil = WebBrowserWaveformService(ytDLPFetcher: { _, _ in
            calls.lock.withLock { calls.ytDLP += 1 }
            return nil
        })
        let declaredStale = await ytDLPNil.analyze(request(
            [playInfo(staleURL, timelengthMs: 30_000, dashSeconds: 30, age: 0)],
            fetcher: Self.bilibiliCDNFetcher(serving: [staleURL: fiveSeconds], log: declaredLog)
        ))
        XCTAssertNil(declaredStale)
        XCTAssertTrue(declaredLog.urls.isEmpty)
        XCTAssertEqual(calls.lock.withLock { calls.ytDLP }, 1, "Falls through to yt-dlp")

        // Without a declared duration the decoded audio is checked: the wrong video is not accepted.
        let decodedLog = BilibiliFetchLog()
        let ytDLPWav = WebBrowserWaveformService(ytDLPFetcher: { _, _ in twoSeconds }, targetSampleCount: 100)
        let decodedStale = await ytDLPWav.analyze(request(
            [playInfo(staleURL, timelengthMs: nil, dashSeconds: nil, age: 0)],
            fetcher: Self.bilibiliCDNFetcher(serving: [staleURL: fiveSeconds], log: decodedLog)
        ))
        XCTAssertEqual(decodedStale?.source, .ytDLPFallback)
        XCTAssertEqual(decodedLog.urls, [staleURL])

        // Newest observation first: a stale newer one is skipped, then the newest matching one is used.
        let orderLog = BilibiliFetchLog()
        let browserOnly = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                XCTFail("yt-dlp must not run")
                return nil
            },
            targetSampleCount: 100
        )
        let ordered = await browserOnly.analyze(request(
            [
                playInfo(olderURL, timelengthMs: 2_000, dashSeconds: 2, age: 20),
                playInfo(staleURL, timelengthMs: 30_000, dashSeconds: 30, age: 0),
                playInfo(currentURL, timelengthMs: 2_000, dashSeconds: 2, age: 10)
            ],
            fetcher: Self.bilibiliCDNFetcher(
                serving: [olderURL: twoSeconds, staleURL: fiveSeconds, currentURL: twoSeconds],
                log: orderLog
            )
        ))
        XCTAssertEqual(ordered?.source, .browserBilibili)
        XCTAssertEqual(orderLog.urls, [currentURL])
    }

    func testBilibiliPathIgnoresOtherSitesAndOtherVideos() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let audioURL = URL(string: "https://mirror-a.example.com/1000-1-30216.m4s?sig=fixture")!
        let body = Self.bilibiliPlayInfo(audio: [Self.bilibiliTrack(id: 30216, bandwidth: 67_538, base: audioURL.absoluteString)])
        let log = BilibiliFetchLog()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 100)

        // Not a Bilibili page: the path never runs.
        let otherSitePage = URL(string: "https://example.com/video/BV1xx411c7mD/")!
        let otherSite = await service.analyze(WebBrowserWaveformRequest(
            pageURL: otherSitePage,
            mediaSrc: "blob:https://example.com/1",
            browserDuration: 2.0,
            observedManifests: [],
            observedPlayInfos: [
                WebBrowserObservedPlayInfo(sourceURL: Self.bilibiliAPIURL(), pageURL: otherSitePage, body: body, observedAt: Date())
            ],
            fetcher: Self.bilibiliCDNFetcher(serving: [audioURL: wav], log: log)
        ))
        XCTAssertEqual(otherSite?.source, .ytDLPFallback)

        // On this page, the next autoplay video's preload and another video's playurl are never used.
        let otherVideos = await service.analyze(WebBrowserWaveformRequest(
            pageURL: Self.bilibiliPage,
            mediaSrc: "blob:https://www.bilibili.com/2",
            browserDuration: 2.0,
            observedManifests: [],
            observedPlayInfos: [
                WebBrowserObservedPlayInfo(
                    sourceURL: Self.bilibiliAPIURL(extra: "&gaia_source=pre-load"),
                    pageURL: Self.bilibiliPage,
                    body: body,
                    observedAt: Date()
                ),
                WebBrowserObservedPlayInfo(
                    sourceURL: Self.bilibiliAPIURL(bvid: "BV1yy411c7mE"),
                    pageURL: Self.bilibiliPage,
                    body: body,
                    observedAt: Date()
                )
            ],
            fetcher: Self.bilibiliCDNFetcher(serving: [audioURL: wav], log: log)
        ))
        XCTAssertEqual(otherVideos?.source, .ytDLPFallback)
        XCTAssertTrue(log.urls.isEmpty)
    }

    func testBilibiliReusesThePreviousPagesPreloadAfterTheBrowserNavigatesToIt() async {
        let wav = Self.makeWAVData(durationSeconds: 2.0)
        let preloadAudio = URL(string: "https://mirror-a.example.com/preload-30216.m4s?sig=fixture")!
        let ownAudio = URL(string: "https://mirror-a.example.com/own-30216.m4s?sig=fixture")!
        let previousAudio = URL(string: "https://mirror-a.example.com/previous-30216.m4s?sig=fixture")!
        let previousPage = URL(string: "https://www.bilibili.com/video/BV1yy411c7mE/")!
        let now = Date()
        func body(_ url: URL) -> Data {
            Self.bilibiliPlayInfo(audio: [Self.bilibiliTrack(id: 30216, bandwidth: 67_538, base: url.absoluteString)])
        }
        // On the previous video: its own __playinfo__, then the preload of this page's video.
        let previousOwn = WebBrowserObservedPlayInfo(
            sourceURL: previousPage, pageURL: previousPage, body: body(previousAudio), observedAt: now.addingTimeInterval(-30)
        )
        let preload = WebBrowserObservedPlayInfo(
            sourceURL: Self.bilibiliAPIURL(extra: "&gaia_source=pre-load"),
            pageURL: previousPage,
            body: body(preloadAudio),
            observedAt: now.addingTimeInterval(-5)
        )
        XCTAssertNil(previousOwn.match(for: Self.bilibiliPage))
        XCTAssertEqual(preload.match(for: Self.bilibiliPage), .earlierPage)
        XCTAssertNil(preload.match(for: previousPage), "Not for the page that preloaded it")

        func makeService() -> WebBrowserWaveformService {
            WebBrowserWaveformService(
                ytDLPFetcher: { _, _ in
                    XCTFail("yt-dlp must not run")
                    return nil
                },
                targetSampleCount: 100
            )
        }
        func request(_ infos: [WebBrowserObservedPlayInfo], log: BilibiliFetchLog) -> WebBrowserWaveformRequest {
            WebBrowserWaveformRequest(
                pageURL: Self.bilibiliPage,
                mediaSrc: "blob:https://www.bilibili.com/\(UUID().uuidString)",
                browserDuration: 2.0,
                observedManifests: [],
                observedPlayInfos: infos,
                fetcher: Self.bilibiliCDNFetcher(
                    serving: [preloadAudio: wav, ownAudio: wav, previousAudio: wav],
                    log: log
                )
            )
        }

        // The player made no new request: the preload is used, never the previous video's audio.
        let preloadLog = BilibiliFetchLog()
        let reused = await makeService().analyze(request([previousOwn, preload], log: preloadLog))
        XCTAssertEqual(reused?.source, .browserBilibili)
        XCTAssertEqual(preloadLog.urls, [preloadAudio])

        // A request made on this page ranks above the preload even when the preload is newer.
        let ownLog = BilibiliFetchLog()
        let own = WebBrowserObservedPlayInfo(
            sourceURL: Self.bilibiliAPIURL(),
            pageURL: Self.bilibiliPage,
            body: body(ownAudio),
            observedAt: now.addingTimeInterval(-10)
        )
        let ranked = await makeService().analyze(request([own, previousOwn, preload], log: ownLog))
        XCTAssertEqual(ranked?.source, .browserBilibili)
        XCTAssertEqual(ownLog.urls, [ownAudio])
    }

    @MainActor
    func testTabRecordsBilibiliPlayInfoAndRestartsSlowYTDLPAnalysis() async {
        let twoSeconds = Self.makeWAVData(durationSeconds: 2.0)
        let threeSeconds = Self.makeWAVData(durationSeconds: 3.0)
        let audioURL = URL(string: "https://mirror-a.example.com/1000-1-30216.m4s?sig=fixture")!
        let nextAudioURL = URL(string: "https://mirror-a.example.com/1001-1-30216.m4s?sig=fixture")!
        let playInfoJSON = String(decoding: Self.bilibiliPlayInfo(
            audio: [Self.bilibiliTrack(id: 30216, bandwidth: 67_538, base: audioURL.absoluteString)]
        ), as: UTF8.self)
        let nextPlayInfo = Self.bilibiliPlayInfo(
            timelengthMs: 3_000,
            dashDurationSeconds: 3,
            audio: [Self.bilibiliTrack(id: 30216, bandwidth: 67_538, base: nextAudioURL.absoluteString)]
        )

        final class YTDLPProbe: @unchecked Sendable {
            let lock = NSLock()
            var calls = 0
        }
        let probe = YTDLPProbe()
        // A yt-dlp run still starting up when the play-info arrives.
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                probe.lock.withLock { probe.calls += 1 }
                try? await Task.sleep(for: .seconds(5))
                return nil
            },
            targetSampleCount: 200
        )
        let log = BilibiliFetchLog()
        let controller = BilibiliFetchingPageController(
            fetcher: Self.bilibiliCDNFetcher(serving: [audioURL: twoSeconds, nextAudioURL: threeSeconds], log: log)
        )
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        browser.attachPageController(controller, for: tab.id)
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[96] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 96)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }
        func reportMedia(_ mediaSrc: String, duration: Double) {
            browser.handleTrackerMessage([
                "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
                "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
                "playbackRate": 1.0, "currentTime": 0.5, "duration": duration, "isLive": false,
                "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
                "corsBlocked": false, "mediaSrc": mediaSrc
            ], for: tab.id)
        }

        let page = "https://www.bilibili.com/en/video/BV1xx411c7mD/"
        let nextPage = "https://www.bilibili.com/en/video/BV1yy411c7mE/?spm_id_from=333.788"
        browser.handleAddressChange(page, for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        reportMedia("blob:https://www.bilibili.com/1", duration: 2.0)
        let ytDLPDeadline = Date().addingTimeInterval(2.0)
        while probe.lock.withLock({ probe.calls }) == 0 && Date() < ytDLPDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(probe.lock.withLock { probe.calls }, 1)
        XCTAssertTrue(tab.isLoadingWaveform)

        // Another page's __playinfo__ and invalid JSON are dropped. The next video's preload is kept
        // for later but leaves the running analysis alone.
        browser.handleTrackerMessage(
            ["type": "bilibiliPlayInfo", "pageURL": "https://www.bilibili.com/video/BV1yy411c7mE/", "json": playInfoJSON],
            for: tab.id
        )
        browser.handleTrackerMessage(
            ["type": "bilibiliPlayInfo", "pageURL": page, "json": "{\"code\":0}"],
            for: tab.id
        )
        browser.handleObservedBilibiliPlayInfo(
            body: Data("{\"code\":0}".utf8),
            urlString: Self.bilibiliAPIURL().absoluteString,
            for: tab.id
        )
        browser.handleObservedBilibiliPlayInfo(
            body: Data(playInfoJSON.utf8),
            urlString: "https://api.bilibili.com/x/web-interface/view?bvid=BV1xx411c7mD",
            for: tab.id
        )
        browser.handleObservedBilibiliPlayInfo(
            body: nextPlayInfo,
            urlString: Self.bilibiliAPIURL(bvid: "BV1yy411c7mE", extra: "&gaia_source=pre-load").absoluteString,
            for: tab.id
        )
        XCTAssertEqual(tab.observedPlayInfos.count, 1)
        XCTAssertTrue(tab.applicablePlayInfos(for: URL(string: page)!).isEmpty)
        XCTAssertTrue(tab.isLoadingWaveform)

        // The page's own __playinfo__ restarts the running yt-dlp analysis on the browser path.
        let start = Date()
        browser.handleTrackerMessage(["type": "bilibiliPlayInfo", "pageURL": page, "json": playInfoJSON], for: tab.id)
        XCTAssertEqual(tab.observedPlayInfos.count, 2)
        XCTAssertNotNil(tab.detectedMedia, "A play-info message is not a media report")

        let deadline = Date().addingTimeInterval(3.0)
        while deck.browserWaveformData == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(deck.browserWaveformData?.samples.count, 200)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "Did not wait for yt-dlp")
        XCTAssertEqual(log.urls, [audioURL])
        #if DEBUG
        XCTAssertEqual(tab.waveformDebugSource?.hasPrefix("WF: Bilibili"), true)
        #endif

        // SPA navigation (autoplay) to the preloaded video: the player asks for nothing new, and the
        // preload is used. (The address change alone may already start an analysis with the previous
        // media report; it takes the same path.)
        browser.handleAddressChange(nextPage, for: tab.id)
        XCTAssertNil(tab.waveformData)
        XCTAssertEqual(tab.observedPlayInfos.count, 2)
        XCTAssertEqual(tab.applicablePlayInfos(for: URL(string: nextPage)!).count, 1)
        reportMedia("blob:https://www.bilibili.com/2", duration: 3.0)
        let nextDeadline = Date().addingTimeInterval(3.0)
        while tab.waveformData == nil && Date() < nextDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(tab.waveformData?.samples.count, 200)
        XCTAssertEqual(log.urls.first, audioURL)
        XCTAssertEqual(Set(log.urls.dropFirst()), [nextAudioURL])
        XCTAssertEqual(log.all.last?.headers["Referer"], nextPage)
        XCTAssertEqual(probe.lock.withLock { probe.calls }, 1, "yt-dlp did not run again")
        #if DEBUG
        XCTAssertEqual(tab.waveformDebugSource?.hasPrefix("WF: Bilibili"), true)
        #endif

        // A new document starts over.
        browser.handleNavigationStart(for: tab.id)
        XCTAssertTrue(tab.observedPlayInfos.isEmpty)
    }
}

/// Page controller whose in-memory fetches are served by a test fetcher.
private final class BilibiliFetchingPageController: WebBrowserPageController {
    let fetcher: WebBrowserInMemoryFetcher

    init(fetcher: @escaping WebBrowserInMemoryFetcher) {
        self.fetcher = fetcher
    }

    func loadURLString(_ urlString: String) {}
    func goBack() {}
    func goForward() {}
    func reload() {}
    func stopLoading() {}
    func evaluateJavaScript(_ script: String) {}
    func setAudioMuted(_ muted: Bool) {}
    func updateMirrorSize(width: Int, height: Int) {}
    func close() {}

    func fetchInMemory(
        url: URL,
        pageOriginURL: URL?,
        headers: [String: String],
        maxBytes: Int
    ) async -> WebBrowserInMemoryFetchResponse? {
        await fetcher(url, headers, maxBytes)
    }
}
