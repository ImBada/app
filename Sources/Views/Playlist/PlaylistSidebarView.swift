import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Hosts the AppKit sidebar in the SwiftUI playlist window. The sidebar subscribes to
/// the view model itself, so SwiftUI updates pass nothing through here.
struct PlaylistSidebar: NSViewRepresentable {
    let vm: PlaylistViewModel

    func makeNSView(context: Context) -> PlaylistSidebarView { PlaylistSidebarView(vm: vm) }
    func updateNSView(_ view: PlaylistSidebarView, context: Context) {}
}

/// Ends highlighting when a drag leaves the sidebar, which the data source is not told.
final class PlaylistSidebarTableView: NSTableView {
    var onDragExit: () -> Void = {}

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        onDragExit()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        super.draggingEnded(sender)
        onDragExit()
    }
}

/// The playlist sidebar: header buttons and a table of ALL, FastFind, folders and playlists.
///
/// How AppKit views follow a view model: subscribe to the `@Published` values the view
/// shows and to `libraryDidChange`, never to `objectWillChange`. Changes are coalesced
/// into one `reconcile()` on the next main-queue turn, which reads the current values,
/// inserts and removes only the rows that changed, and redraws only the cells whose
/// content changed. The view's own actions call `reconcile()` right away.
final class PlaylistSidebarView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    static let sidebarItemType = NSPasteboard.PasteboardType("com.bada.vjdeck.sidebar-item")
    private static let itemsType = NSPasteboard.PasteboardType(UTType.playlistItems.identifier)
    private static let searchFilesType = NSPasteboard.PasteboardType(UTType.playlistSearchFiles.identifier)
    private static let cellID = NSUserInterfaceItemIdentifier("PlaylistSidebarCell")

    private enum EditType { case playlist, group }

    let vm: PlaylistViewModel
    let table = PlaylistSidebarTableView()
    private(set) var rows: [PlaylistSidebarRow] = []
    /// How many times the table inserted or removed rows; tests check that unchanged structure is skipped.
    private(set) var structureUpdateCount = 0
    private(set) var editingID: UUID?
    private var editingType: EditType?
    private var editingInitialName = ""
    private var dropTarget: (id: UUID, highlight: PlaylistSidebarDropHighlight)?
    private var dragContentCache: (sequence: Int, content: PlaylistSidebarDrop.Content?)?
    private weak var deleteGroupAlert: NSAlert?
    private var needsReconcile = false
    private var subscriptions: Set<AnyCancellable> = []
    private let scrollView = NSScrollView()
    private var headerButtons: [NSButton] = []

    init(vm: PlaylistViewModel) {
        self.vm = vm
        super.init(frame: NSRect(x: 0, y: 0, width: 180, height: 400))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(red: 0.07, green: 0.07, blue: 0.09, alpha: 1).cgColor
        buildLayout()
        // The first rows go in before the table can ask for them; later changes are inserted.
        rows = makeRows()
        configureTable()
        subscribe()
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Layout

    private func buildLayout() {
        let header = NSStackView()
        header.orientation = .horizontal
        header.spacing = 4
        header.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        header.addArrangedSubview(spacer)
        for (symbol, action) in [
            ("square.and.arrow.down", #selector(importPlaylist)),
            ("folder.badge.plus", #selector(addGroup)),
            ("plus", #selector(addPlaylist)),
        ] {
            let button = NSButton()
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
            button.contentTintColor = .white.withAlphaComponent(0.4)
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.target = self
            button.action = action
            button.widthAnchor.constraint(equalToConstant: 18).isActive = true
            button.heightAnchor.constraint(equalToConstant: 18).isActive = true
            header.addArrangedSubview(button)
            headerButtons.append(button)
        }

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.2).cgColor

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        scrollView.documentView = table

        for view in [header, divider, scrollView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: header.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    private func configureTable() {
        let column = NSTableColumn(identifier: .init("sidebar"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.focusRingType = .none
        table.rowSizeStyle = .custom
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.draggingDestinationFeedbackStyle = .none
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(click)
        table.doubleAction = #selector(doubleClick)
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.registerForDraggedTypes([Self.sidebarItemType, Self.itemsType, Self.searchFilesType, .fileURL])
        table.onDragExit = { [weak self] in self?.setDropTarget(nil) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        table.menu = menu
    }

    // MARK: View model

    private func subscribe() {
        let refresh: (Any) -> Void = { [weak self] _ in self?.setNeedsReconcile() }
        vm.libraryDidChange.sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$selectedPlaylistID.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$allPlaylist.map(\.items.count).removeDuplicates().dropFirst()
            .sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$isLibraryReadOnly.removeDuplicates().dropFirst().sink { [weak self] isReadOnly in
            guard let self else { return }
            if isReadOnly {
                self.endEditing()
                self.closeDeleteGroupAlert()
            }
            self.setNeedsReconcile()
        }.store(in: &subscriptions)
    }

    /// `@Published` sends before the value is stored, so the update reads it on the next turn.
    private func setNeedsReconcile() {
        guard !needsReconcile else { return }
        needsReconcile = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconcile else { return }
            self.reconcile()
        }
    }

    /// Brings the rows up to date: inserts and removes only rows that came or went, then
    /// redraws the visible cells whose content changed.
    func reconcile() {
        needsReconcile = false
        let newRows = makeRows()
        headerButtons.forEach { $0.isEnabled = !vm.isLibraryReadOnly }
        let newIDs = newRows.map(\.id)
        if let editingID, !newIDs.contains(editingID) { endEditing() }
        if let dropTarget, !newIDs.contains(dropTarget.id) { self.dropTarget = nil }

        let oldIDs = rows.map(\.id)
        rows = newRows
        if oldIDs != newIDs {
            structureUpdateCount += 1
            let difference = newIDs.difference(from: oldIDs)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.beginUpdates()
                // Removals come from the last row up, then insertions from the first down.
                for change in difference {
                    switch change {
                    case .remove(let offset, _, _):
                        table.removeRows(at: IndexSet(integer: offset), withAnimation: [])
                    case .insert(let offset, _, _):
                        table.insertRows(at: IndexSet(integer: offset), withAnimation: [])
                    }
                }
                table.endUpdates()
            }
        }
        refreshVisibleCells()
    }

    private func makeRows() -> [PlaylistSidebarRow] {
        PlaylistSidebarRows.make(
            library: vm.library,
            allPlaylist: vm.allPlaylist,
            selectedID: vm.selectedPlaylistID,
            isReadOnly: vm.isLibraryReadOnly
        )
    }

    private func refreshVisibleCells() {
        table.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? PlaylistSidebarCell else { return }
            apply(to: cell, row: row)
        }
    }

    private func apply(to cell: PlaylistSidebarCell, row: Int) {
        guard rows.indices.contains(row) else { return }
        let value = rows[row]
        let highlight = dropTarget?.id == value.id ? dropTarget?.highlight ?? .none : .none
        cell.apply(
            PlaylistSidebarCellState(row: value, isEditing: editingID == value.id, dropHighlight: highlight),
            editName: editingInitialName
        )
    }

    func cell(forRowWith id: UUID) -> PlaylistSidebarCell? {
        guard let row = rows.firstIndex(where: { $0.id == id }) else { return nil }
        return table.view(atColumn: 0, row: row, makeIfNecessary: false) as? PlaylistSidebarCell
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        rows.indices.contains(row) && rows[row].isGroup
            ? PlaylistSidebarCell.folderRowHeight : PlaylistSidebarCell.rowHeight
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? PlaylistSidebarCell
            ?? makeCell()
        apply(to: cell, row: row)
        return cell
    }

    private func makeCell() -> PlaylistSidebarCell {
        let cell = PlaylistSidebarCell()
        cell.identifier = Self.cellID
        cell.onAddPlaylist = { [weak self] groupID in self?.createPlaylistInline(inGroup: groupID) }
        cell.onCommitEdit = { [weak self] name in self?.commitEdit(name) }
        cell.onCancelEdit = { [weak self] in self?.endEditing() }
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    @objc private func click(_ sender: Any?) {
        // The second click of a double click is the double action's.
        if let event = NSApp.currentEvent, event.type == .leftMouseUp || event.type == .leftMouseDown,
           event.clickCount > 1 { return }
        activate(row: table.clickedRow)
    }

    @objc private func doubleClick(_ sender: Any?) {
        beginEditing(row: table.clickedRow)
    }

    /// A single click: select the playlist or FastFind, or open or close the folder.
    func activate(row: Int) {
        guard rows.indices.contains(row) else { return }
        let value = rows[row]
        if value.isGroup {
            vm.toggleGroupExpanded(id: value.id)
        } else {
            vm.selectedPlaylistID = value.id
        }
        reconcile()
    }

    /// A double click on a playlist or folder that can be renamed.
    func beginEditing(row: Int) {
        guard rows.indices.contains(row), rows[row].canEdit else { return }
        let value = rows[row]
        if value.isGroup {
            beginEditing(id: value.id, name: value.name, type: .group)
        } else if value.isPlaylist {
            beginEditing(id: value.id, name: value.name, type: .playlist)
        }
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = table.clickedRow
        guard rows.indices.contains(row) else { return }
        contextMenuItems(for: rows[row]).forEach(menu.addItem)
    }

    func contextMenuItems(for row: PlaylistSidebarRow) -> [NSMenuItem] {
        let id = row.id
        switch row.kind {
        case .fastFind:
            return []
        case .group:
            guard row.canEdit else { return [] }
            return [
                PlaylistMenuItem("Add Playlist") { [weak self] in self?.createPlaylistInline(inGroup: id) },
                PlaylistMenuItem("Rename") { [weak self] in
                    self?.beginEditing(id: id, name: row.name, type: .group)
                },
                .separator(),
                PlaylistMenuItem("Delete") { [weak self] in self?.confirmDeleteGroup(id) },
            ]
        case .playlist:
            var items: [NSMenuItem] = []
            if row.canEdit {
                items.append(PlaylistMenuItem("Rename") { [weak self] in
                    self?.beginEditing(id: id, name: row.name, type: .playlist)
                })
            }
            items.append(PlaylistMenuItem("Export M3U…") { [weak self] in self?.vm.exportPlaylist(id: id) })
            if row.canDelete {
                items.append(.separator())
                items.append(PlaylistMenuItem("Delete") { [weak self] in self?.vm.deletePlaylist(id: id) })
            }
            return items
        }
    }

    private func confirmDeleteGroup(_ id: UUID) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Delete Group"
        alert.informativeText = "Delete the playlists inside, or keep them?"
        alert.addButton(withTitle: "Delete group only")
        alert.addButton(withTitle: "Delete group and playlists").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        deleteGroupAlert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn: self?.vm.deleteGroup(id: id, deletePlaylists: false)
            case .alertSecondButtonReturn: self?.vm.deleteGroup(id: id, deletePlaylists: true)
            default: break
            }
        }
    }

    private func closeDeleteGroupAlert() {
        guard let alert = deleteGroupAlert else { return }
        window?.endSheet(alert.window, returnCode: .cancel)
    }

    // MARK: Header buttons

    @objc private func importPlaylist() { vm.importPlaylist() }
    @objc private func addGroup() { createGroupInline() }
    @objc private func addPlaylist() { createPlaylistInline(inGroup: nil) }

    // MARK: Inline creation and renaming

    func createPlaylistInline(inGroup groupID: UUID?) {
        commitPendingEdit()
        var name = "New Playlist"
        var number = 2
        while vm.isPlaylistNameTaken(name, inGroup: groupID) {
            name = "New Playlist \(number)"
            number += 1
        }
        let createdID = groupID.map { vm.createPlaylist(name: name, inGroup: $0) } ?? vm.createPlaylist(name: name)
        guard let createdID else { return }
        beginEditing(id: createdID, name: name, type: .playlist)
    }

    func createGroupInline() {
        commitPendingEdit()
        var name = "New Group"
        var number = 2
        while vm.isGroupNameTaken(name) {
            name = "New Group \(number)"
            number += 1
        }
        guard let createdID = vm.createGroup(name: name) else { return }
        beginEditing(id: createdID, name: name, type: .group)
    }

    private func beginEditing(id: UUID, name: String, type: EditType) {
        if editingID != id { commitPendingEdit() }
        editingID = id
        editingType = type
        editingInitialName = name
        if type == .playlist { vm.selectedPlaylistID = id }
        reconcile()
        if let row = rows.firstIndex(where: { $0.id == id }) { table.scrollRowToVisible(row) }
    }

    /// Commits the rename in progress, if any, with what the field holds now.
    private func commitPendingEdit() {
        guard let editingID else { return }
        commitEdit(cell(forRowWith: editingID)?.editedName ?? editingInitialName)
    }

    /// Renames the playlist or folder being edited, then ends editing.
    func commitEdit(_ text: String) {
        guard let id = editingID, let type = editingType else { return }
        endEditing()
        let name = text.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        switch type {
        case .playlist:
            if vm.isPlaylistNameTaken(name, inGroup: vm.groupContaining(playlistID: id), excluding: id) {
                showDuplicateNameAlert()
            } else {
                vm.renamePlaylist(id: id, name: name)
            }
        case .group:
            if vm.isGroupNameTaken(name, excluding: id) {
                showDuplicateNameAlert()
            } else {
                vm.renameGroup(id: id, name: name)
            }
        }
        reconcile()
    }

    /// Ends editing without renaming.
    func endEditing() {
        guard editingID != nil else { return }
        editingID = nil
        editingType = nil
        editingInitialName = ""
        refreshVisibleCells()
    }

    private func showDuplicateNameAlert() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Duplicate Name"
        alert.informativeText = "An item with this name already exists."
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    // MARK: Drag and drop

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard rows.indices.contains(row), rows[row].canEdit, rows[row].kind != .fastFind else { return nil }
        let item = NSPasteboardItem()
        item.setString(rows[row].id.uuidString, forType: Self.sidebarItemType)
        return item
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                   proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard case let (target, drop)? = proposedDrop(for: info) else {
            setDropTarget(nil)
            return []
        }
        tableView.setDropRow(target, dropOperation: .on)
        let value = rows[target]
        switch drop {
        case .moveSidebarItem:
            setDropTarget((value.id, value.isGroup ? .folder : .insertLine))
            return .move
        case .copyItems, .addFiles:
            setDropTarget((value.id, .playlist))
            return .copy
        }
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                   row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        defer { setDropTarget(nil) }
        guard case let (target, drop)? = proposedDrop(for: info) else { return false }
        return perform(drop, on: rows[target], pasteboard: info.draggingPasteboard)
    }

    /// The row under the pointer and what dropping there would do. The row is taken from
    /// the pointer, not from NSTableView's proposal, which can point between rows.
    private func proposedDrop(for info: NSDraggingInfo) -> (Int, PlaylistSidebarDrop)? {
        let row = table.row(at: table.convert(info.draggingLocation, from: nil))
        guard rows.indices.contains(row), let content = dragContent(info) else { return nil }
        guard let drop = PlaylistSidebarDrop.validate(
            content, on: rows[row], library: vm.library, isReadOnly: vm.isLibraryReadOnly
        ) else { return nil }
        return (row, drop)
    }

    /// Reads the pasteboard once per drag, not on every pointer move.
    private func dragContent(_ info: NSDraggingInfo) -> PlaylistSidebarDrop.Content? {
        if let cache = dragContentCache, cache.sequence == info.draggingSequenceNumber { return cache.content }
        let content = Self.content(of: info.draggingPasteboard)
        dragContentCache = (info.draggingSequenceNumber, content)
        return content
    }

    static func content(of pasteboard: NSPasteboard) -> PlaylistSidebarDrop.Content? {
        let types = pasteboard.types ?? []
        if types.contains(sidebarItemType) {
            return pasteboard.string(forType: sidebarItemType).flatMap(UUID.init(uuidString:)).map { .sidebarItem($0) }
        }
        if types.contains(itemsType) {
            guard let data = pasteboard.data(forType: itemsType),
                  let payload = try? JSONDecoder().decode(PlaylistItemDragPayload.self, from: data) else { return nil }
            return .playlistItems(payload)
        }
        if types.contains(searchFilesType) || types.contains(.fileURL) { return .files }
        return nil
    }

    @discardableResult
    func perform(_ drop: PlaylistSidebarDrop, on target: PlaylistSidebarRow, pasteboard: NSPasteboard) -> Bool {
        switch drop {
        case .copyItems(let itemIDs, let sourcePlaylistID):
            // Like file imports below, the copy waits until AppKit has finished the drag.
            let playlistID = target.id
            DispatchQueue.main.async { [weak self] in
                guard let vm = self?.vm, vm.canEditPlaylist(playlistID) else { return }
                vm.copyItems(ids: itemIDs, from: sourcePlaylistID, to: playlistID)
            }
            return true
        case .addFiles:
            let urls = Self.fileURLs(on: pasteboard)
            guard !urls.isEmpty else { return false }
            // Checking and bookmarking the files waits until AppKit has finished the drag,
            // so a large drop does not hold the drag itself.
            let playlistID = target.id
            DispatchQueue.main.async { [weak self] in
                guard let vm = self?.vm, vm.canEditPlaylist(playlistID) else { return }
                let files = urls.filter {
                    (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == false
                }
                guard !files.isEmpty else {
                    vm.fastFind.errorMessage = "No available files were found in the drop."
                    return
                }
                vm.addDroppedURLs(files, to: playlistID)
            }
            return true
        case .moveSidebarItem(let sourceID):
            let sourceIsGroup = vm.library.group(for: sourceID) != nil
            if target.isGroup && !sourceIsGroup {
                vm.dropPlaylistIntoGroup(playlistID: sourceID, groupID: target.id)
            } else if let groupID = target.groupID, !sourceIsGroup {
                vm.movePlaylistInGroup(playlistID: sourceID, groupID: groupID, beforeID: target.id)
            } else {
                vm.reorderSidebarItem(sourceID: sourceID, beforeID: target.id)
            }
            reconcile()
            return true
        }
    }

    /// FastFind's ordered manifest when present, otherwise the plain file URLs.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        for item in pasteboard.pasteboardItems ?? [] {
            if let data = item.data(forType: searchFilesType), let urls = try? PlaylistSearchDrag.decode(data) {
                return urls
            }
        }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (urls as? [URL]) ?? []
    }

    private func setDropTarget(_ target: (id: UUID, highlight: PlaylistSidebarDropHighlight)?) {
        if dropTarget?.id == target?.id && dropTarget?.highlight == target?.highlight { return }
        dropTarget = target
        refreshVisibleCells()
    }
}
