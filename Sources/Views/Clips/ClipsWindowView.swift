import AppKit
import Combine

/// The Clips window's content: the tabs in a sidebar under the window's name, and beside it the tab shown: its name and
/// buttons in the header, and the clips, a Bank's under the deck they play on, a Matrix's between the
/// heads of its rows and columns. While inputs are mapped, a line at the bottom says what waits.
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
    /// What the tab's name keeps beside a long one of the window.
    private static let minimumTabNameWidth: CGFloat = 60
    private static let problemDuration: TimeInterval = 3

    let model: ClipsModel
    /// Shows a web video's page; nil in a build without the Web Browser.
    let openLink: ((URL) -> Void)?
    /// Shows a deck's or mini deck's window, which opens if it was closed.
    let showDeck: (Int) -> Void
    let sidebar: ClipsSidebarView
    let deckRow: ClipsDeckRow
    let grid: ClipsGridView
    private let gridScrollView: NSScrollView
    let deckHeads: ClipsDeckHeads
    let columnHeads: ClipsColumnHeads
    let mappingBar = ClipsMappingBar()
    private let sidebarHeader = NSView()
    private let resizeHandle = PlaylistSidebarResizeHandle()
    private let headerLine = NSView()
    let addTabButton = ToolbarControlButton(symbol: "plus", pointSize: 11, weight: .medium, size: toolSize)
    let sidebarButton = ToolbarControlButton(symbol: "sidebar.left", pointSize: 11, weight: .medium, size: toolSize)
    let nameButton = WindowNameButton()
    let tabLabel = WindowChrome.shownNameLabel()
    /// Of a Bank, whose clips fill the width. A Matrix has the two for their size there.
    let perRowButton = ClipsPerRowButton()
    let smallerButton = ToolbarControlButton(symbol: "minus", pointSize: 11, weight: .medium, size: toolSize)
    let largerButton = ToolbarControlButton(symbol: "plus", pointSize: 11, weight: .medium, size: toolSize)
    let moreButton = ToolbarControlButton(symbol: "ellipsis", pointSize: 12, weight: .bold, size: toolSize)
    let mappingButton: InputMappingButton
    private let problemLabel = ClipsProblemLabel()
    private var problemEnd: DispatchWorkItem?
    /// The menu of the name.
    var makeNameMenu: () -> NSMenu = { NSMenu() }
    private var progressTimer: Timer?
    private var occlusionObserver: NSObjectProtocol?

    /// The mini decks' handlers that are in mapping mode together with the window's own.
    private var mappedMinis: [MIDIViewModel] {
        get { model.mappedMinis }
        set {
            model.mappedMinis = newValue
            for mini in newValue {
                mini.learnsKeys = { [weak self, weak mini] in self?.learnsKeys(for: mini, typedIn: NSApp.keyWindow) ?? true }
            }
            miniSubscriptions = newValue.map { $0.mappingChanges.sink { [weak self] in self?.setNeedsReconcile() } }
        }
    }
    private var miniSubscriptions: [AnyCancellable] = []

    init(model: ClipsModel, openLink: ((URL) -> Void)? = nil, miniDeck: @escaping (Int) -> MiniDeckController? = { _ in nil },
         showDeck: @escaping (Int) -> Void = { _ in }) {
        self.model = model
        self.openLink = openLink
        self.showDeck = showDeck
        sidebar = ClipsSidebarView(model: model)
        deckRow = ClipsDeckRow(model: model)
        grid = ClipsGridView(model: model)
        gridScrollView = grid.makeScrollView()
        deckHeads = ClipsDeckHeads(model: model, grid: grid, miniDeck: miniDeck)
        columnHeads = ClipsColumnHeads(model: model, grid: grid)
        mappingButton = InputMappingButton(midi: model.midi, pointSize: 11, size: Self.toolSize)
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = ClipsLook.background.cgColor
        for view in [sidebarHeader, headerLine] { view.wantsLayer = true }
        sidebarHeader.layer?.backgroundColor = FXLook.background.cgColor
        headerLine.layer?.backgroundColor = FXLook.hairline.cgColor
        moreButton.rotatesSymbolQuarterTurn = true
        problemLabel.isHidden = true

        for view in [sidebarHeader, sidebar, deckRow, grid.scrollView, deckHeads, columnHeads, resizeHandle, headerLine, addTabButton, sidebarButton, nameButton, tabLabel,
                     perRowButton, smallerButton, largerButton, moreButton, mappingButton, mappingBar, problemLabel] as [NSView] {
            addSubview(view)
        }

        nameButton.onPress = { [weak self] in
            guard let self else { return }
            self.endRenaming()
            self.nameButton.popUp(self.makeNameMenu(), at: NSPoint(x: 0, y: self.nameButton.bounds.maxY + 4))
        }
        addTabButton.toolTip = "New Tab"
        addTabButton.onPress = { [weak self] in
            guard let self else { return }
            self.endRenaming()
            self.addTabButton.popUp(self.newTabMenu(), at: NSPoint(x: 0, y: self.addTabButton.bounds.maxY + 4))
        }
        sidebarButton.onPress = { [weak model] in if let model { model.setSidebarVisible(!model.isSidebarVisible) } }
        perRowButton.onPress = { [weak self] in
            guard let self else { return }
            self.endRenaming()
            self.perRowButton.popUp(self.perRowMenu(), at: NSPoint(x: 0, y: self.perRowButton.bounds.maxY + 4))
        }
        smallerButton.toolTip = "Smaller Clips"
        smallerButton.onPress = { [weak model] in if let model { model.setTileStep(model.tileStep - 1) } }
        largerButton.toolTip = "Larger Clips"
        largerButton.onPress = { [weak model] in if let model { model.setTileStep(model.tileStep + 1) } }
        moreButton.toolTip = "Tab Options"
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
        grid.makeMenu = { [weak self] clip, time, place in
            clip.map { self?.clipMenu($0, frameTime: time) } ?? self?.emptyMenu(at: place)
        }
        grid.onScroll = { [weak self] in
            self?.deckHeads.placeHeads()
            self?.columnHeads.needsDisplay = true
        }
        deckHeads.addRowButton.onPress = { [weak self] in
            guard let self else { return }
            self.endRenaming()
            let button = self.deckHeads.addRowButton
            self.newRowMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
        }
        deckHeads.willPress = { [weak self] in self?.endRenaming() }
        deckHeads.makeMenu = { [weak self] in self?.rowMenu($0) }
        columnHeads.willPress = { [weak self] in self?.endRenaming() }
        columnHeads.makeMenu = { [weak self] in self?.columnMenu($0) }
        columnHeads.makePlaceMenu = { [weak self] in self?.placeMenu($0) }
        grid.makePlaceMenu = { [weak self] in self?.placeMenu($0) }

        observe(model.changes)
        // What is on the decks of a Matrix, and an eye that waits for Quantize.
        observe(model.master.$deckSubtitles)
        observe(model.master.quantizer.changes)
        model.midi.mappingChanges.sink { [weak self] in self?.setNeedsReconcile() }.store(in: &subscriptions)
        model.problems.sink { [weak self] in self?.showProblem($0) }.store(in: &subscriptions)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var headerDecorations: [NSView] { [sidebarHeader, tabLabel, headerLine] }

    // MARK: State

    /// Not while its window is closed: nothing is laid out that no one sees.
    private var isShown = true { didSet { grid.isShown = isShown } }

    private var isMapping: Bool { model.midi.store.isMappingMode }
    private var isMatrix: Bool { model.library.selected.kind == .matrix }

    override func reconcile() {
        super.reconcile()
        guard isShown else { return deckHeads.letGo() }
        nameButton.name = model.library.name
        tabLabel.stringValue = model.library.selected.name
        let hasRows = !model.library.selected.rows.isEmpty
        deckRow.isHidden = isMatrix
        deckHeads.isHidden = !isMatrix
        columnHeads.isHidden = !isMatrix || !hasRows
        grid.scrollView.isHidden = isMatrix && !hasRows
        // For a Bank too, so it lets go of mini decks.
        deckHeads.update()
        updateMappedMinis()
        // A hidden field takes no keys.
        if !model.isSidebarVisible { sidebar.endRenaming(saving: true) }
        sidebarButton.toolTip = model.isSidebarVisible ? "Hide Tabs" : "Show Tabs"
        perRowButton.count = model.perRow
        perRowButton.isHidden = isMatrix
        (smallerButton.isHidden, largerButton.isHidden) = (!isMatrix, !isMatrix)
        smallerButton.isEnabled = model.tileStep > 0
        largerButton.isEnabled = model.tileStep < ClipsModel.tileWidths.count - 1
        for view in [sidebarHeader, sidebar, resizeHandle, addTabButton] as [NSView] { view.isHidden = !model.isSidebarVisible }
        mappingBar.isHidden = !isMapping
        if isMapping { mappingBar.show(model) }
        sidebar.update()
        if !isMatrix { deckRow.update() }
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
        // In the place of both.
        perRowButton.setFrame(shape: smallerButton.frame.union(largerButton.frame))
        // As in the other windows, and in the same place without the sidebar.
        let nameX = WindowChrome.trafficLightInset - WindowNameButton.inset
        let nameEnd = model.isSidebarVisible ? addTabButton.frame.minX : right - Self.toolSize.width - 9 - Self.minimumTabNameWidth
        nameButton.setFrame(shape: NSRect(x: nameX, y: controlY, width: max(min(nameButton.fittingWidth, nameEnd - nameX), 0),
                                          height: Self.toolSize.height))
        let toggleX = model.isSidebarVisible ? left + 6 : nameButton.frame.maxX
        place(sidebarButton, x: toggleX)
        let tabX = toggleX + Self.toolSize.width + 5
        let tabHeight = ceil(tabLabel.intrinsicContentSize.height)
        tabLabel.frame = NSRect(x: tabX, y: ((WindowChrome.headerHeight - tabHeight) / 2).rounded() - PlaylistWindowLayout.toolbarTitleRaise,
                                width: max(right - tabX - 4, 0), height: tabHeight)

        let mainWidth = width - left
        // Before another size can move it.
        grid.keepOrigin()
        if isMatrix {
            let hasRows = !columnHeads.isHidden
            let (top, headsWidth) = hasRows ? (header + ClipsColumnHeads.height, ClipsDeckHeads.width) : (header, mainWidth)
            columnHeads.frame = NSRect(x: left + headsWidth, y: header, width: mainWidth - headsWidth, height: ClipsColumnHeads.height)
            deckHeads.frame = NSRect(x: left, y: top, width: headsWidth, height: max(bottom - top, 0))
            grid.scrollView.frame = NSRect(x: left + headsWidth, y: top, width: mainWidth - headsWidth, height: max(bottom - top, 0))
        } else {
            let rowHeight = deckRow.height(forWidth: mainWidth)
            deckRow.frame = NSRect(x: left, y: header, width: mainWidth, height: rowHeight)
            grid.scrollView.frame = NSRect(x: left, y: header + rowHeight, width: mainWidth, height: max(bottom - header - rowHeight, 0))
        }
        grid.update()
        if isMatrix {
            deckHeads.placeHeads()
            columnHeads.needsDisplay = true
        }
        mappingBar.frame = NSRect(x: 0, y: bounds.height - ClipsMappingBar.height, width: width, height: ClipsMappingBar.height)
        let problemSize = problemLabel.fittingSize
        let problemWidth = min(problemSize.width, mainWidth - 16)
        problemLabel.frame = NSRect(x: (left + (mainWidth - problemWidth) / 2).rounded(), y: bottom - problemSize.height - 10,
                                    width: problemWidth, height: problemSize.height)
    }

    // MARK: Input mapping

    /// The eye and the opacity of a mini deck are mapped in its own window too, so their inputs are the
    /// mini deck's: while a Matrix with its row is shown, both are in mapping mode together.
    private func updateMappedMinis() {
        guard isMapping else { return endMappedMinis() }
        let minis = isMatrix ? deckHeads.miniMIDIs : []
        if !minis.elementsEqual(mappedMinis, by: ===) {
            let left = mappedMinis.filter { old in !minis.contains { $0 === old } }
            mappedMinis = minis
            for midi in left where midi.isMappingMode { midi.cancelMapping() }
            // What waits in this window goes on waiting.
            let waiting = model.midi.store.pendingClip
            MIDIViewModel.startMapping(together: [model.midi] + minis)
            if let waiting { model.midi.selectClipForMapping(waiting) }
        } else if !minis.allSatisfy(\.isMappingMode) {
            // A mini deck's own button ended it.
            model.midi.cancelMapping()
            endMappedMinis()
        }
    }

    /// A mini deck learns what is typed here and in its own window.
    func learnsKeys(for mini: MIDIViewModel?, typedIn typed: NSWindow?) -> Bool {
        typed === window || (typed?.contentView as? MiniDeckWindowRootView)?.deck.midi === mini
    }

    private func endMappedMinis() {
        let minis = mappedMinis
        guard !minis.isEmpty else { return }
        mappedMinis = []
        for midi in minis where midi.isMappingMode { midi.cancelMapping() }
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
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.grid.updateProgress() }
        }
        timer.tolerance = 0.03
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    /// Keeps the names that are being typed.
    private func endRenaming() {
        grid.endRenaming(saving: true)
        sidebar.endRenaming(saving: true)
    }

    /// The window opens, with what changed while it was closed.
    func start() {
        guard !isShown else { return }
        isShown = true
        reconcile()
    }

    /// The window closes.
    func stop() {
        defer { isShown = false }
        // An alert would stay on the closed window until it opens again.
        let onTakenName = sidebar.onTakenName
        sidebar.onTakenName = {}
        endRenaming()
        sidebar.onTakenName = onTakenName
        endMappedMinis()
        progressTimer?.invalidate()
        progressTimer = nil
    }
}

/// How many clips a Bank has in a row, with the menu to change it. Not mappable, so without a border.
@MainActor
final class ClipsPerRowButton: ToolbarControlButton {
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)

    var count = 0 { didSet { if count != oldValue { needsDisplay = true } } }

    init() {
        super.init(symbol: nil)
        toolTip = "Clips per Row"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        let rect = shapeRect
        let scale = window?.backingScaleFactor ?? 2
        SymbolImageCache.draw("rectangle.split.3x1", pointSize: 10.5, weight: .medium, color: .white.withAlphaComponent(ToolbarButtonLook.iconAlpha),
                              centeredIn: NSRect(x: rect.minX + 3, y: rect.minY, width: 16, height: rect.height), scale: scale)
        ClipsLook.draw("\(count)", font: Self.font, color: .white.withAlphaComponent(ToolbarButtonLook.iconAlpha),
                       in: NSRect(x: rect.minX + 19, y: rect.minY, width: 17, height: rect.height))
        SymbolImageCache.draw("chevron.down", pointSize: 7, weight: .bold, color: .white.withAlphaComponent(0.5),
                              centeredIn: NSRect(x: rect.maxX - 12, y: rect.minY, width: 8, height: rect.height), scale: scale)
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
