import AppKit

/// Continuous controls update their own readout. The window never rebuilds a
/// row or moves the scroll position in response to a slider or pad drag.
final class FXSlider: NSView {
    let slider = NSSlider()
    private let readout = NSTextField(labelWithString: "")
    private let format: FXParameter.ValueFormat
    private let changed: (Float) -> Void

    init(range: ClosedRange<Float>, value: Float, format: FXParameter.ValueFormat = .decimal,
         changed: @escaping (Float) -> Void) {
        self.format = format
        self.changed = changed
        super.init(frame: .zero)
        slider.cell = FXSliderCell()
        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        slider.floatValue = value
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(slide)
        readout.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        readout.textColor = .white.withAlphaComponent(0.8)
        readout.alignment = .right
        addSubview(slider)
        addSubview(readout)
        updateText()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        // Room for "100%", and for "-10.0%" with one decimal.
        let width: CGFloat = switch format {
        case .percent: 39
        case .finePercent: 44
        default: 64
        }
        slider.frame = NSRect(x: 0, y: 1, width: bounds.width - width, height: 22)
        readout.frame = NSRect(x: bounds.width - width, y: 4, width: width, height: 16)
    }

    private func updateText() {
        readout.stringValue = format.text(slider.floatValue)
    }

    @objc private func slide() {
        if format == .integer { slider.floatValue = slider.floatValue.rounded() }
        updateText()
        changed(slider.floatValue)
    }
}

private final class FXSliderCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let knob = knobRect(flipped: flipped)
        let bar = NSRect(x: rect.minX + knob.width / 2, y: floor(rect.midY) - 2,
                         width: rect.width - knob.width, height: 4)
        NSColor.white.withAlphaComponent(0.15).setFill()
        bar.fill()
        NSColor.systemCyan.setFill()
        NSRect(x: bar.minX, y: bar.minY, width: knob.midX - bar.minX, height: 4).fill()
    }

    override func drawKnob(_ rect: NSRect) {
        NSColor.white.setFill()
        NSRect(x: round(rect.midX) - 3, y: round(rect.midY) - 7, width: 6, height: 14).fill()
    }
}

final class FXPointPad: NSView {
    var point: SIMD2<Float> { didSet { needsDisplay = true } }
    private let changed: (SIMD2<Float>) -> Void
    override var isFlipped: Bool { true }

    init(point: SIMD2<Float>, changed: @escaping (SIMD2<Float>) -> Void) {
        self.point = point
        self.changed = changed
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill()
        bounds.fill()
        NSColor.white.withAlphaComponent(0.09).setFill()
        for n in 1...3 {
            NSRect(x: round(bounds.width * CGFloat(n) / 4), y: 0, width: 1, height: bounds.height).fill()
            NSRect(x: 0, y: round(bounds.height * CGFloat(n) / 4), width: bounds.width, height: 1).fill()
        }
        let x = round(CGFloat(point.x) * (bounds.width - 1))
        let y = round(CGFloat(point.y) * (bounds.height - 1))
        NSColor.systemCyan.withAlphaComponent(0.7).setFill()
        NSRect(x: x, y: 0, width: 1, height: bounds.height).fill()
        NSRect(x: 0, y: y, width: bounds.width, height: 1).fill()
        NSColor.systemCyan.setFill()
        NSBezierPath(ovalIn: NSRect(x: x - 4, y: y - 4, width: 9, height: 9)).fill()
    }

    override func mouseDown(with event: NSEvent) { mouseDragged(with: event) }
    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        point = SIMD2(Float(min(1, max(0, p.x / bounds.width))), Float(min(1, max(0, p.y / bounds.height))))
        changed(point)
    }
}

final class FXParameterView: NSView {
    private let label: NSTextField
    let control: NSView
    private let coordinates = NSTextField(labelWithString: "")
    private let change: (FXValue) -> Void
    var height: CGFloat { control is FXPointPad ? 116 : 34 }

    init(parameter: FXParameter, effect: FXInstance, model: EffectsViewModel) {
        let id = effect.id
        let key = parameter.id
        let send: (FXValue) -> Void = { value in
            model.update(id) { $0.parameters[key] = value }
        }
        change = send
        label = NSTextField(labelWithString: parameter.displayName)
        let value = parameter.uniform(effect.parameters[key])
        switch parameter.kind {
        case .slider(let range, _):
            control = FXSlider(range: range, value: value.x, format: parameter.format) { send(.slider($0)) }
        case .toggle:
            let button = NSButton(checkboxWithTitle: "", target: nil, action: #selector(toggle(_:)))
            button.state = value.x == 0 ? .off : .on
            control = button
        case .dropdown(let options, _):
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.controlSize = .small
            popup.addItems(withTitles: options)
            popup.selectItem(at: Int(value.x))
            popup.action = #selector(pick(_:))
            control = popup
        case .color:
            let well = NSColorWell()
            well.colorWellStyle = .minimal
            well.color = NSColor(srgbRed: CGFloat(value.x), green: CGFloat(value.y),
                                 blue: CGFloat(value.z), alpha: CGFloat(value.w))
            well.action = #selector(tint(_:))
            control = well
        case .point:
            let readout = coordinates
            func show(_ point: SIMD2<Float>) {
                readout.stringValue = String(format: "X  %.2f\nY  %.2f", point.x, point.y)
            }
            let point = SIMD2(value.x, value.y)
            show(point)
            control = FXPointPad(point: point) {
                show($0)
                send(.point($0))
            }
        }
        super.init(frame: .zero)
        if let control = control as? NSControl { control.target = self }
        label.font = .systemFont(ofSize: 12)
        label.textColor = .white.withAlphaComponent(0.75)
        coordinates.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        coordinates.textColor = .secondaryLabelColor
        coordinates.maximumNumberOfLines = 2
        addSubview(label)
        addSubview(control)
        addSubview(coordinates)
        let reset = NSMenu()
        reset.addItem(DeckClosureMenuItem(title: "Reset \(parameter.displayName)") { model.reset(id, parameter: key) })
        menu = reset
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    // Route a secondary click on any control, including a popup or color well,
    // to this row's reset menu without replacing the control's own menu.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if let event = NSApp.currentEvent, event.type == .rightMouseDown ||
            (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) { return self }
        return hit
    }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 0, y: 9, width: 108, height: 18)
        let available = bounds.width - 116
        let width: CGFloat
        switch control {
        case is FXSlider: width = available
        case is NSPopUpButton: width = 154
        case is NSButton: width = 22
        case is FXPointPad:
            control.frame = NSRect(x: 116, y: 6, width: available - 80, height: height - 12)
            coordinates.frame = NSRect(x: bounds.width - 64, y: 9, width: 64, height: 36)
            return
        default: width = 50
        }
        control.frame = NSRect(x: 116, y: 5, width: width, height: 24)
    }

    @objc private func toggle(_ button: NSButton) { change(.toggle(button.state == .on)) }
    @objc private func pick(_ popup: NSPopUpButton) {
        if let title = popup.titleOfSelectedItem { change(.dropdown(title)) }
    }
    @objc private func tint(_ well: NSColorWell) {
        guard let c = well.color.usingColorSpace(.sRGB) else { return }
        change(.color(SIMD4(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent), Float(c.alphaComponent))))
    }
}
