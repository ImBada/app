import AppKit

extension FXControl {
    /// "X" or "Y" for a point's axis.
    var axisName: String? {
        if case .axis(_, let axis) = self { return axis.rawValue.uppercased() }
        return nil
    }
}

/// In automation mode (#130), covers a control a beat automation can move, like an input
/// mapping marker in cyan: the automation's shape and period when it has one, otherwise
/// empty. A click opens its settings.
final class FXAutomationMarker: RoundedControlButton {
    let control: FXControl
    /// "Deck 1 · Blur · Radius", for the tooltip.
    private let controlTitle: String
    var automation: FXAutomation? {
        didSet { if automation != oldValue { refresh() } }
    }

    init(control: FXControl, title: String) {
        self.control = control
        controlTitle = title
        super.init(frame: .zero)
        bordersInside = true
        cornerRadius = 4
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hoverDidChange() { refresh() }

    private var isSet: Bool { automation?.isOn == true }

    private static func fill(_ fraction: CGFloat) -> NSColor {
        FXLook.background.blended(withFraction: fraction, of: .systemCyan) ?? .systemCyan
    }

    private func refresh() {
        fillColor = Self.fill(isSet ? (isHovering ? 0.3 : 0.22) : (isHovering ? 0.15 : 0.07))
        borderColor = .systemCyan.withAlphaComponent(isSet ? 0.75 : 0.4)
        borderWidth = 1
        let help = isSet
            ? "\(controlTitle)\nMoves: \(automation!.shortTitle) · Depth \(Int((automation!.depth * 100).rounded()))%\nClick to change"
            : "Click to make \(controlTitle) move with the beat"
        if toolTip != help { toolTip = help }
        needsDisplay = true
    }

    /// The axis on the left, the shape and period on the right; stacked in a point pad's tall halves.
    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        if bounds.height >= 40 {
            drawStacked()
            return
        }
        let shape = shapeRect.insetBy(dx: 6, dy: 0)
        var left = shape.minX
        if let axis = control.axisName {
            let text = NSAttributedString(string: axis, attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .bold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.9),
            ])
            let size = text.size()
            let x = isSet && bounds.width >= 40 ? shape.minX : shapeRect.midX - size.width / 2
            text.draw(at: NSPoint(x: round(x), y: round(bounds.midY - size.height / 2)))
            left = x + size.width + 6
        }
        guard isSet, let automation, bounds.width >= 40 else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byTruncatingTail
        let font = NSFont.systemFont(ofSize: 9, weight: .semibold)
        let height = ceil(font.ascender - font.descender)
        (automation.shortTitle as NSString).draw(
            with: NSRect(x: left, y: round(bounds.midY - height / 2), width: max(0, shape.maxX - left), height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: NSColor(white: 0.95, alpha: 1), .paragraphStyle: style]
        )
    }

    /// The axis, then the shape and the period on lines of their own, centered.
    private func drawStacked() {
        var lines: [(String, NSFont, CGFloat)] = []
        if let axis = control.axisName { lines.append((axis, .systemFont(ofSize: 9, weight: .bold), 0.9)) }
        if isSet, let automation {
            lines.append((automation.shape.title, .systemFont(ofSize: 9, weight: .semibold), 0.95))
            lines.append((FXAutomation.everyTitle(automation.every), .systemFont(ofSize: 9), 0.6))
        }
        let texts = lines.map { text, font, alpha in
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(alpha)])
        }
        let gap: CGFloat = 2
        let heights = texts.map { ceil($0.size().height) }
        let total = heights.reduce(0, +) + gap * CGFloat(max(0, texts.count - 1))
        // Top down, whichever way the view is flipped.
        var top = bounds.midY + (isFlipped ? -total / 2 : total / 2)
        for (text, height) in zip(texts, heights) {
            let width = min(text.size().width, bounds.width - 8)
            let y = isFlipped ? top : top - height
            text.draw(with: NSRect(x: round(bounds.midX - width / 2), y: round(y), width: width, height: height),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            top += isFlipped ? height + gap : -(height + gap)
        }
    }
}

/// A shape's outline, as the popover's tiles draw it: a few periods across `rect`.
enum FXAutomationGlyph {
    static func path(_ shape: FXAutomation.Shape?, in rect: NSRect, flipped: Bool) -> NSBezierPath {
        func y(_ level: CGFloat) -> CGFloat {
            let normalized = shape?.isUpward == true ? level : (level + 1) / 2
            return flipped ? rect.maxY - rect.height * normalized : rect.minY + rect.height * normalized
        }
        let path = NSBezierPath()
        guard let shape else {
            path.move(to: NSPoint(x: rect.minX, y: rect.midY))
            path.line(to: NSPoint(x: rect.maxX, y: rect.midY))
            path.setLineDash([2, 3], count: 2, phase: 0)
            return path
        }
        let periods = 3.0
        let samples = 90
        var previousPeriod: Int64?
        for index in 0...samples {
            let position = Double(index) / Double(samples) * periods
            let period = Int64(min(position, periods - 0.0001))
            let phase = min(position - Double(period), 0.9999)
            let level = CGFloat(shape.level(phase: phase, period: period, seed: 7))
            let point = NSPoint(x: rect.minX + rect.width * CGFloat(position / periods), y: y(level))
            if index == 0 {
                path.move(to: point)
            } else {
                if let previousPeriod, previousPeriod != period {
                    // A jump at the period's start draws as a straight edge.
                    let start = CGFloat(shape.level(phase: 0, period: period, seed: 7))
                    path.line(to: NSPoint(x: point.x, y: path.currentPoint.y))
                    path.line(to: NSPoint(x: point.x, y: y(start)))
                }
                path.line(to: point)
            }
            previousPeriod = period
        }
        return path
    }
}

/// One of the popover's shape choices: its outline over its name.
private final class FXShapeTile: RoundedControlButton {
    let shape: FXAutomation.Shape?
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }

    init(shape: FXAutomation.Shape?) {
        self.shape = shape
        super.init(frame: .zero)
        bordersInside = true
        cornerRadius = 5
        toolTip = shape.map(Self.help) ?? "Stop moving; the settings are kept"
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func help(_ shape: FXAutomation.Shape) -> String {
        switch shape {
        case .pulse: return "Jumps up on the beat and falls back"
        case .wave: return "Swings smoothly around the set value, highest on the beat"
        case .ramp: return "Rises over each period and drops back on the next"
        case .gate: return "Up for the first half of each period, down for the second"
        case .random: return "Jumps to a new value each period"
        }
    }

    override func hoverDidChange() { refresh() }

    private func refresh() {
        fillColor = isSelected ? .systemCyan.withAlphaComponent(0.22)
            : .white.withAlphaComponent(isHovering ? 0.1 : 0.06)
        borderColor = isSelected ? .systemCyan.withAlphaComponent(0.65) : .clear
        borderWidth = isSelected ? 1 : 0
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        let color = isSelected ? NSColor(srgbRed: 0.85, green: 0.95, blue: 1, alpha: 1) : .white.withAlphaComponent(0.75)
        // Buttons draw top down.
        let glyph = NSRect(x: bounds.midX - 17, y: 6, width: 34, height: 12)
        let path = FXAutomationGlyph.path(shape, in: glyph, flipped: isFlipped)
        path.lineWidth = 1.3
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
        let text = NSAttributedString(string: shape?.title ?? "Off", attributes: [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .medium), .foregroundColor: color,
        ])
        let size = text.size()
        text.draw(at: NSPoint(x: round(bounds.midX - size.width / 2), y: round(bounds.maxY - size.height - 4)))
    }
}

/// The period choices side by side, one selected.
private final class FXEverySegments: NSView {
    var selected: Int? { didSet { if selected != oldValue { needsDisplay = true } } }
    var isEnabled = true { didSet { if isEnabled != oldValue { needsDisplay = true } } }
    var changed: (Int) -> Void = { _ in }
    private let titles = FXAutomation.everyChoices.map(FXAutomation.everyTitle)

    private var widths: [CGFloat] {
        let font = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        let natural = titles.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) + 12 }
        let extra = max(0, bounds.width - natural.reduce(0, +)) / CGFloat(titles.count)
        return natural.map { $0 + extra }
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
        NSColor.white.withAlphaComponent(0.06).setFill()
        shape.fill()
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        var x = bounds.minX
        let alpha: CGFloat = isEnabled ? 1 : 0.4
        for (index, (title, width)) in zip(titles, widths).enumerated() {
            let rect = NSRect(x: x, y: bounds.minY, width: width, height: bounds.height)
            let isSelected = index == selected
            if isSelected {
                NSColor.systemCyan.withAlphaComponent(0.28 * alpha).setFill()
                rect.fill()
            }
            let color = isSelected ? NSColor(srgbRed: 0.85, green: 0.95, blue: 1, alpha: alpha)
                : .white.withAlphaComponent(0.65 * alpha)
            let text = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .medium), .foregroundColor: color,
            ])
            let size = text.size()
            text.draw(at: NSPoint(x: round(rect.midX - size.width / 2), y: round(rect.midY - size.height / 2)))
            x += width
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let x = convert(event.locationInWindow, from: nil).x
        var edge = bounds.minX
        for (index, width) in widths.enumerated() {
            edge += width
            if x < edge {
                selected = index
                changed(index)
                return
            }
        }
    }
}

/// A control's automation settings (#130): shape, period and depth. Every change applies at
/// once. It reads the chain each time it changes, so a mapping or another window's edit shows.
final class FXAutomationPopover: NSViewController {
    static let width: CGFloat = 236

    private let model: EffectsViewModel
    let effectID: UUID
    let control: FXControl
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    private let tiles: [FXShapeTile]
    private let every = FXEverySegments()
    private let everyLabel = NSTextField(labelWithString: "Every")
    private let depthLabel = NSTextField(labelWithString: "Depth")
    private let depth: FXSlider

    /// `target` names the control: "Radius" with "Deck 1 · Blur" beside it.
    init(model: EffectsViewModel, effect: UUID, control: FXControl, target: FXMappingTarget) {
        self.model = model
        effectID = effect
        self.control = control
        titleLabel = NSTextField(labelWithString: target.controlTitle)
        detailLabel = NSTextField(labelWithString: "\(target.scope.title) · \(target.effectTitle)")
        tiles = FXAutomation.Shape.allCases.map(FXShapeTile.init) + [FXShapeTile(shape: nil)]
        var change: (Float) -> Void = { _ in }
        depth = FXSlider(range: 0...1, value: 0.5, format: .percent, readoutWidth: 32) { change($0) }
        super.init(nibName: nil, bundle: nil)
        change = { [weak self] value in self?.edit { $0?.depth = value } }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let view = FlippedView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 172))
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.92)
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 10)
        detailLabel.textColor = .white.withAlphaComponent(0.45)
        detailLabel.alignment = .right
        detailLabel.lineBreakMode = .byTruncatingHead
        for label in [everyLabel, depthLabel] {
            label.font = .systemFont(ofSize: 10)
            label.textColor = .white.withAlphaComponent(0.5)
        }
        let inset: CGFloat = 8
        let width = Self.width - inset * 2
        titleLabel.frame = NSRect(x: inset, y: 9, width: width * 0.45, height: 15)
        detailLabel.frame = NSRect(x: inset + width * 0.45, y: 10, width: width * 0.55, height: 14)
        let gap: CGFloat = 5
        let tileWidth = (width - gap * 2) / 3
        let tileHeight: CGFloat = 36
        for (index, tile) in tiles.enumerated() {
            tile.frame = NSRect(x: inset + CGFloat(index % 3) * (tileWidth + gap),
                                y: 32 + CGFloat(index / 3) * (tileHeight + gap), width: tileWidth, height: tileHeight)
            let shape = tile.shape
            tile.onPress = { [weak self] in self?.pick(shape) }
        }
        let everyY = 32 + tileHeight * 2 + gap + 10
        everyLabel.frame = NSRect(x: inset, y: everyY + 2, width: 38, height: 14)
        every.frame = NSRect(x: inset + 40, y: everyY, width: width - 40, height: 18)
        every.changed = { [weak self] index in self?.edit { $0?.every = FXAutomation.everyChoices[index] } }
        let depthY = everyY + 18 + 8
        depthLabel.frame = NSRect(x: inset, y: depthY + 2, width: 38, height: 14)
        depth.frame = NSRect(x: inset + 40, y: depthY, width: width - 40, height: 18)
        depth.toolTip = "How much of the control's range it moves through"
        view.frame.size.height = depthY + 18 + 10
        ([titleLabel, detailLabel, everyLabel, every, depthLabel, depth] + tiles).forEach(view.addSubview)
        self.view = view
        preferredContentSize = view.frame.size
        refresh()
    }

    /// Shows the chain's automation for the control.
    func refresh() {
        let automation = model.automation(effectID, control)
        let shape = automation.flatMap { $0.isOn ? $0.shape : nil }
        for tile in tiles { tile.isSelected = tile.shape == shape }
        every.isEnabled = automation != nil
        every.selected = automation?.everyIndex
        depth.show(automation?.depth ?? 0.5)
        depth.alphaValue = automation == nil ? 0.4 : 1
        depth.slider.isEnabled = automation != nil
    }

    /// A shape turns the automation on, starting it at a Pulse's defaults if there was none.
    private func pick(_ shape: FXAutomation.Shape?) {
        edit(creating: shape != nil) { automation in
            if let shape {
                automation?.shape = shape
                automation?.isOn = true
            } else {
                automation?.isOn = false
            }
        }
    }

    private func edit(creating: Bool = false, _ change: (inout FXAutomation?) -> Void) {
        model.setAutomation(effectID, control) { automation in
            if automation == nil {
                guard creating else { return }
                automation = FXAutomation(shape: .pulse)
            }
            change(&automation)
        }
        refresh()
    }
}

/// A plain view that lays out top down.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
