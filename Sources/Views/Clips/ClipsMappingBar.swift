import AppKit

/// The line at the window's bottom while inputs are mapped: what waits for one, and what uses it already.
@MainActor
final class ClipsMappingBar: NSView {
    static let height: CGFloat = 34
    private static let padding: CGFloat = 8

    private let dot = NSView()
    private let label = DeckPassiveLabel(font: .systemFont(ofSize: 11.5), color: .white.withAlphaComponent(0.66))
    let moveButton = CueTextButton("Move Here", font: .systemFont(ofSize: 11, weight: .semibold), color: .white,
                                   fill: ClipsLook.orange.withAlphaComponent(0.5), hoverFill: ClipsLook.orange.withAlphaComponent(0.65))
    let clearButton = CueTextButton("Clear", color: .white.withAlphaComponent(0.88), fill: .white.withAlphaComponent(0.09), hoverFill: .white.withAlphaComponent(0.17))
    let doneButton = CueTextButton("Done", color: .white.withAlphaComponent(0.88), fill: .white.withAlphaComponent(0.09), hoverFill: .white.withAlphaComponent(0.17))
    var text: String { label.stringValue }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = ClipsLook.orange.withAlphaComponent(0.13).cgColor
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = ClipsLook.orange.cgColor
        moveButton.toolTip = "Take it from there and use it here"
        clearButton.toolTip = "Take its inputs away"
        doneButton.toolTip = "End input mapping"
        for view in [dot, label, moveButton, clearButton, doneButton] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func show(_ model: ClipsModel) {
        let mini = model.mappedMinis.first { $0.store.pendingAction != nil }
        let store = mini?.store ?? model.midi.store
        let target = store.pendingTarget
        let maps = target.map(store.mappings) ?? []
        let taken = model.takenInput
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        func part(_ text: String, isBright: Bool) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: isBright ? .semibold : .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(isBright ? 1 : 0.66), .paragraphStyle: style,
            ])
        }
        let text = NSMutableAttributedString()
        if let taken {
            text.append(part(taken.map.text(usedBy: taken.users), isBright: true))
        } else if let target {
            text.append(part(target.clip?.name ?? "\(MiniDeckNumbers.title(for: store.deck)) · \(target.title)", isBright: true))
            let ask = target.acceptsButtons ? "Press a pad, key or OSC control" : "Move a knob, fader or OSC control"
            text.append(part("  " + (maps.isEmpty ? ask : maps.map(\.shortInput).joined(separator: " / ")), isBright: false))
        } else {
            text.append(part("Click a place to map it. Every \(model.library.selected.kind.title) tab has the same places", isBright: false))
        }
        label.attributedStringValue = text
        toolTip = text.string
        moveButton.isHidden = taken == nil
        clearButton.isHidden = taken != nil || maps.isEmpty
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let midY = bounds.midY
        var x = bounds.width - Self.padding
        for button in [doneButton, clearButton, moveButton] where !button.isHidden {
            x -= button.fittingWidth
            button.setFrame(shape: NSRect(x: x, y: (midY - 10).rounded(), width: button.fittingWidth, height: 20))
            x -= 6
        }
        dot.frame = NSRect(x: Self.padding + 2, y: (midY - 3).rounded(), width: 6, height: 6)
        let height = ceil(label.intrinsicContentSize.height)
        let labelX = dot.frame.maxX + 6
        label.frame = NSRect(x: labelX, y: (midY - height / 2).rounded(), width: max(x - labelX, 0), height: height)
    }
}
