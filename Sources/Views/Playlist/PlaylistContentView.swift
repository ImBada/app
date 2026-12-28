import AppKit
import Combine
import SwiftUI

enum PlaylistWindowLayout {
    static let windowTitle = "Playlist"
    /// The window's name, after the title-bar traffic lights. A little wider than its text measures.
    static let nameX = WindowChrome.trafficLightInset
    @MainActor static let nameWidth = ceil(WindowChrome.nameLabel(windowTitle).intrinsicContentSize.width) + 2
    /// Toolbars that start at the window's left edge (sidebar hidden) begin after the name.
    @MainActor static let toolbarInset = nameX + nameWidth + 6
    static let usualSidebarWidth: CGFloat = 180
    /// The narrowest one has only the last of its header's buttons beside the name.
    @MainActor static let minSidebarWidth = sidebarWidth(forButtons: 1)
    static let sidebarHeaderTrailing: CGFloat = 8
    /// How wide the sidebar must be for this many of its header's buttons to clear the name.
    @MainActor static func sidebarWidth(forButtons count: Int) -> CGFloat {
        nameX + nameWidth + 4 + CGFloat(count) * toolbarButtonSize.width + sidebarHeaderTrailing
    }
    /// The top bars of the sidebar and the pane beside it, down to their dividers: one height,
    /// so the dividers line up. Toolbar buttons sit in their middle.
    static let toolbarHeight = WindowChrome.headerHeight
    /// The window's toolbar buttons: smaller than the deck's, close to the icons they replaced.
    static let toolbarButtonSize = NSSize(width: 22, height: WindowChrome.headerControlHeight)
    static let toolbarButtonInset = (toolbarHeight - toolbarButtonSize.height) / 2
    /// How far the toolbar title rises from the buttons' middle: its box makes room for
    /// descenders, so centered it puts the capitals below the sidebar toggle's icon.
    static let toolbarTitleRaise: CGFloat = 1
}

/// Takes file drops anywhere over the playlist's entries.
final class PlaylistItemsDropView: NSView {
    var canAccept: (NSPasteboard) -> Bool = { _ in false }
    var onDrop: (NSPasteboard) -> Bool = { _ in false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes(PlaylistFileDrop.types)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        canAccept(sender.draggingPasteboard) ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        canAccept(sender.draggingPasteboard) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDrop(sender.draggingPasteboard)
    }
}

/// The pane beside the sidebar: toolbar, filter field, the selected playlist's entries
/// and the bottom bar. It follows the view model the way `PlaylistSidebarView` does:
/// `@Published` values and `libraryDidChange`, coalesced into one `reconcile()` on the
/// next main-queue turn, while its own actions reconcile right away.
final class PlaylistContentView: NSView {
    static let toolbarHeight = PlaylistWindowLayout.toolbarHeight
    static let bottomBarHeight: CGFloat = 42

    let vm: PlaylistViewModel
    let searchBar = PlaylistSearchBar()
    let itemsCoordinator: PlaylistItemsTable.Coordinator
    let itemsScrollView: NSScrollView
    var itemsTable: NSTableView { itemsScrollView.documentView as! NSTableView }

    /// The entry being renamed, and the playlist it is in.
    private(set) var editingItemID: UUID?
    private var editingItemPlaylistID: UUID?
    private(set) var itemEditName = ""

    let sidebarButton = ToolbarControlButton(symbol: "sidebar.left", pointSize: 12, weight: .medium,
                                             size: PlaylistWindowLayout.toolbarButtonSize)
    private let titleLabel = WindowChrome.shownNameLabel()
    private let readOnlyButton = NSButton()
    /// The first, under the toolbar, only keeps its place: the window draws the header's hairline.
    private let dividers = [PlaylistDivider.headerPlaceholder(), PlaylistDivider(), PlaylistDivider()]
    private let listArea = PlaylistItemsDropView()
    let noResultsLabel = NSTextField(labelWithString: "No results")
    private let emptyView = NSView()
    private let emptyIcon = NSImageView()
    let emptyLabel = NSTextField(labelWithString: "")
    /// + and −, drawn like the sidebar header's +.
    let addButton = ToolbarControlButton(symbol: "plus", pointSize: 10, weight: .medium,
                                         size: PlaylistWindowLayout.toolbarButtonSize)
    let removeButton = ToolbarControlButton(symbol: "minus", pointSize: 10, weight: .medium,
                                            size: PlaylistWindowLayout.toolbarButtonSize)
    private let prevButton: MappableControlButton
    private let nextButton: MappableControlButton
    let deckLoadButtons: [MappableControlButton]
    let linkButton: InputMappingButton

    private var subscriptions: Set<AnyCancellable> = []
    /// Looks for the entries' files while the window is open.
    private var fileSubscription: AnyCancellable?
    private var needsReconcile = false
    /// How many times the pane caught up with the view model; tests check what is skipped.
    private(set) var reconcileCount = 0
    /// The playlist and entry IDs the table showed last.
    private var shownPlaylistID: UUID?
    private var shownItemIDs: [UUID] = []
    private var isShowingItems = false
    private var isSidebarVisible = true

    init(vm: PlaylistViewModel) {
        self.vm = vm
        let coordinator = PlaylistItemsTable.Coordinator(PlaylistItemsTable(
            playlistID: UUID(), items: [], selection: .constant([]), canDrag: false, canReorder: false,
            onMove: { _, _ in }, onDoubleClick: { _ in }, row: { _ in fatalError("no rows") }
        ))
        itemsCoordinator = coordinator
        itemsScrollView = PlaylistItemsTable.makeScrollView(coordinator: coordinator)
        let midi = vm.midiViewModel
        linkButton = InputMappingButton(midi: midi, pointSize: 12, weight: .medium,
                                        size: PlaylistWindowLayout.toolbarButtonSize)
        prevButton = MappableControlButton(action: .playlistPrev, midi: midi) { [weak vm] in vm?.moveCursorPrevious() }
        nextButton = MappableControlButton(action: .playlistNext, midi: midi) { [weak vm] in vm?.moveCursorNext() }
        deckLoadButtons = [
            (MIDIAction.playlistLoadDeck1, 1), (.playlistLoadDeck2, 2),
            (.playlistLoadDeck3, 3), (.playlistLoadDeck4, 4),
        ].map { action, deck in
            MappableControlButton(action: action, midi: midi) { [weak vm] in vm?.loadCurrentItem(toDeck: deck) }
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        buildViews()
        subscribe()
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    // MARK: Views

    private func buildViews() {
        sidebarButton.onPress = { [weak self] in self?.toggleSidebar() }

        let orange = NSColor.systemOrange.withAlphaComponent(0.8)
        readOnlyButton.image = SymbolImageCache.image("exclamationmark.triangle.fill", pointSize: 10, weight: .semibold)
        readOnlyButton.imagePosition = .imageLeading
        readOnlyButton.attributedTitle = NSAttributedString(string: "Read Only", attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: orange,
        ])
        readOnlyButton.contentTintColor = orange
        readOnlyButton.isBordered = false
        readOnlyButton.refusesFirstResponder = true
        readOnlyButton.toolTip = "Show playlist storage status"
        readOnlyButton.target = self
        readOnlyButton.action = #selector(showPersistenceStatus)

        searchBar.onTextChange = { [weak self] text in
            guard let self else { return }
            if self.vm.searchText != text { self.vm.searchText = text }
            self.reconcile()
        }

        listArea.addSubview(itemsScrollView)
        noResultsLabel.font = .systemFont(ofSize: 11)
        noResultsLabel.textColor = .white.withAlphaComponent(0.3)
        noResultsLabel.alignment = .center
        noResultsLabel.isHidden = true
        listArea.addSubview(noResultsLabel)
        listArea.canAccept = { [weak self] pasteboard in
            self?.acceptingDropPlaylistID() != nil && PlaylistFileDrop.hasFiles(pasteboard)
        }
        listArea.onDrop = { [weak self] pasteboard in self?.dropFiles(from: pasteboard) ?? false }

        emptyIcon.image = SymbolImageCache.image("music.note.list", pointSize: 32)
        emptyIcon.contentTintColor = .white.withAlphaComponent(0.2)
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .white.withAlphaComponent(0.3)
        emptyLabel.alignment = .center
        emptyView.addSubview(emptyIcon)
        emptyView.addSubview(emptyLabel)
        emptyView.isHidden = true

        addButton.onPress = { [weak self] in self?.addFiles() }
        removeButton.restingTint = .systemRed.withAlphaComponent(0.8)
        removeButton.onPress = { [weak self] in self?.removeSelectedItems() }
        for (index, button) in deckLoadButtons.enumerated() {
            button.setText("\(index + 1)", font: .monospacedSystemFont(ofSize: 10, weight: .bold))
            button.isHidden = true
        }
        prevButton.setSymbol("chevron.up", pointSize: 10)
        nextButton.setSymbol("chevron.down", pointSize: 10)
        // These buttons fill their frames, border included.
        for button in [prevButton, nextButton] + deckLoadButtons { button.bordersInside = true }
        linkButton.onToggle = { [weak self] in self?.reconcile() }

        let views: [NSView] = [sidebarButton, titleLabel, readOnlyButton, searchBar, listArea, emptyView,
                               addButton, removeButton, prevButton, nextButton] + deckLoadButtons + [linkButton]
        views.forEach(addSubview)
        dividers.forEach(addSubview)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let toolbarHeight = Self.toolbarHeight
        // The sidebar toggle is a toolbar button level with the sidebar header's.
        let buttonY = PlaylistWindowLayout.toolbarButtonInset
        let rowMidY = buttonY + sidebarButton.size.height / 2
        var x = isSidebarVisible ? 8 : PlaylistWindowLayout.toolbarInset
        sidebarButton.frame = NSRect(origin: NSPoint(x: x, y: buttonY), size: sidebarButton.size)
        x += sidebarButton.size.width + 4
        var trailing = width - 10
        if !readOnlyButton.isHidden {
            let size = readOnlyButton.intrinsicContentSize
            place(readOnlyButton, x: trailing - size.width, midY: rowMidY)
            trailing -= size.width + 6
        }
        // Left-aligned in all the room there is: sized to its text, it could cut off the last
        // characters when the window's scale measures the text a little wider.
        place(titleLabel, x: x, midY: rowMidY - PlaylistWindowLayout.toolbarTitleRaise, width: max(0, trailing - x))

        var y = toolbarHeight
        dividers[0].frame = NSRect(x: 0, y: y, width: width, height: 1)
        y += 1
        searchBar.frame = NSRect(x: 0, y: y, width: width, height: PlaylistSearchBar.height)
        y += PlaylistSearchBar.height
        dividers[1].frame = NSRect(x: 0, y: y, width: width, height: 1)
        y += 1

        let bottomY = bounds.height - Self.bottomBarHeight
        dividers[2].frame = NSRect(x: 0, y: bottomY - 1, width: width, height: 1)
        let listFrame = NSRect(x: 0, y: y, width: width, height: max(0, bottomY - 1 - y))
        listArea.frame = listFrame
        emptyView.frame = listFrame
        itemsScrollView.frame = listArea.bounds
        let noResultsHeight = noResultsLabel.intrinsicContentSize.height
        noResultsLabel.frame = NSRect(x: 0, y: ((listFrame.height - noResultsHeight) / 2).rounded(),
                                      width: listFrame.width, height: noResultsHeight)
        layoutEmptyState()
        layoutBottomBar(y: bottomY)
    }

    private func layoutEmptyState() {
        let bounds = emptyView.bounds
        let iconSize = emptyIcon.intrinsicContentSize
        let labelHeight = emptyLabel.intrinsicContentSize.height
        let top = ((bounds.height - iconSize.height - 8 - labelHeight) / 2).rounded()
        // `emptyView` is not flipped: y grows upward.
        emptyLabel.frame = NSRect(x: 0, y: top, width: bounds.width, height: labelHeight)
        emptyIcon.frame = emptyIcon.frame(forAlignmentRect: NSRect(
            x: ((bounds.width - iconSize.width) / 2).rounded(), y: top + labelHeight + 8,
            width: iconSize.width, height: iconSize.height
        ))
    }

    private func layoutBottomBar(y: CGFloat) {
        let midY = y + Self.bottomBarHeight / 2
        // + and − are toolbar buttons, on the same line as the mapping buttons.
        let toolbarSize = PlaylistWindowLayout.toolbarButtonSize
        let toolbarY = (midY - toolbarSize.height / 2).rounded()
        addButton.frame = NSRect(origin: NSPoint(x: 8, y: toolbarY), size: toolbarSize)
        var leadingEnd = addButton.frame.maxX
        if !removeButton.isHidden {
            removeButton.frame = NSRect(origin: NSPoint(x: leadingEnd + ToolbarButtonLook.spacing, y: toolbarY),
                                        size: toolbarSize)
            leadingEnd = removeButton.frame.maxX
        }
        let size = RoundedControlButton.defaultSize
        var rightButtons: [RoundedControlButton] = [prevButton, nextButton]
        rightButtons.append(contentsOf: deckLoadButtons.filter { !$0.isHidden })
        // Right-aligned, but never over + and −: in a narrow window the row runs off the right edge.
        let rowWidth = CGFloat(rightButtons.count) * (size.width + 8) + toolbarSize.width
        var x = max(bounds.width - 10 - rowWidth, leadingEnd + 8)
        for button in rightButtons {
            button.frame = NSRect(x: x, y: (midY - size.height / 2).rounded(), width: size.width, height: size.height)
            x += size.width + 8
        }
        linkButton.frame = NSRect(origin: NSPoint(x: x, y: toolbarY), size: toolbarSize)
    }

    /// Places a view by its alignment rectangle, which for a symbol is the glyph without its margins.
    private func place(_ view: NSView, x: CGFloat, midY: CGFloat, width: CGFloat? = nil) {
        let size = view.intrinsicContentSize
        view.frame = view.frame(forAlignmentRect: NSRect(
            x: x, y: (midY - size.height / 2).rounded(), width: width ?? size.width, height: size.height
        ))
    }

    // MARK: View model

    private func subscribe() {
        let refresh: (Any) -> Void = { [weak self] _ in self?.setNeedsReconcile() }
        // Opening or closing a sidebar folder changes the library but not any entry.
        vm.libraryDidChange.filter { [weak vm] in vm?.isTogglingGroup != true }
            .sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$allPlaylist.sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$selectedPlaylistID.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$selectedItemIDs.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$searchText.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$isSidebarVisible.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$activeDecks.map { Array($0.keys) }.removeDuplicates().dropFirst()
            .sink(receiveValue: refresh).store(in: &subscriptions)
        vm.$deckLoadedURLs.removeDuplicates().dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        vm.fileCheck.$missingIDs.dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        // Files come and go while another app is in front, or with their disk.
        let workspace = NSWorkspace.shared.notificationCenter
        fileSubscription = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.didMountNotification),
                   workspace.publisher(for: NSWorkspace.didUnmountNotification))
            .sink { [weak self] _ in self?.checkFiles() }
        vm.$isLibraryReadOnly.removeDuplicates().dropFirst().sink { [weak self] isReadOnly in
            guard let self else { return }
            if isReadOnly { self.cancelItemRename() }
            self.setNeedsReconcile()
        }.store(in: &subscriptions)
        vm.midiViewModel.$store
            .map { $0.$isMappingMode }
            .switchToLatest()
            .removeDuplicates()
            .dropFirst()
            .sink(receiveValue: refresh)
            .store(in: &subscriptions)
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

    /// Brings everything shown up to date with the view model. The table inserts and redraws
    /// only what changed (see `PlaylistItemsTable.Coordinator.update`).
    func reconcile() {
        needsReconcile = false
        reconcileCount += 1
        let playlistID = vm.selectedPlaylistID
        // A rename in progress is kept when the playlist changes.
        if playlistID != shownPlaylistID { commitItemRename(refresh: false) }

        let sidebarVisible = vm.isSidebarVisible
        let title = vm.selectedPlaylist?.name ?? ""
        let isReadOnly = vm.isLibraryReadOnly
        if sidebarVisible != isSidebarVisible || titleLabel.stringValue != title
            || readOnlyButton.isHidden != !isReadOnly {
            isSidebarVisible = sidebarVisible
            titleLabel.stringValue = title
            readOnlyButton.isHidden = !isReadOnly
            needsLayout = true
        }
        if searchBar.text != vm.searchText { searchBar.text = vm.searchText }

        if vm.isFastFindSelected {
            // FastFind shows its own pane in place of this one.
            hideItems()
        } else if let playlist = vm.selectedPlaylist {
            showItems(of: playlist)
        } else {
            hideItems()
            emptyLabel.stringValue = playlistID == nil ? "Select or create a playlist"
                : vm.isSelectedPlaylistAll ? "No items in playlists" : "Drag files here to add"
            needsLayout = true
        }
        emptyView.isHidden = isShowingItems || vm.isFastFindSelected
        shownPlaylistID = playlistID
        updateBottomBar()
    }

    private func showItems(of playlist: Playlist) {
        let rows = vm.visibleRows
        let ids = rows.ids
        if ids != shownItemIDs {
            shownItemIDs = ids
            let visible = Set(ids)
            if !vm.selectedItemIDs.isSubset(of: visible) { vm.selectedItemIDs.formIntersection(visible) }
            // The row being renamed is gone, and with it its field: end the rename,
            // or the shortcuts it turns off stay off.
            if let editingItemID, !visible.contains(editingItemID) { cancelItemRename(refresh: false) }
            vm.fileCheck.check(rows.items)
        }
        isShowingItems = true
        listArea.isHidden = false
        itemsCoordinator.update(itemsTableContent(for: playlist, rows: rows), table: itemsTable)
        noResultsLabel.isHidden = !(vm.isSearchActive && rows.items.isEmpty)
    }

    /// Looks again for the files of the entries on show; rows that change redraw when it is done.
    private func checkFiles() {
        if isShowingItems { vm.fileCheck.check(vm.visibleRows.items) }
    }

    /// Hides the entries. The table keeps where it was scrolled to for when the playlist comes back.
    private func hideItems() {
        guard isShowingItems || !listArea.isHidden else { return }
        isShowingItems = false
        shownItemIDs = []
        itemsCoordinator.viewportTracker.detach()
        listArea.isHidden = true
    }

    private func itemsTableContent(for playlist: Playlist, rows: PlaylistVisibleRows) -> PlaylistItemsTable {
        let playlistID = playlist.id
        let canEdit = vm.canEditPlaylist(playlistID)
        let canRename = vm.canRenameItems(in: playlistID)
        let deckNumbers = vm.sortedDeckNumbers
        let vm = self.vm
        let renameText = Binding<String>(
            get: { [weak self] in self?.itemEditName ?? "" },
            set: { [weak self] in self?.itemEditName = $0 }
        )
        let editingID = editingItemPlaylistID == playlistID ? editingItemID : nil
        let missingIDs = vm.fileCheck.missingIDs

        return PlaylistItemsTable(
            playlistID: playlistID,
            items: rows.items,
            selection: Binding(get: { vm.selectedItemIDs }, set: { vm.selectedItemIDs = $0 }),
            canDrag: editingItemID == nil,
            canReorder: canEdit && !vm.isSearchActive,
            onMove: { [weak self] source, destination in
                guard vm.selectedPlaylistID == playlistID else { return }
                vm.moveItems(from: source, to: destination)
                vm.selectedItemIDs.removeAll()
                self?.reconcile()
            },
            onDoubleClick: { [weak self] item in
                if canRename { self?.beginItemRename(item, in: playlistID) }
            },
            viewport: vm.session.page(for: playlistID).viewport,
            row: { [weak self] row in
                let item = rows.items[row]
                return PlaylistItemRow(
                    item: item,
                    index: rows.indices[row] + 1,
                    isMissing: item.isMissing || missingIDs.contains(item.id),
                    deckNumbers: deckNumbers,
                    loadedDeckNumbers: Set(deckNumbers.filter { vm.isItemLoaded(item, inDeck: $0) }),
                    canRemove: canEdit,
                    canRename: canRename,
                    isRenaming: editingID == item.id,
                    renameText: renameText,
                    onLoadToDeck: { deckNumber in vm.loadToDeck(item: item, deckNumber: deckNumber) },
                    onRemove: {
                        vm.removeItems(ids: [item.id])
                        vm.selectedItemIDs.remove(item.id)
                        self?.reconcile()
                    },
                    onBeginRename: { self?.beginItemRename(item, in: playlistID) },
                    onCommitRename: { self?.commitItemRename() },
                    onCancelRename: { self?.cancelItemRename() }
                )
            }
        )
    }

    private func updateBottomBar() {
        let canAdd = vm.selectedPlaylistID != nil && !vm.isSelectedPlaylistAll
            && !vm.isSelectedPlaylistHistory && !vm.isLibraryReadOnly
        addButton.isEnabled = canAdd
        let showsRemove = !vm.selectedItemIDs.isEmpty && vm.canEditSelectedPlaylist
        let isMappingMode = vm.midiViewModel.isMappingMode
        if removeButton.isHidden == showsRemove || deckLoadButtons[0].isHidden == isMappingMode {
            removeButton.isHidden = !showsRemove
            deckLoadButtons.forEach { $0.isHidden = !isMappingMode }
            needsLayout = true
        }
    }

    // MARK: Actions

    @objc private func toggleSidebar() {
        vm.isSidebarVisible.toggle()
    }

    @objc private func showPersistenceStatus() {
        vm.presentPersistenceStatus()
    }

    @objc private func addFiles() {
        vm.addFiles()
    }

    @objc func removeSelectedItems() {
        vm.removeItems(ids: vm.selectedItemIDs)
        vm.selectedItemIDs.removeAll()
        reconcile()
    }

    func beginRenamingSelectedItem() {
        guard vm.selectedItemIDs.count == 1,
              let itemID = vm.selectedItemIDs.first,
              let playlist = vm.selectedPlaylist,
              let item = playlist.items.first(where: { $0.id == itemID }) else { return }
        beginItemRename(item, in: playlist.id)
    }

    func beginItemRename(_ item: PlaylistItem, in playlistID: UUID) {
        guard vm.canRenameItems(in: playlistID) else { return }
        if editingItemID != nil { commitItemRename(refresh: false) }
        vm.selectedItemIDs = [item.id]
        editingItemID = item.id
        editingItemPlaylistID = playlistID
        itemEditName = item.displayTitle
        reconcile()
    }

    /// Renames the entry being edited to what its field holds, then ends the rename.
    func commitItemRename(refresh: Bool = true) {
        guard let itemID = editingItemID,
              let playlistID = editingItemPlaylistID else { return }
        let newTitle = itemEditName
        cancelItemRename(refresh: false)
        vm.renameItem(id: itemID, in: playlistID, to: newTitle)
        if refresh { reconcile() }
    }

    /// Ends the rename without renaming.
    func cancelItemRename(refresh: Bool = true) {
        guard editingItemID != nil else { return }
        editingItemID = nil
        editingItemPlaylistID = nil
        itemEditName = ""
        if refresh { reconcile() }
    }

    /// The window is closing: keep the rename in progress and where the list was scrolled to.
    func windowWillClose() {
        commitItemRename()
        itemsCoordinator.viewportTracker.detach()
        fileSubscription = nil
    }

    // MARK: Keyboard

    /// Command-Delete removes the selected entries and Return renames the selected one,
    /// except while text is being typed anywhere in the window.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHidden, event.type == .keyDown, !(window?.firstResponder is NSText) else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        if event.keyCode == 51, flags == .command,
           vm.canEditSelectedPlaylist, editingItemID == nil {
            removeSelectedItems()
            return true
        }
        // Return or the keypad's Enter, as the SwiftUI shortcut took both.
        if event.keyCode == 36 || event.keyCode == 76, flags.isEmpty,
           vm.canRenameSelectedItems, vm.selectedItemIDs.count == 1, editingItemID == nil {
            beginRenamingSelectedItem()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: File drops

    /// The playlist dropped files would go into, if the selected one takes files.
    private func acceptingDropPlaylistID() -> UUID? {
        guard let playlistID = vm.selectedPlaylistID, vm.selectedPlaylist != nil,
              !vm.isLibraryReadOnly, !vm.isAllPlaylist(playlistID),
              !vm.isHistoryPlaylist(playlistID) else { return nil }
        return playlistID
    }

    @discardableResult
    func dropFiles(from pasteboard: NSPasteboard) -> Bool {
        guard let playlistID = acceptingDropPlaylistID() else { return false }
        let isFromFastFind = pasteboard.types?.contains(PlaylistFileDrop.searchFilesType) == true
        let urls = PlaylistFileDrop.urls(on: pasteboard)
        guard !urls.isEmpty else { return false }
        // FastFind's results can include folders, which are skipped as before.
        PlaylistFileDrop.add(urls, to: playlistID, vm: vm, skipFolders: isFromFastFind)
        return true
    }
}

/// A one-point line like SwiftUI's `Divider().opacity(0.3)`.
final class PlaylistDivider: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        alphaValue = 0.3
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A hidden divider under a pane's header: `PlaylistWindowView` draws the header's hairline
    /// once across the window, and this one only keeps its place.
    static func headerPlaceholder() -> PlaylistDivider {
        let divider = PlaylistDivider()
        divider.isHidden = true
        return divider
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.separatorColor.cgColor
    }
}
