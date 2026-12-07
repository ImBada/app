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
