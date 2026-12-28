import Combine
import QuartzCore
import XCTest

/// The Clips window: its tiles, tabs and menus, with real presses.
@MainActor
final class ClipsWindowTests: XCTestCase {
    private static let suite = "ClipsWindowTests"
    private var defaults: UserDefaults!
    private var directory: URL!
    private var restoreMaster: () -> Void = {}
    private var players: [Int: PlayerViewModel] = [:]
    private let decks = CurrentValueSubject<[Int: PlayerViewModel], Never>([:])
    private var master: MasterOutputViewModel!
    private var library: ClipLibrary!
    private var model: ClipsModel!
    private var view: ClipsWindowView!
    private var window: NSWindow!
    private var opened: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        PlaylistViewModel.shared.activeDecks = [:]
        master = MasterOutputViewModel()
        master.crossfade = 0
        master.masterOpacity = 1
        library = ClipLibrary(url: directory.appendingPathComponent("clips.json"), defaults: defaults)
        let midi = MIDIViewModel(deck: MIDIMappingStore.clipsDeck, liveInputsEnabled: false)
        midi.store.mappings = [:]
        let downloads = ClipDownloads(cache: WebVideoCache(rootDirectory: directory.appendingPathComponent("Cache"))) { _, report in
            report(.downloading(WebVideoProgress(fractionCompleted: 0.4)))
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        model = ClipsModel(library: library, master: master, midi: midi, downloads: downloads, decks: decks.eraseToAnyPublisher(), defaults: defaults)
        view = ClipsWindowView(model: model, openLink: { [weak self] in self?.opened.append($0) })
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = view
        window.center()
        model.windowDidOpen()
        settle()
    }

    override func tearDown() async throws {
        view.stop()
        window.close()
        (window, view) = (nil, nil)
        model.windowDidClose()
        model.midi.cancelMapping()
        model.midi.store.mappings = [:]
        (model, library) = (nil, nil)
        master.deactivate()
        master = nil
        decks.send([:])
        for player in players.values { player.cleanup() }
        players = [:]
        MiniDeckRegistry.shared.unregister(101)
        restoreMaster()
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: Self.suite)
        try await super.tearDown()
    }

    // MARK: Helpers

    private func settle(_ time: TimeInterval = 0.03) { RunLoop.main.run(until: Date().addingTimeInterval(time)) }

    private func waitUntil(_ what: String, _ condition: () -> Bool) {
        let deadline = CACurrentMediaTime() + 5
        while !condition(), CACurrentMediaTime() < deadline { settle(0.005) }
        XCTAssertTrue(condition(), what)
    }

    @discardableResult
    private func openDeck(_ number: Int) -> PlayerViewModel {
        let player = MiniDeckNumbers.isMini(number) ? PlayerViewModel(miniDeckNumber: number, defaults: defaults) : PlayerViewModel(defaults: defaults)
        players[number] = player
        if MiniDeckNumbers.isMini(number) {
            MiniDeckRegistry.shared.register(number, player: player)
        } else {
            PlaylistViewModel.shared.activeDecks[number] = player
        }
        decks.send(players)
        settle()
        return player
    }

    /// Of files that are not there, unless `fixture` is.
    private func addClips(_ names: [String], _ fixture: String? = nil) {
        library.add(names.map { name in
            Clip(name: name, file: CueFile(missing: fixture.map(TestPaths.fixture) ?? URL(fileURLWithPath: "/nowhere/\(name).mp4")))
        }, to: library.selectedID)
        settle()
        waitUntil("looked for") { self.library.selected.clips.allSatisfy { self.model.state(of: $0) != .ready || self.model.url(of: $0) != nil } }
        settle()
    }

    private var grid: ClipsGridView { view.grid }
    private var names: [String] { library.selected.clips.map(\.title) }

    private func event(_ type: NSEvent.EventType, _ point: NSPoint, in target: NSView, clicks: Int = 1, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: target.convert(point, to: nil), modifierFlags: modifiers,
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                         eventNumber: 0, clickCount: clicks, pressure: 1))
    }

    /// The press alone: clips play on it.
    private func press(_ index: Int, onName: Bool = false, clicks: Int = 1) throws {
        let tile = try XCTUnwrap(grid.tiles[index])
        let rect = onName ? tile.nameRect : tile.pictureRect
        tile.mouseDown(with: try event(.leftMouseDown, NSPoint(x: rect.midX, y: rect.midY), in: tile, clicks: clicks))
        settle()
    }

    private func item(_ title: String, in menu: NSMenu?) throws -> NSMenuItem {
        try XCTUnwrap(menu?.items.first { $0.title == title }, title)
    }

    private func choose(_ item: NSMenuItem) {
        XCTAssertTrue(item.isEnabled, item.title)
        _ = item.target?.perform(item.action, with: item)
        settle()
    }

    // MARK: Tiles

    func testTheTilesFillTheWidthAndOnlyThoseInSightAreMade() throws {
        addClips((1...200).map { "clip \($0)" })
        let width = grid.frame.width
        let size = window.frame.size
        XCTAssertGreaterThan(grid.columns, 2)
        XCTAssertEqual(grid.frame(of: grid.columns - 1).maxX, width - 8, accuracy: CGFloat(grid.columns))
        XCTAssertLessThan(grid.tiles.count, 40)
        XCTAssertEqual(grid.tiles[0]?.content.name, "clip 1")
        let last = grid.frame(of: 200)
        XCTAssertEqual(grid.frame.height, last.maxY + 8)
        grid.scrollView.contentView.scroll(to: NSPoint(x: 0, y: grid.frame.height - grid.scrollView.contentView.bounds.height))
        settle()
        XCTAssertNil(grid.tiles[0])
        XCTAssertEqual(grid.tiles[199]?.content.name, "clip 200")
        XCTAssertEqual(grid.tiles[200]?.content.kind, .add)

        // Every tab stays where it was scrolled, in a window that keeps its size.
        let first = library.selectedID
        let y = grid.scrollView.contentView.bounds.minY
        library.addTab()
        settle()
        XCTAssertEqual(grid.scrollView.contentView.bounds.minY, 0)
        XCTAssertEqual(grid.tiles.count, 1)
        library.select(first)
        settle()
        XCTAssertEqual(grid.scrollView.contentView.bounds.minY, y)
        XCTAssertEqual(window.frame.size, size)

        let columns = grid.columns
        view.largerButton.onPress()
        settle()
        XCTAssertLessThan(grid.columns, columns)
        view.sidebarButton.onPress()
        settle()
        XCTAssertGreaterThan(grid.frame.width, width)
        XCTAssertEqual(window.frame.size, size)
    }

    func testAPressOnThePicturePlaysAndOneOnTheNameSelects() throws {
        let deck = openDeck(1)
        master.deckA = 1
        addClips(["a", "b"], "core-long-silent.mp4")
        try press(1, onName: true)
        XCTAssertEqual(model.selectedClip, library.selected.clips[1].id)
        waitUntil("selected") { self.grid.tiles[1]?.content.isSelected == true }
        XCTAssertEqual(model.open, [:])
        try press(0)
        XCTAssertEqual(grid.tiles[0]?.content.presence, .open)
        XCTAssertEqual(grid.tiles[0]?.content.tags, [.init(text: "1")])
        waitUntil("plays") { deck.isVideoLoaded && deck.playbackState == .playing }
        master.activate()
        settle()
        XCTAssertEqual(grid.tiles[0]?.content.presence, .onMaster)
        XCTAssertEqual(view.sidebar.rows.first?.presence, .onMaster)
        XCTAssertEqual(view.sidebar.rows.first?.help, "Bank 1: on Deck 1")
        waitUntil("line") {
            self.grid.updateProgress()
            return (self.grid.tiles[0]?.progress ?? 0) > 0
        }
        XCTAssertNil(grid.tiles[1]?.progress)
        XCTAssertTrue(view.deckRow.ejectButton.isEnabled)
        view.deckRow.ejectButton.onPress()
        waitUntil("empty") { self.grid.tiles[0]?.content.presence == ClipsModel.Presence.none }
    }

    func testProblemsAreShownForAMoment() throws {
        openDeck(1)
        addClips(["gone"])
        XCTAssertEqual(grid.tiles[0]?.content.state, .missing)
        XCTAssertNil(view.problem)
        try press(0)
        XCTAssertEqual(view.problem, "“gone” is missing")
    }

    func testAWebVideoShowsHowFarItIs() throws {
        library.add([Clip(webURL: URL(string: "https://example.com/v")!)], to: library.selectedID)
        waitUntil("40%") { self.settle(); return self.grid.tiles[0]?.content.state == .downloading(0.4) }
        XCTAssertEqual(grid.tiles[0]?.content.tags, [.init(text: "WEB", isQuiet: true)])
        let menu = view.clipMenu(library.selected.clips[0].id, frameTime: nil)
        XCTAssertEqual(menu?.items.map(\.title), ["Play on", "Loop", "Set Thumbnail to This Frame", "", "Rename", "Cut", "Copy", "",
                                                  "Open Link in Web Browser", "", "Remove"])
        choose(try item("Open Link in Web Browser", in: menu))
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.com/v"])
    }

    // MARK: Names and keys

    func testClipsAreRenamedAsInThePlaylist() throws {
        addClips(["a", "b"])
        try press(0, onName: true, clicks: 2)
        let first = try XCTUnwrap(grid.nameField)
        XCTAssertEqual(first.field.stringValue, "a")
        XCTAssertEqual(grid.tiles[0]?.content.name, "", "Not under the field")
        XCTAssertNotNil(first.field.currentEditor(), "It takes the keys")
        first.field.stringValue = "  Neon "
        // A click elsewhere keeps it.
        window.makeFirstResponder(grid)
        settle()
        XCTAssertEqual(names, ["Neon", "b"])
        XCTAssertNil(first.superview)
        XCTAssertNil(grid.nameField)
        XCTAssertEqual(grid.tiles[0]?.content.name, "Neon")

        // Return renames the selected one, and Return keeps the name.
        try press(1, onName: true)
        XCTAssertTrue(window.firstResponder === grid)
        grid.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                          context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        try type("Blue", in: grid.nameField, #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(names, ["Neon", "Blue"])
        XCTAssertTrue(window.firstResponder === grid)
        choose(try item("Rename", in: view.clipMenu(library.selected.clips[1].id, frameTime: nil)))
        try type("x", in: grid.nameField, #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(names, ["Neon", "Blue"])
        grid.beginRenaming(library.selected.clips[1].id)
        try type("  ", in: grid.nameField, #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(names, ["Neon", "Blue"])
    }

    private func type(_ text: String, in field: ClipNameField?, _ end: Selector) throws {
        let field = try XCTUnwrap(field)
        field.field.stringValue = text
        XCTAssertTrue(field.control(field.field, textView: NSTextView(), doCommandBy: end))
        settle()
    }

    private func pressTab(_ index: Int, clicks: Int = 1) throws {
        let list = try XCTUnwrap(view.sidebar.subviews.compactMap { $0 as? NSScrollView }.first?.documentView)
        let rect = view.sidebar.rect(of: index)
        list.mouseDown(with: try event(.leftMouseDown, NSPoint(x: rect.midX, y: rect.midY), in: list, clicks: clicks))
        settle()
    }

    func testThePointerGoesThroughTheVideo() throws {
        addClips(["A", "B"], "core-long-gop.mp4")
        let tile = try XCTUnwrap(grid.tiles[0])
        func picture() -> CGImage? { tile.subviews.first?.layer?.contents as! CGImage? }
        XCTAssertNil(picture(), "The window is not on screen: nothing is read for it")
        tile.onHover(0)
        waitUntil("first picture") { picture() != nil }
        let first = picture()
        waitUntil("another one further on") {
            tile.onHover(1)
            return picture() !== first
        }
        XCTAssertNil(grid.tiles[1]?.subviews.first?.layer?.contents)
        tile.onHover(nil)
        XCTAssertNil(picture())
    }

    func testTabsAreRenamedAsInThePlaylist() throws {
        var tabs: [String] { view.sidebar.rows.map(\.name) }
        // A new one asks for its name at once.
        view.addTabButton.onPress()
        settle()
        XCTAssertEqual(view.sidebar.nameField?.field.stringValue, "Bank 2")
        XCTAssertNotNil(view.sidebar.nameField?.field.currentEditor())
        try type("Loops", in: view.sidebar.nameField, #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(tabs, ["Bank 1", "Loops"])
        XCTAssertNil(view.sidebar.nameField)

        try pressTab(0)
        XCTAssertNil(view.sidebar.nameField)
        try pressTab(0, clicks: 2)
        view.sidebar.nameField?.field.stringValue = "Intro"
        try pressTab(1)
        XCTAssertEqual(tabs, ["Intro", "Loops"], "A click on another one keeps it")
        XCTAssertEqual(library.selected.name, "Loops")

        var takenNames = 0
        view.sidebar.onTakenName = { takenNames += 1 }
        choose(try item("Rename", in: view.tabMenu(library.selectedID)))
        try type("intro", in: view.sidebar.nameField, #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(tabs, ["Intro", "Loops"])
        XCTAssertEqual(takenNames, 1, "It says so")
        choose(try item("Rename", in: view.tabMenu(library.selectedID)))
        view.sidebar.nameField?.field.stringValue = "intro"
        view.stop()
        XCTAssertNil(view.sidebar.nameField)
        XCTAssertEqual(tabs, ["Intro", "Loops"])
        XCTAssertEqual(takenNames, 1, "Not on a window that closes")

        // From the window's menu with the tabs hidden.
        model.setSidebarVisible(false)
        settle()
        choose(try item("Rename", in: view.tabMenu(library.selectedID)))
        XCTAssertTrue(model.isSidebarVisible)
        try type("x", in: view.sidebar.nameField, #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(tabs, ["Intro", "Loops"])
    }

    func testDeleteRemovesTheSelectedClip() throws {
        addClips(["a", "b"])
        try press(0, onName: true)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51))
        grid.keyDown(with: key)
        settle()
        XCTAssertEqual(names, ["b"])
        XCTAssertNil(model.selectedClip)
    }

    // MARK: Menus

    func testTheClipMenu() throws {
        openDeck(1)
        openDeck(101)
        addClips(["a"], "core-long-silent.mp4")
        let id = library.selected.clips[0].id
        XCTAssertFalse(try item("Set Thumbnail to This Frame", in: view.clipMenu(id, frameTime: nil)).isEnabled)
        let menu = view.clipMenu(id, frameTime: 1.5)
        XCTAssertEqual(try item("Play on", in: menu).submenu?.items.map(\.title), ["Deck 1", "Mini 1"])
        XCTAssertEqual(try item("Loop", in: menu).state, .on)
        choose(try item("Loop", in: menu))
        XCTAssertEqual(library.clip(id)?.isLooping, false)
        choose(try item("Set Thumbnail to This Frame", in: menu))
        XCTAssertEqual(library.clip(id)?.pictureTime, 1.5)
        choose(try XCTUnwrap(try item("Play on", in: menu).submenu?.items[1]))
        XCTAssertEqual(model.decks(with: id), [101])
        XCTAssertNoThrow(try item("Replace File…", in: menu))
        choose(try item("Remove", in: menu))
        XCTAssertEqual(names, [])

        addClips(["gone"])
        let missing = view.clipMenu(library.selected.clips[0].id, frameTime: nil)
        XCTAssertNoThrow(try item("Locate File…", in: missing))
        XCTAssertFalse(try item("Play on", in: missing).isEnabled)
        XCTAssertFalse(try item("Show in Finder", in: missing).isEnabled)
    }

    func testTheTabMenuAndNewBanks() throws {
        XCTAssertFalse(try item("Delete Bank", in: view.tabMenu(library.selectedID)).isEnabled, "The last one stays")
        view.addTabButton.onPress()
        settle()
        XCTAssertEqual(view.sidebar.rows.map(\.name), ["Bank 1", "Bank 2"])
        XCTAssertEqual(view.sidebar.rows.map(\.isSelected), [false, true])
        choose(try item("Duplicate", in: view.tabMenu(library.selectedID)))
        XCTAssertEqual(view.sidebar.rows.map(\.name), ["Bank 1", "Bank 2", "Bank 2 2"])
        choose(try item("Delete Bank", in: view.tabMenu(library.selectedID)))
        XCTAssertEqual(view.sidebar.rows.map(\.name), ["Bank 1", "Bank 2"], "One without clips goes at once")
        view.sidebar.previousButton.perform()
        XCTAssertEqual(library.selected.name, "Bank 1")
        view.sidebar.nextButton.perform()
        XCTAssertEqual(library.selected.name, "Bank 2")
    }

    // MARK: Drops

    func testSomethingDroppedGoesToTheLine() {
        addClips((1...12).map { "\($0)" })
        let columns = grid.columns
        let first = grid.frame(of: 0)
        XCTAssertEqual(grid.insertion(at: NSPoint(x: first.minX + 3, y: first.midY)).index, 0)
        XCTAssertEqual(grid.insertion(at: NSPoint(x: first.maxX - 3, y: first.midY)).index, 1)
        let end = grid.frame(of: columns - 1)
        let atEnd = grid.insertion(at: NSPoint(x: end.maxX - 3, y: end.midY))
        XCTAssertEqual(atEnd.index, columns)
        XCTAssertEqual(atEnd.line.minY, end.minY, "In the row that it is over")
        XCTAssertGreaterThan(atEnd.line.minX, end.maxX)
        let second = grid.frame(of: columns)
        let atStart = grid.insertion(at: NSPoint(x: second.minX, y: second.midY))
        XCTAssertEqual(atStart.index, columns)
        XCTAssertEqual(atStart.line.minY, second.minY)
        XCTAssertEqual(grid.insertion(at: NSPoint(x: 400, y: 5000)).index, 12)
    }

    // MARK: Decks

    func testTheDeckRow() throws {
        openDeck(1)
        openDeck(101)
        XCTAssertEqual(view.deckRow.buttons.keys.sorted(), [1, 101])
        XCTAssertTrue(try XCTUnwrap(view.deckRow.buttons[1]).isActive, "The first, until one is chosen")
        try XCTUnwrap(view.deckRow.buttons[101]).perform()
        waitUntil("chosen") { self.view.deckRow.buttons[101]?.isActive == true }
        XCTAssertFalse(try XCTUnwrap(view.deckRow.buttons[1]).isActive)
        players.removeValue(forKey: 101)?.cleanup()
        MiniDeckRegistry.shared.unregister(101)
        decks.send(players)
        waitUntil("Closed, it is still this tab's") { self.view.deckRow.buttons[101]?.alphaValue == 0.4 }
        XCTAssertGreaterThan(view.deckRow.height(forWidth: 60), view.deckRow.height(forWidth: 500))
    }

    // MARK: Mapping

    func testPlacesAreMappedWithPads() throws {
        addClips(["a", "b"])
        view.mappingButton.onPress()
        settle()
        XCTAssertFalse(view.mappingBar.isHidden)
        XCTAssertGreaterThanOrEqual(model.shownPlaces, 16)
        XCTAssertEqual(model.shownPlaces % grid.columns, 0)
        XCTAssertEqual(grid.tiles[0]?.content.mark, .unmapped)
        try press(0)
        XCTAssertEqual(model.open, [:], "It does not play")
        XCTAssertEqual(grid.tiles[0]?.content.mark, .waiting)
        XCTAssertEqual(view.mappingBar.text, "Bank · 1  Press a pad, key or OSC control")
        model.midi.processMIDIForTesting(MIDIMessageWithSource(status: 0x90, data1: 36, data2: 100, sourceID: 42, sourceName: "Test",
                                                               receivedAtNanoseconds: DispatchTime.now().uptimeNanoseconds))
        settle()
        XCTAssertEqual(grid.tiles[0]?.content.mark, .mapped("Note 36"))
        XCTAssertEqual(grid.tiles[1]?.content.mark, .waiting)
        // The keys of a name are not learned.
        try press(1, onName: true, clicks: 2)
        XCTAssertNil(model.midi.store.pendingClip)
        grid.endRenaming(saving: false)
        for ask in ["Add Files…", "Add Web Link…"] {
            model.midi.selectClipForMapping(.bank(1))
            choose(try item(ask, in: view.emptyMenu()))
            XCTAssertNil(model.midi.store.pendingClip, ask)
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            settle()
        }
        for ask in ["Rename", "Delete Bank"] {
            library.addTab(.bank)
            addClips(["c"])
            model.midi.selectClipForMapping(.bank(1))
            choose(try item(ask, in: view.tabMenu(library.selectedID)))
            XCTAssertNil(model.midi.store.pendingClip, ask)
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            settle()
        }
        library.select(library.tabs[0].id)
        settle()
        choose(try item("Clear Mapping", in: view.placeMenu(.bank(0))))
        XCTAssertEqual(grid.tiles[0]?.content.mark, .unmapped)
        view.mappingBar.doneButton.onPress()
        settle()
        XCTAssertTrue(view.mappingBar.isHidden)
        XCTAssertNil(grid.tiles[0]?.content.mark)
    }
}
