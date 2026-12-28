import AppKit
import Combine

/// The Clips window's tabs, under each other, and the buttons for the one before and after.
@MainActor
final class ClipsSidebarView: NSView, NSDraggingSource {
    static let rowHeight: CGFloat = 24
    private static let padding: CGFloat = 4
    private static let nameFieldFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let footerHeight: CGFloat = 36
    private static let tabType = NSPasteboard.PasteboardType("com.bada.vjdeck.clip-tab")
    /// How long something dragged stays over a tab until that opens.
    private static let openDelay: TimeInterval = 0.6

    struct Row: Equatable {
        let id: UUID
        var name: String
        var symbol: String
        var isSelected: Bool
        var presence: ClipsModel.Presence
        var mark: ClipMappingMark?
        var help: String
    }

    let model: ClipsModel
    var makeMenu: (UUID) -> NSMenu? = { _ in nil }
    /// A click on a tab, before it does anything.
    var willPress: () -> Void = {}
    /// A double click on one.
    var onRename: (UUID) -> Void = { _ in }
    /// A name that another tab has was typed.
    var onTakenName: () -> Void = {}
    /// What has the keyboard after a name was typed.
    weak var focusTarget: NSView?
    private(set) var nameField: ClipNameField?
    var makePlaceMenu: (ClipMappingTarget) -> NSMenu? = { _ in nil }
    let previousButton: MappableControlButton
    let nextButton: MappableControlButton
    private(set) var rows: [Row] = []

    private let scrollView = NSScrollView()
    private let list = List()
    private var hovered: Int? { didSet { if hovered != oldValue { list.needsDisplay = true } } }
    private var pressed: (id: UUID, point: NSPoint)?

    /// The tab that something is dragged over, or the place that a dragged tab goes to.
    private enum Drop: Equatable {
        case on(UUID)
        case before(Int)
    }
    private var drop: Drop? { didSet { if drop != oldValue { list.needsDisplay = true } } }
    private var openTimer: Timer?

    init(model: ClipsModel) {
        self.model = model
        previousButton = MappableControlButton(clip: .previousTab, midi: model.midi) { [weak model] in model?.library.select(offset: -1) }
        nextButton = MappableControlButton(clip: .nextTab, midi: model.midi) { [weak model] in model?.library.select(offset: 1) }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = FXLook.background.cgColor
        previousButton.setSymbol("chevron.up", pointSize: 10, weight: .semibold)
        nextButton.setSymbol("chevron.down", pointSize: 10, weight: .semibold)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = list
        list.owner = self
        list.registerForDraggedTypes([Self.tabType, .clips] + NSPasteboard.deckMediaTypes)
        for view in [scrollView, previousButton, nextButton] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func update() {
        let store = model.midi.store
        let selected = model.library.selectedID
        let old = rows
        rows = model.library.tabs.map { tab in
            let decks = model.decks(with: tab)
            return Row(id: tab.id, name: tab.name, symbol: tab.kind.symbol, isSelected: tab.id == selected, presence: model.presence(of: tab),
                       mark: store.isMappingMode ? ClipMappingMark(.tab(tab.id), in: store) : nil,
                       help: decks.isEmpty ? tab.name : "\(tab.name): on \(decks.map(MiniDeckNumbers.title).joined(separator: ", "))")
        }
        if let nameField, !rows.contains(where: { $0.id == nameField.id }) { endRenaming(saving: false) }
        guard rows != old else { return }
        placeList()
        list.needsDisplay = true
        if old.first(where: \.isSelected)?.id != selected, let index = rows.firstIndex(where: \.isSelected) {
            list.scrollToVisible(rect(of: index).insetBy(dx: 0, dy: -Self.padding))
        }
    }

    override func layout() {
        super.layout()
        scrollView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height - Self.footerHeight, 0))
        let y = bounds.height - Self.footerHeight + 6
        nextButton.setFrame(shape: NSRect(x: bounds.width - 6 - 30, y: y, width: 30, height: 24))
        previousButton.setFrame(shape: NSRect(x: bounds.width - 6 - 30 - 4 - 30, y: y, width: 30, height: 24))
        placeList()
    }

    private func placeList() {
        let size = scrollView.contentView.bounds.size
        list.setFrameSize(NSSize(width: size.width, height: max(CGFloat(rows.count) * Self.rowHeight + 2 * Self.padding, size.height)))
        list.removeAllToolTips()
        for index in rows.indices { list.addToolTip(rect(of: index), owner: self, userData: nil) }
        placeNameField()
    }

    func rect(of index: Int) -> NSRect {
        NSRect(x: Self.padding, y: Self.padding + CGFloat(index) * Self.rowHeight, width: list.bounds.width - 2 * Self.padding, height: Self.rowHeight)
    }

    private func markRect(of index: Int) -> NSRect {
        let row = rect(of: index)
        return NSRect(x: row.maxX - 3 - 44, y: row.minY + 3, width: 44, height: row.height - 6)
    }

    /// Up to the mark or dot at its end.
    private func nameRect(of index: Int) -> NSRect {
        let (row, rect) = (rows[index], rect(of: index))
        let right = row.mark != nil ? markRect(of: index).minX - 4 : row.presence != .none ? rect.maxX - 8 - 7 - 5 : rect.maxX - 5
        return NSRect(x: rect.minX + 24, y: rect.minY, width: max(right - rect.minX - 24, 0), height: rect.height)
    }

    private func row(at point: NSPoint) -> Int? {
        rows.indices.first { rect(of: $0).contains(point) }
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        row(at: point).map { rows[$0].help } ?? ""
    }

    // MARK: Pointer

    fileprivate func press(at point: NSPoint, _ event: NSEvent) {
        willPress()
        guard let index = row(at: point) else { return }
        if event.opensContextMenu { return showMenu(at: point, event) }
        let id = rows[index].id
        if model.midi.store.isMappingMode, markRect(of: index).contains(point) {
            model.midi.selectClipForMapping(.tab(id))
        } else if event.clickCount == 2 {
            onRename(id)
        } else {
            pressed = (id, point)
            model.library.select(id)
        }
    }

    fileprivate func dragPress(at point: NSPoint, _ event: NSEvent) {
        guard let (id, start) = pressed, hypot(point.x - start.x, point.y - start.y) >= 4,
              let index = rows.firstIndex(where: { $0.id == id }) else { return }
        pressed = nil
        let writer = NSPasteboardItem()
        writer.setString(id.uuidString, forType: Self.tabType)
        let item = NSDraggingItem(pasteboardWriter: writer)
        let row = rows[index]
        let rect = rect(of: index)
        item.setDraggingFrame(rect, contents: NSImage(size: rect.size, flipped: true) { bounds in
            NSColor(white: 0.25, alpha: 0.9).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
            ClipsLook.draw(row.name, font: .systemFont(ofSize: 11), color: .white, in: bounds.insetBy(dx: 8, dy: 0), alignment: .left)
            return true
        })
        list.beginDraggingSession(with: [item], event: event, source: self)
    }

    fileprivate func release() { pressed = nil }
    fileprivate func hover(at point: NSPoint?) { hovered = point.flatMap(row) }

    fileprivate func showMenu(at point: NSPoint, _ event: NSEvent) {
        guard let index = row(at: point) else { return }
        let isMark = model.midi.store.isMappingMode && markRect(of: index).contains(point)
        guard let menu = isMark ? makePlaceMenu(.tab(rows[index].id)) : makeMenu(rows[index].id) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: list)
    }

    // MARK: Renaming

    func beginRenaming(_ id: UUID) {
        endRenaming(saving: true)
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        // Its keys would be learned instead.
        MIDIMappingStore.stopWaitingForInput()
        let library = model.library
        let field = ClipNameField(id: id, name: rows[index].name, font: Self.nameFieldFont, next: focusTarget) { [weak self] name in
            self?.nameField = nil
            self?.list.needsDisplay = true
            guard let name else { return }
            if case .taken? = library.problem(with: name, renaming: id) {
                self?.onTakenName()
            } else {
                library.renameTab(id, to: name)
            }
        }
        nameField = field
        list.addSubview(field)
        placeNameField()
        list.needsDisplay = true
        list.scrollToVisible(rect(of: index))
        field.begin()
    }

    func endRenaming(saving: Bool) { nameField?.end(saving: saving) }

    private func placeNameField() {
        guard let nameField, let index = rows.firstIndex(where: { $0.id == nameField.id }) else { return }
        let name = nameRect(of: index)
        let height = ClipNameField.height(for: Self.nameFieldFont)
        nameField.frame = NSRect(x: name.minX - 2, y: (name.midY - height / 2).rounded(), width: name.width + 2, height: height)
    }

    // MARK: Drops

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    private static func isTab(_ sender: NSDraggingInfo) -> Bool { sender.draggingPasteboard.types?.contains(tabType) ?? false }

    fileprivate func updateDrop(_ sender: NSDraggingInfo) -> NSDragOperation {
        let point = list.convert(sender.draggingLocation, from: nil)
        if Self.isTab(sender) {
            drop = .before(min(max(Int(((point.y - Self.padding) / Self.rowHeight).rounded()), 0), rows.count))
            return .move
        }
        let operation = ClipsGridView.operation(for: sender, in: model)
        guard operation != [], let index = row(at: point) else {
            endDrop()
            return []
        }
        let id = rows[index].id
        if drop != .on(id) {
            endDrop()
            drop = .on(id)
            let timer = Timer(timeInterval: Self.openDelay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.library.select(id) }
            }
            // Also while something is dragged.
            RunLoop.main.add(timer, forMode: .common)
            openTimer = timer
        }
        // In a Matrix it needs a place: that opens meanwhile.
        return model.library.tab(id)?.kind == .matrix ? [] : operation
    }

    fileprivate func endDrop() {
        openTimer?.invalidate()
        openTimer = nil
        drop = nil
    }

    fileprivate func performDrop(_ sender: NSDraggingInfo) -> Bool {
        let drop = drop
        endDrop()
        switch drop {
        case .before(let index)?:
            guard let id = sender.draggingPasteboard.string(forType: Self.tabType).flatMap(UUID.init) else { return false }
            model.library.moveTab(id, to: index)
            return true
        case .on(let id)?:
            return model.paste(sender.draggingPasteboard, moving: ClipsGridView.operation(for: sender, in: model) == .move, to: id)
        case nil: return false
        }
    }

    // MARK: Drawing

    fileprivate func drawRows(_ dirtyRect: NSRect) {
        for (index, row) in rows.enumerated() where rect(of: index).intersects(dirtyRect) {
            let rect = rect(of: index)
            let isTarget = drop == .on(row.id)
            if isTarget || row.isSelected || hovered == index {
                (isTarget ? ClipsLook.blue : .white.withAlphaComponent(row.isSelected ? 0.12 : 0.05)).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            }
            let color = NSColor.white.withAlphaComponent(row.isSelected || isTarget ? 1 : 0.69)
            SymbolImageCache.draw(row.symbol, pointSize: 9.5, weight: .medium, color: color,
                                  centeredIn: NSRect(x: rect.minX + 6, y: rect.minY, width: 12, height: rect.height), scale: window?.backingScaleFactor ?? 2)
            if let mark = row.mark {
                let box = markRect(of: index)
                mark.draw(in: box, radius: 3, isHovering: hovered == index, font: .systemFont(ofSize: mark == .waiting ? 8 : 9, weight: .semibold))
            } else if row.presence != .none {
                (row.presence == .onMaster ? ClipsLook.cyan : .white.withAlphaComponent(0.72)).setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 8 - 7, y: rect.midY - 3.5, width: 7, height: 7)).fill()
            }
            guard nameField?.id != row.id else { continue }
            ClipsLook.draw(row.name, font: .systemFont(ofSize: 11, weight: row.isSelected ? .semibold : .regular), color: color,
                           in: nameRect(of: index), alignment: .left)
        }
        if case .before(let index)? = drop {
            ClipsLook.blue.setFill()
            NSRect(x: Self.padding, y: Self.padding + CGFloat(index) * Self.rowHeight - 1, width: list.bounds.width - 2 * Self.padding, height: 2).fill()
        }
    }

    private final class List: NSView {
        weak var owner: ClipsSidebarView?
        private var hoverArea: NSTrackingArea?

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { NSApp.isActive }
        override func draw(_ dirtyRect: NSRect) { owner?.drawRows(dirtyRect) }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverArea { removeTrackingArea(hoverArea) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self)
            addTrackingArea(area)
            hoverArea = area
        }

        private func point(of event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }
        override func mouseMoved(with event: NSEvent) { owner?.hover(at: point(of: event)) }
        override func mouseExited(with event: NSEvent) { owner?.hover(at: nil) }
        override func mouseDown(with event: NSEvent) { owner?.press(at: point(of: event), event) }
        override func mouseDragged(with event: NSEvent) { owner?.dragPress(at: point(of: event), event) }
        override func mouseUp(with event: NSEvent) { owner?.release() }
        override func rightMouseDown(with event: NSEvent) { owner?.showMenu(at: point(of: event), event) }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { owner?.updateDrop(sender) ?? [] }
        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { owner?.updateDrop(sender) ?? [] }
        override func draggingExited(_ sender: NSDraggingInfo?) { owner?.endDrop() }
        override func draggingEnded(_ sender: NSDraggingInfo) { owner?.endDrop() }
        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { owner?.performDrop(sender) ?? false }
    }
}
