import AppKit

/// Segmented `OFF | ON` switch in a window's header: Layers and the Dashboard's.
final class OnOffSwitch: NSView {
    static let size = NSSize(width: 72, height: WindowChrome.headerControlHeight)

    var isOn = false { didSet { if isOn != oldValue { refresh() } } }
    var onToggle: (Bool) -> Void = { _ in }

    private let offButton = RoundedControlButton(frame: .zero)
    private let onButton = RoundedControlButton(frame: .zero)

    override var isFlipped: Bool { true }
    override var toolTip: String? { didSet { for button in [offButton, onButton] { button.toolTip = toolTip } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for btn in [offButton, onButton] {
            btn.cornerRadius = 4
            btn.bordersInside = true
            btn.borderWidth = 0
            addSubview(btn)
        }
        offButton.onPress = { [weak self] in self?.onToggle(false) }
        onButton.onPress = { [weak self] in self?.onToggle(true) }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.white.withAlphaComponent(0.04).setFill()
        shape.fill()
        NSColor.white.withAlphaComponent(0.08).setStroke()
        shape.stroke()
    }

    override func layout() {
        super.layout()
        let h = bounds.height - 4
        let half = floor((bounds.width - 6) / 2)
        offButton.frame = NSRect(x: 2, y: 2, width: half, height: h)
        onButton.frame = NSRect(x: offButton.frame.maxX + 2, y: 2, width: bounds.width - offButton.frame.maxX - 4, height: h)
    }

    private func refresh() {
        offButton.fillColor = isOn ? .clear : .white.withAlphaComponent(0.13)
        offButton.setText(
            "OFF",
            font: .systemFont(ofSize: 10, weight: .semibold),
            color: .white.withAlphaComponent(isOn ? 0.45 : 0.92)
        )

        onButton.fillColor = isOn ? .systemCyan.withAlphaComponent(0.18) : .clear
        onButton.setText(
            "ON",
            font: .systemFont(ofSize: 10, weight: .semibold),
            color: isOn ? .systemCyan : .white.withAlphaComponent(0.45)
        )
    }
}
