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
        seekSerial: Int = 0,
        mediaSrc: String = ""
    ) {
        var message: [String: Any] = [
            "found": true, "mode": "video", "sourceWidth": 1920, "sourceHeight": 1080,
            "isPlaying": playing, "isMuted": false, "volume": tab.volume, "isLooping": tab.isLooping,
            "playbackRate": rate, "currentTime": time, "duration": duration, "isLive": false,
            "count": 1, "activeIndex": 0, "corsBlocked": false, "mediaSrc": mediaSrc,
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

    /// The exact clock runs on from `wallTime` while the test reads it; checking against the
    /// wall time on both sides of the read keeps this independent of how slow the machine is.
    private func assertAutoSyncTime(
        _ mediaTime: Double,
        sampledAt wallTime: Double,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let before = Date().timeIntervalSince1970
        let value = deck.autoSyncPlaybackTime
        let after = Date().timeIntervalSince1970
        let low = mediaTime + min(max(0, before - wallTime), 0.6)
        let high = mediaTime + min(max(0, after - wallTime), 0.6)
        XCTAssertGreaterThanOrEqual(value, low - 0.001, file: file, line: line)
        XCTAssertLessThanOrEqual(value, high + 0.001, file: file, line: line)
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
        while deck.webSound.syncAudioURL == nil && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard let url = deck.webSound.syncAudioURL else {
            return XCTFail("the decoded audio never reached the Deck")
        }
        XCTAssertTrue(AudioUtils.isSyntheticPCMURL(url))
        XCTAssertTrue(deck.canAutoSync)
        let samples = await AudioUtils.extractPCM(from: url)
        XCTAssertEqual(samples?.count, tab.analysis.referenceAudio?.samples.count)

        deck.disconnectBrowserInput()
        XCTAssertNil(deck.webSound.syncAudioURL)
        // The tab lets go of its copy too once no Deck shows it.
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 0.8, "duration": 2.0, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": "blob:https://video.example.com/7"
        ], for: tab.id)
        XCTAssertNil(tab.analysis.referenceAudio)
        XCTAssertNotNil(tab.analysis.waveformData)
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

    func testTheWaveformScaleFollowsTheTempoNotANudgeOrSyncCorrection() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 30, rate: 1.1)
        XCTAssertEqual(deck.frameOutput.renderSnapshot().tempo, 1.1, accuracy: 0.0001)

        // A nudge pushes the video along; the scale keeps the deck's tempo.
        deck.setRate(1.5)
        XCTAssertEqual(deck.currentRate, 1.5, accuracy: 0.0001)
        XCTAssertEqual(deck.frameOutput.renderSnapshot().tempo, 1.1, accuracy: 0.0001)
        deck.setRate(1.0)
        XCTAssertEqual(deck.frameOutput.renderSnapshot().tempo, 1.1, accuracy: 0.0001)

        // So does Auto Sync's phase correction: the scale takes the tempo it matched.
        deck.beginSyncRateControl()
        deck.setSyncPlaybackRate(1.03, tempo: 1.0)
        settle()
        XCTAssertEqual(deck.currentRate, 1.03, accuracy: 0.0001)
        XCTAssertEqual(deck.frameOutput.renderSnapshot().tempo, 1.0, accuracy: 0.0001)
        deck.endSyncRateControl()
        XCTAssertEqual(deck.frameOutput.renderSnapshot().tempo, 1.1, accuracy: 0.0001)
    }

    // MARK: - Clock

    func testAutoSyncMeasuresAgainstThePagesExactTime() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        let now = Date().timeIntervalSince1970
        // The rounded report says 30.0; the page read 30.042 a tenth of a second ago.
        report(playing: true, time: 30.0, precise: (30.042, now - 0.1, true))
        assertAutoSyncTime(30.042, sampledAt: now - 0.1)

        // Paused (or seeking, or starved): the exact time holds.
        report(playing: false, time: 31.0, precise: (31.007, now - 0.3, false))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 31.007, accuracy: 0.0001)

    }

    func testAutoSyncSeekHoldsTheClockAtTheTargetUntilThePageCatchesUp() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 30.0, precise: (30.0, Date().timeIntervalSince1970, true))
        page.scripts.removeAll()
        deck.beginSyncRateControl()

        XCTAssertTrue(deck.autoSyncSeek(to: CMTime(seconds: 75.25, preferredTimescale: 600)))
        XCTAssertEqual(page.scripts.last, "window.__vjdeckSeek && window.__vjdeckSeek(75.25, 1);")
        XCTAssertEqual(deck.autoSyncPlaybackTime, 75.25, accuracy: 0.0001)

        // A report sent before the seek ran is set aside.
        report(playing: true, time: 30.2, precise: (30.2, Date().timeIntervalSince1970, true))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 75.25, accuracy: 0.0001)

        // The page playing from the target takes over.
        let now = Date().timeIntervalSince1970
        report(playing: true, time: 75.3, precise: (75.31, now, true), seekSerial: 1)
        assertAutoSyncTime(75.31, sampledAt: now)
    }

    func testReportFromBeforeANearbySeekIsSetAside() {
        // Auto Sync seeks from 0.5 s of drift: the old time is close to the target, which the
        // rounded time's check (within 1.2 s) would let through.
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 10.0, precise: (10.0, Date().timeIntervalSince1970, true))
        deck.beginSyncRateControl()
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

        tab.recordPlaybackClockSample(sample, seekSerial: 0, mediaSrc: "", nowNs: start + 1_000_000_000)
        XCTAssertEqual(tab.playbackClockSample?.mediaTime, 60)

        tab.recordPlaybackClockSample(sample, seekSerial: nil, mediaSrc: "", nowNs: start + 2_000_000_000)
        XCTAssertEqual(tab.playbackClockSample?.mediaTime, 5.2)
    }

    func testNavigationDropsTheExactTimeAndAnySeekWaitingForIt() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 120, precise: (120, Date().timeIntervalSince1970, true))
        deck.beginSyncRateControl()
        XCTAssertTrue(deck.autoSyncSeek(to: CMTime(seconds: 150, preferredTimescale: 600)))

        // The tab moves to another video; its new script starts its seek serial at 0.
        tab.resetCueState()
        XCTAssertNil(tab.playbackClockSample)
        report(playing: false, time: 0.5, duration: 30, precise: (0.5, Date().timeIntervalSince1970, false))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 0.5, accuracy: 0.0001)
    }

    func testFileSyncStillStoppingCannotDriveANewlyRoutedTab() {
        // Auto Sync was running on a file when the tab is routed here; the view stops it on its
        // next update, which still sends rate 1.0 and ends rate control.
        deck.beginSyncRateControl()
        tab.setPlaybackRate(1.25)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 30, rate: 1.25)
        page.scripts.removeAll()

        deck.setSyncPlaybackRate(1.0)
        XCTAssertFalse(deck.autoSyncSeek(to: CMTime(seconds: 60, preferredTimescale: 600)))
        deck.endSyncRateControl()

        XCTAssertNil(tab.autoSyncRate)
        XCTAssertTrue(rateScripts().isEmpty)
        XCTAssertTrue(page.scripts.filter { $0.contains("__vjdeckSeek") }.isEmpty)
    }

    func testFaderResetDuringSyncKeepsShowingTheSyncRate() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 30)
        deck.beginSyncRateControl()
        deck.setSyncPlaybackRate(1.03)
        settle()

        deck.setBasePlaybackRate(1.0)  // unchanged fader value: the tab does not refresh the Deck
        settle()
        XCTAssertEqual(deck.currentRate, 1.03, accuracy: 0.0001)
        XCTAssertEqual(tab.effectivePlaybackRate, 1.03, accuracy: 0.0001)
    }

    func testTrackerReportsTheExactTimeWithTheLastSeekSerial() throws {
        let harness = try TrackerScriptHarness()
        harness.eval("""
            const main = __makeVideo('main', { rectW: 1280, rectH: 720, paused: false, currentTime: 12.345 });
            __setVideos([main]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["currentTime"] as? Double, 12.3)
        XCTAssertEqual(harness.lastPayload?["preciseTime"] as? Double, 12.345)
        XCTAssertEqual(harness.lastPayload?["preciseDuration"] as? Double, 90)
        XCTAssertNotNil(harness.lastPayload?["clockWallMs"] as? Double)
        XCTAssertEqual(harness.lastPayload?["clockAdvancing"] as? Bool, true)
        XCTAssertEqual(harness.lastPayload?["seekSerial"] as? Int, 0)

        harness.eval("window.__vjdeckSeek(42.5, 7);")
        XCTAssertEqual(harness.lastPayload?["preciseTime"] as? Double, 42.5)
        XCTAssertEqual(harness.lastPayload?["seekSerial"] as? Int, 7)

        // A seek without a serial (older callers) leaves the last one.
        harness.eval("window.__vjdeckSeek(50);")
        XCTAssertEqual(harness.lastPayload?["seekSerial"] as? Int, 7)

        // Starved: the time does not move, and the page is not seeking.
        harness.eval("main.readyState = 2; window.__vjdeckForceReport();")
        XCTAssertEqual(harness.lastPayload?["clockAdvancing"] as? Bool, false)
        XCTAssertEqual(harness.lastPayload?["clockSeeking"] as? Bool, false)
        harness.eval("main.seeking = true; window.__vjdeckForceReport(); main.seeking = false;")
        XCTAssertEqual(harness.lastPayload?["clockSeeking"] as? Bool, true)

        // The page seeks into media it has not loaded: the held video's time is the target.
        harness.eval("""
            main.readyState = 1; main.seeking = true; main.currentTime = 70.25;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["currentTime"] as? Double, 70.3)
        XCTAssertEqual(harness.lastPayload?["preciseTime"] as? Double, 70.25)
        XCTAssertEqual(harness.lastPayload?["clockAdvancing"] as? Bool, false)

        // Reloading its source, it repeats its last time (the seek's) without an exact one.
        harness.eval("""
            main.seeking = false; main.readyState = 0; main.duration = NaN; main.currentTime = 0;
            main.networkState = HTMLMediaElement.NETWORK_LOADING;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["found"] as? Bool, true)
        XCTAssertEqual(harness.lastPayload?["currentTime"] as? Double, 70.3)
        XCTAssertNil(harness.lastPayload?["preciseTime"])

        // Given a new source instead, it starts at its own time; the length stays until its own
        // arrives, rather than blinking to LIVE.
        harness.eval("main.currentSrc = 'https://example.com/next.webm'; window.__vjdeckForceReport();")
        XCTAssertEqual(harness.lastPayload?["mediaSrc"] as? String, "https://example.com/next.webm")
        XCTAssertEqual(harness.lastPayload?["currentTime"] as? Double, 0)
        XCTAssertEqual(harness.lastPayload?["duration"] as? Double, 90)
        XCTAssertEqual(harness.lastPayload?["isLive"] as? Bool, false)
        XCTAssertNil(harness.lastPayload?["preciseTime"])

        // A seek it cannot run then is still echoed, with the time it plays from instead.
        harness.eval("window.__vjdeckSeek(20, 9);")
        harness.eval("""
            main.readyState = 4; main.networkState = 1; main.duration = 90; main.currentTime = 3.5;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["seekSerial"] as? Int, 9)
        XCTAssertEqual(harness.lastPayload?["preciseTime"] as? Double, 3.5)

        // A source given its length before its position: no exact time until it has a frame.
        harness.eval("""
            main.readyState = 0; main.networkState = HTMLMediaElement.NETWORK_LOADING;
            main.duration = 212; main.currentTime = 0;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["found"] as? Bool, true)
        XCTAssertNil(harness.lastPayload?["preciseTime"])
    }

    func testTheExactTimeCarriesTheExactLength() throws {
        let dict: [String: Any] = ["preciseTime": 30.3, "clockWallMs": 1_000_000, "clockAdvancing": true,
                                   "preciseDuration": 30.34]
        XCTAssertEqual(WebBrowserViewModel.playbackClockSample(from: dict, rate: 1)?.duration, 30.34)
        XCTAssertEqual(WebBrowserViewModel.playbackClockSample(from: dict, rate: 1)?.isSeeking, false)
        var seeking = dict
        seeking["clockSeeking"] = true
        XCTAssertEqual(WebBrowserViewModel.playbackClockSample(from: seeking, rate: 1)?.isSeeking, true)
        var endless = dict
        endless["preciseDuration"] = 0
        XCTAssertEqual(WebBrowserViewModel.playbackClockSample(from: endless, rate: 1)?.duration, 0)
    }

    func testExactClockDoesNotRunPastThePlaybackRangeEnd() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        tab.setPlaybackRange(PlaybackRange(start: 0.1, end: 0.2))  // 18–36 s
        // Looping, it goes on from the range's start, where the page loops it (carried 0.5–0.6 s).
        report(playing: true, time: 35.9, precise: (35.95, Date().timeIntervalSince1970 - 0.5, true))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 18.5, accuracy: 0.06)

        // Not looping, the page stops it at the end.
        tab.setLoop(false)
        report(playing: true, time: 35.9, precise: (35.95, Date().timeIntervalSince1970 - 0.5, true))
        XCTAssertEqual(deck.autoSyncPlaybackTime, 36, accuracy: 0.0001)
    }

    func testReportWithoutExactTimeKeepsTheLastOne() throws {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: false, time: 31.0, precise: (31.007, Date().timeIntervalSince1970, false))
        // A held candidate reports its old rounded time without an exact one.
        report(playing: false, time: 31.0)
        XCTAssertEqual(deck.autoSyncPlaybackTime, 31.007, accuracy: 0.0001)

        // Playing, then stopped by a source loading: it stays where it had run to.
        let start = Date().timeIntervalSince1970
        report(playing: true, time: 40.0, precise: (40.0, start, true))
        report(playing: false, time: 40.0)
        let stopped = try XCTUnwrap(tab.playbackClockSample)
        XCTAssertFalse(stopped.isAdvancing)
        XCTAssertGreaterThanOrEqual(stopped.mediaTime, 40)
        XCTAssertLessThanOrEqual(stopped.mediaTime, 40 + (Date().timeIntervalSince1970 - start))

        // The same source reloading reports 0 until it has its position back: the time stays.
        report(playing: true, time: 312.0, precise: (312.0, Date().timeIntervalSince1970, true), mediaSrc: "blob:a")
        report(playing: false, time: 0, mediaSrc: "blob:a")
        XCTAssertEqual(try XCTUnwrap(tab.playbackClockSample).mediaTime, 312, accuracy: 0.7)

        // A new source at its start, before its first frame: the old exact time is out of date.
        report(playing: false, time: 0, mediaSrc: "blob:b")
        XCTAssertNil(tab.playbackClockSample)
        XCTAssertEqual(tab.exactCurrentTime(), 0)
        XCTAssertEqual(deck.autoSyncPlaybackTime, deck.currentTimeSeconds, "the Deck clock's time")

        // Not while a seek made here holds it at its target; a later report from the new source
        // drops it once the page has not run the seek for a while.
        report(playing: false, time: 10.0, precise: (10.0, Date().timeIntervalSince1970, false), mediaSrc: "blob:b")
        tab.seek(to: 100)
        let now = DispatchTime.now().uptimeNanoseconds
        tab.noteReportWithoutExactTime(mediaSrc: "blob:c", isPlaying: false, nowNs: now)
        XCTAssertEqual(tab.playbackClockSample?.mediaTime, 100)
        tab.noteReportWithoutExactTime(mediaSrc: "blob:c", isPlaying: false, nowNs: now + 2_000_000_000)
        XCTAssertNil(tab.playbackClockSample)

        browser.handleTrackerMessage(["found": false], for: tab.id)
        XCTAssertNil(tab.playbackClockSample)
    }

    func testAutoSyncSeekNeedsASeekableVideo() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 3, duration: 0)
        deck.beginSyncRateControl()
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
