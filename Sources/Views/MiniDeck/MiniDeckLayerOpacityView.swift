import AppKit
import Combine

/// The mini deck's Master Layers opacity and show/hide, beside the video as on Master Output:
/// the value, a vertical bar, then the eye button under it. A drag on the bar sets the opacity
/// where the pointer is; a right-click sets it back to 100. Both map to MIDI, OSC or keys: in
/// input mapping mode a click picks them for the next input.
final class MiniDeckLayerOpacityView: DeckModelView {
    static let width: CGFloat = MiniDeckWindowRootView.buttonSize.width
    static let barWidth: CGFloat = 18
    static let labelHeight: CGFloat = 12
    private static let buttonGap: CGFloat = 4
    private static let font = NSFont.monospacedSystemFont(ofSize: 8, weight: .semibold)

    private let deck: MiniDeckController
    private let master: MasterOutputViewModel
    private var midi: MIDIViewModel { deck.midi }
    private let valueLabel = DeckPassiveLabel(font: font, color: .white.withAlphaComponent(0.7))
    private let track = MiniDeckVerticalBar()
    /// Stroked on the bar's edge, half outside it.
    let mappingOutline = DeckPanelBackgroundView(cornerRadius: 3, fill: .clear, border: .clear)
    let layerButton: MappableControlButton
    private(set) var isEditing = false

    /// `master` is the deck's, watched for its layer.
    init(deck: MiniDeckController, master: MasterOutputViewModel) {
        self.deck = deck
        self.master = master
        // It watches `master` but reads and changes the layer through the deck.
        assert(deck.master === master, "set the deck's master before making its views")
        layerButton = MappableControlButton(action: .layerVisible, midi: deck.midi) { [weak deck] in
            deck?.toggleLayerVisible()
        }
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 100))
        valueLabel.alignment = .center
        track.fillColor = .white.withAlphaComponent(0.3)
        mappingOutline.autoresizingMask = []
        addSubview(valueLabel)
        addSubview(track)
        addSubview(mappingOutline)
        addSubview(layerButton)
        observe(master.$layerStack)
        // The eye turns while its press waits for Quantize.
        observe(master.quantizer.changes)
        observe(midi.mappingChanges)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func reconcile() {
        super.reconcile()
        let layer = deck.layer
        let layersOn = master.layerStack.isEnabled
        let opacity = layer?.opacity ?? 1
        track.value = CGFloat(opacity)
        valueLabel.stringValue = "\(Int((opacity * 100).rounded()))"
        let dims = layer == nil || !layersOn
        track.alphaValue = dims ? 0.45 : 1
        valueLabel.alphaValue = dims ? 0.45 : 1

        let store = midi.store
        let action = MIDIAction.layerOpacity
        mappingOutline.showMappingOutline(for: action, store: store)
        let help: String
        if store.pendingAction == action {
            help = "Move a MIDI CC or OSC control to assign..."
        } else if store.isMappingMode {
            help = "Click to assign MIDI CC/OSC → \(action.rawValue)"
        } else {
            let mapping = store.displayString(for: action).map { " — \($0)" } ?? ""
            help = layersOn
                ? "Layer opacity\(mapping) · Right-click to reset to 100"
                : "Layer opacity\(mapping) · Master Layers is off, so this mini deck is not in Master Output"
        }
        if toolTip != help { toolTip = help }

        let enabled = layer.flatMap { master.waitingLayerLook(id: $0.id) } ?? layer?.enabled ?? true
        layerButton.isActive = enabled && layersOn && layer != nil
        layerButton.setSymbol(enabled ? "eye" : "eye.slash", pointSize: 11)
        layerButton.help = !layersOn ? "Master Layers is off, so this mini deck is not in Master Output"
            : enabled ? "Hide Layer in Master Output" : "Show Layer in Master Output"
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let button = MiniDeckWindowRootView.buttonSize
        layerButton.setFrame(shape: NSRect(x: ((bounds.width - button.width) / 2).rounded(),
                                           y: max(0, bounds.height - button.height),
                                           width: button.width, height: button.height))
        valueLabel.frame = NSRect(x: -6, y: 0, width: bounds.width + 12, height: Self.labelHeight)
        let barTop = Self.labelHeight + 2
        track.frame = NSRect(x: ((bounds.width - Self.barWidth) / 2).rounded(), y: barTop, width: Self.barWidth,
                             height: max(0, bounds.height - button.height - Self.buttonGap - barTop))
        mappingOutline.frame = track.frame.insetBy(dx: 2, dy: 0)
    }

    // MARK: Mouse

    /// Ends a drag the bar can no longer finish.
    func endEditing() {
        guard isEditing else { return }
        isEditing = false
        midi.setLocalEditing(.layerOpacity, isEditing: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endEditing() }
    }

    override func mouseDown(with event: NSEvent) {
        // Only the value and the bar set the opacity, not the gap over the button.
        guard convert(event.locationInWindow, from: nil).y <= track.frame.maxY else { return }
        if midi.isMappingMode {
            midi.selectActionForMapping(.layerOpacity)
            return
        }
        drag(to: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEditing else { return }
        drag(to: event)
    }

    override func mouseUp(with event: NSEvent) { endEditing() }

    override func rightMouseDown(with event: NSEvent) {
        // Not over the gap or the eye button, which pass right-clicks up.
        guard convert(event.locationInWindow, from: nil).y <= track.frame.maxY,
              !midi.isMappingMode else { return }
        deck.setLayerOpacity(1)
    }

    private func drag(to event: NSEvent) {
        guard deck.layer != nil else { return }
        if !isEditing {
            isEditing = true
            midi.setLocalEditing(.layerOpacity, isEditing: true)
        }
        let y = track.convert(event.locationInWindow, from: nil).y
        let value = 1 - min(1, max(0, y / max(track.bounds.height, 1)))
        deck.setLayerOpacity(Float(value))
    }
}

/// A vertical bar filled from the bottom to `value`, with a knob at the top of the fill.
final class MiniDeckVerticalBar: NSView {
    var value: CGFloat = 1 { didSet { if value != oldValue { needsDisplay = true } } }
    var fillColor: NSColor = .systemCyan.withAlphaComponent(0.4) { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width
        let h = bounds.height
        let fillHeight = h * min(1, max(0, value))
        let track = NSRect(x: 2, y: 0, width: w - 4, height: h)
        let trackPath = NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3)
        NSColor.black.withAlphaComponent(0.5).setFill()
        trackPath.fill()
        NSColor.white.withAlphaComponent(0.15).setStroke()
        trackPath.lineWidth = 1
        trackPath.stroke()
        fillColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: 2, y: h - fillHeight, width: w - 4, height: fillHeight),
                     xRadius: 3, yRadius: 3).fill()
        let knobY = max(1, min(h - 5, h - fillHeight))
        NSColor.white.withAlphaComponent(0.8).setFill()
        NSBezierPath(roundedRect: NSRect(x: 1, y: knobY, width: w - 2, height: 4), xRadius: 2, yRadius: 2).fill()
    }
}
