import Combine
import XCTest

/// A Deck routed to a Web Browser tab controls the tab's video with its own transport, and mirrors
/// the tab's playback state.
@MainActor
final class WebBrowserDeckLinkTests: XCTestCase {
    private let capture = WebBrowserCaptureService.shared
    private var browser: WebBrowserViewModel!
    private var tab: WebBrowserTab!
    private var page: LinkRecordingPageController!
    private var deck: PlayerViewModel!

    override func setUp() async throws {
        browser = WebBrowserViewModel(captureService: capture)
        tab = browser.selectedTab
        page = LinkRecordingPageController()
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

    private func report(playing: Bool, time: Double, duration: Double = 180, rate: Double = 1.0) {
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1920, "sourceHeight": 1080,
            "isPlaying": playing, "isMuted": false, "volume": tab.volume, "isLooping": tab.isLooping,
            "playbackRate": rate, "currentTime": time, "duration": duration, "isLive": false,
            "count": 1, "activeIndex": 0, "corsBlocked": false,
        ], for: tab.id)
        settle()
    }

    /// The link reads the tab on the main queue's next turn.
    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    private func scripts(containing name: String) -> [String] {
        page.scripts.filter { $0.contains(name) }
    }

    func testDeckMirrorsTabPlaybackState() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        XCTAssertTrue(deck.browserInputActive)
        XCTAssertEqual(deck.linkedBrowserTab?.id, tab.id)
        XCTAssertFalse(deck.browserVideoLinked)
        XCTAssertEqual(deck.playbackState, .idle)

        report(playing: true, time: 30)
        XCTAssertTrue(deck.browserVideoLinked)
        XCTAssertTrue(deck.hasSeekableTimeline)
        XCTAssertEqual(deck.playbackState, .playing)
        XCTAssertEqual(deck.durationSeconds, 180, accuracy: 0.001)
        XCTAssertEqual(deck.currentTimeSeconds, 30, accuracy: 0.5)

        report(playing: false, time: 31)
        XCTAssertEqual(deck.playbackState, .paused)

        tab.setLoop(false)
        tab.setVolume(0.4)
        tab.cuePointSeconds = 12
        settle()
        XCTAssertFalse(deck.isLooping)
        XCTAssertEqual(deck.volume, 0.4, accuracy: 0.01)
        XCTAssertEqual(deck.cuePoint ?? -1, 12, accuracy: 0.001)
    }

    /// Playing reports move the time several times a second; only the time publishes them, so the
    /// views that watch the whole tab do not redraw for each one.
    func testTimeOnlyReportPublishesTimeNotTab() {
        report(playing: true, time: 30)
        var tabChanges = 0
        var timeChanges = 0
        let tabSub = tab.objectWillChange.sink { _ in tabChanges += 1 }
        let timeSub = tab.mediaTime.objectWillChange.sink { _ in timeChanges += 1 }
        defer { tabSub.cancel(); timeSub.cancel() }

        report(playing: true, time: 30.2)
        XCTAssertEqual(tabChanges, 0)
        XCTAssertEqual(timeChanges, 1)
        XCTAssertEqual(tab.detectedMedia?.currentTime ?? -1, 30.2, accuracy: 0.001)
        XCTAssertEqual(tab.mediaTime.seconds, 30.2, accuracy: 0.001)

        report(playing: false, time: 30.4)
        XCTAssertEqual(tabChanges, 1)
        XCTAssertEqual(timeChanges, 2)
    }

    /// A report that only moves the time (here a seek on the page while paused) still reaches the
    /// Deck's clock.
    func testDeckFollowsTimeOnlyReport() {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: false, time: 30)
        XCTAssertEqual(deck.currentTimeSeconds, 30, accuracy: 0.5)

        report(playing: false, time: 75)
        XCTAssertEqual(deck.currentTimeSeconds, 75, accuracy: 0.5)
    }

    func testDeckTransportDrivesTabVideo() {
        deck.connectBrowserInput(tab: tab)
        report(playing: false, time: 30)
        page.scripts.removeAll()

        deck.togglePlayPause()
        XCTAssertEqual(scripts(containing: "__vjdeckTogglePlayPause").count, 1)

        XCTAssertTrue(deck.seek(toNormalized: 0.5))
        XCTAssertEqual(tab.detectedMedia?.currentTime ?? -1, 90, accuracy: 0.001)
        XCTAssertTrue(scripts(containing: "__vjdeckSeek(90").count == 1)
        XCTAssertEqual(deck.currentTimeSeconds, 90, accuracy: 0.001)

        deck.isLooping = false
        XCTAssertFalse(tab.isLooping)
        XCTAssertEqual(scripts(containing: "__vjdeckSetLoop(false)").count, 1)

        deck.volume = 0.5
        XCTAssertEqual(tab.volume, 0.5, accuracy: 0.001)
        deck.isMuted = true
        XCTAssertTrue(tab.isPageMuted)

        deck.setBasePlaybackRate(1.05)
        XCTAssertEqual(tab.playbackRate, 1.05, accuracy: 0.001)
        XCTAssertEqual(scripts(containing: "__vjdeckSetPlaybackRate(1.05").count, 1)

        // CUE is the tab's CUE: paused away from the cue point, it moves the cue there and previews.
        deck.cuePress()
        XCTAssertTrue(tab.isCueHeld)
        XCTAssertEqual(tab.cuePointSeconds, 90, accuracy: 0.001)
        deck.cueRelease()
        XCTAssertFalse(tab.isCueHeld)
        XCTAssertEqual(scripts(containing: "__vjdeckCueStop(90").count, 1)
    }

    /// The Dual Deck window's Q sets a tab's points on beats, but its jumps go right there.
    func testQuantizeSetsATabsPointsOnBeats() {
        deck.connectBrowserInput(tab: tab)
        report(playing: false, time: 90.2)
        deck.shownBeatGrid = BeatGrid(bpm: 120, beats: (0..<200).map { 60 + Double($0) * 0.5 }, bars: [])
        deck.dualDeckQuantizes = true
        deck.cuePress()
        XCTAssertEqual(tab.cuePointSeconds, 90, accuracy: 0.001)
        deck.cueRelease()
        deck.triggerHotCue(at: 1)
        XCTAssertEqual((deck.hotCues[1] ?? 0) * deck.durationSeconds, 90, accuracy: 0.001)
        XCTAssertFalse(deck.jumpInStep(toNormalized: 0.5))
    }

    func testNudgeWhilePlayingBendsTabRate() {
        deck.connectBrowserInput(tab: tab)
        report(playing: true, time: 30)

        deck.setRate(1.2)
        XCTAssertEqual(tab.activeNudgeRate ?? -1, 1.2, accuracy: 0.001)
        XCTAssertEqual(deck.currentRate, 1.2, accuracy: 0.001)

        deck.setRate(1.0)
        XCTAssertNil(tab.activeNudgeRate)
        XCTAssertEqual(deck.currentRate, 1.0, accuracy: 0.001)
    }

    /// A deck in BEAT SYNC goes along with a tab's Slow and Fast, as with a file's.
    func testAFollowerGoesAlongWithATabsNudge() {
        let follower = PlayerViewModel(), sync = BeatSync()
        defer {
            sync.setDecks([])
            follower.cleanup()
        }
        deck.connectBrowserInput(tab: tab)
        report(playing: true, time: 30)
        sync.setDecks([deck, follower])
        deck.shownBeatGrid = BeatGrid(bpm: 120, beats: (0..<200).map { Double($0) * 0.5 }, bars: [])
        follower.shownBeatGrid = BeatGrid(bpm: 100, beats: (0..<200).map { Double($0) * 0.6 }, bars: [])
        settle()
        sync.start(follower)
        XCTAssertEqual(follower.currentRate, 1.2, accuracy: 1e-4)
        deck.setRate(1.2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(follower.basePlaybackRate, 1.2, accuracy: 1e-4)
        XCTAssertEqual(follower.currentRate, 1.44, accuracy: 1e-4)
        deck.setRate(1)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(follower.currentRate, 1.2, accuracy: 1e-4)
    }

    func testHotCuesMarkersAndRangeLiveOnTheTab() {
        deck.connectBrowserInput(tab: tab)
        report(playing: false, time: 45)
        page.scripts.removeAll()

        deck.triggerHotCue(at: 0)
        XCTAssertEqual(tab.hotCues[0] ?? -1, 0.25, accuracy: 0.01)
        XCTAssertEqual(deck.hotCues[0] ?? -1, 0.25, accuracy: 0.01)

        deck.seek(toNormalized: 0.8)
        page.scripts.removeAll()
        deck.triggerHotCue(at: 0)
        XCTAssertEqual(scripts(containing: "__vjdeckSeek(45").count, 1)
        XCTAssertEqual(scripts(containing: "__vjdeckSetPlaying(true)").count, 1)

        deck.toggleMarker(at: 0.6)
        XCTAssertEqual(tab.markers, [0.6])

        deck.setPlaybackRangeEdge(.start, to: 0.1)
        XCTAssertEqual(tab.playbackRange, PlaybackRange(start: 0.1, end: 1))
        XCTAssertEqual(scripts(containing: "__vjdeckSetPlaybackRange(0.1, 1.0)").count, 1)

        // A second Deck routed to the same tab sees them too.
        let other = PlayerViewModel()
        defer { other.cleanup() }
        other.connectBrowserInput(tab: tab)
        XCTAssertEqual(other.hotCues[0] ?? -1, 0.25, accuracy: 0.01)
        XCTAssertEqual(other.markers, [0.6])
        XCTAssertEqual(other.playbackRange, PlaybackRange(start: 0.1, end: 1))

        // Another video in the tab drops them.
        browser.handleAddressChange("https://example.com/a", for: tab.id)
        browser.handleAddressChange("https://example.com/b", for: tab.id)
        settle()
        XCTAssertNil(tab.playbackRange)
        XCTAssertEqual(deck.hotCues, HotCueSlots.empty)
        XCTAssertTrue(deck.markers.isEmpty)
        XCTAssertNil(deck.playbackRange)
    }

    /// The page moves on to its next video while a range bracket is held on the Deck.
    func testABracketDragDoesNotReachTheTabsNextVideo() {
        deck.connectBrowserInput(tab: tab)
        browser.handleAddressChange("https://example.com/a", for: tab.id)
        report(playing: false, time: 30)
        let bar = DeckOverviewBarView(player: deck, sync: nil, waveform: Just(nil).eraseToAnyPublisher(), showsHint: false)
        bar.frame = NSRect(x: 0, y: 0, width: 200, height: DeckOverviewBarView.height)
        bar.reconcile()
        bar.beginDrag(atX: 0)
        bar.continueDrag(toX: 40)
        // The same video's reports leave the drag alone.
        report(playing: false, time: 31)
        bar.continueDrag(toX: 60)
        XCTAssertEqual(tab.playbackRange?.start ?? 0, 0.3, accuracy: 1e-9)

        browser.handleAddressChange("https://example.com/b", for: tab.id)
        report(playing: false, time: 1, duration: 95)
        XCTAssertTrue(deck.hasSeekableTimeline)
        XCTAssertNil(tab.playbackRange)
        bar.continueDrag(toX: 80)
        bar.endDrag(atX: 80)
        XCTAssertNil(tab.playbackRange)
    }

    /// Sets the Deck rate fader range for this test and puts the user's setting back afterwards.
    private func setRateRange(_ percent: Int) {
        let settings = AppSettings.shared
        let key = DeckPlaybackRate.rangeDefaultsKey
        // The raw stored value, which may be one `AppSettings` reads as the default.
        let stored = UserDefaults.standard.object(forKey: key) as? Int
        let previous = settings.playbackRateRangePercent
        addTeardownBlock { @MainActor in
            settings.playbackRateRangePercent = previous
            if let stored {
                UserDefaults.standard.set(stored, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        settings.playbackRateRangePercent = percent
    }

    func testNarrowingRateRangePullsDeckRateIn() {
        setRateRange(50)
        deck.setBasePlaybackRate(1.4)
        XCTAssertEqual(deck.basePlaybackRate, 1.4, accuracy: 0.001)

        setRateRange(10)
        XCTAssertEqual(deck.basePlaybackRate, 1.1, accuracy: 0.001)
        XCTAssertEqual(deck.currentRate, 1.1, accuracy: 0.001)

        setRateRange(100)
        deck.setBasePlaybackRate(3)
        XCTAssertEqual(deck.basePlaybackRate, 2.0, accuracy: 0.001)
    }

    func testRateRangeChangeShowsLinkedTabRateWithoutChangingIt() {
        setRateRange(10)
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: false, time: 10, rate: 1.5)
        XCTAssertEqual(tab.playbackRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(deck.basePlaybackRate, 1.1, accuracy: 0.001)
        page.scripts.removeAll()

        // A paused tab sends no new state; the fader still follows the wider range.
        setRateRange(50)
        XCTAssertEqual(deck.basePlaybackRate, 1.5, accuracy: 0.001)

        setRateRange(6)
        XCTAssertEqual(deck.basePlaybackRate, 1.06, accuracy: 0.001)
        XCTAssertEqual(tab.playbackRate, 1.5, accuracy: 0.001)
        XCTAssertTrue(scripts(containing: "__vjdeckSetPlaybackRate").isEmpty)
    }

    func testDisconnectRestoresDeckSettings() {
        deck.isLooping = false
        deck.volume = 0.8
        deck.setBasePlaybackRate(0.95)

        deck.connectBrowserInput(tab: tab)
        report(playing: true, time: 10)
        XCTAssertTrue(deck.isLooping)
        XCTAssertEqual(deck.volume, 1.0, accuracy: 0.001)
        XCTAssertEqual(deck.basePlaybackRate, 1.0, accuracy: 0.001)

        deck.disconnectBrowserInput()
        XCTAssertNil(deck.linkedBrowserTab)
        XCTAssertFalse(deck.browserVideoLinked)
        XCTAssertEqual(deck.playbackState, .idle)
        XCTAssertEqual(deck.durationSeconds, 0)
        XCTAssertFalse(deck.isLooping)
        XCTAssertEqual(deck.volume, 0.8, accuracy: 0.001)
        XCTAssertEqual(deck.basePlaybackRate, 0.95, accuracy: 0.001)
        // The tab keeps its own state.
        XCTAssertTrue(tab.isLooping)

        // Detached decks no longer touch the tab.
        page.scripts.removeAll()
        deck.togglePlayPause()
        deck.isLooping = true
        XCTAssertTrue(page.scripts.isEmpty)
    }

    func testControlsDoNothingWithoutVideo() {
        deck.connectBrowserInput(tab: tab)
        page.scripts.removeAll()
        deck.togglePlayPause()
        XCTAssertFalse(deck.seek(toNormalized: 0.5))
        deck.triggerHotCue(at: 0)
        XCTAssertTrue(page.scripts.isEmpty)
        XCTAssertEqual(tab.hotCues, HotCueSlots.empty)
    }
}

private final class LinkRecordingPageController: WebBrowserPageController {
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
