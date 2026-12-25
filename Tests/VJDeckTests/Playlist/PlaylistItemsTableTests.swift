import AppKit
import SwiftUI
import XCTest

@MainActor
final class PlaylistItemsTableTests: XCTestCase {
    @MainActor private final class Selection {
        var ids: Set<UUID> = []
        var binding: Binding<Set<UUID>> {
            Binding(get: { self.ids }, set: { self.ids = $0 })
        }
    }

    func testDragKeepsSourceRowsUntilMouseTrackingHasFinished() throws {
        let sourceID = PlaylistLibrary.allPlaylistID
        let original = [item("IRIS OUT"), item("Second")]
        let replacement = original.map { $0.duplicated() } + [item("Third")]
        let selection = Selection()
        let ended = expectation(description: "drag ended in the default run loop")
        let initial = content(sourceID, items: original, selection: selection)
        let coordinator = PlaylistItemsTable.Coordinator(initial)
        let table = table(coordinator)
        coordinator.update(initial, table: table)
        coordinator.beginDrag()

        let latest = content(sourceID, items: replacement, selection: selection, onEnd: { ended.fulfill() })
        coordinator.update(latest, table: table)
        XCTAssertEqual(coordinator.numberOfRows(in: table), 2)
        XCTAssertEqual(try payload(coordinator, table: table, row: 0).itemIDs, [original[0].id])

        coordinator.finishDrag(in: table)
        _ = RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.01))
        XCTAssertEqual(coordinator.numberOfRows(in: table), 2)

        wait(for: [ended], timeout: 1)
        XCTAssertEqual(coordinator.numberOfRows(in: table), 3)
        XCTAssertEqual(try payload(coordinator, table: table, row: 0).itemIDs, [replacement[0].id])
    }

    func testReadOnlySourceExportsSelectedRowsInDisplayOrder() throws {
        let items = [item("First"), item("Second"), item("Third")]
        let selection = Selection()
        let value = content(PlaylistLibrary.allPlaylistID, items: items, selection: selection)
        let coordinator = PlaylistItemsTable.Coordinator(value)
        let table = table(coordinator)
        coordinator.update(value, table: table)
        table.selectRowIndexes(IndexSet([0, 2]), byExtendingSelection: false)

        let selectedPayload = try payload(coordinator, table: table, row: 0)
        XCTAssertEqual(selectedPayload.sourcePlaylistID, PlaylistLibrary.allPlaylistID)
        XCTAssertEqual(selectedPayload.itemIDs, [items[0].id, items[2].id])
        XCTAssertEqual(try payload(coordinator, table: table, row: 1).itemIDs, [items[1].id])
    }

    func testSwitchingPlaylistsDoesNotReuseOldNativeRowSelection() {
        let items = [item("First"), item("Second")]
        let selection = Selection()
        selection.ids = [items[1].id]
        let initial = content(PlaylistLibrary.allPlaylistID, items: items, selection: selection)
        let coordinator = PlaylistItemsTable.Coordinator(initial)
        let table = table(coordinator)
        coordinator.update(initial, table: table)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 1))

        coordinator.update(content(UUID(), items: items, selection: selection), table: table)
        XCTAssertTrue(table.selectedRowIndexes.isEmpty)
    }

    func testDisabledDraggingDoesNotPublishAWriter() {
        let value = content(UUID(), items: [item("First")], selection: Selection(), canDrag: false)
        let coordinator = PlaylistItemsTable.Coordinator(value)
        let table = table(coordinator)
        coordinator.update(value, table: table)
        XCTAssertNil(coordinator.tableView(table, pasteboardWriterForRow: 0))
    }

    /// Decks, mini decks and other apps take the rows as files dragged from Finder.
    func testDraggedRowsCarryTheirFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["First 1.mp4", "둘째.mp4", "Third.mp4"].map { folder.appendingPathComponent($0) }
        for file in files { try Data().write(to: file) }
        let items = try files.map { try PlaylistItem(url: $0) }
            + [PlaylistItem(missingFileURL: folder.appendingPathComponent("Gone.mp4"))]
        let value = content(UUID(), items: items, selection: Selection())
        let coordinator = PlaylistItemsTable.Coordinator(value)
        let table = table(coordinator)
        coordinator.update(value, table: table)

        XCTAssertEqual(try droppedFiles(coordinator, table: table, rows: [0, 1]), files[0...1].map(path))

        // A file moved after its location was remembered is still found.
        let moved = folder.appendingPathComponent("Moved.mp4")
        _ = PlaylistItemLocationCache.shared.path(for: items[2])
        try FileManager.default.moveItem(at: files[2], to: moved)
        XCTAssertEqual(try droppedFiles(coordinator, table: table, rows: [2]), [path(moved)])
        XCTAssertEqual(PlaylistItemLocationCache.shared.path(for: items[2]).map { path(URL(fileURLWithPath: $0)) }, path(moved))

        // An entry without its file still moves within the playlists.
        XCTAssertEqual(try droppedFiles(coordinator, table: table, rows: [3]), [])
        XCTAssertEqual(try payload(coordinator, table: table, row: 3).itemIDs, [items[3].id])
    }

    /// A web video's cached file may be gone; its link always loads it, as the deck buttons do.
    func testADraggedWebVideoCarriesItsLink() throws {
        let link = try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=1"))
        let web = PlaylistItem(id: UUID(), bookmark: Data(), fileName: "Web", fileExtension: "mp4", webSourceURL: link)
        let value = content(UUID(), items: [web], selection: Selection())
        let coordinator = PlaylistItemsTable.Coordinator(value)
        let table = table(coordinator)
        coordinator.update(value, table: table)
        let writer = try XCTUnwrap(coordinator.tableView(table, pasteboardWriterForRow: 0))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([writer])
        XCTAssertEqual(pasteboard.deckMediaURL, link)
        XCTAssertFalse(pasteboard.types?.contains(.fileURL) == true)
        XCTAssertEqual(try payload(coordinator, table: table, row: 0).itemIDs, [web.id])
    }

    func testReorderingMultipleRowsToTheEndPreservesTheirOrder() {
        let id = UUID()
        var items = [item("First"), item("Second"), item("Third"), item("Fourth")]
        let payload = PlaylistItemDragPayload(sourcePlaylistID: id, itemIDs: [items[2].id, items[0].id])
        let value = content(id, items: items, selection: Selection(), canReorder: true,
                            onMove: { items.move(fromOffsets: $0, toOffset: $1) })
        XCTAssertTrue(PlaylistItemsTable.Coordinator(value).reorder(payload, to: -1))
        XCTAssertEqual(items.map(\.fileName), ["Second", "Fourth", "First", "Third"])
    }

    func testReorderRejectsReadOnlyOrFilteredListsAndAnotherSource() {
        let id = UUID()
        let items = [item("First")]
        let payload = PlaylistItemDragPayload(sourcePlaylistID: id, itemIDs: items.map(\.id))
        let readOnly = content(id, items: items, selection: Selection())
        XCTAssertFalse(PlaylistItemsTable.Coordinator(readOnly).reorder(payload, to: 1))
        let writable = content(UUID(), items: items, selection: Selection(), canReorder: true)
        XCTAssertFalse(PlaylistItemsTable.Coordinator(writable).reorder(payload, to: 1))
    }

    func testCellsRedrawOnlyWhenTheirDisplayChanges() throws {
        let id = UUID()
        var items = [item("First"), item("Second"), item("Third")]
        let selection = Selection()
        func value() -> PlaylistItemsTable { content(id, items: items, selection: selection) }
        let coordinator = PlaylistItemsTable.Coordinator(value())
        let table = table(coordinator)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 150))
        table.rowHeight = 30
        scroll.documentView = table
        coordinator.update(value(), table: table)
        let cells = try items.indices.map { row in
            try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? PlaylistItemCell)
        }
        let redraws = cells.map(\.displayUpdateCount)

        selection.ids = [items[1].id]
        coordinator.update(value(), table: table)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 1))
        XCTAssertEqual(cells.map(\.displayUpdateCount), redraws)

        items[2] = PlaylistItem(id: items[2].id, bookmark: Data(), fileName: "Renamed", fileExtension: "mp4")
        coordinator.update(value(), table: table)
        XCTAssertEqual(cells.map(\.displayUpdateCount), [redraws[0], redraws[1], redraws[2] + 1])
        XCTAssertEqual(cells[2].displayedTitle, "Renamed")
    }

    func testSwitchingPlaylistsRefillsTheExistingCellsWithoutAnimating() throws {
        let short = [item("B1"), item("B2")]
        let long = (1...6).map { item("A\($0)") }
        var shown = long
        func value(_ id: UUID) -> PlaylistItemsTable { content(id, items: shown, selection: Selection()) }
        let coordinator = PlaylistItemsTable.Coordinator(value(UUID()))
        let table = table(coordinator)
        table.headerView = nil
        table.rowHeight = 30
        table.intercellSpacing = .zero
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
        scroll.documentView = table
        coordinator.update(value(UUID()), table: table)
        let cells = try (0..<4).map { row in
            try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? PlaylistItemCell)
        }

        // SwiftUI applies updates inside an animation group.
        shown = short
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.allowsImplicitAnimation = true
            coordinator.update(value(UUID()), table: table)
        }
        XCTAssertEqual(coordinator.numberOfRows(in: table), 2)
        // A short table fills the 120pt visible area; an animated resize would still be 180pt tall.
        XCTAssertEqual(table.frame.height, 120, "the shorter playlist must not animate the table's height")
        for row in 0..<2 {
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false) as? PlaylistItemCell)
            XCTAssertIdentical(cell, cells[row])
            XCTAssertEqual(cell.displayedTitle, short[row].fileName)
        }

        shown = long
        coordinator.update(value(UUID()), table: table)
        XCTAssertEqual(coordinator.numberOfRows(in: table), 6)
        let refilled = try XCTUnwrap(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? PlaylistItemCell)
        XCTAssertEqual(refilled.displayedTitle, "A2")
    }

    func testControlClickOpensTheMenuInsteadOfPressingADeckButton() throws {
        func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        XCTAssertTrue(try event(.rightMouseDown).opensContextMenu)
        XCTAssertTrue(try event(.leftMouseDown, .control).opensContextMenu)
        XCTAssertTrue(try event(.leftMouseUp, .control).opensContextMenu)
        XCTAssertFalse(try event(.leftMouseDown).opensContextMenu)
        XCTAssertFalse(try event(.leftMouseDown, .command).opensContextMenu)
    }

    func testContextMenuMatchesTheRow() {
        let local = PlaylistItem(id: UUID(), bookmark: Data(), fileName: "Clip", fileExtension: "mov")
        let full = PlaylistItemRow.testRow(local, deckNumbers: [1, 2], canRemove: true, canRename: true)
        XCTAssertEqual(full.contextMenuItems().map(\.title),
                       ["Load to Deck 1", "Load to Deck 2", "", "Show in Finder", "", "Rename", "Remove from Playlist"])

        let missing = PlaylistItemRow.testRow(item("Gone"), deckNumbers: [1], canRemove: true, canRename: false)
        XCTAssertEqual(missing.contextMenuItems().map(\.title), ["Remove from Playlist"])

        let renaming = PlaylistItemRow.testRow(local, deckNumbers: [], canRename: true, isRenaming: true)
        let rename = renaming.contextMenuItems().first { $0.title == "Rename" }
        XCTAssertEqual(rename?.isEnabled, false)
    }

    func testRenameFieldCommitsOnReturnAndCancelsOnEscape() {
        var commits = 0, cancels = 0
        let cell = PlaylistItemCell()
        cell.apply(PlaylistItemRow.testRow(item("Clip"), isRenaming: true,
                                           onCommit: { commits += 1 }, onCancel: { cancels += 1 }))
        let field = NSTextField()
        XCTAssertTrue(cell.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(cell.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(cancels, 1)

        // Once the row is no longer renaming, ending the edit must not commit again.
        cell.apply(PlaylistItemRow.testRow(item("Clip"), onCommit: { commits += 1 }))
        cell.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
        XCTAssertEqual(commits, 1)
    }

    private func item(_ name: String) -> PlaylistItem {
        PlaylistItem(missingFileURL: URL(fileURLWithPath: "/test/\(name).mp4"))
    }

    private func content(
        _ id: UUID, items: [PlaylistItem], selection: Selection,
        canDrag: Bool = true, canReorder: Bool = false, onEnd: @escaping () -> Void = {},
        onMove: @escaping (IndexSet, Int) -> Void = { _, _ in XCTFail("Unexpected source reorder") }
    ) -> PlaylistItemsTable {
        PlaylistItemsTable(
            playlistID: id, items: items, selection: selection.binding,
            canDrag: canDrag, canReorder: canReorder,
            onDragStarted: {}, onDragEnded: onEnd,
            onMove: onMove,
            onDoubleClick: { _ in }, row: { PlaylistItemRow.testRow(items[$0], index: $0 + 1) }
        )
    }

    private func table(_ coordinator: PlaylistItemsTable.Coordinator) -> NSTableView {
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("track")))
        table.allowsMultipleSelection = true
        table.dataSource = coordinator
        table.delegate = coordinator
        return table
    }

    private func path(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    /// The files a deck reads from the dragged rows. The playlist itself must not add them again,
    /// and the sidebar takes the entries.
    private func droppedFiles(
        _ coordinator: PlaylistItemsTable.Coordinator, table: NSTableView, rows: IndexSet
    ) throws -> [String] {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects(rows.compactMap { coordinator.tableView(table, pasteboardWriterForRow: $0) }))
        XCTAssertFalse(PlaylistFileDrop.hasFiles(pasteboard))
        guard case .playlistItems = PlaylistSidebarView.content(of: pasteboard) else {
            XCTFail("the sidebar does not see entries")
            return []
        }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return (urls ?? []).map(path)
    }

    private func payload(
        _ coordinator: PlaylistItemsTable.Coordinator, table: NSTableView, row: Int
    ) throws -> PlaylistItemDragPayload {
        let writer = try XCTUnwrap(coordinator.tableView(table, pasteboardWriterForRow: row) as? NSPasteboardItem)
        let data = try XCTUnwrap(writer.data(forType: PlaylistItemsTable.Coordinator.itemType))
        return try JSONDecoder().decode(PlaylistItemDragPayload.self, from: data)
    }
}

extension PlaylistItemRow {
    static func testRow(
        _ item: PlaylistItem, index: Int = 1, deckNumbers: [Int] = [], canRemove: Bool = false,
        canRename: Bool = false, isRenaming: Bool = false,
        onCommit: @escaping () -> Void = {}, onCancel: @escaping () -> Void = {}
    ) -> PlaylistItemRow {
        PlaylistItemRow(
            item: item, index: index, isMissing: item.isMissing, deckNumbers: deckNumbers, loadedDeckNumbers: [],
            canRemove: canRemove, canRename: canRename, isRenaming: isRenaming,
            renameText: .constant(item.displayTitle),
            onLoadToDeck: { _ in }, onRemove: {}, onBeginRename: {},
            onCommitRename: onCommit, onCancelRename: onCancel
        )
    }
}
