import XCTest

/// Saved web video waveforms and cue state (vjdeck/app#45).
final class WebBrowserVideoStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebBrowserVideoStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeStore(maxWaveformFiles: Int = 300, maxCueFiles: Int = 2_000) -> WebBrowserVideoStore {
        WebBrowserVideoStore(directory: directory, maxWaveformFiles: maxWaveformFiles, maxCueFiles: maxCueFiles)
    }

    private func savedFiles(withSuffix suffix: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(suffix) }
    }

    private static func makeWaveform(duration: Double = 2.0, count: Int = 50) -> WaveformData {
        WaveformData(
            samples: (0..<count).map { Float($0) / Float(count) },
            bands: (0..<count).map { FrequencyBand(low: Float($0) * 0.01, mid: 0.5, high: -0.25) },
            sampleRate: Double(count) / duration,
            duration: duration
        )
    }

    // MARK: - Identity

    private static func storageKey(
        pageURL: URL,
        mediaSrc: String?,
        duration: Double,
        sourceCount: Int = 1
    ) -> String? {
        WebBrowserVideoIdentity(
            pageURL: pageURL, mediaSrc: mediaSrc, duration: duration, sourceCount: sourceCount
        )?.storageKey
    }

    func testYouTubeIdentityIgnoresHostStartTimePlaylistAndTracking() {
        let id = "dQw4w9WgXcQ"
        let addresses = [
            "https://www.youtube.com/watch?v=\(id)",
            "https://youtube.com/watch?v=\(id)&t=42s&list=PL123&index=3&pp=abc",
            "http://m.youtube.com/watch?feature=share&v=\(id)",
            "https://music.youtube.com/watch?v=\(id)&si=xyz",
            "https://www.youtube.com/shorts/\(id)",
            "https://www.youtube.com/embed/\(id)?start=10",
            "https://youtu.be/\(id)?si=share&t=5",
            "https://www.youtube.com/watch?v=\(id)#comments",
        ]
        let keys = Set(addresses.map {
            Self.storageKey(pageURL: URL(string: $0)!, mediaSrc: "blob:https://www.youtube.com/x", duration: 212.3)
        })
        XCTAssertEqual(keys, ["v1|youtube:\(id)||212"])

        let other = Self.storageKey(
            pageURL: URL(string: "https://www.youtube.com/watch?v=aaaaaaaaaaa")!, mediaSrc: nil, duration: 212.3
        )
        XCTAssertNotEqual(other, "v1|youtube:\(id)||212")
        // Not a video page, or not a valid ID: named like any other page.
        XCTAssertNil(WebBrowserVideoIdentity.youTubeVideoID(URL(string: "https://www.youtube.com/@channel")!))
        XCTAssertNil(WebBrowserVideoIdentity.youTubeVideoID(URL(string: "https://www.youtube.com/watch?v=short")!))
        XCTAssertNil(WebBrowserVideoIdentity.youTubeVideoID(URL(string: "https://notyoutube.com/watch?v=\(id)")!))
    }

    func testPageIdentityDropsTrackingAndStartTimeButKeepsVideoSelectingItems() {
        func page(_ string: String) -> String? {
            WebBrowserVideoIdentity.pageIdentity(URL(string: string)!)
        }
        XCTAssertEqual(
            page("https://www.bilibili.com/video/BV1xx?p=2&spm_id_from=333&vd_source=abc&t=30#reply"),
            "bilibili.com/video/BV1xx?p=2"
        )
        XCTAssertNotEqual(page("https://www.bilibili.com/video/BV1xx?p=2"), page("https://www.bilibili.com/video/BV1xx"))
        XCTAssertEqual(page("http://example.com/v?b=2&a=1&utm_source=x"), page("https://EXAMPLE.com/v?a=1&b=2"))
        XCTAssertEqual(page("https://example.com:8443/v"), "example.com:8443/v")
        XCTAssertNil(page("file:///Users/me/video.html"))
        XCTAssertNil(page("about:blank"))
    }

    func testKeyUsesDirectMediaPathAndRoundedDuration() {
        let pageURL = URL(string: "https://example.com/watch")!
        let signedA = Self.storageKey(
            pageURL: pageURL, mediaSrc: "https://cdn.example.com/v/clip.mp4?token=aaa&expires=1", duration: 30.2
        )
        let signedB = Self.storageKey(
            pageURL: pageURL, mediaSrc: "https://cdn.example.com/v/clip.mp4?token=bbb&expires=2#t=3", duration: 29.6
        )
        XCTAssertEqual(signedA, "v1|example.com/watch|cdn.example.com/v/clip.mp4|30")
        XCTAssertEqual(signedA, signedB)
        XCTAssertNotEqual(
            signedA,
            Self.storageKey(pageURL: pageURL, mediaSrc: "https://cdn.example.com/v/other.mp4", duration: 30)
        )
        // Blob sources change on every load, so only the page and duration name them.
        XCTAssertEqual(
            Self.storageKey(pageURL: pageURL, mediaSrc: "blob:https://example.com/123", duration: 30),
            Self.storageKey(pageURL: pageURL, mediaSrc: "blob:https://example.com/456", duration: 30)
        )
        XCTAssertNotEqual(
            Self.storageKey(pageURL: pageURL, mediaSrc: nil, duration: 30),
            Self.storageKey(pageURL: pageURL, mediaSrc: nil, duration: 45)
        )
        XCTAssertNil(Self.storageKey(pageURL: pageURL, mediaSrc: nil, duration: 0))
        XCTAssertNil(Self.storageKey(pageURL: pageURL, mediaSrc: nil, duration: .infinity))
        XCTAssertNil(Self.storageKey(pageURL: pageURL, mediaSrc: nil, duration: .nan))
    }

    func testYouTubePlaylistAndStreamEmbedsAreNotVideoIDs() {
        for address in [
            "https://www.youtube.com/embed/videoseries?list=PLabc",
            "https://www.youtube-nocookie.com/embed/videoseries?list=PLxyz",
            "https://www.youtube.com/embed/live_stream?channel=UC123",
        ] {
            XCTAssertNil(WebBrowserVideoIdentity.youTubeVideoID(URL(string: address)!), address)
        }
        // Named by the page with its playlist instead, so two playlists stay apart.
        XCTAssertNotEqual(
            Self.storageKey(
                pageURL: URL(string: "https://www.youtube.com/embed/videoseries?list=PLa")!, mediaSrc: nil, duration: 212
            ),
            Self.storageKey(
                pageURL: URL(string: "https://www.youtube.com/embed/videoseries?list=PLb")!, mediaSrc: nil, duration: 212
            )
        )
    }

    func testPagesWithSeveralBlobVideosAreNotNamed() {
        let feed = URL(string: "https://example.com/feed")!
        XCTAssertNotNil(WebBrowserVideoIdentity(pageURL: feed, mediaSrc: "blob:https://example.com/1", duration: 30))
        XCTAssertNil(WebBrowserVideoIdentity(
            pageURL: feed, mediaSrc: "blob:https://example.com/1", duration: 30, sourceCount: 2
        ))
        // A direct file address or a YouTube video ID still tells the videos apart.
        XCTAssertNotNil(WebBrowserVideoIdentity(
            pageURL: feed, mediaSrc: "https://cdn.example.com/a.mp4", duration: 30, sourceCount: 2
        ))
        XCTAssertNotNil(WebBrowserVideoIdentity(
            pageURL: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!,
            mediaSrc: "blob:https://www.youtube.com/1", duration: 30, sourceCount: 3
        ))
    }

    func testLengthsNearAHalfSecondAlsoLookUpTheOtherRounding() throws {
        let pageURL = URL(string: "https://example.com/clip")!
        let below = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 212.47))
        let above = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 212.52))
        XCTAssertEqual(below.lookupKeys.prefix(2), ["v1|example.com/clip||212", "v1|example.com/clip||213"])
        XCTAssertEqual(above.lookupKeys.prefix(2), ["v1|example.com/clip||213", "v1|example.com/clip||212"])
        XCTAssertTrue(below.isSameVideo(as: above))
        XCTAssertFalse(below.isSameVideo(as: try XCTUnwrap(
            WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 230)
        )))

        let store = makeStore()
        store.saveCues(WebBrowserVideoStore.Cues(duration: 212.52, markers: [0.4]), forKey: above.storageKey)
        store.waitForPendingWrites()
        let found = try XCTUnwrap(makeStore().cues(forKeys: below.lookupKeys, duration: 212.47))
        XCTAssertEqual(found.key, above.storageKey)
        XCTAssertEqual(found.cues.markers, [0.4])
    }

    func testLookupCoversEveryLengthWithinTheTolerance() throws {
        let pageURL = URL(string: "https://example.com/clip")!
        let saved = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 100.1))
        let reopened = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 101.2))
        XCTAssertTrue(reopened.isSameVideo(as: saved))
        XCTAssertTrue(reopened.lookupKeys.contains(saved.storageKey))
        // A clip under half a second is saved under length 0, and found there.
        let tiny = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 0.4))
        XCTAssertEqual(tiny.storageKey, "v1|example.com/clip||0")
        XCTAssertEqual(tiny.lookupKeys.first, tiny.storageKey)

        let store = makeStore()
        store.saveCues(WebBrowserVideoStore.Cues(duration: 100.1, markers: [0.4]), forKey: saved.storageKey)
        store.waitForPendingWrites()
        XCTAssertEqual(makeStore().cues(forKeys: reopened.lookupKeys, duration: 101.2)?.key, saved.storageKey)
    }

    func testDirectMediaKeepsContentQueryButNotSigning() {
        let pageURL = URL(string: "https://example.com/gallery")!
        func key(_ media: String) -> String? {
            Self.storageKey(pageURL: pageURL, mediaSrc: media, duration: 30)
        }
        XCTAssertNotEqual(key("https://cdn.example.com/play?asset=123"), key("https://cdn.example.com/play?asset=456"))
        XCTAssertEqual(
            key("https://cdn.example.com/play?asset=123&token=a&expires=1&X-Amz-Signature=x"),
            key("https://cdn.example.com/play?Expires=2&asset=123&token=b")
        )
        XCTAssertEqual(key("https://cdn.example.com/play?asset=123&Expires=2"), "v1|example.com/gallery|cdn.example.com/play?asset=123|30")
        // Items that may pick a clip are kept.
        XCTAssertNotEqual(key("https://cdn.example.com/clip?start=0&end=30"), key("https://cdn.example.com/clip?start=30&end=60"))
    }

    // MARK: - Store

    func testWaveformRoundTripsExactlyAndChecksDuration() throws {
        let waveform = Self.makeWaveform(count: 5_000)
        let encoded = try XCTUnwrap(WebBrowserVideoStore.encodeWaveform(waveform))
        XCTAssertEqual(WebBrowserVideoStore.decodeWaveform(encoded), waveform)
        // Raw Float32: well under the JSON the file cache writes.
        let json = try JSONEncoder().encode(waveform)
        XCTAssertLessThan(encoded.count, 90_000)
        XCTAssertLessThan(encoded.count, json.count / 2)
        XCTAssertNil(WebBrowserVideoStore.decodeWaveform(Data("not a plist".utf8)))

        let store = makeStore()
        store.saveWaveform(waveform, forKey: "v1|example.com/a||2")
        store.waitForPendingWrites()
        XCTAssertEqual(store.waveform(forKeys: ["v1|example.com/a||2"], duration: 2.4), waveform)
        XCTAssertNil(store.waveform(forKeys: ["v1|example.com/a||2"], duration: 60))
        XCTAssertNil(store.waveform(forKeys: ["v1|example.com/b||2"], duration: 2))

        // Files are named by a hash: no address is written to disk.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        XCTAssertEqual(names.count, 1)
        XCTAssertFalse(names[0].contains("example"))
        XCTAssertEqual(makeStore().waveform(forKeys: ["v1|example.com/a||2"], duration: 2), waveform)
    }

    func testCuesPersistAcrossStoresAndEmptyCuesRemoveTheFile() throws {
        let store = makeStore()
        let key = "v1|youtube:dQw4w9WgXcQ||212"
        XCTAssertNil(store.cues(forKeys: [key], duration: 212)?.cues)

        let range = try XCTUnwrap(PlaybackRange(start: 0.1, end: 0.9))
        let cues = WebBrowserVideoStore.Cues(
            duration: 212,
            cuePointSeconds: 12.5,
            hotCues: [0.25, nil, 0.5],
            markers: [0.3, 0.6],
            playbackRange: range
        )
        store.saveCues(cues, forKey: key)
        XCTAssertEqual(store.cues(forKeys: [key], duration: 212)?.cues, cues)
        store.waitForPendingWrites()
        XCTAssertEqual(savedFiles(withSuffix: ".cues.json").count, 1)

        let relaunched = makeStore()
        let restored = try XCTUnwrap(relaunched.cues(forKeys: [key], duration: 212.4)?.cues)
        XCTAssertEqual(restored, cues)
        XCTAssertEqual(restored.hotCues.count, HotCueSlots.count)
        // Another video under the same name (a different length) gets nothing.
        XCTAssertNil(relaunched.cues(forKeys: [key], duration: 400)?.cues)

        relaunched.saveCues(WebBrowserVideoStore.Cues(duration: 212), forKey: key)
        relaunched.waitForPendingWrites()
        XCTAssertTrue(savedFiles(withSuffix: ".cues.json").isEmpty)
        XCTAssertNil(makeStore().cues(forKeys: [key], duration: 212)?.cues)
    }

    func testRemoveAllDropsFilesAndRemembersNothing() {
        let store = makeStore()
        store.saveWaveform(Self.makeWaveform(), forKey: "a")
        store.saveCues(WebBrowserVideoStore.Cues(duration: 2, markers: [0.5]), forKey: "a")
        store.waitForPendingWrites()
        XCTAssertGreaterThan(store.allocatedSize(), 0)

        store.removeAll()
        // Ordered after the removal, so a read right after the clear sees nothing.
        XCTAssertNil(store.cues(forKeys: ["a"], duration: 2)?.cues)
        XCTAssertNil(store.waveform(forKeys: ["a"], duration: 2))
        XCTAssertEqual(store.allocatedSize(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertTrue(store.didRemoveAll())

        // Saving again afterwards works.
        store.saveCues(WebBrowserVideoStore.Cues(duration: 2, markers: [0.25]), forKey: "a")
        store.waitForPendingWrites()
        XCTAssertEqual(makeStore().cues(forKeys: ["a"], duration: 2)?.cues.markers, [0.25])
    }

    func testSaveAfterClearGetsItsOwnBatch() throws {
        let store = makeStore()
        store.saveCues(WebBrowserVideoStore.Cues(duration: 2, markers: [0.1]), forKey: "a")
        store.removeAll()
        store.saveCues(WebBrowserVideoStore.Cues(duration: 2, markers: [0.9]), forKey: "b")
        // No explicit flush: the batch timer alone must write the save made after the clear.
        let deadline = Date().addingTimeInterval(3)
        while savedFiles(withSuffix: ".cues.json").isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(makeStore().cues(forKeys: ["b"], duration: 2)?.cues.markers, [0.9])
        XCTAssertNil(makeStore().cues(forKeys: ["a"], duration: 2))
    }

    func testPruneRemovesLeastRecentlyUsedFiles() throws {
        // An earlier session saved "a" and "b".
        let earlier = makeStore()
        let old = Date().addingTimeInterval(-3_600)
        for key in ["a", "b"] {
            earlier.saveWaveform(Self.makeWaveform(), forKey: key)
            earlier.saveCues(WebBrowserVideoStore.Cues(duration: 2, markers: [0.5]), forKey: key)
        }
        earlier.waitForPendingWrites()
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            try FileManager.default.setAttributes(
                [.modificationDate: old], ofItemAtPath: directory.appendingPathComponent(name).path
            )
        }
        // This session opens "a", so "b" is the oldest when "c" arrives.
        let store = makeStore(maxWaveformFiles: 2, maxCueFiles: 2)
        XCTAssertNotNil(store.waveform(forKeys: ["a"], duration: 2))
        XCTAssertNotNil(store.cues(forKeys: ["a"], duration: 2)?.cues)
        // A second read comes from RAM.
        XCTAssertNotNil(store.cues(forKeys: ["a"], duration: 2)?.cues)
        store.saveWaveform(Self.makeWaveform(), forKey: "c")
        store.saveCues(WebBrowserVideoStore.Cues(duration: 2, markers: [0.5]), forKey: "c")
        store.waitForPendingWrites()

        let reader = makeStore()
        XCTAssertNotNil(reader.waveform(forKeys: ["a"], duration: 2))
        XCTAssertNil(reader.waveform(forKeys: ["b"], duration: 2))
        XCTAssertNotNil(reader.waveform(forKeys: ["c"], duration: 2))
        XCTAssertNotNil(reader.cues(forKeys: ["a"], duration: 2)?.cues)
        XCTAssertNil(reader.cues(forKeys: ["b"], duration: 2)?.cues)
        XCTAssertNotNil(reader.cues(forKeys: ["c"], duration: 2)?.cues)
    }

    // MARK: - Service

    func testAnalyzedWaveformIsSavedAndReadByTheNextSessionUntilCleared() async throws {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: 2.0)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let pageURL = URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10")!
        let request = WebBrowserWaveformRequest(
            pageURL: pageURL,
            mediaSrc: "blob:https://www.youtube.com/first",
            browserDuration: 2.0,
            observedManifests: [],
            fetcher: nil,
            activeSourceID: 3
        )
        let result = await service.analyze(request)
        let analyzed = try XCTUnwrap(result)
        store.waitForPendingWrites()

        // A new session: another blob, source number and start time still find it.
        let relaunched = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 200, diskStore: store)
        let nextURL = URL(string: "https://youtu.be/dQw4w9WgXcQ")!
        XCTAssertNil(relaunched.cachedWaveform(pageURL: nextURL, mediaSrc: "blob:https://www.youtube.com/next", duration: 2.0))
        let stored = relaunched.storedWaveform(
            pageURL: nextURL, mediaSrc: "blob:https://www.youtube.com/next", duration: 2.0, activeSourceID: 1
        )
        XCTAssertEqual(stored, analyzed.waveform)
        // Kept in RAM from then on, without audio.
        XCTAssertEqual(
            relaunched.cachedWaveform(
                pageURL: nextURL, mediaSrc: "blob:https://www.youtube.com/next", duration: 2.0, activeSourceID: 1
            ),
            analyzed.waveform
        )
        XCTAssertNil(relaunched.cachedReferenceAudio(
            pageURL: nextURL, mediaSrc: "blob:https://www.youtube.com/next", duration: 2.0, activeSourceID: 1
        ))

        relaunched.clearSessionCache()
        XCTAssertNil(relaunched.storedWaveform(pageURL: nextURL, mediaSrc: nil, duration: 2.0))
        XCTAssertNil(service.storedWaveform(pageURL: pageURL, mediaSrc: nil, duration: 2.0))
    }

    func testPageAudioOfAPageWithSeveralVideosIsNotSaved() async {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: 2.0)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let pageURL = URL(string: "https://example.com/gallery")!
        let mediaSrc = "https://cdn.example.com/a.mp4"
        let request = WebBrowserWaveformRequest(
            pageURL: pageURL,
            mediaSrc: mediaSrc,
            browserDuration: 2.0,
            observedManifests: [],
            fetcher: nil,
            sourceCount: 2
        )
        let result = await service.analyze(request)
        XCTAssertEqual(result?.source, .ytDLPFallback)
        store.waitForPendingWrites()
        // yt-dlp read the page, which may have been another of its videos.
        XCTAssertTrue(savedFiles(withSuffix: ".waveform").isEmpty)
    }

    func testServiceWithoutStoreWritesNothing() async {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200)
        let request = WebBrowserWaveformRequest(
            pageURL: URL(string: "https://example.com/watch")!,
            mediaSrc: nil,
            browserDuration: 2.0,
            observedManifests: [],
            fetcher: nil
        )
        let result = await service.analyze(request)
        XCTAssertNotNil(result)
        XCTAssertNil(service.storedWaveform(pageURL: request.pageURL, mediaSrc: nil, duration: 2.0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    // MARK: - Tabs

    @MainActor
    private func report(
        _ browser: WebBrowserViewModel,
        tab: WebBrowserTab,
        duration: Double,
        isAdPlaying: Bool = false,
        sourceCount: Int = 1,
        mediaSrc: String? = nil
    ) {
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": false, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 1.0, "duration": duration, "isLive": false,
            "isAdPlaying": isAdPlaying, "count": sourceCount, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": mediaSrc ?? "blob:https://www.youtube.com/\(UUID().uuidString)"
        ], for: tab.id)
    }

    @MainActor
    func testTabRestoresCueStateWhenItsVideoComesBack() throws {
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        let browser = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, waveformService: service)
        let tab = browser.selectedTab
        let range = try XCTUnwrap(PlaybackRange(start: 0.2, end: 0.8))

        browser.handleAddressChange("https://www.youtube.com/watch?v=dQw4w9WgXcQ", for: tab.id)
        report(browser, tab: tab, duration: 212)
        tab.hotCues = [0.1, nil, 0.5, nil, nil, nil, nil, nil]
        tab.markers = [0.3]
        tab.setPlaybackRange(range)
        tab.cuePointSeconds = 42

        // Another video: the tab's state goes, and the first video's stays saved.
        browser.handleAddressChange("https://www.youtube.com/watch?v=aaaaaaaaaaa", for: tab.id)
        XCTAssertEqual(tab.hotCues, HotCueSlots.empty)
        report(browser, tab: tab, duration: 95)
        XCTAssertEqual(tab.hotCues, HotCueSlots.empty)
        XCTAssertTrue(tab.markers.isEmpty)
        XCTAssertNil(tab.playbackRange)
        tab.markers = [0.9]

        // Back to the first video (with a start time and playlist): its state returns.
        browser.handleAddressChange("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=30&list=PL1", for: tab.id)
        report(browser, tab: tab, duration: 212.2)
        XCTAssertEqual(tab.hotCues, [0.1, nil, 0.5, nil, nil, nil, nil, nil])
        XCTAssertEqual(tab.markers, [0.3])
        XCTAssertEqual(tab.playbackRange, range)
        XCTAssertEqual(tab.cuePointSeconds, 42)

        // A new session (new browser and store objects) restores it from disk too.
        store.waitForPendingWrites()
        let relaunchedService = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: makeStore())
        let relaunched = WebBrowserViewModel(
            captureService: WebBrowserCaptureService.shared, waveformService: relaunchedService
        )
        let newTab = relaunched.selectedTab
        relaunched.handleAddressChange("https://youtu.be/aaaaaaaaaaa", for: newTab.id)
        report(relaunched, tab: newTab, duration: 95)
        XCTAssertEqual(newTab.markers, [0.9])
    }

    @MainActor
    func testTabIgnoresAdsAndSavesNothingUntilEdited() {
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        let browser = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, waveformService: service)
        let tab = browser.selectedTab

        browser.handleAddressChange("https://www.youtube.com/watch?v=dQw4w9WgXcQ", for: tab.id)
        // An ad playing first is not the video: edits made then are not saved under any name.
        report(browser, tab: tab, duration: 15, isAdPlaying: true)
        tab.markers = [0.5]
        store.waitForPendingWrites()
        XCTAssertTrue(savedFiles(withSuffix: ".cues.json").isEmpty)

        report(browser, tab: tab, duration: 212)
        // The ad's edits are not the video's: naming it drops them, and writes nothing.
        XCTAssertTrue(tab.markers.isEmpty)
        store.waitForPendingWrites()
        XCTAssertTrue(savedFiles(withSuffix: ".cues.json").isEmpty)

        tab.markers = [0.7]
        store.waitForPendingWrites()
        XCTAssertEqual(savedFiles(withSuffix: ".cues.json").count, 1)
    }

    @MainActor
    func testSwitchingToAnotherVideoOnThePageNeverSavesTheFirstOnesCues() throws {
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        let browser = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, waveformService: service)
        let tab = browser.selectedTab
        let pageURL = URL(string: "https://example.com/gallery")!

        browser.handleAddressChange(pageURL.absoluteString, for: tab.id)
        report(browser, tab: tab, duration: 60)
        tab.hotCues = [0.5, nil, nil, nil, nil, nil, nil, nil]

        // Same address, another video (another source on the page): it starts empty.
        report(browser, tab: tab, duration: 90)
        XCTAssertEqual(tab.hotCues, HotCueSlots.empty)
        tab.markers = [0.2]
        store.waitForPendingWrites()
        let second = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 90))
        let saved = try XCTUnwrap(makeStore().cues(forKeys: second.lookupKeys, duration: 90))
        XCTAssertEqual(saved.cues.hotCues, HotCueSlots.empty)
        XCTAssertEqual(saved.cues.markers, [0.2])

        // Back to the first: its own state, and length jitter keeps it.
        report(browser, tab: tab, duration: 60.4)
        XCTAssertEqual(tab.hotCues, [0.5, nil, nil, nil, nil, nil, nil, nil])
        XCTAssertTrue(tab.markers.isEmpty)
        report(browser, tab: tab, duration: 61.2)
        XCTAssertEqual(tab.hotCues, [0.5, nil, nil, nil, nil, nil, nil, nil])
    }

    @MainActor
    func testAnAdNeitherClampsNorSavesTheVideosCuePoint() throws {
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        let browser = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, waveformService: service)
        let tab = browser.selectedTab

        browser.handleAddressChange("https://www.youtube.com/watch?v=dQw4w9WgXcQ", for: tab.id)
        report(browser, tab: tab, duration: 212)
        tab.cuePointSeconds = 42
        // A 15 s mid-roll ad.
        report(browser, tab: tab, duration: 15, isAdPlaying: true)
        XCTAssertEqual(tab.cuePointSeconds, 42)
        tab.markers = [0.5]
        report(browser, tab: tab, duration: 212)
        // Back in the video: the marker set during the ad goes, and later edits leave it out.
        XCTAssertTrue(tab.markers.isEmpty)
        XCTAssertEqual(tab.cuePointSeconds, 42)
        tab.hotCues = [0.3, nil, nil, nil, nil, nil, nil, nil]
        store.waitForPendingWrites()

        let identity = try XCTUnwrap(WebBrowserVideoIdentity(
            pageURL: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!, mediaSrc: nil, duration: 212
        ))
        let saved = try XCTUnwrap(makeStore().cues(forKeys: identity.lookupKeys, duration: 212))
        XCTAssertEqual(saved.cues.cuePointSeconds, 42)
        XCTAssertTrue(saved.cues.markers.isEmpty)
        XCTAssertEqual(saved.cues.hotCues, [0.3, nil, nil, nil, nil, nil, nil, nil])
    }

    @MainActor
    func testReportsOfTheOutgoingVideoDoNotNameTheNewPage() throws {
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        let browser = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, waveformService: service)
        let tab = browser.selectedTab
        let range = try XCTUnwrap(PlaybackRange(start: 0.5, end: 0.9))
        let nextIdentity = try XCTUnwrap(WebBrowserVideoIdentity(
            pageURL: URL(string: "https://www.youtube.com/watch?v=aaaaaaaaaaa")!, mediaSrc: nil, duration: 200
        ))
        store.saveCues(WebBrowserVideoStore.Cues(duration: 200, playbackRange: range), forKey: nextIdentity.storageKey)

        browser.handleAddressChange("https://www.youtube.com/watch?v=dQw4w9WgXcQ", for: tab.id)
        report(browser, tab: tab, duration: 200, mediaSrc: "blob:https://www.youtube.com/first")

        // The address moves on first; the player still reports the first video for a moment.
        browser.handleAddressChange("https://www.youtube.com/watch?v=aaaaaaaaaaa", for: tab.id)
        report(browser, tab: tab, duration: 200, mediaSrc: "blob:https://www.youtube.com/first")
        XCTAssertNil(tab.playbackRange)
        tab.markers = [0.3]

        // Then the next video's own report.
        report(browser, tab: tab, duration: 200, mediaSrc: "blob:https://www.youtube.com/second")
        XCTAssertEqual(tab.playbackRange, range)
        store.waitForPendingWrites()
        XCTAssertTrue(makeStore().cues(forKeys: nextIdentity.lookupKeys, duration: 200)?.cues.markers.isEmpty ?? false)
    }

    @MainActor
    func testCuesOfAVideoDoNotPassToTheNextThroughAnAmbiguousStretch() throws {
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        let browser = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, waveformService: service)
        let tab = browser.selectedTab
        let pageURL = URL(string: "https://example.com/feed")!

        browser.handleAddressChange(pageURL.absoluteString, for: tab.id)
        report(browser, tab: tab, duration: 60)
        tab.hotCues = [0.5, nil, nil, nil, nil, nil, nil, nil]
        // A second video appears and becomes active, then the first goes away.
        report(browser, tab: tab, duration: 90, sourceCount: 2)
        report(browser, tab: tab, duration: 90)
        XCTAssertEqual(tab.hotCues, HotCueSlots.empty)
        tab.markers = [0.2]
        store.waitForPendingWrites()

        let second = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 90))
        XCTAssertEqual(makeStore().cues(forKeys: second.lookupKeys, duration: 90)?.cues.hotCues, HotCueSlots.empty)
        let first = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 60))
        XCTAssertEqual(
            makeStore().cues(forKeys: first.lookupKeys, duration: 60)?.cues.hotCues,
            [0.5, nil, nil, nil, nil, nil, nil, nil]
        )
    }

    @MainActor
    func testEditsWhileTheVideoCannotBeNamedAreNotSavedAsItsOwn() throws {
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        let browser = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, waveformService: service)
        let tab = browser.selectedTab
        let pageURL = URL(string: "https://example.com/feed")!

        browser.handleAddressChange(pageURL.absoluteString, for: tab.id)
        report(browser, tab: tab, duration: 60)
        tab.hotCues = [0.5, nil, nil, nil, nil, nil, nil, nil]
        // Another blob video is briefly the active one among two: edits then are not this video's.
        report(browser, tab: tab, duration: 45, sourceCount: 2)
        tab.markers = [0.9]
        report(browser, tab: tab, duration: 60)
        XCTAssertTrue(tab.markers.isEmpty)
        XCTAssertEqual(tab.hotCues, [0.5, nil, nil, nil, nil, nil, nil, nil])
        tab.cuePointSeconds = 10
        store.waitForPendingWrites()

        let first = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: nil, duration: 60))
        let saved = try XCTUnwrap(makeStore().cues(forKeys: first.lookupKeys, duration: 60)?.cues)
        XCTAssertTrue(saved.markers.isEmpty)
        XCTAssertEqual(saved.cuePointSeconds, 10)
    }

    @MainActor
    func testOutgoingVideoReportsShowNoSavedWaveformOfTheNextPage() async throws {
        let store = makeStore()
        let nextWaveform = Self.makeWaveform(duration: 30, count: 120)
        let next = try XCTUnwrap(WebBrowserVideoIdentity(
            pageURL: URL(string: "https://www.youtube.com/watch?v=aaaaaaaaaaa")!, mediaSrc: nil, duration: 30
        ))
        store.saveWaveform(nextWaveform, forKey: next.storageKey)
        store.waitForPendingWrites()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 120, diskStore: store)
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[95] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 95)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange("https://www.youtube.com/watch?v=dQw4w9WgXcQ", for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(browser, tab: tab, duration: 30, mediaSrc: "blob:https://www.youtube.com/first")
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(tab.analysis.waveformData)

        // The address moves on while the first video still plays.
        browser.handleAddressChange("https://www.youtube.com/watch?v=aaaaaaaaaaa", for: tab.id)
        report(browser, tab: tab, duration: 30, mediaSrc: "blob:https://www.youtube.com/first")
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(tab.analysis.waveformData)

        report(browser, tab: tab, duration: 30, mediaSrc: "blob:https://www.youtube.com/second")
        let deadline = Date().addingTimeInterval(3)
        while tab.analysis.waveformData == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(tab.analysis.waveformData, nextWaveform)
    }

    @MainActor
    func testClearingTheCacheForgetsSavedCues() {
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        let browser = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, waveformService: service)
        let tab = browser.selectedTab

        browser.handleAddressChange("https://example.com/clip", for: tab.id)
        report(browser, tab: tab, duration: 30)
        tab.markers = [0.5]
        tab.hotCues = [0.1, nil, nil, nil, nil, nil, nil, nil]
        service.clearSessionCache()
        // The open tab drops its copy too, so the next edit cannot write the old cues back.
        XCTAssertTrue(tab.markers.isEmpty)
        XCTAssertEqual(tab.hotCues, HotCueSlots.empty)
        store.waitForPendingWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        // A paused video sends no report: the first edit is saved anyway.
        tab.markers = [0.8]
        store.waitForPendingWrites()
        let identity = WebBrowserVideoIdentity(
            pageURL: URL(string: "https://example.com/clip")!, mediaSrc: nil, duration: 30
        )!
        let saved = makeStore().cues(forKeys: identity.lookupKeys, duration: 30)?.cues
        XCTAssertEqual(saved?.markers, [0.8])
        XCTAssertEqual(saved?.hotCues, HotCueSlots.empty)
    }

    @MainActor
    func testRoutedTabShowsSavedWaveformWhileAudioIsFetchedAgain() async throws {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: 2.0)
        let store = makeStore()
        let waveform = Self.makeWaveform(duration: 2.0, count: 200)
        let key = try XCTUnwrap(Self.storageKey(
            pageURL: URL(string: "https://example.com/clip")!, mediaSrc: nil, duration: 2.0
        ))
        store.saveWaveform(waveform, forKey: key)
        store.waitForPendingWrites()

        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var isOpen = false
            var calls = 0
        }
        let gate = Gate()
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                gate.lock.withLock { gate.calls += 1 }
                while !gate.lock.withLock({ gate.isOpen }) {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return wav
            },
            targetSampleCount: 200,
            diskStore: store
        )
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[96] = deck
        defer {
            gate.lock.withLock { gate.isOpen = true }
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 96)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange("https://example.com/clip", for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 0.5, "duration": 2.0, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://example.com/1"
        ], for: tab.id)

        // The saved waveform shows before the audio arrives.
        let deadline = Date().addingTimeInterval(3.0)
        while tab.analysis.waveformData == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(tab.analysis.waveformData, waveform)
        XCTAssertFalse(tab.analysis.isLoadingWaveform)
        XCTAssertNil(tab.analysis.referenceAudio)

        // The audio for Auto Sync is still fetched, and the fresh waveform replaces the saved one.
        gate.lock.withLock { gate.isOpen = true }
        let audioDeadline = Date().addingTimeInterval(3.0)
        while tab.analysis.referenceAudio == nil && Date() < audioDeadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(tab.analysis.referenceAudio)
        XCTAssertEqual(gate.lock.withLock { gate.calls }, 1)
        XCTAssertNotEqual(tab.analysis.waveformData, waveform)
    }
}
