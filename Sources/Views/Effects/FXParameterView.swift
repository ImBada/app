import AppKit
import Combine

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

    /// Shows a value set elsewhere, such as by a mapping, without sending it back.
    func show(_ value: Float) {
        guard slider.floatValue != value else { return }
        slider.floatValue = value
        updateText()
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
    let parameter: FXParameter
    private let label: NSTextField
    let control: NSView
    private let coordinates = NSTextField(labelWithString: "")
    private let change: (FXValue) -> Void
    /// In input mapping mode: the control, or each axis of a point.
    private(set) var markers: [FXMappingMarker] = []
    private let target: (FXControl) -> FXMappingTarget
    var height: CGFloat { control is FXPointPad ? 116 : 34 }

    init(parameter: FXParameter, effect: FXInstance, model: EffectsViewModel,
         target: @escaping (FXControl) -> FXMappingTarget) {
        let id = effect.id
        let key = parameter.id
        self.parameter = parameter
        self.target = target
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
            let point = SIMD2(value.x, value.y)
            Self.show(point, in: readout)
            control = FXPointPad(point: point) {
                Self.show($0, in: readout)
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

    private static func show(_ point: SIMD2<Float>, in readout: NSTextField) {
        readout.stringValue = String(format: "X  %.2f\nY  %.2f", point.x, point.y)
    }

    /// Shows values set elsewhere, such as by a mapping, without sending them back.
    func show(_ effect: FXInstance) {
        let value = parameter.uniform(effect.parameters[parameter.id])
        switch control {
        case let slider as FXSlider:
            slider.show(value.x)
        case let pad as FXPointPad:
            let point = SIMD2(value.x, value.y)
            guard pad.point != point else { return }
            pad.point = point
            Self.show(point, in: coordinates)
        case let popup as NSPopUpButton:
            if popup.indexOfSelectedItem != Int(value.x) { popup.selectItem(at: Int(value.x)) }
        case let well as NSColorWell:
            let color = NSColor(srgbRed: CGFloat(value.x), green: CGFloat(value.y), blue: CGFloat(value.z), alpha: CGFloat(value.w))
            if well.color != color { well.color = color }
        case let button as NSButton:
            let state: NSControl.StateValue = value.x == 0 ? .off : .on
            if button.state != state { button.state = state }
        default:
            return
        }
    }

    /// Covers the control with mapping markers in input mapping mode. Colors are not mappable.
    func showMapping(_ midi: MIDIViewModel) {
        guard midi.isMappingMode else {
            markers.forEach { $0.isHidden = true }
            return
        }
        if markers.isEmpty {
            switch parameter.kind {
            case .slider, .toggle, .dropdown:
                markers = [FXMappingMarker(target: target(.parameter(parameter.id)), midi: midi)]
            case .point:
                markers = FXAxis.allCases.map {
                    FXMappingMarker(target: target(.axis(parameter.id, $0)), midi: midi,
                                    label: $0.rawValue.uppercased())
                }
            case .color:
                return
            }
            markers.forEach(addSubview)
            needsLayout = true
        }
        for marker in markers {
            marker.isHidden = false
            marker.refresh()
        }
    }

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
            // X on the left half, Y on the right.
            let pad = control.frame
            let half = floor(pad.width / 2)
            let halves = [NSRect(x: pad.minX, y: pad.minY, width: half - 1, height: pad.height),
                          NSRect(x: pad.minX + half + 1, y: pad.minY, width: pad.width - half - 1, height: pad.height)]
            for (marker, rect) in zip(markers, halves) { marker.frame = rect }
            return
        default: width = 50
        }
        control.frame = NSRect(x: 116, y: 5, width: width, height: 24)
        markers.first?.frame = control.frame.insetBy(dx: -2, dy: 0)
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

/// In input mapping mode, covers one effect control: a click picks it for the
/// next MIDI, OSC or key input. Colored like the deck's mappable buttons.
final class FXMappingMarker: RoundedControlButton {
    let mappingTarget: FXMappingTarget
    private let midi: MIDIViewModel
    private let label: String

    init(target: FXMappingTarget, midi: MIDIViewModel, label: String = "") {
        mappingTarget = target
        self.midi = midi
        self.label = label
        super.init(frame: .zero)
        bordersInside = true
        cornerRadius = 2
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func pressed() {
        midi.selectEffectForMapping(mappingTarget)
        refresh()
    }

    override func hoverDidChange() { refresh() }

    func refresh() {
        let store = midi.store
        let isPending = store.pendingEffect == mappingTarget
        let mapping = store.displayString(for: mappingTarget)
        if isPending {
            fillColor = .systemOrange.withAlphaComponent(0.3)
            borderColor = .systemOrange
        } else if mapping != nil {
            fillColor = .systemGreen.withAlphaComponent(isHovering ? 0.25 : 0.12)
            borderColor = .systemGreen.withAlphaComponent(0.6)
        } else {
            fillColor = .systemOrange.withAlphaComponent(isHovering ? 0.15 : 0.08)
            borderColor = .systemOrange.withAlphaComponent(0.4)
        }
        borderWidth = isPending ? 2 : 1
        // Wide markers name their input; narrow ones leave it to the tooltip.
        let detail = bounds.width >= 80 ? (isPending ? "Waiting for input…" : mapping ?? "") : ""
        let text = [label, detail].filter { !$0.isEmpty }.joined(separator: "  ")
        setText(text, font: .systemFont(ofSize: 10, weight: .bold), color: .white.withAlphaComponent(0.9))
        let waiting: String
        let inputs: String
        switch mappingTarget.role {
        case .range?:
            waiting = "Move a MIDI knob or fader, or an OSC control, to assign..."
            inputs = "MIDI/OSC"
        case .choice?:
            waiting = "Move a knob, or press a button or key, to assign... A knob picks by position; "
                + "for a CC or OSC button, choose Step in Settings › Mapping › FX."
            inputs = "MIDI/OSC/Key"
        case .onOff?, nil:
            waiting = "Press a MIDI button, OSC control, or keyboard key to assign..."
            inputs = "MIDI/OSC/Key"
        }
        let help = isPending
            ? waiting
            : "Click to assign \(inputs) → \(mappingTarget.title)" + (mapping.map { "\nAssigned: \($0)" } ?? "")
        if toolTip != help { toolTip = help }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { refresh() }
    }
}

extension MIDIViewModel {
    /// Like `mappingChanges`, for effect mappings. Sends before the value is stored.
    var effectMappingChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany(
            store.$effectMappings.map { _ in () }.eraseToAnyPublisher(),
            store.$presetMappings.map { _ in () }.eraseToAnyPublisher(),
            store.$isMappingMode.map { _ in () }.eraseToAnyPublisher(),
            store.$pendingEffect.map { _ in () }.eraseToAnyPublisher(),
            store.$pendingPreset.map { _ in () }.eraseToAnyPublisher()
        )
        .eraseToAnyPublisher()
    }
}
