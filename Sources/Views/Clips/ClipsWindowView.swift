import AppKit
import Combine

/// The Clips window's content: the tabs in a sidebar, and beside it the tab shown: its name and
/// buttons in the header, the deck its clips play on, and the clips. While inputs are mapped, a line
/// at the bottom says what waits.
@MainActor
final class ClipsWindowView: HeaderMovedWindowView {
    static let defaultSize = NSSize(width: 700, height: 430)
    static let minimumSize = NSSize(width: 340, height: 230)
    private static let headerHeight = WindowChrome.headerHeight + 1
    private static let toolSize = NSSize(width: 24, height: WindowChrome.headerControlHeight)
    /// Between the sidebar and the clips.
    private static let dividerWidth: CGFloat = 3
    /// What the clips keep beside the sidebar.
    private static let minimumMainWidth: CGFloat = 200
    private static let problemDuration: TimeInterval = 3

    let model: ClipsModel
    /// Shows a web video's page; nil in a build without the Web Browser.
    let openLink: ((URL) -> Void)?
    let sidebar: ClipsSidebarView
    let deckRow: ClipsDeckRow
    let grid: ClipsGridView
    let mappingBar = ClipsMappingBar()
    private let sidebarHeader = NSView()
    private let resizeHandle = PlaylistSidebarResizeHandle()
    private let headerLine = NSView()
    let addTabButton = ToolbarControlButton(symbol: "plus", pointSize: 11, weight: .medium, size: toolSize)
    let sidebarButton = ToolbarControlButton(symbol: "sidebar.left", pointSize: 11, weight: .medium, size: toolSize)
    private let titleLabel = NSTextField(labelWithString: "")
    let smallerButton = ToolbarControlButton(symbol: "minus", pointSize: 11, weight: .medium, size: toolSize)
    let largerButton = ToolbarControlButton(symbol: "plus", pointSize: 11, weight: .medium, size: toolSize)
    let moreButton = ToolbarControlButton(symbol: "ellipsis", pointSize: 12, weight: .bold, size: toolSize)
    let mappingButton: InputMappingButton
    private let problemLabel = ClipsProblemLabel()
    private var problemEnd: DispatchWorkItem?
    private var progressTimer: Timer?
    private var occlusionObserver: NSObjectProtocol?

    init(model: ClipsModel, openLink: ((URL) -> Void)? = nil) {
        self.model = model
        self.openLink = openLink
        sidebar = ClipsSidebarView(model: model)
        deckRow = ClipsDeckRow(model: model)
        grid = ClipsGridView(model: model)
        mappingButton = InputMappingButton(midi: model.midi, pointSize: 11, size: Self.toolSize)
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = ClipsLook.background.cgColor
        for view in [sidebarHeader, headerLine] { view.wantsLayer = true }
        sidebarHeader.layer?.backgroundColor = FXLook.background.cgColor
        headerLine.layer?.backgroundColor = FXLook.hairline.cgColor
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.88)
        titleLabel.lineBreakMode = .byTruncatingTail
        moreButton.rotatesSymbolQuarterTurn = true
        problemLabel.isHidden = true

        for view in [sidebarHeader, sidebar, deckRow, grid.scrollView, resizeHandle, headerLine, addTabButton, sidebarButton, titleLabel,
                     smallerButton, largerButton, moreButton, mappingButton, mappingBar, problemLabel] as [NSView] {
            addSubview(view)
        }

        addTabButton.toolTip = "New Bank"
        addTabButton.onPress = { [weak self] in
            guard let self else { return }
            self.endRenaming()
            self.renameTab(self.model.library.addTab())
        }
        sidebarButton.onPress = { [weak model] in if let model { model.setSidebarVisible(!model.isSidebarVisible) } }
        smallerButton.toolTip = "Smaller Clips"
        smallerButton.onPress = { [weak model] in if let model { model.setTileStep(model.tileStep - 1) } }
        largerButton.toolTip = "Larger Clips"
        largerButton.onPress = { [weak model] in if let model { model.setTileStep(model.tileStep + 1) } }
        moreButton.toolTip = "Bank Options"
        moreButton.onPress = { [weak self] in
            guard let self else { return }
            self.moreButton.popUp(self.tabMenu(self.model.library.selectedID), at: NSPoint(x: 0, y: self.moreButton.bounds.maxY + 4))
        }
        resizeHandle.onDrag = { [weak self] x in
            guard let self else { return }
            self.model.setSidebarWidth(min(x, self.bounds.width - Self.minimumMainWidth))
        }
        mappingBar.moveButton.onPress = { [weak model] in model?.moveTakenInput() }
        mappingBar.clearButton.onPress = { [weak model] in model?.clearWaitingInputs() }
        mappingBar.doneButton.onPress = { [weak model] in model?.midi.cancelMapping() }
        sidebar.makeMenu = { [weak self] in self?.tabMenu($0) }
        sidebar.willPress = { [weak self] in self?.endRenaming() }
        sidebar.onRename = { [weak self] in self?.renameTab($0) }
        sidebar.onTakenName = { [weak self] in self?.showTakenName() }
        sidebar.focusTarget = grid
        sidebar.makePlaceMenu = { [weak self] in self?.placeMenu($0) }
        grid.makeMenu = { [weak self] clip, time in
            clip.map { self?.clipMenu($0, frameTime: time) } ?? self?.emptyMenu()
        }
        grid.makePlaceMenu = { [weak self] in self?.placeMenu($0) }

        observe(model.changes)
        model.midi.mappingChanges.sink { [weak self] in self?.setNeedsReconcile() }.store(in: &subscriptions)
        model.problems.sink { [weak self] in self?.showProblem($0) }.store(in: &subscriptions)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var headerDecorations: [NSView] { [sidebarHeader, titleLabel, headerLine] }

    // MARK: State

    private var isMapping: Bool { model.midi.store.isMappingMode }

    override func reconcile() {
        super.reconcile()
        titleLabel.stringValue = model.library.selected.name
        // A hidden field takes no keys.
        if !model.isSidebarVisible { sidebar.endRenaming(saving: true) }
        sidebarButton.toolTip = model.isSidebarVisible ? "Hide Tabs" : "Show Tabs"
        smallerButton.isEnabled = model.tileStep > 0
        largerButton.isEnabled = model.tileStep < ClipsModel.tileWidths.count - 1
        for view in [sidebarHeader, sidebar, resizeHandle, addTabButton] as [NSView] { view.isHidden = !model.isSidebarVisible }
        mappingBar.isHidden = !isMapping
        if isMapping { mappingBar.show(model) }
        sidebar.update()
        deckRow.update()
        needsLayout = true
        // The places depend on the size; both together, so that nothing jumps.
        layoutSubtreeIfNeeded()
        updateTimer()
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let header = Self.headerHeight
        let bottom = bounds.height - (mappingBar.isHidden ? 0 : ClipsMappingBar.height)
        let controlY = ((WindowChrome.headerHeight - Self.toolSize.height) / 2).rounded()
        func place(_ button: ToolbarControlButton, x: CGFloat) {
            button.setFrame(shape: NSRect(x: x, y: controlY, width: Self.toolSize.width, height: Self.toolSize.height))
        }

        var left: CGFloat = 0
        if model.isSidebarVisible {
            let sidebarWidth = max(min(model.sidebarWidth, width - Self.minimumMainWidth), ClipsModel.sidebarWidths.lowerBound)
            sidebarHeader.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: header)
            sidebar.frame = NSRect(x: 0, y: header, width: sidebarWidth, height: bottom - header)
            // Its line is in its middle.
            resizeHandle.frame = NSRect(x: sidebarWidth - (PlaylistSidebarResizeHandle.width - Self.dividerWidth) / 2, y: 0,
                                        width: PlaylistSidebarResizeHandle.width, height: bottom)
            place(addTabButton, x: sidebarWidth - 4 - Self.toolSize.width)
            left = sidebarWidth + Self.dividerWidth
        }
        headerLine.frame = NSRect(x: 0, y: header - 1, width: width, height: 1)

        var right = width - 6
        for button in [mappingButton, moreButton, largerButton, smallerButton] {
            right -= Self.toolSize.width
            place(button, x: right)
            right -= ToolbarButtonLook.spacing
        }
        let toggleX = model.isSidebarVisible ? left + 6 : WindowChrome.trafficLightInset
        place(sidebarButton, x: toggleX)
        let titleX = toggleX + Self.toolSize.width + 5
        let titleHeight = ceil(titleLabel.intrinsicContentSize.height)
        titleLabel.frame = NSRect(x: titleX, y: ((WindowChrome.headerHeight - titleHeight) / 2).rounded(), width: max(right - titleX - 4, 0), height: titleHeight)

        let mainWidth = width - left
        let rowHeight = deckRow.height(forWidth: mainWidth)
        deckRow.frame = NSRect(x: left, y: header, width: mainWidth, height: rowHeight)
        grid.scrollView.frame = NSRect(x: left, y: header + rowHeight, width: mainWidth, height: max(bottom - header - rowHeight, 0))
        grid.update()
        mappingBar.frame = NSRect(x: 0, y: bounds.height - ClipsMappingBar.height, width: width, height: ClipsMappingBar.height)
        let problemSize = problemLabel.fittingSize
        let problemWidth = min(problemSize.width, mainWidth - 16)
        problemLabel.frame = NSRect(x: (left + (mainWidth - problemWidth) / 2).rounded(), y: bottom - problemSize.height - 10,
                                    width: problemWidth, height: problemSize.height)
    }

    // MARK: Problems

    private func showProblem(_ text: String) {
        problemLabel.text = text
        problemLabel.isHidden = false
        needsLayout = true
        problemEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.problemLabel.isHidden = true }
        problemEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.problemDuration, execute: end)
    }
    /// What it says now, if anything.
    var problem: String? { problemLabel.isHidden ? nil : problemLabel.text }

    // MARK: Playback

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // What is typed in another window is meant for that one, also while a place waits.
        model.midi.learnsKeys = { [weak window] in window?.isKeyWindow ?? true }
        occlusionObserver.map(NotificationCenter.default.removeObserver)
        occlusionObserver = window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setNeedsReconcile() }
            }
        }
        setNeedsReconcile()
    }

    /// The lines under the clips move only while there are some to be seen.
    private func updateTimer() {
        let isNeeded = !model.open.isEmpty && (window?.occlusionState.contains(.visible) ?? false)
        guard isNeeded != (progressTimer != nil) else { return }
        progressTimer?.invalidate()
        progressTimer = nil
        guard isNeeded else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.grid.updateProgress() } }
        timer.tolerance = 0.03
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    /// Keeps the names that are being typed.
    private func endRenaming() {
        grid.endRenaming(saving: true)
        sidebar.endRenaming(saving: true)
    }

    /// The window closes.
    func stop() {
        // An alert would stay on the closed window until it opens again.
        let onTakenName = sidebar.onTakenName
        sidebar.onTakenName = {}
        endRenaming()
        sidebar.onTakenName = onTakenName
        progressTimer?.invalidate()
        progressTimer = nil
    }
}

/// What could not be done, over the clips for a moment.
@MainActor
private final class ClipsProblemLabel: NSView {
    private static let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    var text = "" { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var fittingSize: NSSize { NSSize(width: ceil((text as NSString).size(withAttributes: [.font: Self.font]).width) + 22, height: 24) }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor(white: 0.08, alpha: 0.95).setFill()
        path.fill()
        ClipsLook.orange.withAlphaComponent(0.5).setStroke()
        path.stroke()
        ClipsLook.draw(text, font: Self.font, color: ClipsLook.orange, in: bounds.insetBy(dx: 9, dy: 0))
    }
}
