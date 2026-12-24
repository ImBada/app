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
    /// Shown in place of the selected item, which the menu keeps checked: the option a pattern
    /// (#241) is at.
    var movingTitle: String? {
        didSet { if movingTitle != oldValue { controlView?.needsDisplay = true } }
    }

    /// The text shown in the button.
    var shownTitle: String {
        movingTitle ?? (pullsDown ? (numberOfItems > 0 ? itemTitle(at: 0) : "") : (titleOfSelectedItem ?? ""))
    }

    private static func arrowRect(in cellFrame: NSRect) -> NSRect {
        NSRect(x: cellFrame.maxX - 15, y: cellFrame.minY, width: 10, height: cellFrame.height)
    }

    /// Where the title goes; one that is wider ends in an ellipsis.
    func titleTextRect(in cellFrame: NSRect) -> NSRect {
        let height = ceil(titleFont.ascender - titleFont.descender)
        let inset = min(8, cellFrame.height / 2.5)
        return NSRect(x: cellFrame.minX + inset, y: cellFrame.midY - height / 2,
                      width: max(0, Self.arrowRect(in: cellFrame).minX - 3 - cellFrame.minX - inset), height: height)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let alpha: CGFloat = isEnabled ? 1 : 0.5
        let fill = NSColor.white.withAlphaComponent((isHighlighted ? 0.12 : 0.06) * alpha)
        fill.setFill()
        NSBezierPath(roundedRect: cellFrame, xRadius: radius, yRadius: radius).fill()
        let arrow = Self.arrowRect(in: cellFrame)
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
        (shownTitle as NSString).draw(with: titleTextRect(in: cellFrame), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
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

    /// An automation (#130, #131): the slider shows the band it moves through around the set
    /// value, and a dot where it is now (`showMoving(atBeats:sound:)`).
    private var automation: FXAutomation?
    private var automationSeed: UInt64 = 0
    private var dot: CALayer?
    private var range: ClosedRange<Float> { Float(slider.minValue)...Float(slider.maxValue) }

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
        if let dot, let shown = shownMoving { place(dot, at: shown) }
    }

    // MARK: Automation

    /// The automation that moves this control, nil for none or one that is off.
    func setAutomation(_ automation: FXAutomation?, seed: UInt64) {
        guard automation != self.automation || seed != automationSeed else { return }
        self.automation = automation
        automationSeed = seed
        updateBand()
        if automation == nil {
            dot?.removeFromSuperlayer()
            dot = nil
            shownMoving = nil
        }
    }

    var isAutomated: Bool { automation != nil }

    /// The automation against the value now set.
    private var curve: FXAutomationCurve? {
        automation.map { FXAutomationCurve($0, base: slider.floatValue, range: range, whole: format.isWhole, seed: automationSeed) }
    }

    private func updateBand() {
        guard let cell = slider.cell as? FXSliderCell else { return }
        let band = curve?.band
        guard cell.band != band else { return }
        cell.band = band
        slider.needsDisplay = true
    }

    private var shownMoving: Float?

    /// Moves the dot to where the automation is `beats` into the BPM Clock's count, or at the
    /// sound heard then.
    func showMoving(atBeats beats: Double, sound: AudioReading?) {
        guard let curve else { return }
        let value = curve.value(atBeats: beats, sound: sound)
        guard value != shownMoving else { return }
        shownMoving = value
        let dot = self.dot ?? makeDot()
        place(dot, at: value)
    }

    private func makeDot() -> CALayer {
        wantsLayer = true
        let dot = CALayer()
        dot.bounds = CGRect(x: 0, y: 0, width: 7, height: 7)
        dot.cornerRadius = 3.5
        dot.backgroundColor = NSColor.systemCyan.cgColor
        dot.borderColor = NSColor.black.withAlphaComponent(0.5).cgColor
        dot.borderWidth = 0.5
        dot.contentsScale = window?.backingScaleFactor ?? 2
        // Above the slider.
        dot.zPosition = 1
        layer?.addSublayer(dot)
        self.dot = dot
        return dot
    }

    /// The same place `FXSliderCell` draws that value's knob center.
    private func place(_ dot: CALayer, at value: Float) {
        guard let cell = slider.cell as? FXSliderCell else { return }
        let x = slider.frame.minX + cell.centerX(for: value, in: slider.bounds, flipped: slider.isFlipped)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.position = CGPoint(x: round(x * 2) / 2, y: slider.frame.midY)
        CATransaction.commit()
    }

    private func updateText() {
        readout.stringValue = beats?.title ?? format.text(slider.floatValue)
    }

    /// The period of a speed or an interval set in beats (#242), nil while its own value counts.
    /// Its readout shows the beats and the slider, which then sets nothing, is dimmed.
    var beats: FXBeatSnap? {
        didSet {
            guard beats != oldValue else { return }
            slider.isEnabled = beats == nil
            slider.alphaValue = beats == nil ? 1 : 0.35
            readout.textColor = beats == nil ? FXLook.readoutColor : .systemCyan
            updateText()
        }
    }

    /// What the readout says.
    var readoutText: String { readout.stringValue }

    /// Shows a value set elsewhere, such as by a mapping, without sending it back.
    func show(_ value: Float) {
        guard slider.floatValue != value else { return }
        slider.floatValue = value
        updateText()
        updateBand()
    }

    @objc private func slide() {
        if format.isWhole { slider.floatValue = slider.floatValue.rounded() }
        updateText()
        updateBand()
        changed(slider.floatValue)
    }
}

private final class FXSliderCell: NSSliderCell {
    var isDimmed = false
    /// The values an automation moves through.
    var band: ClosedRange<Float>?

    /// Where the knob's center is for `value`, in the slider's coordinates.
    func centerX(for value: Float, in bounds: NSRect, flipped: Bool) -> CGFloat {
        let bar = barRect(flipped: flipped)
        let knob = knobRect(flipped: flipped)
        let span = maxValue - minValue
        let fraction = span > 0 ? CGFloat((Double(value) - minValue) / span) : 0
        return bar.minX + knob.width / 2 + min(max(fraction, 0), 1) * (bar.width - knob.width)
    }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let knob = knobRect(flipped: flipped)
        let bar = NSRect(x: rect.minX + knob.width / 2 - 3, y: floor(rect.midY) - 1,
                         width: rect.width - knob.width + 6, height: 2)
        NSColor.white.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
        if let band {
            let span = maxValue - minValue
            func x(_ value: Float) -> CGFloat {
                let fraction = span > 0 ? CGFloat((Double(value) - minValue) / span) : 0
                return rect.minX + knob.width / 2 + min(max(fraction, 0), 1) * (rect.width - knob.width)
            }
            let low = x(band.lowerBound), high = x(band.upperBound)
            NSColor.systemCyan.withAlphaComponent(isDimmed ? 0.1 : 0.2).setFill()
            NSBezierPath(roundedRect: NSRect(x: low - 3, y: floor(rect.midY) - 4, width: max(6, high - low + 6), height: 8),
                         xRadius: 3, yRadius: 3).fill()
        }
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
class FXPointPad: NSView {
    class var size: NSSize { NSSize(width: 112, height: 63) }
    /// Room around the pad that belongs to the view.
    class var margin: CGFloat { 0 }
    /// How many parts the grid's lines make each way.
    class var divisions: Int { 4 }
    var padRect: NSRect { bounds.insetBy(dx: Self.margin, dy: Self.margin) }
    var point: SIMD2<Float> { didSet { needsDisplay = true } }
    /// Automations of each axis (#130, #131), and where they move the point now.
    private var automations: [FXAutomation?] = [nil, nil]
    private var seeds: [UInt64] = [0, 0]
    private var moving: SIMD2<Float>?
    private let changed: (SIMD2<Float>) -> Void
    override var isFlipped: Bool { true }

    init(point: SIMD2<Float>, changed: @escaping (SIMD2<Float>) -> Void) {
        self.point = point
        self.changed = changed
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let pad = padRect
        let shape = NSBezierPath(roundedRect: pad.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        NSColor.black.withAlphaComponent(0.4).setFill()
        shape.fill()
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        NSColor.white.withAlphaComponent(0.06).setFill()
        for n in 1..<Self.divisions {
            let part = CGFloat(n) / CGFloat(Self.divisions)
            NSRect(x: pad.minX + round(pad.width * part), y: pad.minY, width: 1, height: pad.height).fill()
            NSRect(x: pad.minX, y: pad.minY + round(pad.height * part), width: pad.width, height: 1).fill()
        }
        drawPoint()
        if isAutomated {
            let curves = self.curves
            let xs = curves[0]?.band ?? point.x...point.x
            let ys = curves[1]?.band ?? point.y...point.y
            func px(_ v: Float) -> CGFloat { pad.minX + round(CGFloat(v) * (pad.width - 1)) }
            func py(_ v: Float) -> CGFloat { pad.minY + round(CGFloat(v) * (pad.height - 1)) }
            let band = NSRect(x: px(xs.lowerBound) - 3, y: py(ys.lowerBound) - 3,
                              width: px(xs.upperBound) - px(xs.lowerBound) + 7, height: py(ys.upperBound) - py(ys.lowerBound) + 7)
            NSColor.systemCyan.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: band, xRadius: 3, yRadius: 3).fill()
            if let moving {
                let ring = NSBezierPath(ovalIn: NSRect(x: px(moving.x) - 3.5, y: py(moving.y) - 3.5, width: 8, height: 8))
                ring.lineWidth = 1.5
                NSColor.systemCyan.setStroke()
                ring.stroke()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(0.1).setStroke()
        shape.stroke()
    }

    /// The set point: a dot with lines through it.
    func drawPoint() {
        let pad = padRect
        let x = pad.minX + round(CGFloat(point.x) * (pad.width - 1))
        let y = pad.minY + round(CGFloat(point.y) * (pad.height - 1))
        NSColor.systemCyan.withAlphaComponent(0.55).setFill()
        NSRect(x: x, y: pad.minY, width: 1, height: pad.height).fill()
        NSRect(x: pad.minX, y: y, width: pad.width, height: 1).fill()
        NSColor.systemCyan.setFill()
        NSBezierPath(ovalIn: NSRect(x: x - 3, y: y - 3, width: 7, height: 7)).fill()
    }

    /// The automations of x and y, nil for none or one that is off.
    func setAutomations(_ automations: [FXAutomation?], seeds: [UInt64]) {
        guard automations != self.automations || seeds != self.seeds else { return }
        self.automations = automations
        self.seeds = seeds
        if !isAutomated { moving = nil }
        needsDisplay = true
    }

    var isAutomated: Bool { automations.contains { $0 != nil } }

    private var curves: [FXAutomationCurve?] {
        (0..<2).map { axis in
            automations[axis].map { FXAutomationCurve($0, base: point[axis], range: 0...1, whole: false, seed: seeds[axis]) }
        }
    }

    /// Shows where the automations move the point `beats` into the BPM Clock's count, or at the
    /// sound heard then.
    func showMoving(atBeats beats: Double, sound: AudioReading?) {
        guard isAutomated else { return }
        let curves = self.curves
        let next = SIMD2((0..<2).map { curves[$0]?.value(atBeats: beats, sound: sound) ?? point[$0] })
        guard next != moving else { return }
        moving = next
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) { mouseDragged(with: event) }
    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        move(to: SIMD2(Float(min(1, max(0, p.x / bounds.width))), Float(min(1, max(0, p.y / bounds.height)))))
    }

    /// Sends the point a drag has reached.
    final func move(to point: SIMD2<Float>) {
        guard point != self.point else { return }
        self.point = point
        changed(point)
    }
}

/// Made before the view whose control calls it.
private final class FXChangeRelay {
    var didChange: () -> Void = {}
}

final class FXParameterView: NSView {
    let parameter: FXParameter
    private let label: NSTextField
    let control: NSView
    /// A point's coordinates or a color's hex value. "None" for a clear one.
    private let readout = NSTextField(labelWithString: "")
    #if VJDECK_TESTING
    var readoutText: String { readout.stringValue }
    #endif
    private let change: (FXValue) -> Void
    /// In input mapping mode: the control, or each axis of a point.
    private(set) var markers: [FXMappingMarker] = []
    /// In automation mode: the same places, for the controls an automation can move.
    private(set) var automationMarkers: [FXAutomationMarker] = []
    /// While the Dashboard links: the same places again.
    private(set) var linkMarkers: [FXLinkMarker] = []
    private let target: (FXControl) -> FXMappingTarget
    private let model: EffectsViewModel
    private let effectID: UUID
    /// The pattern (#241) of a checkbox or dropdown, against its set value.
    private var pattern: FXPatternCurve?
    private let relay: FXChangeRelay
    /// After the control has changed the effect, for controls that show the same value.
    var didChange: () -> Void {
        get { relay.didChange }
        set { relay.didChange = newValue }
    }
    var height: CGFloat {
        switch control {
        case let pad as FXPointPad:
            let type = type(of: pad)
            return type.size.height + max(9, type.margin * 2 + 2)
        case let css as FXCSSControl:
            return css.isOpen ? 24 + FXCSSControl.gap + FXCSSControl.editorHeight : 24
        default:
            return 24
        }
    }

    init(parameter: FXParameter, effect: FXInstance, model: EffectsViewModel,
         target: @escaping (FXControl) -> FXMappingTarget) {
        let id = effect.id
        let key = parameter.id
        self.parameter = parameter
        self.target = target
        self.model = model
        effectID = id
        let relay = FXChangeRelay()
        self.relay = relay
        let send: (FXValue) -> Void = { value in
            model.update(id) { $0.parameters[key] = value }
            relay.didChange()
        }
        change = send
        label = NSTextField(labelWithString: parameter.displayName)
        let value = parameter.uniform(effect.parameters[key])
        // A control waiting for its input in mapping mode would learn the first key typed.
        let willType = { model.engine.midi.store.clearPendingTargets() }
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
            let changed: (SIMD2<Float>) -> Void = {
                Self.show($0, in: readout)
                send(.point($0))
            }
            if let box = parameter.box, case .slider(let scales, _)? = effect.definition.parameter(box.size)?.kind {
                let shown = Self.box(box, of: effect)
                control = FXPlacePad(point: point, page: shown.page, scale: shown.scale, scales: scales, scaled: { scale in
                    model.update(id) { $0.parameters[box.size] = .slider(scale) }
                    relay.didChange()
                }, changed: changed)
            } else {
                control = FXPointPad(point: point, changed: changed)
            }
        case .text:
            control = FXTextField(text: parameter.text(effect.parameters[key]) ?? "", takesLineBreaks: parameter.takesLineBreaks,
                                  willEdit: willType, changed: { send(.text($0)) })
        case .time:
            let field = FXTextField(text: FXParameter.timeText(Int(value.x)), willEdit: willType,
                                    changed: { send(.text($0)) })
            field.accept = { FXParameter.time($0).map(FXParameter.timeText) }
            field.textField.placeholderString = "HH:MM:SS"
            field.toolTip = "Click to type a time of day, such as 18:30 or 23:59:50"
            control = field
        case .font:
            control = FXFontControl(name: parameter.font(effect.parameters[key]) ?? "", sample: {
                guard let effect = model.chain.effects.first(where: { $0.id == id }) else { return "" }
                // The others show a time.
                return effect.definition.text(effect.parameters)?.string ?? "12:34:56"
            }, willOpen: willType, changed: { send(.text($0)) })
        case .page:
            control = FXPageControl(address: parameter.pageText(effect.parameters[key]) ?? "", effect: id,
                                    pages: model.engine.pages, willEdit: willType, changed: { send(.text($0)) })
        case .pageSize:
            control = FXPageSizeControl(size: SIMD2(value.x, value.y), willEdit: willType, changed: { send(.point($0)) })
        case .css:
            let css = FXCSSControl(css: parameter.pageText(effect.parameters[key]) ?? "", willEdit: willType,
                                   changed: { send(.text($0)) })
            css.isOpen = model.unfoldedCSS.contains(id)
            css.toggle = { [weak css] in
                guard let css else { return }
                css.isOpen = model.toggleCSS(id)
                if css.isOpen { css.editor.beginEditing() }
            }
            control = css
        }
        super.init(frame: .zero)
        if let control = control as? NSControl { control.target = self }
        label.font = FXLook.labelFont
        label.textColor = FXLook.labelColor
        label.lineBreakMode = .byTruncatingTail
        readout.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        readout.textColor = FXLook.labelColor
        readout.maximumNumberOfLines = 2
        if case .color = parameter.kind { readout.stringValue = hex(value) }
        addSubview(label)
        addSubview(control)
        addSubview(readout)
        let reset = NSMenu()
        reset.addItem(DeckClosureMenuItem(title: "Reset \(parameter.displayName)") { model.reset(id, parameter: key) })
        if !automatableControls.isEmpty {
            reset.addItem(.separator())
            for control in automatableControls {
                let name = control.axisName.map { "Automate \($0)…" }
                    ?? (parameter.beats == nil ? "Automate…" : "Snap to Beat…")
                reset.addItem(DeckClosureMenuItem(title: name) { [weak self] in
                    guard let self else { return }
                    model.openAutomation(id, control, self.anchor(for: control))
                })
            }
        }
        let items = mappableControls.compactMap { model.dashboardItem(for: target($0)) }
        if !items.isEmpty {
            reset.addItem(.separator())
            items.forEach(reset.addItem)
        }
        menu = reset
        showAutomation(of: effect)
    }

    /// The controls of this parameter that can move with the beat, or be set in beats: the
    /// slider, checkbox or dropdown, or each axis.
    var automatableControls: [FXControl] {
        guard parameter.automatable || parameter.beats != nil else { return [] }
        switch parameter.kind {
        case .slider, .toggle, .dropdown: return [.parameter(parameter.id)]
        case .point: return FXAxis.allCases.map { .axis(parameter.id, $0) }
        case .color, .text, .time, .font, .page, .pageSize, .css: return []
        }
    }

    /// The controls an input or the Dashboard can move: the control itself, or each axis. Not
    /// colors, texts, times, fonts and what sets a web page.
    private var mappableControls: [FXControl] {
        switch parameter.kind {
        case .slider, .toggle, .dropdown: return [.parameter(parameter.id)]
        case .point: return FXAxis.allCases.map { .axis(parameter.id, $0) }
        case .color, .text, .time, .font, .page, .pageSize, .css: return []
        }
    }

    /// Where the automation popover points for a control: its marker, or the control.
    private func anchor(for control: FXControl) -> NSView {
        automationMarkers.first { $0.control == control && !$0.isHidden } ?? self.control
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// The size of the page a place pad shows, and how large it shows.
    private static func box(_ box: FXPageBox, of effect: FXInstance) -> (page: SIMD2<Float>, scale: Float) {
        func value(_ id: String) -> SIMD4<Float> {
            effect.definition.parameter(id)?.uniform(effect.parameters[id]) ?? .one
        }
        let page = value(box.pageSize)
        return (SIMD2(page.x, page.y), value(box.size).x)
    }

    private static func show(_ point: SIMD2<Float>, in readout: NSTextField) {
        readout.stringValue = String(format: "X  %.2f\nY  %.2f", point.x, point.y)
    }

    private static func color(_ value: SIMD4<Float>) -> NSColor {
        NSColor(srgbRed: CGFloat(value.x), green: CGFloat(value.y), blue: CGFloat(value.z), alpha: CGFloat(value.w))
    }

    private func hex(_ value: SIMD4<Float>) -> String {
        func byte(_ v: Float) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        let name = String(format: "#%02X%02X%02X", byte(value.x), byte(value.y), byte(value.z))
        guard parameter.takesAlpha, value.w < 1 else { return name }
        return value.w <= 0 ? "None" : name + String(format: " %.0f%%", value.w * 100)
    }

    /// Shows values set elsewhere, such as by a mapping, without sending them back.
    func show(_ effect: FXInstance) {
        defer { showAutomation(of: effect) }
        let value = parameter.uniform(effect.parameters[parameter.id])
        switch control {
        case let slider as FXSlider:
            slider.show(value.x)
        case let pad as FXPointPad:
            if let pad = pad as? FXPlacePad, let box = parameter.box {
                let shown = Self.box(box, of: effect)
                pad.show(page: shown.page, scale: shown.scale)
            }
            let point = SIMD2(value.x, value.y)
            guard pad.point != point else { return }
            pad.point = point
            Self.show(point, in: readout)
        case let popup as NSPopUpButton:
            if popup.indexOfSelectedItem != Int(value.x) { popup.selectItem(at: Int(value.x)) }
        case let field as FXTextField:
            field.show(parameter.text(effect.parameters[parameter.id]) ?? FXParameter.timeText(Int(value.x)))
        case let font as FXFontControl:
            font.show(parameter.font(effect.parameters[parameter.id]) ?? "")
        case let page as FXPageControl:
            page.show(parameter.pageText(effect.parameters[parameter.id]) ?? "")
        case let size as FXPageSizeControl:
            size.show(SIMD2(value.x, value.y))
        case let css as FXCSSControl:
            css.show(parameter.pageText(effect.parameters[parameter.id]) ?? "")
        case let well as NSColorWell:
            let color = Self.color(value)
            if well.color != color {
                well.color = color
                readout.stringValue = hex(value)
            }
        case let button as NSButton:
            // A pattern shows it until it stops, not the set value in between.
            if effect.patternCurve(for: .parameter(parameter.id)) == nil { Self.check(button, value.x) }
        default:
            return
        }
    }

    private static func check(_ button: NSButton, _ value: Float) {
        let state: NSControl.StateValue = value == 0 ? .off : .on
        if button.state != state { button.state = state }
    }

    /// Covers the control with mapping markers in input mapping mode. Colors, texts, times, fonts and what sets a
    /// web page are not mappable.
    func showMapping(_ midi: MIDIViewModel) {
        defer { markersDidChange() }
        guard midi.isMappingMode else {
            markers.forEach { $0.isHidden = true }
            return
        }
        if markers.isEmpty {
            markers = mappableControls.map { FXMappingMarker(target: target($0), midi: midi, label: $0.axisName ?? "") }
            guard !markers.isEmpty else { return }
            markers.forEach(addSubview)
            needsLayout = true
        }
        for marker in markers {
            marker.isHidden = false
            marker.refresh()
        }
    }

    /// Covers the control while the Dashboard links one of its controls.
    func showLinking() {
        defer { markersDidChange() }
        let isLinking = model.isLinking
        if isLinking, linkMarkers.isEmpty, let dashboards = model.dashboards, !mappableControls.isEmpty {
            linkMarkers = mappableControls.map { FXLinkMarker(target: target($0), dashboards: dashboards) }
            linkMarkers.forEach(addSubview)
            needsLayout = true
        }
        for marker in linkMarkers {
            if isLinking { marker.refresh() } else { marker.isHidden = true }
        }
    }

    private func markersDidChange() {
        (control as? FXPlacePad)?.isCovered = (markers as [NSView] + automationMarkers + linkMarkers).contains { !$0.isHidden }
    }

    // MARK: Automation

    /// The band and moving dot of the effect's automations that are on, its pattern, and the
    /// markers' names.
    private func showAutomation(of effect: FXInstance) {
        func on(_ control: FXControl) -> FXAutomation? {
            effect.automations[control].flatMap { $0.isOn ? $0 : nil }
        }
        switch control {
        case let slider as FXSlider:
            let control = FXControl.parameter(parameter.id)
            slider.setAutomation(parameter.isAutomatable ? on(control) : nil, seed: FXAutomationCurve.seed(for: control))
            slider.beats = effect.activeSnap(for: control)
        case let pad as FXPointPad:
            let controls = FXAxis.allCases.map { FXControl.axis(parameter.id, $0) }
            pad.setAutomations(controls.map { parameter.isAutomatable ? on($0) : nil },
                               seeds: controls.map(FXAutomationCurve.seed(for:)))
        default:
            pattern = effect.patternCurve(for: .parameter(parameter.id))
            // With its cells all alike it moves nothing, and shows what they set.
            if let button = control as? NSButton, !(button is NSPopUpButton), let value = pattern?.fixedValue {
                Self.check(button, value)
            }
            if pattern == nil { (control as? NSPopUpButton)?.effectsCell?.movingTitle = nil }
        }
        for marker in automationMarkers { marker.show(effect) }
    }

    var isAutomated: Bool {
        (control as? FXSlider)?.isAutomated ?? (control as? FXPointPad)?.isAutomated
            ?? (pattern != nil && pattern?.fixedValue == nil)
    }

    func showMoving(atBeats beats: Double, sound: AudioReading?) {
        switch control {
        case let slider as FXSlider:
            slider.showMoving(atBeats: beats, sound: sound)
        case let pad as FXPointPad:
            pad.showMoving(atBeats: beats, sound: sound)
        case let popup as NSPopUpButton:
            guard let pattern else { return }
            popup.effectsCell?.movingTitle = popup.itemTitle(at: Int(pattern.value(atBeats: beats)))
        case let button as NSButton:
            guard let pattern else { return }
            Self.check(button, pattern.value(atBeats: beats))
        default:
            break
        }
    }

    /// Covers the controls that can move with the beat with markers in automation mode.
    func showAutomationMode(_ isOn: Bool, effect: FXInstance?) {
        defer { markersDidChange() }
        guard isOn else {
            automationMarkers.forEach { $0.isHidden = true }
            return
        }
        if automationMarkers.isEmpty, !automatableControls.isEmpty {
            let id = effectID
            let model = self.model
            automationMarkers = automatableControls.map { control in
                let marker = FXAutomationMarker(control: control, title: target(control).title)
                marker.onPress = { [weak marker] in
                    guard let marker else { return }
                    model.openAutomation(id, control, marker)
                }
                return marker
            }
            automationMarkers.forEach(addSubview)
            needsLayout = true
        }
        for marker in automationMarkers {
            marker.isHidden = false
            if let effect { marker.show(effect) }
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
        case is FXTextField, is FXFontControl, is FXPageControl, is FXPageSizeControl:
            control.frame = NSRect(x: x, y: 3, width: bounds.width - x, height: FXLook.controlHeight)
        case is FXSlider:
            control.frame = NSRect(x: x, y: 3, width: bounds.width - x, height: 18)
            markers.first?.frame = control.frame
            automationMarkers.first?.frame = control.frame
            linkMarkers.first?.frame = control.frame
        case is NSPopUpButton:
            control.frame = NSRect(x: x, y: 3, width: 120, height: FXLook.controlHeight)
            markers.first?.frame = control.frame
            automationMarkers.first?.frame = control.frame
            linkMarkers.first?.frame = control.frame
        case is NSColorWell:
            control.frame = NSRect(x: x, y: 4, width: 36, height: 16)
            readout.frame = NSRect(x: x + 44, y: 5, width: 96, height: 14)
        case is FXCSSControl:
            control.frame = NSRect(x: x, y: 3, width: bounds.width - x, height: bounds.height - 6)
        case let point as FXPointPad:
            let type = type(of: point)
            let pad = NSRect(origin: NSPoint(x: x, y: max(4, type.margin)), size: type.size)
            control.frame = pad.insetBy(dx: -type.margin, dy: -type.margin)
            readout.frame = NSRect(x: pad.maxX + 8, y: pad.minY, width: min(64, bounds.width - pad.maxX - 8), height: 30)
            // X on the left half, Y on the right.
            let half = floor(pad.width / 2)
            let halves = [NSRect(x: pad.minX, y: pad.minY, width: half - 1, height: pad.height),
                          NSRect(x: pad.minX + half + 1, y: pad.minY, width: pad.width - half - 1, height: pad.height)]
            for (marker, rect) in zip(markers, halves) { marker.frame = rect }
            for (marker, rect) in zip(automationMarkers, halves) { marker.frame = rect }
            for (marker, rect) in zip(linkMarkers, halves) { marker.frame = rect }
        default:
            // A checkbox; its marker covers it all and is wide enough to name its input.
            control.frame = NSRect(x: x - 2, y: 3, width: 18, height: 18)
            let marker = NSRect(x: control.frame.minX, y: 3, width: 122, height: FXLook.controlHeight)
            markers.first?.frame = marker
            automationMarkers.first?.frame = marker
            linkMarkers.first?.frame = marker
        }
    }

    /// Flips the set value, which a pattern hides: the pattern goes on with the opposite of the
    /// new one.
    @objc private func toggle(_ button: NSButton) {
        guard pattern != nil else {
            change(.toggle(button.state == .on))
            return
        }
        let parameter = self.parameter
        model.update(effectID) {
            $0.parameters[parameter.id] = .toggle(parameter.uniform($0.parameters[parameter.id]).x == 0)
        }
        // Shows it now rather than on the next frame.
        model.automationDidChange()
    }

    @objc private func pick(_ popup: NSPopUpButton) {
        guard let title = popup.titleOfSelectedItem else { return }
        model.choose(title, effectID, parameter: parameter.id)
        if pattern != nil { model.automationDidChange() }
    }
    @objc private func tint(_ well: NSColorWell) {
        guard let value = Self.values(of: well.color) else { return }
        readout.stringValue = hex(value)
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
        let maps = store.mappings(for: .effect(mappingTarget))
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
            store.$mappings.map { _ in () }.eraseToAnyPublisher(),
            store.$isMappingMode.map { _ in () }.eraseToAnyPublisher(),
            store.$pendingEffect.map { _ in () }.eraseToAnyPublisher(),
            store.$pendingPreset.map { _ in () }.eraseToAnyPublisher()
        )
        .eraseToAnyPublisher()
    }
}
