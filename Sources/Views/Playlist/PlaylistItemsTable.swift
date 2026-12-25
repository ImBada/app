import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Playlist Item Drag & Drop

extension UTType {
    static let playlistItems = UTType(
        exportedAs: "com.bada.vjdeck.playlist-items",
        conformingTo: .data
    )
}

struct PlaylistItemDragPayload: Codable {
    let sourcePlaylistID: UUID
    let itemIDs: [UUID]
}

/// Files dropped on a playlist, from Finder or from FastFind's results.
@MainActor
enum PlaylistFileDrop {
    static let searchFilesType = NSPasteboard.PasteboardType(UTType.playlistSearchFiles.identifier)
    static let types: [NSPasteboard.PasteboardType] = [searchFilesType, .fileURL]

    /// FastFind's ordered manifest when present, otherwise the plain file URLs.
    static func urls(on pasteboard: NSPasteboard) -> [URL] {
        for item in pasteboard.pasteboardItems ?? [] {
            if let data = item.data(forType: searchFilesType), let urls = try? PlaylistSearchDrag.decode(data) {
                return urls
            }
        }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return ((urls as? [URL]) ?? []).map(\.standardizedFileURL)
    }

    /// Not for dragged playlist entries: they carry their files for decks and other apps, and
    /// playlists take the entries themselves.
    static func hasFiles(_ pasteboard: NSPasteboard) -> Bool {
        let types = pasteboard.types ?? []
        guard !types.contains(PlaylistItemsTable.Coordinator.itemType) else { return false }
        return types.contains(searchFilesType) || types.contains(.fileURL)
    }

    /// Adds the files once AppKit has finished the drag, so checking and bookmarking
    /// a large drop does not hold the drag itself. Folders are left out when
    /// `skipFolders` is set; a drop with nothing else left reports that in FastFind.
    static func add(_ urls: [URL], to playlistID: UUID, vm: PlaylistViewModel, skipFolders: Bool) {
        DispatchQueue.main.async { [weak vm] in
            guard let vm, vm.canEditPlaylist(playlistID) else { return }
            guard skipFolders else {
                vm.addDroppedURLs(urls, to: playlistID)
                return
            }
            let files = urls.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == false
            }
            guard !files.isEmpty else {
                vm.fastFind.errorMessage = "No available files were found in the drop."
                return
            }
            vm.addDroppedURLs(files, to: playlistID)
        }
    }
}

// MARK: - Native Playlist Table

/// One AppKit table owns selection, reordering, the context menu and the complete drag session.
/// Rows are AppKit cells (`PlaylistItemCell`); they update only after native mouse tracking has ended.
///
/// This value is what the table shows. Its owner keeps one `Coordinator`, gives it a new
/// value whenever something shown changed, and the coordinator updates only what differs.
struct PlaylistItemsTable {
    let playlistID: UUID
    let items: [PlaylistItem]
    @Binding var selection: Set<UUID>
    let canDrag: Bool
    let canReorder: Bool
    var onDragStarted: () -> Void = {}
    var onDragEnded: () -> Void = {}
    let onMove: (IndexSet, Int) -> Void
    let onDoubleClick: (PlaylistItem) -> Void
    var viewport: PlaylistViewportState? = nil
    /// The row model for an index into `items`. A cell redraws only when what it shows changed,
    /// so selection and cursor moves leave row content alone.
    let row: (Int) -> PlaylistItemRow

    /// The scroll view and table the coordinator drives.
    @MainActor
    static func makeScrollView(coordinator: Coordinator) -> NSScrollView {
        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("track"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.backgroundColor = .clear
        table.autoresizingMask = [.width]
        table.rowHeight = 30
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.focusRingType = .none
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClick(_:))
        table.registerForDraggedTypes([Coordinator.itemType])
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        let menu = NSMenu()
        // Items set their own enabled state (Rename is off while that row is being renamed).
        menu.autoenablesItems = false
        menu.delegate = coordinator
        table.menu = menu

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = table
        return scrollView
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        static let itemType = NSPasteboard.PasteboardType(UTType.playlistItems.identifier)
        private static let cellID = NSUserInterfaceItemIdentifier("trackCell")
        private var parent: PlaylistItemsTable
        private var latest: PlaylistItemsTable
        private var isDragging = false
        private var applyingSelection = false
        private weak var table: NSTableView?
        let viewportTracker = PlaylistViewportTracker()

        init(_ parent: PlaylistItemsTable) {
            self.parent = parent
            self.latest = parent
        }

        func update(_ value: PlaylistItemsTable, table: NSTableView) {
            latest = value
            self.table = table
            // In particular, copying from ALL can replace its representative IDs.
            // Never reload the source table while AppKit is tracking that drag.
            guard !isDragging else { return }
            let changedPlaylist = parent.playlistID != value.playlistID
            let changedRows = changedPlaylist || !parent.items.elementsEqual(value.items) { $0.id == $1.id }
            viewportTracker.beginUpdate(table: table, state: value.viewport,
                ids: value.items.map { $0.id.uuidString }, contentsChanged: changedRows)
            defer { viewportTracker.endUpdate() }
            parent = value
            applyingSelection = true
            defer { applyingSelection = false }
            if changedRows || table.numberOfRows != value.items.count {
                replaceRows(in: table)
            } else {
                // Includes rows prepared just outside the visible area, which scroll in without
                // asking for a view again. Unchanged cells skip redrawing.
                table.enumerateAvailableRowViews { rowView, row in
                    guard value.items.indices.contains(row),
                          let cell = rowView.view(atColumn: 0) as? PlaylistItemCell else { return }
                    cell.apply(value.row(row))
                }
            }
            let selectedRows = changedPlaylist && value.viewport == nil ? IndexSet()
                : IndexSet(value.items.indices.filter { value.selection.contains(value.items[$0].id) })
            if table.selectedRowIndexes != selectedRows {
                table.selectRowIndexes(selectedRows, byExtendingSelection: false)
                if !viewportTracker.isRestoring, selectedRows.count == 1, let row = selectedRows.first {
                    table.scrollRowToVisible(row)
                }
            }
            if changedPlaylist, !viewportTracker.isRestoring, selectedRows.isEmpty, !value.items.isEmpty {
                table.scrollRowToVisible(0)
            }
        }

        /// Reloading detaches and rebuilds every cell. Keep the cells in place and give them their new rows.
        private func replaceRows(in table: NSTableView) {
            // An enclosing animation group would animate the table's height
            // over several frames when the new playlist is shorter.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                table.noteNumberOfRowsChanged()
            }
            // Includes rows prepared outside the visible area, which would otherwise
            // scroll into view still showing the previous rows.
            table.enumerateAvailableRowViews { rowView, row in
                guard self.parent.items.indices.contains(row),
                      let cell = rowView.view(atColumn: 0) as? PlaylistItemCell else { return }
                cell.apply(self.parent.row(row))
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.items.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard parent.items.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? PlaylistItemCell
                ?? PlaylistItemCell()
            cell.identifier = Self.cellID
            cell.apply(parent.row(row))
            return cell
        }

        /// The clicked row's menu. NSTableView outlines that row while the menu is open.
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, parent.items.indices.contains(table.clickedRow) else { return }
            parent.row(table.clickedRow).contextMenuItems().forEach(menu.addItem)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingSelection, let table = notification.object as? NSTableView else { return }
            parent.selection = Set(table.selectedRowIndexes.compactMap { row in
                parent.items.indices.contains(row) ? parent.items[row].id : nil
            })
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            tableView.window?.makeFirstResponder(tableView)
            return true
        }

        @objc func doubleClick(_ table: NSTableView) {
            guard parent.items.indices.contains(table.clickedRow) else { return }
            parent.onDoubleClick(parent.items[table.clickedRow])
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard parent.canDrag, parent.items.indices.contains(row) else { return nil }
            let rows = tableView.selectedRowIndexes.contains(row) ? tableView.selectedRowIndexes : IndexSet(integer: row)
            let ids = rows.compactMap { parent.items.indices.contains($0) ? parent.items[$0].id : nil }
            let payload = PlaylistItemDragPayload(sourcePlaylistID: parent.playlistID, itemIDs: ids)
            guard let data = try? JSONEncoder().encode(payload) else { return nil }
            let writer = NSPasteboardItem()
            writer.setData(data, forType: Self.itemType)
            // What decks and other apps take: the file, as Finder drags it, or a web video's link, as a
            // browser does. The video's file is in the cache, under another name, or gone from it.
            let item = parent.items[row]
            if let link = item.webSourceURL {
                writer.setString(link.absoluteString, forType: .URL)
            } else if let file = Self.fileURL(of: item) {
                writer.setString(file.absoluteString, forType: .fileURL)
            }
            return writer
        }

        /// Where the entry's file is now. Resolving a bookmark is slow for a drag of many rows, so the
        /// location found earlier is used while a file is still there. A drag, which may only reorder,
        /// never mounts a volume.
        private static func fileURL(of item: PlaylistItem) -> URL? {
            guard !item.isMissing else { return nil }
            if let path = PlaylistItemLocationCache.shared.path(for: item), FileManager.default.fileExists(atPath: path) {
                return URL(fileURLWithPath: path)
            }
            guard let url = item.resolveURL(options: [.withoutUI, .withoutMounting]) else { return nil }
            // As a load does, so the row's deck number and ALL know the moved file.
            PlaylistItemLocationCache.shared.update(url, for: item)
            return url
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
            beginDrag()
        }

        func beginDrag() {
            isDragging = true
            parent.onDragStarted()
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            finishDrag(in: tableView)
        }

        func finishDrag(in tableView: NSTableView) {
            // The callback itself is still inside AppKit's tracking loop.
            RunLoop.main.perform(inModes: [.default]) { [weak self, weak tableView] in
                MainActor.assumeIsolated {
                    guard let self, let tableView else { return }
                    self.isDragging = false
                    self.latest.onDragEnded()
                    self.update(self.latest, table: tableView)
                }
            }
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard parent.canReorder,
                  let source = info.draggingSource as? NSTableView, source === tableView else { return [] }
            tableView.setDropRow(insertionIndex(for: row), dropOperation: .above)
            return .move
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard parent.canReorder,
                  let source = info.draggingSource as? NSTableView, source === tableView,
                  let data = info.draggingPasteboard.data(forType: Self.itemType),
                  let payload = try? JSONDecoder().decode(PlaylistItemDragPayload.self, from: data) else { return false }
            return reorder(payload, to: row)
        }

        func reorder(_ payload: PlaylistItemDragPayload, to row: Int) -> Bool {
            guard parent.canReorder, payload.sourcePlaylistID == parent.playlistID else { return false }
            let ids = Set(payload.itemIDs)
            let indices = IndexSet(parent.items.indices.filter { ids.contains(parent.items[$0].id) })
            guard !indices.isEmpty else { return false }
            parent.onMove(indices, insertionIndex(for: row))
            return true
        }

        private func insertionIndex(for row: Int) -> Int {
            row < 0 ? parent.items.count : min(row, parent.items.count)
        }
    }
}
