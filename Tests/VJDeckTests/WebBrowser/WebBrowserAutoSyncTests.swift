import CoreMedia
import XCTest

/// Auto Sync on a Deck routed to a Web Browser tab: the waveform analysis keeps the decoded audio
/// as the sync reference, Auto Sync's rate drives the tab without moving its fader, and drift is
/// measured against the page's exact time rather than the Deck's smoothed clock.
@MainActor
final class WebBrowserAutoSyncTests: XCTestCase {
    private let capture = WebBrowserCaptureService.shared
    private var browser: WebBrowserViewModel!
    private var tab: WebBrowserTab!
    private var page: SyncRecordingPageController!
    private var deck: PlayerViewModel!

    override func setUp() async throws {
        browser = WebBrowserViewModel(captureService: capture)
        tab = browser.selectedTab
        page = SyncRecordingPageController()
        tab.pageController = page
        deck = PlayerViewModel()
    }

    override func tearDown() async throws {
        deck.cleanup()
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        deck = nil
        page = nil
        tab = nil
        browser = nil
    }

    private func report(
        playing: Bool,
        time: Double,
        duration: Double = 180,
        rate: Double = 1.0,
        precise: (time: Double, wallTime: Double, advancing: Bool)? = nil,
        seekSerial: Int = 0
    ) {
        var message: [String: Any] = [
            "found": true, "mode": "video", "sourceWidth": 1920, "sourceHeight": 1080,
            "isPlaying": playing, "isMuted": false, "volume": tab.volume, "isLooping": tab.isLooping,
            "playbackRate": rate, "currentTime": time, "duration": duration, "isLive": false,
            "count": 1, "activeIndex": 0, "corsBlocked": false,
        ]
        if let precise {
            message["preciseTime"] = precise.time
            message["clockWallMs"] = precise.wallTime * 1000
            message["clockAdvancing"] = precise.advancing
            message["seekSerial"] = seekSerial
        }
        browser.handleTrackerMessage(message, for: tab.id)
        settle()
    }

    /// The link reads the tab on the main queue's next turn.
    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    private func rateScripts() -> [String] {
        page.scripts.filter { $0.contains("__vjdeckSetPlaybackRate") }
    }

    // MARK: - Reference audio

    func testAnalysisKeepsDecodedAudioAndCachesItForRecentVideosOnly() async {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: 2.0)
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
        }
        let fetches = Counter()
        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                fetches.lock.withLock { fetches.count += 1 }
                return wav
            },
            targetSampleCount: 200
        )
        func request(_ page: Int) -> WebBrowserWaveformRequest {
            WebBrowserWaveformRequest(
                pageURL: URL(string: "https://video.example.com/watch?v=\(page)")!,
                mediaSrc: "blob:https://video.example.com/\(page)",
                browserDuration: 2.0,
                observedManifests: [],
                fetcher: nil
            )
        }

        let first = await service.analyze(request(1))
        let audio = first?.referenceAudio
        XCTAssertNotNil(audio)
        XCTAssertEqual(audio?.duration ?? 0, 2.0, accuracy: 0.05)

        let cached = await service.analyze(request(1))
        XCTAssertEqual(cached?.source, .cache)
        XCTAssertTrue(cached?.referenceAudio === audio)
        XCTAssertEqual(fetches.lock.withLock { fetches.count }, 1)

        // Two newer videos push the first one's audio out; its waveform stays cached.
        _ = await service.analyze(request(2))
        _ = await service.analyze(request(3))
        let pageURL = URL(string: "https://video.example.com/watch?v=1")!
        let mediaSrc = "blob:https://video.example.com/1"
        XCTAssertNotNil(service.cachedWaveform(pageURL: pageURL, mediaSrc: mediaSrc, duration: 2.0))
        XCTAssertNil(service.cachedReferenceAudio(pageURL: pageURL, mediaSrc: mediaSrc, duration: 2.0))

        // Analyzing it again fetches the audio for Auto Sync instead of answering from the cache.
        let again = await service.analyze(request(1))
        XCTAssertEqual(again?.source, .ytDLPFallback)
        XCTAssertNotNil(again?.referenceAudio)
        XCTAssertEqual(fetches.lock.withLock { fetches.count }, 4)

        service.clearSessionCache()
        XCTAssertNil(service.cachedReferenceAudio(pageURL: pageURL, mediaSrc: mediaSrc, duration: 2.0))
    }

    func testRoutedTabRegistersItsAudioForAutoSyncUntilTheDeckLetsGo() async {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200)
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        // Only a tab routed to a registered Deck is analyzed.
        PlaylistViewModel.shared.activeDecks[97] = deck
        defer { PlaylistViewModel.shared.activeDecks.removeValue(forKey: 97) }

        browser.handleAddressChange("https://video.example.com/watch?v=7", for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        XCTAssertFalse(deck.canAutoSync, "nothing to match against before the audio is decoded")
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 0.5, "duration": 2.0, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://video.example.com/7"
        ], for: tab.id)

        let deadline = Date().addingTimeInterval(3.0)
        while deck.browserSyncAudioURL == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard let url = deck.browserSyncAudioURL else {
            return XCTFail("the decoded audio never reached the Deck")
        }
        XCTAssertTrue(AudioUtils.isSyntheticPCMURL(url))
        XCTAssertTrue(deck.canAutoSync)
        let samples = await AudioUtils.extractPCM(from: url)
        XCTAssertEqual(samples?.count, tab.referenceAudio?.samples.count)

        deck.disconnectBrowserInput()
        XCTAssertNil(deck.browserSyncAudioURL)
        // The tab lets go of its copy too once no Deck shows it.
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 0.8, "duration": 2.0, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://video.example.com/7"
        ], for: tab.id)
        XCTAssertNil(tab.referenceAudio)
        XCTAssertNotNil(tab.waveformData)
        let released = await AudioUtils.extractPCM(from: url)
        XCTAssertNil(released, "the Deck's copy of the audio is dropped with the link")
    }

    // MARK: - Rate

    func testAutoSyncRateDrivesTheVideoAndLeavesTheFaderRate() {
        tab.setPlaybackRate(1.1)
        page.scripts.removeAll()

        tab.setAutoSyncRate(1.012)
        XCTAssertEqual(tab.effectivePlaybackRate, 1.012, accuracy: 0.0001)
        XCTAssertEqual(tab.playbackRate, 1.1, accuracy: 0.0001)
        XCTAssertEqual(rateScripts().last, "window.__vjdeckSetPlaybackRate && window.__vjdeckSetPlaybackRate(1.012);")
        XCTAssertFalse(tab.shouldAcceptTelemetryRate(nowNs: .max), "the page's rate is Auto Sync's, not the fader's")

        // Moving the fader during sync only stores the new rate.
        page.scripts.removeAll()
        tab.setPlaybackRate(1.2)
        XCTAssertEqual(tab.playbackRate, 1.2, accuracy: 0.0001)
        XCTAssertTrue(rateScripts().isEmpty)

        // A held nudge still wins, and its release returns to Auto Sync's rate.
        tab.beginSpeedNudge(1.5)
        XCTAssertEqual(tab.effectivePlaybackRate, 1.5, accuracy: 0.0001)
        page.scripts.removeAll()
        tab.setAutoSyncRate(1.02)
        XCTAssertTrue(rateScripts().isEmpty)
        tab.endSpeedNudge()
        XCTAssertEqual(rateScripts().last, "window.__vjdeckSetPlaybackRate && window.__vjdeckSetPlaybackRate(1.02);")

        tab.setAutoSyncRate(nil)
        XCTAssertEqual(tab.effectivePlaybackRate, 1.2, accuracy: 0.0001)
        XCTAssertEqual(rateScripts().last, "window.__vjdeckSetPlaybackRate && window.__vjdeckSetPlaybackRate(1.2);")
    }

    func testDeckSyncRateControlGoesToTheRoutedTab() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 30, rate: 1.1)
        XCTAssertEqual(deck.basePlaybackRate, 1.1, accuracy: 0.0001)

        deck.beginSyncRateControl()
        XCTAssertEqual(tab.autoSyncRate ?? 0, 1.0, accuracy: 0.0001)
        deck.setSyncPlaybackRate(1.015)
        settle()
        XCTAssertEqual(tab.autoSyncRate ?? 0, 1.015, accuracy: 0.0001)
        XCTAssertEqual(deck.currentRate, 1.015, accuracy: 0.0001)
        XCTAssertEqual(deck.basePlaybackRate, 1.1, accuracy: 0.0001)

        // The page reports the synced rate back; it must not become the fader's.
        report(playing: true, time: 31, rate: 1.015)
        XCTAssertEqual(tab.playbackRate, 1.1, accuracy: 0.0001)
        XCTAssertEqual(deck.basePlaybackRate, 1.1, accuracy: 0.0001)

        deck.endSyncRateControl()
        settle()
        XCTAssertNil(tab.autoSyncRate)
        XCTAssertEqual(deck.currentRate, 1.1, accuracy: 0.0001)

        // Unrouting mid-sync hands the rate back too.
        deck.beginSyncRateControl()
        deck.setSyncPlaybackRate(0.99)
        deck.disconnectBrowserInput()
        XCTAssertNil(tab.autoSyncRate)
    }

    // MARK: - Clock

    func testClockSampleExtrapolatesOnlyWhileAdvancingAndForALimitedTime() {
        let sample = WebBrowserPlaybackClockSample(mediaTime: 10, wallTime: 100, rate: 1.5, isAdvancing: true)
        XCTAssertEqual(sample.mediaTime(atWallTime: 100.2, maxExtrapolation: 0.6), 10.3, accuracy: 1e-9)
        XCTAssertEqual(sample.mediaTime(atWallTime: 105, maxExtrapolation: 0.6), 10.9, accuracy: 1e-9)
        XCTAssertEqual(sample.mediaTime(atWallTime: 99, maxExtrapolation: 0.6), 10, accuracy: 1e-9)

        let held = WebBrowserPlaybackClockSample(mediaTime: 10, wallTime: 100, rate: 1, isAdvancing: false)
        XCTAssertEqual(held.mediaTime(atWallTime: 100.5, maxExtrapolation: 0.6), 10, accuracy: 1e-9)
    }

    func testAutoSyncMeasuresAgainstThePagesExactTime() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        let now = Date().timeIntervalSince1970
        // The rounded report says 30.0; the page read 30.042 a tenth of a second ago.
        report(playing: true, time: 30.0, precise: (30.042, now - 0.1, true))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 30.142, accuracy: 0.03)

        // Paused (or seeking, or starved): the exact time holds.
        report(playing: false, time: 31.0, precise: (31.007, now - 0.3, false))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 31.007, accuracy: 0.0001)

    }

    func testAutoSyncSeekHoldsTheClockAtTheTargetUntilThePageCatchesUp() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 30.0, precise: (30.0, Date().timeIntervalSince1970, true))
        page.scripts.removeAll()

        XCTAssertTrue(deck.autoSyncSeek(to: CMTime(seconds: 75.25, preferredTimescale: 600)))
        XCTAssertEqual(page.scripts.last, "window.__vjdeckSeek && window.__vjdeckSeek(75.25, 1);")
        XCTAssertEqual(deck.autoSyncPlaybackTime, 75.25, accuracy: 0.0001)

        // A report sent before the seek ran is set aside.
        report(playing: true, time: 30.2, precise: (30.2, Date().timeIntervalSince1970, true))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 75.25, accuracy: 0.0001)

        // The page playing from the target takes over.
        let now = Date().timeIntervalSince1970
        report(playing: true, time: 75.3, precise: (75.31, now, true), seekSerial: 1)
        XCTAssertEqual(deck.autoSyncPlaybackTime, 75.31, accuracy: 0.03)
    }

    func testReportFromBeforeANearbySeekIsSetAside() {
        // Auto Sync seeks from 0.5 s of drift: the old time is close to the target, which the
        // rounded time's check (within 1.2 s) would let through.
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 10.0, precise: (10.0, Date().timeIntervalSince1970, true))
        XCTAssertTrue(deck.autoSyncSeek(to: CMTime(seconds: 10.8, preferredTimescale: 600)))

        report(playing: true, time: 10.1, precise: (10.05, Date().timeIntervalSince1970, true))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 10.8, accuracy: 0.0001)
    }

    func testSeekThePageNeverRanStopsHoldingSamplesBackAfterAMoment() {
        let start = DispatchTime.now().uptimeNanoseconds
        tab.detectedMedia = WebBrowserDetectedMedia(
            sourceMode: .video, sourceWidth: 1920, sourceHeight: 1080, isPlaying: true,
            isMuted: false, volume: 1, isLooping: true, playbackRate: 1, currentTime: 5,
            duration: 180, isLiveStream: false, isAdPlaying: false, sourceCount: 1,
            activeIndex: 0, isCORSBlocked: false
        )
        tab.seek(to: 60)
        let sample = WebBrowserPlaybackClockSample(mediaTime: 5.2, wallTime: 1, rate: 1, isAdvancing: true)

        tab.recordPlaybackClockSample(sample, seekSerial: 0, nowNs: start + 1_000_000_000)
        XCTAssertEqual(tab.playbackClockSample?.mediaTime, 60)

        tab.recordPlaybackClockSample(sample, seekSerial: nil, nowNs: start + 2_000_000_000)
        XCTAssertEqual(tab.playbackClockSample?.mediaTime, 5.2)
    }

    func testExactClockDoesNotRunPastThePlaybackRangeEnd() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        tab.setPlaybackRange(PlaybackRange(start: 0.1, end: 0.2))  // 18–36 s
        report(playing: true, time: 35.9, precise: (35.95, Date().timeIntervalSince1970 - 0.5, true))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 36, accuracy: 0.0001)
    }

    func testReportWithoutExactTimeKeepsTheLastOne() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: false, time: 31.0, precise: (31.007, Date().timeIntervalSince1970, false))
        // A held candidate reports its old rounded time without an exact one.
        report(playing: false, time: 31.0)
        XCTAssertEqual(deck.autoSyncPlaybackTime, 31.007, accuracy: 0.0001)

        browser.handleTrackerMessage(["found": false], for: tab.id)
        XCTAssertNil(tab.playbackClockSample)
    }

    func testAutoSyncSeekNeedsASeekableVideo() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 3, duration: 0)
        XCTAssertFalse(deck.autoSyncSeek(to: CMTime(seconds: 1, preferredTimescale: 600)))
        XCTAssertFalse(deck.canAutoSync)
    }
}

private final class SyncRecordingPageController: WebBrowserPageController {
    var scripts: [String] = []

    func loadURLString(_ urlString: String) {}
    func goBack() {}
    func goForward() {}
    func reload() {}
    func stopLoading() {}
    func evaluateJavaScript(_ script: String) { scripts.append(script) }
    func setAudioMuted(_ muted: Bool) {}
    func updateMirrorSize(width: Int, height: Int) {}
    func close() {}
}
