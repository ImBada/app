import AppKit
import Combine

/// One of Master Output's faders: the opacity, standing with 1 at the top, or the crossfader,
/// lying with A at the left. A drag anywhere moves the knob there. In input mapping mode a click
/// picks the fader for the next MIDI or OSC input.
final class MasterFaderView: DeckModelView {
    enum Kind { case opacity, crossfade }

    /// Its size across the track.
    static let thickness: CGFloat = 28
    private static let trackWidth: CGFloat = 4
    private static let knobWidth: CGFloat = 22
    /// The knob's size along the track.
    private static let knobLength: CGFloat = 14
    /// How near an end of the crossfader a drag counts as at it.
    private static let snapDistance: CGFloat = 3

    let kind: Kind
    private let viewModel: MasterOutputViewModel
    private let midi: MIDIViewModel
    private(set) var isEditing = false
    /// Stroked on the fader's edge, half outside it.
    let mappingOutline = DeckPanelBackgroundView(cornerRadius: 4, fill: .clear, border: .clear)

    init(kind: Kind, viewModel: MasterOutputViewModel, midi: MIDIViewModel) {
        self.kind = kind
        self.viewModel = viewModel
        self.midi = midi
        super.init(frame: .zero)
        addSubview(mappingOutline)
        // `fader`, not `crossfade`: it moves with every frame of a fade, and only this view follows.
        let value = kind == .opacity ? viewModel.$masterOpacity : viewModel.fader.$value
        value.removeDuplicates().sink { [weak self] _ in self?.needsDisplay = true }.store(in: &subscriptions)
        observe(midi.mappingChanges)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var action: MIDIAction { kind == .opacity ? .masterOpacity : .masterCrossfade }
    private var value: Float { kind == .opacity ? viewModel.masterOpacity : viewModel.fader.value }

    override func reconcile() {
        super.reconcile()
        mappingOutline.showMappingOutline(for: action, store: midi.store)
        let help = midi.store.faderHelp(for: action)
        if toolTip != help { toolTip = help }
    }

    // MARK: Dragging

    override func mouseDown(with event: NSEvent) {
        if midi.isMappingMode {
            midi.selectActionForMapping(action)
            return
        }
        drag(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEditing else { return }
        drag(to: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) { endEditing() }

    /// Moves the knob's middle to `point`.
    func drag(to point: NSPoint) {
        if !isEditing {
            isEditing = true
            needsDisplay = true
        }
        midi.setLocalEditing(action, isEditing: true)
        switch kind {
        case .opacity:
            viewModel.masterOpacity = max(0, min(1, 1 - Float((point.y - Self.knobLength / 2) / travel)))
        case .crossfade:
            let x = point.x - Self.knobLength / 2
            viewModel.crossfade = x < Self.snapDistance ? 0 : x > travel - Self.snapDistance ? 1 : Float(x / travel)
        }
    }

    /// Ends a drag, also one the fader can no longer finish, as when its window closes.
    func endEditing() {
        guard isEditing else { return }
        isEditing = false
        midi.setLocalEditing(action, isEditing: false)
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endEditing() }
    }

    // MARK: Drawing

    /// How far the knob goes.
    private var travel: CGFloat {
        max(1, (kind == .opacity ? bounds.height : bounds.width) - Self.knobLength)
    }

    var knobRect: NSRect {
        let value = CGFloat(max(0, min(1, self.value)))
        switch kind {
        case .opacity:
            return NSRect(x: bounds.midX - Self.knobWidth / 2, y: travel * (1 - value),
                          width: Self.knobWidth, height: Self.knobLength)
        case .crossfade:
            return NSRect(x: travel * value, y: bounds.midY - Self.knobWidth / 2,
                          width: Self.knobLength, height: Self.knobWidth)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let half = Self.trackWidth / 2
        let track = kind == .opacity ? bounds.insetBy(dx: bounds.width / 2 - half, dy: 0)
            : bounds.insetBy(dx: 0, dy: bounds.height / 2 - half)
        NSColor.white.withAlphaComponent(0.15).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        if kind == .crossfade {
            // Where A and B are even.
            NSColor.white.withAlphaComponent(0.3).setFill()
            NSRect(x: bounds.midX - 0.5, y: track.minY - 3, width: 1, height: track.height + 6).fill(using: .sourceOver)
        }
        NSColor.white.withAlphaComponent(isEditing ? 0.95 : 0.75).setFill()
        NSBezierPath(roundedRect: knobRect, xRadius: 3, yRadius: 3).fill()
    }
}
