import AppKit
import Combine
import SwiftUI

/// The deck window's content: the video, the title row, the scene that holds the waveform, the
/// still image controls, the web importer or the preflight, the timeline, the controls, the rate
/// fader and the hot cue row. The deck starts with its window and stops when the window closes.
final class DeckWindowRootView: DeckModelView {
    static let background = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1)
    private static let sceneTransitionDuration: TimeInterval = 0.22

    let deck: DeckController
    private var player: PlayerViewModel { deck.player }
    private let presentation = HotCuePresentation()
    private let importModel = DeckWebVideoImportModel()

    private let resizer = DeckHotCueWindowResizer()
    private let videoOverlay: DeckVideoOverlayView
    private let titleRow: DeckTitleRowView
    private let sceneView = DeckSceneView()
    private let waveformStrip: DeckWaveformStripView
    private var stillControls: DeckStillImageControlsView?
    private var importHost: NSView?
    private var preflightHost: NSView?
    private let lockNotice = DeckMediaLockedNoticeView()
    private let overviewBar: DeckOverviewBarView
    private let statusLine: DeckStatusLineView
    private let controlsRow: DeckControlsRowView
    private let rateFader: DeckRateFaderView
    private let hotCueReveal: DeckHotCueRevealView

    private var scene: Scene = .waveform
    private var isImportShown = false
    private var isPreflightShown = false
    private var isStillImageShown = false
    private var isLockNoticeShown = false
    private var isHotCueExpanded = false
    /// The panel's height while the window grows for the hot cues; `nil` fills the window.
    private var panelHeight: CGFloat?
    private var layoutSize: NSSize = .zero

    enum Scene { case preflight, webImport, stillImage, waveform }

    init(deck: DeckController) {
        self.deck = deck
        let player = deck.player
        let waveform = Self.shownWaveform(player: player, waveform: deck.waveform)
        videoOverlay = DeckVideoOverlayView(player: player, midi: deck.midi)
        titleRow = DeckTitleRowView(player: player, servers: SyphonServerBrowser.shared.$servers.eraseToAnyPublisher(),
                                    updater: .shared)
        waveformStrip = DeckWaveformStripView(player: player, midi: deck.midi, waveform: waveform)
        overviewBar = DeckOverviewBarView(player: player, sync: deck.sync, waveform: waveform)
        statusLine = DeckStatusLineView(player: player, sync: deck.sync)
        controlsRow = DeckControlsRowView(player: player, midi: deck.midi, sync: deck.sync,
                                          revealProgress: presentation.$revealHeight
                                              .map { $0 / HotCuePresentation.expandedHeight }
                                              .eraseToAnyPublisher())
        rateFader = DeckRateFaderView(player: player, midi: deck.midi, settings: .shared)
        hotCueReveal = DeckHotCueRevealView(player: player, midi: deck.midi, presentation: presentation)
        super.init(frame: NSRect(x: 0, y: 0, width: AppDelegate.deckMinWidth, height: AppDelegate.deckMinHeight))
        wantsLayer = true
        layer?.backgroundColor = Self.background.cgColor

        addSubview(resizer)
        addSubview(videoOverlay)
        addSubview(titleRow)
        addSubview(sceneView)
        sceneView.addSubview(waveformStrip)
        sceneView.addSubview(lockNotice)
        addSubview(overviewBar)
        addSubview(statusLine)
        addSubview(controlsRow)
        addSubview(rateFader)
        lockNotice.isHidden = true

        videoOverlay.makeAudioOutputPicker = { [weak player] dismiss in
            guard let player else { return nil }
            let selection = Binding(get: { player.deckAudioOutput }, set: { player.deckAudioOutput = $0 })
            let controller = NSHostingController(rootView: AudioOutputPopover(selection: selection, dismiss: dismiss))
            controller.sizingOptions = .preferredContentSize
            return controller
        }
        titleRow.actions = DeckTitleRowView.Actions(
            toggleURLImport: { [weak self] in self?.importModel.isPresented.toggle() },
            showWebBrowser: { [weak player] in
                guard let player else { return }
                DeckWebBrowser.show(for: player)
            },
            showWebBrowserWindow: { WebBrowserWindowController.shared.showWindow() },
            newDeck: { AppDelegate.openNewDeck() },
            showPlaylist: { PlaylistWindowController.shared.showWindow() },
            showMasterOutput: { MasterOutputWindowController.shared.showWindow() },
            showSettings: { SettingsWindowController.shared.showWindow() },
            closeWindow: { [weak self] in self?.window?.close() }
        )
        controlsRow.onToggleHotCues = { [weak self] in self?.toggleHotCues() }
        resizer.onRevealHeightChange = { [weak self] height in
            guard let self else { return }
            self.presentation.reveal(to: height)
            self.updateHotCueReveal()
        }
        resizer.onPanelHeightChange = { [weak self] height in
            self?.panelHeight = height
            self?.needsLayout = true
        }

        registerForDraggedTypes([.fileURL])
        observe(player.$isStillImage)
        observe(player.$isPDF)
        observe(player.mediaLoadPreflight.$state)
        observe(player.$isMediaChangeBlockedNoticeVisible)
        observe(importModel.$isPresented)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The waveform a deck shows: the linked browser tab's while its input is active.
    private static func shownWaveform(player: PlayerViewModel,
                                      waveform: WaveformViewModel) -> AnyPublisher<WaveformData?, Never> {
        Publishers.CombineLatest3(player.$browserInputActive, player.$browserWaveformData, waveform.$waveformData)
            .map { browserActive, browserData, fileData in browserActive ? browserData : fileData }
            .eraseToAnyPublisher()
    }

    // MARK: Lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            deck.start()
        } else {
            // The window is closing: its delegate takes the deck out of it.
            resizer.stopAnimation()
            videoOverlay.stop()
            deck.stop()
        }
    }

    // MARK: State

    override func reconcile() {
        super.reconcile()
        let preflightActive = player.mediaLoadPreflight.isActive
        let preflightStarted = preflightActive && !isPreflightShown
        let importToggled = importModel.isPresented != isImportShown
        isPreflightShown = preflightActive
        isImportShown = importModel.isPresented
        titleRow.isURLImportPresented = isImportShown

        if player.isStillImage != isStillImageShown {
            isStillImageShown = player.isStillImage
            if isStillImageShown {
                overviewBar.removeFromSuperview()
                statusLine.removeFromSuperview()
            } else {
                addSubview(overviewBar, positioned: .below, relativeTo: controlsRow)
                addSubview(statusLine, positioned: .below, relativeTo: controlsRow)
            }
        }
        let newScene: Scene = preflightActive ? .preflight
            : isImportShown ? .webImport
            : player.isStillImage ? .stillImage
            : .waveform
        if newScene != scene {
            // Only opening or closing the importer slides the scenes; the rest swap at once.
            setScene(newScene, animated: importToggled && !preflightStarted && window != nil)
        }
        setLockNoticeShown(player.isMediaChangeBlockedNoticeVisible)
        needsLayout = true

        // A load that needs checking replaces the importer.
        if preflightStarted, importModel.isPresented { importModel.isPresented = false }
    }

    private func toggleHotCues() {
        isHotCueExpanded.toggle()
        controlsRow.isHotCueExpanded = isHotCueExpanded
        hotCueReveal.isExpanded = isHotCueExpanded
        resizer.setExpanded(isHotCueExpanded)
        updateHotCueReveal()
        // Folding the row lets go of SHIFT, which only the row shows.
        if !isHotCueExpanded { deck.midi.setLocalHotCueShiftHeld(false) }
    }

    /// The hot cue row is in the window while it is unfolded or still folding.
    private func updateHotCueReveal() {
        let shown = isHotCueExpanded || presentation.revealHeight > 0
        if shown, hotCueReveal.superview == nil {
            addSubview(hotCueReveal)
        } else if !shown, hotCueReveal.superview != nil {
            hotCueReveal.removeFromSuperview()
        }
        needsLayout = true
        hotCueReveal.needsLayout = true
    }

    // MARK: Scenes

    private func sceneContent(_ scene: Scene) -> NSView {
        switch scene {
        case .waveform:
            return waveformStrip
        case .stillImage:
            if let stillControls { return stillControls }
            let view = DeckStillImageControlsView(player: player)
            stillControls = view
            return view
        case .webImport:
            if let importHost { return importHost }
            let host = Self.host(DeckWebVideoImportHost(model: importModel, player: player))
            importHost = host
            return host
        case .preflight:
            if let preflightHost { return preflightHost }
            let host = Self.host(MediaLoadPreflightView(preflight: player.mediaLoadPreflight).ignoresSafeArea())
            preflightHost = host
            return host
        }
    }

    private func existingSceneContent(_ scene: Scene) -> NSView? {
        switch scene {
        case .waveform: return waveformStrip
        case .stillImage: return stillControls
        case .webImport: return importHost
        case .preflight: return preflightHost
        }
    }

    private static func host<Content: View>(_ view: Content) -> NSView {
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        return host
    }

    /// Shows `newScene`. Animated, the importer slides in from the trailing edge as the scene
    /// it covers slides out to the leading edge, both fading, and the reverse on closing.
    private func setScene(_ newScene: Scene, animated: Bool) {
        let oldScene = scene
        scene = newScene
        let outgoing = sceneContent(oldScene)
        let incoming = sceneContent(newScene)
        sceneView.addSubview(incoming, positioned: .below, relativeTo: lockNotice)
        let target = sceneFrame(for: newScene)
        guard animated, oldScene != .preflight, newScene != .preflight else {
            // Stops a slide still under way.
            sceneView.departing[ObjectIdentifier(incoming)] = nil
            incoming.layer?.removeAllAnimations()
            incoming.frame = target
            incoming.alphaValue = 1
            removeScene(oldScene)
            return
        }
        let width = sceneView.bounds.width
        let incomingOffset = newScene == .webImport ? width : -width
        let outgoingOffset = oldScene == .webImport ? width : -width
        if sceneView.departing[ObjectIdentifier(incoming)] == nil {
            incoming.frame = target.offsetBy(dx: incomingOffset, dy: 0)
            incoming.alphaValue = 0
        } else if let shown = incoming.layer?.presentation() {
            // Turning back mid-slide: from where it is on screen.
            incoming.frame = target.offsetBy(dx: shown.frame.minX - target.minX, dy: 0)
            incoming.alphaValue = CGFloat(shown.opacity)
        }
        sceneView.departing[ObjectIdentifier(incoming)] = nil
        sceneView.departing[ObjectIdentifier(outgoing)] = outgoingOffset
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.sceneTransitionDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            incoming.animator().frame = target
            incoming.animator().alphaValue = 1
            outgoing.animator().frame = sceneFrame(for: oldScene).offsetBy(dx: outgoingOffset, dy: 0)
            outgoing.animator().alphaValue = 0
        } completionHandler: { [weak self, weak outgoing] in
            guard let self else { return }
            self.needsLayout = true
            guard let outgoing, self.sceneView.departing[ObjectIdentifier(outgoing)] != nil else { return }
            self.sceneView.departing[ObjectIdentifier(outgoing)] = nil
            self.removeScene(oldScene)
        }
    }

    /// Takes a scene out of the window, unless it is showing again. The importer and the
    /// preflight start afresh each time, as SwiftUI made them.
    private func removeScene(_ removed: Scene) {
        guard removed != scene, let view = existingSceneContent(removed) else { return }
        sceneView.departing[ObjectIdentifier(view)] = nil
        view.removeFromSuperview()
        view.alphaValue = 1
        switch removed {
        case .webImport: importHost = nil
        case .preflight: preflightHost = nil
        case .stillImage, .waveform: break
        }
    }

    private func sceneFrame(for scene: Scene) -> NSRect {
        scene == .waveform ? currentLayout().waveform : sceneView.bounds
    }

    // MARK: Lock notice

    private func setLockNoticeShown(_ shown: Bool) {
        guard shown != isLockNoticeShown else { return }
        isLockNoticeShown = shown
        lockNotice.setShown(shown, animated: window != nil)
    }

    // MARK: Layout

    private func currentLayout() -> DeckLayout {
        DeckLayout(size: bounds.size, panelHeight: panelHeight, revealHeight: presentation.revealHeight,
                   isStillImage: player.isStillImage, isPDF: player.isPDF,
                   scale: window?.backingScaleFactor ?? 2)
    }

    override func layout() {
        super.layout()
        if resizer.frame != bounds {
            resizer.frame = bounds
            resizer.needsLayout = true
        }
        let layout = currentLayout()
        videoOverlay.frame = layout.video
        titleRow.frame = layout.titleRow
        sceneView.frame = layout.scene
        overviewBar.frame = layout.overviewBar
        statusLine.frame = layout.statusLine
        controlsRow.frame = layout.controlsRow
        rateFader.frame = layout.rateFader
        lockNotice.frame = sceneView.bounds
        // A sliding scene is placed when its slide ends.
        if !isSceneAnimating { sceneContent(scene).frame = sceneFrame(for: scene) }
        if hotCueReveal.superview != nil {
            hotCueReveal.frame = layout.hotCues
            hotCueReveal.row.labelWidth = layout.videoWidth
            hotCueReveal.needsLayout = true
        }
    }

    private var isSceneAnimating: Bool { !sceneView.departing.isEmpty }

    // MARK: Dropping files

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedFileURL(sender) == nil ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedFileURL(sender) == nil ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = droppedFileURL(sender) else { return false }
        // A locked deck shows why it kept its media.
        guard let requestID = player.beginPendingLoad() else { return true }
        player.loadVideo(url: url, resolving: requestID)
        return true
    }

    private func droppedFileURL(_ sender: NSDraggingInfo) -> URL? {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.first
    }
}

/// Holds the scene views, clipped to the scene, and the ones sliding out.
private final class DeckSceneView: NSView {
    /// Views sliding out, by how far they move.
    var departing: [ObjectIdentifier: CGFloat] = [:]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
}

// MARK: - Web importer

/// The web importer's text and whether it shows; the text stays between showings.
@MainActor
final class DeckWebVideoImportModel: ObservableObject {
    @Published var urlText = ""
    @Published var isPresented = false
}

private struct DeckWebVideoImportHost: View {
    @ObservedObject var model: DeckWebVideoImportModel
    let player: PlayerViewModel

    var body: some View {
        WebVideoImportView(playerViewModel: player, urlText: $model.urlText, isPresented: $model.isPresented)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .ignoresSafeArea()
    }
}

// MARK: - Lock notice

/// "DECK LOCKED" over the scene while a media change is refused: the scene dimmed, and a card
/// with a lock in the middle. It fades and grows in, and shrinks and fades out.
final class DeckMediaLockedNoticeView: NSView {
    private static let duration: TimeInterval = 0.16
    private static let hiddenScale: CGFloat = 0.96
    private static let cardInset = NSSize(width: 14, height: 10)
    private static let iconSpacing: CGFloat = 9
    private static let lineSpacing: CGFloat = 2

    private let icon: NSImage?
    private let title = DeckPassiveLabel("DECK LOCKED", font: DeckMediaLockedNoticeView.roundedBold(11), color: .white)
    private let subtitle = DeckPassiveLabel("Pause playback or unlock to change media",
                                            font: .systemFont(ofSize: 10, weight: .medium),
                                            color: NSColor.white.withAlphaComponent(0.7))
    private var cardRect: NSRect = .zero
    private var isShown = false

    override init(frame frameRect: NSRect) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.systemOrange]))
        icon = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        addSubview(title)
        addSubview(subtitle)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static func roundedBold(_ size: CGFloat) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: .bold)
        guard let rounded = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: rounded, size: size) ?? base
    }

    func setShown(_ shown: Bool, animated: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        guard animated, let layer else {
            isHidden = !shown
            alphaValue = 1
            return
        }
        isHidden = false
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        var shrunk = CATransform3DMakeTranslation(center.x, center.y, 0)
        shrunk = CATransform3DScale(shrunk, Self.hiddenScale, Self.hiddenScale, 1)
        shrunk = CATransform3DTranslate(shrunk, -center.x, -center.y, 0)
        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = shown ? shrunk : CATransform3DIdentity
        scale.toValue = shown ? CATransform3DIdentity : shrunk
        scale.duration = Self.duration
        scale.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        scale.fillMode = .forwards
        scale.isRemovedOnCompletion = false
        layer.add(scale, forKey: "scale")
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().alphaValue = shown ? 1 : 0
        } completionHandler: { [weak self] in
            guard let self, self.isShown == shown else { return }
            self.layer?.removeAnimation(forKey: "scale")
            if !shown { self.isHidden = true }
        }
    }

    override func layout() {
        super.layout()
        let iconSize = icon?.size ?? .zero
        let titleSize = title.textSize
        let subtitleSize = subtitle.textSize
        let textSize = NSSize(width: max(titleSize.width, subtitleSize.width),
                              height: titleSize.height + Self.lineSpacing + subtitleSize.height)
        let contentHeight = max(iconSize.height, textSize.height)
        let cardSize = NSSize(width: Self.cardInset.width * 2 + iconSize.width + Self.iconSpacing + textSize.width,
                              height: Self.cardInset.height * 2 + contentHeight)
        cardRect = DeckLayout.pixelRounded(NSRect(x: (bounds.width - cardSize.width) / 2,
                                                  y: (bounds.height - cardSize.height) / 2,
                                                  width: cardSize.width, height: cardSize.height),
                                           scale: window?.backingScaleFactor ?? 2)
        let textX = cardRect.minX + Self.cardInset.width + iconSize.width + Self.iconSpacing
        let textY = cardRect.minY + Self.cardInset.height + (contentHeight - textSize.height) / 2
        placeLabel(title, textRect: NSRect(x: textX, y: textY, width: titleSize.width, height: titleSize.height))
        placeLabel(subtitle, textRect: NSRect(x: textX, y: textY + titleSize.height + Self.lineSpacing,
                                              width: subtitleSize.width, height: subtitleSize.height))
        needsDisplay = true
    }

    private var iconRect: NSRect {
        let size = icon?.size ?? .zero
        let contentHeight = cardRect.height - Self.cardInset.height * 2
        return DeckLayout.pixelRounded(NSRect(x: cardRect.minX + Self.cardInset.width,
                                              y: cardRect.minY + Self.cardInset.height + (contentHeight - size.height) / 2,
                                              width: size.width, height: size.height),
                                       scale: window?.backingScaleFactor ?? 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.58).setFill()
        bounds.fill()
        let card = NSBezierPath(roundedRect: cardRect, xRadius: 7, yRadius: 7)
        // A SwiftUI shadow radius blurs like an NSShadow of twice that radius.
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.5)
        shadow.shadowBlurRadius = 16
        shadow.shadowOffset = NSSize(width: 0, height: isFlipped ? 3 : -3)
        shadow.set()
        NSColor.black.withAlphaComponent(0.9).setFill()
        card.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.systemOrange.withAlphaComponent(0.7).setStroke()
        card.lineWidth = 1
        card.stroke()
        icon?.draw(in: iconRect)
    }
}
