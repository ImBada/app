import AppKit

/// One choice of a few, a segment each on a rounded ground: the source pickers in the BPM Clock's
/// and Timecode's headers. It can't be mapped, so its segments have no borders.
@MainActor
final class SegmentedPicker<Choice: Equatable>: NSView {
    struct Segment: Equatable {
        let choice: Choice
        let title: String
        let help: String
        /// As wide as its title when nil.
        var width: CGFloat?
    }

    var onSelect: (Choice) -> Void = { _ in }
    private var segments: [Segment] = []
    private var buttons: [SegmentedPickerButton] = []

    override var isFlipped: Bool { true }
    /// Its edge passes presses up to the header, which moves the window from the first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    var preferredWidth: CGFloat {
        buttons.reduce(1) { $0 + $1.preferredWidth + 1 }
    }

    func update(segments: [Segment], selection: Choice) {
        if segments != self.segments {
            self.segments = segments
            buttons.forEach { $0.removeFromSuperview() }
            buttons = segments.map { segment in
                let button = SegmentedPickerButton(title: segment.title, help: segment.help, width: segment.width)
                button.onPress = { [weak self] in self?.onSelect(segment.choice) }
                addSubview(button)
                return button
            }
            superview?.needsLayout = true
            needsLayout = true
        }
        for (button, segment) in zip(buttons, segments) { button.isSelected = segment.choice == selection }
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 1
        for button in buttons {
            button.frame = NSRect(x: x, y: 1, width: button.preferredWidth, height: bounds.height - 2)
            x += button.preferredWidth + 1
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.white.withAlphaComponent(0.06).setFill()
        shape.fill()
        NSColor.white.withAlphaComponent(0.08).setStroke()
        shape.stroke()
    }
}

@MainActor
private final class SegmentedPickerButton: RoundedControlButton {
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }
    let preferredWidth: CGFloat
    private let segmentTitle: String

    init(title: String, help: String, width: CGFloat?) {
        segmentTitle = title
        // Room for the title while it is selected.
        preferredWidth = width ?? ceil((title as NSString).size(
            withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)]).width) + 10
        super.init(frame: .zero)
        bordersInside = true
        borderWidth = 0
        borderColor = .clear
        cornerRadius = 4
        toolTip = help
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hoverDidChange() { refresh() }

    private func refresh() {
        fillColor = isSelected ? .white.withAlphaComponent(0.22) : isHovering ? .white.withAlphaComponent(0.08) : .clear
        setText(segmentTitle, font: .systemFont(ofSize: 11, weight: isSelected ? .semibold : .regular),
                color: isSelected ? .white : .white.withAlphaComponent(0.72))
    }
}
