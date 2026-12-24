import XCTest

/// Beat grids of web videos routed to a Deck (vjdeck/app#209).
final class WebBrowserBeatGridTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebBrowserBeatGridTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeStore() -> WebBrowserVideoStore {
        WebBrowserVideoStore(directory: directory)
    }

    private func savedFiles(withSuffix suffix: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(suffix) }
    }

    private static let seconds = 8.0
    private static let pageURL = URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!

    private static func record(bpm: Double?) -> BeatGridRecord {
        let beats = bpm.map { Array(stride(from: 0.2, to: seconds, by: 60 / $0)) } ?? []
        return BeatGridRecord(analyzer: "Fake", system: "Test", bpm: bpm, beats: beats,
                              bars: stride(from: 0, to: beats.count, by: 4).map { beats[$0] })
    }

    private static func request(sourceCount: Int = 1) -> WebBrowserWaveformRequest {
        WebBrowserWaveformRequest(
            pageURL: pageURL,
            mediaSrc: "blob:https://www.youtube.com/first",
            browserDuration: seconds,
            observedManifests: [],
            fetcher: nil,
            sourceCount: sourceCount
        )
    }

    private static func grid(
        _ service: WebBrowserWaveformService,
        audio: [Float]?,
        analyzer: any BeatAnalyzing,
        sourceCount: Int = 1
    ) async -> BeatGridCacheResult {
        await service.beatGrid(
            pageURL: pageURL,
            mediaSrc: "blob:https://www.youtube.com/first",
            duration: seconds,
            sourceCount: sourceCount,
            audio: audio.map({ WebBrowserReferenceAudio(samples: $0) }),
            analyzer: analyzer
        )
    }

    /// 16-bit mono WAV of `samples` at 44.1 kHz.
    private static func wavData(_ samples: [Float]) -> Data {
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

    // MARK: - Store

    func testStoreKeepsBeatGridsUntilCleared() {
        let store = makeStore()
        let stored = WebBrowserVideoStore.StoredBeatGrid(audioFingerprint: "f", record: Self.record(bpm: 120))
        var older = stored
        older.record.version = 0
        store.saveBeatGrid(stored, forKey: "a")
        store.saveBeatGrid(older, forKey: "b")

        XCTAssertEqual(store.beatGrid(forKeys: ["x", "a"]), stored)
        XCTAssertEqual(store.beatGrid(forKeys: ["a"], audioFingerprint: "f"), stored)
        XCTAssertNil(store.beatGrid(forKeys: ["a"], audioFingerprint: "g"), "found in other audio")
        XCTAssertNil(store.beatGrid(forKeys: ["b"]), "another format is analyzed again")
        XCTAssertEqual(makeStore().beatGrid(forKeys: ["a"]), stored, "a new session reads it")

        store.removeAll()
        XCTAssertNil(store.beatGrid(forKeys: ["a"]))
    }

    // MARK: - Service

    func testServiceAnalyzesOnceAndSavesTheGridWhereTheWaveformIs() async {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: Self.seconds)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        let drums = drumLoop(bpm: 120, seconds: Self.seconds)
        let analyzed = await service.analyze(Self.request())
        XCTAssertNotNil(analyzed)

        guard case .missing = await Self.grid(service, audio: nil, analyzer: analyzer) else {
            return XCTFail("nothing is kept yet, and there is no audio to analyze")
        }
        guard case .grid(let grid) = await Self.grid(service, audio: drums, analyzer: analyzer),
              case .grid(let kept) = await Self.grid(service, audio: drums, analyzer: analyzer) else {
            return XCTFail("the audio has a beat")
        }
        XCTAssertEqual(grid.bpm, 120)
        XCTAssertTrue(kept === grid)
        XCTAssertEqual(analyzer.calls, 1)

        // A new session finds it on disk, with no audio.
        store.waitForPendingWrites()
        XCTAssertEqual(savedFiles(withSuffix: ".beats").count, 1)
        let relaunched = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        guard case .grid(let stored) = await Self.grid(relaunched, audio: nil, analyzer: analyzer) else {
            return XCTFail("the grid was saved")
        }
        XCTAssertEqual(stored.times, grid.times)
        XCTAssertEqual(analyzer.calls, 1)

        relaunched.clearSessionCache()
        guard case .missing = await Self.grid(relaunched, audio: nil, analyzer: analyzer) else {
            return XCTFail("clearing the cache removes it")
        }
    }

    private static let mediaSrc = "blob:https://www.youtube.com/first"

    private static func place(
        _ service: WebBrowserWaveformService,
        pageURL: URL = pageURL
    ) -> WebBrowserWaveformService.BeatGridPlace? {
        service.beatGridPlace(pageURL: pageURL, mediaSrc: mediaSrc, duration: seconds)
    }

    private static func savedBPM(_ store: WebBrowserVideoStore) -> Double? {
        store.waitForPendingWrites()
        guard let key = WebBrowserVideoIdentity(pageURL: pageURL, mediaSrc: mediaSrc, duration: seconds)?.storageKey
        else { return nil }
        return store.beatGrid(forKeys: [key]).flatMap { BeatGrid($0.record) }?.bpm
    }

    /// Steps the grid kept at `place` as a tab does, saving it at once.
    private static func step(_ service: WebBrowserWaveformService, to grid: BeatGrid,
                             at place: WebBrowserWaveformService.BeatGridPlace) {
        guard let stored = service.stepBeatGrid(to: grid, at: place), let diskKey = place.diskKey else { return }
        service.saveBeatGrid(stored, forKey: diskKey)
    }

    func testAHalvedTempoIsSavedWhereTheGridIsAndReadNextSession() async throws {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: Self.seconds)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        _ = await service.analyze(Self.request())
        guard case .grid(let grid) = await Self.grid(service, audio: drumLoop(bpm: 120, seconds: Self.seconds),
                                                     analyzer: analyzer) else {
            return XCTFail("the audio has a beat")
        }
        let place = try XCTUnwrap(Self.place(service))
        XCTAssertNotNil(place.diskKey, "the grid is saved, so its steps are too")
        let halved = try XCTUnwrap(grid.steppingTempo(doubling: false))
        Self.step(service, to: halved, at: place)
        guard case .grid(let kept) = await Self.grid(service, audio: nil, analyzer: analyzer) else {
            return XCTFail("the grid is kept")
        }
        XCTAssertTrue(kept === halved)
        XCTAssertEqual(Self.savedBPM(store), 60)

        // Another tab still showing the grid as found steps it too: the last step wins.
        let doubled = try XCTUnwrap(grid.steppingTempo(doubling: true))
        Self.step(service, to: doubled, at: place)
        guard case .grid(let last) = await Self.grid(service, audio: nil, analyzer: analyzer) else {
            return XCTFail("the grid is kept")
        }
        XCTAssertTrue(last === doubled)
        XCTAssertEqual(Self.savedBPM(store), 240)
        // A grid of another analysis does not take its place this session.
        let other = try XCTUnwrap(BeatGrid(Self.record(bpm: 100))?.steppingTempo(doubling: true))
        _ = service.stepBeatGrid(to: other, at: place)
        guard case .grid(let still) = await Self.grid(service, audio: nil, analyzer: analyzer) else {
            return XCTFail("the grid is kept")
        }
        XCTAssertTrue(still === doubled)

        Self.step(service, to: halved, at: place)
        XCTAssertEqual(savedFiles(withSuffix: ".beats").count, 1, "in place of the analyzed grid")
        let relaunched = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        guard case .grid(let read) = await Self.grid(relaunched, audio: nil, analyzer: analyzer) else {
            return XCTFail("the grid was saved")
        }
        XCTAssertEqual(read.bpm, 60)
        XCTAssertNotNil(Self.place(relaunched)?.diskKey, "a grid read from disk is saved back under its key")
        XCTAssertEqual(analyzer.calls, 1)
    }

    func testAStepIsSavedAfterTheSessionDroppedItsGrid() async throws {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: Self.seconds)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        _ = await service.analyze(Self.request())
        guard case .grid(let grid) = await Self.grid(service, audio: drumLoop(bpm: 120, seconds: Self.seconds),
                                                     analyzer: analyzer) else {
            return XCTFail("the audio has a beat")
        }
        let place = try XCTUnwrap(Self.place(service))
        // Other videos push it out of the session.
        for index in 0..<WebBrowserWaveformService.maxSessionCacheEntries {
            _ = await service.beatGrid(pageURL: URL(string: "https://example.org/clip/\(index)")!, mediaSrc: nil,
                                       duration: Self.seconds, audio: WebBrowserReferenceAudio(samples: [Float](repeating: 0, count: 44_100 * 8)),
                                       analyzer: analyzer)
        }
        Self.step(service, to: try XCTUnwrap(grid.steppingTempo(doubling: false)), at: place)
        XCTAssertEqual(Self.savedBPM(store), 60)
    }

    func testAStepUnderAnotherAddressOfTheVideoReachesItsGrid() async throws {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: Self.seconds)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        let drums = drumLoop(bpm: 120, seconds: Self.seconds)
        let startTime = URL(string: Self.pageURL.absoluteString + "&t=1")!
        for page in [Self.pageURL, startTime] {
            _ = await service.analyze(WebBrowserWaveformRequest(pageURL: page, mediaSrc: Self.mediaSrc,
                                                                browserDuration: Self.seconds, observedManifests: [],
                                                                fetcher: nil))
        }
        guard case .grid(let grid) = await Self.grid(service, audio: drums, analyzer: analyzer),
              case .grid(let atStart) = await service.beatGrid(pageURL: startTime, mediaSrc: Self.mediaSrc,
                                                               duration: Self.seconds,
                                                               audio: WebBrowserReferenceAudio(samples: drums),
                                                               analyzer: analyzer) else {
            return XCTFail("the audio has a beat")
        }
        XCTAssertEqual(atStart.record, grid.record, "the other address finds the same analysis")

        let halved = try XCTUnwrap(grid.steppingTempo(doubling: false))
        Self.step(service, to: halved, at: try XCTUnwrap(Self.place(service, pageURL: startTime)))
        guard case .grid(let kept) = await Self.grid(service, audio: drums, analyzer: analyzer) else {
            return XCTFail("the grid is kept")
        }
        XCTAssertTrue(kept === halved, "the first address shows the step")
        XCTAssertEqual(Self.savedBPM(store), 60)
    }

    func testAnAnalysisEndingAfterAnotherTabsKeepsItsStep() async throws {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: Self.seconds)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let drums = drumLoop(bpm: 120, seconds: Self.seconds)
        let startTime = URL(string: Self.pageURL.absoluteString + "&t=1")!
        for page in [Self.pageURL, startTime] {
            _ = await service.analyze(WebBrowserWaveformRequest(pageURL: page, mediaSrc: Self.mediaSrc,
                                                                browserDuration: Self.seconds, observedManifests: [],
                                                                fetcher: nil))
        }
        // The same address, and another address of the video, each analyzed late.
        let slow = GatedBeatAnalyzer(bpm: 120, seconds: Self.seconds)
        let late = Task { await Self.grid(service, audio: drums, analyzer: slow) }
        let lateElsewhere = Task {
            await service.beatGrid(pageURL: startTime, mediaSrc: Self.mediaSrc, duration: Self.seconds,
                                   audio: WebBrowserReferenceAudio(samples: drums), analyzer: slow)
        }
        while slow.calls < 2 { try await Task.sleep(for: .milliseconds(5)) }

        let fast = GatedBeatAnalyzer(bpm: 120, seconds: Self.seconds)
        fast.open()
        guard case .grid(let grid) = await Self.grid(service, audio: drums, analyzer: fast) else {
            return XCTFail("the audio has a beat")
        }
        let halved = try XCTUnwrap(grid.steppingTempo(doubling: false))
        Self.step(service, to: halved, at: try XCTUnwrap(Self.place(service)))

        slow.open()
        guard case .grid(let shown) = await late.value, case .grid(let shownElsewhere) = await lateElsewhere.value else {
            return XCTFail("the late analyses found no grid")
        }
        XCTAssertTrue(shown === halved, "the late tab shows the step")
        XCTAssertTrue(shownElsewhere === halved, "under the other address too")
        XCTAssertEqual(Self.savedBPM(store), 60, "and it stays saved")
    }

    func testAGridFoundInOtherAudioUnderTheSameIdentityIsAnalyzedAgain() async {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: Self.seconds)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let analyzed = await service.analyze(Self.request())
        XCTAssertNotNil(analyzed)
        guard case .grid = await Self.grid(service, audio: drumLoop(bpm: 120, seconds: Self.seconds),
                                           analyzer: FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)) else {
            return XCTFail("the first clip has a beat")
        }

        // The page plays another clip its identity cannot tell apart from the first.
        let slower = drumLoop(bpm: 90, seconds: Self.seconds)
        let second = FakeBeatAnalyzer.steady(bpm: 90, seconds: Self.seconds)
        guard case .grid(let grid) = await Self.grid(service, audio: slower, analyzer: second) else {
            return XCTFail("the second clip has a beat")
        }
        XCTAssertEqual(grid.bpm, 90)
        XCTAssertEqual(second.calls, 1)

        // A new session finds it for that clip's audio without analyzing it again.
        store.waitForPendingWrites()
        let relaunched = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: store)
        guard case .grid(let stored) = await Self.grid(relaunched, audio: slower, analyzer: second) else {
            return XCTFail("the second clip's grid was saved")
        }
        XCTAssertEqual(stored.bpm, 90)
        XCTAssertEqual(second.calls, 1)
    }

    func testGridOfPageAudioWithSeveralVideosStaysInRAMAndNoRhythmIsKept() async {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: Self.seconds)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        let drums = drumLoop(bpm: 120, seconds: Self.seconds)
        let analyzed = await service.analyze(Self.request(sourceCount: 2))
        XCTAssertNotNil(analyzed)

        guard case .grid = await Self.grid(service, audio: drums, analyzer: analyzer, sourceCount: 2),
              case .grid = await Self.grid(service, audio: nil, analyzer: analyzer, sourceCount: 2) else {
            return XCTFail("kept for the session")
        }
        XCTAssertEqual(analyzer.calls, 1)
        store.waitForPendingWrites()
        // yt-dlp read the page, which may have been another of its videos: like the waveform, not saved.
        XCTAssertTrue(savedFiles(withSuffix: ".beats").isEmpty)

        // Silence has no beat: the guard settles it without the analyzer, and it is not tried again.
        let quiet = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, diskStore: makeStore())
        guard case .noRhythm = await Self.grid(quiet, audio: [Float](repeating: 0, count: 44_100 * 8), analyzer: analyzer),
              case .noRhythm = await Self.grid(quiet, audio: nil, analyzer: analyzer) else {
            return XCTFail("silence has no beat")
        }
        XCTAssertEqual(analyzer.calls, 1)
    }

    func testClearingTheCacheDuringAnAnalysisKeepsItsResultOut() async {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: Self.seconds)
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let analyzed = await service.analyze(Self.request())
        XCTAssertNotNil(analyzed)
        let gated = GatedBeatAnalyzer(bpm: 120, seconds: Self.seconds)
        let drums = drumLoop(bpm: 120, seconds: Self.seconds)
        let running = Task { await Self.grid(service, audio: drums, analyzer: gated) }
        let deadline = Date().addingTimeInterval(5)
        while gated.calls == 0 && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(gated.calls, 1)

        service.clearSessionCache()
        gated.open()
        _ = await running.value
        store.waitForPendingWrites()
        XCTAssertTrue(savedFiles(withSuffix: ".beats").isEmpty, "it belongs to the cleared session")
        guard case .missing = await Self.grid(service, audio: nil, analyzer: gated) else {
            return XCTFail("nor is it kept in RAM")
        }
    }

    // MARK: - Tabs and Decks

    /// Holds a fetch until `open()`, so a test can see what shows before the audio arrives.
    private final class FetchGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false

        func open() { lock.withLock { isOpen = true } }

        func wait() async {
            while !lock.withLock({ isOpen }) {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    @MainActor
    private func report(_ browser: WebBrowserViewModel, tab: WebBrowserTab, duration: Double, mediaSrc: String) {
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1280, "sourceHeight": 720,
            "isPlaying": true, "isMuted": false, "volume": 1.0, "isLooping": true,
            "playbackRate": 1.0, "currentTime": 0.5, "duration": duration, "isLive": false,
            "isAdPlaying": false, "count": 1, "activeIndex": 0, "activeSourceId": 1,
            "corsBlocked": false, "mediaSrc": mediaSrc
        ], for: tab.id)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5.0)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    func testATabOnAnotherAddressOfTheVideoShowsAndSavesAStep() async throws {
        let wav = Self.wavData(drumLoop(bpm: 120, seconds: Self.seconds))
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let first = browser.selectedTab
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[95] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 95)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }
        func link(_ tab: WebBrowserTab) {
            tab.analysis.beatAnalyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
            XCTAssertTrue(deck.connectBrowserInput(tab: tab))
            report(browser, tab: tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")
        }

        browser.handleAddressChange(Self.pageURL.absoluteString, for: first.id)
        link(first)
        await waitUntil { first.analysis.beatGrid != nil }
        // The same video from its start time, in another tab.
        let second = try XCTUnwrap(browser.duplicateTab(first.id))
        browser.handleAddressChange(Self.pageURL.absoluteString + "&t=1", for: second.id)
        deck.disconnectBrowserInput()
        link(second)
        await waitUntil { second.analysis.referenceAudio != nil && second.analysis.beatGrid != nil && !second.analysis.isLookingUpBeatGrid }
        second.analysis.stepBeatGridTempo(doubling: false)
        XCTAssertEqual(second.analysis.beatGrid?.bpm, 60)
        let key = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: Self.pageURL, mediaSrc: nil, duration: Self.seconds))
            .storageKey
        let saved = { store.beatGrid(forKeys: [key]).flatMap { BeatGrid($0.record) }?.bpm }
        await waitUntil { saved() == 60 }
        XCTAssertEqual(saved(), 60)

        deck.disconnectBrowserInput()
        link(first)
        await waitUntil { first.analysis.referenceAudio != nil && !first.analysis.isLookingUpBeatGrid }
        XCTAssertEqual(first.analysis.beatGrid?.bpm, 60, "the first tab shows the step")
        first.analysis.stepBeatGridTempo(doubling: true)
        await waitUntil { saved() == 120 }
        XCTAssertEqual(saved(), 120, "and saves its own")
    }

    @MainActor
    func testATabRelinkedAfterAnotherTabsStepShowsAndSavesTheStep() async throws {
        let wav = Self.wavData(drumLoop(bpm: 120, seconds: Self.seconds))
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let first = browser.selectedTab
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[95] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 95)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }
        func link(_ tab: WebBrowserTab) {
            tab.analysis.beatAnalyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
            XCTAssertTrue(deck.connectBrowserInput(tab: tab))
            report(browser, tab: tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")
        }

        browser.handleAddressChange(Self.pageURL.absoluteString, for: first.id)
        link(first)
        await waitUntil { first.analysis.beatGrid != nil }
        let second = try XCTUnwrap(browser.duplicateTab(first.id))
        browser.handleAddressChange(Self.pageURL.absoluteString, for: second.id)
        deck.disconnectBrowserInput()
        link(second)
        await waitUntil { second.analysis.beatGrid != nil }
        second.analysis.stepBeatGridTempo(doubling: false)
        XCTAssertEqual(second.analysis.beatGrid?.bpm, 60)

        // The first tab, linked again, shows the step and builds on it.
        deck.disconnectBrowserInput()
        link(first)
        await waitUntil { first.analysis.referenceAudio != nil && !first.analysis.isLookingUpBeatGrid }
        XCTAssertEqual(first.analysis.beatGrid?.bpm, 60)
        first.analysis.stepBeatGridTempo(doubling: true)
        XCTAssertEqual(first.analysis.beatGrid?.bpm, 120)
        let key = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: Self.pageURL, mediaSrc: nil, duration: Self.seconds))
            .storageKey
        let saved = { store.beatGrid(forKeys: [key]).flatMap { BeatGrid($0.record) }?.bpm }
        await waitUntil { saved() == 120 }
        XCTAssertEqual(saved(), 120, "saved as the tab shows it")
    }

    @MainActor
    func testAStepAfterTheLengthMovedIsSavedWithTheGrid() async throws {
        let wav = Self.wavData(drumLoop(bpm: 120, seconds: Self.seconds))
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        tab.analysis.beatAnalyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[95] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 95)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange(Self.pageURL.absoluteString, for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(browser, tab: tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")
        await waitUntil { tab.analysis.beatGrid != nil && !tab.analysis.isLookingUpBeatGrid }
        XCTAssertEqual(tab.analysis.beatGrid?.bpm, 120)

        // The player refines the length past a whole second, and the tab is linked again.
        deck.disconnectBrowserInput()
        report(browser, tab: tab, duration: Self.seconds + 0.6, mediaSrc: "blob:https://www.youtube.com/1")
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(browser, tab: tab, duration: Self.seconds + 0.6, mediaSrc: "blob:https://www.youtube.com/1")
        await waitUntil { tab.analysis.referenceAudio != nil && !tab.analysis.isLookingUpBeatGrid }
        try? await Task.sleep(for: .milliseconds(100))
        await waitUntil { !tab.analysis.isLookingUpBeatGrid }

        tab.analysis.stepBeatGridTempo(doubling: false)
        XCTAssertEqual(tab.analysis.beatGrid?.bpm, 60)
        let key = try XCTUnwrap(WebBrowserVideoIdentity(pageURL: Self.pageURL, mediaSrc: nil, duration: Self.seconds))
            .storageKey
        let saved = { store.beatGrid(forKeys: [key]).flatMap { BeatGrid($0.record) }?.bpm }
        await waitUntil { saved() == 60 }
        XCTAssertEqual(saved(), 60, "saved as the tab shows it")
    }

    @MainActor
    func testRoutedTabsDeckShowsTheGridAnalyzedFromTheVideosAudio() async throws {
        let wav = Self.wavData(drumLoop(bpm: 120, seconds: Self.seconds))
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200)
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        tab.analysis.beatAnalyzer = analyzer
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[95] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 95)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange(Self.pageURL.absoluteString, for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(browser, tab: tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")

        await waitUntil { deck.webSound.waveformData?.beatGrid != nil }
        let grid = try XCTUnwrap(tab.analysis.beatGrid)
        XCTAssertEqual(grid.bpm, 120)
        XCTAssertTrue(deck.webSound.waveformData?.beatGrid === grid, "normalizing the waveform keeps the grid")
        XCTAssertEqual(deck.webSound.waveformData?.samples.count, 200)
        XCTAssertEqual(analyzer.calls, 1)

        // A fragment jump and a slightly different length are the same video: the grid stays.
        browser.handleAddressChange(Self.pageURL.absoluteString + "#t=1", for: tab.id)
        report(browser, tab: tab, duration: Self.seconds + 0.1, mediaSrc: "blob:https://www.youtube.com/1")
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(tab.analysis.beatGrid === grid)

        // Another video drops it with its waveform.
        browser.handleAddressChange("https://www.youtube.com/watch?v=aaaaaaaaaaa", for: tab.id)
        report(browser, tab: tab, duration: 30, mediaSrc: "blob:https://www.youtube.com/2")
        await waitUntil { deck.webSound.waveformData?.beatGrid == nil }
        XCTAssertNil(tab.analysis.beatGrid)
        XCTAssertNil(deck.webSound.waveformData?.beatGrid)
    }

    /// A tab routed to a video whose waveform and beat grid (128 BPM) were saved from audio named
    /// `savedFingerprint`. The page's audio is `wav`, fetched once `fetchGate` opens; nil never
    /// arrives.
    @MainActor
    private func routeToSavedVideo(
        audio wav: Data?,
        fetchGate: FetchGate? = nil,
        savedFingerprint: String,
        analyzer: any BeatAnalyzing,
        deckNumber: Int
    ) throws -> (tab: WebBrowserTab, deck: PlayerViewModel, browser: WebBrowserViewModel, done: () -> Void) {
        let store = makeStore()
        let key = try XCTUnwrap(WebBrowserVideoIdentity(
            pageURL: Self.pageURL, mediaSrc: nil, duration: Self.seconds
        )?.storageKey)
        store.saveWaveform(
            WaveformData(samples: Array(repeating: 0.5, count: 200),
                         bands: Array(repeating: FrequencyBand(low: 0.5, mid: 0.5, high: 0.5), count: 200),
                         sampleRate: 200 / Self.seconds, duration: Self.seconds),
            forKey: key
        )
        store.saveBeatGrid(.init(audioFingerprint: savedFingerprint, record: Self.record(bpm: 128)), forKey: key)
        store.waitForPendingWrites()

        let service = WebBrowserWaveformService(
            ytDLPFetcher: { _, _ in
                await fetchGate?.wait()
                return wav
            },
            targetSampleCount: 200,
            diskStore: store
        )
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        tab.analysis.beatAnalyzer = analyzer
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[deckNumber] = deck
        browser.handleAddressChange(Self.pageURL.absoluteString, for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(browser, tab: tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")
        return (tab, deck, browser, {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: deckNumber)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
            // The next scenario saves its own grid under the same key.
            store.waitForPendingWrites()
            withExtendedLifetime(browser) {}
        })
    }

    @MainActor
    func testRoutedTabShowsTheSavedGridBeforeTheAudioArrives() async throws {
        let analyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        let routed = try routeToSavedVideo(audio: nil, savedFingerprint: "elsewhere", analyzer: analyzer, deckNumber: 94)
        defer { routed.done() }

        await waitUntil { routed.deck.webSound.waveformData?.beatGrid != nil }
        XCTAssertEqual(routed.deck.webSound.waveformData?.beatGrid?.bpm, 128)
        XCTAssertNil(routed.tab.analysis.referenceAudio)
        XCTAssertEqual(analyzer.calls, 0)
    }

    @MainActor
    func testASavedGridStaysForItsOwnAudioAndIsAnalyzedAgainForOtherAudio() async throws {
        let wav = Self.wavData(drumLoop(bpm: 120, seconds: Self.seconds))
        let decoded = try InMemoryAudioDecoder.decodeMonoPCM(from: wav)
        let fingerprint = WebBrowserWaveformService.audioFingerprint(WebBrowserReferenceAudio(samples: decoded.samples))

        // Saved from this very audio: checked once the audio comes, not analyzed again.
        let same = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        let kept = try routeToSavedVideo(audio: wav, savedFingerprint: fingerprint, analyzer: same, deckNumber: 94)
        await waitUntil { kept.tab.analysis.referenceAudio != nil && !kept.tab.analysis.isLookingUpBeatGrid }
        XCTAssertNotNil(kept.tab.analysis.referenceAudio)
        XCTAssertEqual(kept.tab.analysis.beatGrid?.bpm, 128)
        XCTAssertEqual(same.calls, 0)
        kept.done()

        // Saved from another clip the page played under the same identity: shown until the audio
        // comes, then dropped while the audio is analyzed again.
        let fetch = FetchGate()
        let other = GatedBeatAnalyzer(bpm: 120, seconds: Self.seconds)
        let replaced = try routeToSavedVideo(
            audio: wav, fetchGate: fetch, savedFingerprint: "another clip", analyzer: other, deckNumber: 94
        )
        await waitUntil { replaced.deck.webSound.waveformData?.beatGrid?.bpm == 128 }
        XCTAssertEqual(replaced.deck.webSound.waveformData?.beatGrid?.bpm, 128)
        XCTAssertNil(replaced.tab.analysis.referenceAudio)
        fetch.open()
        await waitUntil { other.calls == 1 && replaced.deck.webSound.waveformData?.beatGrid == nil }
        XCTAssertEqual(other.calls, 1)
        XCTAssertNil(replaced.tab.analysis.beatGrid)
        XCTAssertNil(replaced.deck.webSound.waveformData?.beatGrid)
        other.open()
        await waitUntil { replaced.deck.webSound.waveformData?.beatGrid?.bpm == 120 }
        XCTAssertEqual(replaced.deck.webSound.waveformData?.beatGrid?.bpm, 120)
        XCTAssertEqual(replaced.tab.analysis.beatGrid?.bpm, 120)
        replaced.done()

        // When that analysis fails, the other clip's grid stays gone.
        let failedFetch = FetchGate()
        let failing = FakeBeatAnalyzer(nil)
        let failed = try routeToSavedVideo(
            audio: wav, fetchGate: failedFetch, savedFingerprint: "another clip", analyzer: failing, deckNumber: 94
        )
        defer { failed.done() }
        await waitUntil { failed.deck.webSound.waveformData?.beatGrid?.bpm == 128 }
        XCTAssertEqual(failed.deck.webSound.waveformData?.beatGrid?.bpm, 128)
        failedFetch.open()
        await waitUntil {
            failing.calls == 1 && !failed.tab.analysis.isLookingUpBeatGrid && failed.deck.webSound.waveformData?.beatGrid == nil
        }
        XCTAssertEqual(failing.calls, 1)
        XCTAssertNil(failed.tab.analysis.beatGrid)
        XCTAssertNil(failed.deck.webSound.waveformData?.beatGrid)

        // Routing the tab again tries the same audio once more: another tab may have analyzed it.
        failed.deck.disconnectBrowserInput()
        report(failed.browser, tab: failed.tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")
        XCTAssertNil(failed.tab.analysis.referenceAudio)
        failed.tab.analysis.beatAnalyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        XCTAssertTrue(failed.deck.connectBrowserInput(tab: failed.tab))
        report(failed.browser, tab: failed.tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")
        await waitUntil { failed.deck.webSound.waveformData?.beatGrid?.bpm == 120 }
        XCTAssertEqual(failed.deck.webSound.waveformData?.beatGrid?.bpm, 120)
        XCTAssertEqual(failed.tab.analysis.beatGrid?.bpm, 120)
    }

    @MainActor
    func testAnotherVideoDuringTheAnalysisGetsNoGrid() async {
        let wav = Self.wavData(drumLoop(bpm: 120, seconds: Self.seconds))
        let store = makeStore()
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200, diskStore: store)
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        let gated = GatedBeatAnalyzer(bpm: 120, seconds: Self.seconds)
        tab.analysis.beatAnalyzer = gated
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[93] = deck
        defer {
            gated.open()
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 93)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange(Self.pageURL.absoluteString, for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(browser, tab: tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")
        await waitUntil { gated.calls == 1 }
        XCTAssertEqual(gated.calls, 1)

        // The page moves to another video while the first one's beats are found.
        browser.handleAddressChange("https://www.youtube.com/watch?v=aaaaaaaaaaa", for: tab.id)
        report(browser, tab: tab, duration: 30, mediaSrc: "blob:https://www.youtube.com/2")
        gated.open()
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(tab.analysis.beatGrid)
        XCTAssertNil(deck.webSound.waveformData?.beatGrid)
        store.waitForPendingWrites()
        XCTAssertTrue(savedFiles(withSuffix: ".beats").isEmpty, "the stopped analysis is not kept")
    }

    @MainActor
    func testAVideoWithoutAudioLooksItsGridUpOnce() async {
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in nil }, targetSampleCount: 200, diskStore: makeStore())
        let capture = WebBrowserCaptureService.shared
        let browser = WebBrowserViewModel(captureService: capture, waveformService: service)
        let tab = browser.selectedTab
        tab.analysis.beatAnalyzer = FakeBeatAnalyzer.steady(bpm: 120, seconds: Self.seconds)
        let deck = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks[92] = deck
        defer {
            deck.cleanup()
            PlaylistViewModel.shared.activeDecks.removeValue(forKey: 92)
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        browser.handleAddressChange(Self.pageURL.absoluteString, for: tab.id)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(browser, tab: tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")
        XCTAssertTrue(tab.analysis.isLookingUpBeatGrid, "a kept grid is looked up with the waveform")
        await waitUntil { !tab.analysis.isLookingUpBeatGrid && !tab.analysis.isLoadingWaveform }
        XCTAssertNil(tab.analysis.referenceAudio)

        // Playback reports keep coming; with no audio there is nothing new to find.
        for _ in 0..<3 {
            report(browser, tab: tab, duration: Self.seconds, mediaSrc: "blob:https://www.youtube.com/1")
            XCTAssertFalse(tab.analysis.isLookingUpBeatGrid)
        }
    }
}
