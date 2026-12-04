import CoreVideo
import IOSurface
import Metal
import XCTest

final class WebBrowserDeckTests: XCTestCase {
    // MARK: - URL Resolver

    func testURLResolverNormalization() {
        XCTAssertEqual(
            WebBrowserURLResolver.resolve("https://www.youtube.com/watch?v=123")?.absoluteString,
            "https://www.youtube.com/watch?v=123"
        )
        XCTAssertEqual(
            WebBrowserURLResolver.resolve("youtube.com/live")?.absoluteString,
            "https://youtube.com/live"
        )
        XCTAssertEqual(
            WebBrowserURLResolver.resolve("localhost:3000/stage")?.absoluteString,
            "http://localhost:3000/stage"
        )
        XCTAssertEqual(
            WebBrowserURLResolver.resolve("127.0.0.1:8080")?.absoluteString,
            "http://127.0.0.1:8080"
        )
        XCTAssertNil(WebBrowserURLResolver.resolve("   \n  "))

        let searchURL = WebBrowserURLResolver.resolve("ambient vj visuals")
        XCTAssertEqual(searchURL?.host, "www.google.com")
        XCTAssertEqual(searchURL?.path, "/search")
        let query = URLComponents(url: searchURL!, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "q" })?.value
        XCTAssertEqual(query, "ambient vj visuals")
    }

    // MARK: - Zero-Copy IOSurface Extraction & CVPixelBuffer Wrapping

    func testIOSurfaceExtractorWrapsZeroCopyPixelBuffer() throws {
        let surface = try makeTestIOSurface(width: 64, height: 32, bgra: (12, 180, 240, 255))
        XCTAssertEqual(
            WebBrowserIOSurfaceExtractor.metalPixelFormat(for: IOSurfaceGetPixelFormat(surface)),
            .bgra8Unorm
        )
        XCTAssertNil(
            WebBrowserIOSurfaceExtractor.metalPixelFormat(for: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        )

        let pb = try XCTUnwrap(WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface))
        XCTAssertEqual(CVPixelBufferGetWidth(pb), 64)
        XCTAssertEqual(CVPixelBufferGetHeight(pb), 32)

        // Verify zero-copy: the CVPixelBuffer must reference the exact same IOSurface!
        let wrappedSurface = try XCTUnwrap(CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue())
        XCTAssertEqual(IOSurfaceGetID(wrappedSurface), IOSurfaceGetID(surface))

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual([base[0], base[1], base[2], base[3]], [12, 180, 240, 255])
    }

    // MARK: - Deck & Master Output Integration

    @MainActor
    func testPlayerViewModelBrowserInputLifecycle() throws {
        let capture = WebBrowserCaptureService.shared
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer {
            PlaylistViewModel.shared.activeDecks = previousDecks
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        let surface = try makeTestIOSurface(width: 32, height: 18, bgra: (0, 255, 0, 255))
        let pb = try XCTUnwrap(WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface))
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        PlaylistViewModel.shared.activeDecks = [1: deck]

        let browserVM = WebBrowserViewModel(captureService: capture)
        let tab1 = browserVM.selectedTab
        tab1.title = "Live YouTube Set"
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb, pageTitle: "Live YouTube Set", tabID: tab1.id)

        XCTAssertEqual(browserVM.availableDeckNumbers, [1])
        XCTAssertTrue(browserVM.routedDeckNumbers.isEmpty)

        browserVM.toggleDeckRouting(1)
        XCTAssertTrue(deck.browserInputActive)
        XCTAssertEqual(deck.browserInputTabID, tab1.id)
        XCTAssertEqual(deck.browserInputTitle, "Live YouTube Set")
        XCTAssertTrue(deck.hasPreviewContent)
        XCTAssertTrue(deck.isLiveExternalInputForDisplayLink)
        XCTAssertTrue(deck.copyMediaFrameSnapshot().pixelBuffer === pb)
        XCTAssertEqual(browserVM.routedDeckNumbers, [1])
        XCTAssertEqual(browserVM.deckNumbers(for: tab1.id), [1])

        // Closing the browser automatically disconnects the deck.
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        XCTAssertFalse(deck.browserInputActive)
        XCTAssertNil(deck.copyMediaFrameSnapshot().pixelBuffer)
        XCTAssertTrue(browserVM.routedDeckNumbers.isEmpty)
    }

    @MainActor
    func testMasterOutputViewModelBrowserSourceSelectionAndCleanup() {
        let capture = WebBrowserCaptureService.shared
        let defaults = UserDefaults.standard
        let savedA = defaults.object(forKey: "masterOutputDeckA")
        let savedB = defaults.object(forKey: "masterOutputDeckB")
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer {
            PlaylistViewModel.shared.activeDecks = previousDecks
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
            for (key, value) in [("masterOutputDeckA", savedA), ("masterOutputDeckB", savedB)] {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }

        PlaylistViewModel.shared.activeDecks = [:]
        capture.setStateForTesting(isAvailable: true, pixelBuffer: nil)

        let output = MasterOutputViewModel()
        output.activate()
        XCTAssertTrue(output.isBrowserSourceAvailable)

        output.setDeckA(MasterOutputViewModel.browserSourceID)
        let activeSnap = output.renderSnapshot()
        XCTAssertTrue(activeSnap.usesBrowserA)
        XCTAssertFalse(activeSnap.usesBrowserB)
        XCTAssertNil(activeSnap.playerA)

        // Closing browser clears Browser selection in Master Output.
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        XCTAssertFalse(output.isBrowserSourceAvailable)
        XCTAssertNil(output.deckA)
        XCTAssertFalse(output.renderSnapshot().usesBrowserA)

        // ...but keeps it pending and persisted, so it returns with the browser window. Termination
        // closes the browser after Master state was saved, which must not reset it to Deck 1.
        XCTAssertEqual(defaults.integer(forKey: "masterOutputDeckA"), MasterOutputViewModel.browserSourceID)
        capture.setStateForTesting(isAvailable: true, pixelBuffer: nil)
        XCTAssertEqual(output.deckA, MasterOutputViewModel.browserSourceID)
        output.savePersistentState()
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        XCTAssertEqual(defaults.integer(forKey: "masterOutputDeckA"), MasterOutputViewModel.browserSourceID)
        output.deactivate()

        let relaunched = MasterOutputViewModel()
        capture.setStateForTesting(isAvailable: true, pixelBuffer: nil)
        XCTAssertEqual(relaunched.deckA, MasterOutputViewModel.browserSourceID)
        relaunched.deactivate()
    }

    @MainActor
    func testNavigationStartAndSessionResetClearStaleMediaAndFrame() throws {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let surface = try makeTestIOSurface(width: 32, height: 18, bgra: (10, 20, 30, 255))
        let pb = try XCTUnwrap(WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface))

        let vm = WebBrowserViewModel(captureService: capture)
        let tabID = vm.selectedTabID
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb, tabID: tabID)

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "playbackRate": 1.0,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tabID)
        XCTAssertEqual(vm.detectedMedia?.sourceWidth, 1920)
        XCTAssertNotNil(WebBrowserSharedFrameStore.shared.copyLatestPixelBuffer(for: tabID))

        // Starting navigation clears stale video metadata & live frame immediately.
        vm.handleNavigationStart(for: tabID)
        XCTAssertNil(vm.detectedMedia)
        XCTAssertNil(WebBrowserSharedFrameStore.shared.copyLatestPixelBuffer(for: tabID))

        // Re-populate and verify resetSessionState clears state cleanly on window close.
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1280,
            "sourceHeight": 720,
            "isPlaying": true,
            "isMuted": false,
            "playbackRate": 1.5,
            "count": 2,
            "activeIndex": 1,
            "corsBlocked": false,
        ], for: tabID)
        _ = vm.openNewTab(url: URL(string: "https://www.twitch.tv"))
        XCTAssertEqual(vm.tabs.count, 2)
        vm.isEditingAddressBar = true
        vm.resetSessionState()
        XCTAssertEqual(vm.tabs.count, 1)
        XCTAssertNil(vm.detectedMedia)
        XCTAssertFalse(vm.isEditingAddressBar)
        XCTAssertFalse(vm.canGoBack)
        XCTAssertFalse(vm.canGoForward)
        XCTAssertFalse(vm.isLoading)
    }

    @MainActor
    func testPinnedDeckRoutingAcrossMultipleTabs() throws {
        let capture = WebBrowserCaptureService.shared
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer {
            PlaylistViewModel.shared.activeDecks = previousDecks
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        let deck1 = PlayerViewModel()
        let deck2 = PlayerViewModel()
        defer {
            deck1.cleanup()
            deck2.cleanup()
        }
        PlaylistViewModel.shared.activeDecks = [1: deck1, 2: deck2]

        let vm = WebBrowserViewModel(captureService: capture)
        let tab1 = vm.selectedTab
        tab1.title = "Tab One"
        let pb1 = try XCTUnwrap(
            WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(
                try makeTestIOSurface(width: 32, height: 18, bgra: (0, 0, 255, 255))
            )
        )
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb1, pageTitle: "Tab One", tabID: tab1.id)

        // Closing the sole remaining tab returns false so the window can close.
        XCTAssertFalse(vm.closeTab(tab1.id))

        // Pin Tab 1 to Deck 1.
        vm.toggleDeckRouting(1)
        XCTAssertEqual(deck1.browserInputTabID, tab1.id)
        XCTAssertTrue(deck1.copyMediaFrameSnapshot().pixelBuffer === pb1)
        XCTAssertEqual(vm.deckNumbers(for: tab1.id), [1])

        // Open and switch to Tab 2 — Deck 1 MUST stay pinned to Tab 1!
        let tab2 = vm.openNewTab(url: URL(string: "https://www.shadertoy.com"))
        tab2.title = "Tab Two"
        let pb2 = try XCTUnwrap(
            WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(
                try makeTestIOSurface(width: 32, height: 18, bgra: (255, 0, 0, 255))
            )
        )
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb2, pageTitle: "Tab Two", tabID: tab2.id)

        XCTAssertEqual(vm.selectedTabID, tab2.id)
        XCTAssertEqual(deck1.browserInputTabID, tab1.id)
        XCTAssertTrue(deck1.copyMediaFrameSnapshot().pixelBuffer === pb1)
        XCTAssertTrue(vm.liveCompositingTabIDs.contains(tab1.id))
        XCTAssertTrue(vm.liveCompositingTabIDs.contains(tab2.id))

        // Pin Tab 2 to Deck 2 simultaneously — Deck 1 keeps Tab 1, Deck 2 gets Tab 2!
        vm.toggleDeckRouting(2)
        XCTAssertEqual(deck1.browserInputTabID, tab1.id)
        XCTAssertEqual(deck2.browserInputTabID, tab2.id)
        XCTAssertTrue(deck1.copyMediaFrameSnapshot().pixelBuffer === pb1)
        XCTAssertTrue(deck2.copyMediaFrameSnapshot().pixelBuffer === pb2)

        // Manually pressing Deck 1 while on Tab 2 reassigns Deck 1 to Tab 2 (does not disconnect).
        vm.toggleDeckRouting(1)
        XCTAssertTrue(deck1.browserInputActive)
        XCTAssertEqual(deck1.browserInputTabID, tab2.id)
        XCTAssertTrue(deck1.copyMediaFrameSnapshot().pixelBuffer === pb2)
        XCTAssertEqual(vm.deckNumbers(for: tab1.id), [])
        XCTAssertEqual(vm.deckNumbers(for: tab2.id), [1, 2])

        // Pressing Deck 1 again from Tab 2 (which owns Deck 1) disconnects Deck 1.
        vm.toggleDeckRouting(1)
        XCTAssertFalse(deck1.browserInputActive)
        XCTAssertTrue(deck2.browserInputActive)
        XCTAssertEqual(deck2.browserInputTabID, tab2.id)

        // Closing Tab 2 disconnects Deck 2 cleanly while Tab 1 remains open.
        XCTAssertTrue(vm.closeTab(tab2.id))
        XCTAssertFalse(deck2.browserInputActive)
        XCTAssertEqual(vm.selectedTabID, tab1.id)
    }

    @MainActor
    func testConnectBrowserInputRespectsMediaLoadLock() {
        let deck = PlayerViewModel()
        defer { deck.cleanup() }

        deck.playbackState = .playing
        deck.toggleMediaLoadLock()
        XCTAssertTrue(deck.isMediaChangeBlocked)

        XCTAssertFalse(deck.connectBrowserInput())
        XCTAssertFalse(deck.browserInputActive)

        deck.toggleMediaLoadLock()
        XCTAssertTrue(deck.connectBrowserInput())
        XCTAssertTrue(deck.browserInputActive)
    }

    @MainActor
    func testPlaybackControlsTelemetryCueRateAndVolume() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": false,
            "isMuted": false,
            "volume": 0.75,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 42.5,
            "duration": 180.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)

        XCTAssertEqual(tab.detectedMedia?.currentTime, 42.5)
        XCTAssertEqual(tab.detectedMedia?.duration, 180.0)
        XCTAssertEqual(tab.detectedMedia?.isSeekable, true)
        XCTAssertEqual(tab.volume, 0.75, accuracy: 0.001)

        // CUE press while paused captures currentTime as cue point and enters held preview.
        tab.cuePress()
        XCTAssertTrue(tab.isCueHeld)
        XCTAssertEqual(tab.cuePointSeconds, 42.5, accuracy: 0.001)
        tab.cueRelease()
        XCTAssertFalse(tab.isCueHeld)

        // Playback rate clamps within [0.25, 2.0] and resets cleanly to 1.0.
        tab.setPlaybackRate(5.0)
        XCTAssertEqual(tab.playbackRate, WebBrowserTab.maxPlaybackRate)
        tab.setPlaybackRate(0.05)
        XCTAssertEqual(tab.playbackRate, WebBrowserTab.minPlaybackRate)
        tab.resetPlaybackRate()
        XCTAssertEqual(tab.playbackRate, 1.0)

        // Dragging volume up from muted automatically clears mute.
        tab.setMuted(true)
        XCTAssertTrue(tab.isPageMuted)
        tab.setVolume(0.6)
        XCTAssertFalse(tab.isPageMuted)
        XCTAssertEqual(tab.volume, 0.6, accuracy: 0.001)

        // Loop defaults to ON and toggles cleanly.
        XCTAssertTrue(tab.isLooping)
        tab.toggleLoop()
        XCTAssertFalse(tab.isLooping)
        tab.toggleLoop()
        XCTAssertTrue(tab.isLooping)

        // Live stream telemetry marks isSeekable == false.
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1280,
            "sourceHeight": 720,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.6,
            "isLooping": false,
            "playbackRate": 1.0,
            "currentTime": 10.0,
            "duration": 0.0,
            "isLive": true,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)
        XCTAssertEqual(tab.detectedMedia?.isLiveStream, true)
        XCTAssertEqual(tab.detectedMedia?.isSeekable, false)
    }

    @MainActor
    func testPlayDuringCueHoldResumesAfterCueStopButCommitsPreview() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab
        let page = RecordingPageController()
        tab.pageController = page
        func telemetry(playing: Bool, time: Double) -> [String: Any] {
            [
                "found": true, "mode": "video", "sourceWidth": 1920, "sourceHeight": 1080,
                "isPlaying": playing, "isMuted": false, "volume": 1.0, "isLooping": true,
                "playbackRate": 1.0, "currentTime": time, "duration": 180.0, "isLive": false,
                "count": 1, "activeIndex": 0, "corsBlocked": false,
            ]
        }
        let toggle = "__vjdeckTogglePlayPause"

        // CUE while playing stops at the cue point; Play while CUE is still held resumes playback.
        vm.handleTrackerMessage(telemetry(playing: true, time: 30), for: tab.id)
        tab.cuePress()
        XCTAssertTrue(tab.isCueHeld)
        page.scripts.removeAll()
        tab.togglePlayPause()
        XCTAssertTrue(page.scripts.contains { $0.contains(toggle) })
        XCTAssertFalse(tab.isCueHeld)
        tab.cueRelease()

        // CUE held as a preview while paused at the cue: Play commits the (already running) playback,
        // so neither Play nor the later CUE release touches the video.
        vm.handleTrackerMessage(telemetry(playing: false, time: 0), for: tab.id)
        tab.cuePress()
        XCTAssertTrue(tab.isCueHeld)
        page.scripts.removeAll()
        tab.togglePlayPause()
        tab.cueRelease()
        XCTAssertFalse(tab.isCueHeld)
        XCTAssertFalse(page.scripts.contains { $0.contains(toggle) || $0.contains("__vjdeckCueStop") })
    }

    @MainActor
    func testSPAAddressChangeResetsCuePointOnlyForNewDocument() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab
        vm.handleAddressChange("https://www.youtube.com/watch?v=AAA", for: tab.id)
        tab.cuePointSeconds = 42

        // In-page anchor jumps keep the CUE point.
        vm.handleAddressChange("https://www.youtube.com/watch?v=AAA#comments", for: tab.id)
        XCTAssertEqual(tab.cuePointSeconds, 42, accuracy: 0.001)

        // SPA navigation to a different video (no main-frame load start) clears it.
        vm.handleAddressChange("https://www.youtube.com/watch?v=BBB", for: tab.id)
        XCTAssertEqual(tab.cuePointSeconds, 0, accuracy: 0.001)
        XCTAssertFalse(tab.isCueHeld)
        XCTAssertEqual(tab.currentURL?.absoluteString, "https://www.youtube.com/watch?v=BBB")
        XCTAssertEqual(tab.urlText, "https://www.youtube.com/watch?v=BBB")
    }

    @MainActor
    func testMomentarySpeedNudgePreservesBaseRateAndResetsOnTabSwitch() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab1 = vm.selectedTab

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 1.0,
            "isLooping": false,
            "playbackRate": 1.1,
            "currentTime": 30.0,
            "duration": 200.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab1.id)

        XCTAssertEqual(tab1.playbackRate, 1.1, accuracy: 0.001)
        XCTAssertEqual(tab1.effectivePlaybackRate, 1.1, accuracy: 0.001)

        // Right-click CUE placement on timeline clamps to [0, duration].
        tab1.setCuePoint(atNormalized: 0.25)
        XCTAssertEqual(tab1.cuePointSeconds, 50.0, accuracy: 0.001)
        tab1.setCuePoint(atNormalized: 1.5)
        XCTAssertEqual(tab1.cuePointSeconds, 200.0, accuracy: 0.001)

        // Holding Slow nudge overrides effective rate without mutating sustained base rate.
        tab1.beginSpeedNudge(0.8)
        XCTAssertTrue(tab1.isSpeedNudging)
        XCTAssertEqual(tab1.activeNudgeRate ?? -1, 0.8, accuracy: 0.001)
        XCTAssertEqual(tab1.effectivePlaybackRate, 0.8, accuracy: 0.001)
        XCTAssertEqual(tab1.playbackRate, 1.1, accuracy: 0.001)

        // Incoming video telemetry echoing 0.8x during hold MUST NOT overwrite base playbackRate.
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 1.0,
            "isLooping": false,
            "playbackRate": 0.8,
            "currentTime": 31.0,
            "duration": 200.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab1.id)
        XCTAssertEqual(tab1.playbackRate, 1.1, accuracy: 0.001)
        XCTAssertEqual(tab1.effectivePlaybackRate, 0.8, accuracy: 0.001)

        // Releasing restores sustained base rate immediately.
        tab1.endSpeedNudge()
        XCTAssertFalse(tab1.isSpeedNudging)
        XCTAssertNil(tab1.activeNudgeRate)
        XCTAssertEqual(tab1.effectivePlaybackRate, 1.1, accuracy: 0.001)

        // Switching tabs while holding Fast nudge automatically releases it on the outgoing tab.
        tab1.beginSpeedNudge(1.2)
        XCTAssertTrue(tab1.isSpeedNudging)
        let tab2 = vm.openNewTab(url: URL(string: "https://www.vimeo.com"))
        XCTAssertEqual(vm.selectedTabID, tab2.id)
        XCTAssertFalse(tab1.isSpeedNudging)
        XCTAssertNil(tab1.activeNudgeRate)

        // Navigation start also clears any active nudge cleanly.
        tab2.beginSpeedNudge(0.8)
        XCTAssertTrue(tab2.isSpeedNudging)
        vm.handleNavigationStart(for: tab2.id)
        XCTAssertFalse(tab2.isSpeedNudging)
    }

    @MainActor
    func testVolumeZeroUnmuteLoopPersistenceAndOptimisticSeek() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.7,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 20.0,
            "duration": 120.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)

        // Dragging volume to 0 then clicking unmute restores lastNonZeroVolume (0.7).
        tab.setVolume(0.0)
        XCTAssertEqual(tab.volume, 0.0, accuracy: 0.001)
        tab.toggleMute()
        XCTAssertFalse(tab.isPageMuted)
        XCTAssertEqual(tab.volume, 0.7, accuracy: 0.001)

        // Turning Loop OFF is preserved even if a newly loaded page reports default isLooping: true.
        tab.setLoop(false)
        XCTAssertFalse(tab.isLooping)
        vm.handleNavigationStart(for: tab.id)
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.7,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 5.0,
            "duration": 100.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)
        XCTAssertFalse(tab.isLooping)

        // Optimistic seek updates currentTime immediately and resists stale pre-seek telemetry.
        tab.seek(to: 60.0)
        XCTAssertEqual(tab.detectedMedia?.currentTime ?? -1, 60.0, accuracy: 0.001)

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.7,
            "isLooping": false,
            "playbackRate": 1.0,
            "currentTime": 5.2, // stale pre-seek packet
            "duration": 100.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)
        XCTAssertEqual(tab.detectedMedia?.currentTime ?? -1, 60.0, accuracy: 0.001)

        // Once post-seek telemetry catches up near 60s, live tracking resumes immediately.
        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.7,
            "isLooping": false,
            "playbackRate": 1.0,
            "currentTime": 60.4,
            "duration": 100.0,
            "isLive": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)
        XCTAssertEqual(tab.detectedMedia?.currentTime ?? -1, 60.4, accuracy: 0.001)
    }

    @MainActor
    func testCenteredPiecewiseRateFaderMapping() {
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 0.0), 0.25, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 0.5), 1.00, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 1.0), 2.00, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 0.25), 0.625, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.rate(forNormalizedFader: 0.75), 1.50, accuracy: 0.0001)

        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 0.25), 0.0, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 1.00), 0.5, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 2.00), 1.0, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 0.625), 0.25, accuracy: 0.0001)
        XCTAssertEqual(WebBrowserTab.normalizedFader(forRate: 1.50), 0.75, accuracy: 0.0001)
    }

    @MainActor
    func testAdPlayingTelemetryPreservesLoopPreference() {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab
        XCTAssertTrue(tab.isLooping)

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 1.0,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 4.0,
            "duration": 15.0,
            "isLive": false,
            "isAdPlaying": true,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)

        XCTAssertTrue(tab.isLooping)
        XCTAssertEqual(tab.detectedMedia?.isAdPlaying, true)

        vm.handleTrackerMessage([
            "found": true,
            "mode": "video",
            "sourceWidth": 1920,
            "sourceHeight": 1080,
            "isPlaying": true,
            "isMuted": false,
            "volume": 1.0,
            "isLooping": true,
            "playbackRate": 1.0,
            "currentTime": 1.0,
            "duration": 240.0,
            "isLive": false,
            "isAdPlaying": false,
            "count": 1,
            "activeIndex": 0,
            "corsBlocked": false,
        ], for: tab.id)

        XCTAssertTrue(tab.isLooping)
        XCTAssertEqual(tab.detectedMedia?.isAdPlaying, false)
    }

    // MARK: - Helpers

    private func makeTestIOSurface(
        width: Int,
        height: Int,
        bgra: (UInt8, UInt8, UInt8, UInt8)
    ) throws -> IOSurfaceRef {
        let bytesPerRow = width * 4
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: 4,
            .bytesPerRow: bytesPerRow,
            .allocSize: bytesPerRow * height,
            .pixelFormat: Int(kCVPixelFormatType_32BGRA),
        ]
        let surface = try XCTUnwrap(IOSurfaceCreate(props as CFDictionary))
        IOSurfaceLock(surface, [], nil)
        defer { IOSurfaceUnlock(surface, [], nil) }
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        let bpr = IOSurfaceGetBytesPerRow(surface)
        for y in 0..<height {
            let row = base.advanced(by: y * bpr)
            for x in 0..<width {
                row[x * 4 + 0] = bgra.0
                row[x * 4 + 1] = bgra.1
                row[x * 4 + 2] = bgra.2
                row[x * 4 + 3] = bgra.3
            }
        }
        return surface
    }
}

private final class RecordingPageController: WebBrowserPageController {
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
