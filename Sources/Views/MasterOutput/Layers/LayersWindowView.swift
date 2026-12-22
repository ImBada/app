import AppKit
import Combine

/// NSTableView subclass that clears drag highlights when a drag exits or ends.
private final class MasterLayersTableView: NSTableView {
    var onDragExit: () -> Void = {}

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if NSTableView.instancesRespond(to: #selector(NSDraggingDestination.draggingExited(_:))) {
            super.draggingExited(sender)
        }
        onDragExit()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        if NSTableView.instancesRespond(to: #selector(NSDraggingDestination.draggingEnded(_:))) {
            super.draggingEnded(sender)
        }
        onDragExit()
    }
}

/// Content view of the Master Layers window: titlebar mode switch & toolbar buttons,
/// bypass notice, column header, and drag-reorderable layer tree table.
@MainActor
final class LayersWindowView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    static let layerDragType = NSPasteboard.PasteboardType("com.bada.vjdeck.master-layer")
    private static let cellID = NSUserInterfaceItemIdentifier("MasterLayerRowView")
    private static let trafficLightInset = WindowChrome.trafficLightInset
    private static let bypassHeight: CGFloat = 24
    private static let colHeaderHeight: CGFloat = 22

    /// The header row and the hairline under it, as in the Playlist and Master Output windows.
    private static let headerHeight = WindowChrome.headerHeight + 1

    let viewModel: MasterOutputViewModel
    private let maxDecks: Int
    private let onNewDeck: () -> Void
    private let onNewMiniDeck: () -> Void
    private(set) var rows: [MasterLayerRow] = []

    private let titleLabel = NSTextField(labelWithString: "Layers")
    private let modeSwitch = LayersModeSwitch()
    private let addGroupButton = ToolbarControlButton(
        symbol: "folder.badge.plus", pointSize: 11, weight: .medium, size: NSSize(width: 24, height: WindowChrome.headerControlHeight)
    )
    private let addDeckButton = ToolbarControlButton(
        symbol: "plus", pointSize: 12, weight: .medium, size: NSSize(width: 24, height: WindowChrome.headerControlHeight)
    )
    private let headerSeparator = NSView()

    private final class FlippedBarView: NSView {
        override var isFlipped: Bool { true }
    }

    private let bypassBanner = FlippedBarView()
    private let bypassLabel = NSTextField(labelWithString: "Layers OFF — Master Output renders A-B Mix directly.")
    private let bypassSeparator = NSView()

    private let colHeaderBar = FlippedBarView()
    private let colLayerLabel = NSTextField(labelWithString: "LAYER")
    private let colStateLabel = NSTextField(labelWithString: "VIS")
    private let colOpacityLabel = NSTextField(labelWithString: "OPACITY")
    private let colBlendLabel = NSTextField(labelWithString: "BLEND")
    private let colAlphaLabel = NSTextField(labelWithString: "α")
    private let colHeaderSeparator = NSView()

    private let scrollView = NSScrollView()
    private let table = MasterLayersTableView()
    private let bottomDropLine = NSView()

    private var editingID: UUID?
    private var editingInitialName = ""
    private var dropTarget: (id: UUID, highlight: MasterLayerDropHighlight)?
    private var dropAtBottom = false
    private var headerDrag = WindowHeaderDrag()
    private var subscriptions: Set<AnyCancellable> = []
    private var needsReconcile = false
    /// Number of `reconcile()` passes run; lets tests confirm a closed window stays idle.
    private(set) var reconcileCount = 0

    /// False while the window is closed: no view-model subscriptions and no table reloads.
    var isReceivingUpdates: Bool { !subscriptions.isEmpty }

    override var isFlipped: Bool { true }

    init(viewModel: MasterOutputViewModel, maxDecks: Int = 4, onNewDeck: @escaping () -> Void = {},
         onNewMiniDeck: @escaping () -> Void = {}) {
        self.viewModel = viewModel
        self.maxDecks = maxDecks
        self.onNewDeck = onNewDeck
        self.onNewMiniDeck = onNewMiniDeck
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 320))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = FXLook.background.cgColor

        buildHeader()
        buildBypassBanner()
        buildColumnHeader()
        buildTable()
        subscribe()
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Build Subviews

    private func buildHeader() {
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.88)

        modeSwitch.onToggle = { [weak self] on in
            self?.viewModel.setLayersModeEnabled(on)
        }

        addGroupButton.toolTip = "Add Group Layer (Folder)"
        addGroupButton.onPress = { [weak self] in self?.addGroupInline(into: nil) }

        addDeckButton.toolTip = "New Deck (adds as layer)"
        addDeckButton.onPress = { [weak self] in self?.openNewDeck() }

        headerSeparator.wantsLayer = true
        headerSeparator.layer?.backgroundColor = FXLook.hairline.cgColor

        for view in [titleLabel, modeSwitch, addGroupButton, addDeckButton, headerSeparator] {
            addSubview(view)
        }
    }

    private func buildBypassBanner() {
        bypassBanner.wantsLayer = true
        bypassBanner.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.08).cgColor

        bypassLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        bypassLabel.textColor = NSColor(srgbRed: 1.0, green: 0.82, blue: 0.55, alpha: 0.88)
        bypassLabel.lineBreakMode = .byTruncatingTail

        bypassSeparator.wantsLayer = true
        bypassSeparator.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.18).cgColor

        bypassBanner.addSubview(bypassLabel)
        bypassBanner.addSubview(bypassSeparator)
        addSubview(bypassBanner)
    }

    private func buildColumnHeader() {
        colHeaderBar.wantsLayer = true
        colHeaderBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.16).cgColor

        let font = NSFont.systemFont(ofSize: 9, weight: .semibold)
        let color = NSColor.white.withAlphaComponent(0.38)
        for label in [colLayerLabel, colStateLabel, colOpacityLabel, colBlendLabel, colAlphaLabel] {
            label.font = font
            label.textColor = color
            colHeaderBar.addSubview(label)
        }
        colStateLabel.alignment = .center
        colOpacityLabel.alignment = .center
        colBlendLabel.alignment = .center
        colAlphaLabel.alignment = .center

        colHeaderSeparator.wantsLayer = true
        colHeaderSeparator.layer?.backgroundColor = FXLook.hairline.cgColor
        colHeaderBar.addSubview(colHeaderSeparator)
        addSubview(colHeaderBar)
    }

    private func buildTable() {
        let column = NSTableColumn(identifier: .init("layers"))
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
        table.doubleAction = #selector(tableDoubleClick)
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.registerForDraggedTypes([Self.layerDragType])
        table.onDragExit = { [weak self] in self?.clearDropFeedback() }

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        table.menu = menu

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = table
        addSubview(scrollView)

        bottomDropLine.wantsLayer = true
        bottomDropLine.layer?.backgroundColor = NSColor.systemCyan.cgColor
        bottomDropLine.layer?.cornerRadius = 1
        bottomDropLine.isHidden = true
        table.addSubview(bottomDropLine)
    }

    // MARK: - Subscriptions & Reconciliation

    /// Stops (`false`) or resumes (`true`) following the view model. The window controller suspends
    /// the view while the window is closed and resumes it, caught up to the latest state, on reopen.
    func setUpdatesActive(_ active: Bool) {
        if active {
            guard !isReceivingUpdates else { return }
            subscribe()
            reconcile()
        } else {
            guard isReceivingUpdates else { return }
            commitPendingEdit()
            clearDropFeedback()
            subscriptions.removeAll()
            needsReconcile = false
        }
    }

    private func subscribe() {
        let refresh: (Any) -> Void = { [weak self] _ in self?.setNeedsReconcile() }
        viewModel.$layerStack.dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        viewModel.$availableDeckNumbers.dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        viewModel.$deckSubtitles.dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        viewModel.$deckA.dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        viewModel.$deckB.dropFirst().sink(receiveValue: refresh).store(in: &subscriptions)
        viewModel.quantizer.changes.sink(receiveValue: refresh).store(in: &subscriptions)
    }

    private func setNeedsReconcile() {
        guard !needsReconcile else { return }
        needsReconcile = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconcile else { return }
            self.reconcile()
        }
    }

    func reconcile() {
        needsReconcile = false
        reconcileCount += 1
        let stack = viewModel.layerStack
        modeSwitch.isOn = stack.isEnabled
        bypassBanner.isHidden = stack.isEnabled
        scrollView.alphaValue = stack.isEnabled ? 1.0 : 0.52

        let canAddDeck = viewModel.availableDeckNumbers.count < maxDecks
        addDeckButton.isEnabled = canAddDeck
        addDeckButton.toolTip = canAddDeck
            ? "New Deck (adds as layer)"
            : "Maximum \(maxDecks) decks open"

        let newRows = stack.flattenedRows()
        let newIDs = newRows.map(\.id)
        if let editingID, !newIDs.contains(editingID) { endEditing() }
        if let dropTarget, !newIDs.contains(dropTarget.id) { self.dropTarget = nil }

        let oldIDs = rows.map(\.id)
        rows = newRows
        if oldIDs != newIDs {
            table.reloadData()
        } else {
            refreshVisibleCells()
        }
        needsLayout = true
    }

    private func abRouteSummary() -> String {
        let a = viewModel.deckA.map { "D\($0)" } ?? "—"
        let b = viewModel.deckB.map { "D\($0)" } ?? "—"
        return "\(a)↔\(b)"
    }

    private func deckSubtitle(for row: MasterLayerRow) -> String {
        guard case .regular(let regular) = row.node,
              let deck = regular.source.deckNumber else { return "" }
        return viewModel.deckSubtitles[deck] ?? ""
    }

    private func refreshVisibleCells() {
        table.enumerateAvailableRowViews { rowView, row in
            guard let cell = rowView.view(atColumn: 0) as? MasterLayerRowView else { return }
            apply(to: cell, row: row)
        }
    }

    private func apply(to cell: MasterLayerRowView, row: Int) {
        guard rows.indices.contains(row) else { return }
        let value = rows[row]
        let highlight = dropTarget?.id == value.id ? (dropTarget?.highlight ?? .none) : .none
        cell.apply(
            MasterLayerRowDisplayState(
                row: value,
                isStriped: row % 2 == 1,
                isEditing: editingID == value.id,
                dropHighlight: highlight,
                abRouteSummary: abRouteSummary(),
                deckSubtitle: deckSubtitle(for: value),
                waitingEnabled: viewModel.waitingLayerLook(id: value.id)
            ),
            editName: editingInitialName
        )
    }

    // MARK: - Window Dragging from Header

    private func isInHeader(_ point: NSPoint) -> Bool {
        point.y < Self.headerHeight
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return isInHeader(convert(event.locationInWindow, from: nil))
    }

    /// A Command-press moves the window without bringing it forward, as the title bar does.
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    /// The title and the header's hairline take no presses: the header beneath moves the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === titleLabel || hit === headerSeparator ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        guard let window, isInHeader(convert(event.locationInWindow, from: nil)) else {
            headerDrag.cancel()
            return super.mouseDown(with: event)
        }
        headerDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, headerDrag.mouseDragged(with: event, in: window) else { return super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard headerDrag.mouseUp() else { return super.mouseUp(with: event) }
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        let width = bounds.width
        let height = bounds.height

        let barMidY = WindowChrome.headerHeight / 2
        let titleSize = titleLabel.intrinsicContentSize
        titleLabel.frame = NSRect(
            x: Self.trafficLightInset,
            y: round(barMidY - titleSize.height / 2) - PlaylistWindowLayout.toolbarTitleRaise,
            width: ceil(titleSize.width) + 2,
            height: ceil(titleSize.height)
        )
        let switchH = WindowChrome.headerControlHeight
        modeSwitch.frame = NSRect(
            x: titleLabel.frame.maxX + 6,
            y: round(barMidY - switchH / 2),
            width: 72,
            height: switchH
        )
        addDeckButton.frame = NSRect(
            origin: NSPoint(x: width - 6 - addDeckButton.size.width, y: round(barMidY - addDeckButton.size.height / 2)),
            size: addDeckButton.size
        )
        addGroupButton.frame = NSRect(
            origin: NSPoint(x: addDeckButton.frame.minX - ToolbarButtonLook.spacing - addGroupButton.size.width, y: addDeckButton.frame.minY),
            size: addGroupButton.size
        )
        let top = Self.headerHeight
        headerSeparator.frame = NSRect(x: 0, y: top - 1, width: width, height: 1)

        var y = top
        if !bypassBanner.isHidden {
            bypassBanner.frame = NSRect(x: 0, y: y, width: width, height: Self.bypassHeight)
            let lblH = ceil(bypassLabel.intrinsicContentSize.height)
            bypassLabel.frame = NSRect(x: 10, y: round((Self.bypassHeight - 1 - lblH) / 2), width: max(0, width - 20), height: lblH)
            bypassSeparator.frame = NSRect(x: 0, y: Self.bypassHeight - 1, width: width, height: 1)
            y += Self.bypassHeight
        }

        colHeaderBar.frame = NSRect(x: 0, y: y, width: width, height: Self.colHeaderHeight)
        let colTextH = ceil(colLayerLabel.intrinsicContentSize.height)
        let colTextY = round((Self.colHeaderHeight - 1 - colTextH) / 2)
        var right = width - MasterLayerRowView.trailingPadding
        colAlphaLabel.frame = NSRect(x: right - MasterLayerRowView.alphaWidth, y: colTextY, width: MasterLayerRowView.alphaWidth, height: colTextH)
        right -= MasterLayerRowView.alphaWidth + MasterLayerRowView.controlsGap
        colBlendLabel.frame = NSRect(x: right - MasterLayerRowView.blendWidth, y: colTextY, width: MasterLayerRowView.blendWidth, height: colTextH)
        right -= MasterLayerRowView.blendWidth + MasterLayerRowView.controlsGap
        colOpacityLabel.frame = NSRect(x: right - MasterLayerRowView.sliderWidth - 2, y: colTextY, width: MasterLayerRowView.sliderWidth + 4, height: colTextH)
        right -= MasterLayerRowView.sliderWidth + MasterLayerRowView.controlsGap
        colStateLabel.frame = NSRect(x: right - MasterLayerRowView.onOffWidth, y: colTextY, width: MasterLayerRowView.onOffWidth, height: colTextH)
        colLayerLabel.frame = NSRect(x: 17, y: colTextY, width: max(0, colStateLabel.frame.minX - 22), height: colTextH)
        colHeaderSeparator.frame = NSRect(x: 0, y: Self.colHeaderHeight - 1, width: width, height: 1)
        y += Self.colHeaderHeight

        scrollView.frame = NSRect(x: 0, y: y, width: width, height: max(0, height - y))
        updateBottomDropLineFrame()
    }

    private func updateBottomDropLineFrame() {
        bottomDropLine.isHidden = !dropAtBottom
        guard dropAtBottom else { return }
        let lineY = CGFloat(rows.count) * MasterLayerRowView.rowHeight - 1
        bottomDropLine.frame = NSRect(x: 6, y: max(1, lineY), width: max(0, table.bounds.width - 12), height: 2)
    }

    // MARK: - Actions & Inline Rename

    private func openNewDeck() {
        commitPendingEdit()
        guard viewModel.availableDeckNumbers.count < maxDecks else { return }
        onNewDeck()
    }

    private func addGroupInline(into groupID: UUID?) {
        commitPendingEdit()
        let id = viewModel.addGroupLayer(intoGroup: groupID)
        reconcile()
        if let node = viewModel.layerStack.node(for: id) {
            beginEditing(id: id, name: node.displayName)
        }
    }

    private func removeGroup(id: UUID) {
        commitPendingEdit()
        _ = viewModel.removeGroupLayer(id: id)
    }

    @objc private func tableDoubleClick() {
        let row = table.clickedRow
        guard rows.indices.contains(row), rows[row].node.canRename else { return }
        beginEditing(id: rows[row].id, name: rows[row].node.displayName)
    }

    private func beginEditing(id: UUID, name: String) {
        if editingID != id { commitPendingEdit() }
        editingID = id
        editingInitialName = name
        refreshVisibleCells()
        if let idx = rows.firstIndex(where: { $0.id == id }) {
            table.scrollRowToVisible(idx)
        }
    }

    private func commitPendingEdit() {
        guard let editingID else { return }
        if let idx = rows.firstIndex(where: { $0.id == editingID }),
           let cell = table.view(atColumn: 0, row: idx, makeIfNecessary: false) as? MasterLayerRowView {
            commitEdit(cell.editedName)
        } else {
            endEditing()
        }
    }

    private func commitEdit(_ text: String) {
        guard let id = editingID else { return }
        endEditing()
        _ = viewModel.renameLayer(id: id, to: text)
    }

    private func endEditing() {
        guard editingID != nil else { return }
        editingID = nil
        editingInitialName = ""
        refreshVisibleCells()
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        MasterLayerRowView.rowHeight
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? MasterLayerRowView ?? makeCell()
        apply(to: cell, row: row)
        return cell
    }

    private func makeCell() -> MasterLayerRowView {
        let cell = MasterLayerRowView()
        cell.identifier = Self.cellID
        cell.onToggleExpanded = { [weak self] id in self?.viewModel.toggleGroupExpanded(id: id) }
        cell.onToggleEnabled = { [weak self] id in self?.viewModel.pressLayerEnabled(id: id) }
        cell.onChangeOpacity = { [weak self] id, value in self?.viewModel.setLayerOpacity(id: id, opacity: value) }
        cell.onChangeBlendMode = { [weak self] id, mode in self?.viewModel.setLayerBlendMode(id: id, blendMode: mode) }
        cell.onToggleAlphaMode = { [weak self] id in self?.viewModel.toggleLayerAlphaMode(id: id) }
        cell.onRemoveGroup = { [weak self] id in self?.removeGroup(id: id) }
        cell.onCommitRename = { [weak self] text in self?.commitEdit(text) }
        cell.onCancelRename = { [weak self] in self?.endEditing() }
        return cell
    }

    // MARK: - Context Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let rowIdx = table.clickedRow
        guard rows.indices.contains(rowIdx) else {
            let newDeck = LayerClosureMenuItem(title: "New Deck") { [weak self] in self?.openNewDeck() }
            newDeck.isEnabled = viewModel.availableDeckNumbers.count < maxDecks
            menu.addItem(newDeck)
            let newMiniDeck = LayerClosureMenuItem(title: "New Mini Deck") { [weak self] in
                self?.commitPendingEdit()
                self?.onNewMiniDeck()
            }
            newMiniDeck.isEnabled = MiniDeckRegistry.shared.canOpenMore
            menu.addItem(newMiniDeck)
            menu.addItem(LayerClosureMenuItem(title: "Add Group") { [weak self] in self?.addGroupInline(into: nil) })
            return
        }
        let row = rows[rowIdx]
        let id = row.id
        switch row.node {
        case .abMixer(let ab):
            menu.addItem(LayerClosureMenuItem(title: ab.enabled ? "Disable A-B Mix" : "Enable A-B Mix") { [weak self] in
                self?.viewModel.pressLayerEnabled(id: id)
            })
            menu.addItem(LayerClosureMenuItem(title: "Reset Opacity, Blend & Alpha") { [weak self] in
                self?.viewModel.setLayerOpacity(id: id, opacity: 1.0)
                self?.viewModel.setLayerBlendMode(id: id, blendMode: .normal)
                self?.viewModel.setLayerAlphaMode(id: id, alphaMode: .transparent)
            })
        case .group(let group):
            menu.addItem(LayerClosureMenuItem(title: "Add Group Inside") { [weak self] in self?.addGroupInline(into: id) })
            menu.addItem(.separator())
            menu.addItem(LayerClosureMenuItem(title: "Rename") { [weak self] in self?.beginEditing(id: id, name: group.name) })
            menu.addItem(LayerClosureMenuItem(title: "Ungroup") { [weak self] in self?.removeGroup(id: id) })
        case .regular(let regular):
            menu.addItem(LayerClosureMenuItem(title: regular.enabled ? "Disable Layer" : "Enable Layer") { [weak self] in
                self?.viewModel.pressLayerEnabled(id: id)
            })
            menu.addItem(LayerClosureMenuItem(title: "Rename") { [weak self] in self?.beginEditing(id: id, name: regular.name) })
            if let deck = regular.source.deckNumber, regular.name != MiniDeckNumbers.title(for: deck) {
                let defaultName = MiniDeckNumbers.title(for: deck)
                menu.addItem(LayerClosureMenuItem(title: "Reset Name to \(defaultName)") { [weak self] in
                    _ = self?.viewModel.renameLayer(id: id, to: defaultName)
                })
            }
            menu.addItem(.separator())
            menu.addItem(LayerClosureMenuItem(title: "Reset Opacity, Blend & Alpha") { [weak self] in
                self?.viewModel.setLayerOpacity(id: id, opacity: 1.0)
                self?.viewModel.setLayerBlendMode(id: id, blendMode: .normal)
                self?.viewModel.setLayerAlphaMode(id: id, alphaMode: .transparent)
            })
        }
    }

    // MARK: - Drag and Drop

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard rows.indices.contains(row) else { return nil }
        let item = NSPasteboardItem()
        item.setString(rows[row].id.uuidString, forType: Self.layerDragType)
        return item
    }

    func tableView(
        _ tableView: NSTableView,
        draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        clearDropFeedback()
    }

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard let sourceID = draggedLayerID(from: info),
              let proposal = proposedDrop(for: sourceID, info: info) else {
            clearDropFeedback()
            return []
        }
        tableView.setDropRow(-1, dropOperation: .on)
        applyDropFeedback(proposal)
        return .move
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        defer { clearDropFeedback() }
        guard let sourceID = draggedLayerID(from: info),
              let proposal = proposedDrop(for: sourceID, info: info) else { return false }
        return viewModel.moveLayer(id: sourceID, to: proposal.destination)
    }

    private func draggedLayerID(from info: NSDraggingInfo) -> UUID? {
        guard let str = info.draggingPasteboard.string(forType: Self.layerDragType) else { return nil }
        return UUID(uuidString: str)
    }

    private func proposedDrop(for sourceID: UUID, info: NSDraggingInfo) -> MasterLayerDropProposal? {
        let point = table.convert(info.draggingLocation, from: nil)
        let rawRow = table.row(at: point)
        let rowIndex: Int? = rawRow >= 0 ? rawRow : nil
        let isBelowLastRow = !rows.isEmpty && point.y >= table.rect(ofRow: rows.count - 1).maxY
        let relativeY: Double
        if let rowIndex {
            let rect = table.rect(ofRow: rowIndex)
            relativeY = rect.height > 0 ? Double((point.y - rect.minY) / rect.height) : 0.5
        } else {
            relativeY = 0.5
        }
        return MasterLayerDropResolver.resolve(
            sourceID: sourceID,
            in: viewModel.layerStack,
            rows: rows,
            rowIndex: rowIndex,
            relativeY: relativeY,
            isBelowLastRow: isBelowLastRow
        )
    }

    private func applyDropFeedback(_ proposal: MasterLayerDropProposal) {
        let nextTarget: (UUID, MasterLayerDropHighlight)? = proposal.highlightedRowID.map { ($0, proposal.highlight) }
        let targetChanged = dropTarget?.id != nextTarget?.0 || dropTarget?.highlight != nextTarget?.1
        let bottomChanged = dropAtBottom != proposal.atBottom
        guard targetChanged || bottomChanged else { return }
        dropTarget = nextTarget
        dropAtBottom = proposal.atBottom
        refreshVisibleCells()
        updateBottomDropLineFrame()
    }

    private func clearDropFeedback() {
        guard dropTarget != nil || dropAtBottom else { return }
        dropTarget = nil
        dropAtBottom = false
        refreshVisibleCells()
        updateBottomDropLineFrame()
    }
}
