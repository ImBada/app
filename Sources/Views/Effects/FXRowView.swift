import AppKit

extension FXBlendMode: CaseIterable {
    static let allCases: [FXBlendMode] = [
        .normal, .add, .multiply, .screen, .colorBurn, .softLight, .hardLight, .difference, .exclusion, .subtract, .divide
    ]
    var title: String {
        switch self {
        case .normal: return "Normal"
        case .add: return "Add"
        case .multiply: return "Multiply"
        case .screen: return "Screen"
        case .colorBurn: return "Color Burn"
        case .softLight: return "Soft Light"
        case .hardLight: return "Hard Light"
        case .difference: return "Difference"
        case .exclusion: return "Exclusion"
        case .subtract: return "Subtract"
        case .divide: return "Divide"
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
    /// The room the name has, and the room it takes.
    var titleWidths: (room: CGFloat, text: CGFloat) { (title.title.frame.width, title.title.textSize.width) }
    /// In input mapping mode: On/Off and Mix.
    private(set) var markers: [FXMappingMarker] = []
    /// In automation mode: On/Off and Mix.
    private(set) var automationMarkers: [FXAutomationMarker] = []
    /// While the Dashboard links: On/Off and Mix.
    private(set) var linkMarkers: [FXLinkMarker] = []
    private let target: (FXControl) -> FXMappingTarget
    let disclosure: ToolbarControlButton
    let enabled = RoundedControlButton(frame: .zero)
    private(set) var isOn = false
    /// What On/Off shows this turn while its press waits for Quantize (#243), where that is not
    /// what it is.
    private var waitingOn: Bool?
    /// On/Off's pattern (#241), and whether it is in a dark cell now.
    private var gate: FXPatternCurve?
    private var isResting = false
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
        enabled.onPress = { model.pressOnOff(id) }
        mix.toolTip = "Mix"
        for (control, view, name) in [(FXControl.on, enabled as NSView, "On/Off"), (.mix, mix, "Mix")] {
            let menu = NSMenu()
            menu.addItem(DeckClosureMenuItem(title: "Automate \(name)…") { [weak self, weak view] in
                guard let self, let view else { return }
                model.openAutomation(id, control, self.automationMarkers.first { $0.control == control && !$0.isHidden } ?? view)
            })
            if let item = model.dashboardItem(for: target(control)) { menu.addItem(item) }
            view.menu = menu
        }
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
        // The place pad shows and sets what other parameters do.
        if parameters.contains(where: { $0.parameter.box != nil }) {
            for parameter in parameters {
                parameter.didChange = { [weak self, weak parameter] in self?.showParameters(except: parameter) }
            }
        }
        showWaiting()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setEnabled(_ on: Bool) {
        isOn = on
        showSwitch()
        title.title.textColor = .white.withAlphaComponent(on ? 0.92 : 0.4)
        mix.isDimmed = !on
    }

    /// ON or OFF. In a dark cell of its pattern the button says OFF but keeps the blue border:
    /// the effect is on, and the pattern lights it again.
    private func showSwitch() {
        let isOn = waitingOn ?? self.isOn
        let runs = isOn && !isResting
        enabled.setText(runs ? "ON" : "OFF", font: .systemFont(ofSize: 9, weight: .bold),
                        color: runs ? .systemCyan : .white.withAlphaComponent(0.45))
        enabled.fillColor = runs ? .systemCyan.withAlphaComponent(0.13) : .white.withAlphaComponent(0.03)
        enabled.borderColor = isOn ? .systemCyan.withAlphaComponent(0.45) : .white.withAlphaComponent(0.12)
    }

    /// While its press waits for Quantize, On/Off turns between what it is and what it will be.
    func showWaiting() {
        let waitingOn = model.engine.waitingOnLook(id, in: target(.on).scope)
        guard waitingOn != self.waitingOn else { return }
        self.waitingOn = waitingOn
        showSwitch()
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
        showWaiting()
        mix.show(effect.mix)
        showAutomation(of: effect)
        showBlend(effect.blendMode)
        for parameter in parameters { parameter.show(effect) }
    }

    private func showParameters(except changed: FXParameterView?) {
        guard let effect = model.chain.effects.first(where: { $0.id == id }) else { return }
        for parameter in parameters where parameter !== changed { parameter.show(effect) }
    }

    // MARK: Automation

    private func showAutomation(of effect: FXInstance) {
        mix.setAutomation(effect.automations[.mix].flatMap { $0.isOn ? $0 : nil }, seed: FXAutomationCurve.seed(for: .mix))
        // Turned off by hand it stays off, and with every cell dark too: neither moves.
        let curve = effect.enabled ? effect.gateCurve : nil
        let wasMoving = gate != nil
        gate = curve?.fixedValue == nil ? curve : nil
        if let gate {
            // The link starts with the next frame; until then the cell playing now.
            if !wasMoving { setResting(!gate.isLit(atBeats: model.engine.beatClock.automationBeats)) }
        } else {
            setResting(curve != nil)
        }
        for marker in automationMarkers { marker.show(effect) }
    }

    private func setResting(_ isResting: Bool) {
        guard isResting != self.isResting else { return }
        self.isResting = isResting
        showSwitch()
    }

    /// On/Off, Mix or a parameter moves with the beat or the sound.
    var isAutomated: Bool { gate != nil || mix.isAutomated || parameters.contains(where: \.isAutomated) }

    func showMoving(atBeats beats: Double, sound: AudioReading? = nil) {
        if let gate { setResting(!gate.isLit(atBeats: beats)) }
        mix.showMoving(atBeats: beats, sound: sound)
        for parameter in parameters where parameter.isAutomated { parameter.showMoving(atBeats: beats, sound: sound) }
    }

    /// Covers On/Off, Mix and the parameters that can move with the beat in automation mode.
    func showAutomationMode() {
        let isOn = model.isAutomating
        let effect = model.chain.effects.first { $0.id == id }
        if isOn, automationMarkers.isEmpty {
            let id = self.id
            let model = self.model
            automationMarkers = [FXControl.on, .mix].map { control in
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
            marker.isHidden = !isOn
            if isOn, let effect { marker.show(effect) }
        }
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

    /// Covers On/Off, Mix and the parameters while the Dashboard links one of its controls.
    func showLinking() {
        let isLinking = model.isLinking
        if isLinking, linkMarkers.isEmpty, let dashboards = model.dashboards {
            linkMarkers = [FXControl.on, .mix].map { FXLinkMarker(target: target($0), dashboards: dashboards) }
            linkMarkers.forEach(addSubview)
            needsLayout = true
        }
        for marker in linkMarkers {
            if isLinking { marker.refresh() } else { marker.isHidden = true }
        }
        for parameter in parameters { parameter.showLinking() }
    }

    @objc private func selectBlend() {
        let mode = FXBlendMode.allCases[blend.indexOfSelectedItem]
        showBlend(mode)
        model.update(id) { $0.blendMode = mode }
    }

    /// As wide as the longest mode.
    private static let blendWidth: CGFloat = 78

    /// The width Mix takes: its least, growing with the window once the name has room.
    private static func mixWidth(rowWidth: CGFloat) -> CGFloat {
        min(220, max(120, rowWidth - FXLook.indent - 160 - 152))
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let controlHeight = FXLook.controlHeight
        let y = (FXLook.rowHeight - controlHeight) / 2
        remove.frame = NSRect(x: width - FXLook.padding - 18, y: y, width: 18, height: 18)
        blend.frame = NSRect(x: remove.frame.minX - 6 - Self.blendWidth, y: y, width: Self.blendWidth, height: controlHeight)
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
        if automationMarkers.count == 2 {
            automationMarkers[0].frame = enabled.frame
            automationMarkers[1].frame = mix.frame
        }
        if linkMarkers.count == 2 {
            linkMarkers[0].frame = enabled.frame
            linkMarkers[1].frame = mix.frame
        }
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
