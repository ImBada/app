import AppKit
import Combine

/// The Effects window's look: compact rows in the Playlist's manner, with the
/// deck's colors, small labels and fixed-width numbers.
enum FXLook {
    /// The deck window's (`DeckWindowRootView.background`).
    static let background = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1)
    /// An effect's own line, collapsed or not.
    static let rowHeight: CGFloat = 28
    /// On/Off, Mix, blend and dropdowns in a row.
    static let controlHeight: CGFloat = 18
    /// Where an effect's name and its parameters start.
    static let indent: CGFloat = 33
    static let padding: CGFloat = 8
    /// Every other row, as in the Playlist.
    static let stripe = NSColor.white.withAlphaComponent(0.03)
    static let parameterBackground = NSColor.black.withAlphaComponent(0.24)
    static let hairline = NSColor.white.withAlphaComponent(0.06)
    static let readoutFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    static let readoutColor = NSColor.white.withAlphaComponent(0.75)
    static let labelFont = NSFont.systemFont(ofSize: 11)
    static let labelColor = NSColor.white.withAlphaComponent(0.6)
    /// A parameter's label column, then its control.
    static let labelWidth: CGFloat = 78
    static let controlX: CGFloat = 86
    /// Room for "-10.0%" and "30.0 Hz", the same in every parameter so sliders line up.
    static let parameterReadoutWidth: CGFloat = 42
    /// Room for "100%": a label wider than its frame draws past it, outside a mapping marker.
    static let mixReadoutWidth: CGFloat = 34
}

/// A popup drawn as the window's other controls: a dark rounded fill, the title
/// and a small chevron. A pull-down shows its first item as its title.
final class FXPopUpCell: NSPopUpButtonCell {
    var titleFont = NSFont.systemFont(ofSize: 10, weight: .medium) {
        didSet { if titleFont != oldValue { controlView?.needsDisplay = true } }
    }
    /// Set on every value a mapping shows: it redraws only when it changes.
    var titleColor = NSColor.white.withAlphaComponent(0.88) {
        didSet { if titleColor != oldValue { controlView?.needsDisplay = true } }
    }
    var radius: CGFloat = 4

    /// The text shown in the button.
    var shownTitle: String {
        pullsDown ? (numberOfItems > 0 ? itemTitle(at: 0) : "") : (titleOfSelectedItem ?? "")
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let alpha: CGFloat = isEnabled ? 1 : 0.5
        let fill = NSColor.white.withAlphaComponent((isHighlighted ? 0.12 : 0.06) * alpha)
        fill.setFill()
        NSBezierPath(roundedRect: cellFrame, xRadius: radius, yRadius: radius).fill()
        let arrowWidth: CGFloat = 10
        let arrow = NSRect(x: cellFrame.maxX - 5 - arrowWidth, y: cellFrame.minY, width: arrowWidth, height: cellFrame.height)
        let scale = controlView.window?.backingScaleFactor ?? 2
        MainActor.assumeIsolated {
            SymbolImageCache.draw(pullsDown ? "chevron.down" : "chevron.up.chevron.down",
                                  pointSize: pullsDown ? 8 : 7, weight: .semibold,
                                  color: .white.withAlphaComponent(0.55 * alpha), centeredIn: arrow, scale: scale)
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: titleFont, .foregroundColor: titleColor.withAlphaComponent(titleColor.alphaComponent * alpha),
            .paragraphStyle: style,
        ]
        let height = ceil(titleFont.ascender - titleFont.descender)
        let inset = min(8, cellFrame.height / 2.5)
        let rect = NSRect(x: cellFrame.minX + inset, y: cellFrame.midY - height / 2,
                          width: max(0, arrow.minX - 3 - cellFrame.minX - inset), height: height)
        (shownTitle as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                      attributes: attributes)
    }
}

extension NSPopUpButton {
    /// A popup with the Effects window's look.
    static func effects(pullsDown: Bool, font: NSFont = .systemFont(ofSize: 10, weight: .medium)) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: pullsDown)
        let cell = FXPopUpCell(textCell: "", pullsDown: pullsDown)
        cell.titleFont = font
        popup.cell = cell
        // The menu that opens reads at the usual size.
        popup.font = .systemFont(ofSize: 12)
        popup.focusRingType = .none
        popup.refusesFirstResponder = true
        return popup
    }

    var effectsCell: FXPopUpCell? { cell as? FXPopUpCell }
}

/// Continuous controls update their own readout. The window never rebuilds a
/// row or moves the scroll position in response to a slider or pad drag.
final class FXSlider: NSView {
    let slider = NSSlider()
    private let readout = NSTextField(labelWithString: "")
    private let format: FXParameter.ValueFormat
    private let readoutWidth: CGFloat
    private let changed: (Float) -> Void

    /// A gray fill, for an effect that is off.
    var isDimmed = false {
        didSet {
            guard isDimmed != oldValue else { return }
            (slider.cell as? FXSliderCell)?.isDimmed = isDimmed
            slider.needsDisplay = true
        }
    }

    init(range: ClosedRange<Float>, value: Float, format: FXParameter.ValueFormat = .decimal,
         readoutWidth: CGFloat = FXLook.parameterReadoutWidth, changed: @escaping (Float) -> Void) {
        self.format = format
        self.readoutWidth = readoutWidth
        self.changed = changed
        super.init(frame: .zero)
        slider.cell = FXSliderCell()
        slider.controlSize = .small
        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        slider.floatValue = value
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(slide)
        readout.font = FXLook.readoutFont
        readout.textColor = FXLook.readoutColor
        readout.alignment = .right
        addSubview(slider)
        addSubview(readout)
        updateText()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        slider.frame = NSRect(x: 0, y: round((bounds.height - 16) / 2), width: bounds.width - readoutWidth - 2, height: 16)
        readout.frame = NSRect(x: bounds.width - readoutWidth, y: round((bounds.height - 14) / 2), width: readoutWidth, height: 14)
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
    var isDimmed = false

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let knob = knobRect(flipped: flipped)
        let bar = NSRect(x: rect.minX + knob.width / 2 - 3, y: floor(rect.midY) - 1,
                         width: rect.width - knob.width + 6, height: 2)
        NSColor.white.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
        (isDimmed ? NSColor.white.withAlphaComponent(0.32) : .systemCyan).setFill()
        NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: max(0, knob.midX - bar.minX), height: 2),
                     xRadius: 1, yRadius: 1).fill()
    }

    override func drawKnob(_ rect: NSRect) {
        let knob = NSRect(x: round(rect.midX) - 3, y: round(rect.midY) - 6, width: 6, height: 12)
        NSColor.black.withAlphaComponent(0.35).setFill()
        NSBezierPath(roundedRect: knob.insetBy(dx: -0.5, dy: -0.5), xRadius: 2, yRadius: 2).fill()
        NSColor(white: 0.95, alpha: 1).setFill()
        NSBezierPath(roundedRect: knob, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

/// A 16:9 pad, the shape of the picture it moves things in.
final class FXPointPad: NSView {
    static let size = NSSize(width: 112, height: 63)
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
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        NSColor.black.withAlphaComponent(0.4).setFill()
        shape.fill()
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        NSColor.white.withAlphaComponent(0.06).setFill()
        for n in 1...3 {
            NSRect(x: round(bounds.width * CGFloat(n) / 4), y: 0, width: 1, height: bounds.height).fill()
            NSRect(x: 0, y: round(bounds.height * CGFloat(n) / 4), width: bounds.width, height: 1).fill()
        }
        let x = round(CGFloat(point.x) * (bounds.width - 1))
        let y = round(CGFloat(point.y) * (bounds.height - 1))
        NSColor.systemCyan.withAlphaComponent(0.55).setFill()
        NSRect(x: x, y: 0, width: 1, height: bounds.height).fill()
        NSRect(x: 0, y: y, width: bounds.width, height: 1).fill()
        NSColor.systemCyan.setFill()
        NSBezierPath(ovalIn: NSRect(x: x - 3, y: y - 3, width: 7, height: 7)).fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(0.1).setStroke()
        shape.stroke()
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
    /// A point's coordinates or a color's hex value.
    private let readout = NSTextField(labelWithString: "")
    private let change: (FXValue) -> Void
    /// In input mapping mode: the control, or each axis of a point.
    private(set) var markers: [FXMappingMarker] = []
    private let target: (FXControl) -> FXMappingTarget
    var height: CGFloat { control is FXPointPad ? FXPointPad.size.height + 9 : 24 }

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
            button.controlSize = .small
            button.state = value.x == 0 ? .off : .on
            control = button
        case .dropdown(let options, _):
            let popup = NSPopUpButton.effects(pullsDown: false)
            popup.addItems(withTitles: options)
            popup.selectItem(at: Int(value.x))
            popup.action = #selector(pick(_:))
            control = popup
        case .color:
            let well = NSColorWell()
            well.colorWellStyle = .minimal
            well.color = Self.color(value)
            well.action = #selector(tint(_:))
            control = well
        case .point:
            let readout = self.readout
            let point = SIMD2(value.x, value.y)
            Self.show(point, in: readout)
            control = FXPointPad(point: point) {
                Self.show($0, in: readout)
                send(.point($0))
            }
        }
        super.init(frame: .zero)
        if let control = control as? NSControl { control.target = self }
        label.font = FXLook.labelFont
        label.textColor = FXLook.labelColor
        label.lineBreakMode = .byTruncatingTail
        readout.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        readout.textColor = FXLook.labelColor
        readout.maximumNumberOfLines = 2
        if case .color = parameter.kind { readout.stringValue = Self.hex(value) }
        addSubview(label)
        addSubview(control)
        addSubview(readout)
        let reset = NSMenu()
        reset.addItem(DeckClosureMenuItem(title: "Reset \(parameter.displayName)") { model.reset(id, parameter: key) })
        menu = reset
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    private static func show(_ point: SIMD2<Float>, in readout: NSTextField) {
        readout.stringValue = String(format: "X  %.2f\nY  %.2f", point.x, point.y)
    }

    private static func color(_ value: SIMD4<Float>) -> NSColor {
        NSColor(srgbRed: CGFloat(value.x), green: CGFloat(value.y), blue: CGFloat(value.z), alpha: CGFloat(value.w))
    }

    private static func hex(_ value: SIMD4<Float>) -> String {
        func byte(_ v: Float) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(value.x), byte(value.y), byte(value.z))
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
            Self.show(point, in: readout)
        case let popup as NSPopUpButton:
            if popup.indexOfSelectedItem != Int(value.x) { popup.selectItem(at: Int(value.x)) }
        case let well as NSColorWell:
            let color = Self.color(value)
            if well.color != color {
                well.color = color
                readout.stringValue = Self.hex(value)
            }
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
        let x = FXLook.controlX
        label.frame = NSRect(x: 0, y: 5, width: FXLook.labelWidth, height: 14)
        switch control {
        case is FXSlider:
            control.frame = NSRect(x: x, y: 3, width: bounds.width - x, height: 18)
            markers.first?.frame = control.frame
        case is NSPopUpButton:
            control.frame = NSRect(x: x, y: 3, width: 120, height: FXLook.controlHeight)
            markers.first?.frame = control.frame
        case is NSColorWell:
            control.frame = NSRect(x: x, y: 4, width: 36, height: 16)
            readout.frame = NSRect(x: x + 44, y: 5, width: 70, height: 14)
        case is FXPointPad:
            let pad = NSRect(origin: NSPoint(x: x, y: 4), size: FXPointPad.size)
            control.frame = pad
            readout.frame = NSRect(x: pad.maxX + 8, y: 4, width: 64, height: 30)
            // X on the left half, Y on the right.
            let half = floor(pad.width / 2)
            let halves = [NSRect(x: pad.minX, y: pad.minY, width: half - 1, height: pad.height),
                          NSRect(x: pad.minX + half + 1, y: pad.minY, width: pad.width - half - 1, height: pad.height)]
            for (marker, rect) in zip(markers, halves) { marker.frame = rect }
        default:
            // A checkbox; its marker covers it all and is wide enough to name its input.
            control.frame = NSRect(x: x - 2, y: 3, width: 18, height: 18)
            markers.first?.frame = NSRect(x: control.frame.minX, y: 3, width: 122, height: FXLook.controlHeight)
        }
    }

    @objc private func toggle(_ button: NSButton) { change(.toggle(button.state == .on)) }
    @objc private func pick(_ popup: NSPopUpButton) {
        if let title = popup.titleOfSelectedItem { change(.dropdown(title)) }
    }
    @objc private func tint(_ well: NSColorWell) {
        guard let value = Self.values(of: well.color) else { return }
        readout.stringValue = Self.hex(value)
        change(.color(value))
    }

    /// The values to store for a color from the color panel. Deck and Master
    /// previews put texture values on the display unconverted, so a color the
    /// eyedropper samples from a screen, which comes in that screen's color
    /// space, already holds them: converting it would move a Chroma Key off
    /// the pixels it was picked from. Any other color is converted to sRGB.
    static func values(of color: NSColor,
                       screens: [NSColorSpace] = NSScreen.screens.compactMap(\.colorSpace)) -> SIMD4<Float>? {
        let sampled = color.type == .componentBased && color.colorSpace.colorSpaceModel == .rgb
            && screens.contains(color.colorSpace)
        guard let c = sampled ? color : color.usingColorSpace(.sRGB) else { return nil }
        return SIMD4(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent), Float(c.alphaComponent))
    }
}

/// In input mapping mode, covers one effect control: a click picks it for the
/// next MIDI, OSC or key input. Colored like the deck's mappable buttons, and
/// opaque, so its words never run over the control underneath.
final class FXMappingMarker: RoundedControlButton {
    let mappingTarget: FXMappingTarget
    private let midi: MIDIViewModel
    private let label: String
    /// An SF Symbol in place of a label, e.g. a power sign over On/Off, whose own text says the state.
    private let labelSymbol: String?
    /// The input it is mapped to, or that it waits for one.
    private var detail = ""

    init(target: FXMappingTarget, midi: MIDIViewModel, label: String = "", symbol: String? = nil) {
        mappingTarget = target
        self.midi = midi
        self.label = label
        labelSymbol = symbol
        super.init(frame: .zero)
        bordersInside = true
        cornerRadius = 4
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func pressed() {
        midi.selectEffectForMapping(mappingTarget)
        refresh()
    }

    override func hoverDidChange() { refresh() }

    private static let orange = NSColor(srgbRed: 1, green: 0.62, blue: 0.04, alpha: 1)
    private static let green = NSColor(srgbRed: 0.19, green: 0.82, blue: 0.35, alpha: 1)

    private static func fill(_ tint: NSColor, _ fraction: CGFloat) -> NSColor {
        FXLook.background.blended(withFraction: fraction, of: tint) ?? tint
    }

    func refresh() {
        let store = midi.store
        let isPending = store.pendingEffect == mappingTarget
        let maps = store.mappings(for: mappingTarget)
        let mapping = maps.isEmpty ? nil : maps.map(\.displayString).joined(separator: " / ")
        if isPending {
            fillColor = Self.fill(Self.orange, 0.3)
            borderColor = .systemOrange
        } else if mapping != nil {
            fillColor = Self.fill(Self.green, isHovering ? 0.22 : 0.13)
            borderColor = .systemGreen.withAlphaComponent(0.6)
        } else {
            fillColor = Self.fill(Self.orange, isHovering ? 0.17 : 0.09)
            borderColor = .systemOrange.withAlphaComponent(0.4)
        }
        borderWidth = isPending ? 2 : 1
        // Wide markers name their input, without the MIDI device that would push the CC
        // number out; narrow ones leave it all to the tooltip.
        let assigned = maps.map { $0.isOSC ? "OSC \($0.inputDisplayString)" : $0.inputDisplayString }
        let detail = bounds.width >= 80 ? (isPending ? "Waiting for input…" : assigned.joined(separator: " / ")) : ""
        if detail != self.detail {
            self.detail = detail
            needsDisplay = true
        }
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

    /// The label on the left and the input on the right, or the label alone in the middle.
    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        let shape = shapeRect.insetBy(dx: 6, dy: 0)
        var left = shape.minX
        if let labelSymbol {
            SymbolImageCache.draw(labelSymbol, pointSize: 9, weight: .bold, color: .white.withAlphaComponent(0.9),
                                  centeredIn: shapeRect, scale: window?.backingScaleFactor ?? 2)
            return
        }
        if !label.isEmpty {
            let text = NSAttributedString(string: label, attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .bold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.9),
                .kern: 0.6,
            ])
            let size = text.size()
            let x = detail.isEmpty ? shapeRect.midX - size.width / 2 : shape.minX
            text.draw(at: NSPoint(x: round(x), y: round(bounds.midY - size.height / 2)))
            left = x + size.width + 6
        }
        guard !detail.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        // Both ends: "CC 21 (Ch1)" starts the text, an OSC address's last part ends it.
        style.lineBreakMode = .byTruncatingMiddle
        let font = NSFont.systemFont(ofSize: 9, weight: .semibold)
        let height = ceil(font.ascender - font.descender)
        (detail as NSString).draw(
            with: NSRect(x: left, y: round(bounds.midY - height / 2), width: max(0, shape.maxX - left), height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.85), .paragraphStyle: style]
        )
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
