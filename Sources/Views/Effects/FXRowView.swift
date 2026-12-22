import AppKit

extension FXBlendMode: CaseIterable {
    static let allCases: [FXBlendMode] = [.normal, .add, .multiply, .screen]
    var title: String {
        switch self {
        case .normal: return "Normal"
        case .add: return "Add"
        case .multiply: return "Multiply"
        case .screen: return "Screen"
        }
    }
}

/// The grip and the name: the part of a row that drags it.
private final class FXDragTitle: NSView {
    let title: DeckPassiveLabel
    var drag: (NSEvent, Bool) -> Void = { _, _ in }
    private var dragging = false
    /// The disclosure button, which sits on top between the grip and the name.
    var buttonFrame = NSRect.zero {
        didSet { if buttonFrame != oldValue { window?.invalidateCursorRects(for: self) } }
    }

    /// "Blur 2" for the second Blur, as mappings and fixed OSC addresses number it.
    init(effect: FXInstance, number: Int, model: EffectsViewModel) {
        let name = FXMappingTarget.effectTitle(effect.definition.displayName, number: number)
        title = DeckPassiveLabel(name, font: .systemFont(ofSize: 12, weight: .semibold), color: .labelColor)
        super.init(frame: .zero)
        title.lineBreakMode = .byTruncatingTail
        addSubview(title)
        toolTip = "Drag to reorder · Right-click to reset"
        let reset = NSMenu()
        let id = effect.id
        reset.addItem(DeckClosureMenuItem(title: "Reset \(name)") { model.reset(id) })
        menu = reset
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let x = FXLook.indent
        title.frame = NSRect(x: x, y: round((bounds.height - 16) / 2), width: max(0, bounds.width - x), height: 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.28).setFill()
        let top = round(bounds.midY) - 5
        for x in [7, 11] {
            for y in [0, 4, 8] {
                NSRect(x: CGFloat(x), y: top + CGFloat(y), width: 2, height: 2).fill()
            }
        }
    }

    override func resetCursorRects() {
        let height = bounds.height
        addCursorRect(NSRect(x: 0, y: 0, width: buttonFrame.minX, height: height), cursor: .openHand)
        addCursorRect(NSRect(x: buttonFrame.maxX, y: 0, width: max(0, bounds.width - buttonFrame.maxX), height: height),
                      cursor: .openHand)
    }
    override func mouseDown(with event: NSEvent) { dragging = false }
    override func mouseDragged(with event: NSEvent) {
        dragging = true
        NSCursor.closedHand.set()
        drag(event, false)
    }
    override func mouseUp(with event: NSEvent) {
        if dragging { drag(event, true) }
        dragging = false
    }
}

/// One effect on one line: grip, disclosure, name, On/Off, Mix, blend and
/// remove. Its parameters unfold underneath on a darker ground.
final class FXRowView: NSView {
    let id: UUID
    private let model: EffectsViewModel
    private let title: FXDragTitle
    var titleText: String { title.title.stringValue }
    /// In input mapping mode: On/Off and Mix.
    private(set) var markers: [FXMappingMarker] = []
    /// In automation mode: Mix.
    private(set) var automationMarker: FXAutomationMarker?
    private let target: (FXControl) -> FXMappingTarget
    let disclosure: ToolbarControlButton
    let enabled = RoundedControlButton(frame: .zero)
    private(set) var isOn = false
    let mix: FXSlider
    let blend = NSPopUpButton.effects(pullsDown: false)
    private let remove = ToolbarControlButton(symbol: "xmark", pointSize: 9, weight: .semibold,
                                              size: NSSize(width: 18, height: 18))
    let parameters: [FXParameterView]
    var drag: (NSEvent, Bool) -> Void = { _, _ in }
    /// Every other row is shaded, as in the Playlist.
    var isStriped = false {
        didSet { if isStriped != oldValue { needsDisplay = true } }
    }
    var height: CGFloat {
        parameters.isEmpty ? FXLook.rowHeight : FXLook.rowHeight + 8 + parameters.reduce(0) { $0 + $1.height }
    }
    override var isFlipped: Bool { true }

    /// `number` counts this effect's kind from the top of the chain, from 1.
    init(effect: FXInstance, number: Int, model: EffectsViewModel) {
        let id = effect.id
        self.id = id
        self.model = model
        let scope = model.selection
        let kindID = effect.kindID
        let target = { FXMappingTarget(scope: scope, kindID: kindID, number: number, control: $0) }
        self.target = target
        title = FXDragTitle(effect: effect, number: number, model: model)
        let expanded = model.expanded.contains(id)
        disclosure = ToolbarControlButton(symbol: expanded ? "chevron.down" : "chevron.right", pointSize: 9, weight: .bold,
                                          size: NSSize(width: 16, height: 20))
        parameters = expanded ? effect.definition.parameters.map {
            FXParameterView(parameter: $0, effect: effect, model: model, target: target)
        } : []
        mix = FXSlider(range: 0...1, value: effect.mix, format: .percent, readoutWidth: FXLook.mixReadoutWidth) { value in
            model.update(id) { $0.mix = value }
        }
        super.init(frame: .zero)
        title.drag = { [weak self] event, final in self?.drag(event, final) }
        disclosure.cornerRadius = 4
        disclosure.restingTint = .white.withAlphaComponent(0.6)
        disclosure.isEnabled = !effect.definition.parameters.isEmpty
        disclosure.onPress = { model.toggleDisclosure(id) }
        disclosure.toolTip = disclosure.isEnabled ? "Show or hide parameters" : "No parameters"
        enabled.cornerRadius = 4
        enabled.bordersInside = true
        enabled.toolTip = "Turn the effect on or off"
        enabled.onPress = { [weak self] in
            guard let self else { return }
            // Toggles the live value: a mapping may have changed it since the row last showed it.
            var on = !self.isOn
            model.update(id) { $0.enabled.toggle(); on = $0.enabled }
            self.setEnabled(on)
        }
        mix.toolTip = "Mix"
        let mixMenu = NSMenu()
        mixMenu.addItem(DeckClosureMenuItem(title: "Automate Mix…") { [weak self] in
            guard let self else { return }
            model.openAutomation(id, .mix, self.automationMarker.flatMap { $0.isHidden ? nil : $0 } ?? self.mix)
        })
        mix.menu = mixMenu
        blend.addItems(withTitles: FXBlendMode.allCases.map(\.title))
        blend.target = self
        blend.action = #selector(selectBlend)
        blend.toolTip = "Blend mode"
        showBlend(effect.blendMode)
        remove.cornerRadius = 4
        remove.restingTint = .white.withAlphaComponent(0.42)
        remove.onPress = { model.remove(id) }
        remove.toolTip = "Remove effect"
        setEnabled(effect.enabled)
        showAutomation(of: effect)
        [title, disclosure, enabled, mix, blend, remove].forEach { addSubview($0) }
        parameters.forEach { addSubview($0) }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setEnabled(_ on: Bool) {
        isOn = on
        enabled.setText(on ? "ON" : "OFF", font: .systemFont(ofSize: 9, weight: .bold),
                        color: on ? .systemCyan : .white.withAlphaComponent(0.45))
        enabled.fillColor = on ? .systemCyan.withAlphaComponent(0.13) : .white.withAlphaComponent(0.03)
        enabled.borderColor = on ? .systemCyan.withAlphaComponent(0.45) : .white.withAlphaComponent(0.12)
        title.title.textColor = .white.withAlphaComponent(on ? 0.92 : 0.4)
        mix.isDimmed = !on
    }

    /// Normal, the usual mode, stays quiet; the others stand out.
    private func showBlend(_ mode: FXBlendMode) {
        if let index = FXBlendMode.allCases.firstIndex(of: mode), blend.indexOfSelectedItem != index {
            blend.selectItem(at: index)
        }
        blend.effectsCell?.titleColor = .white.withAlphaComponent(mode == .normal ? 0.45 : 0.88)
    }

    /// Shows values set elsewhere, such as by a mapping, without sending them back.
    func show(_ effect: FXInstance) {
        if effect.enabled != isOn { setEnabled(effect.enabled) }
        mix.show(effect.mix)
        showAutomation(of: effect)
        showBlend(effect.blendMode)
        for parameter in parameters { parameter.show(effect) }
    }

    // MARK: Automation

    private func showAutomation(of effect: FXInstance) {
        mix.setAutomation(effect.automations[.mix].flatMap { $0.isOn ? $0 : nil }, seed: FXAutomationCurve.seed(for: .mix))
        automationMarker?.automation = effect.automations[.mix]
    }

    /// Mix or a parameter moves with the beat.
    var isAutomated: Bool { mix.isAutomated || parameters.contains(where: \.isAutomated) }

    func showMoving(atBeats beats: Double) {
        mix.showMoving(atBeats: beats)
        for parameter in parameters where parameter.isAutomated { parameter.showMoving(atBeats: beats) }
    }

    /// Covers Mix and the parameters a beat automation can move in automation mode.
    func showAutomationMode() {
        let isOn = model.isAutomating
        let effect = model.chain.effects.first { $0.id == id }
        if isOn, automationMarker == nil {
            let marker = FXAutomationMarker(control: .mix, title: target(.mix).title)
            let id = self.id
            let model = self.model
            marker.onPress = { [weak marker] in
                guard let marker else { return }
                model.openAutomation(id, .mix, marker)
            }
            addSubview(marker)
            automationMarker = marker
            needsLayout = true
        }
        automationMarker?.isHidden = !isOn
        if isOn, let effect { automationMarker?.automation = effect.automations[.mix] }
        for parameter in parameters { parameter.showAutomationMode(isOn, effect: effect) }
    }

    /// Covers On/Off, Mix and the mappable parameters in input mapping mode.
    func showMapping() {
        let midi = model.engine.midi
        if midi.isMappingMode, markers.isEmpty {
            markers = [FXMappingMarker(target: target(.on), midi: midi, symbol: "power"),
                       FXMappingMarker(target: target(.mix), midi: midi, label: "MIX")]
            markers.forEach(addSubview)
            needsLayout = true
        }
        for marker in markers {
            marker.isHidden = !midi.isMappingMode
            if midi.isMappingMode { marker.refresh() }
        }
        for parameter in parameters { parameter.showMapping(midi) }
    }

    @objc private func selectBlend() {
        let mode = FXBlendMode.allCases[blend.indexOfSelectedItem]
        showBlend(mode)
        model.update(id) { $0.blendMode = mode }
    }

    /// The width Mix takes: its least, growing with the window once the name has room.
    private static func mixWidth(rowWidth: CGFloat) -> CGFloat {
        min(220, max(120, rowWidth - FXLook.indent - 160 - 140))
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let controlHeight = FXLook.controlHeight
        let y = (FXLook.rowHeight - controlHeight) / 2
        remove.frame = NSRect(x: width - FXLook.padding - 18, y: y, width: 18, height: 18)
        blend.frame = NSRect(x: remove.frame.minX - 6 - 66, y: y, width: 66, height: controlHeight)
        let mixWidth = Self.mixWidth(rowWidth: width)
        mix.frame = NSRect(x: blend.frame.minX - 8 - mixWidth, y: y, width: mixWidth, height: controlHeight)
        enabled.frame = NSRect(x: mix.frame.minX - 8 - 30, y: y, width: 30, height: controlHeight)
        disclosure.frame = NSRect(x: 15, y: 4, width: 16, height: 20)
        title.frame = NSRect(x: 0, y: 0, width: max(FXLook.indent, enabled.frame.minX - 6), height: FXLook.rowHeight)
        title.buttonFrame = disclosure.frame
        if markers.count == 2 {
            markers[0].frame = enabled.frame
            markers[1].frame = mix.frame
        }
        automationMarker?.frame = mix.frame
        var top = FXLook.rowHeight + 3
        for parameter in parameters {
            parameter.frame = NSRect(x: FXLook.indent, y: top, width: width - FXLook.indent - FXLook.padding,
                                     height: parameter.height)
            top += parameter.height
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if isStriped {
            FXLook.stripe.setFill()
            NSRect(x: 0, y: 0, width: bounds.width, height: FXLook.rowHeight).fill()
        }
        guard !parameters.isEmpty else { return }
        FXLook.parameterBackground.setFill()
        NSRect(x: 0, y: FXLook.rowHeight, width: bounds.width, height: bounds.height - FXLook.rowHeight).fill()
        FXLook.hairline.setFill()
        NSRect(x: 0, y: FXLook.rowHeight, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }
}
