import AppKit

/// Whose sound the tab's controls react to (#131): the choice with the levels of Low, Mid and High
/// beside it. A click opens the choices. It shows in automation mode, and can't be mapped, so it
/// has no border.
final class FXAudioSourceButton: ToolbarControlButton {
    static let height: CGFloat = 24
    private static let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private static let inset: CGFloat = 7
    private static let gap: CGFloat = 6
    private static let chevronWidth: CGFloat = 8

    private let model: EffectsViewModel
    private let meter = FXLevelMeter(bars: 3, isVertical: true)
    private var name = ""
    private var warns = false

    init(model: EffectsViewModel) {
        self.model = model
        super.init(symbol: nil)
        restingTint = .white.withAlphaComponent(0.9)
        addSubview(meter)
        onPress = { [weak self] in
            guard let self else { return }
            popUp(makeMenu(), at: NSPoint(x: 0, y: bounds.maxY + 3))
        }
        refreshSource()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// On a ground of its own, as it is wider than the icons beside it.
    override func refresh() {
        super.refresh()
        fillColor = .white.withAlphaComponent(isHovering ? 0.12 : 0.07)
    }

    /// "♪ Auto", or "♪ Deck 2" or "♪ Mic" when chosen by hand.
    private var label: NSAttributedString {
        NSAttributedString(string: "♪ \(name)", attributes: [
            .font: Self.font, .foregroundColor: warns ? .systemOrange : contentTintColor ?? .white,
        ])
    }

    /// Its width for the name it shows.
    var fittingWidth: CGFloat {
        Self.inset * 2 + ceil(label.size().width) + Self.gap + FXLevelMeter.verticalSize.width + Self.gap + Self.chevronWidth
    }

    /// Shows the selected tab's source, in orange while the microphone cannot be heard or costs a
    /// deck's sound.
    func refreshSource() {
        let source = model.audioSource
        name = source.title
        let microphone = source == .microphone ? model.engine.audio.microphone : nil
        warns = source == .microphone && (microphone.map { $0.problem != nil || $0.notice?.isWarning == true } ?? true)
        let help: String
        switch (source, model.heardDeck) {
        case (.microphone, _): help = microphone?.help ?? "The microphone is off"
        case (.auto, let deck?): help = "Hears \(FXScope.deck(deck).title)"
        case (.auto, nil): help = "Hears nothing now"
        case (.deck, _?): help = "Hears \(source.title)"
        case (.deck, nil): help = "\(source.title) is closed"
        }
        toolTip = "The sound controls set to Low, Mid, High or All react to\n\(help)"
        needsDisplay = true
    }

    func show(levels: [Float]) { meter.show(levels) }

    override func layout() {
        super.layout()
        let size = FXLevelMeter.verticalSize
        meter.frame = NSRect(x: bounds.maxX - Self.inset - Self.chevronWidth - Self.gap - size.width,
                             y: round((bounds.height - size.height) / 2), width: size.width, height: size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        let label = label
        let size = label.size()
        label.draw(at: NSPoint(x: Self.inset, y: round(bounds.midY - size.height / 2)))
        SymbolImageCache.draw("chevron.down", pointSize: 7, weight: .bold,
                              color: (contentTintColor ?? .white).withAlphaComponent(0.6),
                              centeredIn: NSRect(x: bounds.maxX - Self.inset - Self.chevronWidth, y: 0,
                                                 width: Self.chevronWidth, height: bounds.height),
                              scale: window?.backingScaleFactor ?? 2)
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let selected = model.audioSource
        func add(_ source: FXAudioSource, _ title: String) {
            let item = DeckClosureMenuItem(title: title) { [weak self] in self?.model.audioSource = source }
            item.state = source == selected ? .on : .off
            menu.addItem(item)
        }
        add(.auto, model.selection == .master ? "Auto (deck on screen)" : "Auto (this deck)")
        var decks = model.engine.audio.openDecks
        // One chosen earlier stays in the list while its deck is closed.
        if case .deck(let number) = selected, !decks.contains(number) { decks = (decks + [number]).sorted() }
        for number in decks { add(.deck(number), FXAudioSource.deck(number).title) }
        if let microphone = model.engine.audio.microphone {
            menu.addItem(.separator())
            add(.microphone, FXAudioSource.microphone.title)
            if let problem = microphone.problem {
                let item = NSMenuItem(title: problem, action: nil, keyEquivalent: "")
                item.isEnabled = false
                item.indentationLevel = 1
                menu.addItem(item)
            }
        }
        return menu
    }
}

private extension FXMicrophone {
    /// Why it cannot be heard.
    var problem: String? {
        if case .failed(let problem) = state { return problem }
        return nil
    }

    /// The source button's tooltip.
    var help: String {
        switch state {
        case .off: return "The microphone is off"
        case .starting: return "Opening the microphone…"
        case .on: return ["Hears the microphone chosen in Settings > Audio", notice?.message].compactMap { $0 }.joined(separator: "\n")
        case .failed(let problem): return "\(problem)\nIt tries again by itself"
        }
    }
}

/// Bars that show levels: three upright ones in the source button, or a lying one in a tile. They
/// are layers, so a level that changes every frame draws nothing again.
final class FXLevelMeter: NSView {
    static let verticalSize = NSSize(width: 16, height: 14)
    private let bars: [CALayer]
    private let isVertical: Bool
    private var levels: [Float]

    init(bars count: Int, isVertical: Bool) {
        self.isVertical = isVertical
        levels = [Float](repeating: 0, count: count)
        bars = (0..<count).map { _ in CALayer() }
        super.init(frame: .zero)
        let layer = CALayer()
        self.layer = layer
        wantsLayer = true
        if !isVertical {
            layer.backgroundColor = NSColor.white.withAlphaComponent(0.13).cgColor
            layer.cornerRadius = 2
            layer.masksToBounds = true
        }
        for bar in bars {
            bar.backgroundColor = NSColor(srgbRed: 0.35, green: 0.78, blue: 0.96, alpha: 1).cgColor
            bar.anchorPoint = .zero
            if isVertical { bar.cornerRadius = 1 }
            layer.addSublayer(bar)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Clicks go to the button it lies in.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ levels: [Float]) {
        guard levels != self.levels, levels.count == bars.count else { return }
        self.levels = levels
        placeBars()
    }

    override func layout() {
        super.layout()
        placeBars()
    }

    private func placeBars() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            let level = CGFloat(min(max(levels[index], 0), 1))
            if isVertical {
                bar.frame = CGRect(x: CGFloat(index) * 6, y: 0, width: 4, height: max(1, bounds.height * level))
            } else {
                bar.frame = CGRect(x: 0, y: 0, width: bounds.width * level, height: bounds.height)
            }
        }
        CATransaction.commit()
    }
}
