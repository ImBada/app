import AppKit
import Combine
import ObjectiveC
import XCTest

/// The BPM Clock, Timecode, Cue List, Dashboard and Layers windows: how each opens, closes and is saved. They
/// do most of it alike; what one does its own way has its own test.
@MainActor
final class ToolWindowControllerTests: XCTestCase {
    private static let suite = "ToolWindowControllerTests"
    /// Written out: the user's windows come back from these.
    private static let keys = [
        "BPM Clock": (state: "bpmClockWindowState", lastFrame: "bpmClockLastWindowFrame"),
        "Timecode": (state: "timecodeWindowState", lastFrame: "timecodeLastWindowFrame"),
        "Cue List": (state: "cueListWindowState", lastFrame: "cueListLastWindowFrame"),
        "Clips": (state: "clipsWindowState", lastFrame: "clipsLastWindowFrame"),
        "Dashboard": (state: "dashboardWindowState", lastFrame: "dashboardLastWindowFrame"),
        "Layers": (state: "masterLayersWindowState", lastFrame: "masterLayersLastWindowFrame"),
    ]
    private static let names = ["BPM Clock", "Timecode", "Cue List", "Clips", "Dashboard", "Layers"]

    /// A window's controller, as the app uses it.
    @MainActor
    private struct Subject {
        let name: String
        let controller: any LayoutWindowController & NSWindowDelegate
        let show: () -> Void
        let save: () -> Void
        let midi: MIDIViewModel

        /// As at launch.
        func restore() {
            if let controller = controller as? any RestorableWindowController {
                controller.restoreIfNeeded()
            } else {
                controller.restoreWindow(savedForKey: stateKey)
            }
        }

        var stateKey: String { ToolWindowControllerTests.keys[name]!.state }
        var lastFrameKey: String { ToolWindowControllerTests.keys[name]!.lastFrame }
        var savedState: [Double]? { UserDefaults.standard.array(forKey: stateKey) as? [Double] }
        var savedLastFrame: [Double]? { UserDefaults.standard.array(forKey: lastFrameKey) as? [Double] }
    }

    private var defaults: UserDefaults!
    private var cueListURL: URL!
    private var savedDefaults: [(String, Any?)] = []
    private var restoreMaster: (() -> Void)?
    private var openedWindows: [NSWindow] = []
    private var visibleFrame = NSRect.zero

    override func setUp() async throws {
        try await super.setUp()
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        for keys in Self.keys.values {
            for key in [keys.state, keys.lastFrame] {
                savedDefaults.append((key, UserDefaults.standard.object(forKey: key)))
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        cueListURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/cue-lists.json")
        visibleFrame = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first, "No screen to place the window on").visibleFrame
    }

    override func tearDown() async throws {
        AppTermination.hasBegun = false
        for window in openedWindows {
            window.delegate = nil
            window.close()
        }
        openedWindows = []
        // A save still to come would write after the keys are put back.
        spinMainQueue(for: WindowStateRecorder.settleDelay + 0.1)
        for deck in [MIDIMappingStore.clockDeck, MIDIMappingStore.timecodeDeck, MIDIMappingStore.cueListDeck,
                     MIDIMappingStore.clipsDeck, MIDIMappingStore.masterDeck] {
            MIDIMappingStore.forDeck(deck).isMappingMode = false
        }
        MIDIMappingStore.removeDashboardsForTesting()
        MIDIViewModel.activeMappingDeck = nil
        FXStorage.flush()
        try? FileManager.default.removeItem(at: cueListURL.deletingLastPathComponent())
        defaults.removePersistentDomain(forName: Self.suite)
        for (key, value) in savedDefaults { UserDefaults.standard.set(value, forKey: key) }
        savedDefaults = []
        restoreMaster?()
        restoreMaster = nil
        try await super.tearDown()
    }

    private func makeSubject(_ name: String) -> Subject {
        func midi(_ deck: Int) -> MIDIViewModel { MIDIViewModel(deck: deck, liveInputsEnabled: false) }
        func makeTimecode(_ midi: MIDIViewModel?) -> TimecodeModel {
            TimecodeModel(clock: TimecodeClock { $0 }, midi: midi, defaults: defaults, now: { 1000 })
        }
        switch name {
        case "BPM Clock":
            let midi = midi(MIDIMappingStore.clockDeck)
            let model = BeatClockModel(clock: BeatClock(now: 1000), master: MasterOutputViewModel(),
                                       decks: Just([:]).eraseToAnyPublisher(), midi: midi, now: { 1000 })
            let controller = BeatClockWindowController(model: model)
            return Subject(name: name, controller: controller, show: { controller.showWindow() },
                           save: { controller.saveState() }, midi: midi)
        case "Timecode":
            let midi = midi(MIDIMappingStore.timecodeDeck)
            let controller = TimecodeWindowController(model: makeTimecode(midi))
            return Subject(name: name, controller: controller, show: { controller.showWindow() },
                           save: { controller.saveState() }, midi: midi)
        case "Cue List":
            let midi = midi(MIDIMappingStore.cueListDeck)
            let model = CueListModel(library: CueListLibrary(url: cueListURL), timecode: makeTimecode(nil),
                                     stage: FakeCueStage(), midi: midi, defaults: defaults, now: { 1000 })
            let controller = CueListWindowController(model: model, presets: nil)
            return Subject(name: name, controller: controller, show: { controller.showWindow() },
                           save: { controller.saveState() }, midi: midi)
        case "Clips":
            let midi = midi(MIDIMappingStore.clipsDeck)
            let library = ClipLibrary(url: cueListURL.deletingLastPathComponent().appendingPathComponent("clips.json"), defaults: defaults)
            let model = ClipsModel(library: library, master: MasterOutputViewModel(), midi: midi,
                                   decks: Just([:]).eraseToAnyPublisher(), defaults: defaults)
            let controller = ClipsWindowController(model: model, recent: RecentProfiles([library.id], key: "recent", defaults: defaults))
            return Subject(name: name, controller: controller, show: { controller.showWindow() },
                           save: { controller.saveState() }, midi: midi)
        case "Dashboard":
            let store = DashboardStore(url: cueListURL.deletingLastPathComponent().appendingPathComponent("dashboard.json"))
            let engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false)
            let dashboards = Dashboards(store: store, engine: engine, app: AppControls(), makeMIDI: midi)
            let controller = DashboardWindowController(model: dashboards.frontOrNew, dashboards: dashboards)
            return Subject(name: name, controller: controller, show: { controller.showWindow() },
                           save: { controller.saveState() }, midi: controller.model.midi)
        default:
            let controller = LayersWindowController(viewModel: MasterOutputViewModel())
            return Subject(name: name, controller: controller, show: { controller.showWindow() },
                           save: { controller.saveState() }, midi: midi(MIDIMappingStore.masterDeck))
        }
    }

    private func openWindow(_ subject: Subject) throws -> NSWindow {
        let window = try XCTUnwrap(subject.controller.openWindow, subject.name)
        if !openedWindows.contains(where: { $0 === window }) { openedWindows.append(window) }
        return window
    }

    private func spinMainQueue(for interval: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(interval))
    }

    /// On screen, away from its edges, and as `offset` says away from another.
    private func frame(offset: CGFloat = 0, size: NSSize) -> NSRect {
        NSRect(x: visibleFrame.minX + 60 + offset, y: visibleFrame.maxY - 80 - offset - size.height,
               width: size.width, height: size.height)
    }

    /// A frame of a size `name`'s window can have: Timecode's is fixed, BPM Clock's height is too.
    private func frame(for name: String, offset: CGFloat = 0) -> NSRect {
        switch name {
        case "BPM Clock":
            frame(offset: offset, size: NSSize(width: 350, height: BeatClockWindowView.contentHeight(showsDecks: false)))
        case "Timecode": frame(offset: offset, size: TimecodeWindowView.size)
        default: frame(offset: offset, size: NSSize(width: 420, height: 360))
        }
    }

    private let offScreen = NSRect(x: -100_000, y: -100_000, width: 420, height: 360)

    // MARK: The window

    func testTheWindowsAreSetUpAlike() throws {
        let titled: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        for name in Self.names {
            let subject = makeSubject(name)
            XCTAssertNil(subject.controller.openWindow)
            XCTAssertNil(subject.controller.layoutFrame)
            subject.show()
            let window = try openWindow(subject)
            XCTAssertEqual(window.title, name)
            XCTAssertEqual(window.titleVisibility, .hidden, name)
            XCTAssertTrue(window.titlebarAppearsTransparent, name)
            XCTAssertEqual(window.titlebarSeparatorStyle, .none, name)
            XCTAssertEqual(window.styleMask, name == "Timecode" ? titled : titled.union(.resizable), name)
            XCTAssertFalse(window.isMovable, "\(name): its header moves it")
            XCTAssertEqual(window.standardWindowButton(.zoomButton)?.isHidden, true, name)
            XCTAssertTrue(window.collectionBehavior.contains(.fullScreenNone), name)
            XCTAssertEqual(window.appearance?.name, .darkAqua, name)
            XCTAssertEqual(window.tabbingMode, .disallowed, name)
            XCTAssertFalse(window.isReleasedWhenClosed, name)
            XCTAssertFalse(window.isRestorable, name)
            XCTAssertTrue(window.delegate === subject.controller, name)
            XCTAssertEqual(subject.controller.layoutFrame, window.frame, name)
            switch name {
            case "BPM Clock":
                let height = BeatClockWindowView.contentHeight(showsDecks: false)
                XCTAssertEqual(window.frame.size, NSSize(width: BeatClockWindowView.defaultWidth, height: height))
                XCTAssertEqual(window.minSize, NSSize(width: BeatClockWindowView.minimumWidth, height: height))
                XCTAssertEqual(window.maxSize.height, height)
            case "Timecode":
                XCTAssertEqual(window.frame.size, TimecodeWindowView.size)
            case "Cue List":
                XCTAssertEqual(window.frame.size, CueListWindowView.defaultSize)
                XCTAssertEqual(window.contentMinSize, CueListWindowView.minimumSize)
            case "Clips":
                XCTAssertEqual(window.frame.size, ClipsWindowView.defaultSize)
                XCTAssertEqual(window.contentMinSize, ClipsWindowView.minimumSize)
            case "Dashboard":
                XCTAssertEqual(window.frame.size, DashboardWindowView.defaultSize)
                XCTAssertEqual(window.contentMinSize, DashboardWindowView.minimumSize)
            default:
                XCTAssertEqual(window.frame.size, NSSize(width: 380, height: 320))
                XCTAssertEqual(window.contentMinSize, NSSize(width: 324, height: 180))
            }
        }
    }

    // MARK: Closing and opening again

    func testAClosedWindowOpensAgainWhereItWas() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            subject.show()
            let window = try openWindow(subject)
            let content = window.contentView
            spinMainQueue(for: WindowStateRecorder.settleDelay + 0.1)
            XCTAssertNotNil(subject.savedState, "\(name): opening saves it")
            let place = frame(for: name)
            window.setFrame(place, display: false)

            window.close()
            XCTAssertNil(subject.controller.openWindow, name)
            XCTAssertNil(subject.savedState, name)
            XCTAssertEqual(subject.savedLastFrame, [place.minX, place.minY, place.width, place.height], name)
            spinMainQueue()
            XCTAssertNil(subject.savedState, name)

            window.setFrame(place.offsetBy(dx: 90, dy: -40), display: false)
            // Where this window closed counts before what is saved.
            SavedWindowFrame.store(place.offsetBy(dx: 200, dy: -90), forKey: subject.lastFrameKey)
            subject.show()
            XCTAssertTrue(subject.controller.openWindow === window, "\(name): the same window")
            XCTAssertTrue(window.contentView === content, name)
            XCTAssertEqual(window.frame, place, name)

            // The next launch.
            window.close()
            let relaunched = makeSubject(name)
            relaunched.show()
            XCTAssertEqual(try openWindow(relaunched).frame, place, name)
        }
    }

    func testAPlaceOnADisplayThatIsGoneIsNotOpenedAt() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            SavedWindowFrame.store(offScreen, forKey: subject.lastFrameKey)
            subject.show()
            let window = try openWindow(subject)
            XCTAssertTrue(SavedWindowFrame.isOnScreen(window.frame), name)

            // Closed there, it opens in the middle. AppKit keeps a window that shows on a screen, so
            // this one goes there closed.
            let middle = window.frame
            window.close()
            window.setFrame(offScreen, display: false)
            XCTAssertFalse(SavedWindowFrame.isOnScreen(window.frame), name)
            subject.controller.windowWillClose?(Notification(name: NSWindow.willCloseNotification, object: window))
            subject.show()
            XCTAssertTrue(SavedWindowFrame.isOnScreen(window.frame), name)
            XCTAssertEqual(window.frame.midX, middle.midX, accuracy: 1, name)
        }
    }

    /// AppKit closes the windows after the save at quit: that close keeps the open state.
    func testAQuitKeepsTheOpenState() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            subject.show()
            let window = try openWindow(subject)
            let place = frame(for: name)
            window.setFrame(place, display: false)
            subject.save()
            let saved: [Double] = [place.minX, place.minY, place.width, place.height]
            XCTAssertEqual(subject.savedState, saved, name)
            XCTAssertEqual(subject.savedLastFrame, saved, name)

            AppTermination.begin()
            window.close()
            spinMainQueue()
            XCTAssertEqual(subject.savedState, saved, name)
            XCTAssertEqual(subject.savedLastFrame, saved, name)
            AppTermination.hasBegun = false

            // Closed at the quit, it is not open at the next one.
            subject.save()
            XCTAssertNil(subject.savedState, name)
            XCTAssertEqual(subject.savedLastFrame, saved, name)
        }
    }

    /// Moves and closes are saved without a quit too, by the window's recorder.
    func testAMoveIsSavedOnceItSettles() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            subject.show()
            let window = try openWindow(subject)
            spinMainQueue()
            let place = frame(for: name, offset: 20)
            window.setFrame(place, display: false)
            spinMainQueue(for: WindowStateRecorder.settleDelay + 0.2)
            XCTAssertEqual(subject.savedState, [place.minX, place.minY, place.width, place.height], name)
        }
    }

    // MARK: Launch and layouts

    func testLaunchOpensAWindowThatWasOpenWhereItWas() throws {
        for name in Self.names {
            let closed = makeSubject(name)
            closed.restore()
            XCTAssertNil(closed.controller.openWindow, name)

            let last = frame(for: name)
            let place = frame(for: name, offset: 50)
            SavedWindowFrame.store(last, forKey: closed.lastFrameKey)
            SavedWindowFrame.store(place, forKey: closed.stateKey)
            let open = makeSubject(name)
            open.restore()
            XCTAssertEqual(try openWindow(open).frame, place, name)

            SavedWindowFrame.store(offScreen, forKey: closed.stateKey)
            let gone = makeSubject(name)
            gone.restore()
            XCTAssertEqual(try openWindow(gone).frame, last, name)
        }
    }

    func testALayoutOpensMovesAndClosesTheWindow() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            let place = frame(for: name)
            subject.controller.applyLayout(frame: place)
            let window = try openWindow(subject)
            XCTAssertEqual(window.frame, place, name)
            XCTAssertEqual(subject.controller.layoutFrame, place, name)

            subject.controller.applyLayout(frame: place.offsetBy(dx: 40, dy: -30))
            XCTAssertEqual(window.frame, place.offsetBy(dx: 40, dy: -30), name)

            subject.controller.applyLayout(frame: nil)
            XCTAssertNil(subject.controller.openWindow, name)
            XCTAssertNil(subject.savedState, name)
        }
    }

    /// Timecode has one size: a saved frame of another gives it its top left corner only.
    func testAFrameOfAnotherSizeKeepsTheSizeTheWindowNeeds() throws {
        let place = frame(size: NSSize(width: 500, height: 300))
        let sizes = [
            "BPM Clock": NSSize(width: 500, height: BeatClockWindowView.contentHeight(showsDecks: false)),
            "Timecode": TimecodeWindowView.size,
            "Cue List": place.size,
            "Clips": place.size,
            "Dashboard": place.size,
            "Layers": place.size,
        ]
        for name in Self.names {
            let restored = makeSubject(name)
            restored.controller.restoreWindow(at: place)
            let window = try openWindow(restored)
            XCTAssertEqual(NSPoint(x: window.frame.minX, y: window.frame.maxY), NSPoint(x: place.minX, y: place.maxY), name)
            XCTAssertEqual(window.frame.size, sizes[name], name)

            SavedWindowFrame.store(place, forKey: restored.lastFrameKey)
            let shown = makeSubject(name)
            shown.show()
            XCTAssertEqual(try openWindow(shown).frame, window.frame, name)
        }
    }

    /// The BPM Clock is as tall as its rows, whoever sets its frame.
    func testTheBPMClockKeepsItsHeight() throws {
        let subject = makeSubject("BPM Clock")
        subject.show()
        let window = try openWindow(subject)
        let place = frame(size: NSSize(width: 400, height: 300))
        window.setFrame(place, display: false)
        let height = BeatClockWindowView.contentHeight(showsDecks: false)
        XCTAssertEqual(window.frame, NSRect(x: place.minX, y: place.maxY - height, width: 400, height: height))
    }

    // MARK: A window already open

    func testAFrameForAnOpenWindowMovesAllButTheTimecodeAndLayers() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            let place = frame(for: name)
            subject.controller.restoreWindow(at: place)
            let window = try openWindow(subject)
            let other = frame(for: name, offset: 70)
            subject.controller.restoreWindow(at: other)
            XCTAssertEqual(window.frame, ["BPM Clock", "Cue List", "Clips", "Dashboard"].contains(name) ? other : place, name)
            subject.controller.restoreWindow(at: nil)
            subject.show()
            XCTAssertEqual(window.frame, ["BPM Clock", "Cue List", "Clips", "Dashboard"].contains(name) ? other : place, name)
        }
    }

    func testShowingAnOpenWindowSavesAllButTheBPMClockAndLayers() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            subject.show()
            _ = try openWindow(subject)
            spinMainQueue(for: WindowStateRecorder.settleDelay + 0.1)
            XCTAssertNotNil(subject.savedState, name)
            UserDefaults.standard.removeObject(forKey: subject.stateKey)
            subject.show()
            spinMainQueue()
            XCTAssertEqual(subject.savedState != nil, ["Timecode", "Cue List", "Clips", "Dashboard"].contains(name), name)
        }
    }

    /// Asked for while minimized, it comes back; only then is it ordered in front.
    func testAMinimizedWindowIsBroughtBackWhereItIs() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            subject.show()
            let window = try openWindow(subject)
            let place = frame(for: name)
            window.setFrame(place, display: false)
            let calls = CallRecorder(window: window, isMiniaturized: true)
            XCTAssertTrue(subject.controller.openWindow === window, name)
            subject.show()
            subject.controller.restoreWindow(at: nil)
            XCTAssertEqual(calls.names, [
                "deminiaturize:", "makeKeyAndOrderFront:",
                "deminiaturize:", name == "Layers" ? "makeKeyAndOrderFront:" : "orderFront:",
            ], name)
            calls.stop()
            XCTAssertEqual(window.frame, place, name)
        }
    }

    // MARK: Showing

    /// At launch the keys keep going to the window launch made key; Layers alone takes them.
    func testOnlyLayersBecomesKeyAtLaunch() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            let calls = CallRecorder(window: nil)
            subject.controller.restoreWindow(at: frame(for: name))
            XCTAssertEqual(calls.names, [name == "Layers" ? "makeKeyAndOrderFront:" : "orderFront:"], name)
            calls.stop()
            try openWindow(subject).close()

            let shown = CallRecorder(window: nil)
            subject.show()
            XCTAssertEqual(shown.names, ["makeKeyAndOrderFront:"], name)
            shown.stop()
        }
    }

    /// Layers follows the view model again, and the BPM Clock has its height, before they show.
    func testTheContentIsReadyWhenTheWindowIsOrderedInFront() throws {
        let layers = makeSubject("Layers")
        layers.show()
        let layersWindow = try openWindow(layers)
        let view = try XCTUnwrap(layersWindow.contentView as? LayersWindowView)
        layersWindow.close()
        XCTAssertFalse(view.isReceivingUpdates)
        var wasActive: Bool?
        let calls = CallRecorder(window: layersWindow) { _ in wasActive = view.isReceivingUpdates }
        layers.show()
        calls.stop()
        XCTAssertEqual(wasActive, true)

        let clock = makeSubject("BPM Clock")
        var height: CGFloat?
        let clockCalls = CallRecorder(window: nil) { height = $0.frame.height }
        clock.controller.restoreWindow(at: frame(size: NSSize(width: 400, height: 300)))
        clockCalls.stop()
        _ = try openWindow(clock)
        XCTAssertEqual(height, BeatClockWindowView.contentHeight(showsDecks: false))
    }

    // MARK: Closing

    func testClosingEndsTheWindowsOwnMappingMode() throws {
        for name in Self.names {
            let subject = makeSubject(name)
            subject.show()
            let window = try openWindow(subject)
            subject.midi.toggleMappingMode()
            XCTAssertTrue(subject.midi.isMappingMode, name)
            window.close()
            // Master Output's, which the Layers window has no part in, goes on.
            XCTAssertEqual(subject.midi.isMappingMode, name == "Layers", name)
            if subject.midi.isMappingMode { subject.midi.cancelMapping() }
        }
    }

    func testClosingLayersSavesTheLayersAndStopsFollowingThem() throws {
        let subject = makeSubject("Layers")
        subject.show()
        let window = try openWindow(subject)
        let view = try XCTUnwrap(window.contentView as? LayersWindowView)
        XCTAssertTrue(view.isReceivingUpdates)
        UserDefaults.standard.removeObject(forKey: "masterOutputLayerStack")
        window.close()
        XCTAssertFalse(view.isReceivingUpdates)
        XCTAssertNotNil(UserDefaults.standard.object(forKey: "masterOutputLayerStack"))
    }

    /// An update waiting for the next turn does not come once the window is closed.
    func testAClosedLayersWindowDropsAWaitingUpdate() throws {
        let viewModel = MasterOutputViewModel()
        let controller = LayersWindowController(viewModel: viewModel)
        controller.showWindow()
        let view = try XCTUnwrap(controller.layersView)
        let window = try XCTUnwrap(controller.openWindow)
        openedWindows.append(window)
        spinMainQueue()
        let count = view.reconcileCount
        _ = viewModel.addGroupLayer()
        window.close()
        spinMainQueue()
        XCTAssertEqual(view.reconcileCount, count)
    }

    func testClosingTakesWhatIsTyped() throws {
        let timecode = makeSubject("Timecode")
        timecode.show()
        let window = try openWindow(timecode)
        let field = try XCTUnwrap(window.contentView as? TimecodeWindowView).field
        field.beginEditing(at: 1000)
        XCTAssertTrue(field.isEditing)
        window.close()
        XCTAssertFalse(field.isEditing)

        let cueList = makeSubject("Cue List")
        cueList.show()
        let cueWindow = try openWindow(cueList)
        let view = try XCTUnwrap(cueWindow.contentView as? CueListWindowView)
        view.addButton.onPress()
        XCTAssertNotNil(view.editedID)
        cueWindow.close()
        XCTAssertNil(view.editedID)
    }
}

/// Records how windows are ordered in front and brought back from the Dock, in order, until
/// `stop()`. `isMiniaturized` makes `window` say it is minimized, without the Dock's animation.
@MainActor
private final class CallRecorder {
    private(set) var names: [String] = []
    private var isInside = false
    private var originals: [(Method, IMP)] = []

    /// `window` nil: any window. `ordered` runs before the window is ordered in front.
    init(window recorded: NSWindow?, isMiniaturized: Bool = false, ordered: @escaping (NSWindow) -> Void = { _ in }) {
        typealias Action = @convention(c) (NSWindow, Selector, Any?) -> Void
        for selector in [#selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.orderFront(_:)),
                         #selector(NSWindow.deminiaturize(_:))] {
            replace(selector) { original in
                let call = unsafeBitCast(original, to: Action.self)
                let block: @convention(block) (NSWindow, Any?) -> Void = { [weak self] window, sender in
                    MainActor.assumeIsolated {
                        guard let self, !self.isInside, recorded == nil || recorded === window else {
                            return call(window, selector, sender)
                        }
                        self.names.append(NSStringFromSelector(selector))
                        let deminiaturizes = selector == #selector(NSWindow.deminiaturize(_:))
                        if !deminiaturizes { ordered(window) }
                        if deminiaturizes, isMiniaturized { return }
                        // AppKit may order through one of the others.
                        self.isInside = true
                        call(window, selector, sender)
                        self.isInside = false
                    }
                }
                return imp_implementationWithBlock(block)
            }
        }
        guard isMiniaturized else { return }
        replace(#selector(getter: NSWindow.isMiniaturized)) { original in
            typealias Getter = @convention(c) (NSWindow, Selector) -> Bool
            let call = unsafeBitCast(original, to: Getter.self)
            let block: @convention(block) (NSWindow) -> Bool = { window in
                recorded === window || call(window, #selector(getter: NSWindow.isMiniaturized))
            }
            return imp_implementationWithBlock(block)
        }
    }

    private func replace(_ selector: Selector, with make: (IMP) -> IMP) {
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return XCTFail("\(selector)") }
        let original = method_getImplementation(method)
        originals.append((method, original))
        method_setImplementation(method, make(original))
    }

    func stop() {
        for (method, original) in originals { method_setImplementation(method, original) }
        originals = []
    }
}
