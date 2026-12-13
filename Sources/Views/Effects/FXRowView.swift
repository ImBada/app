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

private final class FXDragTitle: NSView {
    let title: DeckPassiveLabel
    var drag: (NSEvent, Bool) -> Void = { _, _ in }
    private var dragging = false

    init(effect: FXInstance, model: EffectsViewModel) {
        title = DeckPassiveLabel(effect.definition.displayName, font: .systemFont(ofSize: 13, weight: .semibold),
                                 color: .labelColor)
        super.init(frame: .zero)
        title.lineBreakMode = .byTruncatingTail
        addSubview(title)
        toolTip = "Drag to reorder · Right-click to reset"
        let reset = NSMenu()
        let id = effect.id
        reset.addItem(DeckClosureMenuItem(title: "Reset \(effect.definition.displayName)") { model.reset(id) })
        menu = reset
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        title.frame = NSRect(x: 20, y: 6, width: bounds.width - 20, height: 18)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.34).setFill()
        for x in [3, 7] {
            for y in [10, 14, 18] {
                NSRect(x: x, y: y, width: 2, height: 2).fill()
            }
        }
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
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

final class FXRowView: NSView {
    let id: UUID
    private let model: EffectsViewModel
    private let title: FXDragTitle
    let disclosure: ToolbarControlButton
    let enabled = RoundedControlButton(frame: .zero)
    private var isOn = false
    let mix: FXSlider
    private let mixLabel = NSTextField(labelWithString: "Mix")
    let blend = NSPopUpButton(frame: .zero, pullsDown: false)
    private let remove = ToolbarControlButton(symbol: "xmark", pointSize: 10, weight: .semibold)
    let parameters: [FXParameterView]
    var drag: (NSEvent, Bool) -> Void = { _, _ in }
    var height: CGFloat { parameters.isEmpty ? 46 : 64 + parameters.reduce(0) { $0 + $1.height } }
    override var isFlipped: Bool { true }

    init(effect: FXInstance, model: EffectsViewModel) {
        let id = effect.id
        self.id = id
        self.model = model
        title = FXDragTitle(effect: effect, model: model)
        let expanded = model.expanded.contains(id)
        disclosure = ToolbarControlButton(symbol: expanded ? "chevron.down" : "chevron.right", pointSize: 10, weight: .bold)
        parameters = expanded ? effect.definition.parameters.map {
            FXParameterView(parameter: $0, effect: effect, model: model)
        } : []
        mix = FXSlider(range: 0...1, value: effect.mix, format: .percent) { value in
            model.update(id) { $0.mix = value }
        }
        super.init(frame: .zero)
        title.drag = { [weak self] event, final in self?.drag(event, final) }
        disclosure.isEnabled = !effect.definition.parameters.isEmpty
        disclosure.onPress = { model.toggleDisclosure(id) }
        disclosure.toolTip = disclosure.isEnabled ? "Show or hide parameters" : "No parameters"
        enabled.cornerRadius = 2
        enabled.bordersInside = true
        enabled.onPress = { [weak self] in
            guard let self else { return }
            let on = !self.isOn
            model.update(id) { $0.enabled = on }
            self.setEnabled(on)
        }
        setEnabled(effect.enabled)
        mixLabel.font = .systemFont(ofSize: 11, weight: .medium)
        mixLabel.textColor = .secondaryLabelColor
        blend.controlSize = .small
        blend.font = .systemFont(ofSize: 12)
        blend.addItems(withTitles: FXBlendMode.allCases.map(\.title))
        blend.selectItem(withTitle: effect.blendMode.title)
        blend.target = self
        blend.action = #selector(selectBlend)
        remove.onPress = { model.remove(id) }
        remove.toolTip = "Remove effect"
        [title, disclosure, enabled, mixLabel, mix, blend, remove].forEach { addSubview($0) }
        parameters.forEach { addSubview($0) }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func setEnabled(_ on: Bool) {
        isOn = on
        enabled.setText(on ? "ON" : "OFF", font: .systemFont(ofSize: 10, weight: .bold),
                        color: on ? .systemCyan : .secondaryLabelColor)
        enabled.fillColor = on ? .systemCyan.withAlphaComponent(0.13) : .white.withAlphaComponent(0.03)
        enabled.borderColor = on ? .systemCyan.withAlphaComponent(0.45) : .white.withAlphaComponent(0.12)
        title.title.textColor = on ? .labelColor : .secondaryLabelColor
        needsDisplay = true
    }

    @objc private func selectBlend() {
        let mode = FXBlendMode.allCases[blend.indexOfSelectedItem]
        model.update(id) { $0.blendMode = mode }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let toggleX = min(233, floor(width * 0.35))
        disclosure.frame = NSRect(x: 6, y: 10, width: 23, height: 26)
        title.frame = NSRect(x: 33, y: 8, width: toggleX - 39, height: 30)
        enabled.frame = NSRect(x: toggleX, y: 12, width: 39, height: 22)
        mixLabel.frame = NSRect(x: toggleX + 55, y: 15, width: 24, height: 16)
        mix.frame = NSRect(x: toggleX + 81, y: 11, width: width - toggleX - 232, height: 24)
        blend.frame = NSRect(x: width - 139, y: 11, width: 102, height: 24)
        remove.frame = NSRect(x: width - 32, y: 10, width: 26, height: 26)
        var y: CGFloat = 54
        for parameter in parameters {
            parameter.frame = NSRect(x: 53, y: y, width: width - 82, height: parameter.height)
            y += parameter.height
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.035).setFill()
        bounds.fill()
        NSColor.white.withAlphaComponent(0.045).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 46).fill()
        NSColor.white.withAlphaComponent(0.08).setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
        if isOn {
            NSColor.systemCyan.withAlphaComponent(0.8).setFill()
            NSRect(x: 0, y: 0, width: 2, height: 46).fill()
        }
    }
}
