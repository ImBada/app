import AppKit
import XCTest

/// The Master Output window's content and the views that show Master's picture.
@MainActor
final class MasterOutputWindowViewTests: XCTestCase {
    private var restoreMaster: (() -> Void)?
    private var model: MasterOutputViewModel!
    private var midi: MIDIViewModel!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        try await super.setUp()
        // Menu items send their actions through it.
        _ = NSApplication.shared
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        PlaylistViewModel.shared.activeDecks = [1: PlayerViewModel(), 2: PlayerViewModel()]
        model = MasterOutputViewModel()
        midi = MIDIViewModel(deck: 5, liveInputsEnabled: false)
    }

    override func tearDown() async throws {
        midi.cancelMapping()
        windows.forEach { $0.close() }
        windows = []
        model = nil
        midi = nil
        FXStorage.flush()
        restoreMaster?()
        restoreMaster = nil
        try await super.tearDown()
    }

    private func makeView(size: NSSize = NSSize(width: 960, height: 580),
                          actions: MasterOutputWindowView.Actions = .init()) -> MasterOutputWindowView {
        let view = MasterOutputWindowView(viewModel: model, midi: midi, preview: NSView(), actions: actions)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        windows.append(window)
        return view
    }

    /// Lets the view update, which it does on the next turn.
    private func nextTurn() {
        let turn = expectation(description: "next main-queue turn")
        DispatchQueue.main.async { turn.fulfill() }
        wait(for: [turn], timeout: 5)
    }

    private func event(_ type: NSEvent.EventType, _ point: NSPoint, in view: NSView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    // MARK: Header

    func testTheHeaderButtonsShowAndChangeMastersState() {
        var opened: [String] = []
        let view = makeView(actions: .init(openLayers: { opened.append("Layers") }, openEffects: { opened.append("Effects") }))
        XCTAssertFalse(view.layersButton.isActive)
        view.layersButton.press(option: false)
        XCTAssertFalse(model.isLayersModeEnabled)
        view.layersButton.press(option: true)
        XCTAssertTrue(model.isLayersModeEnabled)
        nextTurn()
        XCTAssertTrue(view.layersButton.isActive)
        let menu = view.layersButton.makeMenu()
        XCTAssertEqual(menu.items.map(\.title), ["Open Layers Window", "Turn Off Layers Mode"])
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 1)
        nextTurn()
        XCTAssertFalse(model.isLayersModeEnabled)
        XCTAssertEqual(view.layersButton.makeMenu().items.last?.title, "Turn On Layers Mode")

        view.effectsButton.pressed()
        XCTAssertEqual(opened, ["Layers", "Layers", "Effects"])
        model.setFXChain(FXChain([FXInstance(.invert)]))
        nextTurn()
        XCTAssertTrue(view.effectsButton.isActive)

        view.blendModePill.makeMenu().performActionForItem(at: 1)
        XCTAssertEqual(model.blendMode, MasterBlendMode.allCases[1])
        nextTurn()
        XCTAssertEqual(view.blendModePill.selection, MasterBlendMode.allCases[1])
    }

    /// The button in a window of its own: a release build leaves it out of the header.
    private func makeLayersButton() -> (button: MasterLayersButton, window: NSWindow) {
        let button = MasterLayersButton()
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: button.intrinsicContentSize), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        button.frame = NSRect(origin: .zero, size: button.intrinsicContentSize)
        window.contentView = button
        windows.append(window)
        return (button, window)
    }

    /// The pointer can leave while the right-click menu is open, which the button never hears.
    func testTheLayersButtonDimsWhenItsMenuClosesWithThePointerAway() throws {
        let (button, window) = makeLayersButton()
        let resting = button.fillColor
        // Off every screen, so the pointer is not over it.
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        let event = try event(.leftMouseDown, .zero, in: button)
        button.mouseEntered(with: event)
        XCTAssertTrue(button.isHovering)
        XCTAssertNotEqual(button.fillColor, resting)
        button.didCloseMenu(try XCTUnwrap(button.menu(for: event)), with: event)
        XCTAssertFalse(button.isHovering)
        XCTAssertEqual(button.fillColor, resting)
    }

    /// Right-clicked from another app the button is not lit, and there it would not hear the pointer leave.
    func testTheLayersButtonDoesNotLightUpWhenItsMenuCloses() throws {
        let (button, window) = makeLayersButton()
        // Under the pointer, wherever it is.
        let pointer = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(x: pointer.x - window.frame.width / 2, y: pointer.y - window.frame.height / 2))
        let event = try event(.leftMouseDown, .zero, in: button)
        button.updateHoverFromPointer()
        XCTAssertTrue(button.isHovering)
        button.mouseExited(with: event)
        XCTAssertFalse(button.isHovering)
        button.didCloseMenu(try XCTUnwrap(button.menu(for: event)), with: event)
        XCTAssertFalse(button.isHovering)
    }

    /// The screen in use is checked and ends the output, as "Exit Fullscreen" does.
    func testTheFullscreenMenuGoesToAScreenAndBack() throws {
        let screen = try XCTUnwrap(model.availableScreens.first)
        let id = try XCTUnwrap(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
        var shown: [NSScreen?] = []
        let view = makeView(actions: .init(goFullscreen: { shown.append($0) }, exitFullscreen: { shown.append(nil) }))
        var menu = view.makeFullscreenMenu()
        XCTAssertEqual(menu.items.map(\.title), model.availableScreens.map(\.localizedName))
        XCTAssertTrue(menu.items.allSatisfy { $0.state == .off })
        menu.performActionForItem(at: 0)
        XCTAssertEqual(shown, [screen])

        model.fullscreenDisplayID = id
        nextTurn()
        XCTAssertTrue(view.fullscreenButton.isActive)
        menu = view.makeFullscreenMenu()
        XCTAssertEqual(menu.items.first?.title, "Exit Fullscreen")
        XCTAssertEqual(menu.items[2].state, .on)
        menu.performActionForItem(at: 0)
        menu.performActionForItem(at: 2)
        XCTAssertEqual(shown, [screen, nil, nil])
    }

    // MARK: Decks

    func testTheDeckPopUpsListTheOpenDecksAndChooseOne() throws {
        model.setDeckA(1)
        model.setDeckB(nil)
        let view = makeView()
        XCTAssertEqual(view.deckAPopUp.itemTitles, ["None", "Deck 1", "Deck 2"])
        XCTAssertEqual(view.deckAPopUp.titleOfSelectedItem, "Deck 1")
        XCTAssertEqual(view.deckBPopUp.titleOfSelectedItem, "None")

        try XCTUnwrap(view.deckBPopUp.menu).performActionForItem(at: 2)
        XCTAssertEqual(model.deckB, 2)
        XCTAssertEqual(model.deckA, 1)
        try XCTUnwrap(view.deckAPopUp.menu).performActionForItem(at: 0)
        XCTAssertNil(model.deckA)

        // Set elsewhere, and to a deck that is not open.
        model.setDeckA(2)
        model.setDeckB(4)
        nextTurn()
        XCTAssertEqual(view.deckAPopUp.titleOfSelectedItem, "Deck 2")
        XCTAssertNil(view.deckBPopUp.selectedItem)
        PlaylistViewModel.shared.activeDecks[4] = PlayerViewModel()
        nextTurn()
        nextTurn()
        XCTAssertEqual(view.deckBPopUp.itemTitles, ["None", "Deck 1", "Deck 2", "Deck 4"])
        XCTAssertEqual(view.deckBPopUp.titleOfSelectedItem, "Deck 4")
    }

    // MARK: Faders

    func testTheOpacityFaderFollowsADrag() throws {
        model.masterOpacity = 1
        let view = makeView()
        let fader = view.opacityFader
        XCTAssertEqual(fader.knobRect.minY, 0)
        let middle = NSPoint(x: 14, y: fader.bounds.midY)
        fader.mouseDown(with: try event(.leftMouseDown, middle, in: fader))
        XCTAssertEqual(model.masterOpacity, 0.5, accuracy: 0.001)
        XCTAssertEqual(fader.knobRect.midY, middle.y, accuracy: 0.01)
        XCTAssertTrue(midi.isLocallyEditing(.masterOpacity))
        fader.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: 14, y: fader.bounds.maxY + 40), in: fader))
        XCTAssertEqual(model.masterOpacity, 0)
        XCTAssertEqual(fader.knobRect.maxY, fader.bounds.maxY)
        fader.mouseUp(with: try event(.leftMouseUp, middle, in: fader))
        XCTAssertFalse(midi.isLocallyEditing(.masterOpacity))
        nextTurn()
        XCTAssertEqual(view.toggleButton.symbolName, "eye.slash")
        view.toggleButton.pressed()
        nextTurn()
        XCTAssertGreaterThan(model.masterOpacity, 0)
        XCTAssertEqual(view.toggleButton.symbolName, "eye")
    }

    /// Near an end it goes all the way; a drag the window's closing cuts off ends.
    func testTheCrossfaderSnapsToItsEnds() throws {
        let view = makeView()
        let fader = view.crossfader
        for (x, value) in [(fader.bounds.midX, Float(0.5)), (9.5, 0), (fader.bounds.maxX - 9.5, 1)] {
            fader.mouseDown(with: try event(.leftMouseDown, NSPoint(x: x, y: 14), in: fader))
            XCTAssertEqual(model.crossfade, value, accuracy: 0.001)
        }
        XCTAssertEqual(fader.knobRect.maxX, fader.bounds.maxX)
        XCTAssertTrue(midi.isLocallyEditing(.masterCrossfade))
        view.window?.contentView = nil
        XCTAssertFalse(fader.isEditing)
        XCTAssertFalse(midi.isLocallyEditing(.masterCrossfade))
    }

    func testInMappingModeAClickPicksTheFader() throws {
        model.crossfade = 0.5
        let view = makeView()
        XCTAssertTrue(view.crossfader.mappingOutline.isHidden)
        midi.toggleMappingMode()
        nextTurn()
        for (fader, action) in [(view.crossfader, MIDIAction.masterCrossfade), (view.opacityFader, .masterOpacity)] {
            XCTAssertFalse(fader.mappingOutline.isHidden)
            XCTAssertEqual(fader.toolTip, "Click to assign MIDI CC/OSC → \(action.rawValue)")
            fader.mouseDown(with: try event(.leftMouseDown, NSPoint(x: 2, y: 2), in: fader))
            XCTAssertEqual(midi.pendingAction, action)
            XCTAssertFalse(fader.isEditing)
            nextTurn()
            XCTAssertEqual(fader.toolTip, "Move a MIDI CC or OSC control to assign...")
        }
        XCTAssertEqual(model.crossfade, 0.5)
        XCTAssertEqual(model.masterOpacity, 1)
    }

    /// Each stays lit while the fader is on its way to its end.
    func testTheButtonsFadeToTheirDeck() {
        model.crossfade = 0
        model.fadeBeats = 16
        let view = makeView()
        XCTAssertEqual(view.fadeLengthPill.selection, 16)
        view.toBButton.pressed()
        nextTurn()
        XCTAssertTrue(view.toBButton.isActive)
        XCTAssertFalse(view.toAButton.isActive)
        view.toAButton.pressed()
        nextTurn()
        XCTAssertTrue(view.toAButton.isActive)
        XCTAssertFalse(view.toBButton.isActive)
        // A hand on the fader ends it.
        model.crossfade = 0.5
        nextTurn()
        XCTAssertFalse(view.toAButton.isActive)
    }

    func testTheFXButtonHidesWhileFXIsDisabled() {
        let view = makeView()
        XCTAssertFalse(view.effectsButton.isHidden)
        model.setFXDisabled(true)
        nextTurn()
        XCTAssertTrue(view.effectsButton.isHidden)
        model.setFXDisabled(false)
        nextTurn()
        XCTAssertFalse(view.effectsButton.isHidden)
    }

    // MARK: Layout

    /// The picture keeps its shape, and at the smallest size nothing lies over its neighbor.
    func testTheLayoutHoldsAtAnySize() throws {
        for size in [NSSize(width: 960, height: 580), NSSize(width: 700, height: 900),
                     NSSize(width: MasterOutputWindowView.fullFadeLengthWidth, height: 200),
                     NSSize(width: MasterOutputWindowView.fullHeaderWidth, height: 200), MasterOutputWindowView.minSize] {
            let view = makeView(size: size)
            let picture = try XCTUnwrap(view.subviews.first { type(of: $0) == NSView.self && $0.frame.height > 40 })
            XCTAssertEqual(picture.frame.width * 9 / 16, picture.frame.height, accuracy: 1, "\(size)")
            XCTAssertGreaterThanOrEqual(picture.frame.minY, 35)
            XCTAssertLessThanOrEqual(picture.frame.maxY, size.height - 44)
            XCTAssertLessThanOrEqual(picture.frame.maxX, view.opacityFader.frame.minX)
            // Longer than their knobs, so they still move.
            XCTAssertGreaterThan(view.opacityFader.frame.height, view.opacityFader.knobRect.height + 8)
            XCTAssertGreaterThan(view.crossfader.frame.width, view.crossfader.knobRect.width + 20)

            func shape(_ view: NSView) -> NSRect { view.alignmentRect(forFrame: view.frame) }
            let bar = [view.deckAPopUp, view.toAButton, view.crossfader, view.toBButton, view.deckBPopUp, view.fadeLengthPill]
            let header = [view.blendModePill, view.layersButton, view.effectsButton, view.fullscreenButton, view.mappingButton]
            let subviews = view.subviews
            XCTAssertTrue((bar + header).allSatisfy(subviews.contains))
            for row in [bar, header] {
                for (left, right) in zip(row, row.dropFirst()) {
                    XCTAssertLessThan(shape(left).maxX, shape(right).minX, "\(size): \(left) \(right)")
                }
                XCTAssertLessThanOrEqual(try XCTUnwrap(row.last).frame.maxX, size.width)
            }
        }
    }

    /// The fade length goes first, then the blend mode; both take their words back once there is room.
    func testThePillsAreShortInANarrowWindow() throws {
        let view = makeView()
        let (fade, blend) = (view.fadeLengthPill, view.blendModePill)
        let (fullFade, fullBlend) = (fade.size.width, blend.size.width)
        for (width, isFadeShort, isBlendShort) in [
            (MasterOutputWindowView.minSize.width, true, true), (MasterOutputWindowView.fullHeaderWidth, true, false),
            (MasterOutputWindowView.fullFadeLengthWidth, false, false),
        ] {
            try XCTUnwrap(view.window).setContentSize(NSSize(width: width, height: 200))
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(fade.size.width < fullFade, isFadeShort, "\(width)")
            XCTAssertEqual(blend.size.width < fullBlend, isBlendShort, "\(width)")
            for pill in [fade, blend] as [NSView] {
                XCTAssertEqual(pill.alignmentRect(forFrame: pill.frame).width, pill.intrinsicContentSize.width, "\(width)")
            }
        }
    }

    // MARK: Picture

    private func makePreview(_ renderer: MasterMixerRenderer, kind: MasterPreviewView.Kind) -> MasterPreviewView {
        MasterPreviewView(viewModel: model, renderer: renderer, syphonService: SyphonOutputService(device: renderer.device), kind: kind)
    }

    /// Stopping ends its session at once, so the other view goes on without it.
    func testStoppingAPreviewEndsItsRenderSession() throws {
        guard let renderer = MasterMixerRenderer() else { throw XCTSkip("Metal device or test shader library is unavailable") }
        for kind in [MasterPreviewView.Kind.preview, .output] {
            let preview = makePreview(renderer, kind: kind)
            // Sessions are numbered in order.
            let session = renderer.activate() - 1
            XCTAssertEqual(renderer.role(for: session, period: 1 / 60, isOutput: kind == .output), .render(sharing: false, publishing: true))
            preview.stop()
            XCTAssertEqual(renderer.role(for: session, period: 1 / 60, isOutput: kind == .output), .render(sharing: false, publishing: false))
            renderer.deactivate(renderSessionID: session + 1)
        }
    }

    func testThePreviewFollowsTheOutputResolution() throws {
        guard let renderer = MasterMixerRenderer() else { throw XCTSkip("Metal device or test shader library is unavailable") }
        let settings = AppSettings.shared
        let resolution = settings.masterResolution
        defer { settings.masterResolution = resolution }
        settings.masterResolution = 1080
        let preview = makePreview(renderer, kind: .preview)
        defer { preview.stop() }
        preview.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        preview.layoutSubtreeIfNeeded()
        XCTAssertEqual(preview.metalView.frame, preview.bounds)
        XCTAssertEqual(preview.metalView.metalLayer.drawableSize, CGSize(width: 1920, height: 1080))
        settings.masterResolution = 720
        nextTurn()
        XCTAssertEqual(preview.metalView.metalLayer.drawableSize, CGSize(width: 1280, height: 720))
    }
}
