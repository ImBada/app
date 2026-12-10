import AppKit
import Combine

/// How far the hot cue row has unfolded, in points. The window layout moves it every frame.
@MainActor
final class HotCuePresentation: ObservableObject {
    /// The row's height with its spacing: what the window grows by.
    static let expandedHeight: CGFloat = 36
    @Published private(set) var revealHeight: CGFloat = 0

    var progress: CGFloat { revealHeight / Self.expandedHeight }

    func reveal(to height: CGFloat) {
        guard revealHeight != height else { return }
        revealHeight = height
    }
}

/// The optional hot cue row under the deck: "HOT CUES" and SHIFT across the video's width,
/// then the eight pads across the rest.
final class DeckHotCueRowView: DeckModelView {
    static let height: CGFloat = 26
    private static let spacing: CGFloat = 10
    private static let padSpacing: CGFloat = 4

    let player: PlayerViewModel
    let midi: MIDIViewModel
    let titleLabel = NSTextField(labelWithString: "")
    let shiftButton: DeckHotCueShiftButton
    let pads: [DeckHotCuePad]

    /// How wide the label and SHIFT are: the video's width, so the pads start under the controls.
    var labelWidth: CGFloat = 0 {
        didSet { if labelWidth != oldValue { needsLayout = true } }
    }

    init(player: PlayerViewModel, midi: MIDIViewModel) {
        self.player = player
        self.midi = midi
        shiftButton = DeckHotCueShiftButton(midi: midi)
        pads = MIDIAction.hotCueActions.enumerated().map { index, action in
            DeckHotCuePad(index: index, action: action)
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: Self.height))

        titleLabel.attributedStringValue = NSAttributedString(string: "HOT CUES", attributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.4),
            .kern: 1,
        ])
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.toolTip = "Optional shortcuts. Markers are recommended for everyday use."
        addSubview(titleLabel)
        addSubview(shiftButton)
        for pad in pads {
            pad.onPress = { [weak self, weak pad] in
                guard let self, let pad else { return }
                self.press(pad)
            }
            pad.onRightClick = { [weak self, weak pad] in
                guard let self, let pad, !self.midi.isMappingMode, self.player.hasSeekableTimeline else { return }
                self.player.removeHotCue(at: pad.index)
            }
            addSubview(pad)
        }

        observe(player.$hotCues)
        observe(player.$durationSeconds)
        observe(player.$isVideoLoaded)
        observe(player.$isStillImage)
        observe(player.$syphonInputActive)
        observe(player.$browserInputActive)
        observe(player.$browserVideoLinked)
        observe(player.$browserVideoSeekable)
        observe(midi.mappingChanges)
        observe(midi.$isHotCueShiftHeld)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func press(_ pad: DeckHotCuePad) {
        if midi.isMappingMode {
            midi.selectActionForMapping(pad.mappingAction)
        } else if player.hasSeekableTimeline {
            player.triggerHotCue(at: pad.index, removing: midi.isHotCueShiftHeld)
        }
    }

    override func reconcile() {
        super.reconcile()
        let store = midi.store
        let canUse = player.hasSeekableTimeline
        let duration = player.durationSeconds
        for pad in pads {
            let position = pad.index < player.hotCues.count ? player.hotCues[pad.index] : nil
            pad.update(DeckHotCuePad.State(
                isSet: position != nil,
                isMappingMode: store.isMappingMode,
                isPending: store.pendingAction == pad.mappingAction,
                hasMapping: store.hasMapping(for: pad.mappingAction),
                isUsable: store.isMappingMode || canUse,
                help: Self.help(for: pad, position: position, duration: duration, store: store)
            ))
        }
        shiftButton.refresh()
    }

    private static func help(for pad: DeckHotCuePad, position: Double?, duration: Double, store: MIDIMappingStore) -> String {
        let number = pad.index + 1
        if store.pendingAction == pad.mappingAction { return "Press a MIDI button, OSC control, or keyboard key to assign…" }
        if store.isMappingMode { return "Click to assign MIDI/OSC/Key → Hot Cue \(number)" }
        let hint = position.map {
            "Jump to \(TimeFormatter.format(seconds: $0 * duration)) and play. Right-click or hold mapped SHIFT and press to clear."
        } ?? "Click to save the current position."
        let mapping = store.displayString(for: pad.mappingAction).map { " — \($0)" } ?? ""
        return "Hot Cue \(number)\(mapping) — \(hint)"
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let height = bounds.height
        // The label and SHIFT, 8 apart, fill the video's width; the label gives way first.
        let shiftWidth = DeckHotCueShiftButton.size.width
        let shiftX = max(0, labelWidth - shiftWidth)
        shiftButton.setFrame(shape: pixelAligned(NSRect(x: shiftX, y: (height - DeckHotCueShiftButton.size.height) / 2,
                                                        width: shiftWidth, height: DeckHotCueShiftButton.size.height)))
        let text = titleLabel.textSize
        let textWidth = min(text.width, max(0, shiftX - 8))
        placeLabel(titleLabel, textRect: NSRect(x: 0, y: (height - text.height) / 2, width: textWidth, height: text.height))

        // The pads share the rest equally.
        let start = labelWidth + Self.spacing
        let count = CGFloat(pads.count)
        let padWidth = max(0, (bounds.width - start - Self.padSpacing * (count - 1)) / count)
        for (index, pad) in pads.enumerated() {
            let x = start + CGFloat(index) * (padWidth + Self.padSpacing)
            let shape = NSRect(x: x, y: 0, width: padWidth, height: height)
            pad.setFrame(shape: pixelAligned(shape))
            pad.unroundedShape = shape
        }
    }

    /// Rounds both edges to device pixels, as SwiftUI places views.
    private func pixelAligned(_ rect: NSRect) -> NSRect {
        let scale = window?.backingScaleFactor ?? 2
        func round(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let minX = round(rect.minX), minY = round(rect.minY)
        return NSRect(x: minX, y: minY, width: round(rect.maxX) - minX, height: round(rect.maxY) - minY)
    }
}

/// A hot cue pad: its number in the cue's color, brighter once a position is saved.
final class DeckHotCuePad: RoundedControlButton {
    struct State: Equatable {
        var isSet = false
        var isMappingMode = false
        var isPending = false
        var hasMapping = false
        var isUsable = false
        var help = ""
    }

    /// Tells the pad when a press highlights it; NSButton's tracking only changes the cell.
    private final class Cell: NSButtonCell {
        override var isHighlighted: Bool {
            didSet { if isHighlighted != oldValue { (controlView as? DeckHotCuePad)?.refreshAlpha() } }
        }
    }

    override class var cellClass: AnyClass? {
        get { Cell.self }
        set {}
    }

    let index: Int
    let mappingAction: MIDIAction
    var onRightClick: () -> Void = {}
    private(set) var padState = State()
    let label = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 11, weight: .bold), color: .white)
    private let tint: NSColor
    /// Where the pad's shape falls before rounding to pixels, in its superview. SwiftUI centers
    /// the number on it and rounds the number's position on its own.
    var unroundedShape: NSRect? {
        didSet { if unroundedShape != oldValue { needsLayout = true } }
    }

    init(index: Int, action: MIDIAction) {
        self.index = index
        self.mappingAction = action
        tint = HotCuePalette.nsColor(for: index)
        super.init(frame: NSRect(x: 0, y: 0, width: 40, height: 26))
        (cell as? NSButtonCell)?.highlightsBy = []
        label.stringValue = "\(index + 1)"
        addSubview(label)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(_ state: State) {
        guard state != padState else { return }
        padState = state
        refresh()
    }

    /// An unusable pad looks disabled but stays enabled, so its tooltip and hover still work
    /// as they did on the disabled SwiftUI button.
    override func mouseDown(with event: NSEvent) {
        guard padState.isUsable else { return }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) { onRightClick() }

    override func hoverDidChange() { refresh() }

    override func layout() {
        super.layout()
        let shape = unroundedShape.map { $0.offsetBy(dx: -frame.minX, dy: -frame.minY) } ?? shapeRect
        placeLabel(label, centeredIn: shape)
    }

    /// Half opacity while unusable, as a disabled SwiftUI button; dimmed while pressed, as a plain one.
    fileprivate func refreshAlpha() {
        alphaValue = (padState.isUsable ? 1 : 0.5) * (isHighlighted ? 0.73 : 1)
    }

    private func refresh() {
        label.textColor = tint.withAlphaComponent(padState.isSet ? 1 : 0.55)
        if padState.isPending {
            fillColor = .systemOrange.withAlphaComponent(0.3)
            borderColor = .systemOrange
        } else if padState.isMappingMode {
            let color: NSColor = padState.hasMapping ? .systemGreen : .systemOrange
            fillColor = color.withAlphaComponent(0.12)
            borderColor = color.withAlphaComponent(0.6)
        } else {
            fillColor = tint.withAlphaComponent(padState.isSet ? (isHovering ? 0.28 : 0.18) : (isHovering ? 0.10 : 0.035))
            borderColor = tint.withAlphaComponent(padState.isSet ? 0.65 : 0.18)
        }
        borderWidth = padState.isPending ? 2 : 1
        refreshAlpha()
        if toolTip != padState.help { toolTip = padState.help }
    }
}

/// SHIFT: held, a mapped hot cue press clears the cue instead of jumping to it.
final class DeckHotCueShiftButton: RoundedControlButton {
    static let size = NSSize(width: 42, height: 26)

    let midi: MIDIViewModel
    private(set) var isPressed = false
    private var wasMappingMode: Bool
    let label = DeckPassiveLabel("SHIFT", font: .systemFont(ofSize: 9, weight: .semibold), color: .white)

    init(midi: MIDIViewModel) {
        self.midi = midi
        wasMappingMode = midi.isMappingMode
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        addSubview(label)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { Self.size }

    override func mouseDown(with event: NSEvent) {
        guard !isPressed else { return }
        isPressed = true
        if midi.isMappingMode {
            midi.selectActionForMapping(.hotCueShift)
        } else {
            midi.setLocalHotCueShiftHeld(true)
        }
    }

    override func mouseDragged(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) { release() }

    override func layout() {
        super.layout()
        placeLabel(label, centeredIn: shapeRect)
    }

    /// Lets go of SHIFT, as when the row goes away or mapping mode changes mid-press.
    func release() {
        isPressed = false
        midi.setLocalHotCueShiftHeld(false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { release() }
    }

    func refresh() {
        let store = midi.store
        if store.isMappingMode != wasMappingMode {
            wasMappingMode = store.isMappingMode
            release()
        }
        let isPending = store.pendingAction == .hotCueShift
        let color: NSColor
        if isPending {
            color = .systemOrange
        } else if store.isMappingMode {
            color = store.hasMapping(for: .hotCueShift) ? .systemGreen : .systemOrange
        } else {
            color = midi.isHotCueShiftHeld ? .systemCyan : .white.withAlphaComponent(0.4)
        }
        label.textColor = color
        fillColor = color.withAlphaComponent(color.alphaComponent * (midi.isHotCueShiftHeld || isPending ? 0.2 : 0.06))
        borderColor = color.withAlphaComponent(color.alphaComponent * 0.4)
        borderWidth = isPending ? 2 : 1
        let help = store.isMappingMode
            ? "Click, then press a MIDI button, OSC control, or keyboard key to assign SHIFT"
            : "Hold SHIFT and press a mapped hot cue to clear it. Assign SHIFT separately in MIDI/OSC/Key mapping mode."
        if toolTip != help { toolTip = help }
    }
}

/// Unfolds the hot cue row below the deck: it slides down 8 points and fades in as the
/// window grows by `HotCuePresentation.expandedHeight`, clipped to the height shown so far.
final class DeckHotCueRevealView: NSView {
    let row: DeckHotCueRowView
    private let presentation: HotCuePresentation
    var isExpanded = false

    init(player: PlayerViewModel, midi: MIDIViewModel, presentation: HotCuePresentation) {
        row = DeckHotCueRowView(player: player, midi: midi)
        self.presentation = presentation
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(row)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// Folding, the row lets clicks through to the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        isExpanded ? super.hitTest(point) : nil
    }

    override func layout() {
        super.layout()
        let progress = presentation.progress
        // The parts' gap above the row; the window's padding below it.
        row.frame = NSRect(x: 0, y: DeckLayout.spacing - 8 * (1 - progress), width: bounds.width,
                           height: DeckHotCueRowView.height)
        alphaValue = progress
    }
}
