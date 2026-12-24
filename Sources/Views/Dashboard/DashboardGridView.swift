import AppKit

/// The Dashboard's cells with the controls in them: the scroll view's document. In edit mode it
/// takes the pointer itself, to select, move and size the controls.
@MainActor
final class DashboardGridView: NSView {
    private let model: DashboardModel
    private(set) var controlViews: [UUID: DashboardControlView] = [:]
    private let overlay = DashboardGridOverlay()
    /// The part of the grid the scroll view shows; the cells reach at least that far.
    var visibleSize = NSSize.zero { didSet { if visibleSize != oldValue { updateSize() } } }
    /// Makes the window as large as the controls.
    var fitWindow: () -> Void = {}
    /// The menu that an empty cell opens; tests put in one that stays off the screen.
    var makeAddMenu: () -> NSMenu = { NSMenu() }

    /// How far a press moves before it is a drag.
    private static let dragThreshold: CGFloat = 4
    private static let handleRadius: CGFloat = 6

    private enum Drag {
        /// `pressed` was selected already: without a move, only it stays selected.
        case move(from: NSPoint, pressed: UUID?)
        case select(from: NSPoint, adding: Set<UUID>)
        case resize(UUID, from: NSPoint, width: Int, height: Int)
    }
    private var drag: Drag?
    private var isDragging = false
    /// Scrolls while a drag is held near an edge.
    private var scrollTimer: Timer?
    private var hoverArea: NSTrackingArea?
    /// The one of an empty cell, while it is open.
    private var addMenu: NSMenu?
    private var hoveredControl: UUID? {
        didSet {
            guard hoveredControl != oldValue else { return }
            oldValue.flatMap { controlViews[$0] }?.isHoveredInEditing = false
            hoveredControl.flatMap { controlViews[$0] }?.isHoveredInEditing = true
        }
    }

    init(model: DashboardModel) {
        self.model = model
        super.init(frame: .zero)
        addSubview(overlay)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { model.isEditing }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { NSApp.isActive }

    // MARK: State

    /// Follows the model's controls, selection and modes.
    func reconcile() {
        let controls = model.controls
        let ids = Set(controls.map(\.id))
        for (id, view) in controlViews where !ids.contains(id) {
            view.removeFromSuperview()
            controlViews[id] = nil
        }
        for control in controls {
            if let view = controlViews[control.id] {
                view.show(control)
            } else {
                let view = DashboardControlView(control: control, model: model)
                view.show(control)
                controlViews[control.id] = view
                addSubview(view, positioned: .below, relativeTo: overlay)
            }
        }
        if !model.isEditing {
            endDrag()
            hoveredControl = nil
        }
        updateSize()
        place()
        needsDisplay = true
    }

    /// Values on the move.
    func updateValues() {
        for view in controlViews.values { view.update() }
    }

    /// Two more columns and rows than there are controls in edit mode, to build on.
    private func updateSize() {
        let extent = model.controls.extent
        let spare = model.isEditing ? 2 : 0
        let limit = [DashboardControl].gridLimit
        let size = DashboardLook.size(columns: min(extent.columns + spare, limit), rows: min(extent.rows + spare, limit))
        setFrameSize(NSSize(width: max(size.width, visibleSize.width), height: max(size.height, visibleSize.height)))
        overlay.frame = bounds
    }

    /// Puts the controls in their cells, those being dragged under the pointer.
    private func place() {
        var offset = NSPoint.zero
        if case .move(let from, _)? = drag, isDragging { offset = NSPoint(x: pointer.x - from.x, y: pointer.y - from.y) }
        for control in model.controls {
            guard let view = controlViews[control.id] else { continue }
            let isMoving = offset != .zero && model.selection.contains(control.id)
            let frame = DashboardLook.frame(of: control.place)
            view.frame = isMoving ? frame.offsetBy(dx: offset.x, dy: offset.y) : frame
            view.alphaValue = isMoving ? 0.75 : 1
        }
        showOverlay(offset: offset)
    }

    private func showOverlay(offset: NSPoint = .zero) {
        var look = DashboardGridOverlay.Look()
        guard model.isEditing else {
            overlay.look = look
            return
        }
        let selected = model.controls.filter { model.selection.contains($0.id) }
        look.selected = selected.map { DashboardLook.frame(of: $0.place).offsetBy(dx: offset.x, dy: offset.y) }
        look.handle = isDragging && !isResizing ? nil : selected.count == 1 ? handleCenter(of: selected[0]) : nil
        if case .move? = drag, isDragging {
            let (dx, dy) = dragOffset
            let landing = model.controls.landing(of: model.selection, by: dx, dy)
            look.landing = landing.places.values.map(DashboardLook.frame)
            look.isAllowed = landing.isAllowed
        }
        if case .select(let from, _)? = drag, isDragging { look.marquee = NSRect(from, pointer) }
        look.waitingCell = model.waiting.map { DashboardLook.frame(of: $0.cell) }
        if drag == nil, let cell = hoveredCell { look.hoveredCell = DashboardLook.frame(of: DashboardPlace(x: cell.x, y: cell.y)) }
        overlay.look = look
    }

    private var isResizing: Bool {
        if case .resize? = drag { return true }
        return false
    }

    private func handleCenter(of control: DashboardControl) -> NSPoint {
        let frame = DashboardLook.frame(of: control.place)
        return NSPoint(x: frame.maxX - 1, y: frame.maxY - 1)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard model.isEditing else { return }
        let limit = [DashboardControl].gridLimit
        let first = DashboardLook.cell(at: dirtyRect.origin)
        let last = DashboardLook.cell(at: NSPoint(x: dirtyRect.maxX, y: dirtyRect.maxY))
        guard last.x >= 0, last.y >= 0 else { return }
        for y in max(first.y, 0)...min(max(last.y, 0), limit - 1) {
            for x in max(first.x, 0)...min(max(last.x, 0), limit - 1) {
                let rect = DashboardLook.frame(of: DashboardPlace(x: x, y: y)).insetBy(dx: 0.5, dy: 0.5)
                let path = NSBezierPath(roundedRect: rect, xRadius: DashboardLook.cornerRadius, yRadius: DashboardLook.cornerRadius)
                NSColor.white.withAlphaComponent(0.022).setFill()
                path.fill()
                NSColor.white.withAlphaComponent(0.075).setStroke()
                path.stroke()
            }
        }
    }

    // MARK: Pointer

    /// Where the pointer last was, in the grid.
    private var pointer = NSPoint.zero
    /// In window coordinates, to go on from while a drag scrolls the grid under it.
    private var windowPointer = NSPoint.zero
    private var hoveredCell: (x: Int, y: Int)?

    private var dragOffset: (Int, Int) {
        guard case .move(let from, _)? = drag else { return (0, 0) }
        return (Int(((pointer.x - from.x) / DashboardLook.pitch).rounded()), Int(((pointer.y - from.y) / DashboardLook.pitch).rounded()))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard model.isEditing, let superview else { return super.hitTest(point) }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    func control(at point: NSPoint) -> DashboardControl? {
        model.controls.last { DashboardLook.frame(of: $0.place).contains(point) }
    }

    private func isOnHandle(_ point: NSPoint) -> Bool {
        guard model.selection.count == 1, let control = model.linkingControl else { return false }
        let center = handleCenter(of: control)
        return hypot(point.x - center.x, point.y - center.y) <= Self.handleRadius + 2
    }

    override func mouseDown(with event: NSEvent) {
        guard model.isEditing else { return super.mouseDown(with: event) }
        // What was typed in the name field counts.
        window?.makeFirstResponder(self)
        follow(event)
        hoveredCell = nil
        isDragging = false
        if isOnHandle(pointer), let control = model.linkingControl {
            drag = .resize(control.id, from: pointer, width: control.place.width, height: control.place.height)
            return
        }
        let isAdding = !event.modifierFlags.isDisjoint(with: [.shift, .command])
        guard let control = control(at: pointer) else {
            drag = .select(from: pointer, adding: isAdding ? model.selection : [])
            showOverlay()
            return
        }
        let wasSelected = model.selection.contains(control.id)
        if isAdding {
            model.select(wasSelected ? model.selection.subtracting([control.id]) : model.selection.union([control.id]))
        } else if !wasSelected {
            model.select([control.id])
        }
        reconcile()
        guard model.selection.contains(control.id) else { return }
        drag = .move(from: pointer, pressed: wasSelected && !isAdding ? control.id : nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard drag != nil else { return }
        follow(event)
        continueDrag()
        if isDragging { startScrolling() }
    }

    private func continueDrag() {
        guard let drag else { return }
        switch drag {
        case .move(let from, _):
            if !isDragging, hypot(pointer.x - from.x, pointer.y - from.y) < Self.dragThreshold { return }
            isDragging = true
            place()
        case .select(let from, let adding):
            if !isDragging, hypot(pointer.x - from.x, pointer.y - from.y) < Self.dragThreshold { return }
            isDragging = true
            let area = NSRect(from, pointer)
            model.select(adding.union(model.controls.filter { DashboardLook.frame(of: $0.place).intersects(area) }.map(\.id)))
            showOverlay()
        case .resize(let id, let from, let width, let height):
            isDragging = true
            model.resize(id, width: width + Int(((pointer.x - from.x) / DashboardLook.pitch).rounded()),
                         height: height + Int(((pointer.y - from.y) / DashboardLook.pitch).rounded()), gesture: "resize")
            reconcile()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        follow(event)
        let (dx, dy) = dragOffset
        let wasDragging = isDragging
        endDrag()
        switch drag {
        case .move(_, let pressed):
            if wasDragging {
                model.move(model.selection, by: dx, dy)
            } else if let pressed {
                model.select([pressed])
            }
        case .select(let from, let adding):
            if !wasDragging {
                model.select(adding)
                let cell = DashboardLook.cell(at: from)
                if adding.isEmpty, model.controls.isFree(DashboardPlace(x: cell.x, y: cell.y)) { pressCell(cell) }
            }
        case .resize:
            model.endEdit()
        }
        reconcile()
        updateHover(event)
    }

    private func endDrag() {
        drag = nil
        isDragging = false
        scrollTimer?.invalidate()
        scrollTimer = nil
    }

    private func follow(_ event: NSEvent) {
        windowPointer = event.locationInWindow
        pointer = convert(windowPointer, from: nil)
    }

    /// A drag held near an edge scrolls on by itself.
    private func startScrolling() {
        guard scrollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrollAtEdge() }
        }
        scrollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func scrollAtEdge() {
        guard isDragging, let clip = enclosingScrollView?.contentView else { return }
        let visible = clip.bounds
        func step(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            value < low + 18 ? -7 : value > high - 18 ? 7 : 0
        }
        let point = convert(windowPointer, from: nil)
        var origin = visible.origin
        origin.x = min(max(origin.x + step(point.x, visible.minX, visible.maxX), 0), max(bounds.width - visible.width, 0))
        origin.y = min(max(origin.y + step(point.y, visible.minY, visible.maxY), 0), max(bounds.height - visible.height, 0))
        guard origin != visible.origin else { return }
        clip.scroll(to: origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
        pointer = convert(windowPointer, from: nil)
        continueDrag()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) { updateHover(event) }

    override func mouseExited(with event: NSEvent) {
        hoveredCell = nil
        hoveredControl = nil
        if drag == nil { showOverlay() }
    }

    private func updateHover(_ event: NSEvent) {
        guard model.isEditing, drag == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        hoveredControl = control(at: point)?.id
        let cell = DashboardLook.cell(at: point)
        let isFree = visibleRect.contains(point) && model.controls.isFree(DashboardPlace(x: cell.x, y: cell.y))
        hoveredCell = isFree ? cell : nil
        showOverlay()
        (isOnHandle(point) ? NSCursor.frameResize(position: .bottomRight, directions: .all) : .arrow).set()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endDrag() }
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        guard model.isEditing else { return super.keyDown(with: event) }
        interpretKeyEvents([event])
    }

    override func moveLeft(_ sender: Any?) { moveSelection(-1, 0) }
    override func moveRight(_ sender: Any?) { moveSelection(1, 0) }
    override func moveUp(_ sender: Any?) { moveSelection(0, -1) }
    override func moveDown(_ sender: Any?) { moveSelection(0, 1) }
    override func deleteBackward(_ sender: Any?) { model.deleteSelection() }
    override func deleteForward(_ sender: Any?) { model.deleteSelection() }
    override func cancelOperation(_ sender: Any?) {
        if model.waiting == nil { model.setEditing(false) } else { model.stopWaiting() }
    }
    override func selectAll(_ sender: Any?) { model.select(Set(model.controls.map(\.id))) }

    private func moveSelection(_ dx: Int, _ dy: Int) {
        // Not over the swap a drag makes: a key would jump the other one away.
        guard !model.selection.isEmpty, model.controls.landing(of: model.selection, by: dx, dy).swapped == nil else { return }
        model.move(model.selection, by: dx, dy)
    }

    // MARK: Menus

    static func addItems(_ add: @escaping (DashboardControl.Kind) -> Void) -> [NSMenuItem] {
        [DashboardControl.Kind.knob, .fader, .button].map { kind in
            DeckClosureMenuItem(title: kind.title) { add(kind) }
        }
    }

    /// An empty cell takes a control from the menu, or the first input that is touched. Pressed again
    /// it no longer waits for one.
    private func pressCell(_ cell: (x: Int, y: Int)) {
        let place = DashboardPlace(x: cell.x, y: cell.y)
        guard model.waiting?.cell != place else { return model.stopWaiting() }
        model.startWaiting(at: cell, upTo: endColumn(from: cell.x))
        reconcile()
        let menu = makeAddMenu()
        menu.addItem(.sectionHeader(title: "Touch a control, or add"))
        for item in Self.addItems({ [weak self] kind in
            self?.model.stopWaiting()
            self?.model.add(kind, at: cell)
        }) { menu.addItem(item) }
        let frame = DashboardLook.frame(of: place)
        addMenu = menu
        // From the press itself: inputs still come in while the menu is open.
        menu.popUp(positioning: nil, at: NSPoint(x: frame.midX, y: frame.midY), in: self)
        addMenu = nil
    }

    /// A touched input is chosen instead of what is in the menu.
    func closeAddMenu() { addMenu?.cancelTracking() }

    /// Where a row of new controls ends: with the window's columns, or past those that are there
    /// only while editing, with the ones in view.
    private func endColumn(from x: Int) -> Int {
        let first = max(DashboardLook.cell(at: NSPoint(x: visibleRect.minX + DashboardLook.padding, y: 0)).x, 0)
        let end = first + model.visibleColumns()
        return x < end ? end : Int((visibleRect.maxX - DashboardLook.padding + DashboardLook.gap) / DashboardLook.pitch)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !model.midi.isMappingMode else { return nil }
        // What was typed in the name field counts, before a copy is made of it.
        if model.isEditing { window?.makeFirstResponder(self) }
        let point = convert(event.locationInWindow, from: nil)
        let menu = NSMenu()
        if let control = control(at: point) {
            if model.isEditing, !model.selection.contains(control.id) { model.select([control.id]) }
            let edit = { [weak self] in
                guard let self, !self.model.isEditing else { return }
                self.model.setEditing(true)
                self.model.select([control.id])
            }
            if !model.isEditing { menu.addItem(DeckClosureMenuItem(title: "Edit…", perform: edit)) }
            menu.addItem(DeckClosureMenuItem(title: "Duplicate") { [weak self] in
                edit()
                self?.model.duplicateSelection()
            })
            menu.addItem(DeckClosureMenuItem(title: "Delete") { [weak self] in
                edit()
                self?.model.deleteSelection()
            })
        } else {
            let cell = DashboardLook.cell(at: point)
            guard model.controls.isFree(DashboardPlace(x: cell.x, y: cell.y)) else { return nil }
            menu.addItem(.sectionHeader(title: "Add Here"))
            for item in Self.addItems({ [weak self] in self?.model.add($0, at: cell) }) { menu.addItem(item) }
        }
        menu.addItem(.separator())
        menu.addItem(DeckClosureMenuItem(title: "Fit Window to Controls") { [weak self] in self?.fitWindow() })
        return menu
    }
}

private extension NSRect {
    /// From one corner to the opposite one.
    init(_ a: NSPoint, _ b: NSPoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}

/// What edit mode shows over the controls: the selection, where a drag lands, the selected area
/// and the cell under the pointer. It takes no presses.
@MainActor
private final class DashboardGridOverlay: NSView {
    struct Look: Equatable {
        var selected: [NSRect] = []
        /// The dot that sizes a single selected control.
        var handle: NSPoint?
        var landing: [NSRect] = []
        var isAllowed = true
        var marquee: NSRect?
        var hoveredCell: NSRect?
        /// Where the input that is touched next goes.
        var waitingCell: NSRect?
    }

    var look = Look() { didSet { if look != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let radius = DashboardLook.cornerRadius
        if let cell = look.waitingCell {
            let path = NSBezierPath(roundedRect: cell.insetBy(dx: 0.75, dy: 0.75), xRadius: radius, yRadius: radius)
            DashboardLook.purple.withAlphaComponent(0.35).setFill()
            path.fill()
            path.lineWidth = 1.5
            DashboardLook.selection.setStroke()
            path.stroke()
        }
        if let cell = look.hoveredCell, cell != look.waitingCell {
            NSColor.white.withAlphaComponent(0.05).setFill()
            NSBezierPath(roundedRect: cell, xRadius: radius, yRadius: radius).fill()
            SymbolImageCache.draw("plus", pointSize: 11, weight: .medium, color: .white.withAlphaComponent(0.45), centeredIn: cell,
                                  scale: window?.backingScaleFactor ?? 2)
        }
        for rect in look.landing {
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: radius, yRadius: radius)
            let color = look.isAllowed ? DashboardLook.selection : NSColor.systemRed
            color.withAlphaComponent(look.isAllowed ? 0.18 : 0.14).setFill()
            path.fill()
            path.lineWidth = 1.5
            path.setLineDash([4, 3], count: 2, phase: 0)
            color.withAlphaComponent(0.85).setStroke()
            path.stroke()
        }
        for rect in look.selected {
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: -0.75, dy: -0.75), xRadius: radius + 0.75, yRadius: radius + 0.75)
            path.lineWidth = 1.5
            DashboardLook.selection.setStroke()
            path.stroke()
        }
        if let marquee = look.marquee {
            DashboardLook.purple.withAlphaComponent(0.14).setFill()
            marquee.fill(using: .sourceOver)
            DashboardLook.selection.setStroke()
            NSBezierPath(rect: marquee.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
        if let handle = look.handle {
            let path = NSBezierPath(ovalIn: NSRect(x: handle.x - 5, y: handle.y - 5, width: 10, height: 10))
            NSColor.white.setFill()
            path.fill()
            path.lineWidth = 1.5
            DashboardLook.purple.setStroke()
            path.stroke()
        }
    }
}
