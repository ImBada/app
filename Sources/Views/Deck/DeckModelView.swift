import AppKit
import Combine

/// A flipped view drawn from its models. It follows chosen `@Published` values and
/// updates once on the next main-queue turn after any of them changes.
class DeckModelView: NSView {
    var subscriptions: Set<AnyCancellable> = []
    /// Whether an update waits for the next turn.
    var needsReconcile = false

    override var isFlipped: Bool { true }

    /// Updates the view after each value `publisher` sends.
    func observe<P: Publisher>(_ publisher: P) where P.Failure == Never {
        publisher
            .sink { [weak self] _ in self?.setNeedsReconcile() }
            .store(in: &subscriptions)
    }

    /// `@Published` sends before the value is stored, so the view reads it on the next turn.
    func setNeedsReconcile() {
        guard !needsReconcile else { return }
        needsReconcile = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconcile else { return }
            self.reconcile()
        }
    }

    /// Brings the view up to date with its models. Subclasses call super first.
    func reconcile() {
        needsReconcile = false
    }
}

/// A one-line text label that never takes the mouse, so clicks reach the view under it.
final class DeckPassiveLabel: NSTextField {
    convenience init(_ text: String = "", font: NSFont, color: NSColor) {
        self.init(labelWithString: text)
        self.font = font
        textColor = color
        lineBreakMode = .byClipping
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension NSView {
    /// Sets the frame SwiftUI gave the control; a rounded button reaches past it for its border.
    func setFrame(shape rect: NSRect) {
        if let button = self as? RoundedControlButton {
            button.place(in: rect)
        } else {
            frame = rect
        }
    }

    /// Places a label's text in `rect` as SwiftUI places a Text: its origin on device
    /// pixels and its size rounded up to them, so the text never truncates.
    func placeLabel(_ label: NSView, textRect rect: NSRect) {
        let frame = label.frame(forAlignmentRect: rect)
        let scale = window?.backingScaleFactor ?? 2
        label.frame = NSRect(x: (frame.minX * scale).rounded() / scale, y: (frame.minY * scale).rounded() / scale,
                             width: (frame.width * scale).rounded(.up) / scale,
                             height: (frame.height * scale).rounded(.up) / scale)
    }

    /// Places a one-line label's text centered in `rect`.
    func placeLabel(_ label: NSView, centeredIn rect: NSRect) {
        let size = label.textSize
        placeLabel(label, textRect: NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                           width: size.width, height: size.height))
    }

    /// A label's text size: its fitting size without the alignment insets.
    var textSize: NSSize {
        alignmentRect(forFrame: NSRect(origin: .zero, size: fittingSize)).size
    }
}

/// A SwiftUI rounded panel's background: filled, with its border stroked on the edge and half
/// of the border outside, which a view's own drawing can't reach. Add it as the first subview.
final class DeckPanelBackgroundView: NSView {
    private let shape = CAShapeLayer()
    private let radius: CGFloat

    init(cornerRadius: CGFloat, fill: NSColor, border: NSColor) {
        radius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        autoresizingMask = [.width, .height]
        shape.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "fillColor": NSNull(),
                         "strokeColor": NSNull(), "lineWidth": NSNull()]
        layer?.addSublayer(shape)
        setColors(fill: fill, border: border)
    }

    func setColors(fill: NSColor, border: NSColor, lineWidth: CGFloat = 1) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            shape.fillColor = fill.cgColor
            shape.strokeColor = border.cgColor
        }
        shape.lineWidth = lineWidth
    }

    /// Outlines a fader in input mapping mode: hidden outside mapping mode, orange while
    /// waiting for input, green once mapped.
    func showMappingOutline(for action: MIDIAction, store: MIDIMappingStore) {
        isHidden = !store.isMappingMode
        guard store.isMappingMode else { return }
        let pending = store.pendingAction == action
        let border: NSColor = pending ? .systemOrange
            : store.hasMapping(for: action) ? .systemGreen.withAlphaComponent(0.6) : .systemOrange.withAlphaComponent(0.4)
        setColors(fill: .clear, border: border, lineWidth: pending ? 2 : 1)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        shape.frame = bounds
        shape.path = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}

extension MIDIMappingStore {
    /// A mappable fader's tooltip: its action with what it is mapped to, or what to do in input mapping mode.
    func faderHelp(for action: MIDIAction) -> String {
        if pendingAction == action { return "Move a MIDI CC or OSC control to assign..." }
        if isMappingMode { return "Click to assign MIDI CC/OSC → \(action.rawValue)" }
        return displayString(for: action).map { "\(action.rawValue) — \($0)" } ?? action.rawValue
    }
}
