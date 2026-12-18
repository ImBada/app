import AppKit
import Combine
import SwiftUI

/// A mini deck window's content, top to bottom: the title row (number, what is loaded, the
/// Master Layers blend mode, eject, open, close), the video with the layer's opacity and
/// show/hide beside it, then the timeline, the time and the controls row (play, restart, loop,
/// rate, input mapping). As on a deck, the volume fader, mute and audio output show over the
/// video under the pointer. Its buttons are smaller than a deck's.
/// The deck starts with its window and stops when the window closes.
final class MiniDeckWindowRootView: DeckModelView {
    static let background = DeckLayout.background
    static let padding: CGFloat = 8
    static let spacing: CGFloat = 6
    static let rowSpacing: CGFloat = 5
    static let controlsHeight: CGFloat = 20
    /// Mappable buttons: a deck's are 32×26.
    static let buttonSize = NSSize(width: 26, height: 20)
    /// Borderless toolbar buttons: a deck's are 28×26.
    static let toolbarButtonSize = NSSize(width: 22, height: 20)
    /// The block under the video: timeline, time and controls.
    static let bottomHeight = DeckOverviewBarView.height + rowSpacing + DeckStatusLineView.height + rowSpacing
        + controlsHeight
    static let defaultSize = NSSize(width: 340, height: 284)
    static let minimumSize = NSSize(width: 220, height: 170)

    let deck: MiniDeckController
    private var player: PlayerViewModel { deck.player }
    private let master: MasterOutputViewModel

    let titleRow: MiniDeckTitleRowView
    let videoOverlay: DeckVideoOverlayView
    let opacityView: MiniDeckLayerOpacityView
    private let overviewBar: DeckOverviewBarView
    private let statusLine: DeckStatusLineView
    let playButton: MappableControlButton
    let restartButton: MappableControlButton
    let loopButton = ToolbarControlButton(symbol: "repeat", pointSize: 11, weight: .medium, size: toolbarButtonSize)
    let rateBar: MiniDeckRateBarView
    /// Input mapping is a borderless toolbar button in every window, even among mappable ones.
    let mappingButton = ToolbarControlButton(symbol: "link", pointSize: 11, size: toolbarButtonSize)
    private var preflightHost: NSView?
    private var windowDrag = WindowHeaderDrag()

    init(deck: MiniDeckController, master: MasterOutputViewModel) {
        self.deck = deck
        self.master = master
        let player = deck.player
        titleRow = MiniDeckTitleRowView(deck: deck, master: master)
        videoOverlay = DeckVideoOverlayView(player: player, midi: deck.midi, compact: true)
        deck.master = master
        opacityView = MiniDeckLayerOpacityView(deckNumber: deck.number, master: master, midi: deck.midi)
        overviewBar = DeckOverviewBarView(player: player, sync: nil, waveform: Just(nil).eraseToAnyPublisher(),
                                          showsHint: false)
        statusLine = DeckStatusLineView(player: player, sync: nil)
        playButton = MappableControlButton(action: .playPause, midi: deck.midi) { [weak player] in
            player?.togglePlayPause()
        }
        restartButton = MappableControlButton(action: .restart, midi: deck.midi) { [weak deck] in
            deck?.restart()
        }
        rateBar = MiniDeckRateBarView(player: player, midi: deck.midi, settings: .shared)
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        wantsLayer = true
        layer?.backgroundColor = Self.background.cgColor

        videoOverlay.makeAudioOutputPicker = { [weak player] dismiss in
            guard let player else { return nil }
            let selection = Binding(get: { player.deckAudioOutput }, set: { player.deckAudioOutput = $0 })
            let controller = NSHostingController(rootView: AudioOutputPopover(selection: selection, dismiss: dismiss))
            controller.sizingOptions = .preferredContentSize
            return controller
        }

        restartButton.setSymbol("backward.end.fill", pointSize: 10, weight: .medium)
        loopButton.toolTip = "Loop"
        loopButton.onPress = { [weak player] in
            guard let player, !player.isStillImage else { return }
            player.isLooping.toggle()
        }
        mappingButton.activeColor = .systemOrange
        mappingButton.onPress = { [weak midi = deck.midi] in midi?.toggleMappingMode() }

        for view in [titleRow, videoOverlay, opacityView, overviewBar, statusLine,
                     playButton, restartButton, loopButton, rateBar, mappingButton] as [NSView] {
            addSubview(view)
        }

        registerForDraggedTypes([.fileURL])
        observe(player.$playbackState)
        observe(player.$isLooping)
        observe(player.$isVideoLoaded)
        observe(player.$isStillImage)
        observe(player.mediaLoadPreflight.$state)
        observe(deck.midi.mappingChanges)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            deck.start()
        } else {
            // The window is closing: its delegate takes the deck out of it.
            videoOverlay.stop()
            deck.stop()
        }
    }

    // MARK: State

    override func reconcile() {
        super.reconcile()
        let isStill = player.isStillImage
        let showsPause = player.playbackState == .playing
        playButton.setSymbol(showsPause ? "pause.fill" : "play.fill", pointSize: 11, weight: .medium)
        playButton.help = showsPause ? "Pause" : "Play"
        restartButton.help = "Restart from the start of the playback range"

        loopButton.isEnabled = !isStill
        loopButton.isActive = player.isLooping
        mappingButton.isActive = deck.midi.isMappingMode
        mappingButton.toolTip = "Input Mapping (MIDI, OSC, keys)"

        setPreflightShown(player.mediaLoadPreflight.isActive)
        needsLayout = true
    }

    /// A long file asks before it loads, across the window over the video, so a short window's
    /// narrow video doesn't cut off its buttons.
    private func setPreflightShown(_ shown: Bool) {
        if shown, preflightHost == nil {
            let host = NSHostingView(rootView: MediaLoadPreflightView(preflight: player.mediaLoadPreflight)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.85))))
            host.sizingOptions = []
            host.safeAreaRegions = []
            addSubview(host)
            preflightHost = host
        } else if !shown, let host = preflightHost {
            host.removeFromSuperview()
            preflightHost = nil
        }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        func round(_ rect: NSRect) -> NSRect { DeckLayout.pixelRounded(rect, scale: scale) }
        let padding = Self.padding
        let width = max(0, bounds.width - padding * 2)
        var y = padding
        titleRow.frame = round(NSRect(x: padding, y: y, width: width, height: MiniDeckTitleRowView.height))
        y += MiniDeckTitleRowView.height + Self.rowSpacing

        // The video takes what the rows leave, 16:9 and centered, with the opacity bar and the
        // show/hide button beside it, as on Master Output.
        let videoAreaWidth = max(0, width - Self.spacing - MiniDeckLayerOpacityView.width)
        let videoAreaHeight = max(0, bounds.height - padding - Self.bottomHeight - Self.rowSpacing - y)
        let videoWidth = min(videoAreaWidth, videoAreaHeight * 16 / 9)
        let videoHeight = videoWidth * 9 / 16
        let video = NSRect(x: padding + (videoAreaWidth - videoWidth) / 2, y: y + (videoAreaHeight - videoHeight) / 2,
                           width: videoWidth, height: videoHeight)
        videoOverlay.frame = round(video)
        // As tall as the deck's waveform strip gives it, across the middle of the video.
        preflightHost?.frame = round(NSRect(x: padding, y: video.midY - 14, width: width, height: 28))
        opacityView.frame = round(NSRect(x: padding + width - MiniDeckLayerOpacityView.width, y: video.minY,
                                         width: MiniDeckLayerOpacityView.width, height: videoHeight))
        y += videoAreaHeight + Self.rowSpacing

        let toolbarSize = Self.toolbarButtonSize
        overviewBar.frame = round(NSRect(x: padding, y: y, width: width, height: DeckOverviewBarView.height))
        y += DeckOverviewBarView.height + Self.rowSpacing
        statusLine.frame = round(NSRect(x: padding, y: y, width: width, height: DeckStatusLineView.height))
        y += DeckStatusLineView.height + Self.rowSpacing

        var x = padding
        let size = Self.buttonSize
        func place(_ view: NSView, width: CGFloat, height: CGFloat, gap: CGFloat) {
            view.setFrame(shape: round(NSRect(x: x, y: y + ((Self.controlsHeight - height) / 2).rounded(),
                                              width: width, height: height)))
            x += width + gap
        }
        place(playButton, width: size.width, height: size.height, gap: 3)
        place(restartButton, width: size.width, height: size.height, gap: 5)
        place(loopButton, width: toolbarSize.width, height: toolbarSize.height, gap: 4)
        let rateWidth = max(40, padding + width - x - 4 - toolbarSize.width)
        place(rateBar, width: rateWidth, height: MiniDeckRateBarView.height, gap: 4)
        place(mappingButton, width: toolbarSize.width, height: toolbarSize.height, gap: 0)
    }

    // MARK: Dropping files

    /// The dragged video, worked out once per drag: telling a video from an image can read the file.
    private var draggedVideo: (sequence: Int, url: URL?)?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggedVideoURL(sender) == nil ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggedVideoURL(sender) == nil ? [] : .copy
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        draggedVideo = nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = draggedVideoURL(sender) else { return false }
        // A locked deck shows why it kept its media.
        guard let requestID = player.beginPendingLoad() else { return true }
        player.loadVideo(url: url, resolving: requestID)
        return true
    }

    /// A mini deck takes video only, not images or PDFs.
    private func draggedVideoURL(_ sender: NSDraggingInfo) -> URL? {
        if let draggedVideo, draggedVideo.sequence == sender.draggingSequenceNumber { return draggedVideo.url }
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL]
        let url = urls?.first.flatMap { MediaFileSupport.kind(for: $0) == .video ? $0 : nil }
        draggedVideo = (sender.draggingSequenceNumber, url)
        return url
    }

    // MARK: Window dragging

    /// The margin under the title bar moves the window, as on a deck.
    private func isUnderTitleBar(_ point: NSPoint) -> Bool {
        guard let window, !videoOverlay.frame.contains(point) else { return false }
        return point.y < window.frame.height - window.contentLayoutRect.height
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return isUnderTitleBar(convert(event.locationInWindow, from: nil))
    }

    override func shouldDelayWindowOrdering(for event: NSEvent) -> Bool {
        WindowHeaderDrag.delaysOrdering(for: event, in: self)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window, isUnderTitleBar(convert(event.locationInWindow, from: nil)) else {
            windowDrag.cancel()
            return super.mouseDown(with: event)
        }
        windowDrag.mouseDown(with: event, in: window)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, windowDrag.mouseDragged(with: event, in: window) else { return super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        guard windowDrag.mouseUp() else { return super.mouseUp(with: event) }
    }
}

// MARK: - Title row

/// The mini deck's title row: its number, what is loaded (which also drags the window), its
/// Master Layers blend mode, then eject, open and the close button.
final class MiniDeckTitleRowView: DeckModelView {
    static let height: CGFloat = 22
    private static let spacing: CGFloat = 6

    private let deck: MiniDeckController
    private let master: MasterOutputViewModel
    private var player: PlayerViewModel { deck.player }
    private var windowDrag = WindowHeaderDrag()

    let numberBadge = MiniDeckNumberBadge()
    let titleLabel = DeckWindowDragLabel()
    /// Master Output's blend mode pill, for the mini deck's layer.
    let blendPill: NSHostingView<MiniDeckBlendPill>
    let ejectButton = DeckEjectButton(pointSize: 10, size: MiniDeckWindowRootView.toolbarButtonSize)
    let openButton = MiniDeckOpenButton()
    let closeButton = DeckWindowCloseButton()

    init(deck: MiniDeckController, master: MasterOutputViewModel) {
        self.deck = deck
        self.master = master
        let number = deck.number
        blendPill = NSHostingView(rootView: MiniDeckBlendPill(selection: .normal, isEnabled: false) { [weak master] mode in
            guard let master, let id = master.regularLayer(forDeck: number)?.id else { return }
            master.setLayerBlendMode(id: id, blendMode: mode)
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

        for view in [numberBadge, titleLabel, blendPill, ejectButton, openButton, closeButton] as [NSView] {
            addSubview(view)
        }

        observe(player.$videoTitle)
        observe(player.$isVideoLoaded)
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
        ejectButton.isEnabled = player.isVideoLoaded && !blocked
        ejectButton.toolTip = blocked ? "Pause playback or unlock to eject" : "Eject media"
        openButton.toolTip = "Open File (⌘O)"

        let layer = master.regularLayer(forDeck: deck.number)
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
        let titleX = badgeSize.width + Self.spacing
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
        BlendModePillButton(modes: MasterLayerBlendMode.allCases, title: \.title, selection: selection,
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
