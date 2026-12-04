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

    // MARK: - Mirror Layer Matching

    func testMirrorLayerMatcherHandlesZoomAndDimensions() {
        // Exact match at 1x zoom
        XCTAssertTrue(
            WebBrowserMirrorLayerMatcher.matches(
                layerFrame: CGRect(x: 0, y: 0, width: 7, height: 5),
                pageZoom: 1.0,
                surfaceWidth: 1920,
                surfaceHeight: 1080,
                surfacePixelFormat: kCVPixelFormatType_32BGRA,
                expectedWidth: 1920,
                expectedHeight: 1080
            )
        )

        // Exact match at 1.5x page zoom (10.5 x 7.5)
        XCTAssertTrue(
            WebBrowserMirrorLayerMatcher.matches(
                layerFrame: CGRect(x: 0, y: 0, width: 10.5, height: 7.5),
                pageZoom: 1.5,
                surfaceWidth: 1280,
                surfaceHeight: 720,
                surfacePixelFormat: kCVPixelFormatType_32BGRA,
                expectedWidth: 1280,
                expectedHeight: 720
            )
        )

        // Rejects wrong dimensions (other layers on page)
        XCTAssertFalse(
            WebBrowserMirrorLayerMatcher.matches(
                layerFrame: CGRect(x: 0, y: 0, width: 7, height: 5),
                pageZoom: 1.0,
                surfaceWidth: 640,
                surfaceHeight: 360,
                surfacePixelFormat: kCVPixelFormatType_32BGRA,
                expectedWidth: 1920,
                expectedHeight: 1080
            )
        )

        // Rejects wrong layer frame
        XCTAssertFalse(
            WebBrowserMirrorLayerMatcher.matches(
                layerFrame: CGRect(x: 0, y: 0, width: 512, height: 360),
                pageZoom: 1.0,
                surfaceWidth: 1920,
                surfaceHeight: 1080,
                surfacePixelFormat: kCVPixelFormatType_32BGRA,
                expectedWidth: 1920,
                expectedHeight: 1080
            )
        )

        // Rejects unsupported pixel format
        XCTAssertFalse(
            WebBrowserMirrorLayerMatcher.matches(
                layerFrame: CGRect(x: 0, y: 0, width: 7, height: 5),
                pageZoom: 1.0,
                surfaceWidth: 1920,
                surfaceHeight: 1080,
                surfacePixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                expectedWidth: 1920,
                expectedHeight: 1080
            )
        )
    }

    // MARK: - Zero-Copy IOSurface Extraction & CVPixelBuffer Wrapping

    func testIOSurfaceExtractorWrapsZeroCopyPixelBuffer() throws {
        let surface = try makeTestIOSurface(width: 64, height: 32, bgra: (12, 180, 240, 255))
        let extracted = try XCTUnwrap(WebBrowserIOSurfaceExtractor.extractSurface(from: surface))
        XCTAssertEqual(IOSurfaceGetWidth(extracted), 64)
        XCTAssertEqual(IOSurfaceGetHeight(extracted), 32)
        XCTAssertEqual(
            WebBrowserIOSurfaceExtractor.metalPixelFormat(for: IOSurfaceGetPixelFormat(extracted)),
            .bgra8Unorm
        )

        let pb = try XCTUnwrap(WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(extracted))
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
        output.deactivate()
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
