import AppKit
import Combine

/// Beside a Matrix: the deck of each row, and a button for one more. They move up and down with the
/// clips and stay when those go sideways.
@MainActor
final class ClipsDeckHeads: NSView {
    static let width: CGFloat = 122
    static let addRowHeight: CGFloat = 32
    private static let left: CGFloat = 8

    let model: ClipsModel
    private weak var grid: ClipsGridView?
    /// The mini deck of that number, whose layer its head shows; nil while it is closed.
    private let miniDeck: (Int) -> MiniDeckController?
    private(set) var heads: [Int: ClipsDeckHead] = [:]
    let addRowButton = CueTextButton("+ Deck Row", fill: .white.withAlphaComponent(0.05), hoverFill: .white.withAlphaComponent(0.13))
    /// Before a press does anything.
    var willPress: () -> Void = {}
    var makeMenu: (Int) -> NSMenu? = { _ in nil }

    init(model: ClipsModel, grid: ClipsGridView, miniDeck: @escaping (Int) -> MiniDeckController?) {
        self.model = model
        self.grid = grid
        self.miniDeck = miniDeck
        super.init(frame: .zero)
        clipsToBounds = true
        addRowButton.toolTip = "Add a row for another deck"
        addSubview(addRowButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// The handlers of the mini decks' own inputs, which are mapped here too.
    var miniMIDIs: [MIDIViewModel] {
        heads.sorted { $0.key < $1.key }.compactMap { $0.value.mini?.midi }
    }

    /// Drops the heads of rows that are gone, and of mini decks that closed or opened: a head holds its mini
    /// deck, whose inputs would go on working.
    func letGo() {
        let rows = model.library.selected.rows
        for (number, head) in heads where !rows.contains(where: { $0.deck == number }) || head.mini !== miniDeck(number) {
            head.removeFromSuperview()
            heads[number] = nil
        }
    }

    func update() {
        letGo()
        let rows = model.library.selected.rows
        for row in rows {
            let head = heads[row.deck] ?? makeHead(row.deck)
            head.update()
        }
        addRowButton.isHidden = rows.count >= BeatClockModel.deckNumbers.count + MiniDeckNumbers.count
        placeHeads()
    }

    private func makeHead(_ number: Int) -> ClipsDeckHead {
        let head = ClipsDeckHead(number: number, model: model, mini: miniDeck(number))
        head.willPress = { [weak self] in self?.willPress() }
        head.makeMenu = { [weak self] in self?.makeMenu(number) }
        heads[number] = head
        addSubview(head)
        return head
    }

    /// After the clips were scrolled too.
    func placeHeads() {
        guard let grid else { return }
        let rows = model.library.selected.rows
        let offset = grid.scrollView.contentView.bounds.minY
        for (index, row) in rows.enumerated() {
            heads[row.deck]?.frame = NSRect(x: Self.left, y: CGFloat(index) * grid.rowHeight - offset, width: Self.width - Self.left - 7,
                                            height: grid.tileSize.height)
        }
        let size = NSSize(width: Self.width - Self.left - 7, height: 24)
        // In the middle while there is nothing else.
        let origin = rows.isEmpty ? NSPoint(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded())
            : NSPoint(x: Self.left, y: CGFloat(rows.count) * grid.rowHeight - offset + 2)
        addRowButton.setFrame(shape: NSRect(origin: origin, size: size))
    }

    override func layout() {
        super.layout()
        placeHeads()
    }

    override func scrollWheel(with event: NSEvent) { grid?.scrollView.scrollWheel(with: event) }
}

/// The deck of a Matrix's row: its number and side of Master Output, what is on it, and for a mini
/// deck its layer's opacity and whether that shows, as in the mini deck's own window.
@MainActor
final class ClipsDeckHead: NSView {
    private static let buttonSize = NSSize(width: 22, height: 20)

    let number: Int
    let model: ClipsModel
    let mini: MiniDeckController?
    var willPress: () -> Void = {}
    var makeMenu: () -> NSMenu? = { nil }

    private let numberLabel = DeckPassiveLabel(font: .systemFont(ofSize: 12, weight: .heavy), color: .white.withAlphaComponent(0.9))
    private let sideLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 9, weight: .heavy), color: .white)
    let titleLabel = DeckPassiveLabel(font: ClipsLook.nameFont, color: .white)
    let ejectButton = ToolbarControlButton(symbol: "eject.fill", pointSize: 9, size: buttonSize)
    let layerButton: MappableControlButton?
    let opacityBar: ClipsOpacityBar?

    init(number: Int, model: ClipsModel, mini: MiniDeckController?) {
        self.number = number
        self.model = model
        self.mini = mini
        layerButton = mini.map { mini in
            MappableControlButton(action: .layerVisible, midi: mini.midi) { [weak mini] in mini?.toggleLayerVisible() }
        }
        opacityBar = mini.map(ClipsOpacityBar.init)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor
        numberLabel.stringValue = MiniDeckNumbers.isMini(number) ? MiniDeckNumbers.badge(for: number) : "\(number)"
        titleLabel.lineBreakMode = .byTruncatingTail
        layerButton?.bordersInside = true
        ejectButton.toolTip = "Eject \(MiniDeckNumbers.title(for: number))"
        ejectButton.onPress = { [weak model] in model?.eject(number) }
        for view in [numberLabel, sideLabel, titleLabel, ejectButton, layerButton, opacityBar] as [NSView?] { view.map(addSubview) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func update() {
        let master = model.master
        let player = model.decks[number]
        let clip = model.open[number].flatMap { model.library.clip($0.clip)?.title }
        let title = clip ?? master.deckSubtitles[number].flatMap { $0.isEmpty ? nil : $0 }
        titleLabel.stringValue = player == nil ? "Closed" : title ?? "Empty"
        titleLabel.textColor = .white.withAlphaComponent(player == nil || title == nil ? 0.32 : 0.72)
        numberLabel.alphaValue = player == nil ? 0.4 : 1
        toolTip = "\(MiniDeckNumbers.title(for: number)): \(titleLabel.stringValue)"
        let side: (name: String, color: NSColor)? = number == master.deckA ? ("A", .systemOrange) : number == master.deckB ? ("B", .systemCyan) : nil
        sideLabel.stringValue = side?.name ?? ""
        sideLabel.textColor = side?.color
        ejectButton.isHidden = player == nil
        ejectButton.isEnabled = player.map { $0.isVideoLoaded || $0.isLiveExternalInputActive } ?? false
        if let mini, let layerButton, let opacityBar {
            let layer = mini.layer
            let isOn = master.layerStack.isEnabled && layer != nil
            let isShown = layer.flatMap { master.waitingLayerLook(id: $0.id) } ?? layer?.enabled ?? true
            layerButton.setSymbol(isShown ? "eye" : "eye.slash", pointSize: 10)
            layerButton.isActive = isShown && isOn
            layerButton.help = !isOn ? "Layers is off, so this mini deck is not in Master Output"
                : isShown ? "Hide Layer in Master Output" : "Show Layer in Master Output"
            opacityBar.show(layer?.opacity ?? 1, isOn: isOn)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let button = Self.buttonSize
        var x = bounds.width - 3
        for view in [layerButton, ejectButton] as [NSView?] {
            guard let view, !view.isHidden else { continue }
            x -= button.width
            view.setFrame(shape: NSRect(x: x, y: 3, width: button.width, height: button.height))
            x -= 1
        }
        let size = numberLabel.intrinsicContentSize
        numberLabel.frame = NSRect(x: 5, y: (13 - size.height / 2).rounded(), width: ceil(size.width) + 4, height: ceil(size.height))
        let side = sideLabel.intrinsicContentSize
        sideLabel.frame = NSRect(x: numberLabel.frame.maxX, y: (13 - side.height / 2).rounded(), width: ceil(side.width) + 4, height: ceil(side.height))
        titleLabel.frame = NSRect(x: 5, y: 25, width: bounds.width - 9, height: 14)
        opacityBar?.frame = NSRect(x: 6, y: 43, width: bounds.width - 12, height: 14)
    }

    override func mouseDown(with event: NSEvent) {
        willPress()
        if event.opensContextMenu { rightMouseDown(with: event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !model.midi.isMappingMode, let menu = makeMenu() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}

/// A mini deck's layer opacity, lying down. As in the mini deck's window, a right-click sets it back
/// to 100, and in input mapping mode a click picks it for the next input.
@MainActor
final class ClipsOpacityBar: NSView {
    private let mini: MiniDeckController
    private let mappingOutline = DeckPanelBackgroundView(cornerRadius: 3, fill: .clear, border: .clear)
    private var subscription: AnyCancellable?
    private var value: CGFloat = 1
    private var isEditing = false

    init(mini: MiniDeckController) {
        self.mini = mini
        super.init(frame: .zero)
        mappingOutline.autoresizingMask = [.width, .height]
        addSubview(mappingOutline)
        // It sends before the value is stored.
        subscription = mini.midi.mappingChanges.receive(on: DispatchQueue.main).sink { [weak self] in self?.showMapping() }
        showMapping()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func show(_ opacity: Float, isOn: Bool) {
        alphaValue = isOn ? 1 : 0.45
        guard value != CGFloat(opacity) else { return }
        value = CGFloat(opacity)
        needsDisplay = true
    }

    private func showMapping() {
        let store = mini.midi.store
        mappingOutline.showMappingOutline(for: .layerOpacity, store: store)
        let help = store.faderHelp(for: .layerOpacity)
        toolTip = store.isMappingMode ? help : "\(help) · Right-click to reset to 100"
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 0, y: (bounds.midY - 3).rounded(), width: bounds.width, height: 6)
        NSColor.black.withAlphaComponent(0.5).setFill()
        NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
        let x = track.width * min(max(value, 0), 1)
        NSColor.white.withAlphaComponent(0.36).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: track.minY, width: x, height: track.height), xRadius: 3, yRadius: 3).fill()
        NSColor.white.withAlphaComponent(0.85).setFill()
        NSBezierPath(roundedRect: NSRect(x: min(max(x - 2, 0), track.width - 4), y: track.minY - 2, width: 4, height: 10), xRadius: 2, yRadius: 2).fill()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        if event.opensContextMenu { return rightMouseDown(with: event) }
        if mini.midi.isMappingMode { return mini.midi.selectActionForMapping(.layerOpacity) }
        guard mini.layer != nil else { return }
        isEditing = true
        mini.midi.setLocalEditing(.layerOpacity, isEditing: true)
        drag(to: event)
    }

    override func mouseDragged(with event: NSEvent) { if isEditing { drag(to: event) } }
    override func mouseUp(with event: NSEvent) { endEditing() }
    override func rightMouseDown(with event: NSEvent) { if !mini.midi.isMappingMode { mini.setLayerOpacity(1) } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endEditing() }
    }

    private func endEditing() {
        guard isEditing else { return }
        isEditing = false
        mini.midi.setLocalEditing(.layerOpacity, isEditing: false)
    }

    private func drag(to event: NSEvent) {
        mini.setLayerOpacity(Float(convert(event.locationInWindow, from: nil).x / max(bounds.width, 1)))
    }
}
