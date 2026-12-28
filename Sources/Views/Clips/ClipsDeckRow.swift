import AppKit

/// "To": the open decks and mini decks, one of which the clips of the Bank shown play on.
@MainActor
final class ClipsDeckRow: NSView {
    private static let buttonSize = NSSize(width: 29, height: 22)
    private static let gap: CGFloat = 4
    private static let groupGap: CGFloat = 11
    private static let padding = NSEdgeInsets(top: 7, left: 8, bottom: 6, right: 8)

    let model: ClipsModel
    private let label = DeckPassiveLabel("To", font: .systemFont(ofSize: 11, weight: .medium), color: .white.withAlphaComponent(0.44))
    private(set) var buttons: [Int: MappableControlButton] = [:]
    let ejectButton = ToolbarControlButton(symbol: "eject.fill", pointSize: 10, weight: .regular, size: NSSize(width: 26, height: 22))

    init(model: ClipsModel) {
        self.model = model
        super.init(frame: .zero)
        ejectButton.onPress = { [weak model] in
            if let model, let number = model.deck(of: model.library.selected) { model.eject(number) }
        }
        addSubview(label)
        addSubview(ejectButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// The deck that is chosen is there too while it is closed, dimmed.
    private var numbers: [Int] {
        let chosen = model.deck(of: model.library.selected)
        return Set(model.decks.keys).union(chosen.map { [$0] } ?? []).sorted()
    }

    func update() {
        let numbers = numbers
        for (number, button) in buttons where !numbers.contains(number) {
            button.removeFromSuperview()
            buttons[number] = nil
        }
        let chosen = model.deck(of: model.library.selected)
        for number in numbers {
            let button = buttons[number] ?? makeButton(for: number)
            let isChosen = number == chosen
            let isOpen = model.decks[number] != nil
            button.isActive = isChosen
            button.setText(MiniDeckNumbers.isMini(number) ? MiniDeckNumbers.badge(for: number) : "\(number)",
                           font: .systemFont(ofSize: 11, weight: .bold), color: isChosen ? ClipsLook.cyan : .white.withAlphaComponent(0.78))
            button.alphaValue = isOpen ? 1 : 0.4
            let title = MiniDeckNumbers.title(for: number)
            button.help = isOpen ? "This tab’s clips play on \(title)" : "\(title) is closed"
        }
        let player = chosen.flatMap { model.decks[$0] }
        ejectButton.isEnabled = player.map { $0.isVideoLoaded || $0.isLiveExternalInputActive } ?? false
        ejectButton.toolTip = chosen.map { "Eject \(MiniDeckNumbers.title(for: $0))" }
        needsLayout = true
    }

    private func makeButton(for number: Int) -> MappableControlButton {
        let button = MappableControlButton(clip: .deck(number), midi: model.midi) { [weak model] in model?.setDeck(number) }
        button.bordersInside = true
        button.activeBorderColor = ClipsLook.cyan
        buttons[number] = button
        addSubview(button)
        return button
    }

    /// Goes on in another line where the window is narrow. `place` gets every button's frame.
    @discardableResult
    private func arrange(width: CGFloat, place: (NSView, NSRect) -> Void = { _, _ in }) -> CGFloat {
        let labelWidth = ceil(label.intrinsicContentSize.width) + 4
        let left = Self.padding.left + 2 + labelWidth + 2
        var origin = NSPoint(x: left, y: Self.padding.top)
        func add(_ view: NSView, size: NSSize, gap: CGFloat) {
            var x = origin.x == left ? left : origin.x + gap
            if x + size.width > width - Self.padding.right, origin.x > left {
                origin.y += size.height + Self.gap
                x = left
            }
            place(view, NSRect(x: x, y: origin.y, width: size.width, height: size.height))
            origin.x = x + size.width
        }
        var last: Int?
        for number in buttons.keys.sorted() {
            let startsMinis = MiniDeckNumbers.isMini(number) && last.map { !MiniDeckNumbers.isMini($0) } ?? false
            add(buttons[number]!, size: Self.buttonSize, gap: startsMinis ? Self.groupGap : Self.gap)
            last = number
        }
        add(ejectButton, size: ejectButton.size, gap: Self.gap)
        return origin.y + Self.buttonSize.height + Self.padding.bottom
    }

    func height(forWidth width: CGFloat) -> CGFloat { arrange(width: width) }

    override func layout() {
        super.layout()
        let size = label.intrinsicContentSize
        label.frame = NSRect(x: Self.padding.left, y: Self.padding.top + ((Self.buttonSize.height - size.height) / 2).rounded(),
                             width: ceil(size.width) + 4, height: ceil(size.height))
        arrange(width: bounds.width) { view, frame in view.setFrame(shape: frame) }
    }
}
