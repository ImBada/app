import AppKit
import XCTest

/// Result rows and entries shared by the FastFind table tests.
@MainActor
enum PlaylistSearchTestRows {
    /// Files whose folder tags take two lines in a narrow table.
    static func tallEntries(_ count: Int) -> [PlaylistSearchEntry] {
        (0..<count).map {
            PlaylistSearchEntry(url: URL(fileURLWithPath:
                "/Grandparent folder with a long name/Parent folder one|Parent folder two|Parent folder three/Clip \($0) (Visual loop).mov"),
                isDirectory: false, size: 0, convertFullWidth: true)
        }
    }
}

extension PlaylistSearchResultRow {
    @MainActor
    static func plain(_ entries: [PlaylistSearchEntry], _ index: Int, deckNumbers: [Int] = [],
                      loaded: Set<Int> = [], onLoad: @escaping (Int) -> Void = { _ in }) -> PlaylistSearchResultRow {
        PlaylistSearchResultRow(entry: entries[index], index: index + 1, tokens: [], convertFullWidth: true,
                                deckNumbers: deckNumbers, loadedDeckNumbers: loaded, onLoadToDeck: onLoad)
    }
}

@MainActor
final class PlaylistSearchResultCellTests: XCTestCase {
    func testHeightGrowsWithTagLinesAndStopsAtTwo() {
        let short = [PlaylistSearchEntry(url: URL(fileURLWithPath: "/tmp/One/Title (Two).mov"), isDirectory: false,
                                         size: 0, convertFullWidth: true)]
        XCTAssertEqual(PlaylistSearchResultCell.height(of: .plain(short, 0), width: 500), 44)
        let tall = PlaylistSearchTestRows.tallEntries(1)
        XCTAssertEqual(PlaylistSearchResultCell.height(of: .plain(tall, 0), width: 300), 63)
        XCTAssertEqual(PlaylistSearchResultCell.height(of: .plain(tall, 0), width: 120), 63, "never more than two lines")
    }

    func testRedrawsOnlyWhenWhatItShowsChanges() {
        let entries = PlaylistSearchTestRows.tallEntries(2)
        let cell = PlaylistSearchResultCell(frame: NSRect(x: 0, y: 0, width: 400, height: 63))
        var loads: [Int] = []
        cell.apply(.plain(entries, 0, deckNumbers: [1, 2], onLoad: { loads.append($0) }))
        XCTAssertEqual(cell.displayUpdateCount, 1)
        cell.apply(.plain(entries, 0, deckNumbers: [1, 2], onLoad: { loads.append($0 * 10) }))
        XCTAssertEqual(cell.displayUpdateCount, 1, "a new closure alone does not redraw")
        cell.row?.onLoadToDeck(2)
        XCTAssertEqual(loads, [20], "but the newest action is used")
        cell.apply(.plain(entries, 0, deckNumbers: [1, 2], loaded: [1]))
        XCTAssertEqual(cell.displayUpdateCount, 2)
        cell.apply(.plain(entries, 1, deckNumbers: [1, 2], loaded: [1]))
        XCTAssertEqual(cell.displayUpdateCount, 3)
        XCTAssertEqual(cell.displayedTitle, "Clip 1")
    }

    func testOnlyDeckButtonsTakeTheMouse() throws {
        let entries = PlaylistSearchTestRows.tallEntries(1)
        let cell = PlaylistSearchResultCell(frame: NSRect(x: 0, y: 0, width: 400, height: 63))
        cell.apply(.plain(entries, 0, deckNumbers: [1, 2]))
        cell.layoutSubtreeIfNeeded()
        let container = NSView(frame: cell.frame)
        container.addSubview(cell)
        XCTAssertNil(cell.hitTest(NSPoint(x: 60, y: 20)), "the title area belongs to the table")
        let buttons = cell.deckButtons
        let center = container.convert(NSPoint(x: buttons.bounds.midX, y: buttons.bounds.midY), from: buttons)
        let hit = try XCTUnwrap(cell.hitTest(center))
        XCTAssertTrue(hit.isDescendant(of: buttons))
    }
}

@MainActor
final class PlaylistSearchResultCellLayoutTests: XCTestCase {
    func testALongExtensionStopsBeforeTheSize() {
        let entries = [PlaylistSearchEntry(url: URL(fileURLWithPath: "/tmp/Clip.averyveryverylongextension"),
                                           isDirectory: false, size: 123_456, convertFullWidth: true)]
        let cell = PlaylistSearchResultCell(frame: NSRect(x: 0, y: 0, width: 200, height: 44))
        cell.apply(.plain(entries, 0, deckNumbers: [1, 2]))
        cell.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(cell.sizeFrame.width, 0)
        XCTAssertLessThanOrEqual(cell.badgeFrame.maxX, cell.sizeFrame.minX)
        XCTAssertGreaterThan(cell.titleFrame.width, 20, "the filename keeps room")
    }

    func testDeckButtonsHaveTheirSizeBeforeLayout() {
        let entries = PlaylistSearchTestRows.tallEntries(1)
        let cell = PlaylistSearchResultCell(frame: NSRect(x: 0, y: 0, width: 400, height: 63))
        for count in [2, 4, 1] {
            cell.apply(.plain(entries, 0, deckNumbers: Array(1...count)))
            XCTAssertEqual(cell.deckButtons.frame.size, PlaylistDeckButtonsView.size(deckCount: count),
                           "its buttons' constraints fit as they arrive")
        }
    }

    func testTagsShowTheirOwnTextAndAllTagsAround() throws {
        let entries = PlaylistSearchTestRows.tallEntries(1)
        let cell = PlaylistSearchResultCell(frame: NSRect(x: 0, y: 0, width: 600, height: 63))
        cell.apply(.plain(entries, 0))
        cell.layoutSubtreeIfNeeded()
        let tags = cell.tags
        let arrangement = try XCTUnwrap(tags.arrangement)
        let first = try XCTUnwrap(arrangement.tags.first ?? nil)
        let single = tags.toolTipText(at: NSPoint(x: first.midX, y: first.midY))
        let all = tags.toolTipText(at: NSPoint(x: tags.bounds.maxX - 1, y: tags.bounds.maxY - 1))
        XCTAssertFalse(single.isEmpty)
        XCTAssertFalse(single.contains(" · "))
        XCTAssertTrue(all.contains(single) && all.contains(" · "))
        XCTAssertEqual(tags.view(tags, stringForToolTip: 0, point: NSPoint(x: first.midX, y: first.midY),
                                 userData: nil), single)
    }
}

@MainActor
final class PlaylistSearchViewTests: XCTestCase {
    func testAQuerySetElsewhereReplacesTheFieldBeingTypedIn() async throws {
        let scope = Scope()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("x".utf8).write(to: root.appendingPathComponent("Clip.mov"))
        scope.model.selectLocation(try PlaylistSearchLocation(url: root))
        try await waitUntil { scope.model.hasIndexed && !scope.model.isIndexing }
        try await nextTurn()
        let window = NSWindow(contentRect: scope.view.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = scope.view
        defer { window.contentView = nil }
        let field = scope.view.searchBar.field
        XCTAssertTrue(scope.view.searchBar.isEnabled)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(scope.view.searchBar.isEditing)
        field.currentEditor()?.string = "typed"
        scope.view.searchBar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        try await nextTurn()
        XCTAssertEqual(scope.model.query, "typed")
        XCTAssertEqual(field.currentEditor()?.string, "typed", "typing is left alone")

        scope.model.query = "saved search"
        try await nextTurn()
        XCTAssertEqual(scope.view.searchBar.text, "saved search")
        XCTAssertEqual(field.currentEditor()?.string, "saved search")
    }

    func testNarrowPaneKeepsControlsApart() throws {
        let scope = Scope()
        let view = scope.view
        view.skippedLabel.stringValue = "2 folders skipped: /a/very/long/skipped/path/one"
        view.skippedLabel.isHidden = false
        for width: CGFloat in [311, 220] {
            view.setFrameSize(NSSize(width: width, height: 500))
            view.layoutSubtreeIfNeeded()
            if width >= 311 {  // the pane's minimum width
                XCTAssertLessThanOrEqual(view.skippedLabel.frame.maxX, view.addButton.frame.minX)
            }
            XCTAssertLessThanOrEqual(view.sortButton.alignmentRect(forFrame: view.sortButton.frame).maxX,
                                     width - 8 + 0.5)
        }
    }

    func testHistoryLeavesAnotherLibrarySectionAlone() async throws {
        let scope = Scope()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = scope.model
        model.selectLocation(try PlaylistSearchLocation(url: root))
        try await waitUntil { !model.isIndexing }
        let library = PlaylistSearchLibraryViewController(model: model)
        library.loadView()
        library.select(section: 2)
        let builds = library.listBuildCount
        model.query = "clip"
        model.rememberSearch(explicit: true)
        XCTAssertEqual(model.preferences.recent.count, 1)
        try await nextTurn()
        XCTAssertEqual(library.listBuildCount, builds, "Saved is not rebuilt for Recent")
        model.saveSearch(named: "Clips")
        try await nextTurn()
        XCTAssertEqual(library.listBuildCount, builds + 1)
    }

    func testALongSavedListBuildsOnlyTheRowsInView() async throws {
        let scope = Scope()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = scope.model
        model.selectLocation(try PlaylistSearchLocation(url: root))
        try await waitUntil { !model.isIndexing }
        for index in 0..<200 {
            model.query = "query \(index)"
            model.saveSearch(named: "Saved \(index)")
        }
        XCTAssertEqual(model.preferences.saved.count, 200)
        let library = PlaylistSearchLibraryViewController(model: model)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: PlaylistSearchLibraryViewController.contentSize),
                              styleMask: [.titled], backing: .buffered, defer: true)
        library.loadView()
        window.contentView = library.view
        defer { window.contentView = nil }
        library.select(section: 2)
        window.contentView?.layoutSubtreeIfNeeded()
        let table = library.tableView
        XCTAssertEqual(table.numberOfRows, 200)
        XCTAssertLessThan(table.subviews.count, 20, "rows outside the view are not built")
        XCTAssertGreaterThan(table.rect(ofRow: 0).height, 40, "a saved search shows three lines")
    }

    func testLibraryEntriesWrapKeepPathEndsAndStartAtTheTop() async throws {
        let scope = Scope()
        let long = FileManager.default.temporaryDirectory
            .appendingPathComponent("A folder with a rather long name for the library popover test \(UUID().uuidString)")
            .appendingPathComponent("Another deeply nested folder that keeps going and going")
            .appendingPathComponent("Final folder")
        try FileManager.default.createDirectory(at: long, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: long.deletingLastPathComponent().deletingLastPathComponent()) }
        let model = scope.model
        model.selectLocation(try PlaylistSearchLocation(url: long))
        try await waitUntil { !model.isIndexing }
        model.addCurrentLocation()
        for index in 0..<20 {
            model.query = "recent \(index)"
            model.rememberSearch(explicit: true)
        }
        model.query = "short"
        model.saveSearch(named: "Short")
        model.query = "long"
        model.saveSearch(named: "Visual loops for the opening set and closing ceremony, with additional takes for the projector")
        for index in 0..<30 {
            model.query = "saved \(index)"
            model.saveSearch(named: "Saved \(index)")
        }

        let library = PlaylistSearchLibraryViewController(model: model)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: PlaylistSearchLibraryViewController.contentSize),
                              styleMask: [.titled], backing: .buffered, defer: true)
        library.loadView()
        window.contentView = library.view
        defer { window.contentView = nil }
        window.contentView?.layoutSubtreeIfNeeded()
        let table = library.tableView

        // A long bookmarked path takes two lines and keeps the folder it names.
        let path = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        path.layoutSubtreeIfNeeded()
        let pathLabel = try XCTUnwrap(Self.labels(in: path).first)
        let pathText = pathLabel.stringValue
        XCTAssertTrue(pathText.hasSuffix("Final folder"), pathText)
        XCTAssertTrue(pathText.contains("…"), pathText)
        let font = try XCTUnwrap(pathLabel.font)
        XCTAssertGreaterThan(pathLabel.frame.height, (font.ascender - font.descender) * 1.5, "it uses both lines")
        XCTAssertGreaterThan(pathText.count, 60, "it is cut only as much as two lines need")

        // A narrower column (a scroller appearing) fits the path again.
        let column = try XCTUnwrap(table.tableColumns.first)
        column.width -= 60
        window.contentView?.layoutSubtreeIfNeeded()
        let narrowed = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: false))
        let narrowedText = try XCTUnwrap(Self.labels(in: narrowed).first?.stringValue)
        XCTAssertLessThan(narrowedText.count, pathText.count)
        XCTAssertTrue(narrowedText.hasSuffix("Final folder"), narrowedText)

        // A long saved name takes two lines; the gap below an entry is not part of it.
        library.select(section: 2)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(table.rect(ofRow: 1).height, table.rect(ofRow: 0).height + 10)
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        XCTAssertLessThan(cell.frame.height, table.rect(ofRow: 0).height)

        // Another list starts at its top.
        table.scrollRowToVisible(31)
        XCTAssertGreaterThan(table.visibleRect.minY, 0)
        library.select(section: 1)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.visibleRect.minY, 0)
    }

    private static func labels(in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? labels(in: $0) }
    }

    func testTypingOnlyUpdatesTheLibraryButtons() async throws {
        let scope = Scope()
        let library = PlaylistSearchLibraryViewController(model: scope.model)
        library.loadView()
        library.select(section: 2)
        let builds = library.listBuildCount
        scope.model.query = "something"
        try await nextTurn()
        XCTAssertEqual(library.listBuildCount, builds, "the list is not rebuilt for each key")
        scope.model.query = ""
        try await nextTurn()
        XCTAssertFalse(library.canSaveCurrentSearch)
        XCTAssertEqual(library.listBuildCount, builds)
    }

    func testDisabledUntilIndexedAndShowsTheReason() throws {
        let scope = Scope()
        let view = scope.view
        XCTAssertFalse(view.searchBar.isEnabled)
        XCTAssertEqual(view.searchBar.field.placeholderString, "Search unavailable")
        XCTAssertEqual(view.overlayLabel.stringValue, "Choose a folder to enable indexing.")
        XCTAssertEqual(view.pathLabel.stringValue, "Choose a folder to search")
        XCTAssertFalse(view.indexButton.isEnabled)
        XCTAssertEqual(view.countLabel.stringValue, "0 results · 0 indexed")
        XCTAssertFalse(view.addButton.isEnabled)
    }

    func testFindsIndexedFilesAndOffersTheirActions() async throws {
        let scope = Scope()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Alpha clip.mov", "Beta clip.mov", "Other.mov"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(name))
        }
        let model = scope.model
        model.selectLocation(try PlaylistSearchLocation(url: root))
        try await waitUntil { model.hasIndexed && !model.isIndexing }
        scope.view.searchBar.field.stringValue = "clip"
        scope.view.searchBar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(model.query, "clip", "typing searches")
        try await waitUntil { !model.isSearching && model.results.count == 2 }
        try await nextTurn()
        let view = scope.view
        XCTAssertTrue(view.searchBar.isEnabled)
        XCTAssertEqual(view.resultsTable.numberOfRows, 2)
        XCTAssertEqual(view.countLabel.stringValue, "2 results · 3 indexed")
        XCTAssertEqual(view.pathLabel.stringValue, model.directory?.path)
        XCTAssertEqual(view.indexButton.shown.title, "Reindex")

        model.selectedResultIDs = [model.results[1].id]
        try await nextTurn()
        XCTAssertEqual(view.resultsTable.selectedRowIndexes, [1])
        XCTAssertTrue(view.addButton.isEnabled)

        // A context click on an unselected row acts on that row alone.
        let titles = view.contextMenuTitles(clickedRow: 0)
        XCTAssertEqual(Array(titles.prefix(5)),
                       ["Quick Look", "Copy Full Path", "Copy Filename Only", "", "Reveal in Finder"])
        XCTAssertEqual(titles.last, "Add to Playlist")

        let sort = try XCTUnwrap(view.sortButton.menu)
        view.menuNeedsUpdate(sort)
        XCTAssertEqual(sort.items.dropFirst().compactMap { $0.title.isEmpty ? nil : $0.title }, ["Sort", "Descending"])
        let orders = try XCTUnwrap(sort.items.first { $0.title == "Sort" && $0.submenu != nil }?.submenu)
        XCTAssertEqual(orders.items.map(\.title), PlaylistSearchSort.allCases.map(\.title))
        XCTAssertEqual(orders.items.first { $0.state == .on }?.title, model.sort.title)
    }

    func testQuickLookArrowKeysMoveTheResultSelection() async throws {
        let scope = Scope()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Alpha clip.mov", "Beta clip.mov"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(name))
        }
        let model = scope.model
        model.selectLocation(try PlaylistSearchLocation(url: root))
        try await waitUntil { model.hasIndexed && !model.isIndexing }
        scope.view.searchBar.field.stringValue = "clip"
        scope.view.searchBar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        try await waitUntil { !model.isSearching && model.results.count == 2 }
        let window = NSWindow(contentRect: scope.view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = scope.view
        try await nextTurn()
        model.selectedResultIDs = [model.results[0].id]
        try await nextTurn()

        func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = [.numericPad, .function]) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: characters,
                             charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        }
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        XCTAssertTrue(scope.view.previewPanel(nil, handle: key(125, down)))
        XCTAssertEqual(scope.view.resultsTable.selectedRowIndexes, [1])
        try await nextTurn()
        XCTAssertEqual(model.selectedResultIDs, [model.results[1].id], "the preview follows this selection")
        XCTAssertTrue(scope.view.previewPanel(nil, handle: key(126, up)))
        XCTAssertEqual(scope.view.resultsTable.selectedRowIndexes, [0])
        XCTAssertFalse(scope.view.previewPanel(nil, handle: key(49, " ")), "Space still closes Quick Look")
        XCTAssertFalse(scope.view.previewPanel(nil, handle: key(53, "\u{1b}")), "so does Esc")
        XCTAssertFalse(scope.view.previewPanel(nil, handle: key(125, down, [.shift, .numericPad, .function])),
                       "Shift-↓ stays with Quick Look")
        XCTAssertEqual(scope.view.resultsTable.selectedRowIndexes, [0])
    }

    func testErrorBannerShowsAndDismisses() async throws {
        let scope = Scope()
        scope.model.errorMessage = "Something went wrong"
        try await nextTurn()
        XCTAssertFalse(scope.view.errorBanner.isHidden)
        XCTAssertEqual(scope.view.errorBanner.message, "Something went wrong")
        scope.view.errorBanner.onDismiss()
        XCTAssertNil(scope.model.errorMessage)
        try await nextTurn()
        XCTAssertTrue(scope.view.errorBanner.isHidden)
    }

    func testChangesWaitForOneReconcileOnTheNextTurn() async throws {
        let scope = Scope()
        let before = scope.view.reconcileCount
        scope.model.errorMessage = "One"
        scope.model.errorMessage = "Two"
        scope.model.descending.toggle()
        XCTAssertEqual(scope.view.reconcileCount, before)
        try await nextTurn()
        XCTAssertEqual(scope.view.reconcileCount, before + 1)
        XCTAssertEqual(scope.view.errorBanner.message, "Two")
        scope.view.detach()
        scope.model.errorMessage = "Three"
        try await nextTurn()
        XCTAssertEqual(scope.view.reconcileCount, before + 1, "a detached pane stops following the model")
    }

    private func nextTurn() async throws {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out")
    }

    /// A FastFind pane over its own search model and defaults.
    @MainActor private final class Scope {
        let suite = "PlaylistSearchViewTests.\(UUID().uuidString)"
        let defaults: UserDefaults
        let model: PlaylistSearchViewModel
        let view: PlaylistSearchView

        init() {
            defaults = UserDefaults(suiteName: suite)!
            model = PlaylistSearchViewModel(defaults: defaults)
            view = PlaylistSearchView(model: model, playlist: .shared)
            view.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
            view.layoutSubtreeIfNeeded()
        }

        deinit {
            MainActor.assumeIsolated {
                view.detach()
                model.cancelIndexing()
            }
            defaults.removePersistentDomain(forName: suite)
        }
    }
}

private extension PlaylistSearchView {
    func contextMenuTitles(clickedRow row: Int) -> [String] {
        let menu = NSMenu()
        resultsCoordinator.menuItems(forRow: row).forEach(menu.addItem)
        return menu.items.map { $0.isSeparatorItem ? "" : $0.title }
    }
}
