import AppKit

/// The mini deck's title row: its number, Play on Load, what is loaded (which also drags the
/// window), its Master Layers blend mode, then eject, open and the close button.
final class MiniDeckTitleRowView: DeckModelView {
    static let height: CGFloat = 22
    private static let spacing: CGFloat = 6
    /// Fits the row; Master Output's is a little taller.
    static let blendPillHeight: CGFloat = 20

    private let deck: MiniDeckController
    private let master: MasterOutputViewModel
    private var player: PlayerViewModel { deck.player }
    private var windowDrag = WindowHeaderDrag()

    let numberBadge = MiniDeckNumberBadge()
    let playOnLoadButton: DeckPlayOnLoadButton
    let titleLabel = DeckWindowDragLabel()
    /// Master Output's blend mode pill, for the mini deck's layer.
    let blendPill: ChoicePillControlButton<MasterLayerBlendMode>
    let ejectButton = DeckEjectButton(pointSize: 10, size: MiniDeckWindowRootView.toolbarButtonSize)
    let openButton = MiniDeckOpenButton()
    let closeButton = DeckWindowCloseButton()

    init(deck: MiniDeckController, master: MasterOutputViewModel) {
        self.deck = deck
        self.master = master
        // It watches `master` but reads and changes the layer through the deck.
        assert(deck.master === master, "set the deck's master before making its views")
        playOnLoadButton = DeckPlayOnLoadButton(player: deck.player, pointSize: 11, size: NSSize(width: 20, height: 20))
        blendPill = ChoicePillControlButton(choices: MasterLayerBlendMode.allCases, title: \.title, selection: .normal,
                                            help: "Blend Mode", height: Self.blendPillHeight) { [weak deck] mode in
            deck?.setLayerBlendMode(mode)
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.height))
        numberBadge.text = MiniDeckNumbers.badge(for: deck.number)

        ejectButton.onPress = { [weak player = deck.player] in
            guard let player else { return }
            // A mini deck has no other place to stop a web video's download or put away its failure.
            if player.webVideoDownloadState == .idle {
                player.unloadVideo()
            } else {
                player.cancelWebVideoLoad()
            }
        }
        openButton.onPress = { [weak player = deck.player] in player?.openFile(videoOnly: true) }
        closeButton.button.target = self
        closeButton.button.action = #selector(closeWindow)

        for view in [numberBadge, playOnLoadButton, titleLabel, blendPill, ejectButton, openButton, closeButton] as [NSView] {
            addSubview(view)
        }

        observe(player.$videoTitle)
        observe(player.$isVideoLoaded)
        observe(player.$isOpeningFile)
        observe(player.$isMediaLoadLocked)
        observe(player.$webVideoDownloadState)
        observe(player.$playbackState)
        observe(master.$layerStack)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func closeWindow() { window?.close() }

    override func reconcile() {
        super.reconcile()
        let title = shownTitle
        if titleLabel.stringValue != title {
            titleLabel.stringValue = title
            needsLayout = true
        }
        let blocked = player.isMediaChangeBlocked
        switch player.webVideoDownloadState {
        case .idle:
            ejectButton.isEnabled = (player.isVideoLoaded || player.isOpeningFile) && !blocked
            ejectButton.toolTip = blocked ? "Pause playback or unlock to eject" : "Eject media"
            titleLabel.toolTip = nil
        case .failed(let message):
            ejectButton.isEnabled = true
            ejectButton.toolTip = "Dismiss"
            titleLabel.toolTip = message
        case .validating, .downloading, .processing:
            ejectButton.isEnabled = true
            ejectButton.toolTip = "Cancel download"
            titleLabel.toolTip = nil
        }
        openButton.toolTip = "Open File (⌘O)"

        let layer = deck.layer
        blendPill.selection = layer?.blendMode ?? .normal
        // Dimmed while the deck has no layer.
        blendPill.isEnabled = layer != nil
    }

    /// What is loaded, or how the download of a dropped web video goes, which a mini deck shows
    /// nowhere else. Those texts are short: the title has about 90 points at the default size.
    private var shownTitle: String {
        switch player.webVideoDownloadState {
        case .idle:
            return player.isVideoLoaded ? player.videoTitle : "No media loaded"
        case .downloading(let progress):
            guard let fraction = progress.fractionCompleted else { return "Loading…" }
            return "Loading… \(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
        case .validating, .processing:
            return "Loading…"
        case .failed:
            return "Load failed"
        }
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        var x = bounds.width
        func placeTrailing(_ view: NSView, size: NSSize) {
            x -= size.width
            view.setFrame(shape: NSRect(x: x, y: ((height - size.height) / 2).rounded(), width: size.width, height: size.height))
        }
        x -= 3
        placeTrailing(closeButton, size: DeckWindowCloseButton.size)
        x -= Self.spacing
        for (index, button) in ([openButton, ejectButton] as [ToolbarControlButton]).enumerated() {
            if index > 0 { x -= ToolbarButtonLook.spacing }
            placeTrailing(button, size: button.size)
        }
        x -= Self.spacing
        placeTrailing(blendPill, size: blendPill.size)
        x -= Self.spacing

        let badgeSize = numberBadge.fittingSize
        numberBadge.frame = NSRect(x: 0, y: ((height - badgeSize.height) / 2).rounded(),
                                   width: badgeSize.width, height: badgeSize.height)
        let button = playOnLoadButton.size
        let buttonX = badgeSize.width + DeckPlayOnLoadButton.titleGap
        playOnLoadButton.setFrame(shape: NSRect(x: buttonX, y: ((height - button.height) / 2).rounded(),
                                                width: button.width, height: button.height))
        let titleX = buttonX + button.width + DeckPlayOnLoadButton.titleGap
        let available = max(0, x - titleX - Self.spacing)
        let size = titleLabel.textSize
        placeLabel(titleLabel, textRect: NSRect(x: titleX, y: (height - size.height) / 2,
                                                width: min(size.width, available), height: size.height))
    }

    // The row's free space and the title move the window, as on a deck.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool { WindowHeaderDrag.delaysOrdering(for: event, in: self) }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        windowDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        _ = windowDrag.mouseDragged(with: event, in: window)
    }

    override func mouseUp(with event: NSEvent) {
        _ = windowDrag.mouseUp()
    }
}

/// "M1" in a small rounded box at the start of the title row.
final class MiniDeckNumberBadge: NSView {
    private let label = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 11, weight: .bold), color: .white)
    var text: String {
        get { label.stringValue }
        set { label.stringValue = newValue; invalidateIntrinsicContentSize(); needsLayout = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.1).cgColor
        layer?.cornerRadius = 4
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize {
        let size = label.textSize
        return NSSize(width: ceil(size.width) + 10, height: ceil(size.height) + 4)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        placeLabel(label, centeredIn: bounds)
    }
}

/// Opens a file, also with ⌘O while the mini deck's window is key.
final class MiniDeckOpenButton: ToolbarControlButton {
    init() {
        super.init(symbol: "folder", pointSize: 12, size: MiniDeckWindowRootView.toolbarButtonSize)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, DeckInputMenuButton.isOpenFileShortcut(event) else {
            return super.performKeyEquivalent(with: event)
        }
        onPress()
        return true
    }
}
