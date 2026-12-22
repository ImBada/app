import AppKit

extension FXControl {
    /// "X" or "Y" for a point's axis.
    var axisName: String? {
        if case .axis(_, let axis) = self { return axis.rawValue.uppercased() }
        return nil
    }
}

/// In automation mode (#130), covers a control that can move with the beat or the sound, like an
/// input mapping marker in cyan: the automation's shape and period or its band (#131), the pattern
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

    /// The axis on the left, the shape and period on the right; stacked in a point pad's tall halves.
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
    }

    /// The axis, then the shape and the period on lines of their own, centered.
    private func drawStacked() {
        var lines: [(String, NSFont, CGFloat)] = []
        if let axis = control.axisName { lines.append((axis, .systemFont(ofSize: 9, weight: .bold), 0.9)) }
        if let automation, automation.isOn {
            let isSound = automation.shape.band != nil
            lines.append((isSound ? automation.shortTitle : automation.shape.title, .systemFont(ofSize: 9, weight: .semibold), 0.95))
            if !isSound { lines.append((FXAutomation.everyTitle(automation.every), .systemFont(ofSize: 9), 0.6)) }
        }
        let texts = lines.map { text, font, alpha in
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(alpha)])
        }
        let gap: CGFloat = 2
        let heights = texts.map { ceil($0.size().height) }
        let total = heights.reduce(0, +) + gap * CGFloat(max(0, texts.count - 1))
        // Top down, whichever way the view is flipped.
        var top = bounds.midY + (isFlipped ? -total / 2 : total / 2)
        for (text, height) in zip(texts, heights) {
            let width = min(text.size().width, bounds.width - 8)
            let y = isFlipped ? top : top - height
            text.draw(with: NSRect(x: round(bounds.midX - width / 2), y: round(y), width: width, height: height),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            top += isFlipped ? height + gap : -(height + gap)
        }
    }
}

/// A shape's outline, as the popover's tiles draw it: a few periods across `rect`.
enum FXAutomationGlyph {
    static func path(_ shape: FXAutomation.Shape?, in rect: NSRect, flipped: Bool) -> NSBezierPath {
        func y(_ level: CGFloat) -> CGFloat {
            let normalized = shape?.isUpward == true ? level : (level + 1) / 2
            return flipped ? rect.maxY - rect.height * normalized : rect.minY + rect.height * normalized
        }
        let path = NSBezierPath()
        guard let shape else {
            path.move(to: NSPoint(x: rect.minX, y: rect.midY))
            path.line(to: NSPoint(x: rect.maxX, y: rect.midY))
            path.setLineDash([2, 3], count: 2, phase: 0)
            return path
        }
        let periods = 3.0
        let samples = 90
        var previousPeriod: Int64?
        for index in 0...samples {
            let position = Double(index) / Double(samples) * periods
            let period = Int64(min(position, periods - 0.0001))
            let phase = min(position - Double(period), 0.9999)
            let level = CGFloat(shape.level(phase: phase, period: period, seed: 7))
            let point = NSPoint(x: rect.minX + rect.width * CGFloat(position / periods), y: y(level))
            if index == 0 {
                path.move(to: point)
            } else {
                if let previousPeriod, previousPeriod != period {
                    // A jump at the period's start draws as a straight edge.
                    let start = CGFloat(shape.level(phase: 0, period: period, seed: 7))
                    path.line(to: NSPoint(x: point.x, y: path.currentPoint.y))
                    path.line(to: NSPoint(x: point.x, y: y(start)))
                }
                path.line(to: point)
            }
            previousPeriod = period
        }
        return path
    }
}

/// One of the popover's shape choices: its outline, or a band's level now, over its name.
private final class FXShapeTile: RoundedControlButton {
    let shape: FXAutomation.Shape?
    private var meter: FXLevelMeter?
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }

    init(shape: FXAutomation.Shape?) {
        self.shape = shape
        super.init(frame: .zero)
        bordersInside = true
        cornerRadius = 5
        toolTip = shape.map(Self.help) ?? "Stop moving; the settings are kept"
        if shape?.band != nil {
            let meter = FXLevelMeter(bars: 1, isVertical: false)
            addSubview(meter)
            self.meter = meter
        }
        refresh()
    }

    /// The band's level, for its bar.
    func show(level: Float) { meter?.show([level]) }

    override func layout() {
        super.layout()
        meter?.frame = NSRect(x: bounds.midX - 17, y: 10, width: 34, height: 5)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func help(_ shape: FXAutomation.Shape) -> String {
        switch shape {
        case .pulse: return "Jumps up on the beat and falls back"
        case .wave: return "Swings smoothly around the set value, highest on the beat"
        case .ramp: return "Rises over each period and drops back on the next"
        case .gate: return "Up for the first half of each period, down for the second"
        case .random: return "Jumps to a new value each period"
        case .low: return "Rises with kicks and bass, below 250 Hz"
        case .mid: return "Rises with snares, claps and voices, 250 Hz to 4 kHz"
        case .high: return "Rises with hi-hats and cymbals, above 4 kHz"
        case .all: return "Rises with the whole sound"
        }
    }

    override func hoverDidChange() { refresh() }

    private func refresh() {
        fillColor = isSelected ? .systemCyan.withAlphaComponent(0.22)
            : .white.withAlphaComponent(isHovering ? 0.1 : 0.06)
        borderColor = isSelected ? .systemCyan.withAlphaComponent(0.65) : .clear
        borderWidth = isSelected ? 1 : 0
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        drawShape()
        let color = isSelected ? NSColor(srgbRed: 0.85, green: 0.95, blue: 1, alpha: 1) : .white.withAlphaComponent(0.75)
        if meter == nil {
            // Buttons draw top down.
            let glyph = NSRect(x: bounds.midX - 17, y: 6, width: 34, height: 12)
            let path = FXAutomationGlyph.path(shape, in: glyph, flipped: isFlipped)
            path.lineWidth = 1.3
            path.lineJoinStyle = .round
            color.setStroke()
            path.stroke()
        }
        let text = NSAttributedString(string: shape?.title ?? "Off", attributes: [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .medium), .foregroundColor: color,
        ])
        let size = text.size()
        text.draw(at: NSPoint(x: round(bounds.midX - size.width / 2), y: round(bounds.maxY - size.height - 4)))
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

/// A control's automation settings (#130): a shape with its period, or a band of the sound (#131)
/// with its fall, and the depth. Every change applies at once. It reads the chain each time it
/// changes, so a mapping or another window's edit shows.
final class FXAutomationPopover: NSViewController, FXAutomationSettings {
    static let width: CGFloat = 236
    /// The bands' tiles show their levels.
    let isLive = true

    private let model: EffectsViewModel
    let effectID: UUID
    let control: FXControl
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    /// The beat shapes and Off, then the bands.
    private let tiles: [FXShapeTile]
    private let bandTiles: [FXShapeTile]
    let every = FXAutomationSegments(FXAutomation.everyChoices.map(FXAutomation.everyTitle))
    /// In the period's place for a band, which has none.
    let fall = FXAutomationSegments(AudioFall.allCases.map(\.title))
    private let everyLabel = NSTextField(labelWithString: "Every")
    private let depthLabel = NSTextField(labelWithString: "Depth")
    private let depth: FXSlider

    /// `target` names the control: "Radius" with "Deck 1 · Blur" beside it.
    init(model: EffectsViewModel, effect: UUID, control: FXControl, target: FXMappingTarget) {
        self.model = model
        effectID = effect
        self.control = control
        titleLabel = NSTextField(labelWithString: target.controlTitle)
        detailLabel = NSTextField(labelWithString: "\(target.scope.title) · \(target.effectTitle)")
        tiles = FXAutomation.Shape.beatShapes.map(FXShapeTile.init) + [FXShapeTile(shape: nil)]
        bandTiles = FXAutomation.Shape.soundShapes.map(FXShapeTile.init)
        var change: (Float) -> Void = { _ in }
        depth = FXSlider(range: 0...1, value: 0.5, format: .percent, readoutWidth: 32) { change($0) }
        super.init(nibName: nil, bundle: nil)
        change = { [weak self] value in self?.edit { $0?.depth = value } }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let view = FXAutomationLook.FlippedView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 172))
        let inset: CGFloat = 8
        let width = Self.width - inset * 2
        FXAutomationLook.placeHeader(titleLabel, detailLabel, inset: inset, width: width)
        FXAutomationLook.styleSettingLabels([everyLabel, depthLabel])
        let gap: CGFloat = 5
        let tileWidth = (width - gap * 2) / 3
        let tileHeight: CGFloat = 36
        for (index, tile) in tiles.enumerated() {
            tile.frame = NSRect(x: inset + CGFloat(index % 3) * (tileWidth + gap),
                                y: 32 + CGFloat(index / 3) * (tileHeight + gap), width: tileWidth, height: tileHeight)
        }
        let bandWidth = (width - gap * 3) / 4
        for (index, tile) in bandTiles.enumerated() {
            tile.frame = NSRect(x: inset + CGFloat(index) * (bandWidth + gap), y: 32 + (tileHeight + gap) * 2,
                                width: bandWidth, height: tileHeight)
        }
        for tile in tiles + bandTiles {
            let shape = tile.shape
            tile.onPress = { [weak self] in self?.pick(shape) }
        }
        let everyY = 32 + tileHeight * 3 + gap * 2 + 10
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
        ([titleLabel, detailLabel, everyLabel, every, fall, depthLabel, depth] + tiles + bandTiles).forEach(view.addSubview)
        self.view = view
        preferredContentSize = view.frame.size
        refresh()
    }

    /// Shows the chain's automation for the control.
    func refresh() {
        let automation = model.automation(effectID, control)
        let shape = automation.flatMap { $0.isOn ? $0.shape : nil }
        for tile in tiles + bandTiles { tile.isSelected = tile.shape == shape }
        let isSound = automation?.shape.band != nil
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

    /// The levels of the tab's sound on the bands' tiles, falling as the control does.
    func showNow(beats: Double, sound: AudioReading?) {
        let fall = model.automation(effectID, control)?.fall ?? .medium
        for tile in bandTiles {
            if let band = tile.shape?.band { tile.show(level: sound?.level(band, fall: fall) ?? 0) }
        }
    }

    /// A shape turns the automation on, starting it at a Pulse's defaults if there was none.
    private func pick(_ shape: FXAutomation.Shape?) {
        edit(creating: shape != nil) { automation in
            if let shape {
                automation?.shape = shape
                automation?.isOn = true
            } else {
                automation?.isOn = false
            }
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
