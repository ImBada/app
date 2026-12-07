import CommonCrypto
import XCTest

extension WebBrowserWaveformTests {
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
}
