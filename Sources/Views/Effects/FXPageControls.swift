import AppKit
import Combine

/// An effect's web page: its address, a button that loads it again, and a menu with the pages open
/// in the Web Browser and an HTML file to pick.
final class FXPageControl: NSView {
    private(set) var address: String
    let field: FXTextField
    let reload = ToolbarControlButton(symbol: "arrow.clockwise", pointSize: 10, weight: .semibold,
                                      size: FXPageControl.buttonSize)
    let use = ToolbarControlButton(symbol: "arrow.up.forward.square", pointSize: 10, weight: .semibold,
                                   size: FXPageControl.buttonSize)
    let more = ToolbarControlButton(symbol: "chevron.down", pointSize: 9, weight: .semibold,
                                    size: FXPageControl.buttonSize)
    private let effect: UUID
    /// Nil where no page can open, as in a preview.
    private let pages: FXPageModel?
    private let willEdit: () -> Void
    private let changed: (String) -> Void
    private var failures: AnyCancellable?
    private static let buttonSize = NSSize(width: 20, height: FXLook.controlHeight)
    override var isFlipped: Bool { true }

    /// `willEdit` runs before a control takes the keyboard. `changed` gets a whole address, or an
    /// empty one.
    init(address: String, effect: UUID, pages: FXPageModel?, willEdit: @escaping () -> Void = {},
         changed: @escaping (String) -> Void) {
        self.address = address
        self.effect = effect
        self.pages = pages
        self.willEdit = willEdit
        self.changed = changed
        var set: (String) -> Void = { _ in }
        field = FXTextField(text: address, willEdit: willEdit, changed: { set($0) })
        super.init(frame: .zero)
        set = { [weak self] in self?.set($0) }
        field.maxLength = FXParameter.maxAddressLength
        field.accept = FXWebPage.address(from:)
        field.display = FXWebPage.shown
        field.textField.placeholderString = "Address or HTML file"
        field.toolTip = "Click to type a web address, or the path of an HTML file"
        for button in [use, reload, more] {
            button.cornerRadius = 4
            button.restingTint = Self.tint
        }
        reload.onPress = { [weak self] in
            guard let self else { return }
            self.pages?.reload(self.effect)
        }
        use.onPress = { [weak self] in
            guard let self, let pages, let page = pages.livePage(of: self.effect) else { return }
            pages.openLivePage(page)
        }
        more.toolTip = "Take a page from the Web Browser, or an HTML file"
        more.onPress = { [weak self] in
            guard let self else { return }
            more.popUp(makeMenu(), at: NSPoint(x: 0, y: more.bounds.maxY + 3))
        }
        [field, use, reload, more].forEach(addSubview)
        failures = pages?.changes.sink { [weak self] in self?.showState() }
        showState()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let size = Self.buttonSize
        more.frame = NSRect(origin: NSPoint(x: bounds.width - size.width, y: 0), size: size)
        reload.frame = NSRect(origin: NSPoint(x: more.frame.minX - 2 - size.width, y: 0), size: size)
        use.frame = NSRect(origin: NSPoint(x: reload.frame.minX - 2 - size.width, y: 0), size: size)
        field.frame = NSRect(x: 0, y: 0, width: max(0, use.frame.minX - 4), height: bounds.height)
    }

    /// Shows an address set elsewhere, such as by a preset, without sending it back.
    func show(_ address: String) {
        self.address = address
        field.show(address)
        showState()
    }

    private func set(_ address: String) {
        guard address != self.address else { return }
        changed(address)
        show(address)
    }

    private static let tint = NSColor.white.withAlphaComponent(0.6)

    /// What went wrong with the page shows on the button that tries again.
    private func showState() {
        let failure = pages?.failure(of: effect)
        reload.isEnabled = pages != nil && !address.isEmpty
        use.isEnabled = pages?.livePage(of: effect) != nil
        use.toolTip = use.isEnabled || address.isEmpty ? "Click and type on the page, in the Web Browser"
            : "The page opens with its deck, or with Master Output"
        reload.restingTint = failure == nil ? Self.tint : .systemOrange
        reload.toolTip = failure.map { "The page does not show: \($0)\nClick to try again." } ?? "Load the page again"
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let tabs = pages?.openTabs() ?? []
        if !tabs.isEmpty {
            menu.addItem(.sectionHeader(title: "Open Tabs"))
            for tab in tabs {
                let item = DeckClosureMenuItem(title: tab.title.isEmpty ? FXWebPage.shown(tab.address) : tab.title) {
                    [weak self] in self?.set(tab.address)
                }
                if !tab.title.isEmpty { item.subtitle = String(FXWebPage.shown(tab.address).prefix(60)) }
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        menu.addItem(DeckClosureMenuItem(title: "Choose HTML File…") { [weak self] in self?.chooseFile() })
        return menu
    }

    private func chooseFile() {
        willEdit()
        let url = URL(string: address)
        let folder = url?.isFileURL == true ? url?.deletingLastPathComponent() : nil
        if let file = FilePanels.chooseHTMLFile(startingIn: folder) { set(file.absoluteString) }
    }
}

/// The size of an effect's page: the usual ones, and any other in two fields.
final class FXPageSizeControl: NSView {
    private(set) var size: SIMD2<Float>
    let popup = NSPopUpButton.effects(pullsDown: false)
    let fields: [FXTextField]
    private let cross = NSTextField(labelWithString: "×")
    private let changed: (SIMD2<Float>) -> Void
    static let sizes: [SIMD2<Float>] = [
        SIMD2(1920, 1080), SIMD2(1280, 720), SIMD2(800, 600), SIMD2(1080, 1920), SIMD2(480, 720)
    ]
    override var isFlipped: Bool { true }

    init(size: SIMD2<Float>, willEdit: @escaping () -> Void = {}, changed: @escaping (SIMD2<Float>) -> Void) {
        self.size = size
        self.changed = changed
        var set: (Int, String) -> Void = { _, _ in }
        fields = (0..<2).map { side in
            FXTextField(text: Self.text(size[side]), willEdit: willEdit, changed: { set(side, $0) })
        }
        super.init(frame: .zero)
        set = { [weak self] side, text in
            guard let self, let value = Float(text) else { return }
            var next = self.size
            next[side] = value
            self.set(next)
        }
        for (field, name) in zip(fields, ["width", "height"]) {
            field.accept = Self.side
            field.textField.alignment = .right
            field.textField.font = FXLook.readoutFont
            field.toolTip = "The page's \(name), from \(FXWebPage.sides.lowerBound) to \(FXWebPage.sides.upperBound)"
        }
        fields[0].next = fields[1]
        fields[1].previous = fields[0]
        popup.addItems(withTitles: Self.sizes.map { "\(Self.text($0.x)) × \(Self.text($0.y))" } + ["Custom"])
        popup.toolTip = "The browser window the page is laid out for"
        popup.target = self
        popup.action = #selector(pick)
        cross.font = FXLook.labelFont
        cross.textColor = .white.withAlphaComponent(0.45)
        ([popup, cross] + fields).forEach(addSubview)
        select()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// A typed width or height as it is set: a whole number in the range a page can have.
    static func side(_ typed: String) -> String? {
        guard let value = Double(typed.trimmingCharacters(in: .whitespaces)), value.isFinite else { return nil }
        let sides = FXWebPage.sides
        return String(Int(min(max(value, Double(sides.lowerBound)), Double(sides.upperBound)).rounded()))
    }

    private static func text(_ side: Float) -> String { String(Int(side)) }

    override func layout() {
        super.layout()
        popup.frame = NSRect(x: 0, y: 0, width: 112, height: bounds.height)
        fields[0].frame = NSRect(x: 117, y: 0, width: 44, height: bounds.height)
        cross.frame = NSRect(x: 163, y: 2, width: 12, height: 14)
        fields[1].frame = NSRect(x: 176, y: 0, width: 44, height: bounds.height)
    }

    /// Shows a size set elsewhere, such as by a preset, without sending it back.
    func show(_ size: SIMD2<Float>) {
        guard size != self.size else { return }
        self.size = size
        for (side, field) in fields.enumerated() { field.show(Self.text(size[side])) }
        select()
    }

    private func select() {
        popup.selectItem(at: Self.sizes.firstIndex(of: size) ?? Self.sizes.count)
    }

    private func set(_ size: SIMD2<Float>) {
        guard size != self.size else { return }
        show(size)
        changed(size)
    }

    @objc private func pick() {
        let index = popup.indexOfSelectedItem
        if Self.sizes.indices.contains(index) { set(Self.sizes[index]) } else { fields[0].beginEditing() }
    }
}

/// Places a page in the picture: a box as large as the page shows there. It moves with a drag and
/// stops at the middle and the edges, and its corners change the page's size.
final class FXPlacePad: FXPointPad {
    override class var size: NSSize { NSSize(width: 224, height: 126) }
    /// Corners at the picture's edge reach over it.
    override class var margin: CGFloat { 7 }
    override class var divisions: Int { 2 }

    /// The page's size, and how large it shows: at 1 it just fits in the picture.
    private(set) var page: SIMD2<Float>
    private(set) var scale: Float
    private let scales: ClosedRange<Float>
    private let scaled: (Float) -> Void
    /// How near the middle or an edge a drag stops there, in parts of the picture.
    static let snapDistance: Float = 0.018

    private enum Drag {
        case move(from: SIMD2<Float>, point: SIMD2<Float>)
        /// From a corner in this direction, by how much more than what the pointer's place makes.
        case scale(direction: SIMD2<Float>, more: Float)
    }
    private var drag: Drag?
    /// Under mapping or automation markers, which cover the pad and not what reaches over its edge.
    var isCovered = false {
        didSet { if isCovered != oldValue { needsDisplay = true } }
    }

    init(point: SIMD2<Float>, page: SIMD2<Float>, scale: Float, scales: ClosedRange<Float>,
         scaled: @escaping (Float) -> Void, changed: @escaping (SIMD2<Float>) -> Void) {
        self.page = page
        self.scale = scale
        self.scales = scales
        self.scaled = scaled
        super.init(point: point, changed: changed)
        // Corners outside of the picture would show on the controls around the pad.
        clipsToBounds = true
        toolTip = "Drag to move the page, or a corner to change its size"
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(page: SIMD2<Float>, scale: Float) {
        guard page != self.page || scale != self.scale else { return }
        self.page = page
        self.scale = scale
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    /// The box's width and height at Size 100%, in parts of the picture, which this pad takes as 16:9.
    private var fit: SIMD2<Float> {
        let picture = SIMD2<Float>(16, 9)
        let sides = page / picture
        return sides / max(sides.x, sides.y)
    }

    var box: SIMD2<Float> { fit * scale }

    /// The box in the view, whole pixels so its lines stay sharp.
    private var boxRect: NSRect {
        let pad = padRect, box = self.box
        let left = ((CGFloat(point.x - box.x / 2)) * pad.width).rounded()
        let top = ((CGFloat(point.y - box.y / 2)) * pad.height).rounded()
        let size = NSSize(width: max(3, (CGFloat(box.x) * pad.width).rounded()),
                          height: max(3, (CGFloat(box.y) * pad.height).rounded()))
        return NSRect(origin: NSPoint(x: pad.minX + left, y: pad.minY + top), size: size)
    }

    /// The box's outline with its corners. Where the box reaches over the picture on both sides it
    /// runs along the picture's edges, or no corner of a large page could be reached.
    private var outline: NSRect {
        var rect = boxRect
        let pad = padRect
        if rect.minX < pad.minX, rect.maxX > pad.maxX { (rect.origin.x, rect.size.width) = (pad.minX, pad.width) }
        if rect.minY < pad.minY, rect.maxY > pad.maxY { (rect.origin.y, rect.size.height) = (pad.minY, pad.height) }
        return rect
    }

    private struct Corner {
        let point: NSPoint
        let position: NSCursor.FrameResizePosition
        /// From the box's middle.
        let direction: SIMD2<Float>

        func handle(reach: CGFloat) -> NSRect {
            NSRect(x: point.x - reach, y: point.y - reach, width: reach * 2, height: reach * 2)
        }
    }

    private var corners: [Corner] {
        let rect = outline
        return [Corner(point: NSPoint(x: rect.minX, y: rect.minY), position: .topLeft, direction: SIMD2(-1, -1)),
                Corner(point: NSPoint(x: rect.maxX, y: rect.minY), position: .topRight, direction: SIMD2(1, -1)),
                Corner(point: NSPoint(x: rect.minX, y: rect.maxY), position: .bottomLeft, direction: SIMD2(-1, 1)),
                Corner(point: NSPoint(x: rect.maxX, y: rect.maxY), position: .bottomRight, direction: SIMD2(1, 1))]
    }

    /// The part of the box that always moves it: a small one is not all corners.
    private var grip: NSRect {
        let box = outline
        return box.insetBy(dx: min(6, box.width / 4), dy: min(6, box.height / 4))
    }

    /// The corner at a point in the view.
    private func corner(at pointer: NSPoint) -> Corner? {
        guard !grip.contains(pointer) else { return nil }
        func distance(_ corner: Corner) -> CGFloat { hypot(corner.point.x - pointer.x, corner.point.y - pointer.y) }
        // The handles of a small box lie over each other.
        return corners.filter { $0.handle(reach: 7).contains(pointer) }.min { distance($0) < distance($1) }
    }

    // MARK: Drawing

    override func drawPoint() {
        let rect = boxRect
        NSColor.systemCyan.withAlphaComponent(0.16).setFill()
        rect.fill()
        NSColor.systemCyan.setStroke()
        NSBezierPath(rect: outline.insetBy(dx: 0.5, dy: 0.5)).stroke()
        guard box.x > 0.24, box.y > 0.12 else { return }
        let text = NSAttributedString(string: "\(Int(page.x)) × \(Int(page.y))", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.75)
        ])
        let size = text.size()
        text.draw(at: NSPoint(x: round(rect.midX - size.width / 2), y: round(rect.midY - size.height / 2)))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !isCovered else { return }
        for corner in corners {
            let handle = corner.handle(reach: 3)
            NSColor.white.setFill()
            handle.fill()
            NSColor.systemCyan.setStroke()
            NSBezierPath(rect: handle.insetBy(dx: 0.5, dy: 0.5)).stroke()
        }
    }

    override func resetCursorRects() {
        addCursorRect(padRect, cursor: .openHand)
        // A corner of a large page can be outside of the pad, where AppKit takes none.
        for corner in corners {
            let handle = corner.handle(reach: 7).intersection(bounds)
            if !handle.isEmpty { addCursorRect(handle, cursor: .frameResize(position: corner.position, directions: .all)) }
        }
        let grip = self.grip.intersection(bounds)
        if !grip.isEmpty { addCursorRect(grip, cursor: .openHand) }
    }

    // MARK: Dragging

    /// Where the pointer is in the picture, which may be outside of it.
    private func place(of event: NSEvent) -> SIMD2<Float> {
        let point = convert(event.locationInWindow, from: nil), pad = padRect
        return SIMD2(Float((point.x - pad.minX) / pad.width), Float((point.y - pad.minY) / pad.height))
    }

    /// The Size with which the corner in a direction comes nearest to a place, the middle where it is
    /// now. So a drag along any side counts, also along the long one of a page that is a mere strip.
    private func scale(at place: SIMD2<Float>, direction: SIMD2<Float>) -> Float {
        let pad = SIMD2(Float(padRect.width), Float(padRect.height))
        let corner = fit / 2 * direction * pad, reach = (place - point) * pad
        return (reach * corner).sum() / (corner * corner).sum()
    }

    override func mouseDown(with event: NSEvent) {
        let pointer = place(of: event)
        if let corner = corner(at: convert(event.locationInWindow, from: nil)) {
            // Not all of a corner's area is right on it, and a large page's corner is farther out.
            let more = scale - scale(at: pointer, direction: corner.direction)
            drag = .scale(direction: corner.direction, more: more)
        } else {
            drag = .move(from: pointer, point: point)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let pointer = place(of: event)
        switch drag {
        case .move(let from, let start):
            let box = self.box
            let moved = start + pointer - from
            move(to: SIMD2(Self.snapped(moved.x, side: box.x), Self.snapped(moved.y, side: box.y)))
        case .scale(let direction, let more):
            // The middle stays.
            var next = scale(at: pointer, direction: direction) + more
            if abs(next - 1) < Self.snapDistance { next = 1 }
            next = min(max(next, scales.lowerBound), scales.upperBound)
            guard next != scale else { return }
            show(page: page, scale: next)
            scaled(next)
        case nil:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        drag = nil
        window?.invalidateCursorRects(for: self)
    }

    /// In the middle, or with an edge of the page at the picture's, where it is near that.
    static func snapped(_ value: Float, side: Float) -> Float {
        for stop in [0.5, side / 2, 1 - side / 2] where (0...1).contains(stop) && abs(value - stop) < snapDistance {
            return stop
        }
        return min(max(value, 0), 1)
    }
}

/// CSS added to an effect's page: a button that unfolds a field for it underneath.
final class FXCSSControl: NSView, NSTextViewDelegate {
    private(set) var css: String
    let button = RoundedControlButton(frame: .zero)
    let editor = FXCSSEditor()
    private let scroll = FXCSSScrollView()
    private let changed: (String) -> Void
    /// Unfolds or folds the field.
    var toggle: () -> Void = {}
    static let editorHeight: CGFloat = 62
    static let gap: CGFloat = 5
    override var isFlipped: Bool { true }

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            scroll.isHidden = !isOpen
            needsDisplay = true
            showButton()
            if !isOpen { editor.endEditing() }
        }
    }

    /// `willEdit` runs before the field takes the keyboard.
    init(css: String, willEdit: @escaping () -> Void = {}, changed: @escaping (String) -> Void) {
        self.css = css
        self.changed = changed
        super.init(frame: .zero)
        button.cornerRadius = 4
        button.bordersInside = true
        button.borderWidth = 0
        button.borderColor = .clear
        button.toolTip = "Add CSS to the page"
        button.onPress = { [weak self] in self?.toggle() }
        showButton()
        editor.willEdit = willEdit
        editor.string = css
        editor.delegate = self
        scroll.documentView = editor
        scroll.isHidden = true
        addSubview(button)
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func showButton() {
        button.setText(isOpen ? "Done" : "Edit…", font: .systemFont(ofSize: 10, weight: .medium), color: .white.withAlphaComponent(0.88))
    }

    override func layout() {
        super.layout()
        button.frame = NSRect(x: 0, y: 0, width: 52, height: FXLook.controlHeight)
        scroll.frame = NSRect(x: 0, y: FXLook.controlHeight + Self.gap, width: bounds.width, height: Self.editorHeight)
        editor.minSize = scroll.contentSize
        editor.setFrameSize(NSSize(width: scroll.contentSize.width, height: max(editor.frame.height, scroll.contentSize.height)))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isOpen else { return }
        NSColor.white.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: scroll.frame, xRadius: 4, yRadius: 4).fill()
    }

    /// Shows CSS set elsewhere, such as by a preset, without sending it back.
    func show(_ css: String) {
        guard css != self.css else { return }
        self.css = css
        editor.string = css
        editor.undoManager?.removeAllActions(withTarget: editor.textStorage as Any)
    }

    func textDidChange(_ notification: Notification) {
        // Letters an input method is still composing are not CSS yet.
        guard !editor.hasMarkedText() else { return }
        let next = String(editor.string.prefix(FXParameter.maxCSSLength))
        guard next != css else { return }
        css = next
        changed(next)
    }
}

/// Scrolls the list around it while its text fits.
private final class FXCSSScrollView: NSScrollView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
    }

    required init?(coder: NSCoder) { fatalError() }

    override func scrollWheel(with event: NSEvent) {
        if let documentView, documentView.frame.height > contentSize.height { return super.scrollWheel(with: event) }
        nextResponder?.scrollWheel(with: event)
    }
}

/// Holds the keyboard, which the mapped keys need, only from a click on it to Esc or a click elsewhere.
final class FXCSSEditor: NSTextView {
    var willEdit: () -> Void = {}
    private var takesKeyboard = false
    /// Sees clicks on the window's other controls, which leave the focus where it is.
    private var clicks: Any?

    convenience init() {
        self.init(frame: .zero)
        let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        self.font = font
        textColor = .white.withAlphaComponent(0.88)
        insertionPointColor = .white
        drawsBackground = false
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        // CSS as it is typed.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        inlinePredictionType = .no
        textContainerInset = NSSize(width: 1, height: 5)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textContainer?.widthTracksTextView = true
    }

    override var acceptsFirstResponder: Bool { takesKeyboard }

    override func mouseDown(with event: NSEvent) {
        beginEditing()
        super.mouseDown(with: event)
    }

    func beginEditing() {
        guard let window, window.firstResponder !== self else { return }
        willEdit()
        takesKeyboard = true
        guard window.makeFirstResponder(self) else { return }
        clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] event in
            if let self, event.window === self.window, let area = self.enclosingScrollView,
               !area.bounds.contains(area.convert(event.locationInWindow, from: nil)) { self.endEditing() }
            return event
        }
    }

    func endEditing() {
        if let window, window.firstResponder === self { window.makeFirstResponder(nil) }
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        takesKeyboard = false
        if let clicks { NSEvent.removeMonitor(clicks) }
        clicks = nil
        needsDisplay = true
        return true
    }

    /// A row can go while its CSS is edited, as when a mapped button loads a preset.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { endEditing() }
    }

    override func cancelOperation(_ sender: Any?) { endEditing() }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let font else { return }
        let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height)
        ("p { font-size: 40px; }" as NSString).draw(at: origin, withAttributes: [
            .font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.25)
        ])
    }
}
