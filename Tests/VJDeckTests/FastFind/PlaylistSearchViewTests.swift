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
final class PlaylistSearchViewTests: XCTestCase {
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
