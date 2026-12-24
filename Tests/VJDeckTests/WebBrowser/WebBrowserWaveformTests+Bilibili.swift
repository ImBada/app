import CommonCrypto
import XCTest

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
        XCTAssertTrue(tab.analysis.isLoadingWaveform)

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
        XCTAssertEqual(tab.analysis.observedPlayInfos.count, 1)
        XCTAssertTrue(tab.analysis.applicablePlayInfos(for: URL(string: page)!).isEmpty)
        XCTAssertTrue(tab.analysis.isLoadingWaveform)

        // The page's own __playinfo__ restarts the running yt-dlp analysis on the browser path.
        let start = Date()
        browser.handleTrackerMessage(["type": "bilibiliPlayInfo", "pageURL": page, "json": playInfoJSON], for: tab.id)
        XCTAssertEqual(tab.analysis.observedPlayInfos.count, 2)
        XCTAssertNotNil(tab.detectedMedia, "A play-info message is not a media report")

        let deadline = Date().addingTimeInterval(3.0)
        while deck.webSound.waveformData == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(deck.webSound.waveformData?.samples.count, 200)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "Did not wait for yt-dlp")
        XCTAssertEqual(log.urls, [audioURL])
        #if DEBUG
        XCTAssertEqual(tab.analysis.waveformDebugSource?.hasPrefix("WF: Bilibili"), true)
        #endif

        // SPA navigation (autoplay) to the preloaded video: the player asks for nothing new, and the
        // preload is used. (The address change alone may already start an analysis with the previous
        // media report; it takes the same path.)
        browser.handleAddressChange(nextPage, for: tab.id)
        XCTAssertNil(tab.analysis.waveformData)
        XCTAssertEqual(tab.analysis.observedPlayInfos.count, 2)
        XCTAssertEqual(tab.analysis.applicablePlayInfos(for: URL(string: nextPage)!).count, 1)
        reportMedia("blob:https://www.bilibili.com/2", duration: 3.0)
        let nextDeadline = Date().addingTimeInterval(3.0)
        while tab.analysis.waveformData == nil && Date() < nextDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(tab.analysis.waveformData?.samples.count, 200)
        XCTAssertEqual(log.urls.first, audioURL)
        XCTAssertEqual(Set(log.urls.dropFirst()), [nextAudioURL])
        XCTAssertEqual(log.all.last?.headers["Referer"], nextPage)
        XCTAssertEqual(probe.lock.withLock { probe.calls }, 1, "yt-dlp did not run again")
        #if DEBUG
        XCTAssertEqual(tab.analysis.waveformDebugSource?.hasPrefix("WF: Bilibili"), true)
        #endif

        // A new document starts over.
        browser.handleNavigationStart(for: tab.id)
        XCTAssertTrue(tab.analysis.observedPlayInfos.isEmpty)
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
