import AppKit
import XCTest

@MainActor
final class WebBrowserMIDIControllerTests: XCTestCase {
    private var capture: WebBrowserCaptureService!
    private var viewModel: WebBrowserViewModel!
    private var controller: WebBrowserMIDIController!

    override func setUp() async throws {
        try await super.setUp()
        capture = WebBrowserCaptureService.shared
        viewModel = WebBrowserViewModel(captureService: capture)
        controller = WebBrowserMIDIController(
            viewModel: viewModel,
            midi: MIDIViewModel(deck: MIDIMappingStore.browserDeck, liveInputsEnabled: false)
        )
    }

    override func tearDown() async throws {
        MIDIMappingStore.browser.mappings = [:]
        MIDIViewModel.isTextEntryInWebPage = { _ in false }
        controller = nil
        viewModel = nil
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        try await super.tearDown()
    }

    private func video(
        currentTime: Double = 30,
        duration: Double = 120,
        isPlaying: Bool = true
    ) -> WebBrowserDetectedMedia {
        WebBrowserDetectedMedia(
            sourceMode: .video, sourceWidth: 1920, sourceHeight: 1080,
            isPlaying: isPlaying, isMuted: false, volume: 1, isLooping: false, playbackRate: 1,
            currentTime: currentTime, duration: duration, isLiveStream: false, isAdPlaying: false,
            sourceCount: 1, activeIndex: 0, isCORSBlocked: false
        )
    }

    private func keyEvent(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
        )!
    }

    private func mapKeyA(to action: MIDIAction) {
        MIDIMappingStore.browser.setMapping(MIDIMap(
            action: action,
            keyboardInput: KeyboardInput(keyCode: 0, characters: "a", modifiers: 0)
        ))
    }

    private var slowRate: Double { Double(AppSettings.shared.slowRate) }
    private var fastRate: Double { Double(AppSettings.shared.fastRate) }

    // MARK: - For the Dashboard

    /// Where the bar's controls stand; nil where the bar has them disabled.
    func testValuesAreTheSelectedTabs() async throws {
        let faders: [MIDIAction] = [.playPause, .loopToggle, .playbackRate], tab = viewModel.selectedTab
        XCTAssertEqual(faders.map(controller.value), [nil, nil, nil], "no video yet")
        // The selected tab is followed from the next turn on.
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        tab.volume = 0.4
        XCTAssertEqual(try XCTUnwrap(controller.value(of: .volume)), 0.4, accuracy: 1e-6)
        var changes = 0
        let subscription = controller.midi.valueChanges.sink { changes += 1 }
        defer { subscription.cancel() }
        tab.detectedMedia = video()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertGreaterThan(changes, 0)
        XCTAssertEqual(controller.value(of: .playPause), 1)
        XCTAssertEqual(controller.value(of: .loopToggle), tab.isLooping ? 1 : 0)
        XCTAssertEqual(try XCTUnwrap(controller.value(of: .playbackRate)), Float(WebBrowserTab.normalizedFader(forRate: 1)), accuracy: 1e-6)
        XCTAssertEqual(controller.value(of: .muteToggle), 0)
        tab.volume = 0
        XCTAssertEqual(controller.value(of: .muteToggle), 1, "as its button shows it")
        for target in AppControlTarget.all(on: MIDIMappingStore.browserDeck) where target.action.linkKind != .press {
            XCTAssertNotNil(controller.value(of: target.action), target.action.rawValue)
        }
    }

    /// A Dashboard button held on a tab puts back what was, whenever the page tells of it.
    func testAHoldPutsTheTabBack() throws {
        let app = AppControls(), button = UUID(), tab = viewModel.selectedTab, page = RecordingPageController()
        app.add(controller.midi)
        tab.pageController = page
        tab.detectedMedia = video(isPlaying: false)
        tab.volume = 0.5
        tab.setMuted(true)
        let volume = AppControlTarget(surface: MIDIMappingStore.browserDeck, action: .volume)
        for value: Float in [0, 1] {
            app.hold(volume, at: value, from: button)
            XCTAssertEqual(tab.volume, Double(value))
            app.endHold(volume, from: button)
            XCTAssertEqual(tab.volume, 0.5)
            XCTAssertTrue(tab.isPageMuted, "it was muted before")
        }
        tab.setMuted(false)
        app.hold(volume, at: 0, from: button)
        app.endHold(volume, from: button)
        XCTAssertFalse(tab.isPageMuted)

        // Let go before the page has told that it plays.
        let play = AppControlTarget(surface: MIDIMappingStore.browserDeck, action: .playPause)
        page.scripts = []
        app.hold(play, at: 1, from: button)
        app.endHold(play, from: button)
        XCTAssertEqual(page.scripts.map { $0.contains("SetPlaying(true)") }, [true, false])
        XCTAssertTrue(page.scripts.last?.contains("SetPlaying(false)") ?? false)
    }

    /// Volume up and unmuted by one button, linked either way round.
    func testAHoldOfVolumeAndMutePutsBothBack() throws {
        let app = AppControls(), button = UUID(), tab = viewModel.selectedTab
        app.add(controller.midi)
        tab.volume = 0.5
        tab.setMuted(true)
        let volume = AppControlTarget(surface: MIDIMappingStore.browserDeck, action: .volume)
        let mute = AppControlTarget(surface: MIDIMappingStore.browserDeck, action: .muteToggle)
        let orders: [[(AppControlTarget, Float)]] = [[(volume, 1), (mute, 0)], [(mute, 0), (volume, 1)]]
        for order in orders {
            for (target, value) in order { app.hold(target, at: value, from: button) }
            XCTAssertEqual(tab.volume, 1)
            XCTAssertFalse(tab.isPageMuted)
            for (target, _) in order { app.endHold(target, from: button) }
            XCTAssertEqual(tab.volume, 0.5)
            XCTAssertTrue(tab.isPageMuted)
        }
    }

    /// The hold ends on its tab when another is selected.
    func testAHoldEndsWithItsTab() throws {
        let app = AppControls(), button = UUID(), first = viewModel.selectedTab
        app.add(controller.midi)
        let second = viewModel.openNewTab()
        XCTAssertFalse(first === second)
        viewModel.selectTab(first.id)
        first.volume = 0.5
        second.volume = 0.8
        let volume = AppControlTarget(surface: MIDIMappingStore.browserDeck, action: .volume)
        app.hold(volume, at: 0, from: button)
        viewModel.selectTab(second.id)
        XCTAssertEqual([first.volume, second.volume], [0.5, 0.8])
        app.endHold(volume, from: button)
        XCTAssertEqual([first.volume, second.volume], [0.5, 0.8])
        // Closed, there is nothing to put back.
        app.hold(volume, at: 0, from: button)
        XCTAssertTrue(viewModel.closeTab(second.id))
        app.endHold(volume, from: button)
        XCTAssertTrue(viewModel.selectedTab === first)
        XCTAssertEqual(first.volume, 0.5)
    }

    /// The same through a deck that shows the tab.
    func testAHoldPutsARoutedTabBack() throws {
        let deck = DeckController(midi: MIDIViewModel(deck: 1, liveInputsEnabled: false))
        deck.start()
        defer { deck.stop() }
        let app = AppControls(), button = UUID(), tab = viewModel.selectedTab, page = RecordingPageController()
        app.add(deck.midi)
        tab.pageController = page
        tab.detectedMedia = video(isPlaying: false)
        tab.volume = 0.5
        tab.setMuted(true)
        XCTAssertTrue(deck.player.connectBrowserInput(tab: tab))
        let surface = deck.player.syphonInstanceNumber
        let volume = AppControlTarget(surface: surface, action: .volume)
        XCTAssertEqual(app.value(of: volume), 0.5)
        app.hold(volume, at: 0, from: button)
        XCTAssertEqual(tab.volume, 0)
        app.endHold(volume, from: button)
        XCTAssertEqual(tab.volume, 0.5)
        XCTAssertTrue(tab.isPageMuted)
        let play = AppControlTarget(surface: surface, action: .playPause)
        XCTAssertEqual(app.value(of: play), 0)
        page.scripts = []
        app.hold(play, at: 1, from: button)
        app.endHold(play, from: button)
        XCTAssertEqual(page.scripts.filter { $0.contains("SetPlaying") }.map { $0.contains("(true)") }, [true, false])
        deck.player.disconnectBrowserInput()
        XCTAssertNil(app.value(of: play), "nothing to play")
    }

    // MARK: - Mapping Store

    func testBrowserHasItsOwnStoreWithTheBarsActions() {
        XCTAssertTrue(MIDIMappingStore.forDeck(MIDIMappingStore.browserDeck) === MIDIMappingStore.browser)
        XCTAssertEqual(MIDIMappingStore.browser.deck, MIDIMappingStore.browserDeck)

        let actions = MIDIAction.Category.browser.actions
        XCTAssertEqual(actions, [
            .playPause, .cue, .loopToggle, .seekBackward, .seekForward,
            .nudgeSlow, .playbackRateReset, .nudgeFast, .playbackRate,
            .muteToggle, .volume,
        ])
        // The seek buttons take notes and keys; the faders need a CC.
        for action in [MIDIAction.seekBackward, .seekForward] {
            XCTAssertFalse(action.requiresMIDICC)
            XCTAssertFalse(MIDIAction.Category.transport.actions.contains(action))
        }
        XCTAssertTrue(MIDIAction.playbackRate.requiresMIDICC)
        XCTAssertTrue(MIDIAction.volume.requiresMIDICC)
    }

    // MARK: - Actions

    func testButtonsActOnTheSelectedTab() {
        let tab = viewModel.selectedTab
        tab.detectedMedia = video(currentTime: 30)
        tab.setLoop(false)

        controller.handlePress(.seekBackward)
        XCTAssertEqual(tab.detectedMedia?.currentTime, 25)
        controller.handlePress(.seekForward)
        controller.handlePress(.seekForward)
        XCTAssertEqual(tab.detectedMedia?.currentTime, 35)

        controller.handlePress(.loopToggle)
        XCTAssertTrue(tab.isLooping)

        tab.setPlaybackRate(1.5)
        controller.handlePress(.playbackRateReset)
        XCTAssertEqual(tab.playbackRate, 1.0)

        controller.handlePress(.muteToggle)
        XCTAssertTrue(tab.isPageMuted)
    }

    func testControlsDisabledWithoutAVideoIgnoreInput() {
        let tab = viewModel.selectedTab
        tab.detectedMedia = nil
        tab.setLoop(false)

        controller.handlePress(.loopToggle)
        controller.handlePress(.nudgeFast)
        controller.handleValue(.playbackRate, value: 1)
        XCTAssertFalse(tab.isLooping)
        XCTAssertNil(tab.activeNudgeRate)
        XCTAssertEqual(tab.playbackRate, 1.0)

        // Mute and volume work without media, like the bar's controls.
        controller.handleValue(.volume, value: 0.4)
        XCTAssertEqual(tab.volume, 0.4, accuracy: 0.001)
    }

    func testMappedInputLoadsADeferredPage() {
        viewModel.deferPageLoad()
        controller.handlePress(.playPause)
        XCTAssertFalse(viewModel.isPageLoadDeferred)

        viewModel.deferPageLoad()
        controller.handleValue(.volume, value: 0.5)
        XCTAssertFalse(viewModel.isPageLoadDeferred)

        // Input the browser does not take while its window is closed loads nothing.
        viewModel.deferPageLoad()
        controller.isEnabled = { false }
        controller.handlePress(.playPause)
        XCTAssertTrue(viewModel.isPageLoadDeferred)
    }

    func testFadersFollowTheBarsScale() {
        let tab = viewModel.selectedTab
        tab.detectedMedia = video()

        controller.handleValue(.playbackRate, value: 1)
        XCTAssertEqual(tab.playbackRate, 2.0, accuracy: 0.001)
        controller.handleValue(.playbackRate, value: 0.52)
        XCTAssertEqual(tab.playbackRate, 1.0, accuracy: 0.001, "the center detent snaps to 1.00×")
        controller.handleValue(.playbackRate, value: 0)
        XCTAssertEqual(tab.playbackRate, 0.25, accuracy: 0.001)

        XCTAssertEqual(WebBrowserTab.snappedRate(forNormalizedFader: 0.75), 1.5, accuracy: 0.001)
        XCTAssertEqual(WebBrowserTab.snappedRate(forNormalizedFader: 0.26), 0.65, accuracy: 0.001)
    }

    func testOverlappingNudgesHandOverAndEnd() {
        let tab = viewModel.selectedTab
        tab.detectedMedia = video()

        controller.handlePress(.nudgeSlow)
        XCTAssertEqual(tab.activeNudgeRate, slowRate)
        controller.handlePress(.nudgeFast)
        XCTAssertEqual(tab.activeNudgeRate, fastRate)
        controller.handleRelease(.nudgeFast)
        XCTAssertEqual(tab.activeNudgeRate, slowRate, "the still-held Slow takes over")
        controller.handleRelease(.nudgeSlow)
        XCTAssertNil(tab.activeNudgeRate)
    }

    func testHoldsEndOnTheTabTheyStartedOn() {
        let first = viewModel.selectedTab
        first.detectedMedia = video()
        controller.handlePress(.nudgeSlow)
        controller.handlePress(.nudgeFast)

        let second = viewModel.openNewTab()
        second.detectedMedia = video()
        XCTAssertTrue(viewModel.selectedTab === second)

        controller.handleRelease(.nudgeFast)
        XCTAssertNil(first.activeNudgeRate, "a background tab is not nudged again")
        controller.handleRelease(.nudgeSlow)
        XCTAssertNil(first.activeNudgeRate)
        XCTAssertNil(second.activeNudgeRate)
    }

    func testInputIsIgnoredWhileTheWindowIsClosed() {
        let tab = viewModel.selectedTab
        tab.detectedMedia = video(currentTime: 30)
        controller.isEnabled = { false }

        controller.handlePress(.seekForward)
        controller.handlePress(.muteToggle)
        controller.handleValue(.volume, value: 0.2)
        XCTAssertEqual(tab.detectedMedia?.currentTime, 30)
        XCTAssertFalse(tab.isPageMuted)
        XCTAssertEqual(tab.volume, 1.0)
    }

    func testReleasingHeldInputsEndsNudgeAndCue() {
        let tab = viewModel.selectedTab
        // Paused: CUE previews while held.
        tab.detectedMedia = video(currentTime: 10, isPlaying: false)

        controller.handlePress(.cue)
        controller.handlePress(.nudgeFast)
        XCTAssertTrue(tab.isCueHeld)
        XCTAssertNotNil(tab.activeNudgeRate)

        controller.releaseHeldInputs()
        XCTAssertFalse(tab.isCueHeld)
        XCTAssertNil(tab.activeNudgeRate)
    }

    // MARK: - Keyboard

    func testMappedKeysStayWithTheAppWhileTheBrowserIsClosed() {
        mapKeyA(to: .seekForward)
        controller.isEnabled = { false }
        XCTAssertFalse(controller.midi.processKeyboardEventForTesting(keyEvent(.keyDown)), "not consumed")
        XCTAssertFalse(controller.midi.processKeyboardEventForTesting(keyEvent(.keyUp)))

        controller.isEnabled = { true }
        XCTAssertTrue(controller.midi.processKeyboardEventForTesting(keyEvent(.keyDown)))
        XCTAssertTrue(controller.midi.processKeyboardEventForTesting(keyEvent(.keyUp)))
    }

    func testKeysTypedIntoAPageTextFieldReachThePage() {
        let tab = viewModel.selectedTab
        tab.detectedMedia = video()
        mapKeyA(to: .muteToggle)
        MIDIViewModel.isTextEntryInWebPage = { _ in true }

        XCTAssertFalse(controller.midi.processKeyboardEventForTesting(keyEvent(.keyDown)))
        XCTAssertFalse(controller.midi.processKeyboardEventForTesting(keyEvent(.keyUp)))
        XCTAssertFalse(tab.isPageMuted)
    }

    func testTrackerReportsTextFieldFocus() {
        let tab = viewModel.selectedTab
        viewModel.handleTrackerMessage(["found": false, "editingText": true], for: tab.id)
        XCTAssertTrue(tab.isEditingText)
        viewModel.handleTrackerMessage(["found": false], for: tab.id)
        XCTAssertFalse(tab.isEditingText)

        viewModel.handleTrackerMessage(["found": false, "editingText": true], for: tab.id)
        viewModel.handleNavigationStart(for: tab.id)
        XCTAssertFalse(tab.isEditingText, "a new page starts without a focused field")
    }
}
