import AppKit

/// Closure-backed menu item scoped to Layers menus, avoiding cross-dependency on Deck views.
final class LayerClosureMenuItem: NSMenuItem {
    private let performAction: () -> Void

    init(title: String, action: @escaping () -> Void) {
        self.performAction = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func invoke() {
        performAction()
    }
}

/// Segmented `OFF | ● ON` switch for Layers Mode in the titlebar header.
final class LayersModeSwitch: NSView {
    var isOn = false { didSet { if isOn != oldValue { refresh() } } }
    var onToggle: (Bool) -> Void = { _ in }

    private let offButton = RoundedControlButton(frame: .zero)
    private let onButton = RoundedControlButton(frame: .zero)

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for btn in [offButton, onButton] {
            btn.cornerRadius = 4
            btn.bordersInside = true
            btn.borderWidth = 0
            addSubview(btn)
        }
        offButton.onPress = { [weak self] in self?.onToggle(false) }
        onButton.onPress = { [weak self] in self?.onToggle(true) }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.white.withAlphaComponent(0.04).setFill()
        shape.fill()
        NSColor.white.withAlphaComponent(0.08).setStroke()
        shape.stroke()
    }

    override func layout() {
        super.layout()
        let h = bounds.height - 4
        let half = floor((bounds.width - 6) / 2)
        offButton.frame = NSRect(x: 2, y: 2, width: half, height: h)
        onButton.frame = NSRect(x: offButton.frame.maxX + 2, y: 2, width: bounds.width - offButton.frame.maxX - 4, height: h)
    }

    private func refresh() {
        offButton.fillColor = isOn ? .clear : .white.withAlphaComponent(0.13)
        offButton.setText(
            "OFF",
            font: .systemFont(ofSize: 10, weight: .semibold),
            color: .white.withAlphaComponent(isOn ? 0.45 : 0.92)
        )

        onButton.fillColor = isOn ? .systemCyan.withAlphaComponent(0.18) : .clear
        let text = NSMutableAttributedString()
        if isOn {
            text.append(NSAttributedString(string: "●", attributes: [
                .font: NSFont.systemFont(ofSize: 7),
                .foregroundColor: NSColor.systemCyan,
                .baselineOffset: 1.0,
            ]))
            text.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 5)]))
        }
        text.append(NSAttributedString(string: "ON", attributes: [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: isOn ? NSColor.systemCyan : .white.withAlphaComponent(0.45),
        ]))
        onButton.attributedTitle = text
    }
}

/// Compact orange/cyan "A·B" badge drawn for the A-B Mix layer.
final class ABBadgeView: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        let gradient = NSGradient(
            starting: NSColor.systemOrange.withAlphaComponent(0.18),
            ending: NSColor.systemCyan.withAlphaComponent(0.18)
        )
        gradient?.draw(in: shape, angle: 0)
        NSColor.white.withAlphaComponent(0.14).setStroke()
        shape.lineWidth = 1
        shape.stroke()

        let font = NSFont.monospacedSystemFont(ofSize: 9, weight: .bold)
        let text = NSMutableAttributedString()
        text.append(NSAttributedString(string: "A", attributes: [.font: font, .foregroundColor: NSColor.systemOrange]))
        text.append(NSAttributedString(string: "·", attributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.35)]))
        text.append(NSAttributedString(string: "B", attributes: [.font: font, .foregroundColor: NSColor.systemCyan]))
        let size = text.size()
        let origin = NSPoint(x: round((bounds.width - size.width) / 2), y: round((bounds.height - size.height) / 2))
        text.draw(at: origin)
    }
}

/// Compact rounded pill badge (group child count or custom deck tag) centered by actual glyph ink bounds.
final class LayerPillBadgeView: NSView {
    private static let font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
    private var text = ""
    private var textColor: NSColor = .white
    private var fillColor: NSColor = .clear

    override var isFlipped: Bool { true }

    var preferredWidth: CGFloat {
        let size = (text as NSString).size(withAttributes: [.font: Self.font])
        return max(15, ceil(size.width) + 7)
    }

    func configure(text: String, textColor: NSColor, fillColor: NSColor) {
        if self.text == text && self.textColor == textColor && self.fillColor == fillColor { return }
        self.text = text
        self.textColor = textColor
        self.fillColor = fillColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 3.5, yRadius: 3.5)
        fillColor.setFill()
        path.fill()

        guard !text.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let attributed = NSAttributedString(
            string: text,
            attributes: [.font: Self.font, .foregroundColor: textColor]
        )
        let line = CTLineCreateWithAttributedString(attributed)
        // Center by actual glyph ink bounds so digits (no descenders) sit dead-center.
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let scale = window?.backingScaleFactor ?? 2
        let tx = (((bounds.width - ink.width) / 2 - ink.minX) * scale).rounded() / scale
        let ty = (((bounds.height - ink.height) / 2 - ink.minY) * scale).rounded() / scale

        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: tx, y: ty)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

/// Compact swatch button toggling a layer's alpha treatment between Transparent (checkerboard)
/// and Black (solid black square).
final class AlphaModeSwatchButton: RoundedControlButton {
    var alphaMode: MasterLayerAlphaMode = .transparent {
        didSet {
            if alphaMode != oldValue {
                refreshAppearance()
                needsDisplay = true
            }
        }
    }
    var isDimmed = false {
        didSet {
            if isDimmed != oldValue { needsDisplay = true }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cornerRadius = 4
        bordersInside = true
        borderWidth = 1
        refreshAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hoverDidChange() {
        refreshAppearance()
        needsDisplay = true
    }

    private func refreshAppearance() {
        fillColor = .white.withAlphaComponent(isHovering ? 0.12 : 0.05)
        borderColor = .white.withAlphaComponent(isHovering ? 0.28 : (alphaMode == .black ? 0.22 : 0.12))
        toolTip = alphaMode == .transparent
            ? "Alpha: Transparent — Click to fill transparent areas with Black"
            : "Alpha: Black — Click to keep transparent areas Transparent"
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let swatchSize: CGFloat = 10
        let swatch = NSRect(
            x: round((bounds.width - swatchSize) / 2),
            y: round((bounds.height - swatchSize) / 2),
            width: swatchSize,
            height: swatchSize
        )
        let opacity: CGFloat = isDimmed ? 0.45 : 1.0
        let clipPath = NSBezierPath(roundedRect: swatch, xRadius: 2, yRadius: 2)

        NSGraphicsContext.saveGraphicsState()
        clipPath.addClip()
        switch alphaMode {
        case .transparent:
            // 4x4 checkerboard (2.5pt = 5px cells on 2x Retina)
            let light = NSColor(white: 0.78, alpha: opacity)
            let dark = NSColor(white: 0.34, alpha: opacity)
            let cell: CGFloat = 2.5
            for row in 0..<4 {
                for col in 0..<4 {
                    ((row + col).isMultiple(of: 2) ? light : dark).setFill()
                    NSRect(
                        x: swatch.minX + CGFloat(col) * cell,
                        y: swatch.minY + CGFloat(row) * cell,
                        width: cell,
                        height: cell
                    ).fill()
                }
            }
        case .black:
            NSColor(white: 0.0, alpha: opacity).setFill()
            swatch.fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        let strokePath = NSBezierPath(roundedRect: swatch.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2)
        strokePath.lineWidth = 1
        NSColor.white.withAlphaComponent((alphaMode == .black ? 0.42 : 0.22) * opacity).setStroke()
        strokePath.stroke()
    }
}

/// Compact scrubbable fill-bar pill for layer opacity (0%–100%).
/// Click/drag horizontally to adjust, double-click to reset to 100%, scroll wheel to nudge.
final class CompactOpacityPill: NSView {
    private(set) var value: Float = 1.0
    var isDimmed = false {
        didSet { if isDimmed != oldValue { needsDisplay = true } }
    }
    var onChange: (Float) -> Void = { _ in }

    private var isHovering = false
    private var isDragging = false
    private var hoverArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    func show(_ newValue: Float) {
        let clamped = min(max(newValue, 0), 1)
        if abs(clamped - value) > 0.0001 {
            value = clamped
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            apply(1.0)
            return
        }
        isDragging = true
        update(from: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        update(from: event)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX
            : event.scrollingDeltaY
        guard delta != 0 else { return }
        let step: Float = event.modifierFlags.contains(.shift) ? 0.01 : 0.02
        let change = Float(delta > 0 ? 1 : -1) * step
        apply(value + change)
    }

    private func update(from event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        let width = max(1, bounds.width)
        var pct = Float(x / width)
        if x <= 2 { pct = 0 }
        else if x >= width - 2 { pct = 1 }
        apply(pct)
    }

    private func apply(_ newValue: Float) {
        let clamped = min(max(newValue, 0), 1)
        value = clamped
        needsDisplay = true
        onChange(clamped)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        let bgPath = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        NSColor.white.withAlphaComponent(isHovering || isDragging ? 0.09 : 0.05).setFill()
        bgPath.fill()

        let fillW = round(rect.width * CGFloat(value))
        if fillW > 0 {
            NSGraphicsContext.saveGraphicsState()
            bgPath.addClip()
            let fillColor: NSColor = isDimmed
                ? .white.withAlphaComponent(0.14)
                : .systemCyan.withAlphaComponent(isDragging ? 0.34 : 0.24)
            fillColor.setFill()
            NSRect(x: 0, y: 0, width: fillW, height: rect.height).fill()
            if fillW < rect.width {
                let edgeColor: NSColor = isDimmed
                    ? .white.withAlphaComponent(0.28)
                    : .systemCyan.withAlphaComponent(0.8)
                edgeColor.setFill()
                NSRect(x: max(0, fillW - 1.5), y: 0, width: 1.5, height: rect.height).fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        let borderPath = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        borderPath.lineWidth = 1
        let borderColor: NSColor = isDragging
            ? .systemCyan.withAlphaComponent(0.65)
            : .white.withAlphaComponent(isHovering ? 0.22 : 0.12)
        borderColor.setStroke()
        borderPath.stroke()

        let text = "\(Int((value * 100).rounded()))%"
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        let color: NSColor = .white.withAlphaComponent(isDimmed ? 0.40 : 0.90)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attrs)
        let origin = NSPoint(x: round((rect.width - size.width) / 2), y: round((rect.height - size.height) / 2))
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }
}
