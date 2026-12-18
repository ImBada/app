import AppKit
import Combine

// MARK: - Rate bar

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
        let reach = DeckPlaybackRate.reachLabel(for: settings.miniDeckPlaybackRateRange)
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
        player.setBasePlaybackRate(DeckPlaybackRate.rate(forNormalizedPosition: position, in: settings.miniDeckPlaybackRateRange))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        let track = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        NSColor.black.withAlphaComponent(0.45).setFill()
        track.fill()

        let position = CGFloat(DeckPlaybackRate.normalizedPosition(for: player.basePlaybackRate,
                                                                   in: settings.miniDeckPlaybackRateRange))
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

// MARK: - Layer opacity and show/hide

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

    private let deckNumber: Int
    private let master: MasterOutputViewModel
    private let midi: MIDIViewModel
    private let valueLabel = DeckPassiveLabel(font: font, color: .white.withAlphaComponent(0.7))
    private let track = MiniDeckVerticalBar()
    /// Stroked on the bar's edge, half outside it.
    let mappingOutline = DeckPanelBackgroundView(cornerRadius: 3, fill: .clear, border: .clear)
    let layerButton: MappableControlButton
    private(set) var isEditing = false

    init(deckNumber: Int, master: MasterOutputViewModel, midi: MIDIViewModel) {
        self.deckNumber = deckNumber
        self.master = master
        self.midi = midi
        layerButton = MappableControlButton(action: .layerVisible, midi: midi) { [weak master] in
            guard let master, let id = master.regularLayer(forDeck: deckNumber)?.id else { return }
            master.toggleLayerEnabled(id: id)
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
        observe(midi.mappingChanges)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var deckLayer: MasterRegularLayer? { master.regularLayer(forDeck: deckNumber) }

    override func reconcile() {
        super.reconcile()
        let layer = deckLayer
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

        let enabled = layer?.enabled ?? true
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
              !midi.isMappingMode, let id = deckLayer?.id else { return }
        master.setLayerOpacity(id: id, opacity: 1)
    }

    private func drag(to event: NSEvent) {
        guard let id = deckLayer?.id else { return }
        if !isEditing {
            isEditing = true
            midi.setLocalEditing(.layerOpacity, isEditing: true)
        }
        let y = track.convert(event.locationInWindow, from: nil).y
        let value = 1 - min(1, max(0, y / max(track.bounds.height, 1)))
        master.setLayerOpacity(id: id, opacity: Float(value))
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
