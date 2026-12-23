import AppKit
import SwiftUI

/// The mini deck's title row: its number, Play on Load, what is loaded (which also drags the
/// window), its Master Layers blend mode, then eject, open and the close button.
final class MiniDeckTitleRowView: DeckModelView {
    static let height: CGFloat = 22
    private static let spacing: CGFloat = 6

    private let deck: MiniDeckController
    private let master: MasterOutputViewModel
    private var player: PlayerViewModel { deck.player }
    private var windowDrag = WindowHeaderDrag()

    let numberBadge = MiniDeckNumberBadge()
    let playOnLoadButton: DeckPlayOnLoadButton
    let titleLabel = DeckWindowDragLabel()
    /// Master Output's blend mode pill, for the mini deck's layer.
    let blendPill: NSHostingView<MiniDeckBlendPill>
    let ejectButton = DeckEjectButton(pointSize: 10, size: MiniDeckWindowRootView.toolbarButtonSize)
    let openButton = MiniDeckOpenButton()
    let closeButton = DeckWindowCloseButton()

    init(deck: MiniDeckController, master: MasterOutputViewModel) {
        self.deck = deck
        self.master = master
        // It watches `master` but reads and changes the layer through the deck.
        assert(deck.master === master, "set the deck's master before making its views")
        playOnLoadButton = DeckPlayOnLoadButton(player: deck.player, pointSize: 11, size: NSSize(width: 20, height: 20))
        blendPill = NSHostingView(rootView: MiniDeckBlendPill(selection: .normal, isEnabled: false) { [weak deck] mode in
            deck?.setLayerBlendMode(mode)
        })
        blendPill.sizingOptions = []
        // The title row lies under the transparent title bar, whose safe area would move the pill.
        blendPill.safeAreaRegions = []
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: Self.height))
        numberBadge.text = MiniDeckNumbers.badge(for: deck.number)

        ejectButton.onPress = { [weak player = deck.player] in
            _ = player?.unloadVideo()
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
        observe(player.$playbackState)
        observe(master.$layerStack)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func closeWindow() { window?.close() }

    override func reconcile() {
        super.reconcile()
        let title = player.isVideoLoaded ? player.videoTitle : "No media loaded"
        if titleLabel.stringValue != title {
            titleLabel.stringValue = title
            needsLayout = true
        }
        let blocked = player.isMediaChangeBlocked
        ejectButton.isEnabled = (player.isVideoLoaded || player.isOpeningFile) && !blocked
        ejectButton.toolTip = blocked ? "Pause playback or unlock to eject" : "Eject media"
        openButton.toolTip = "Open File (⌘O)"

        let layer = deck.layer
        let selection = layer?.blendMode ?? .normal
        let enabled = layer != nil
        if blendPill.rootView.selection != selection || blendPill.rootView.isEnabled != enabled {
            var pill = blendPill.rootView
            pill.selection = selection
            pill.isEnabled = enabled
            blendPill.rootView = pill
        }
    }

    /// The pill's size: as wide as its longest mode, so it holds still.
    private lazy var blendPillSize: NSSize = {
        // Measured on a hosting view that sizes itself; the placed one takes the frames it is given.
        let probe = NSHostingView(rootView: blendPill.rootView)
        probe.safeAreaRegions = []
        let size = probe.fittingSize
        return NSSize(width: ceil(size.width), height: MiniDeckBlendPill.height)
    }()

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
        placeTrailing(blendPill, size: blendPillSize)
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

/// Master Output's blend mode pill for a mini deck's layer, 20 points tall to fit its title row;
/// dimmed while the deck has no layer.
struct MiniDeckBlendPill: View {
    static let height: CGFloat = 20
    var selection: MasterLayerBlendMode
    var isEnabled: Bool
    let onSelect: (MasterLayerBlendMode) -> Void

    var body: some View {
        ChoicePillButton(choices: MasterLayerBlendMode.allCases, title: \.title, selection: selection, help: "Blend Mode",
                            height: Self.height, onSelect: onSelect)
            .disabled(!isEnabled)
            .environment(\.colorScheme, .dark)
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
