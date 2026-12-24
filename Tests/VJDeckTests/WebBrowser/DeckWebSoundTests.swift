import Combine
import XCTest

/// A routed tab's sound on the Deck (`PlayerViewModel.webSound`): what it leaves behind as the
/// video changes and the tab goes, and the order the Deck's views hear of it.
@MainActor
final class DeckWebSoundTests: XCTestCase {
    private let capture = WebBrowserCaptureService.shared

    override func tearDown() async throws {
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
    }

    private static func page(_ video: Int) -> URL { URL(string: "https://example.com/watch?v=\(video)")! }
    private static func blob(_ video: Int) -> String { "blob:https://example.com/\(video)" }

    /// A service that has analyzed `videos` already, so a tab shows each at once.
    private func makeService(analyzed videos: [Int]) async -> WebBrowserWaveformService {
        let wav = WebBrowserWaveformTests.makeWAVData(durationSeconds: 2.0)
        let service = WebBrowserWaveformService(ytDLPFetcher: { _, _ in wav }, targetSampleCount: 200)
        for video in videos {
            _ = await service.analyze(WebBrowserWaveformRequest(
                pageURL: Self.page(video), mediaSrc: Self.blob(video), browserDuration: 2.0,
                observedManifests: [], fetcher: nil, activeSourceID: 1
            ))
        }
        return service
    }

    private func show(_ video: Int, on tab: WebBrowserTab, service: WebBrowserWaveformService? = nil) {
        tab.currentURL = Self.page(video)
        tab.detectedMedia = WebBrowserDetectedMedia(
            sourceMode: .video, sourceWidth: 1280, sourceHeight: 720, isPlaying: true, isMuted: false,
            volume: 1, isLooping: true, playbackRate: 1, currentTime: 0.5, duration: 2.0,
            isLiveStream: false, isAdPlaying: false, sourceCount: 1, activeIndex: 0, isCORSBlocked: false,
            activeSourceID: 1, mediaSrc: Self.blob(video)
        )
        if let service { tab.analysis.updateWaveformAnalysis(isRoutedToDeck: true, service: service) }
    }

    /// Lets what the main queue holds now run, and what that queues.
    private func turns(_ count: Int = 3) async {
        for _ in 0..<count {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    func testEachAudiosPCMGoesOnceWhenTheVideoChangesAndAtTheUnlink() async throws {
        let service = await makeService(analyzed: [1, 2])
        let tab = WebBrowserTab(initialURLString: Self.page(1).absoluteString)
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        show(1, on: tab, service: service)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        let first = try XCTUnwrap(deck.webSound.syncAudioURL)
        XCTAssertNotNil(AudioUtils.playbackPCM(for: first))

        // One turn's change: the link goes from one audio straight to the other.
        var urls: [URL?] = []
        let subscription = deck.webSound.$syncAudioURL.dropFirst().sink { urls.append($0) }
        defer { subscription.cancel() }
        show(2, on: tab, service: service)
        await turns()
        let second = try XCTUnwrap(deck.webSound.syncAudioURL)
        XCTAssertEqual(urls, [second])
        XCTAssertNotEqual(first, second)
        XCTAssertNil(AudioUtils.playbackPCM(for: first))
        XCTAssertNotNil(AudioUtils.playbackPCM(for: second))

        // Another change of the tab keeps the audio and its URL.
        tab.setVolume(0.4)
        await turns()
        XCTAssertEqual(deck.volume, 0.4, accuracy: 0.001)
        XCTAssertEqual(deck.webSound.syncAudioURL, second)

        // An entry dropped once is not the Deck's any more.
        AudioUtils.putCachedPCM([0.5], for: first)
        defer { AudioUtils.clearPCMCache(for: first) }
        deck.disconnectBrowserInput()
        XCTAssertEqual(urls, [second, nil])
        XCTAssertNil(deck.webSound.referenceAudio)
        XCTAssertNil(AudioUtils.playbackPCM(for: second))
        XCTAssertNotNil(AudioUtils.playbackPCM(for: first))
    }

    func testNormalizeRedrawsTheWaveformOnALaterTurnAndNothingAfterTheUnlink() async {
        let settings = AppSettings.shared
        let normalize = settings.normalizeAudio
        defer { settings.normalizeAudio = normalize }
        settings.normalizeAudio = true
        let tab = WebBrowserTab(initialURLString: Self.page(1).absoluteString)
        show(1, on: tab)
        tab.analysis.waveformData = WaveformData(samples: [0.25, 0.5], bands: [], sampleRate: 1, duration: 2)
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        XCTAssertEqual(deck.webSound.waveformData?.samples, [0.5, 1])

        settings.normalizeAudio = false
        XCTAssertEqual(deck.webSound.waveformData?.samples, [0.5, 1])
        await turns()
        XCTAssertEqual(deck.webSound.waveformData?.samples, [0.25, 0.5])

        // The Deck lets go before the change is read, then another comes.
        var shown: [WaveformData?] = []
        let subscription = deck.webSound.$waveformData.dropFirst().sink { shown.append($0) }
        defer { subscription.cancel() }
        settings.normalizeAudio = true
        deck.disconnectBrowserInput()
        await turns()
        settings.normalizeAudio = false
        await turns()
        XCTAssertEqual(shown, [nil])
    }

    func testTheOrderADeckTakesAndDropsATabsSoundIn() async {
        let service = await makeService(analyzed: [1])
        let tab = WebBrowserTab(initialURLString: Self.page(1).absoluteString)
        show(1, on: tab, service: service)
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        var changes: [String] = []
        var subscriptions: Set<AnyCancellable> = []
        func watch<Value>(_ publisher: Published<Value>.Publisher, _ name: String, isOn: @escaping (Value) -> Bool) {
            publisher.dropFirst().sink { changes.append((isOn($0) ? "+" : "-") + name) }.store(in: &subscriptions)
        }
        watch(deck.$browserInputActive, "input") { $0 }
        watch(deck.$browserVideoLinked, "linked") { $0 }
        watch(deck.$playbackState, "playing") { $0 == .playing }
        watch(deck.webSound.$waveformData, "waveform") { $0 != nil }
        watch(deck.webSound.$isWaveformLoading, "loading") { $0 }
        watch(deck.webSound.$referenceAudio, "audio") { $0 != nil }
        watch(deck.webSound.$syncAudioURL, "url") { $0 != nil }

        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        XCTAssertEqual(changes.drop { $0 != "+input" },
                       ["+input", "+linked", "+playing", "+waveform", "+audio", "+url"])

        changes = []
        tab.analysis.isLoadingWaveform = true
        await turns()
        XCTAssertEqual(changes, ["+loading"])

        changes = []
        deck.disconnectBrowserInput()
        XCTAssertEqual(changes, ["-audio", "-url", "-linked", "-waveform", "-loading", "-playing", "-input"])
    }

    func testADeckClosedWithATabLinkedIsReleased() async throws {
        let service = await makeService(analyzed: [1])
        let tab = WebBrowserTab(initialURLString: Self.page(1).absoluteString)
        show(1, on: tab, service: service)
        weak var releasedDeck: PlayerViewModel?
        weak var releasedSound: DeckWebSound?
        var url: URL?
        do {
            let deck = PlayerViewModel()
            defer { deck.cleanup() }
            XCTAssertTrue(deck.connectBrowserInput(tab: tab))
            XCTAssertNotNil(deck.webSound.waveformData)
            url = deck.webSound.syncAudioURL
            releasedDeck = deck
            releasedSound = deck.webSound
        }
        let deadline = Date().addingTimeInterval(5)
        while releasedDeck != nil || releasedSound != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(releasedDeck)
        XCTAssertNil(releasedSound)
        XCTAssertNil(AudioUtils.playbackPCM(for: try XCTUnwrap(url)))
        XCTAssertNotNil(tab.analysis.referenceAudio, "the tab keeps its own")
    }
}
