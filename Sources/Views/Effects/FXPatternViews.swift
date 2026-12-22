import AppKit

/// The 16 cells of a pattern (#241) in groups of four, a bar at a step of one beat. A click
/// turns a cell on or off, and a drag goes on painting what the first cell became. A white
/// outline shows the cell playing now.
final class FXPatternGrid: NSView {
    static let height: CGFloat = 38
    private static let cellHeight: CGFloat = 22
    private static let gap: CGFloat = 3
    /// More room between the groups.
    private static let groupGap: CGFloat = 4

    var pattern: FXPattern? { didSet { if pattern != oldValue { needsDisplay = true } } }
    private(set) var playing: Int?
    /// A cell and what it becomes.
    var paint: (Int, Bool) -> Void = { _, _ in }
    /// What a drag paints, and the last cell it reached.
    private var stroke: (isLit: Bool, cell: Int)?

    override var isFlipped: Bool { true }

    func showPlaying(_ cell: Int) {
        guard cell != playing else { return }
        let last = playing
        playing = cell
        for changed in [last, cell].compactMap({ $0 }) { setNeedsDisplay(rect(of: changed).insetBy(dx: -2, dy: -2)) }
    }

    private var cellWidth: CGFloat {
        (bounds.width - Self.gap * 15 - Self.groupGap * 3) / CGFloat(FXPattern.cellCount)
    }

    func rect(of cell: Int) -> NSRect {
        let x = CGFloat(cell) * (cellWidth + Self.gap) + CGFloat(cell / 4) * Self.groupGap
        return NSRect(x: x, y: 2, width: cellWidth, height: Self.cellHeight)
    }

    /// The cell at or nearest `x`, so a drag past an end keeps its last cell.
    private func cell(at x: CGFloat) -> Int {
        (0..<FXPattern.cellCount - 1).first { x < (rect(of: $0).maxX + rect(of: $0 + 1).minX) / 2 } ?? FXPattern.cellCount - 1
    }

    override func draw(_ dirtyRect: NSRect) {
        let isOn = pattern?.isOn == true
        for cell in 0..<FXPattern.cellCount {
            let rect = rect(of: cell)
            let isLit = pattern?.isLit(cell) == true
            (isLit ? NSColor.systemCyan.withAlphaComponent(isOn ? 0.65 : 0.25) : .white.withAlphaComponent(0.09)).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
            if cell == playing {
                let outline = NSBezierPath(roundedRect: rect.insetBy(dx: -1, dy: -1), xRadius: 4, yRadius: 4)
                outline.lineWidth = 1.5
                NSColor.white.setStroke()
                outline.stroke()
            }
            if cell.isMultiple(of: 4) {
                NSAttributedString(string: "\(cell / 4 + 1)", attributes: [
                    .font: NSFont.systemFont(ofSize: 8.5), .foregroundColor: NSColor.white.withAlphaComponent(0.35),
                ]).draw(at: NSPoint(x: rect.minX, y: rect.maxY + 3))
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let cell = cell(at: convert(event.locationInWindow, from: nil).x)
        let isLit = pattern?.isLit(cell) != true
        stroke = (isLit, cell)
        paint(cell, isLit)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let stroke else { return }
        let cell = cell(at: convert(event.locationInWindow, from: nil).x)
        guard cell != stroke.cell else { return }
        // A fast drag can pass over cells between two events.
        for passed in stride(from: stroke.cell, through: cell, by: cell > stroke.cell ? 1 : -1).dropFirst() {
            paint(passed, stroke.isLit)
        }
        self.stroke?.cell = cell
    }

    override func mouseUp(with event: NSEvent) { stroke = nil }
}

/// A switch's or dropdown's pattern settings (#241): the cells or the order, and the step.
/// The window starts a pattern before it opens one for a control without (`openAutomation`), so
/// the control moves at once; Remove ends it. Every change applies at once, and turns on a
/// pattern that OSC turned off.
final class FXPatternPopover: NSViewController, FXAutomationSettings {
    static let width: CGFloat = 300

    private let model: EffectsViewModel
    let effectID: UUID
    let control: FXControl
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    /// The cells of a switch, or the orders of a dropdown.
    let grid: FXPatternGrid?
    let orders: FXAutomationSegments?
    private let stepLabel: NSTextField
    let steps = FXAutomationSegments(FXPattern.stepChoices.map(FXAutomation.everyTitle))
    let clear = FXPatternPopover.action("Clear", help: "Turn every cell off")
    let invert = FXPatternPopover.action("Invert", help: "Swap lit and dark cells")
    let remove = FXPatternPopover.action("Remove", help: "Stop moving and forget the pattern",
                                         color: NSColor(srgbRed: 1, green: 0.47, blue: 0.47, alpha: 0.9))
    /// After Remove, for the window to close it.
    var removed: () -> Void = {}
    var isLive: Bool { grid != nil }

    init(model: EffectsViewModel, effect: UUID, control: FXControl, target: FXMappingTarget) {
        self.model = model
        effectID = effect
        self.control = control
        let isDropdown = if case .options = target.definition?.defaultPattern(control)?.kind { true } else { false }
        // "Blur On/Off" with "Deck 1", or "Invert" with "Deck 1 · Luma Key".
        titleLabel = NSTextField(labelWithString: control == .on ? "\(target.effectTitle) On/Off" : target.controlTitle)
        detailLabel = NSTextField(labelWithString: control == .on ? target.scope.title
            : "\(target.scope.title) · \(target.effectTitle)")
        grid = isDropdown ? nil : FXPatternGrid()
        orders = isDropdown ? FXAutomationSegments(FXPattern.Order.allCases.map(\.title)) : nil
        stepLabel = NSTextField(labelWithString: isDropdown ? "Every" : "Step")
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func action(_ title: String, help: String, color: NSColor = .white.withAlphaComponent(0.65))
        -> RoundedControlButton {
        let button = RoundedControlButton(frame: .zero)
        button.fillColor = .clear
        button.borderColor = .clear
        button.borderWidth = 0
        button.bordersInside = true
        button.setText(title, font: .systemFont(ofSize: 10), color: color)
        button.toolTip = help
        return button
    }

    override func loadView() {
        let view = FXAutomationLook.FlippedView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 0))
        let inset: CGFloat = 10
        let width = Self.width - inset * 2
        FXAutomationLook.placeHeader(titleLabel, detailLabel, inset: inset, width: width)
        FXAutomationLook.styleSettingLabels([stepLabel])
        var y: CGFloat = 32
        if let grid {
            grid.frame = NSRect(x: inset, y: y, width: width, height: FXPatternGrid.height)
            grid.paint = { [weak self] cell, isLit in self?.edit { $0.setLit(cell, isLit) } }
            view.addSubview(grid)
            y = grid.frame.maxY + 8
        }
        stepLabel.frame = NSRect(x: inset, y: y + 2, width: 38, height: 14)
        steps.frame = NSRect(x: inset + 40, y: y, width: 160, height: 18)
        steps.toolTip = grid == nil ? "How often the option changes" : "How long a cell lasts, in beats"
        steps.changed = { [weak self] index in self?.edit { $0.step = FXPattern.stepChoices[index] } }
        y += 18 + 8
        if let orders {
            orders.frame = NSRect(x: inset + 40, y: y, width: 160, height: 18)
            orders.toolTip = "The next option in turn, or any other one"
            orders.changed = { [weak self] index in self?.edit { $0.kind = .options(FXPattern.Order.allCases[index]) } }
            view.addSubview(orders)
            y += 18 + 8
        }
        let line = NSView(frame: NSRect(x: inset, y: y, width: width, height: 1))
        line.wantsLayer = true
        line.layer?.backgroundColor = FXLook.hairline.cgColor
        y += 5
        clear.frame = NSRect(x: inset - 6, y: y, width: 42, height: 20)
        invert.frame = NSRect(x: clear.frame.maxX, y: y, width: 44, height: 20)
        remove.frame = NSRect(x: inset + width + 6 - 54, y: y, width: 54, height: 20)
        clear.onPress = { [weak self] in self?.edit { $0.cells = 0 } }
        invert.onPress = { [weak self] in self?.edit { $0.cells = ~$0.cells } }
        remove.onPress = { [weak self] in
            guard let self else { return }
            // Closed first, so nothing refreshes a popover without a pattern.
            self.removed()
            self.model.setPattern(self.effectID, self.control) { $0 = nil }
        }
        if grid != nil { [clear, invert].forEach(view.addSubview) }
        view.frame.size.height = y + 20 + 6
        [titleLabel, detailLabel, stepLabel, steps, line, remove].forEach(view.addSubview)
        self.view = view
        preferredContentSize = view.frame.size
        refresh()
    }

    /// Shows the chain's pattern for the control, dimmed while it is off.
    func refresh() {
        let pattern = model.pattern(effectID, control)
        grid?.pattern = pattern
        steps.selected = pattern?.stepIndex
        if case .options(let order) = pattern?.kind { orders?.selected = FXPattern.Order.allCases.firstIndex(of: order) }
        view.alphaValue = pattern?.isOn == true ? 1 : 0.6
    }

    func showNow(beats: Double, sound: AudioReading?) {
        guard let grid, let step = grid.pattern?.step else { return }
        grid.showPlaying(FXPattern.cellIndex(atBeats: beats, step: step))
    }

    private func edit(_ change: (inout FXPattern) -> Void) {
        model.setPattern(effectID, control) { pattern in
            guard var next = pattern else { return }
            change(&next)
            next.isOn = true
            pattern = next
        }
        refresh()
    }
}
