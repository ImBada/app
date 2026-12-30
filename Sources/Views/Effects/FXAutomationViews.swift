import AppKit

extension FXControl {
    /// "X" or "Y" for a point's axis.
    var axisName: String? {
        if case .axis(_, let axis) = self { return axis.rawValue.uppercased() }
        return nil
    }

    /// Its value grows downward: a point's Y does, as on its pad.
    var isUpsideDown: Bool { axisName == "Y" }
}

/// In automation mode (#130), covers a control that can move with the beat or the sound, like an
/// input mapping marker in cyan: the automation's graph, shape and period or its band (#131), the pattern
/// and its step (#241) or the time in beats (#242), when it has one, otherwise empty. On/Off is
/// too narrow and keeps a power sign. A click opens the settings.
final class FXAutomationMarker: RoundedControlButton {
    let control: FXControl
    /// "Deck 1 · Blur · Radius", for the tooltip.
    private let controlTitle: String
    private var automation: FXAutomation?
    private var pattern: FXPattern?
    private var snap: FXBeatSnap?
    /// A speed or an interval, which is set in beats rather than moved.
    private var isTime = false
    /// It can move with the sound too.
    private var hearsSound = false

    /// Shows the effect's automation or pattern of the control, or its time in beats.
    func show(_ effect: FXInstance) {
        let automation = effect.automations[control]
        let pattern = effect.patterns[control]
        let snap = effect.snaps[control]
        let isTime = effect.definition.beatChoices(control) != nil
        let hearsSound = effect.definition.canAutomate(control)
        guard automation != self.automation || pattern != self.pattern || snap != self.snap || isTime != self.isTime
                || hearsSound != self.hearsSound else { return }
        self.automation = automation
        self.pattern = pattern
        self.snap = snap
        self.isTime = isTime
        self.hearsSound = hearsSound
        refresh()
    }

    /// "Pulse · 1", "♪ Low", "Steps · 1" or "½ beat" while the control moves or is set in beats.
    var movingTitle: String? {
        if let snap, snap.isOn { return snap.title }
        if let automation, automation.isOn { return automation.shortTitle }
        if let pattern, pattern.isOn { return pattern.shortTitle }
        return nil
    }

    /// The LFO's shape, while that moves the control.
    var graph: FXDrawnShape? {
        guard let automation, automation.isOn, automation.shape.isLFO else { return nil }
        return automation.lfoPoints
    }

    init(control: FXControl, title: String) {
        self.control = control
        controlTitle = title
        super.init(frame: .zero)
        bordersInside = true
        cornerRadius = 4
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hoverDidChange() { refresh() }

    private static func fill(_ fraction: CGFloat) -> NSColor {
        FXLook.background.blended(withFraction: fraction, of: .systemCyan) ?? .systemCyan
    }

    private func refresh() {
        let isSet = movingTitle != nil
        fillColor = Self.fill(isSet ? (isHovering ? 0.3 : 0.22) : (isHovering ? 0.15 : 0.07))
        borderColor = .systemCyan.withAlphaComponent(isSet ? 0.75 : 0.4)
        borderWidth = 1
        let depth = automation.map { " · Depth \(Int(($0.depth * 100).rounded()))%" } ?? ""
        let help = movingTitle.map { "\(controlTitle)\n\(isTime ? "Every" : "Moves:") \($0)\(depth)\nClick to change" }
            ?? (isTime ? "Click to set \(controlTitle) in beats"
                : "Click to make \(controlTitle) move with the beat\(hearsSound ? " or the sound" : "")")
        if toolTip != help { toolTip = help }
        needsDisplay = true
    }

    /// The axis on the left, the shape and period on the right, and the graph in the room between;
    /// stacked in a point pad's tall halves.
    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        if control == .on {
            SymbolImageCache.draw("power", pointSize: 9, weight: .bold, color: .white.withAlphaComponent(0.9),
                                  centeredIn: shapeRect, scale: window?.backingScaleFactor ?? 2)
            return
        }
        if bounds.height >= 40 {
            drawStacked()
            return
        }
        let title = movingTitle
        let shape = shapeRect.insetBy(dx: 6, dy: 0)
        var left = shape.minX
        if let axis = control.axisName {
            let text = NSAttributedString(string: axis, attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .bold),
                .foregroundColor: NSColor.white.withAlphaComponent(0.9),
            ])
            let size = text.size()
            let x = title != nil && bounds.width >= 40 ? shape.minX : shapeRect.midX - size.width / 2
            text.draw(at: NSPoint(x: round(x), y: round(bounds.midY - size.height / 2)))
            left = x + size.width + 6
        }
        guard let title, bounds.width >= 40 else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byTruncatingTail
        let font = NSFont.systemFont(ofSize: 9, weight: .semibold)
        let height = ceil(font.ascender - font.descender)
        (title as NSString).draw(
            with: NSRect(x: left, y: round(bounds.midY - height / 2), width: max(0, shape.maxX - left), height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: NSColor(white: 0.95, alpha: 1), .paragraphStyle: style]
        )
        guard let graph else { return }
        let end = shape.maxX - (title as NSString).size(withAttributes: [.font: font]).width - 8
        // In a narrow marker the name comes first.
        guard end - left >= 20 else { return }
        drawGraph(graph, in: NSRect(x: left, y: bounds.midY - 5, width: end - left, height: 10))
    }

    private func drawGraph(_ graph: FXDrawnShape, in rect: NSRect) {
        let path = FXAutomationGlyph.path(graph, periods: max(1, min(4, Int(rect.width / 24))), in: rect,
                                          flipped: isFlipped != control.isUpsideDown)
        path.lineWidth = 1.2
        NSColor.systemCyan.setStroke()
        path.stroke()
    }

    /// The axis, then the graph, the shape and the period on lines of their own, centered.
    private func drawStacked() {
        var texts: [NSAttributedString] = []
        func add(_ text: String, _ weight: NSFont.Weight, _ alpha: CGFloat) {
            texts.append(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: weight), .foregroundColor: NSColor.white.withAlphaComponent(alpha),
            ]))
        }
        if let axis = control.axisName { add(axis, .bold, 0.9) }
        let graphLine = texts.count
        if let automation, automation.isOn {
            let isSound = automation.shape.band != nil
            add(isSound ? automation.shortTitle : automation.shape.title, .semibold, 0.95)
            if !isSound { add(FXAutomation.everyTitle(automation.every), .regular, 0.6) }
        }
        let gap: CGFloat = 2
        var heights = texts.map { ceil($0.size().height) }
        let graphHeight: CGFloat = 12
        let graph = heights.reduce(0) { $0 + $1 + gap } + graphHeight <= bounds.height - 6 ? graph : nil
        if graph != nil { heights.insert(graphHeight, at: graphLine) }
        let total = heights.reduce(0, +) + gap * CGFloat(max(0, heights.count - 1))
        // Top down, whichever way the view is flipped.
        var top = bounds.midY + (isFlipped ? -total / 2 : total / 2)
        for (line, height) in heights.enumerated() {
            let y = round(isFlipped ? top : top - height)
            top += isFlipped ? height + gap : -(height + gap)
            if let graph, line == graphLine {
                let width = min(bounds.width - 12, 40)
                drawGraph(graph, in: NSRect(x: bounds.midX - width / 2, y: y + 1, width: width, height: height - 2))
                continue
            }
            let text = texts[graph != nil && line > graphLine ? line - 1 : line]
            let width = min(text.size().width, bounds.width - 8)
            text.draw(with: NSRect(x: round(bounds.midX - width / 2), y: y, width: width, height: height),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}

/// A shape's outline, as the preset menu and its button draw it: a few periods across `rect`.
enum FXAutomationGlyph {
    /// The shape within `rect`, whose top is its smallest y when `flipped`.
    static func path(_ shape: FXDrawnShape, periods: Int, in rect: NSRect, flipped: Bool) -> NSBezierPath {
        let path = NSBezierPath()
        let width = rect.width / CGFloat(periods)
        for period in 0..<periods {
            let place = NSRect(x: rect.minX + width * CGFloat(period), y: rect.minY, width: width, height: rect.height)
            add(shape, to: path, in: place, flipped: flipped)
        }
        path.lineJoinStyle = .round
        return path
    }

    /// Adds one period, joined to what the path has with a straight edge.
    static func add(_ shape: FXDrawnShape, to path: NSBezierPath, in rect: NSRect, flipped: Bool) {
        func place(_ x: Double, _ y: Double) -> NSPoint {
            NSPoint(x: rect.minX + rect.width * x, y: flipped ? rect.maxY - rect.height * y : rect.minY + rect.height * y)
        }
        let first = place(0, shape.points[0].y)
        if path.isEmpty { path.move(to: first) } else { path.line(to: first) }
        for (index, (from, to)) in zip(shape.points, shape.points.dropFirst()).enumerated() {
            if from.bend != 0.5, !shape.isJump(index) {
                let steps = max(4, Int(rect.width * (to.x - from.x) / 2))
                for step in 1..<steps {
                    let x = from.x + (to.x - from.x) * Double(step) / Double(steps)
                    path.line(to: place(x, shape.height(at: x)))
                }
            }
            path.line(to: place(to.x, to.y))
        }
    }

    /// For a menu item.
    static func image(_ shape: FXDrawnShape, isUpsideDown: Bool) -> NSImage {
        menuImage { rect in
            let path = path(shape, periods: 3, in: rect.insetBy(dx: 1, dy: 2), flipped: isUpsideDown)
            path.lineWidth = 1.3
            NSColor.black.setStroke()
            path.stroke()
        }
    }

    /// For the menu items of the drawn shapes, as wide as theirs so the names line up.
    static let scribble = symbolImage("scribble")
    static let shared = symbolImage(sharedSymbol)
    /// For a shape that several controls share. The chain link stands for a mapped input.
    static let sharedSymbol = "app.connected.to.app.below.fill"

    private static func symbolImage(_ name: String) -> NSImage {
        menuImage { rect in
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium)) else { return }
            symbol.draw(at: NSPoint(x: rect.midX - symbol.size.width / 2, y: rect.midY - symbol.size.height / 2),
                        from: .zero, operation: .sourceOver, fraction: 1)
        }
    }

    private static func menuImage(_ draw: @escaping (NSRect) -> Void) -> NSImage {
        let image = NSImage(size: NSSize(width: 36, height: 14), flipped: false) { rect in
            draw(rect)
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// The LFO's shape by name, with its outline: a click opens the presets and the shapes drawn for
/// other controls, which it then shares, with a sign while it does.
final class FXPresetButton: RoundedControlButton {
    /// The LFO's shape and points now.
    private var name = ""
    private var shape = FXDrawnShape(.pulse)
    /// False while the control moves with something else, or not at all. A preset can still be picked.
    private var isActive = true
    /// As the graph is (`FXAutomationGraph.isUpsideDown`).
    private let isUpsideDown: Bool
    var picked: (FXAutomation.Shape) -> Void = { _ in }
    /// The other controls that share the shape.
    private var linked: [FXMappingTarget] = []
    /// The controls that have a drawn shape, read as the menu opens, and the one picked.
    var drawnElsewhere: () -> [FXMappingEngine.DrawnControl] = { [] }
    var pickedDrawn: (FXMappingEngine.DrawnControl) -> Void = { _ in }
    var unlinked: () -> Void = {}

    init(isUpsideDown: Bool) {
        self.isUpsideDown = isUpsideDown
        super.init(frame: .zero)
        bordersInside = true
        borderWidth = 0
        cornerRadius = 4
        toolTip = Self.help
        onPress = { [weak self] in
            guard let self else { return }
            makeMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY + 3), in: self)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private static let help = "Start from a preset, or share a shape drawn for another control"

    func show(name: String, shape: FXDrawnShape, isActive: Bool, linked: [FXMappingTarget] = []) {
        if linked != self.linked {
            self.linked = linked
            toolTip = linked.isEmpty ? Self.help : (["Shares its shape with:"] + linked.map(\.title)).joined(separator: "\n")
            needsDisplay = true
        }
        guard name != self.name || shape != self.shape || isActive != self.isActive else { return }
        self.name = name
        self.shape = shape
        self.isActive = isActive
        needsDisplay = true
    }

    override func hoverDidChange() { fillColor = .white.withAlphaComponent(isHovering ? 0.1 : 0.06) }

    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        let alpha: CGFloat = isActive ? 1 : 0.4
        // Buttons draw top down.
        let path = FXAutomationGlyph.path(shape, periods: 2, in: NSRect(x: 8, y: bounds.midY - 4.5, width: 26, height: 9),
                                          flipped: isFlipped != isUpsideDown)
        path.lineWidth = 1.2
        NSColor.systemCyan.withAlphaComponent(alpha).setStroke()
        path.stroke()
        let text = NSAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.8 * alpha),
        ])
        text.draw(at: NSPoint(x: 41, y: round(bounds.midY - text.size().height / 2)))
        SymbolImageCache.draw("chevron.down", pointSize: 7, weight: .bold, color: .white.withAlphaComponent(0.5 * alpha),
                              centeredIn: NSRect(x: bounds.maxX - 17, y: 0, width: 10, height: bounds.height),
                              scale: window?.backingScaleFactor ?? 2)
        guard !linked.isEmpty else { return }
        SymbolImageCache.draw(FXAutomationGlyph.sharedSymbol, pointSize: 8, weight: .bold, color: .systemCyan.withAlphaComponent(alpha),
                              centeredIn: NSRect(x: bounds.maxX - 32, y: 0, width: 14, height: bounds.height),
                              scale: window?.backingScaleFactor ?? 2)
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for preset in FXAutomation.Shape.presets {
            let item = DeckClosureMenuItem(title: preset.title) { [weak self] in self?.picked(preset) }
            show(FXAutomationGlyph.image(FXDrawnShape(preset), isUpsideDown: isUpsideDown), on: item)
            item.toolTip = Self.help(preset)
            item.state = preset.title == name ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(makeDrawnItem())
        if !linked.isEmpty {
            let item = DeckClosureMenuItem(title: "Unlink") { [weak self] in self?.unlinked() }
            show(FXAutomationGlyph.shared, on: item)
            item.toolTip = "Keep the shape, and change it here alone"
            menu.addItem(item)
        }
        return menu
    }

    /// "Custom ▸ Master ▸ Blur ▸ Radius", dimmed while nothing is drawn elsewhere.
    private func makeDrawnItem() -> NSMenuItem {
        let title = FXAutomation.Shape.drawn.title
        let drawn = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        drawn.toolTip = "Share a shape drawn for another control: an edit of one changes both"
        drawn.state = name == title ? .on : .off
        show(FXAutomationGlyph.scribble, on: drawn)
        /// The submenu of the last item if it has that title, or of a new one.
        func submenu(_ title: String, of item: NSMenuItem) -> NSMenuItem {
            let menu = item.submenu ?? NSMenu()
            item.submenu = menu
            if let last = menu.items.last, last.title == title { return last }
            return menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        }
        for control in drawnElsewhere() {
            let target = control.target
            let effect = submenu(target.effectTitle, of: submenu(target.scope.title, of: drawn))
            let item = DeckClosureMenuItem(title: target.controlTitle) { [weak self] in self?.pickedDrawn(control) }
            show(FXAutomationGlyph.image(control.shape, isUpsideDown: isUpsideDown), on: item)
            item.state = linked.contains(target) ? .on : .off
            if effect.submenu == nil { effect.submenu = NSMenu() }
            effect.submenu?.addItem(item)
        }
        return drawn
    }

    private func show(_ image: NSImage, on item: NSMenuItem) {
        item.image = image
        // macOS 27 hides menu images unless asked to show them.
        if #available(macOS 27.0, *) { item.preferredImageVisibility = .visible }
    }

    private static func help(_ shape: FXAutomation.Shape) -> String? {
        switch shape {
        case .pulse: return "Jumps on the beat and falls back"
        case .wave: return "Swings smoothly back and forth"
        case .ramp: return "Moves steadily over each period and jumps back on the next"
        case .gate: return "One side for the first half of each period, the other for the second"
        case .drawn, .random, .low, .mid, .high, .all: return nil
        }
    }
}

/// A few choices side by side, one selected.
final class FXAutomationSegments: NSView {
    var selected: Int? { didSet { if selected != oldValue { needsDisplay = true } } }
    var isEnabled = true { didSet { if isEnabled != oldValue { needsDisplay = true } } }
    var changed: (Int) -> Void = { _ in }
    private let titles: [String]

    init(_ titles: [String]) {
        self.titles = titles
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var widths: [CGFloat] {
        let font = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        let natural = titles.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) + 12 }
        let extra = max(0, bounds.width - natural.reduce(0, +)) / CGFloat(titles.count)
        return natural.map { $0 + extra }
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
        NSColor.white.withAlphaComponent(0.06).setFill()
        shape.fill()
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        var x = bounds.minX
        let alpha: CGFloat = isEnabled ? 1 : 0.4
        for (index, (title, width)) in zip(titles, widths).enumerated() {
            let rect = NSRect(x: x, y: bounds.minY, width: width, height: bounds.height)
            let isSelected = index == selected
            if isSelected {
                NSColor.systemCyan.withAlphaComponent(0.28 * alpha).setFill()
                rect.fill()
            }
            let color = isSelected ? NSColor(srgbRed: 0.85, green: 0.95, blue: 1, alpha: alpha)
                : .white.withAlphaComponent(0.65 * alpha)
            let text = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .medium), .foregroundColor: color,
            ])
            let size = text.size()
            text.draw(at: NSPoint(x: round(rect.midX - size.width / 2), y: round(rect.midY - size.height / 2)))
            x += width
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let x = convert(event.locationInWindow, from: nil).x
        var edge = bounds.minX
        for (index, width) in widths.enumerated() {
            edge += width
            if x < edge {
                selected = index
                changed(index)
                return
            }
        }
    }
}

/// What the Effects window keeps up to date in the popover of a control's automation settings.
@MainActor
protocol FXAutomationSettings: NSViewController {
    var effectID: UUID { get }
    /// Shows the chain's settings for the control.
    func refresh()
    /// Shows where the BPM Clock is, `beats` into its count, and the sound heard then.
    func showNow(beats: Double, sound: AudioReading?)
    /// Whether it shows the beat or the sound, so the window must keep telling it.
    var isLive: Bool { get }
}

/// A control's automation settings (#130): what moves it, a graph of that, and how far and how
/// often. The LFO's shape is drawn on its graph, from one of the presets; Random shows its values
/// and the sound (#131) its bands to pick from. Every change applies at once. It reads the chain
/// each time it changes, so a mapping or another window's edit shows.
final class FXAutomationPopover: NSViewController, FXAutomationSettings {
    static let width: CGFloat = 236
    /// The graphs show where the control is.
    let isLive = true

    enum Source: String, CaseIterable {
        case off = "Off", lfo = "LFO", random = "Random", sound = "Sound"
    }

    private let model: EffectsViewModel
    let effectID: UUID
    let control: FXControl
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    let sources = FXAutomationSegments(Source.allCases.map(\.rawValue))
    let graph = FXShapeGraph()
    let steps: FXRandomGraph
    let bands = FXBandPicker()
    let presets: FXPresetButton
    /// Arrows as the control moves on screen, and what each sets.
    let move: FXAutomationSegments
    private let moves: [FXAutomation.Move]
    let every = FXAutomationSegments(FXAutomation.everyChoices.map(FXAutomation.everyTitle))
    /// In the period's place for a band, which has none.
    let fall = FXAutomationSegments(AudioFall.allCases.map(\.title))
    private let everyLabel = NSTextField(labelWithString: "Every")
    private let depthLabel = NSTextField(labelWithString: "Depth")
    private let depth: FXSlider
    /// The band the sound was last on here, for coming back to it.
    private var lastBand = FXAutomation.Shape.low

    /// `target` names the control: "Radius" with "Deck 1 · Blur" beside it.
    init(model: EffectsViewModel, effect: UUID, control: FXControl, target: FXMappingTarget) {
        self.model = model
        effectID = effect
        self.control = control
        titleLabel = NSTextField(labelWithString: target.controlTitle)
        detailLabel = NSTextField(labelWithString: "\(target.scope.title) · \(target.effectTitle)")
        steps = FXRandomGraph(seed: FXAutomationCurve.seed(for: control))
        switch control {
        case .axis(_, .x):
            move = FXAutomationSegments(["←", "↔", "→"])
            moves = [.down, .around, .up]
        case .axis(_, .y):
            move = FXAutomationSegments(["↑", "↕", "↓"])
            moves = [.down, .around, .up]
        case .on, .mix, .parameter:
            move = FXAutomationSegments(["↑", "↕", "↓"])
            moves = [.up, .around, .down]
        }
        presets = FXPresetButton(isUpsideDown: control.isUpsideDown)
        graph.isUpsideDown = control.isUpsideDown
        steps.isUpsideDown = control.isUpsideDown
        var change: (Float) -> Void = { _ in }
        depth = FXSlider(range: 0...1, value: 0.5, format: .percent, readoutWidth: 32) { change($0) }
        super.init(nibName: nil, bundle: nil)
        change = { [weak self] value in self?.edit { $0?.depth = value } }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let view = FXAutomationLook.FlippedView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 0))
        let inset: CGFloat = 8
        let width = Self.width - inset * 2
        FXAutomationLook.placeHeader(titleLabel, detailLabel, inset: inset, width: width)
        FXAutomationLook.styleSettingLabels([everyLabel, depthLabel])
        sources.frame = NSRect(x: inset, y: 32, width: width, height: 20)
        sources.toolTip = "What moves it: a shape repeated with the beat, a new value each period, or the sound"
        sources.changed = { [weak self] index in self?.pick(Source.allCases[index]) }
        let graphFrame = NSRect(x: inset, y: sources.frame.maxY + 6, width: width, height: FXShapeGraph.height)
        for view in [graph, steps, bands] { view.frame = graphFrame }
        graph.drawn = { [weak self] shape, turnsOn in
            self?.edit(creating: true) {
                $0?.draw(shape)
                // Turned off by OSC during a drag, it stays off.
                if turnsOn { $0?.isOn = true }
            }
        }
        bands.picked = { [weak self] band in self?.pick(shape: band) }
        let rowY = graphFrame.maxY + 6
        let moveWidth: CGFloat = 84
        presets.frame = NSRect(x: inset, y: rowY, width: width - moveWidth - 6, height: 20)
        presets.picked = { [weak self] preset in self?.pick(shape: preset) }
        presets.drawnElsewhere = { [weak self] in
            guard let self else { return [] }
            return model.drawnControls(except: effectID, control)
        }
        presets.pickedDrawn = { [weak self] drawn in
            guard let self else { return }
            model.link(effectID, control, to: drawn)
            refresh()
        }
        presets.unlinked = { [weak self] in self?.edit { $0?.unlink() } }
        move.frame = NSRect(x: inset + width - moveWidth, y: rowY, width: moveWidth, height: 20)
        move.toolTip = "Which way it moves from the set value (the dashed line), or around it"
        move.changed = { [weak self] index in
            guard let self else { return }
            edit { $0?.move = self.moves[index] }
        }
        let everyY = rowY + 20 + 8
        everyLabel.frame = NSRect(x: inset, y: everyY + 2, width: 38, height: 14)
        every.frame = NSRect(x: inset + 40, y: everyY, width: width - 40, height: 18)
        every.changed = { [weak self] index in self?.edit { $0?.every = FXAutomation.everyChoices[index] } }
        fall.frame = every.frame
        fall.toolTip = "How fast it falls back after each hit"
        fall.changed = { [weak self] index in self?.edit { $0?.fall = AudioFall.allCases[index] } }
        let depthY = everyY + 18 + 8
        depthLabel.frame = NSRect(x: inset, y: depthY + 2, width: 38, height: 14)
        depth.frame = NSRect(x: inset + 40, y: depthY, width: width - 40, height: 18)
        depth.toolTip = "How much of the control's range it moves through"
        view.frame.size.height = depthY + 18 + 10
        [titleLabel, detailLabel, sources, graph, steps, bands, presets, move, everyLabel, every, fall, depthLabel, depth]
            .forEach(view.addSubview)
        self.view = view
        preferredContentSize = view.frame.size
        refresh()
    }

    private static func source(_ automation: FXAutomation?) -> Source {
        guard let automation, automation.isOn else { return .off }
        return automation.shape == .random ? .random : automation.shape.band != nil ? .sound : .lfo
    }

    /// Shows the chain's automation for the control. Off shows what it would turn on again, dimmed.
    func refresh() {
        let automation = model.automation(effectID, control)
        let shown = automation ?? FXAutomation(shape: .pulse)
        let isSound = shown.shape.band != nil
        let isOn = automation?.isOn == true
        if isSound { lastBand = shown.shape }
        sources.selected = Source.allCases.firstIndex(of: Self.source(automation))
        graph.isHidden = !shown.shape.isLFO
        steps.isHidden = shown.shape != .random
        bands.isHidden = !isSound
        graph.show(shown.lfoPoints, move: shown.move, isOn: isOn)
        steps.show(move: shown.move, isOn: isOn)
        bands.show(isSound ? shown.shape : nil, isOn: isOn)
        presets.show(name: shown.lfo.title, shape: shown.lfoPoints, isActive: isOn && shown.shape.isLFO,
                     linked: model.linkedControls(effectID, control))
        move.isEnabled = automation != nil
        move.selected = automation.flatMap { moves.firstIndex(of: $0.move) }
        everyLabel.stringValue = isSound ? "Fall" : "Every"
        every.isHidden = isSound
        fall.isHidden = !isSound
        every.isEnabled = automation != nil
        every.selected = automation?.everyIndex
        fall.selected = automation.flatMap { AudioFall.allCases.firstIndex(of: $0.fall) }
        depth.show(automation?.depth ?? 0.5)
        depth.alphaValue = automation == nil ? 0.4 : 1
        depth.slider.isEnabled = automation != nil
    }

    /// Where in its shape the control is, or the levels of the tab's sound, falling as it does.
    func showNow(beats: Double, sound: AudioReading?) {
        let automation = model.automation(effectID, control)
        let position = beats / (automation?.every ?? 1)
        graph.showNow(position - position.rounded(.down))
        steps.showNow(position)
        let fall = automation?.fall ?? .medium
        bands.showNow(FXAutomation.Shape.soundShapes.map { $0.band.flatMap { sound?.level($0, fall: fall) } ?? 0 })
    }

    /// Off keeps the settings. The LFO comes back with its last shape, the sound with its last band.
    private func pick(_ source: Source) {
        switch source {
        case .off: edit { $0?.isOn = false }
        case .lfo: pick(shape: model.automation(effectID, control)?.lfo ?? .pulse)
        case .random: pick(shape: .random)
        case .sound: pick(shape: lastBand)
        }
        // Off before there is anything to turn off.
        refresh()
    }

    /// A shape turns the automation on, starting it at a Pulse's defaults if there was none.
    private func pick(shape: FXAutomation.Shape) {
        edit(creating: true) { automation in
            automation?.shape = shape
            automation?.isOn = true
        }
    }

    private func edit(creating: Bool = false, _ change: (inout FXAutomation?) -> Void) {
        model.setAutomation(effectID, control) { automation in
            if automation == nil {
                guard creating else { return }
                automation = FXAutomation(shape: .pulse)
            }
            change(&automation)
        }
        refresh()
    }
}

/// A speed's or an interval's settings (#242): whether it is set in beats, and how many. Picking
/// a period turns it on.
final class FXBeatSnapPopover: NSViewController, FXAutomationSettings {
    let isLive = false
    func showNow(beats: Double, sound: AudioReading?) {}

    private let model: EffectsViewModel
    let effectID: UUID
    let control: FXControl
    private let choices: FXBeatChoices
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    let snaps = NSButton(checkboxWithTitle: "Snap to beat", target: nil, action: nil)
    let every: FXAutomationSegments
    private let everyLabel = NSTextField(labelWithString: "Every")

    init(model: EffectsViewModel, effect: UUID, control: FXControl, target: FXMappingTarget, choices: FXBeatChoices) {
        self.model = model
        effectID = effect
        self.control = control
        self.choices = choices
        titleLabel = NSTextField(labelWithString: target.controlTitle)
        detailLabel = NSTextField(labelWithString: "\(target.scope.title) · \(target.effectTitle)")
        every = FXAutomationSegments(choices.periods.map(FXAutomation.everyTitle))
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let view = FXAutomationLook.FlippedView(frame: NSRect(x: 0, y: 0, width: FXAutomationPopover.width, height: 88))
        let inset: CGFloat = 8
        let width = view.bounds.width - inset * 2
        FXAutomationLook.placeHeader(titleLabel, detailLabel, inset: inset, width: width)
        FXAutomationLook.styleSettingLabels([everyLabel])
        snaps.controlSize = .small
        snaps.font = .systemFont(ofSize: 11)
        snaps.toolTip = "Follow the BPM Clock instead of the set value"
        snaps.target = self
        snaps.action = #selector(toggle)
        snaps.frame = NSRect(x: inset, y: 31, width: width, height: 18)
        everyLabel.frame = NSRect(x: inset, y: 60, width: 38, height: 14)
        every.frame = NSRect(x: inset + 40, y: 58, width: width - 40, height: 18)
        every.toolTip = choices.use == .rate ? "How long each cycle lasts" : "How far apart they are"
        every.changed = { [weak self] index in
            guard let self else { return }
            set(FXBeatSnap(every: choices.periods[index]))
        }
        [titleLabel, detailLabel, snaps, everyLabel, every].forEach(view.addSubview)
        self.view = view
        preferredContentSize = view.frame.size
        refresh()
    }

    private var snap: FXBeatSnap {
        model.snap(effectID, control) ?? FXBeatSnap(every: choices.initial, isOn: false)
    }

    /// Shows the chain's setting for the control.
    func refresh() {
        let snap = snap
        snaps.state = snap.isOn ? .on : .off
        every.selected = choices.index(nearest: snap.every)
        every.alphaValue = snap.isOn ? 1 : 0.4
    }

    private func set(_ snap: FXBeatSnap) {
        model.setSnap(effectID, control, snap)
        refresh()
    }

    @objc private func toggle() {
        set(FXBeatSnap(every: snap.every, isOn: snaps.state == .on))
    }
}

/// The parts the shape and pattern popovers share.
enum FXAutomationLook {
    /// The control's name on the left and where it is on the right.
    static func placeHeader(_ title: NSTextField, _ detail: NSTextField, inset: CGFloat, width: CGFloat) {
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = .white.withAlphaComponent(0.92)
        title.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 10)
        detail.textColor = .white.withAlphaComponent(0.45)
        detail.alignment = .right
        detail.lineBreakMode = .byTruncatingHead
        title.frame = NSRect(x: inset, y: 9, width: width * 0.45, height: 15)
        detail.frame = NSRect(x: inset + width * 0.45, y: 10, width: width * 0.55, height: 14)
    }

    static func styleSettingLabels(_ labels: [NSTextField]) {
        for label in labels {
            label.font = .systemFont(ofSize: 10)
            label.textColor = .white.withAlphaComponent(0.5)
        }
    }

    /// A plain view that lays out top down.
    final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }
}
