import AppKit
import Combine

/// The mini deck's rate: a thin horizontal bar, 0% in the middle, its name on the left and the
/// offset on the right. A drag sets the rate where the pointer is; a right-click resets it. In
/// input mapping mode a click picks the rate for the next MIDI or OSC control.
final class MiniDeckRateBarView: DeckModelView {
    static let height: CGFloat = 14
    private static let font = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
    private static let labelFont = NSFont.systemFont(ofSize: 9, weight: .medium)

    private let player: PlayerViewModel
    private let midi: MIDIViewModel
    private let settings: AppSettings
    private(set) var isEditing = false
    private var isHovering = false
    private var hoverArea: NSTrackingArea?
    /// Stroked on the bar's edge, half outside it.
    let mappingOutline = DeckPanelBackgroundView(cornerRadius: 3, fill: .clear, border: .clear)

    init(player: PlayerViewModel, midi: MIDIViewModel, settings: AppSettings) {
        self.player = player
        self.midi = midi
        self.settings = settings
        super.init(frame: NSRect(x: 0, y: 0, width: 120, height: Self.height))
        // Placed in `layout()`; no autoresizing that a narrow bar can't satisfy.
        mappingOutline.autoresizingMask = []
        addSubview(mappingOutline)
        player.$basePlaybackRate
            .sink { [weak self] _ in self?.needsDisplay = true }
            .store(in: &subscriptions)
        observe(settings.$miniDeckPlaybackRateRangePercent)
        observe(midi.mappingChanges)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        mappingOutline.frame = bounds
    }

    override func reconcile() {
        super.reconcile()
        let store = midi.store
        let action = MIDIAction.playbackRate
        mappingOutline.showMappingOutline(for: action, store: store)
        let reach = DeckPlaybackRate.reachLabel(for: player.rateRange)
        let help: String
        if store.pendingAction == action {
            help = "Move a MIDI CC or OSC control to assign..."
        } else if store.isMappingMode {
            help = "Click to assign MIDI CC/OSC → \(action.rawValue)"
        } else if let mapping = store.displayString(for: action) {
            help = "Playback rate \(reach) — \(mapping) · Right-click to reset to 0%"
        } else {
            help = "Playback rate \(reach) · Right-click to reset to 0%"
        }
        if toolTip != help { toolTip = help }
        needsDisplay = true
    }

    /// The rate offset in percent the bar shows.
    var percent: Float { (player.basePlaybackRate - DeckPlaybackRate.defaultRate) * 100 }

    // MARK: Mouse

    /// Ends a drag the bar can no longer finish.
    func endEditing() {
        guard isEditing else { return }
        isEditing = false
        midi.setLocalEditing(.playbackRate, isEditing: false)
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            endEditing()
            isHovering = false
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { isHovering = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        if midi.isMappingMode {
            midi.selectActionForMapping(.playbackRate)
            return
        }
        drag(toX: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEditing else { return }
        drag(toX: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) { endEditing() }

    override func rightMouseDown(with event: NSEvent) {
        guard !midi.isMappingMode else { return }
        player.setBasePlaybackRate(DeckPlaybackRate.defaultRate)
    }

    /// Sets the rate for a pointer `x` points from the leading edge: the middle is 0%.
    func drag(toX x: CGFloat) {
        if !isEditing {
            isEditing = true
            midi.setLocalEditing(.playbackRate, isEditing: true)
        }
        let position = Float(min(1, max(0, x / max(bounds.width, 1))))
        player.setBasePlaybackRate(DeckPlaybackRate.rate(forNormalizedPosition: position, in: player.rateRange))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        let track = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        NSColor.black.withAlphaComponent(0.45).setFill()
        track.fill()

        let position = CGFloat(DeckPlaybackRate.normalizedPosition(for: player.basePlaybackRate,
                                                                   in: player.rateRange))
        let knobX = (position * rect.width).rounded()
        let centerX = (rect.width / 2).rounded()
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        if abs(position - 0.5) > 0.001 {
            NSColor.systemOrange.withAlphaComponent(0.35).setFill()
            NSRect(x: min(centerX, knobX), y: 0, width: abs(knobX - centerX), height: rect.height).fill()
        }
        NSColor.white.withAlphaComponent(0.3).setFill()
        NSRect(x: centerX, y: 2, width: 1, height: rect.height - 4).fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.08).setStroke()
        track.lineWidth = 1
        track.stroke()

        let percent = percent
        let value = NSAttributedString(string: String(format: "%+.1f%%", percent), attributes: [
            .font: Self.font,
            .foregroundColor: abs(percent) < 0.05 ? NSColor.white.withAlphaComponent(0.7) : NSColor.systemOrange,
        ])
        let valueSize = value.size()
        let label = NSAttributedString(string: "Rate", attributes: [
            .font: Self.labelFont, .foregroundColor: NSColor.white.withAlphaComponent(0.5),
        ])
        let labelSize = label.size()
        // A bar too narrow for both shows neither; its tooltip and fill still tell the rate.
        if 5 + labelSize.width + 6 + valueSize.width + 5 <= rect.width {
            label.draw(at: NSPoint(x: 5, y: ((rect.height - labelSize.height) / 2).rounded()))
            value.draw(at: NSPoint(x: rect.width - 5 - valueSize.width, y: ((rect.height - valueSize.height) / 2).rounded()))
        }

        let knob = NSRect(x: min(max(knobX - 1, 1), rect.width - 3), y: 1, width: 2, height: rect.height - 2)
        (isHovering || isEditing ? NSColor.systemOrange : NSColor.white.withAlphaComponent(0.9)).setFill()
        NSBezierPath(roundedRect: knob, xRadius: 1, yRadius: 1).fill()
    }
}
