import AppKit
import Combine

/// The Master Output window's content: the header, the picture with the opacity fader beside it,
/// and the bar with decks A and B around the crossfader.
final class MasterOutputWindowView: HeaderMovedWindowView {
    /// What it asks of other windows and of the fullscreen output.
    struct Actions {
        var openLayers: () -> Void = {}
        var openEffects: () -> Void = {}
        var goFullscreen: (NSScreen) -> Void = { _ in }
        var exitFullscreen: () -> Void = {}
    }

    /// As narrow as the header's buttons allow, and as low as leaves the opacity fader a track to move along.
    static let minSize = NSSize(width: 420, height: 150)
    /// Narrower, the fade length shows only its beats, which leaves the crossfader its track.
    static let fullFadeLengthWidth: CGFloat = 500
    /// Narrower still, the blend mode's name is short too and the bar's gaps are tight.
    static let fullHeaderWidth: CGFloat = 460

    private static let controlHeight = WindowChrome.headerControlHeight
    private static let toolSize = NSSize(width: ToolbarButtonLook.width, height: controlHeight)
    private static let barHeight: CGFloat = 44
    /// The bar's padding, and the gap between its controls.
    private static let barSpacing: (padding: CGFloat, gap: CGFloat) = (16, 12)
    private static let tightBarSpacing: (padding: CGFloat, gap: CGFloat) = (10, 6)
    private static let deckPopUpWidth: CGFloat = 80
    /// The opacity column's padding, and the gap between its fader and button.
    private static let columnPadding = NSSize(width: 6, height: 8)
    private static let columnGap: CGFloat = 6

    private let viewModel: MasterOutputViewModel
    private let actions: Actions

    private let titleLabel = NSTextField(labelWithString: "Master Output")
    private let headerBackground = NSView()
    private let headerHairline = NSView()
    let blendModePill: ChoicePillControlButton<MasterBlendMode>
    let layersButton = MasterLayersButton()
    let effectsButton = ToolbarControlButton(symbol: nil, size: toolSize)
    let fullscreenButton = ToolbarControlButton(symbol: "rectangle.on.rectangle", size: toolSize)
    let mappingButton: InputMappingButton

    private let preview: NSView
    let opacityFader: MasterFaderView
    let toggleButton: MappableControlButton

    private let deckALabel = barLabel("A", color: .systemOrange)
    private let deckBLabel = barLabel("B", color: .systemCyan)
    let deckAPopUp = NSPopUpButton()
    let deckBPopUp = NSPopUpButton()
    let toAButton: MappableControlButton
    let toBButton: MappableControlButton
    let crossfader: MasterFaderView
    private let fadeSeparator = NSView()
    let fadeLengthPill: ChoicePillControlButton<Int>

    /// `preview` shows Master's picture; its owner stops it.
    init(viewModel: MasterOutputViewModel, midi: MIDIViewModel, preview: NSView, actions: Actions) {
        self.viewModel = viewModel
        self.preview = preview
        self.actions = actions
        blendModePill = ChoicePillControlButton(
            choices: MasterBlendMode.allCases, title: \.label, shortTitle: \.shortLabel, selection: viewModel.blendMode,
            help: "Blend Mode", height: Self.controlHeight
        ) { [weak viewModel] in viewModel?.blendMode = $0 }
        mappingButton = InputMappingButton(midi: midi, size: Self.toolSize)
        opacityFader = MasterFaderView(kind: .opacity, viewModel: viewModel, midi: midi)
        toggleButton = MappableControlButton(action: .masterToggle, midi: midi) { [weak viewModel] in
            viewModel?.pressMasterToggle()
        }
        toAButton = MappableControlButton(action: .masterCrossfadeA, midi: midi) { [weak viewModel] in
            viewModel?.pressCrossfade(to: 0)
        }
        toBButton = MappableControlButton(action: .masterCrossfadeB, midi: midi) { [weak viewModel] in
            viewModel?.pressCrossfade(to: 1)
        }
        crossfader = MasterFaderView(kind: .crossfade, viewModel: viewModel, midi: midi)
        // Named and set apart, or it would read as deck B's.
        fadeLengthPill = ChoicePillControlButton(
            name: "Fade", choices: MasterOutputViewModel.fadeLengths, title: MasterOutputViewModel.fadeLengthTitle,
            shortTitle: MasterOutputViewModel.fadeLengthShortTitle,
            menuTitle: MasterOutputViewModel.fadeLengthMenuTitle, selection: viewModel.fadeBeats,
            help: "How long the crossfader takes to A or B when you press them, in the BPM Clock's beats", height: 24
        ) { [weak viewModel] in viewModel?.fadeBeats = $0 }
        super.init(frame: NSRect(x: 0, y: 0, width: 960, height: 580))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        buildHeader()
        buildBar()
        for view in [preview, opacityFader, toggleButton] { addSubview(view) }
        subscribe()
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func barLabel(_ text: String, color: NSColor) -> DeckPassiveLabel {
        DeckPassiveLabel(text, font: .monospacedSystemFont(ofSize: 11, weight: .bold), color: color)
    }

    /// Title, blend mode and Layers, then Effects, fullscreen output and input mapping at the
    /// trailing edge. None of them can be mapped, so they are borderless.
    private func buildHeader() {
        headerBackground.wantsLayer = true
        headerBackground.layer?.backgroundColor = FXLook.background.cgColor
        headerHairline.wantsLayer = true
        headerHairline.layer?.backgroundColor = FXLook.hairline.cgColor
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.88)

        layersButton.openLayers = actions.openLayers
        layersButton.toggleMode = { [weak viewModel] in viewModel?.toggleLayersMode() }
        effectsButton.toolTip = "Effects (⌘E)"
        effectsButton.onPress = actions.openEffects
        fullscreenButton.toolTip = "Fullscreen Output"
        fullscreenButton.onPress = { [weak self] in
            guard let self else { return }
            let menu = self.makeFullscreenMenu()
            let shape = self.fullscreenButton.shapeRect
            self.fullscreenButton.popUp(menu, at: NSPoint(x: shape.maxX - menu.size.width, y: shape.maxY + 4))
        }

        for view in [headerBackground, headerHairline, titleLabel, blendModePill, layersButton, effectsButton,
                     fullscreenButton, mappingButton] {
            addSubview(view)
        }
    }

    private func buildBar() {
        for popUp in [deckAPopUp, deckBPopUp] {
            popUp.refusesFirstResponder = true
            popUp.target = self
            popUp.action = #selector(chooseDeck(_:))
        }
        toAButton.activeBorderColor = .systemOrange
        toBButton.activeBorderColor = .systemCyan
        fadeSeparator.wantsLayer = true
        fadeSeparator.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor

        for view in [deckALabel, deckAPopUp, toAButton, crossfader, toBButton, deckBPopUp, deckBLabel,
                     fadeSeparator, fadeLengthPill] {
            addSubview(view)
        }
    }

    private func subscribe() {
        observe(viewModel.$blendMode)
        observe(viewModel.$layerStack.map(\.isEnabled).removeDuplicates())
        observe(viewModel.$hasActiveFX)
        observe(viewModel.$isFXDisabled)
        observe(viewModel.$fullscreenDisplayID)
        // The fader follows the value itself.
        observe(viewModel.$masterOpacity.map { $0 > 0 }.removeDuplicates())
        observe(viewModel.$pressLook)
        observe(viewModel.$availableDeckNumbers)
        observe(viewModel.$deckA)
        observe(viewModel.$deckB)
        observe(viewModel.$fadeBeats)
    }

    // MARK: Updating

    override func reconcile() {
        super.reconcile()
        blendModePill.selection = viewModel.blendMode
        layersButton.isActive = viewModel.isLayersModeEnabled
        effectsButton.isHidden = viewModel.isFXDisabled
        effectsButton.isActive = viewModel.hasActiveFX
        effectsButton.setText("FX", font: .systemFont(ofSize: 11, weight: .bold),
                              color: viewModel.hasActiveFX ? .systemCyan : .white.withAlphaComponent(ToolbarButtonLook.iconAlpha))
        fullscreenButton.isActive = viewModel.isFullscreen
        fullscreenButton.setSymbol(viewModel.isFullscreen ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle", pointSize: 13)

        // While it waits for Quantize it turns between what it is and what it will be.
        let isOn = viewModel.pressLook.masterIsOn ?? (viewModel.masterOpacity > 0)
        toggleButton.setSymbol(isOn ? "eye" : "eye.slash", pointSize: 13, weight: .medium)
        toggleButton.contentTintColor = isOn ? .white : .white.withAlphaComponent(0.35)

        deckAPopUp.showMasterDeck(viewModel.deckA, available: viewModel.availableDeckNumbers)
        deckBPopUp.showMasterDeck(viewModel.deckB, available: viewModel.availableDeckNumbers)
        // → A or → B stays lit while the fader goes there, and blinks while that waits for Quantize.
        for (button, title, target, color) in [(toAButton, "A", Float(0), NSColor.systemOrange), (toBButton, "B", 1, .systemCyan)] {
            let isLit = viewModel.pressLook.crossfadeTarget == target
            button.isActive = isLit
            button.setText(title, font: .monospacedSystemFont(ofSize: 9, weight: .bold), color: color.withAlphaComponent(isLit ? 1 : 0.7))
        }
        fadeLengthPill.selection = viewModel.fadeBeats
    }

    @objc private func chooseDeck(_ popUp: NSPopUpButton) {
        let deck = popUp.selectedTag()
        if popUp === deckAPopUp {
            viewModel.setDeckA(deck == 0 ? nil : deck)
        } else {
            viewModel.setDeckB(deck == 0 ? nil : deck)
        }
    }

    /// The screens, with the one in use checked; choosing that one ends the output too.
    func makeFullscreenMenu() -> NSMenu {
        let menu = NSMenu()
        let actions = actions
        if viewModel.isFullscreen {
            menu.addItem(.webBrowserAction("Exit Fullscreen", action: actions.exitFullscreen))
            menu.addItem(.separator())
        }
        for screen in viewModel.availableScreens {
            let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            let isCurrent = displayID != nil && viewModel.fullscreenDisplayID == displayID
            let item = NSMenuItem.webBrowserAction(screen.localizedName) {
                if isCurrent { actions.exitFullscreen() } else { actions.goFullscreen(screen) }
            }
            item.state = isCurrent ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    // MARK: Layout

    override var headerDecorations: [NSView] { [titleLabel, headerBackground, headerHairline] }

    override func layout() {
        super.layout()
        let headerBottom = WindowChrome.headerHeight + 1
        let barTop = bounds.height - Self.barHeight
        layoutHeader()
        let middle = NSRect(x: 0, y: headerBottom, width: bounds.width, height: max(0, barTop - headerBottom))
        let column = MappableControlButton.defaultSize.width + Self.columnPadding.width * 2
        let (columnRect, pictureRect) = middle.divided(atDistance: column, from: .maxXEdge)
        layoutPicture(in: pictureRect)
        layoutOpacity(in: columnRect.insetBy(dx: Self.columnPadding.width, dy: Self.columnPadding.height))
        layoutBar(midY: barTop + Self.barHeight / 2)
    }

    private func round(_ rect: NSRect) -> NSRect {
        DeckLayout.pixelRounded(rect, scale: window?.backingScaleFactor ?? 2)
    }

    private func layoutHeader() {
        let width = bounds.width
        headerBackground.frame = NSRect(x: 0, y: 0, width: width, height: WindowChrome.headerHeight + 1)
        headerHairline.frame = NSRect(x: 0, y: WindowChrome.headerHeight, width: width, height: 1)
        let midY = WindowChrome.headerHeight / 2
        let titleSize = titleLabel.textSize
        let titleRect = NSRect(x: WindowChrome.trafficLightInset,
                               y: midY - titleSize.height / 2 - PlaylistWindowLayout.toolbarTitleRaise,
                               width: titleSize.width, height: titleSize.height)
        placeLabel(titleLabel, textRect: titleRect)
        let y = midY - Self.controlHeight / 2
        blendModePill.isShort = width < Self.fullHeaderWidth
        var x = titleRect.maxX + 6
        for button in [blendModePill, layersButton] as [ToolbarControlButton] {
            button.setFrame(shape: NSRect(origin: NSPoint(x: x, y: y), size: button.size))
            x += button.size.width + ToolbarButtonLook.spacing
        }
        x = width - 6
        for button in [mappingButton, fullscreenButton, effectsButton] {
            x -= button.size.width
            button.setFrame(shape: NSRect(origin: NSPoint(x: x, y: y), size: button.size))
            x -= ToolbarButtonLook.spacing
        }
    }

    /// The picture, 16:9, as large as fits.
    private func layoutPicture(in rect: NSRect) {
        let width = min(rect.width, rect.height * 16 / 9)
        let size = NSSize(width: width, height: width * 9 / 16)
        preview.frame = round(NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                     width: size.width, height: size.height))
    }

    private func layoutOpacity(in rect: NSRect) {
        let button = MappableControlButton.defaultSize
        let (buttonRect, rest) = rect.divided(atDistance: button.height, from: .maxYEdge)
        toggleButton.setFrame(shape: buttonRect)
        opacityFader.frame = NSRect(x: rect.midX - MasterFaderView.thickness / 2, y: rest.minY,
                                    width: MasterFaderView.thickness, height: max(0, rest.height - Self.columnGap))
    }

    private func layoutBar(midY: CGFloat) {
        func place(_ view: NSView, x: CGFloat, size: NSSize) {
            view.setFrame(shape: NSRect(x: x, y: midY - size.height / 2, width: size.width, height: size.height))
        }
        func placePopUp(_ popUp: NSPopUpButton, x: CGFloat) {
            let height = popUp.alignmentRect(forFrame: NSRect(origin: .zero, size: popUp.intrinsicContentSize)).height
            popUp.frame = popUp.frame(forAlignmentRect: NSRect(x: x, y: midY - height / 2, width: Self.deckPopUpWidth, height: height))
        }
        let (padding, gap) = bounds.width < Self.fullHeaderWidth ? Self.tightBarSpacing : Self.barSpacing
        let labelWidth = deckALabel.textSize.width
        let button = MappableControlButton.defaultSize

        var x = padding
        placeLabel(deckALabel, centeredIn: NSRect(x: x, y: midY, width: labelWidth, height: 0))
        x += labelWidth + 4
        placePopUp(deckAPopUp, x: x)
        x += Self.deckPopUpWidth + gap
        place(toAButton, x: x, size: button)
        let faderLeft = x + button.width + gap

        fadeLengthPill.isShort = bounds.width < Self.fullFadeLengthWidth
        x = bounds.width - padding
        x -= fadeLengthPill.size.width
        place(fadeLengthPill, x: x, size: fadeLengthPill.size)
        x -= gap + 1
        place(fadeSeparator, x: x, size: NSSize(width: 1, height: 20))
        x -= gap + labelWidth
        placeLabel(deckBLabel, centeredIn: NSRect(x: x, y: midY, width: labelWidth, height: 0))
        x -= 4 + Self.deckPopUpWidth
        placePopUp(deckBPopUp, x: x)
        x -= gap + button.width
        place(toBButton, x: x, size: button)
        x -= gap
        place(crossfader, x: faderLeft, size: NSSize(width: max(0, x - faderLeft), height: MasterFaderView.thickness))
    }
}

extension NSPopUpButton {
    /// Lists None and the open decks, with A's or B's deck chosen: here and in the Dual Deck window.
    /// None is tag 0; a deck's tag is its number.
    func showMasterDeck(_ deck: Int?, available numbers: [Int]) {
        let tags = [0] + numbers
        if itemArray.map(\.tag) != tags {
            removeAllItems()
            for tag in tags {
                let item = NSMenuItem(title: tag == 0 ? "None" : "Deck \(tag)", action: nil, keyEquivalent: "")
                item.tag = tag
                menu?.addItem(item)
            }
        }
        // A deck that is not open shows as nothing.
        if !selectItem(withTag: deck ?? 0) { select(nil) }
    }
}

/// Opens the Layers window and shows whether Layers Mode is on. An Option-click or the
/// right-click menu turns the mode on or off directly.
final class MasterLayersButton: ToolbarControlButton {
    private static let title = "Layers"
    private static let symbol = "square.3.layers.3d"
    private static let font = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static let padding: CGFloat = 9
    private static let gap: CGFloat = 5

    var openLayers: () -> Void = {}
    var toggleMode: () -> Void = {}
    private let symbolWidth: CGFloat
    private let titleSize: NSSize

    init() {
        symbolWidth = SymbolImageCache.image(Self.symbol, pointSize: 11, weight: .medium)?.alignmentRect.width ?? 0
        titleSize = (Self.title as NSString).size(withAttributes: [.font: Self.font])
        let width = Self.padding * 2 + symbolWidth + Self.gap + titleSize.width
        super.init(symbol: nil, size: NSSize(width: (width * 2).rounded(.up) / 2, height: WindowChrome.headerControlHeight))
        bordersInside = false
        borderWidth = 1
        onPress = { [weak self] in self?.press(option: NSEvent.modifierFlags.contains(.option)) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func press(option: Bool) {
        if option { toggleMode() } else { openLayers() }
    }

    override func menu(for event: NSEvent) -> NSMenu? { makeMenu() }

    /// The button never hears the pointer leave while the menu tracks it, and would stay bright.
    /// Not lit, it stays so: in an inactive app it would not hear the pointer leave later either.
    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        if isHovering { updateHoverFromPointer() }
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(.webBrowserAction("Open Layers Window", action: openLayers))
        menu.addItem(.webBrowserAction(isActive ? "Turn Off Layers Mode" : "Turn On Layers Mode", action: toggleMode))
        return menu
    }

    override func refresh() {
        super.refresh()
        if !isActive {
            let look = ToolbarButtonLook.self
            contentTintColor = .white.withAlphaComponent(0.82)
            fillColor = .white.withAlphaComponent(isHovering ? look.pillHoverFillAlpha : look.pillFillAlpha)
        }
        borderColor = isActive ? activeColor.withAlphaComponent(0.38) : .clear
        toolTip = isActive
            ? "Layers (ON) — Click to open, Option-click to turn off"
            : "Layers (OFF) — Click to open, Option-click to turn on"
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let shape = shapeRect
        let color = contentTintColor ?? .labelColor
        SymbolImageCache.draw(Self.symbol, pointSize: 11, weight: .medium, color: color,
                              centeredIn: NSRect(x: shape.minX + Self.padding, y: shape.minY, width: symbolWidth, height: shape.height),
                              scale: window?.backingScaleFactor ?? 2)
        (Self.title as NSString).draw(
            at: NSPoint(x: shape.minX + Self.padding + symbolWidth + Self.gap, y: shape.midY - titleSize.height / 2),
            withAttributes: [.font: Self.font, .foregroundColor: color])
    }
}
