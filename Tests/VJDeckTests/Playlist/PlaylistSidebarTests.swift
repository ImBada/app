import AppKit
import Combine
import UniformTypeIdentifiers
import XCTest

@MainActor
final class PlaylistSidebarTests: XCTestCase {
    // MARK: View model

    func testTogglingAFolderReachesLibrarySubscribersMarkedAsAToggle() throws {
        let vm = PlaylistViewModel.shared
        let groupID = try XCTUnwrap(vm.createGroup(name: "Expansion \(UUID().uuidString)"))
        defer { vm.deleteGroup(id: groupID, deletePlaylists: true) }

        var toggles: [Bool] = []
        let observer = vm.libraryDidChange.sink { [weak vm] in toggles.append(vm?.isTogglingGroup == true) }
        defer { observer.cancel() }

        vm.toggleGroupExpanded(id: groupID)
        XCTAssertEqual(toggles, [true], "views that show entries can skip a folder toggle")
        XCTAssertEqual(vm.library.groups[groupID]?.isExpanded, false)

        PlaylistStore.flushPendingWrites()
        guard case .loaded(let saved) = PlaylistStore.load() else {
            return XCTFail("the toggle should have been saved")
        }
        XCTAssertEqual(saved.groups[groupID]?.isExpanded, false)

        vm.renameGroup(id: groupID, name: "Renamed \(UUID().uuidString)")
        XCTAssertEqual(toggles.last, false, "other library edits reach every view")
    }

    func testTogglingAnUnknownFolderDoesNothing() {
        let vm = PlaylistViewModel.shared
        var didChange = 0
        let observer = vm.libraryDidChange.sink { didChange += 1 }
        defer { observer.cancel() }

        vm.toggleGroupExpanded(id: UUID())
        XCTAssertEqual(didChange, 0)
    }

    // MARK: Rows

    func testRowsListAllFastFindThenFoldersWithTheirOpenPlaylists() {
        let fixture = Fixture()
        let rows = PlaylistSidebarRows.make(
            library: fixture.library, allPlaylist: fixture.all, selectedID: fixture.inOpen.id, isReadOnly: false
        )
        XCTAssertEqual(rows.map(\.id), [
            PlaylistLibrary.allPlaylistID, PlaylistSearchViewModel.sidebarID,
            PlaylistLibrary.historyGroupID, fixture.history.id,
            fixture.open.id, fixture.inOpen.id,
            fixture.closed.id,
            fixture.topLevel.id,
        ])
        XCTAssertEqual(rows[5].kind, .playlist(groupID: fixture.open.id))
        XCTAssertEqual(rows[6].kind, .group(isExpanded: false))
        XCTAssertEqual(rows.filter(\.isSelected).map(\.id), [fixture.inOpen.id])
        XCTAssertEqual(rows[0].itemCount, 2)

        let editable = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.canEdit) })
        XCTAssertEqual(editable[PlaylistLibrary.allPlaylistID], false)
        XCTAssertEqual(editable[PlaylistLibrary.historyGroupID], false)
        XCTAssertEqual(editable[fixture.history.id], false)
        XCTAssertEqual(editable[fixture.open.id], true)
        XCTAssertEqual(editable[fixture.topLevel.id], true)
        XCTAssertEqual(rows.first { $0.id == PlaylistLibrary.allPlaylistID }?.canDelete, false)
        XCTAssertEqual(rows.first { $0.id == fixture.topLevel.id }?.canDelete, true)

        let readOnly = PlaylistSidebarRows.make(
            library: fixture.library, allPlaylist: fixture.all, selectedID: nil, isReadOnly: true
        )
        XCTAssertFalse(readOnly.contains { $0.canEdit || $0.canDelete })
    }

    func testDropsFollowTheSidebarRules() {
        let fixture = Fixture()
        let rows = PlaylistSidebarRows.make(
            library: fixture.library, allPlaylist: fixture.all, selectedID: nil, isReadOnly: false
        )
        func row(_ id: UUID) -> PlaylistSidebarRow { rows.first { $0.id == id }! }
        func drop(_ content: PlaylistSidebarDrop.Content, on id: UUID, readOnly: Bool = false) -> PlaylistSidebarDrop? {
            PlaylistSidebarDrop.validate(content, on: row(id), library: fixture.library, isReadOnly: readOnly)
        }
        let payload = PlaylistItemDragPayload(sourcePlaylistID: fixture.topLevel.id, itemIDs: [UUID()])

        XCTAssertEqual(drop(.playlistItems(payload), on: fixture.inOpen.id),
                       .copyItems(itemIDs: payload.itemIDs, sourcePlaylistID: fixture.topLevel.id))
        XCTAssertNil(drop(.playlistItems(payload), on: fixture.topLevel.id), "not onto its own playlist")
        XCTAssertNil(drop(.playlistItems(payload), on: fixture.open.id), "not onto a folder")
        XCTAssertNil(drop(.playlistItems(payload), on: fixture.history.id), "not into History")
        XCTAssertNil(drop(.playlistItems(payload), on: PlaylistLibrary.allPlaylistID), "not into ALL")
        XCTAssertNil(drop(.playlistItems(payload), on: fixture.inOpen.id, readOnly: true))
        XCTAssertEqual(drop(.files, on: fixture.topLevel.id), .addFiles)
        XCTAssertNil(drop(.files, on: PlaylistSearchViewModel.sidebarID))
        XCTAssertNil(drop(.files, on: fixture.topLevel.id, readOnly: true))

        XCTAssertEqual(drop(.sidebarItem(fixture.topLevel.id), on: fixture.open.id), .moveSidebarItem(fixture.topLevel.id))
        XCTAssertEqual(drop(.sidebarItem(fixture.topLevel.id), on: fixture.inOpen.id), .moveSidebarItem(fixture.topLevel.id))
        XCTAssertNil(drop(.sidebarItem(fixture.closed.id), on: fixture.open.id), "a folder does not go in a folder")
        XCTAssertNil(drop(.sidebarItem(fixture.topLevel.id), on: fixture.topLevel.id))
        XCTAssertNil(drop(.sidebarItem(fixture.topLevel.id), on: PlaylistLibrary.historyGroupID))
        XCTAssertNil(drop(.sidebarItem(fixture.topLevel.id), on: fixture.history.id))
        XCTAssertNil(drop(.sidebarItem(fixture.history.id), on: fixture.topLevel.id), "History stays put")
        XCTAssertNil(drop(.sidebarItem(fixture.topLevel.id), on: fixture.open.id, readOnly: true))
    }

    func testPasteboardContent() throws {
        let sidebar = NSPasteboard(name: .init("sidebar-test-\(UUID().uuidString)"))
        defer { sidebar.releaseGlobally() }
        let id = UUID()
        sidebar.clearContents()
        sidebar.setString(id.uuidString, forType: PlaylistSidebarView.sidebarItemType)
        guard case .sidebarItem(id) = PlaylistSidebarView.content(of: sidebar) else {
            return XCTFail("expected the dragged sidebar row")
        }

        let payload = PlaylistItemDragPayload(sourcePlaylistID: UUID(), itemIDs: [UUID(), UUID()])
        sidebar.clearContents()
        sidebar.setData(try JSONEncoder().encode(payload), forType: .init(UTType.playlistItems.identifier))
        guard case .playlistItems(let read) = PlaylistSidebarView.content(of: sidebar) else {
            return XCTFail("expected playlist entries")
        }
        XCTAssertEqual(read.itemIDs, payload.itemIDs)

        let file = URL(fileURLWithPath: "/tmp/clip.mp4")
        sidebar.clearContents()
        sidebar.writeObjects([file as NSURL])
        guard case .files = PlaylistSidebarView.content(of: sidebar) else { return XCTFail("expected files") }
        XCTAssertEqual(PlaylistFileDrop.urls(on: sidebar), [file])
    }

    // MARK: View

    func testFolderToggleRemovesOnlyItsRowsAndKeepsTheOtherCells() throws {
        let scope = try LibraryScope()
        let view = scope.view
        let groupRow = try XCTUnwrap(view.rows.firstIndex { $0.id == scope.groupID })
        let groupCell = try XCTUnwrap(view.cell(forRowWith: scope.groupID))
        let allCell = try XCTUnwrap(view.cell(forRowWith: PlaylistLibrary.allPlaylistID))
        let allRedraws = allCell.displayUpdateCount
        XCTAssertTrue(view.rows.contains { $0.id == scope.playlistID })

        view.activate(row: groupRow)
        XCTAssertFalse(view.rows.contains { $0.id == scope.playlistID })
        XCTAssertEqual(view.table.numberOfRows, view.rows.count)
        XCTAssertTrue(view.cell(forRowWith: scope.groupID) === groupCell, "the folder row is not rebuilt")
        XCTAssertEqual(groupCell.state?.row.kind, .group(isExpanded: false))
        XCTAssertTrue(view.cell(forRowWith: PlaylistLibrary.allPlaylistID) === allCell)
        XCTAssertEqual(allCell.displayUpdateCount, allRedraws, "rows that did not change are not redrawn")

        view.activate(row: groupRow)
        XCTAssertTrue(view.rows.contains { $0.id == scope.playlistID })
        XCTAssertEqual(view.table.numberOfRows, view.rows.count)
    }

    func testChangesFromElsewhereArriveOnTheNextTurnWithoutRebuildingRows() throws {
        let scope = try LibraryScope()
        let view = scope.view
        let cell = try XCTUnwrap(view.cell(forRowWith: scope.playlistID))
        let structure = view.structureUpdateCount
        let name = "Renamed \(UUID().uuidString)"

        scope.vm.renamePlaylist(id: scope.playlistID, name: name)
        scope.vm.selectedPlaylistID = PlaylistLibrary.allPlaylistID
        let updated = expectation(description: "the sidebar caught up")
        DispatchQueue.main.async { updated.fulfill() }
        wait(for: [updated], timeout: 1)

        XCTAssertEqual(cell.displayedName, name)
        XCTAssertEqual(view.structureUpdateCount, structure, "a rename only redraws its cell")
        XCTAssertEqual(view.rows.first { $0.isSelected }?.id, PlaylistLibrary.allPlaylistID)
    }

    func testNewPlaylistStartsRenamingAndCommitsOrCancels() throws {
        let scope = try LibraryScope()
        let view = scope.view

        view.createPlaylistInline(inGroup: scope.groupID)
        let newID = try XCTUnwrap(view.editingID)
        defer { scope.vm.deletePlaylist(id: newID) }
        XCTAssertEqual(scope.vm.selectedPlaylistID, newID)
        XCTAssertEqual(scope.vm.groupContaining(playlistID: newID), scope.groupID)
        let cell = try XCTUnwrap(view.cell(forRowWith: newID))
        XCTAssertTrue(cell.isShowingRenameField)
        XCTAssertEqual(cell.editedName, "New Playlist")

        let name = "Sidebar \(UUID().uuidString)"
        view.commitEdit("  \(name) ")
        XCTAssertNil(view.editingID)
        XCTAssertFalse(cell.isShowingRenameField)
        XCTAssertEqual(scope.vm.library.playlists[newID]?.name, name)

        view.beginEditing(row: try XCTUnwrap(view.rows.firstIndex { $0.id == newID }))
        XCTAssertEqual(view.editingID, newID)
        view.endEditing()
        XCTAssertEqual(scope.vm.library.playlists[newID]?.name, name, "cancel keeps the old name")

        let taken = try XCTUnwrap(scope.vm.library.playlists[scope.playlistID]?.name)
        view.beginEditing(row: try XCTUnwrap(view.rows.firstIndex { $0.id == newID }))
        view.commitEdit(taken)
        XCTAssertEqual(scope.vm.library.playlists[newID]?.name, name, "a duplicate name is refused")
    }

    func testDroppedEntriesAreCopiedAfterTheDragFinishes() throws {
        let scope = try LibraryScope()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-\(UUID().uuidString).mp4")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        scope.vm.addDroppedURLs([file], to: scope.playlistID)
        let added = expectation(for: NSPredicate { _, _ in
            MainActor.assumeIsolated { scope.vm.library.playlists[scope.playlistID]?.items.count == 1 }
        }, evaluatedWith: nil)
        wait(for: [added], timeout: 5)
        let itemIDs = try XCTUnwrap(scope.vm.library.playlists[scope.playlistID]?.items.map(\.id))
        let targetID = try XCTUnwrap(scope.vm.createPlaylist(name: "Sidebar \(UUID().uuidString)"))
        defer { scope.vm.deletePlaylist(id: targetID) }
        scope.view.reconcile()
        let target = try XCTUnwrap(scope.view.rows.first { $0.id == targetID })

        XCTAssertTrue(scope.view.perform(
            .copyItems(itemIDs: itemIDs, sourcePlaylistID: scope.playlistID), on: target, pasteboard: .general
        ))
        XCTAssertEqual(scope.vm.library.playlists[targetID]?.items.count, 0, "nothing is copied inside the drop")
        let copied = expectation(description: "the copy ran on the next turn")
        DispatchQueue.main.async { copied.fulfill() }
        wait(for: [copied], timeout: 1)
        XCTAssertEqual(scope.vm.library.playlists[targetID]?.items.count, 1)
    }

    func testContextMenus() throws {
        let scope = try LibraryScope()
        let view = scope.view
        func titles(_ id: UUID) throws -> [String] {
            view.contextMenuItems(for: try XCTUnwrap(view.rows.first { $0.id == id })).map(\.title)
        }
        XCTAssertEqual(try titles(scope.groupID), ["Add Playlist", "Rename", "", "Delete"])
        XCTAssertEqual(try titles(scope.playlistID), ["Rename", "Export M3U…", "", "Delete"])
        XCTAssertEqual(try titles(PlaylistLibrary.allPlaylistID), ["Export M3U…"])
        XCTAssertEqual(try titles(PlaylistSearchViewModel.sidebarID), ["New Playlist", "New Group", "", "Import M3U…"])
        XCTAssertEqual(try titles(PlaylistLibrary.historyGroupID), [])
    }

    func testMovingAPlaylistOutOfItsFolderByDropping() throws {
        let scope = try LibraryScope()
        let view = scope.view
        let target = try XCTUnwrap(view.rows.first { $0.id == scope.groupID })
        XCTAssertTrue(view.perform(.moveSidebarItem(scope.playlistID), on: target, pasteboard: .general))
        XCTAssertEqual(scope.vm.groupContaining(playlistID: scope.playlistID), scope.groupID)

        let topID = try XCTUnwrap(scope.vm.createPlaylist(name: "Sidebar \(UUID().uuidString)"))
        defer { scope.vm.deletePlaylist(id: topID) }
        view.reconcile()
        let topTarget = try XCTUnwrap(view.rows.first { $0.id == topID })
        XCTAssertTrue(view.perform(.moveSidebarItem(scope.playlistID), on: topTarget, pasteboard: .general))
        XCTAssertNil(scope.vm.groupContaining(playlistID: scope.playlistID))
        let order = scope.vm.library.sidebarItems.map(\.id)
        XCTAssertEqual(order.firstIndex(of: scope.playlistID).map { $0 + 1 }, order.firstIndex(of: topID),
                       "dropped right before the target")
        XCTAssertTrue(view.rows.contains { $0.id == scope.playlistID && $0.groupID == nil })
        XCTAssertEqual(view.table.numberOfRows, view.rows.count)
    }

    func testEndingADragClearsTheHighlightWithoutCallingAMissingSuperMethod() {
        // NSTableView has no draggingEnded(_:); calling super for it aborted the app at drag end.
        let table = PlaylistSidebarTableView()
        var cleared = 0
        table.onDragExit = { cleared += 1 }
        table.draggingEnded(StubDraggingInfo())
        table.draggingExited(StubDraggingInfo())
        XCTAssertEqual(cleared, 2)
    }

    // MARK: Helpers

    /// A folder with one playlist in the shared library, removed again when the test ends.
    @MainActor private final class LibraryScope {
        let vm = PlaylistViewModel.shared
        let groupID: UUID
        let playlistID: UUID
        let view: PlaylistSidebarView
        private let previousSelection: UUID?

        init() throws {
            previousSelection = vm.selectedPlaylistID
            groupID = try XCTUnwrap(vm.createGroup(name: "Sidebar \(UUID().uuidString)"))
            playlistID = try XCTUnwrap(vm.createPlaylist(name: "Sidebar \(UUID().uuidString)", inGroup: groupID))
            view = PlaylistSidebarView(vm: vm)
            view.frame = NSRect(x: 0, y: 0, width: 220, height: 4000)
            view.layoutSubtreeIfNeeded()
        }

        deinit {
            MainActor.assumeIsolated {
                vm.deleteGroup(id: groupID, deletePlaylists: true)
                vm.deletePlaylist(id: playlistID)
                vm.selectedPlaylistID = previousSelection
            }
        }
    }

    /// The least an NSDraggingInfo needs for a drag-end callback.
    private final class StubDraggingInfo: NSObject, NSDraggingInfo {
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingPasteboard: NSPasteboard { NSPasteboard(name: NSPasteboard.Name("sidebar-stub-\(UUID())")) }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 0 }
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 0
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(
            options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
            classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
        func resetSpringLoading() {}
    }

    private struct Fixture {
        var library = PlaylistLibrary()
        let all: Playlist
        let history = Playlist(name: "2026-12-09")
        let open = PlaylistGroup(name: "Open")
        let inOpen = Playlist(name: "In Open")
        let closed = PlaylistGroup(name: "Closed", isExpanded: false)
        let inClosed = Playlist(name: "In Closed")
        let topLevel = Playlist(name: "Top")

        init() {
            all = Playlist(id: PlaylistLibrary.allPlaylistID, name: PlaylistLibrary.allPlaylistName,
                           items: ["a", "b"].map {
                               PlaylistItem(id: UUID(), bookmark: Data(), fileName: $0, fileExtension: "mp4")
                           })
            var open = open
            open.playlistIDs = [inOpen.id]
            var closed = closed
            closed.playlistIDs = [inClosed.id]
            let historyGroup = PlaylistGroup(id: PlaylistLibrary.historyGroupID, name: PlaylistLibrary.historyGroupName,
                                             playlistIDs: [history.id])
            for playlist in [history, inOpen, inClosed, topLevel] { library.playlists[playlist.id] = playlist }
            for group in [historyGroup, open, closed] { library.groups[group.id] = group }
            library.sidebarItems = [.group(historyGroup.id), .group(open.id), .group(closed.id), .playlist(topLevel.id)]
        }
    }
}
