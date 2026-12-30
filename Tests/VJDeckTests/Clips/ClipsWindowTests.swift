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
    private var minis: [Int: MiniDeckController] = [:]
    private var shownDecks: [Int] = []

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
        view = ClipsWindowView(model: model, openLink: { [weak self] in self?.opened.append($0) }, miniDeck: { [weak self] in self?.minis[$0] },
                               showDeck: { [weak self] in self?.shownDecks.append($0) })
        // Not deferred: a deferred window never shown does not know its sheets, and leaves them on screen.
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.contentView = view
        window.center()
        model.windowDidOpen()
        settle()
    }

    override func tearDown() async throws {
        weak var closedModel = model
        weak var closedMaster = master
        view.stop()
        window.close()
        // AppKit keeps a window closed with its sheet up.
        window.contentView = nil
        (window, view) = (nil, nil)
        model.windowDidClose()
        model.midi.cancelMapping()
        model.midi.store.mappings = [:]
        (model, library) = (nil, nil)
        master.deactivate()
        master = nil
        decks.send([:])
        for mini in minis.values {
            mini.midi.cancelMapping()
            mini.midi.store.mappings = [:]
        }
        minis = [:]
        for player in players.values { player.cleanup() }
        players = [:]
        MiniDeckRegistry.shared.unregister(101)
        // One that stays goes on following the decks, and saves its layers over those of later tests.
        // What this method released itself goes once it gives way.
        let deadline = CACurrentMediaTime() + 5
        while closedModel != nil || closedMaster != nil, CACurrentMediaTime() < deadline {
            await Task.yield()
            autoreleasepool { settle(0.005) }
        }
        XCTAssertNil(closedModel)
        XCTAssertNil(closedMaster)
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
        let tile = try XCTUnwrap(grid.tiles[.bank(index)])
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

    func testAClosedWindowIsReleased() throws {
        weak var grid: ClipsGridView?
        weak var closed: ClipsWindowView?
        weak var tile: ClipTileView?
        autoreleasepool {
            let view = ClipsWindowView(model: model)
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = view
            settle()
            view.stop()
            window.close()
            (grid, closed, tile) = (view.grid, view, view.grid.tiles.values.first)
            XCTAssertNotNil(tile)
        }
        waitUntil("released") { autoreleasepool { settle() }; return grid == nil && closed == nil && tile == nil }
    }

    // MARK: Header

    /// Or it looks like the Playlist.
    func testTheHeaderSaysClipsBesideTheTabsName() {
        window.setContentSize(ClipsWindowView.minimumSize)
        model.setSidebarWidth(0)
        settle()
        XCTAssertEqual(view.nameButton.name, "Clips")
        XCTAssertEqual(view.nameButton.borderWidth, 0, "It takes no input")
        XCTAssertEqual(view.tabLabel.stringValue, library.selected.name)
        let name = view.nameButton.frame
        XCTAssertEqual(name.minX, WindowChrome.trafficLightInset - WindowNameButton.inset)
        XCTAssertEqual(name.width, view.nameButton.fittingWidth, accuracy: 1, "All of it, also with the smallest list of tabs")
        XCTAssertLessThanOrEqual(name.maxX, view.addTabButton.frame.minX)
        model.setSidebarVisible(false)
        settle()
        XCTAssertEqual(view.nameButton.frame, name, "It stays where it is")
        XCTAssertLessThanOrEqual(name.maxX, view.sidebarButton.frame.minX)
        XCTAssertLessThan(view.sidebarButton.frame.maxX, view.tabLabel.frame.minX)
        XCTAssertGreaterThan(view.tabLabel.frame.width, 60)
    }

    // MARK: Tiles

    func testTheTilesFillTheWidthAndOnlyThoseInSightAreMade() throws {
        addClips((1...200).map { "clip \($0)" })
        let width = grid.frame.width
        let size = window.frame.size
        XCTAssertEqual(grid.frame(of: .bank(grid.columns - 1)).maxX, width - 8, accuracy: 1)
        XCTAssertLessThan(grid.tiles.count, 40)
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.name, "clip 1")
        let last = grid.frame(of: .bank(200))
        XCTAssertEqual(grid.frame.height, last.maxY + 8)
        grid.scrollView.contentView.scroll(to: NSPoint(x: 0, y: grid.frame.height - grid.scrollView.contentView.bounds.height))
        settle()
        XCTAssertNil(grid.tiles[.bank(0)])
        XCTAssertEqual(grid.tiles[.bank(199)]?.content.name, "clip 200")
        XCTAssertEqual(grid.tiles[.bank(200)]?.content.kind, .add)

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

        view.sidebarButton.onPress()
        settle()
        XCTAssertGreaterThan(grid.frame.width, width)
        XCTAssertEqual(window.frame.size, size)
    }

    /// The places are mapped, so nothing but the number moves a clip to another row.
    func testARowOfABankHasAsManyClipsAsWasChosen() throws {
        addClips((1...40).map { "clip \($0)" })
        XCTAssertFalse(view.perRowButton.isHidden)
        XCTAssertTrue(view.smallerButton.isHidden && view.largerButton.isHidden)
        for count in [ClipsModel.usualPerRow, 8, 16, 1, 5] {
            if count != model.perRow {
                let menu = view.perRowMenu()
                menu.performActionForItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title == "\(count)" }))
            }
            settle()
            XCTAssertEqual(view.perRowButton.count, count)
            XCTAssertEqual(view.perRowMenu().items.filter { $0.state == .on }.map(\.title), ["\(count)"])
            for size in [ClipsWindowView.minimumSize, NSSize(width: 1500, height: 700), ClipsWindowView.defaultSize] {
                window.setContentSize(size)
                settle()
                XCTAssertEqual(grid.columns, count)
                let row = (0..<count).map { grid.frame(of: .bank($0)) }
                XCTAssertEqual(Set(row.map(\.minY)).count, 1)
                XCTAssertEqual(row[0].minX, 8)
                XCTAssertEqual(row[count - 1].maxX, grid.frame.width - 8, accuracy: 1, "\(count) in \(size)")
                for (left, right) in zip(row, row.dropFirst()) { XCTAssertEqual(right.minX - left.maxX, 6, accuracy: 1) }
                let next = grid.frame(of: .bank(count))
                XCTAssertEqual([next.minX, next.minY], [8, row[0].maxY + 6])
                XCTAssertEqual(grid.insertion(at: NSPoint(x: next.minX, y: next.midY)).index, count)
            }
        }
        // Whole rows while they are mapped, at least 16 places.
        library.addTab()
        view.mappingButton.onPress()
        settle()
        XCTAssertEqual(grid.columns, 5, "The same for every Bank, as the mappings are")
        XCTAssertEqual(model.shownPlaces, 20)
        // One that goes with a shorter row does not wait out of sight.
        model.midi.selectClipForMapping(.place(.bank(15)))
        model.setPerRow(4)
        settle()
        XCTAssertEqual(model.shownPlaces, 16)
        XCTAssertEqual(model.midi.store.pendingClip, .place(.bank(15)))
        model.setPerRow(5)
        settle()
        model.midi.selectClipForMapping(.place(.bank(16)))
        model.setPerRow(4)
        settle()
        XCTAssertNil(model.midi.store.pendingClip)
        XCTAssertTrue(model.midi.store.isMappingMode)
        view.mappingButton.onPress()

        // A Matrix has columns of its own, and tiles of a chosen size.
        library.addTab(.matrix, rows: [1])
        settle()
        XCTAssertEqual(grid.columns, ClipTab.usualColumns)
        XCTAssertTrue(view.perRowButton.isHidden)
        XCTAssertFalse(view.smallerButton.isHidden || view.largerButton.isHidden)
    }

    func testTheFieldForANameStaysInTheSmallestTile() throws {
        addClips(["a"])
        model.setPerRow(16)
        window.setContentSize(ClipsWindowView.minimumSize)
        settle()
        XCTAssertLessThan(grid.tileSize.width, 8)
        grid.beginRenaming(library.selected.clips[0].id)
        settle()
        let field = try XCTUnwrap(grid.nameField)
        XCTAssertEqual(field.field.frame.origin, NSPoint(x: 4, y: 2))
        XCTAssertLessThan(field.field.frame.width, 1)
        grid.endRenaming(saving: false)
    }

    func testAPressOnThePicturePlaysAndOneOnTheNameSelects() throws {
        let deck = openDeck(1)
        master.deckA = 1
        addClips(["a", "b"], "core-long-silent.mp4")
        try press(1, onName: true)
        XCTAssertEqual(model.selectedClip, library.selected.clips[1].id)
        waitUntil("selected") { self.grid.tiles[.bank(1)]?.content.isSelected == true }
        XCTAssertEqual(model.open, [:])
        try press(0)
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.presence, .open)
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.tags, [.init(text: "1")])
        waitUntil("plays") { deck.isVideoLoaded && deck.playbackState == .playing }
        master.activate()
        settle()
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.presence, .onMaster)
        XCTAssertEqual(view.sidebar.rows.first?.presence, .onMaster)
        XCTAssertEqual(view.sidebar.rows.first?.help, "Bank 1: on Deck 1")
        waitUntil("line") {
            self.grid.updateProgress()
            return (self.grid.tiles[.bank(0)]?.progress ?? 0) > 0
        }
        XCTAssertNil(grid.tiles[.bank(1)]?.progress)
        XCTAssertTrue(view.deckRow.ejectButton.isEnabled)
        view.deckRow.ejectButton.onPress()
        waitUntil("empty") { self.grid.tiles[.bank(0)]?.content.presence == ClipsModel.Presence.none }
    }

    func testProblemsAreShownForAMoment() throws {
        openDeck(1)
        addClips(["gone"])
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.state, .missing)
        XCTAssertNil(view.problem)
        try press(0)
        XCTAssertEqual(view.problem, "“gone” is missing")
    }

    func testAWebVideoShowsHowFarItIs() throws {
        library.add([Clip(webURL: URL(string: "https://example.com/v")!)], to: library.selectedID)
        waitUntil("40%") { self.settle(); return self.grid.tiles[.bank(0)]?.content.state == .downloading(0.4) }
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.tags, [.init(text: "WEB", isQuiet: true)])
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
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.name, "", "Not under the field")
        XCTAssertNotNil(first.field.currentEditor(), "It takes the keys")
        first.field.stringValue = "  Neon "
        // A click elsewhere keeps it.
        window.makeFirstResponder(grid)
        settle()
        XCTAssertEqual(names, ["Neon", "b"])
        XCTAssertNil(first.superview)
        XCTAssertNil(grid.nameField)
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.name, "Neon")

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
        let tile = try XCTUnwrap(grid.tiles[.bank(0)])
        func picture() -> CGImage? { tile.subviews.first?.layer?.contents as! CGImage? }
        XCTAssertNil(picture(), "The window is not on screen: nothing is read for it")
        tile.onHover(0)
        waitUntil("first picture") { picture() != nil }
        let first = picture()
        waitUntil("another one further on") {
            tile.onHover(1)
            return picture() !== first
        }
        XCTAssertNil(grid.tiles[.bank(1)]?.subviews.first?.layer?.contents)
        tile.onHover(nil)
        XCTAssertNil(picture())
    }

    func testTabsAreRenamedAsInThePlaylist() throws {
        var tabs: [String] { view.sidebar.rows.map(\.name) }
        // A new one asks for its name at once.
        choose(try item("New Bank", in: view.newTabMenu()))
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
        choose(try item("New Bank", in: view.newTabMenu()))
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
        let first = grid.frame(of: .bank(0))
        XCTAssertEqual(grid.insertion(at: NSPoint(x: first.minX + 3, y: first.midY)).index, 0)
        XCTAssertEqual(grid.insertion(at: NSPoint(x: first.maxX - 3, y: first.midY)).index, 1)
        let end = grid.frame(of: .bank(columns - 1))
        let atEnd = grid.insertion(at: NSPoint(x: end.maxX - 3, y: end.midY))
        XCTAssertEqual(atEnd.index, columns)
        XCTAssertEqual(atEnd.line.minY, end.minY, "In the row that it is over")
        XCTAssertGreaterThan(atEnd.line.minX, end.maxX)
        let second = grid.frame(of: .bank(columns))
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
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.mark, .unmapped)
        try press(0)
        XCTAssertEqual(model.open, [:], "It does not play")
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.mark, .waiting)
        XCTAssertEqual(view.mappingBar.text, "Bank · 1  Press a pad, key or OSC control")
        model.midi.processMIDIForTesting(MIDIMessageWithSource(status: 0x90, data1: 36, data2: 100, sourceID: 42, sourceName: "Test",
                                                               receivedAtNanoseconds: DispatchTime.now().uptimeNanoseconds))
        settle()
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.mark, .mapped("Note 36"))
        XCTAssertEqual(grid.tiles[.bank(1)]?.content.mark, .waiting)
        // The keys of a name are not learned.
        try press(1, onName: true, clicks: 2)
        XCTAssertNil(model.midi.store.pendingClip)
        grid.endRenaming(saving: false)
        for ask in ["Add Files…", "Add Web Link…"] {
            model.midi.selectClipForMapping(.place(.bank(1)))
            choose(try item(ask, in: view.emptyMenu()))
            XCTAssertNil(model.midi.store.pendingClip, ask)
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            settle()
        }
        for ask in ["Rename", "Delete Bank"] {
            library.addTab(.bank)
            addClips(["c"])
            model.midi.selectClipForMapping(.place(.bank(1)))
            choose(try item(ask, in: view.tabMenu(library.selectedID)))
            XCTAssertNil(model.midi.store.pendingClip, ask)
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            settle()
        }
        library.select(library.tabs[0].id)
        settle()
        choose(try item("Clear Mapping", in: view.placeMenu(.place(.bank(0)))))
        XCTAssertEqual(grid.tiles[.bank(0)]?.content.mark, .unmapped)
        view.mappingBar.doneButton.onPress()
        settle()
        XCTAssertTrue(view.mappingBar.isHidden)
        XCTAssertNil(grid.tiles[.bank(0)]?.content.mark)
    }

    // MARK: Matrix

    private func addMini(_ number: Int) -> MiniDeckController {
        let player = openDeck(number)
        let mini = MiniDeckController(number: number, player: player, midi: MIDIViewModel(deck: number, liveInputsEnabled: false))
        mini.midi.store.mappings = [:]
        mini.master = master
        minis[number] = mini
        settle()
        return mini
    }

    private func head(_ number: Int) throws -> ClipsDeckHead { try XCTUnwrap(view.deckHeads.heads[number]) }

    private func pressColumn(_ point: NSPoint) throws {
        view.columnHeads.mouseDown(with: try event(.leftMouseDown, point, in: view.columnHeads))
        settle()
    }

    func testAMatrixHasHeadsThatStayWhileItScrolls() throws {
        openDeck(1)
        openDeck(2)
        let mini = addMini(101)
        master.deckA = 1
        master.deckB = 2
        let size = window.frame.size
        choose(try item("New Matrix", in: view.newTabMenu()))
        view.sidebar.endRenaming(saving: false)
        settle()
        XCTAssertEqual(library.selected.name, "Matrix 1")
        XCTAssertEqual(window.frame.size, size)
        XCTAssertTrue(view.deckRow.isHidden)
        XCTAssertFalse(view.columnHeads.isHidden)
        XCTAssertEqual(view.deckHeads.heads.keys.sorted(), [1, 2, 101])
        XCTAssertEqual(try head(1).titleLabel.stringValue, "Empty")
        XCTAssertNil(try head(1).layerButton)
        XCTAssertFalse(try head(1).ejectButton.isEnabled)
        XCTAssertEqual(grid.tiles[.matrix(deck: 101, column: 0)]?.content.kind, .empty)

        // Each head beside its row and over its column.
        for _ in 0..<8 { library.addColumn(to: library.selectedID) }
        settle()
        func check() throws {
            for deck in [1, 101] {
                let row = grid.convert(grid.frame(of: .matrix(deck: deck, column: 0)), to: view)
                XCTAssertEqual(view.deckHeads.convert(try head(deck).frame, to: view).minY, row.minY)
                XCTAssertEqual(try head(deck).frame.height, row.height)
            }
            let column = grid.convert(grid.frame(of: .matrix(deck: 1, column: 3)), to: view)
            let button = view.columnHeads.convert(view.columnHeads.rect(of: 3), to: view)
            XCTAssertEqual(button.minX, column.minX)
            XCTAssertEqual(button.width, column.width)
            XCTAssertLessThanOrEqual(button.maxY, grid.scrollView.frame.minY)
        }
        try check()
        XCTAssertGreaterThan(grid.frame.width, grid.scrollView.contentView.bounds.width)
        grid.scrollView.contentView.scroll(to: NSPoint(x: 150, y: 0))
        settle()
        try check()
        view.largerButton.onPress()
        view.largerButton.onPress()
        view.largerButton.onPress()
        settle()
        XCTAssertGreaterThan(grid.frame.height, grid.scrollView.contentView.bounds.height)
        grid.scrollView.contentView.scroll(to: NSPoint(x: 100, y: 40))
        settle()
        try check()
        XCTAssertEqual(view.deckHeads.convert(view.deckHeads.addRowButton.frame, to: grid).minY,
                       grid.frame(of: .matrix(deck: 1, column: 0)).maxY + 5 + 2)

        // Scrolled for each tab.
        let matrix = library.selectedID
        library.select(offset: 1)
        settle()
        XCTAssertFalse(view.deckRow.isHidden)
        XCTAssertTrue(view.deckHeads.isHidden && view.columnHeads.isHidden)
        XCTAssertEqual(view.deckHeads.heads.count, 0)
        library.select(matrix)
        settle()
        XCTAssertEqual(grid.scrollView.contentView.bounds.origin, NSPoint(x: 100, y: 40))

        // Also at its end, which the wider Bank does not reach.
        grid.scrollToEnd()
        let end = grid.scrollView.contentView.bounds.origin
        library.select(offset: 1)
        settle()
        library.select(matrix)
        settle()
        XCTAssertEqual(grid.scrollView.contentView.bounds.origin, end)

        // The mini deck's layer.
        let top = try head(101)
        try XCTUnwrap(top.layerButton).perform()
        settle()
        XCTAssertEqual(mini.layer?.enabled, false)
        let bar = try XCTUnwrap(top.opacityBar)
        bar.mouseDown(with: try event(.leftMouseDown, NSPoint(x: bar.bounds.width / 4, y: 5), in: bar))
        XCTAssertEqual(mini.layer?.opacity ?? 0, 0.25, accuracy: 0.01)
        bar.mouseDragged(with: try event(.leftMouseDragged, NSPoint(x: bar.bounds.width / 2, y: 5), in: bar))
        bar.mouseUp(with: try event(.leftMouseUp, NSPoint(x: bar.bounds.width / 2, y: 5), in: bar))
        XCTAssertEqual(mini.layer?.opacity ?? 0, 0.5, accuracy: 0.01)
        bar.rightMouseDown(with: try event(.rightMouseDown, NSPoint(x: 5, y: 5), in: bar))
        XCTAssertEqual(mini.layer?.opacity, 1)
    }

    /// The window's size changes what is in sight before the new tab is laid out.
    func testAScrolledTabGivesWayToAShortBank() {
        addClips(["a", "b"])
        let short = library.selectedID
        func scrollToTheEnd() {
            let view = grid.scrollView.contentView
            view.scroll(to: NSPoint(x: grid.frame.width - view.bounds.width, y: grid.frame.height - view.bounds.height))
            settle()
        }
        func check() {
            XCTAssertEqual(grid.scrollView.contentView.bounds.origin, .zero)
            XCTAssertEqual(grid.tiles.count, 3)
            XCTAssertEqual(grid.tiles[.bank(1)]?.content.name, "b")
        }
        library.addTab(.matrix, rows: [1, 2, 101, 102, 103])
        settle()
        scrollToTheEnd()
        XCTAssertGreaterThan(grid.scrollView.contentView.bounds.minX, 0)
        XCTAssertGreaterThan(grid.scrollView.contentView.bounds.minY, 0)
        library.select(short)
        settle()
        check()

        library.addTab()
        addClips((1...60).map { "\($0)" })
        scrollToTheEnd()
        let long = library.selectedID
        // Scrolled on, and a picture is there, before the window follows.
        library.select(short)
        model.pictures.changes.send()
        grid.scrollView.contentView.scroll(to: NSPoint(x: 0, y: grid.scrollView.contentView.bounds.minY - 1))
        settle()
        check()

        library.select(long)
        settle()
        for clip in library.selected.clips.dropFirst(2) { library.remove(clip.id) }
        model.pictures.changes.send()
        settle()
        XCTAssertEqual(grid.tiles.count, 3)
    }

    func testTheHeadsSayWhatIsOnAndPlayTheirColumn() throws {
        let deck = openDeck(1)
        model.addTab(.matrix)
        let matrix = library.selectedID
        library.add([Clip(name: "Neon", file: CueFile(missing: TestPaths.fixture("core-long-silent.mp4")))], to: matrix, at: .matrix(deck: 1, column: 1))
        waitUntil("found") { self.model.url(of: self.library.selected.allClips[0]) != nil }
        settle()
        let rect = view.columnHeads.rect(of: 1)
        try pressColumn(NSPoint(x: rect.midX, y: rect.midY))
        waitUntil("plays") { deck.isVideoLoaded && deck.playbackState == .playing }
        settle()
        XCTAssertEqual(try head(1).titleLabel.stringValue, "Neon")
        XCTAssertEqual(grid.tiles[.matrix(deck: 1, column: 1)]?.content.presence, .open)
        XCTAssertEqual(grid.tiles[.matrix(deck: 1, column: 1)]?.content.tags, [], "Its row says where")
        try head(1).ejectButton.onPress()
        waitUntil("empty") { (try? self.head(1).titleLabel.stringValue) == "Empty" }

        // On another deck than its row's it says so.
        openDeck(2)
        model.press(library.selected.allClips[0].id, on: 2)
        settle()
        XCTAssertEqual(grid.tiles[.matrix(deck: 1, column: 1)]?.content.tags, [.init(text: "2")])

        players.removeValue(forKey: 1)?.cleanup()
        PlaylistViewModel.shared.activeDecks[1] = nil
        decks.send(players)
        waitUntil("closed") { (try? self.head(1).titleLabel.stringValue) == "Closed" }
        XCTAssertTrue(try head(1).ejectButton.isHidden)
        try pressColumn(NSPoint(x: view.columnHeads.rect(of: 1).midX, y: 15))
        XCTAssertEqual(view.problem, "Deck 1 is closed")

        for _ in 0..<5 {
            try pressColumn(NSPoint(x: view.columnHeads.addRect.midX, y: view.columnHeads.addRect.midY))
            XCTAssertLessThanOrEqual(view.columnHeads.addRect.maxX, view.columnHeads.bounds.maxX, "The next press finds it")
        }
        XCTAssertEqual(library.selected.columns, 11)
        XCTAssertEqual(view.columnHeads.addRect.minX, view.columnHeads.rect(of: 11).minX)
    }

    func testRowsAndColumnsAreChangedByMenus() throws {
        model.addTab(.matrix)
        settle()
        let matrix = library.selectedID
        XCTAssertEqual(library.selected.rows.count, 0)
        XCTAssertTrue(view.columnHeads.isHidden && grid.scrollView.isHidden)
        let button = view.deckHeads.addRowButton
        XCTAssertEqual(button.frame.midX, view.deckHeads.bounds.midX, accuracy: 1)
        openDeck(2)
        XCTAssertEqual(view.newRowMenu().items.map(\.title).prefix(6), ["Open Deck 1", "Deck 2", "Open Deck 3", "Open Deck 4", "", "Open Mini 1"])
        choose(try item("Deck 2", in: view.newRowMenu()))
        XCTAssertEqual(shownDecks, [])
        choose(try item("Open Mini 3", in: view.newRowMenu()))
        XCTAssertEqual(shownDecks, [103], "It opens with its row")
        XCTAssertEqual(library.selected.rows.map(\.deck), [103, 2])
        XCTAssertNil(view.newRowMenu().items.first { $0.title == "Deck 2" })
        XCTAssertFalse(grid.scrollView.isHidden)
        choose(try item("Open Mini 3", in: view.rowMenu(103)))
        choose(try item("Show Deck 2 Window", in: view.rowMenu(2)))
        XCTAssertEqual(shownDecks, [103, 103, 2])

        library.add(["a", "b"].map { Clip(name: $0, file: nil) }, to: matrix, at: .matrix(deck: 2, column: 0))
        choose(try item("Insert Column Before", in: view.columnMenu(1)))
        XCTAssertEqual(library.selected.placedClips.map(\.place), [.matrix(deck: 2, column: 0), .matrix(deck: 2, column: 2)])
        XCTAssertFalse(try item("Clear Clips in Column", in: view.columnMenu(1)).isEnabled)
        choose(try item("Remove Column", in: view.columnMenu(1)))
        XCTAssertEqual(library.selected.columns, 6, "One without clips goes at once")
        choose(try item("Remove Row", in: view.rowMenu(103)))
        XCTAssertEqual(library.selected.rows.map(\.deck), [2])

        // It asks before clips go.
        func answer(_ response: NSApplication.ModalResponse) throws {
            window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: response)
            settle()
        }
        choose(try item("Clear Clips in Column", in: view.columnMenu(0)))
        try answer(.alertSecondButtonReturn)
        XCTAssertEqual(library.selected.allClips.count, 2)
        choose(try item("Clear Clips in Column", in: view.columnMenu(0)))
        try answer(.alertFirstButtonReturn)
        XCTAssertEqual(library.selected.allClips.map(\.name), ["b"])
        choose(try item("Clear Clips in Row", in: view.rowMenu(2)))
        try answer(.alertFirstButtonReturn)
        XCTAssertEqual(library.selected.allClips.count, 0)
        XCTAssertFalse(try item("Clear Clips in Row", in: view.rowMenu(2)).isEnabled)
        for _ in 0..<5 { library.removeColumn(0, from: matrix) }
        XCTAssertFalse(try item("Remove Column", in: view.columnMenu(0)).isEnabled)
        choose(try item("Delete Matrix", in: view.tabMenu(matrix)))
        XCTAssertEqual(library.tabs.map(\.name), ["Bank 1"])
    }

    func testAnEmptyPlaceIsChosenForPaste() throws {
        openDeck(1)
        model.addTab(.matrix)
        settle()
        let place = ClipPlace.matrix(deck: 1, column: 2)
        let paste = NSMenuItem(title: "Paste", action: #selector(ClipsGridView.paste(_:)), keyEquivalent: "v")
        XCTAssertFalse(grid.validateMenuItem(paste), "It needs a place")
        let tile = try XCTUnwrap(grid.tiles[place])
        tile.mouseDown(with: try event(.leftMouseDown, NSPoint(x: 20, y: 20), in: tile))
        XCTAssertEqual(grid.selectedPlace, place)
        XCTAssertEqual(grid.tiles[place]?.content.isSelected, true)
        XCTAssertEqual(view.emptyMenu(at: place).items.map(\.title), ["Add Files…", "Add Web Link…", "Paste"])
        library.add([Clip(name: "a", file: nil)], to: library.selectedID, at: place)
        settle()
        XCTAssertNil(grid.selectedPlace)
        XCTAssertEqual(grid.tiles[place]?.content.name, "a")
        let last = ClipPlace.matrix(deck: 1, column: 5)
        grid.scrollToEnd()
        settle()
        let end = try XCTUnwrap(grid.tiles[last])
        end.mouseDown(with: try event(.leftMouseDown, NSPoint(x: 20, y: 20), in: end))
        XCTAssertEqual(grid.selectedPlace, last)
        library.removeColumn(5, from: library.selectedID)
        settle()
        XCTAssertNil(grid.selectedPlace, "Gone with its column")
        library.addColumn(to: library.selectedID)
        settle()

        // Where something dropped goes.
        let frame = grid.frame(of: place)
        XCTAssertEqual(grid.matrixPlace(at: NSPoint(x: frame.midX, y: frame.midY)), place)
        XCTAssertEqual(grid.matrixPlace(at: NSPoint(x: frame.maxX + 2, y: frame.midY)), place)
        XCTAssertNil(grid.matrixPlace(at: NSPoint(x: frame.midX, y: frame.maxY + 20)))
        XCTAssertNil(grid.matrixPlace(at: NSPoint(x: grid.frame(of: .matrix(deck: 1, column: 5)).maxX + 20, y: frame.midY)))
    }

    func testAMatrixIsMappedTogetherWithItsMiniDecks() throws {
        openDeck(1)
        let mini = addMini(101)
        model.addTab(.matrix)
        settle()
        view.mappingButton.onPress()
        settle()
        XCTAssertTrue(model.midi.isMappingMode && mini.midi.isMappingMode)
        func press(_ note: UInt8, on midi: MIDIViewModel) {
            for status in [UInt8(0x90), 0x80] {
                midi.processMIDIForTesting(MIDIMessageWithSource(status: status, data1: note, data2: 100, sourceID: 42, sourceName: "Test",
                                                                 receivedAtNanoseconds: DispatchTime.now().uptimeNanoseconds))
            }
            settle()
        }
        // A column, then the eye of the mini deck, which is the mini deck's own.
        try pressColumn(NSPoint(x: view.columnHeads.rect(of: 2).midX, y: 15))
        XCTAssertEqual(view.mappingBar.text, "Matrix · Column 3  Press a pad, key or OSC control")
        press(36, on: model.midi)
        XCTAssertEqual(model.midi.store.pendingClip, .column(3))
        try XCTUnwrap(try head(101).layerButton).pressed()
        settle()
        XCTAssertNil(model.midi.store.pendingClip)
        XCTAssertEqual(mini.midi.store.pendingAction, .layerVisible)
        XCTAssertEqual(mini.layer?.enabled, true, "It does not press it")
        XCTAssertTrue(view.mappingBar.text.hasPrefix("Mini 1 · "), view.mappingBar.text)
        press(37, on: mini.midi)
        XCTAssertTrue(mini.midi.store.hasMapping(for: .layerVisible))
        try XCTUnwrap(try head(101).layerButton).pressed()
        settle()
        view.mappingBar.clearButton.onPress()
        settle()
        XCTAssertFalse(mini.midi.store.hasMapping(for: .layerVisible))
        let bar = try XCTUnwrap(try head(101).opacityBar)
        bar.mouseDown(with: try event(.leftMouseDown, NSPoint(x: 5, y: 5), in: bar))
        XCTAssertEqual(mini.midi.store.pendingAction, .layerOpacity)
        XCTAssertEqual(mini.layer?.opacity, 1)
        settle()
        XCTAssertTrue(view.mappingBar.text.contains("Move a knob"), view.mappingBar.text)

        // It asks before it takes an input, as the window's own places do.
        try XCTUnwrap(try head(101).layerButton).pressed()
        press(36, on: mini.midi)
        XCTAssertTrue(model.midi.store.hasMapping(for: .clip(.column(2))))
        XCTAssertFalse(mini.midi.store.hasMapping(for: .layerVisible))
        XCTAssertEqual(view.mappingBar.text, "Note 36: Clips · Matrix · Column 3 uses it")
        view.mappingBar.moveButton.onPress()
        settle()
        XCTAssertFalse(model.midi.store.hasMapping(for: .clip(.column(2))))
        XCTAssertTrue(mini.midi.store.hasMapping(for: .layerVisible))
        XCTAssertNil(mini.midi.store.pendingAction)
        XCTAssertNil(model.takenInput)
        model.midi.selectClipForMapping(.column(2))
        press(36, on: model.midi)
        XCTAssertEqual(model.takenInput?.users.map(\.deck), [101])
        try XCTUnwrap(try head(101).layerButton).pressed()
        settle()
        XCTAssertNil(model.takenInput, "Something else waits")

        // A fader that is used elsewhere goes on there, wherever it stands.
        func turn(_ value: UInt8, on midi: MIDIViewModel) {
            midi.processMIDIForTesting(MIDIMessageWithSource(status: 0xB0, data1: 20, data2: value, sourceID: 42, sourceName: "Test",
                                                             receivedAtNanoseconds: DispatchTime.now().uptimeNanoseconds))
        }
        XCTAssertTrue(mini.midi.store.setMapping(MIDIMap(action: .volume, channel: 0, noteOrCC: 20, isCC: true, deviceID: 0, deviceName: MIDIMap.allDevicesName)))
        var volumes: [Float] = []
        mini.midi.onCCValue = { if $0 == .volume { volumes.append($1) } }
        bar.mouseDown(with: try event(.leftMouseDown, NSPoint(x: 5, y: 5), in: bar))
        turn(60, on: mini.midi)
        XCTAssertNotNil(model.takenInput)
        XCTAssertEqual(volumes, [])

        // Only with the Matrix.
        library.select(library.tabs[0].id)
        settle()
        XCTAssertNil(model.takenInput, "What asked does not wait any more")
        turn(80, on: mini.midi)
        XCTAssertEqual(volumes.count, 1)
        XCTAssertTrue(view.learnsKeys(for: mini.midi, typedIn: window))
        XCTAssertFalse(view.learnsKeys(for: mini.midi, typedIn: nil))
        let own = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        own.isReleasedWhenClosed = false
        own.contentView = MiniDeckWindowRootView(deck: mini, master: master)
        XCTAssertTrue(view.learnsKeys(for: mini.midi, typedIn: own))
        XCTAssertFalse(view.learnsKeys(for: model.midi, typedIn: own))
        own.contentView = nil
        XCTAssertTrue(model.midi.isMappingMode)
        XCTAssertFalse(mini.midi.isMappingMode)
        XCTAssertNil(mini.midi.canLearn)
        library.select(library.tabs[1].id)
        settle()
        XCTAssertTrue(mini.midi.isMappingMode)
        view.mappingBar.doneButton.onPress()
        settle()
        XCTAssertFalse(model.midi.isMappingMode || mini.midi.isMappingMode)
        XCTAssertTrue(view.mappingBar.isHidden)
        view.mappingButton.onPress()
        settle()
        mini.midi.cancelMapping()
        settle()
        XCTAssertFalse(model.midi.isMappingMode, "One ends both")
        view.mappingButton.onPress()
        settle()
        view.stop()
        XCTAssertFalse(mini.midi.isMappingMode)
    }
}
