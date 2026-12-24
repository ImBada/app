import Combine
import XCTest

/// What a tab and its analysis (`WebBrowserTab.analysis`) share: the analysis reads the tab's media
/// and address again after a wait, its changes reach the Deck link, and neither keeps the other.
@MainActor
final class WebBrowserTabAnalysisTests: XCTestCase {
    /// Counts yt-dlp fetches with the address each was made for, and holds them until `open()`.
    private final class AudioFetch: @unchecked Sendable {
        private let lock = NSLock()
        private let audio: Data?
        private var isOpen = false
        private var requested: [URL] = []

        init(_ audio: Data? = nil) {
            self.audio = audio
        }

        var pages: [URL] { lock.withLock { requested } }

        func open() { lock.withLock { isOpen = true } }

        /// Not ended by a cancel, as a slow subprocess is not at once.
        func fetch(_ page: URL) async -> Data? {
            lock.withLock { requested.append(page) }
            while !lock.withLock({ isOpen }) {
                // In a task of its own: this one may be cancelled, and would then not wait at all.
                await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value
            }
            return audio
        }
    }

    private static let page = "https://example.com/watch?v=1"
    private static let blob = "blob:https://example.com/1"

    private func makeService(_ fetch: AudioFetch) -> WebBrowserWaveformService {
        WebBrowserWaveformService(ytDLPFetcher: { page, _ in await fetch.fetch(page) }, targetSampleCount: 200)
    }

    private func media(_ mediaSrc: String = blob, duration: Double = 2.0) -> WebBrowserDetectedMedia {
        WebBrowserDetectedMedia(
            sourceMode: .video, sourceWidth: 1280, sourceHeight: 720, isPlaying: true, isMuted: false,
            volume: 1, isLooping: true, playbackRate: 1, currentTime: 0.5, duration: duration,
            isLiveStream: false, isAdPlaying: false, sourceCount: 1, activeIndex: 0, isCORSBlocked: false,
            activeSourceID: 1, mediaSrc: mediaSrc
        )
    }

    private func makeTab(page: String = page) -> WebBrowserTab {
        let tab = WebBrowserTab(initialURLString: page)
        tab.currentURL = URL(string: page)
        tab.detectedMedia = media()
        return tab
    }

    private func manifest(_ name: String) -> WebBrowserObservedManifest {
        WebBrowserObservedManifest(
            url: URL(string: "https://example.com/\(name).m3u8")!, mimeType: "application/vnd.apple.mpegurl",
            body: Data("#EXTM3U\n".utf8), headers: [:], observedAt: Date()
        )
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Release

    func testClosingATabReleasesItWhileItsAnalysisRuns() async {
        let fetch = AudioFetch()
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: makeService(fetch))
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[91] = deck
        defer {
            fetch.open()
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 91)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }
        weak var closedTab: WebBrowserTab?
        weak var closedAnalysis: WebBrowserTabAnalysis?
        let id = browser.selectedTabID
        autoreleasepool {
            browser.handleAddressChange(Self.page, for: id)
            let tab = browser.selectedTab
            XCTAssertNotNil(browser.duplicateTab(id))
            XCTAssertTrue(deck.connectBrowserInput(tab: tab))
            browser.handleTrackerMessage([
                "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
                "isPlaying": true, "currentTime": 0.5, "duration": 2.0, "isLive": false,
                "count": 1, "activeIndex": 0, "activeSourceId": 1, "mediaSrc": Self.blob
            ], for: id)
            closedTab = tab
            closedAnalysis = tab.analysis
        }
        await waitUntil { fetch.pages.count == 1 }
        XCTAssertEqual(fetch.pages.count, 1)

        XCTAssertTrue(browser.closeTab(id))
        await waitUntil { closedTab == nil && closedAnalysis == nil }
        XCTAssertNil(closedTab)
        XCTAssertNil(closedAnalysis)
    }

    /// Nothing stops the analysis here, so only its weak captures let go of the tab.
    func testATabDroppedDuringItsAnalysisIsReleased() async {
        let fetch = AudioFetch()
        defer { fetch.open() }
        weak var droppedTab: WebBrowserTab?
        weak var droppedAnalysis: WebBrowserTabAnalysis?
        autoreleasepool {
            let tab = makeTab()
            tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: makeService(fetch))
            droppedTab = tab
            droppedAnalysis = tab.analysis
        }
        XCTAssertNil(droppedTab)
        XCTAssertNil(droppedAnalysis)
        await waitUntil { fetch.pages.count == 1 }
        XCTAssertEqual(fetch.pages.count, 1, "the analysis was running")
    }

    func testATabDroppedDuringItsBeatGridAnalysisIsReleased() async {
        let seconds = 8.0
        let audio = WebBrowserReferenceAudio(samples: drumLoop(bpm: 120, seconds: seconds))
        let analyzer = GatedBeatAnalyzer(bpm: 120, seconds: seconds)
        defer { analyzer.open() }
        let fetch = AudioFetch(Self.wav(audio.samples))
        fetch.open()
        let service = makeService(fetch)
        var tab: WebBrowserTab? = makeTab()
        tab?.detectedMedia = media(duration: seconds)
        tab?.analysis.beatAnalyzer = analyzer
        tab?.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: service)
        await waitUntil { analyzer.calls == 1 }
        XCTAssertEqual(analyzer.calls, 1)

        weak var droppedTab = tab
        weak var droppedAnalysis = tab?.analysis
        tab = nil
        await waitUntil { droppedTab == nil && droppedAnalysis == nil }
        XCTAssertNil(droppedTab)
        XCTAssertNil(droppedAnalysis)
    }

    // MARK: - Again after a new manifest

    /// An analysis that failed while another manifest arrived runs again, for the media and
    /// address the tab has by then, not those it began with.
    func testARetryAfterANewManifestReadsTheTabAsItIsNow() async {
        let fetch = AudioFetch()
        let service = makeService(fetch)
        let tab = makeTab()
        tab.analysis.recordObservedManifest(manifest("first"))
        tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: service)
        await waitUntil { fetch.pages.count == 1 }
        XCTAssertEqual(fetch.pages, [URL(string: Self.page)!])

        // Begun with a manifest, it is not restarted by another one.
        tab.analysis.recordObservedManifest(manifest("second"))
        XCTAssertTrue(tab.analysis.isLoadingWaveform)
        // The same video under its new fragment.
        let now = URL(string: Self.page + "#t=1")!
        tab.currentURL = now
        fetch.open()
        await waitUntil { fetch.pages.count == 2 && !tab.analysis.isLoadingWaveform }
        XCTAssertEqual(fetch.pages.last, now)

        // Nothing new came during the second one: it is the last.
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fetch.pages.count, 2)
        XCTAssertFalse(tab.analysis.isLoadingWaveform)
        XCTAssertNil(tab.analysis.waveformData)
    }

    func testNoRetryForAVideoTheTabLeftOrIsLeaving() async {
        // Another video by the time the first one's analysis failed.
        let moved = AudioFetch()
        let movedTab = makeTab()
        movedTab.analysis.recordObservedManifest(manifest("first"))
        movedTab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: makeService(moved))
        await waitUntil { moved.pages.count == 1 }
        movedTab.analysis.recordObservedManifest(manifest("second"))
        movedTab.detectedMedia = media("blob:https://example.com/2")
        moved.open()

        // The same video, but outgoing: its address moved on.
        let leaving = AudioFetch()
        let leavingTab = makeTab()
        leavingTab.analysis.recordObservedManifest(manifest("first"))
        leavingTab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: makeService(leaving))
        await waitUntil { leaving.pages.count == 1 }
        leavingTab.analysis.recordObservedManifest(manifest("second"))
        leavingTab.holdCueIdentity(whileReporting: leavingTab.detectedMedia)
        leaving.open()

        await waitUntil { !movedTab.analysis.isLoadingWaveform && !leavingTab.analysis.isLoadingWaveform }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(movedTab.analysis.isLoadingWaveform)
        XCTAssertFalse(leavingTab.analysis.isLoadingWaveform)
        XCTAssertEqual(moved.pages.count, 1)
        XCTAssertEqual(leaving.pages.count, 1)
    }

    func testAManifestDuringAnAnalysisWithoutAnyRestartsIt() async {
        let fetch = AudioFetch()
        defer { fetch.open() }
        let service = makeService(fetch)
        let tab = makeTab()
        tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: service)
        await waitUntil { fetch.pages.count == 1 }

        tab.analysis.recordObservedManifest(manifest("first"))
        XCTAssertFalse(tab.analysis.isLoadingWaveform, "stopped")
        tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: service)
        XCTAssertTrue(tab.analysis.isLoadingWaveform)
        await waitUntil { fetch.pages.count == 2 }
        XCTAssertEqual(fetch.pages.count, 2)
    }

    // MARK: - Deck link

    /// Runs `change`, then one turn of the main queue: what the link delivered in that turn.
    private func states(
        from delivered: () -> [WebBrowserDeckLink.State],
        after change: () -> Void
    ) async -> [WebBrowserDeckLink.State] {
        let before = delivered().count
        change()
        XCTAssertEqual(delivered().count, before, "read once the values are set, not before")
        // Queued after the link's own refresh, which the first change queued.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        return Array(delivered().dropFirst(before))
    }

    func testTheDeckLinkGetsEachAnalysisChangeOnceOnTheNextTurn() async throws {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: 2.0)
        let fetch = AudioFetch(wav)
        fetch.open()
        let service = makeService(fetch)
        _ = await service.analyze(WebBrowserWaveformRequest(
            pageURL: URL(string: Self.page)!, mediaSrc: Self.blob, browserDuration: 2.0,
            observedManifests: [], fetcher: nil, activeSourceID: 1
        ))
        let tab = makeTab()
        var delivered: [WebBrowserDeckLink.State] = []
        let link = WebBrowserDeckLink(tab: tab) { delivered.append($0) }
        XCTAssertEqual(delivered.count, 1, "the link reads the tab as it starts")

        // Waveform, revision and audio change together: one update carries them.
        var next = await states(from: { delivered }) {
            tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: service)
        }
        XCTAssertEqual(next.count, 1)
        let shown = try XCTUnwrap(next.last)
        XCTAssertNotNil(shown.waveformData)
        XCTAssertEqual(shown.waveformData, tab.analysis.waveformData)
        XCTAssertEqual(shown.waveformRevision, tab.analysis.waveformRevision)
        XCTAssertNotNil(shown.referenceAudio)
        XCTAssertTrue(shown.referenceAudio === tab.analysis.referenceAudio)
        XCTAssertFalse(shown.isLoadingWaveform)
        #if DEBUG
        XCTAssertEqual(shown.waveformDebugSource, "WF: Cache")
        #endif

        // A report of the same video changes nothing, so nothing is delivered.
        next = await states(from: { delivered }) {
            tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: service)
        }
        XCTAssertTrue(next.isEmpty)

        // The tab and its analysis changing in one turn are one update.
        next = await states(from: { delivered }) {
            tab.setVolume(0.4)
            tab.analysis.resetWaveformState()
            tab.setLoop(false)
        }
        XCTAssertEqual(next.count, 1)
        XCTAssertEqual(next.last?.volume, 0.4)
        XCTAssertEqual(next.last?.isLooping, false)
        XCTAssertNil(next.last?.waveformData)
        XCTAssertNil(next.last?.referenceAudio)

        // A deck that let go of the tab hears nothing more.
        link.invalidate()
        next = await states(from: { delivered }) {
            tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: service)
        }
        XCTAssertTrue(next.isEmpty)
        XCTAssertNotNil(tab.analysis.waveformData)
    }

    func testTheDeckLinkGetsTheBeatGridAndEachTempoStepOnce() async throws {
        let seconds = 8.0
        let fetch = AudioFetch(Self.wav(drumLoop(bpm: 120, seconds: seconds)))
        fetch.open()
        let tab = makeTab()
        tab.detectedMedia = media(duration: seconds)
        let analyzer = GatedBeatAnalyzer(bpm: 120, seconds: seconds)
        tab.analysis.beatAnalyzer = analyzer
        var delivered: [WebBrowserDeckLink.State] = []
        let link = WebBrowserDeckLink(tab: tab) { delivered.append($0) }
        defer { link.invalidate() }
        tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: makeService(fetch))
        await waitUntil { analyzer.calls == 1 && delivered.last?.referenceAudio != nil }
        XCTAssertNil(delivered.last?.beatGrid)

        // The grid comes alone, after the waveform and audio.
        let before = delivered.count
        analyzer.open()
        await waitUntil { delivered.last?.beatGrid != nil }
        XCTAssertEqual(delivered.count, before + 1)
        XCTAssertEqual(delivered.last?.beatGrid?.bpm, 120)

        let next = await states(from: { delivered }) { tab.analysis.stepBeatGridTempo(doubling: false) }
        XCTAssertEqual(next.count, 1)
        XCTAssertEqual(next.last?.beatGrid?.bpm, 60)
        XCTAssertTrue(next.last?.beatGrid === tab.analysis.beatGrid)
    }

    /// The browser's views watch the tab and show nothing of its analysis: they do not redraw for it.
    func testAnalysisChangesDoNotPublishTheTab() async {
        let fetch = AudioFetch(WebBrowserWaveformTests.makeWAVData(durationSeconds: 2.0))
        fetch.open()
        let tab = makeTab()
        var tabChanges = 0
        var analysisChanges = 0
        let tabSub = tab.objectWillChange.sink { _ in tabChanges += 1 }
        let analysisSub = tab.analysis.objectWillChange.sink { _ in analysisChanges += 1 }
        defer { tabSub.cancel(); analysisSub.cancel() }

        tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: makeService(fetch))
        await waitUntil { tab.analysis.referenceAudio != nil }
        XCTAssertNotNil(tab.analysis.referenceAudio)
        tab.analysis.resetWaveformState()
        XCTAssertGreaterThan(analysisChanges, 0)
        XCTAssertEqual(tabChanges, 0)
    }

    /// 16-bit mono WAV of `samples` at 44.1 kHz.
    private static func wav(_ samples: [Float]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + samples.count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(44_100))
        append(UInt32(44_100 * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(samples.count * 2))
        for sample in samples {
            append(Int16(max(-1, min(1, sample)) * 32_767))
        }
        return data
    }
}
