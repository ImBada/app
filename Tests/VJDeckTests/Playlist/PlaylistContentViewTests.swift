import AppKit
import XCTest

@MainActor
final class PlaylistContentViewTests: XCTestCase {
    func testShowsTheSelectedPlaylistAndFiltersItOnTheNextTurn() throws {
        let scope = try Scope(itemNames: ["Alpha", "Beta", "Gamma"])
        let view = scope.view
        XCTAssertEqual(view.itemsTable.numberOfRows, 3)
        XCTAssertFalse(view.itemsScrollView.superview?.isHidden ?? true)

        scope.vm.searchText = "beta"
        nextTurn()
        XCTAssertEqual(view.itemsTable.numberOfRows, 1)
        XCTAssertEqual(view.searchBar.text, "beta", "the field shows a query set elsewhere")
        XCTAssertTrue(view.noResultsLabel.isHidden)

        view.searchBar.field.stringValue = "nothing matches"
        view.searchBar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(scope.vm.searchText, "nothing matches")
        XCTAssertEqual(view.itemsTable.numberOfRows, 0, "typing filters right away")
        XCTAssertFalse(view.noResultsLabel.isHidden)

        scope.vm.searchText = ""
        scope.vm.selectedPlaylistID = nil
        nextTurn()
        XCTAssertEqual(view.emptyLabel.stringValue, "Select or create a playlist")
    }

    func testReturnRenamesTheSelectedEntryAndCommandDeleteRemovesIt() throws {
        let scope = try Scope(itemNames: ["Alpha", "Beta"])
        let view = scope.view
        let beta = try XCTUnwrap(scope.items.last)

        scope.vm.selectedItemIDs = [beta.id]
        nextTurn()
        XCTAssertTrue(view.performKeyEquivalent(with: key(36)))
        XCTAssertEqual(view.editingItemID, beta.id)
        XCTAssertEqual(view.itemEditName, "Beta")
        XCTAssertFalse(view.performKeyEquivalent(with: key(36)), "Return is off while renaming")
        XCTAssertFalse(view.performKeyEquivalent(with: key(51, .command)), "and so is Command-Delete")

        let cell = try XCTUnwrap(view.itemsTable.view(atColumn: 0, row: 1, makeIfNecessary: false) as? PlaylistItemCell)
        XCTAssertTrue(cell.row?.isRenaming == true)
        cell.row?.renameText.wrappedValue = "Renamed"
        view.commitItemRename()
        XCTAssertNil(view.editingItemID)
        XCTAssertEqual(scope.playlist?.items.last?.displayTitle, "Renamed")
        XCTAssertEqual(cell.row?.isRenaming, false)

        view.cancelItemRename()
        XCTAssertTrue(view.performKeyEquivalent(with: key(76)), "the keypad's Enter renames too")
        XCTAssertEqual(view.editingItemID, beta.id)
        view.cancelItemRename()

        XCTAssertTrue(view.performKeyEquivalent(with: key(51, .command)))
        XCTAssertEqual(scope.playlist?.items.map(\.id), [scope.items[0].id])
        XCTAssertTrue(scope.vm.selectedItemIDs.isEmpty)
        XCTAssertEqual(view.itemsTable.numberOfRows, 1)
    }

    func testARenameIsKeptWhenThePlaylistChangesAndEndsWhenItsRowGoes() throws {
        let scope = try Scope(itemNames: ["Alpha", "Beta"])
        let view = scope.view
        let alpha = scope.items[0]

        view.beginItemRename(alpha, in: scope.playlistID)
        view.cell(forItem: alpha.id)?.row?.renameText.wrappedValue = "Kept"
        scope.vm.selectedPlaylistID = PlaylistLibrary.allPlaylistID
        nextTurn()
        XCTAssertNil(view.editingItemID)
        XCTAssertEqual(scope.vm.library.playlists[scope.playlistID]?.items.first?.displayTitle, "Kept")

        scope.vm.selectedPlaylistID = scope.playlistID
        nextTurn()
        let beta = scope.items[1]
        view.beginItemRename(beta, in: scope.playlistID)
        XCTAssertEqual(view.editingItemID, beta.id)
        scope.vm.library.playlists[scope.playlistID]?.items.removeAll { $0.id == beta.id }
        nextTurn()
        XCTAssertNil(view.editingItemID, "the rename ends with its row")
        XCTAssertTrue(view.performKeyEquivalent(with: key(51, .command)), "and the shortcuts come back")
    }

    func testBottomBarFollowsSelectionAndMappingMode() throws {
        let scope = try Scope(itemNames: ["Alpha"])
        let view = scope.view
        let midi = scope.vm.midiViewModel
        XCTAssertTrue(view.addButton.isEnabled)
        XCTAssertTrue(view.removeButton.isHidden)
        XCTAssertTrue(view.deckLoadButtons.allSatisfy(\.isHidden))

        scope.vm.selectedItemIDs = [scope.items[0].id]
        nextTurn()
        XCTAssertFalse(view.removeButton.isHidden)

        view.linkButton.performClick(nil)
        defer { if midi.isMappingMode { midi.cancelMapping() } }
        XCTAssertTrue(midi.isMappingMode)
        XCTAssertTrue(view.deckLoadButtons.allSatisfy { !$0.isHidden })
        view.deckLoadButtons[1].performClick(nil)
        XCTAssertEqual(midi.pendingAction, .playlistLoadDeck2, "in mapping mode a click picks the action")
        XCTAssertEqual(view.deckLoadButtons[1].borderWidth, 2)

        view.frame.size.width = 311  // the pane beside the sidebar in the narrowest window
        view.layoutSubtreeIfNeeded()
        let firstMapped = try XCTUnwrap(view.subviews.compactMap { $0 as? MappableControlButton }
            .filter { !$0.isHidden }.map(\.frame.minX).min())
        XCTAssertLessThanOrEqual(view.removeButton.frame.maxX, firstMapped, "mapping buttons never cover −")

        midi.cancelMapping()
        nextTurn()
        XCTAssertTrue(view.deckLoadButtons.allSatisfy(\.isHidden))
        XCTAssertEqual(view.deckLoadButtons[1].borderWidth, 1)

        scope.vm.selectedPlaylistID = PlaylistLibrary.allPlaylistID
        nextTurn()
        XCTAssertFalse(view.addButton.isEnabled, "nothing is added to ALL")
    }

    func testOpeningASidebarFolderLeavesTheEntriesAlone() throws {
        let scope = try Scope(itemNames: ["Alpha"])
        let groupID = try XCTUnwrap(scope.vm.createGroup(name: "Content \(UUID().uuidString)"))
        defer { scope.vm.deleteGroup(id: groupID, deletePlaylists: true) }
        nextTurn()
        let count = scope.view.reconcileCount

        scope.vm.toggleGroupExpanded(id: groupID)
        nextTurn()
        XCTAssertEqual(scope.view.reconcileCount, count)

        scope.vm.renameItem(id: scope.items[0].id, in: scope.playlistID, to: "Renamed")
        nextTurn()
        XCTAssertEqual(scope.view.reconcileCount, count + 1, "other library changes still arrive")
    }

    /// An entry whose file went away after it was added says so, until the file is back.
    func testEntriesShowThatTheirFileIsMissing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["Kept", "Gone", "Moved", "Web"].map { folder.appendingPathComponent("\($0).mp4") }
        for file in files { try Data().write(to: file) }
        var items = try files.dropLast().map { try PlaylistItem(url: $0) }
        items.append(try PlaylistItem(url: files[3], webSourceURL: URL(string: "https://example.com/\(UUID())")))
        try FileManager.default.removeItem(at: files[3])
        let scope = try Scope(items: items)
        let check = scope.vm.fileCheck
        func shown() -> [Bool?] { items.map { scope.view.cell(forItem: $0.id)?.showsMissing } }
        wait { !check.isChecking }
        XCTAssertEqual(shown(), [false, false, false, false], "a web video loads again from its link")
        XCTAssertEqual(items.map { scope.view.cell(forItem: $0.id)?.displayedBadge }, ["MP4", "MP4", "MP4", "WEB"])

        // Files change in Finder; coming back to VJDeck looks again.
        try FileManager.default.removeItem(at: files[1])
        try FileManager.default.moveItem(at: files[2], to: folder.appendingPathComponent("Elsewhere.mp4"))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        wait { shown() == [false, true, false, false] }
        XCTAssertEqual(scope.view.cell(forItem: items[1].id)?.showsDeckButtons, true, "the file may come back")

        try Data().write(to: files[1])
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: NSWorkspace.shared)
        wait { shown() == [false, false, false, false] }

        // Finder deletes into the Trash, where the entry's bookmark follows the file.
        let trash = folder.appendingPathComponent(".Trash")
        let trashed = trash.appendingPathComponent("Kept.mp4")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: files[0], to: trashed)
        XCTAssertEqual(items[0].resolveURL()?.lastPathComponent, "Kept.mp4")
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        wait { shown() == [true, false, false, false] }
        // Put Back, after a load remembered the place in the Trash.
        PlaylistItemLocationCache.shared.update(trashed, for: items[0])
        XCTAssertNil(items[0].findFile())
        try FileManager.default.moveItem(at: trashed, to: files[0])
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        wait { shown() == [false, false, false, false] }

        // A load finds out by itself.
        try FileManager.default.removeItem(at: files[1])
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        let previous = scope.vm.activeDecks[4]
        scope.vm.activeDecks[4] = deck
        defer { scope.vm.activeDecks[4] = previous }
        XCTAssertFalse(scope.vm.loadToDeck(item: items[1], deckNumber: 4))
        wait { shown() == [false, true, false, false] }

        // A closed window leaves the files alone.
        scope.view.windowWillClose()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertFalse(check.isChecking)
    }

    func testDroppedFilesAreAddedAfterTheDragAndNotToAll() throws {
        let scope = try Scope(itemNames: [])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("content-\(UUID().uuidString).mp4")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let pasteboard = NSPasteboard(name: .init("PlaylistContentViewTests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([file as NSURL])

        XCTAssertTrue(scope.view.dropFiles(from: pasteboard))
        XCTAssertEqual(scope.playlist?.items.count, 0, "nothing is added inside the drop")
        nextTurn()
        XCTAssertEqual(scope.playlist?.items.count, 1)

        scope.vm.selectedPlaylistID = PlaylistLibrary.allPlaylistID
        XCTAssertFalse(scope.view.dropFiles(from: pasteboard))
    }

    // MARK: Helpers

    private func wait(_ condition: @escaping () -> Bool, line: UInt = #line) {
        let limit = Date().addingTimeInterval(10)
        while !condition(), Date() < limit { nextTurn() }
        XCTAssertTrue(condition(), line: line)
    }

    private func nextTurn() {
        let turn = expectation(description: "next main-queue turn")
        DispatchQueue.main.async { turn.fulfill() }
        wait(for: [turn], timeout: 1)
    }

    private func key(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: keyCode == 51 ? "\u{8}" : "\r",
                         charactersIgnoringModifiers: keyCode == 51 ? "\u{8}" : "\r",
                         isARepeat: false, keyCode: keyCode)!
    }

    /// A playlist in the shared library, selected and shown, removed again when the test ends.
    @MainActor private final class Scope {
        let vm = PlaylistViewModel.shared
        let playlistID: UUID
        let items: [PlaylistItem]
        let view: PlaylistContentView
        private let previousSelection: UUID?
        var playlist: Playlist? { vm.library.playlists[playlistID] }

        convenience init(itemNames: [String]) throws {
            try self.init(items: itemNames.map { PlaylistItem(missingFileURL: URL(fileURLWithPath: "/test/\($0).mp4")) })
        }

        init(items: [PlaylistItem]) throws {
            self.items = items
            previousSelection = vm.selectedPlaylistID
            playlistID = try XCTUnwrap(vm.createPlaylist(name: "Content \(UUID().uuidString)"))
            vm.library.playlists[playlistID]?.items = items
            vm.selectedPlaylistID = playlistID
            vm.searchText = ""
            view = PlaylistContentView(vm: vm)
            view.frame = NSRect(x: 0, y: 0, width: 500, height: 600)
            view.layoutSubtreeIfNeeded()
            view.itemsTable.layoutSubtreeIfNeeded()
        }

        deinit {
            MainActor.assumeIsolated {
                vm.searchText = ""
                vm.deletePlaylist(id: playlistID)
                vm.selectedPlaylistID = previousSelection
            }
        }
    }
}

private extension PlaylistContentView {
    func cell(forItem id: UUID) -> PlaylistItemCell? {
        guard let row = (0..<itemsTable.numberOfRows).first(where: {
            (itemsTable.view(atColumn: 0, row: $0, makeIfNecessary: false) as? PlaylistItemCell)?.row?.item.id == id
        }) else { return nil }
        return itemsTable.view(atColumn: 0, row: row, makeIfNecessary: false) as? PlaylistItemCell
    }
}
