import AppKit
import Combine

/// The BPM Clock window's content. A 34 pt header with the window's name, the source picker
/// and settings; then the BPM with why it was picked, the bar : beat : 16th over four bars of
/// beats, and the beat's phase; a tile per open deck; and the mappable buttons.
///
/// The source and the tiles change only with the model's status. The beat moves while the window
/// shows, drawn off the main thread for when each frame reaches the screen (`BeatClockBeatView`);
/// the BPM and the tiles' run times move with a display link on the main thread.
@MainActor
final class BeatClockWindowView: DeckModelView {
    static let defaultWidth: CGFloat = 312
    /// The header fits the picker with all four decks.
    static let minimumWidth: CGFloat = 312
    /// The header and the hairline under it, as in the Layers window.
    private static let headerHeight = WindowChrome.headerHeight + 1
    private static let padding: CGFloat = 8
    private static let topPadding: CGFloat = 6
    private static let rowGap: CGFloat = 6
    /// The BPM line and the reason line under it.
    private static let bpmRowHeight: CGFloat = 26
    private static let reasonRowHeight: CGFloat = 13
    private static let mainRowGap: CGFloat = 2
    private static var mainHeight: CGFloat { bpmRowHeight + mainRowGap + reasonRowHeight }
    private static let columnGap: CGFloat = 9
    private static let cellsWidth: CGFloat = 126
    private static let pieSize: CGFloat = 26
    private static let tileHeight: CGFloat = 26
    private static let tileGap: CGFloat = 4
    private static let buttonHeight: CGFloat = 20
    private static let buttonGap: CGFloat = 3
    private static let toolbarButtonSize = NSSize(width: 22, height: 20)

    /// The window's height: without open decks the tile row goes.
    static func contentHeight(showsDecks: Bool) -> CGFloat {
        headerHeight + topPadding + mainHeight + rowGap + (showsDecks ? tileHeight + rowGap : 0)
            + buttonHeight + padding
    }

    let model: BeatClockModel

    private let titleLabel = NSTextField(labelWithString: BeatClockWindowController.windowTitle)
    private let picker = BeatClockSourcePicker()
    private let settingsButton = ToolbarControlButton(
        symbol: "slider.horizontal.3", pointSize: 11, weight: .medium,
        size: NSSize(width: 24, height: WindowChrome.headerControlHeight))
    private let headerSeparator = NSView()

    private let bpmLabel = DeckPassiveLabel("120.0", font: .monospacedDigitSystemFont(ofSize: 24, weight: .semibold),
                                            color: .white)
    private let unitLabel = DeckPassiveLabel("BPM", font: .systemFont(ofSize: 9.5), color: .white.withAlphaComponent(0.45))
    private let multiplierChip = BeatClockChipView()
    // Plain labels, unlike the passive ones: they show tooltips.
    private let reasonLabel = BeatClockWindowView.label("", font: .systemFont(ofSize: 10),
                                                        color: .white.withAlphaComponent(0.65))
    private let beatView: BeatClockBeatView
    private var tileViews: [BeatClockTileView] = []

    private let tapButton: MappableControlButton
    private let halfButton: MappableControlButton
    private let doubleButton: MappableControlButton
    private let downButton: MappableControlButton
    private let upButton: MappableControlButton
    private let resyncButton: MappableControlButton
    private let quantizeButton: MappableControlButton
    private let mappingButton: InputMappingButton

    private var headerDrag = WindowHeaderDrag()
    private var displayLink: CADisplayLink?
    private var occlusionObserver: NSObjectProtocol?
    private var shownStatus: BeatClockModel.Status?

    /// `showDisplayTiming` opens Settings at Display Timing, where the beat's timing is set.
    init(model: BeatClockModel, showDisplayTiming: @escaping () -> Void = {}) {
        self.model = model
        let midi = model.midi ?? MIDIViewModel(deck: MIDIMappingStore.clockDeck, liveInputsEnabled: false)
        tapButton = MappableControlButton(action: .clockTap, midi: midi) { [weak model] in
            model?.tap(at: NSApp.currentEvent?.timestamp)
        }
        halfButton = MappableControlButton(action: .clockHalf, midi: midi) { [weak model] in model?.multiply(by: 0.5) }
        doubleButton = MappableControlButton(action: .clockDouble, midi: midi) { [weak model] in model?.multiply(by: 2) }
        downButton = MappableControlButton(action: .clockDown, midi: midi) { [weak model] in
            model?.nudge(by: Self.isShiftDown ? -1 : -0.1)
        }
        upButton = MappableControlButton(action: .clockUp, midi: midi) { [weak model] in
            model?.nudge(by: Self.isShiftDown ? 1 : 0.1)
        }
        resyncButton = MappableControlButton(action: .clockResync, midi: midi) { [weak model] in
            model?.resync(at: NSApp.currentEvent?.timestamp)
        }
        quantizeButton = MappableControlButton(action: .clockQuantize, midi: midi) { [weak model] in
            model?.quantizer.cycle()
        }
        mappingButton = InputMappingButton(midi: midi, pointSize: 11, size: Self.toolbarButtonSize)
        beatView = BeatClockBeatView(clock: model.clock)
        super.init(frame: NSRect(x: 0, y: 0, width: Self.defaultWidth, height: Self.contentHeight(showsDecks: true)))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = FXLook.background.cgColor

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.88)
        picker.onSelect = { [weak model] in model?.select($0) }
        settingsButton.toolTip = "Display Timing in Settings: when beats show against the sound"
        settingsButton.onPress = showDisplayTiming
        headerSeparator.wantsLayer = true
        headerSeparator.layer?.backgroundColor = FXLook.hairline.cgColor

        reasonLabel.lineBreakMode = .byTruncatingTail

        // A tap counts when the button goes down, not when it comes up.
        tapButton.sendAction(on: [.leftMouseDown])
        let buttonFont = NSFont.systemFont(ofSize: 11)
        tapButton.setText("Tap", font: .systemFont(ofSize: 11, weight: .semibold), color: .white.withAlphaComponent(0.88))
        halfButton.setText("÷2", font: buttonFont, color: .white.withAlphaComponent(0.88))
        doubleButton.setText("×2", font: buttonFont, color: .white.withAlphaComponent(0.88))
        downButton.setText("−", font: buttonFont, color: .white.withAlphaComponent(0.88))
        upButton.setText("+", font: buttonFont, color: .white.withAlphaComponent(0.88))
        resyncButton.setText("Resync", font: buttonFont, color: .white.withAlphaComponent(0.88))
        tapButton.help = "Tap Tempo: tap on the beat"
        halfButton.help = "Half BPM: halves a followed deck's BPM while it is followed, else the BPM"
        doubleButton.help = "Double BPM: doubles a followed deck's BPM while it is followed, else the BPM"
        downButton.help = "BPM −0.1 (Shift −1), in Tap and Hold"
        upButton.help = "BPM +0.1 (Shift +1), in Tap and Hold"
        resyncButton.help = "Resync: this beat becomes beat 1"
        quantizeButton.help = "Quantize: effects, presets, layers and Master wait for the next beat or bar. Hold mappings act at once"

        for view in [titleLabel, picker, settingsButton, headerSeparator, bpmLabel, unitLabel, multiplierChip,
                     reasonLabel, beatView, tapButton, halfButton, doubleButton,
                     downButton, upButton, resyncButton, quantizeButton, mappingButton] as [NSView] {
            addSubview(view)
        }

        observe(model.$status)
        observe(model.quantizer.$mode)
        // − and + wait for Tap or Hold, except to be picked for mapping.
        midi.mappingChanges
            .sink { [weak self] in self?.setNeedsReconcile() }
            .store(in: &subscriptions)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byClipping
        return label
    }

    private static var isShiftDown: Bool {
        NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
    }

    // MARK: State

    override func reconcile() {
        super.reconcile()
        let status = model.status
        let openDecks = status.tiles.map(\.number)
        picker.update(decks: openDecks, mode: status.mode)

        reasonLabel.stringValue = status.reason
        reasonLabel.toolTip = status.reason
        if status.multiplier == 1 {
            multiplierChip.isHidden = true
        } else {
            multiplierChip.isHidden = false
            multiplierChip.text = status.multiplier > 1
                ? "×\(Self.factorText(status.multiplier))" : "÷\(Self.factorText(1 / status.multiplier))"
            multiplierChip.toolTip = "Multiplier on the followed deck's BPM, until another deck is followed"
        }

        let mapping = model.midi?.isMappingMode ?? false
        downButton.isEnabled = status.adjustsBPM || mapping
        upButton.isEnabled = status.adjustsBPM || mapping
        let quantizes = model.quantizer.isOn
        quantizeButton.isActive = quantizes
        quantizeButton.setText("Q \(model.quantizer.mode.title)", font: .systemFont(ofSize: 11),
                               color: quantizes ? .systemCyan : .white.withAlphaComponent(0.88))

        if tileViews.count != status.tiles.count {
            tileViews.forEach { $0.removeFromSuperview() }
            tileViews = status.tiles.map { _ in BeatClockTileView() }
            tileViews.forEach { addSubview($0) }
            needsLayout = true
        }
        for (view, tile) in zip(tileViews, status.tiles) {
            view.tile = tile
            view.runSeconds = runSeconds(of: tile, at: CACurrentMediaTime())
        }
        if shownStatus?.tiles.isEmpty != status.tiles.isEmpty { applyWindowHeight() }
        shownStatus = status
        step(at: CACurrentMediaTime())
        needsLayout = true
    }

    private static func factorText(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.2g", value)
    }

    private func runSeconds(of tile: BeatClockModel.Tile, at time: CFTimeInterval) -> Int? {
        guard tile.visibility == nil, let start = tile.playStartedAt else { return nil }
        return max(0, Int(time - start))
    }

    // MARK: Beat

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        displayLink?.invalidate()
        displayLink = nil
        if let observer = occlusionObserver { NotificationCenter.default.removeObserver(observer) }
        occlusionObserver = nil
        guard let window else { return }
        let link = displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDisplayLinkPaused() }
        }
        updateDisplayLinkPaused()
        applyWindowHeight()
        reconcile()
    }

    /// The beat moves only while the window shows.
    private func updateDisplayLinkPaused() {
        let shows = window?.occlusionState.contains(.visible) ?? false
        displayLink?.isPaused = !shows
        beatView.setRunning(shows)
    }

    /// Stops the display link while the window is closed; it starts again when it shows. Opening,
    /// the window takes the height its rows need, whatever frame it was given.
    func setActive(_ active: Bool) {
        if active {
            applyWindowHeight()
            updateDisplayLinkPaused()
            reconcile()
        } else {
            displayLink?.isPaused = true
            beatView.setRunning(false)
        }
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        step(at: link.targetTimestamp)
    }

    /// The BPM and the tiles' run times; the beat draws itself.
    private func step(at time: CFTimeInterval) {
        let bpm = String(format: "%.1f", model.clock.reading(at: time).bpm)
        if bpmLabel.stringValue != bpm {
            bpmLabel.stringValue = bpm
            needsLayout = true
        }
        for (view, tile) in zip(tileViews, model.status.tiles) {
            view.runSeconds = runSeconds(of: tile, at: time)
        }
    }

    // MARK: Window

    /// The window is as tall as its rows: shorter without decks. Also after a frame from
    /// elsewhere (launch, a layout) that was saved with another row count.
    func applyWindowHeight() {
        guard let window else { return }
        let height = Self.contentHeight(showsDecks: !model.status.tiles.isEmpty)
        window.minSize = NSSize(width: Self.minimumWidth, height: height)
        window.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: height)
        let frame = window.frame
        guard abs(frame.height - height) > 0.5, !window.styleMask.contains(.fullScreen) else { return }
        window.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height),
                        display: true)
    }

    // MARK: Moving from the header

    private func isInHeader(_ point: NSPoint) -> Bool {
        point.y < Self.headerHeight
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return isInHeader(convert(event.locationInWindow, from: nil))
    }

    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    /// The title and the header's hairline take no presses: the header beneath moves the window.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === titleLabel || hit === headerSeparator ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        guard let window, isInHeader(convert(event.locationInWindow, from: nil)) else {
            headerDrag.cancel()
            return super.mouseDown(with: event)
        }
        headerDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, headerDrag.mouseDragged(with: event, in: window) else { return super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard headerDrag.mouseUp() else { return super.mouseUp(with: event) }
    }

    // MARK: Layout

    /// Where the header's and the rows' parts are, for the layout tests.
    struct LayoutFrames {
        let picker: NSRect
        let pickerPreferredWidth: CGFloat
        let settings: NSRect
        let position: NSRect
        let pie: NSRect
        let tiles: [NSRect]
        let lastButton: NSRect
        let mapping: NSRect
    }

    var layoutFrames: LayoutFrames {
        LayoutFrames(picker: picker.frame, pickerPreferredWidth: picker.preferredWidth, settings: settingsButton.frame,
                     position: beatView.parts.position.offsetBy(dx: beatView.frame.minX, dy: beatView.frame.minY),
                     pie: beatView.parts.pie.offsetBy(dx: beatView.frame.minX, dy: beatView.frame.minY),
                     tiles: tileViews.map(\.frame),
                     lastButton: quantizeButton.frame, mapping: mappingButton.frame)
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        func round(_ rect: NSRect) -> NSRect { DeckLayout.pixelRounded(rect, scale: scale) }
        let width = bounds.width
        let padding = Self.padding

        // Header: the name and the picker beside the traffic lights, settings at the end.
        let barMidY = WindowChrome.headerHeight / 2
        let titleSize = titleLabel.intrinsicContentSize
        titleLabel.frame = NSRect(x: WindowChrome.trafficLightInset,
                                  y: (barMidY - titleSize.height / 2).rounded() - PlaylistWindowLayout.toolbarTitleRaise,
                                  width: ceil(titleSize.width) + 2, height: ceil(titleSize.height))
        let controlHeight = WindowChrome.headerControlHeight
        settingsButton.frame = NSRect(
            origin: NSPoint(x: width - 6 - settingsButton.size.width, y: (barMidY - settingsButton.size.height / 2).rounded()),
            size: settingsButton.size)
        let pickerWidth = min(picker.preferredWidth, max(0, settingsButton.frame.minX - 6 - titleLabel.frame.maxX - 6))
        picker.frame = NSRect(x: titleLabel.frame.maxX + 6, y: (barMidY - controlHeight / 2).rounded(),
                              width: pickerWidth, height: controlHeight)
        headerSeparator.frame = NSRect(x: 0, y: Self.headerHeight - 1, width: width, height: 1)

        // BPM and reason | position over the cells | phase.
        let top = Self.headerHeight + Self.topPadding
        let pieX = width - padding - Self.pieSize
        let middleX = pieX - Self.columnGap - Self.cellsWidth
        let leftWidth = max(0, middleX - Self.columnGap - padding)
        let reasonTop = top + Self.bpmRowHeight + Self.mainRowGap

        let bpmSize = bpmLabel.textSize
        let bpmBaselineY = top + Self.bpmRowHeight - 3
        placeLabel(bpmLabel, textRect: NSRect(x: padding, y: bpmBaselineY - bpmSize.height + bpmLabel.baselineDrop,
                                              width: min(bpmSize.width, leftWidth), height: bpmSize.height))
        let unitSize = unitLabel.textSize
        var x = bpmLabel.frame.maxX + 4
        placeLabel(unitLabel, textRect: NSRect(x: x, y: bpmBaselineY - unitSize.height + unitLabel.baselineDrop,
                                               width: unitSize.width, height: unitSize.height))
        x = unitLabel.frame.maxX + 4
        let chipSize = multiplierChip.intrinsicContentSize
        multiplierChip.frame = round(NSRect(x: x, y: bpmBaselineY - chipSize.height + 1,
                                            width: chipSize.width, height: chipSize.height))
        let reasonSize = reasonLabel.textSize
        placeLabel(reasonLabel, textRect: NSRect(x: padding, y: reasonTop + (Self.reasonRowHeight - reasonSize.height) / 2,
                                                 width: leftWidth, height: reasonSize.height))

        // The position's text sits on a baseline 2 pt above the BPM row's bottom, as the labels'.
        let font = BeatClockBeatView.positionFont
        let baseline = top + Self.bpmRowHeight - 2 + font.descender
        let position = NSRect(x: middleX, y: baseline - font.ascender, width: Self.cellsWidth,
                              height: font.ascender - font.descender)
        let cells = round(NSRect(x: middleX, y: reasonTop + (Self.reasonRowHeight - 6) / 2,
                                 width: Self.cellsWidth, height: 6))
        let pie = round(NSRect(x: pieX, y: top + (Self.mainHeight - Self.pieSize) / 2,
                               width: Self.pieSize, height: Self.pieSize))
        let beatFrame = round(position.union(cells).union(pie).insetBy(dx: -1, dy: -1))
        beatView.frame = beatFrame
        func local(_ rect: NSRect) -> NSRect { rect.offsetBy(dx: -beatFrame.minX, dy: -beatFrame.minY) }
        beatView.parts = BeatClockBeatView.Layout(position: local(position), positionBaseline: baseline - beatFrame.minY,
                                                  cells: local(cells), pie: local(pie))

        // One tile per open deck, sharing the width.
        var y = top + Self.mainHeight + Self.rowGap
        if !tileViews.isEmpty {
            let count = CGFloat(tileViews.count)
            let tileWidth = (width - padding * 2 - Self.tileGap * (count - 1)) / count
            for (index, view) in tileViews.enumerated() {
                view.frame = round(NSRect(x: padding + CGFloat(index) * (tileWidth + Self.tileGap), y: y,
                                          width: tileWidth, height: Self.tileHeight))
            }
            y += Self.tileHeight + Self.rowGap
        }

        // The mappable buttons, then 🔗 at the end.
        x = padding
        func place(_ button: RoundedControlButton, width buttonWidth: CGFloat) {
            button.setFrame(shape: round(NSRect(x: x, y: y, width: buttonWidth, height: Self.buttonHeight)))
            x += buttonWidth + Self.buttonGap
        }
        place(tapButton, width: 46)
        for button in [halfButton, doubleButton, downButton, upButton] { place(button, width: 26) }
        place(resyncButton, width: 50)
        place(quantizeButton, width: 50)
        mappingButton.setFrame(shape: round(NSRect(
            x: width - padding - Self.toolbarButtonSize.width, y: y,
            width: Self.toolbarButtonSize.width, height: Self.toolbarButtonSize.height)))
    }
}

private extension NSTextField {
    /// How far the font's baseline sits above the bottom of its text, so labels in other sizes
    /// share a baseline.
    var baselineDrop: CGFloat {
        guard let font else { return 0 }
        return -font.descender
    }
}

// MARK: - Source picker

/// Auto, a segment per open deck, and Tap, on a segmented control's rounded ground.
@MainActor
private final class BeatClockSourcePicker: NSView {
    var onSelect: (BeatClockModel.Mode) -> Void = { _ in }
    private var segments: [BeatClockSegmentButton] = []
    private var decks: [Int]?

    override var isFlipped: Bool { true }
    /// Its edge passes presses up to the header, which moves the window from the first click.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    var preferredWidth: CGFloat {
        segments.reduce(1) { $0 + $1.preferredWidth + 1 }
    }

    func update(decks: [Int], mode: BeatClockModel.Mode) {
        if decks != self.decks {
            self.decks = decks
            segments.forEach { $0.removeFromSuperview() }
            let modes: [BeatClockModel.Mode] = [.auto] + decks.map(BeatClockModel.Mode.deck) + [.tap]
            segments = modes.map { mode in
                let button = BeatClockSegmentButton(mode: mode)
                button.onPress = { [weak self] in self?.onSelect(mode) }
                addSubview(button)
                return button
            }
            superview?.needsLayout = true
            needsLayout = true
        }
        for segment in segments { segment.isSelected = segment.mode == mode }
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 1
        for segment in segments {
            segment.frame = NSRect(x: x, y: 1, width: segment.preferredWidth, height: bounds.height - 2)
            x += segment.preferredWidth + 1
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

/// One segment of the source picker. It can't be mapped, so it has no border.
@MainActor
private final class BeatClockSegmentButton: RoundedControlButton {
    let mode: BeatClockModel.Mode
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }

    init(mode: BeatClockModel.Mode) {
        self.mode = mode
        super.init(frame: .zero)
        bordersInside = true
        borderWidth = 0
        borderColor = .clear
        cornerRadius = 4
        switch mode {
        case .auto: toolTip = "Auto: follow the deck Master Output shows most, or with Master Output closed, the deck that last played 5 s"
        case .deck(let number): toolTip = "Follow Deck \(number) only"
        case .tap: toolTip = "Tap: the BPM you tap"
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var segmentTitle: String {
        switch mode {
        case .auto: return "Auto"
        case .deck(let number): return "\(number)"
        case .tap: return "Tap"
        }
    }

    var preferredWidth: CGFloat {
        if case .deck = mode { return 18 }
        let size = (segmentTitle as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold)])
        return ceil(size.width) + 10
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hoverDidChange() { refresh() }

    private func refresh() {
        fillColor = isSelected ? .white.withAlphaComponent(0.22) : isHovering ? .white.withAlphaComponent(0.08) : .clear
        setText(segmentTitle, font: .systemFont(ofSize: 11, weight: isSelected ? .semibold : .regular),
                color: isSelected ? .white : .white.withAlphaComponent(0.72))
    }
}

// MARK: - Beat views

/// ×2 or ÷2 beside the BPM while a followed deck's BPM is multiplied.
@MainActor
private final class BeatClockChipView: NSView {
    var text = "" { didSet { if text != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    private static let font = NSFont.monospacedSystemFont(ofSize: 9, weight: .bold)
    private static let color = NSColor(srgbRed: 1, green: 0.84, blue: 0.04, alpha: 1)

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        let size = (text as NSString).size(withAttributes: [.font: Self.font])
        return NSSize(width: ceil(size.width) + 8, height: ceil(size.height) + 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        Self.color.withAlphaComponent(0.5).setStroke()
        shape.stroke()
        let attributes: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: Self.color]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                                withAttributes: attributes)
    }
}

enum BeatClockLook {
    static let cyan = NSColor(srgbRed: 100 / 255, green: 210 / 255, blue: 1, alpha: 1)
    static let paleCyan = NSColor(srgbRed: 181 / 255, green: 236 / 255, blue: 1, alpha: 1)
    static let orange = NSColor(srgbRed: 1, green: 159 / 255, blue: 10 / 255, alpha: 1)
}

/// One open deck: its number, its place on Master Output, its BPM or why it has none, and how
/// much Master Output shows of it (or, with Master Output closed, how long it has played).
@MainActor
private final class BeatClockTileView: NSView {
    var tile: BeatClockModel.Tile? {
        didSet {
            guard tile != oldValue else { return }
            toolTip = tile.map(Self.help)
            needsDisplay = true
        }
    }
    var runSeconds: Int? { didSet { if runSeconds != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    private static func help(_ tile: BeatClockModel.Tile) -> String {
        var parts = ["Deck \(tile.number)"]
        switch tile.role {
        case .a?: parts.append("A on Master Output")
        case .b?: parts.append("B on Master Output")
        case .layer?: parts.append("a layer on Master Output")
        case nil: break
        }
        if let visibility = tile.visibility { parts.append("\(Int((visibility * 100).rounded()))% shown") }
        if tile.isFollowed { parts.append("followed") }
        return parts.joined(separator: " · ")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let tile else { return }
        let followed = tile.isFollowed
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        (followed ? BeatClockLook.cyan.withAlphaComponent(0.13) : NSColor.white.withAlphaComponent(0.04)).setFill()
        shape.fill()
        if followed {
            BeatClockLook.cyan.withAlphaComponent(0.55).setStroke()
            shape.stroke()
        }

        let inner = bounds.insetBy(dx: 5, dy: 0)
        // Number badge, role, and the BPM on the right.
        let badge = NSRect(x: inner.minX, y: 3, width: 12, height: 12)
        NSColor.white.withAlphaComponent(0.1).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 3, yRadius: 3).fill()
        draw("\(tile.number)", font: .monospacedSystemFont(ofSize: 9, weight: .bold), color: .white.withAlphaComponent(0.88),
             centeredIn: badge)
        if let role = tile.role {
            let text: String
            switch role {
            case .a: text = "A"
            case .b: text = "B"
            case .layer: text = "L"
            }
            draw(text, font: .systemFont(ofSize: 9, weight: .bold), color: .white.withAlphaComponent(0.5),
                 centeredIn: NSRect(x: badge.maxX + 3, y: badge.minY, width: 8, height: badge.height))
        }
        let text: String, font: NSFont, color: NSColor
        switch tile.status {
        case .bpm(let bpm):
            text = String(format: "%.1f", bpm)
            font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
            color = followed ? BeatClockLook.cyan : .white.withAlphaComponent(0.8)
        case .paused:
            (text, font, color) = ("paused", .systemFont(ofSize: 9, weight: .semibold), BeatClockLook.orange)
        case .syphon:
            (text, font, color) = ("Syphon", .systemFont(ofSize: 9, weight: .medium), .white.withAlphaComponent(0.35))
        case .noGrid:
            (text, font, color) = ("no grid", .systemFont(ofSize: 9, weight: .medium), .white.withAlphaComponent(0.35))
        case .empty:
            (text, font, color) = ("empty", .systemFont(ofSize: 9, weight: .medium), .white.withAlphaComponent(0.35))
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attributes)
        let textX = max(badge.maxX + 12, inner.maxX - size.width)
        (text as NSString).draw(in: NSRect(x: textX, y: badge.midY - size.height / 2, width: inner.maxX - textX,
                                           height: size.height), withAttributes: attributes)

        // How much Master Output shows of it, or how long it has played.
        if let visibility = tile.visibility {
            let track = NSRect(x: inner.minX, y: bounds.height - 4 - 3, width: inner.width, height: 3)
            NSColor.white.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
            let fill = NSRect(x: track.minX, y: track.minY, width: track.width * min(max(visibility, 0), 1),
                              height: track.height)
            if fill.width > 0 {
                (followed ? BeatClockLook.cyan : NSColor.white.withAlphaComponent(0.45)).setFill()
                NSBezierPath(roundedRect: fill, xRadius: 1.5, yRadius: 1.5).fill()
            }
        } else {
            let run: String
            let warm: Bool
            if let seconds = runSeconds {
                run = seconds < 60 ? "▶ \(seconds)s" : "▶ \(seconds / 60):\(String(format: "%02d", seconds % 60))"
                warm = Double(seconds) < BeatClockSourceRules.minimumPlayRun
            } else {
                run = "—"
                warm = true
            }
            let runColor = followed ? BeatClockLook.cyan : .white.withAlphaComponent(warm ? 0.3 : 0.7)
            let runAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium), .foregroundColor: runColor,
            ]
            let runSize = (run as NSString).size(withAttributes: runAttributes)
            (run as NSString).draw(at: NSPoint(x: inner.minX, y: bounds.height - 3 - runSize.height),
                                   withAttributes: runAttributes)
        }
    }

    private func draw(_ text: String, font: NSFont, color: NSColor, centeredIn rect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                                withAttributes: attributes)
    }
}
