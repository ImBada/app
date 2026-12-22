import AppKit
import Combine

/// The Timecode window's content. A 34 pt header with the window's name and the source; then one
/// row: restart and play/pause, the timecode, which a click edits, the frame rate, and 🔗.
@MainActor
final class TimecodeWindowView: DeckModelView {
    /// As wide as the BPM Clock. It holds one row of controls, so it doesn't resize.
    static let size = NSSize(width: 312, height: headerHeight + padding + rowHeight + padding)
    /// The header and the hairline under it, as in the Layers window.
    private static let headerHeight = WindowChrome.headerHeight + 1
    private static let padding: CGFloat = 8
    private static let rowHeight: CGFloat = 28
    private static let gap: CGFloat = 4
    private static let buttonWidth: CGFloat = 28
    private static let rateSize = NSSize(width: 64, height: 22)
    private static let mappingSize = NSSize(width: 22, height: 22)

    let model: TimecodeModel

    private let titleLabel = NSTextField(labelWithString: TimecodeWindowController.windowTitle)
    private let sourcePicker = SegmentedPicker<TimecodeSource>()
    private let headerSeparator = NSView()
    private let restartButton: MappableControlButton
    private let playButton: MappableControlButton
    let field: TimecodeField
    private let ratePopup = NSPopUpButton.effects(pullsDown: false)
    private let mappingButton: InputMappingButton

    private var headerDrag = WindowHeaderDrag()
    private var occlusionObserver: NSObjectProtocol?

    init(model: TimecodeModel) {
        self.model = model
        let midi = model.midi ?? MIDIViewModel(deck: MIDIMappingStore.timecodeDeck, liveInputsEnabled: false)
        let field = TimecodeField(clock: model.clock)
        self.field = field
        // A time still being typed is gone to first, so ▶ plays from it.
        restartButton = MappableControlButton(action: .restart, midi: midi) { [weak model, weak field] in
            field?.commitEditing()
            model?.restart(at: NSApp.currentEvent?.timestamp)
        }
        playButton = MappableControlButton(action: .playPause, midi: midi) { [weak model, weak field] in
            field?.commitEditing()
            model?.togglePlayPause(at: NSApp.currentEvent?.timestamp)
        }
        mappingButton = InputMappingButton(midi: midi, pointSize: 11, size: Self.mappingSize)
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = FXLook.background.cgColor

        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.88)
        // These take no focus from the timecode, so a time being typed is gone to here, and first:
        // Time of Day can't be set.
        sourcePicker.onSelect = { [weak model, weak field] in
            field?.commitEditing()
            model?.select($0)
        }
        mappingButton.onToggle = { [weak field] in field?.commitEditing() }
        headerSeparator.wantsLayer = true
        headerSeparator.layer?.backgroundColor = FXLook.hairline.cgColor

        restartButton.setSymbol("backward.end.fill", pointSize: 10, weight: .medium)
        restartButton.help = "Restart from 00:00:00:00"
        field.onCommit = { [weak model] in model?.locate(to: $0) }

        ratePopup.addItems(withTitles: TimecodeRate.allCases.map { "\($0.rawValue) fps" })
        ratePopup.toolTip = "Frames per second"
        ratePopup.target = self
        ratePopup.action = #selector(rateChanged)
        NotificationCenter.default.addObserver(self, selector: #selector(commitTypedTime),
                                               name: NSPopUpButton.willPopUpNotification, object: ratePopup)

        for view in [titleLabel, sourcePicker, headerSeparator, restartButton, playButton, field, ratePopup,
                     mappingButton] as [NSView] {
            addSubview(view)
        }

        observe(model.$source)
        observe(model.$rate)
        observe(model.$isRunning)
        // With Time of Day the buttons are off, except to be picked for mapping.
        midi.mappingChanges
            .sink { [weak self] in self?.setNeedsReconcile() }
            .store(in: &subscriptions)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: State

    private static let sources: [SegmentedPicker<TimecodeSource>.Segment] = [
        .init(choice: .generated, title: "Generated", help: "Generated: counts while it plays, from 00:00:00:00 or a typed time"),
        .init(choice: .timeOfDay, title: "Time of Day", help: "Time of Day: this Mac's clock"),
    ]

    override func reconcile() {
        super.reconcile()
        let mapping = model.midi?.isMappingMode ?? false
        sourcePicker.update(segments: Self.sources, selection: model.source)
        restartButton.isEnabled = model.canControl || mapping
        playButton.isEnabled = model.canControl || mapping
        let showsPause = model.canControl && model.isRunning
        playButton.setSymbol(showsPause ? "pause.fill" : "play.fill", pointSize: 11, weight: .medium)
        playButton.isActive = showsPause
        ratePopup.selectItem(at: TimecodeRate.allCases.firstIndex(of: model.rate) ?? 0)
        field.rate = model.rate
        // In mapping mode a key press is an input to assign, not a digit.
        field.isEditable = model.canControl && !mapping
    }

    @objc private func rateChanged() {
        model.select(TimecodeRate.allCases[ratePopup.indexOfSelectedItem])
    }

    /// The rate is about to change, or another window was clicked.
    @objc private func commitTypedTime() {
        field.commitEditing()
    }

    // MARK: Drawing only while it shows

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = occlusionObserver { NotificationCenter.default.removeObserver(observer) }
        occlusionObserver = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(commitTypedTime),
                                               name: NSWindow.didResignKeyNotification, object: window)
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateRunning() }
        }
        updateRunning()
    }

    func updateRunning() {
        field.display.setRunning(window?.occlusionState.contains(.visible) ?? false)
    }

    /// The window is closing; it draws again when it shows.
    func stop() {
        field.commitEditing()
        field.display.setRunning(false)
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
        field.commitEditing()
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

    override func layout() {
        super.layout()
        let width = bounds.width
        let padding = Self.padding

        // Header: the name and the source beside the traffic lights.
        let barMidY = WindowChrome.headerHeight / 2
        let titleSize = titleLabel.intrinsicContentSize
        titleLabel.frame = NSRect(x: WindowChrome.trafficLightInset,
                                  y: (barMidY - titleSize.height / 2).rounded() - PlaylistWindowLayout.toolbarTitleRaise,
                                  width: ceil(titleSize.width) + 2, height: ceil(titleSize.height))
        let controlHeight = WindowChrome.headerControlHeight
        sourcePicker.frame = NSRect(x: titleLabel.frame.maxX + 6, y: (barMidY - controlHeight / 2).rounded(),
                                    width: sourcePicker.preferredWidth, height: controlHeight)
        headerSeparator.frame = NSRect(x: 0, y: Self.headerHeight - 1, width: width, height: 1)

        // The buttons, the timecode in what is left, the frame rate, and 🔗 at the end.
        let top = Self.headerHeight + padding
        func centered(x: CGFloat, size: NSSize) -> NSRect {
            NSRect(x: x, y: top + (Self.rowHeight - size.height) / 2, width: size.width, height: size.height)
        }
        restartButton.setFrame(shape: NSRect(x: padding, y: top, width: Self.buttonWidth, height: Self.rowHeight))
        playButton.setFrame(shape: NSRect(x: padding + Self.buttonWidth + Self.gap, y: top,
                                          width: Self.buttonWidth, height: Self.rowHeight))
        mappingButton.setFrame(shape: centered(x: width - padding - Self.mappingSize.width, size: Self.mappingSize))
        ratePopup.frame = centered(x: width - padding - Self.mappingSize.width - Self.gap - Self.rateSize.width,
                                   size: Self.rateSize)
        let fieldX = padding + (Self.buttonWidth + Self.gap) * 2
        field.frame = NSRect(x: fieldX, y: top, width: ratePopup.frame.minX - Self.gap - fieldX, height: Self.rowHeight)
    }

    /// The header's and the row's parts, left to right, for the layout tests.
    var layoutFrames: (header: [NSRect], row: [NSRect]) {
        ([titleLabel.frame, sourcePicker.frame],
         [restartButton.frame, playButton.frame, field.frame, ratePopup.frame, mappingButton.frame])
    }
}
