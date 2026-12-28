import AppKit

/// The strip's top line while a touched knob, fader or pad becomes a control (#336).
@MainActor
final class DashboardWaitingBar: NSView {
    static let height: CGFloat = 34
    private static let padding: CGFloat = 8

    private let dot = NSView()
    private let label = DeckPassiveLabel(font: .systemFont(ofSize: 11.5, weight: .medium), color: .white.withAlphaComponent(0.88))
    /// Beside the picker: the selected control has one like it below.
    private let kindLabel = DeckPassiveLabel("Adds", font: .systemFont(ofSize: 11), color: .white.withAlphaComponent(0.55))
    let kindPicker = SegmentedPicker<DashboardControl.Kind>()
    let moveButton = CueTextButton("Move Here", font: .systemFont(ofSize: 11, weight: .semibold), color: .white,
                                   fill: DashboardLook.purple.withAlphaComponent(0.4), hoverFill: DashboardLook.purple.withAlphaComponent(0.55))
    let doneButton = CueTextButton("Done", fill: .white.withAlphaComponent(0.08), hoverFill: .white.withAlphaComponent(0.16))
    var text: String { label.stringValue }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = DashboardLook.purple.withAlphaComponent(0.16).cgColor
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        label.lineBreakMode = .byTruncatingTail
        moveButton.toolTip = "Take it from there and use it here"
        doneButton.toolTip = "Stop waiting for the controller"
        for view in [dot, label, kindLabel, kindPicker, moveButton, doneButton] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func show(_ waiting: DashboardModel.Waiting, kind: DashboardControl.Kind) {
        kindPicker.update(segments: [
            .init(choice: .knob, title: "Knob", help: "Knobs and faders that you touch become knobs"),
            .init(choice: .fader, title: "Fader", help: "Knobs and faders that you touch become faders"),
        ], selection: kind)
        let taken = waiting.taken
        label.stringValue = taken?.text ?? "Touch a control on your controller"
        toolTip = taken?.text
        dot.layer?.backgroundColor = (taken == nil ? DashboardLook.selection : .systemOrange).cgColor
        for view in [kindLabel, kindPicker] { view.isHidden = taken != nil }
        moveButton.isHidden = taken == nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let midY = bounds.midY
        func place(_ label: NSTextField, x: CGFloat, width: CGFloat) {
            let height = ceil(label.intrinsicContentSize.height)
            label.frame = NSRect(x: x, y: (midY - height / 2).rounded(), width: width, height: height)
        }
        var x = bounds.width - Self.padding
        for button in [doneButton, moveButton] where !button.isHidden {
            x -= button.fittingWidth
            button.setFrame(shape: NSRect(x: x, y: (midY - 10).rounded(), width: button.fittingWidth, height: 20))
            x -= 6
        }
        if !kindPicker.isHidden {
            x -= kindPicker.preferredWidth
            kindPicker.frame = NSRect(x: x, y: (midY - 11).rounded(), width: kindPicker.preferredWidth, height: 22)
            let width = ceil(kindLabel.intrinsicContentSize.width) + 2
            x -= width + 4
            place(kindLabel, x: x, width: width)
            x -= 8
        }
        dot.frame = NSRect(x: Self.padding + 2, y: (midY - 3).rounded(), width: 6, height: 6)
        let labelX = dot.frame.maxX + 6
        place(label, x: labelX, width: max(x - labelX, 0))
    }
}

extension DashboardModel.TakenInput {
    /// "CC 1: Deck 1 · Volume uses it".
    var text: String { map.text(usedBy: users) }
}

extension MIDIMap {
    func text(usedBy users: [MIDIMappingStore.InputUser]) -> String {
        let names = users.map(\.name)
        guard let first = names.first else { return shortInput }
        return "\(shortInput): " + (names.count == 1 ? "\(first) uses it" : "\(first) and \(names.count - 1) more use it")
    }
}

extension MIDIMappingStore.InputUser {
    /// "Deck 1 · Volume" or "Master · Blur · Mix".
    var name: String {
        if let clip = map.clip, let library = ClipLibraries.shared.library(deck) { return "\(library.title) · \(clip.name)" }
        guard case .action(let action) = map.target else { return map.target.title }
        return DashboardTarget.app(AppControlTarget(surface: deck, action: action)).title
    }
}
