import AppKit

/// The ground the automation settings' graphs share: one period or several across, over a dashed
/// line at the set value.
class FXAutomationGraph: NSView {
    static let height: CGFloat = 92
    /// Room for the points at the edges.
    static let inset: CGFloat = 7

    fileprivate(set) var move = FXAutomation.Move.up
    fileprivate(set) var isOn = false
    /// Larger values at the bottom, as on a point pad's Y.
    var isUpsideDown = false { didSet { if isUpsideDown != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    /// A drag draws; it never moves a window.
    override var mouseDownCanMoveWindow: Bool { false }
    /// A small popover may still be on its way to the front.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var plot: NSRect { bounds.insetBy(dx: Self.inset, dy: Self.inset) }

    func place(_ x: Double, _ y: Double) -> NSPoint {
        NSPoint(x: plot.minX + plot.width * x, y: isUpsideDown ? plot.minY + plot.height * y : plot.maxY - plot.height * y)
    }

    func height(at y: CGFloat) -> Double {
        Double(min(max((isUpsideDown ? y - plot.minY : plot.maxY - y) / plot.height, 0), 1))
    }

    /// The set value's height on the graph.
    var restHeight: Double { Double(-move.offset(0)) }

    func drawGround() {
        NSColor(white: 0, alpha: 0.35).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }

    func drawRest() {
        let line = NSBezierPath()
        line.move(to: place(0, restHeight))
        line.line(to: place(1, restHeight))
        line.lineWidth = 0.8
        line.setLineDash([3, 3], count: 2, phase: 0)
        NSColor.white.withAlphaComponent(0.4).setStroke()
        line.stroke()
    }

    /// Runs `body` drawing in a layer that dims as one.
    func dimmed(_ body: () -> Void) {
        guard !isOn, let context = NSGraphicsContext.current?.cgContext else { return body() }
        context.saveGState()
        context.setAlpha(0.35)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        body()
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

/// One period of the LFO, drawn by hand: a drag over empty ground draws, a point moves, a click on
/// the line adds one and a double-click removes it, a dragged line bends, and a dragged jump moves
/// sideways.
final class FXShapeGraph: FXAutomationGraph {
    private(set) var shape = FXDrawnShape(.pulse)
    /// The shape after an edit, and whether that turns the automation on: the first edit of a click
    /// or drag that began while it was off. A stroke counts when the button is let go.
    var drawn: (FXDrawnShape, Bool) -> Void = { _, _ in }

    enum Part: Equatable {
        case point(Int), line(Int), jump(Int), ground
    }

    private struct Drag {
        let part: Part
        let start: NSPoint
        /// The shape when it began: every step of the drag works from it.
        let shape: FXDrawnShape
        let wasOn: Bool
        var hasMoved = false
        var hasEdited = false
        var stroke: [SIMD2<Double>] = []
        /// Where the pointer was last, also beside the plot.
        var last: NSPoint
    }

    private var drag: Drag? { didSet { needsDisplay = true } }
    private var hovered: Part? { didSet { if hovered != oldValue { needsDisplay = true } } }
    /// The point the last click added: a double-click there does not remove it again.
    private var added: Int?
    private var tracking: NSTrackingArea?
    /// Where the BPM Clock is: layers, so a frame draws nothing again.
    private let now = CALayer()
    private let dot = CALayer()
    private(set) var phase = 0.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        now.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
        dot.bounds = CGRect(x: 0, y: 0, width: 7, height: 7)
        dot.cornerRadius = 3.5
        dot.backgroundColor = NSColor.white.cgColor
        dot.borderColor = NSColor.systemCyan.cgColor
        dot.borderWidth = 1.2
        toolTip = "Drag to draw\nClick the line to add a point, double-click a point to remove it\nDrag the line to bend it"
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ shape: FXDrawnShape, move: FXAutomation.Move, isOn: Bool) {
        guard shape != self.shape || move != self.move || isOn != self.isOn else { return }
        self.shape = shape
        self.move = move
        self.isOn = isOn
        needsDisplay = true
        placeNow()
    }

    /// `phase` is 0..<1 of the period.
    func showNow(_ phase: Double) {
        self.phase = phase
        placeNow()
    }

    override func layout() {
        super.layout()
        placeNow()
    }

    private func placeNow() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for mark in [now, dot] {
            if mark.superlayer == nil {
                mark.zPosition = 1
                layer.addSublayer(mark)
            }
            mark.isHidden = !isOn
        }
        // A flipped view's own layer runs top down too.
        let point = place(phase, shape.height(at: phase))
        now.frame = CGRect(x: point.x - 0.5, y: plot.minY, width: 1, height: plot.height)
        dot.position = point
        dot.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        drawGround()
        for step in 0...16 {
            NSColor.white.withAlphaComponent(step.isMultiple(of: 4) ? 0.13 : 0.045).setFill()
            NSRect(x: place(Double(step) / 16, 0).x - 0.25, y: plot.minY, width: 0.5, height: plot.height).fill()
        }
        drawRest()
        dimmed {
            let line = NSBezierPath()
            FXAutomationGlyph.add(shape, to: line, in: plot, flipped: !isUpsideDown)
            let area = line.copy() as! NSBezierPath
            area.line(to: place(1, restHeight))
            area.line(to: place(0, restHeight))
            area.close()
            NSColor.systemCyan.withAlphaComponent(0.13).setFill()
            area.fill()
            line.lineWidth = 1.6
            line.lineJoinStyle = .round
            NSColor.systemCyan.setStroke()
            line.stroke()
            drawPoints()
        }
        drawStroke()
    }

    private func drawPoints() {
        let held = drag?.part ?? hovered
        // Small ones in a shape with many.
        let radius: CGFloat = shape.points.count > 14 ? 1.8 : 2.8
        for (index, point) in shape.points.enumerated() {
            let isHeld = held == .point(index)
            let center = place(point.x, point.y)
            (isHeld ? NSColor.white : NSColor(srgbRed: 0.87, green: 0.96, blue: 1, alpha: 1)).setFill()
            NSBezierPath(ovalIn: NSRect(origin: center, size: .zero).insetBy(dx: isHeld ? -4 : -radius, dy: isHeld ? -4 : -radius)).fill()
        }
    }

    private func drawStroke() {
        guard let stroke = drag?.stroke, let first = stroke.first else { return }
        let line = NSBezierPath()
        line.move(to: place(first.x, first.y))
        for point in stroke.dropFirst() { line.line(to: place(point.x, point.y)) }
        line.lineWidth = 1.6
        line.lineJoinStyle = .round
        NSColor.white.setStroke()
        line.stroke()
    }

    // MARK: Editing

    private func across(_ x: CGFloat) -> Double { Double(min(max((x - plot.minX) / plot.width, 0), 1)) }

    /// A sixteenth when close to one.
    private func snapped(across x: CGFloat) -> Double {
        let value = across(x)
        let near = (value * 16).rounded() / 16
        return abs(near - value) * plot.width < 4 ? near : value
    }

    /// The bottom, middle or top when close to one.
    private func snapped(up y: CGFloat) -> Double {
        let value = height(at: y)
        let near = (value * 2).rounded() / 2
        return abs(near - value) * plot.height < 3.5 ? near : value
    }

    /// What of the shape is at a place, points first.
    func part(at place: NSPoint) -> Part {
        func distance(_ index: Int) -> CGFloat {
            let point = self.place(shape.points[index].x, shape.points[index].y)
            return hypot(point.x - place.x, point.y - place.y)
        }
        if let nearest = shape.points.indices.min(by: { distance($0) < distance($1) }), distance(nearest) < 7 {
            return .point(nearest)
        }
        for index in shape.points.indices.dropLast() where shape.isJump(index) {
            let ends = [shape.points[index], shape.points[index + 1]].map { self.place($0.x, $0.y) }
            if abs(ends[0].x - place.x) < 5, place.y > min(ends[0].y, ends[1].y), place.y < max(ends[0].y, ends[1].y) {
                return .jump(index)
            }
        }
        let line = nearestLine(to: place)
        return line.distance < 5.5 ? .line(line.index) : .ground
    }

    /// The line closest to a place, and where on it that is.
    private func nearestLine(to place: NSPoint) -> (index: Int, x: Double, distance: CGFloat) {
        var nearest = (index: 0, x: 0.0, distance: CGFloat.infinity)
        for (index, (from, to)) in zip(shape.points, shape.points.dropFirst()).enumerated() where !shape.isJump(index) {
            // A bent line in short straight pieces.
            let pieces = from.bend == 0.5 ? 1 : 24
            var start = self.place(from.x, from.y)
            for piece in 1...pieces {
                let x = from.x + (to.x - from.x) * Double(piece) / Double(pieces)
                let end = piece == pieces ? self.place(to.x, to.y) : self.place(x, shape.height(at: x))
                let run = end.x - start.x, rise = end.y - start.y
                let length = run * run + rise * rise
                let along = length > 0 ? min(max(((place.x - start.x) * run + (place.y - start.y) * rise) / length, 0), 1) : 0
                let distance = hypot(start.x + run * along - place.x, start.y + rise * along - place.y)
                if distance < nearest.distance {
                    nearest = (index, from.x + (to.x - from.x) * (Double(piece - 1) + along) / Double(pieces), distance)
                }
                start = end
            }
        }
        return nearest
    }

    /// Goes on with a stroke. It ends where the pointer leaves the plot to a side, whatever it does
    /// out there, and goes on where it comes back.
    private func extendStroke(to place: NSPoint) {
        guard let last = drag?.last else { return }
        drag?.last = place
        func side(_ point: NSPoint) -> CGFloat? { point.x < plot.minX ? plot.minX : point.x > plot.maxX ? plot.maxX : nil }
        let from = side(last), to = side(place)
        for edge in [from, to].compactMap({ $0 }) where from != to {
            let y = last.y + (place.y - last.y) * (edge - last.x) / (place.x - last.x)
            drag?.stroke.append(SIMD2(across(edge), height(at: y)))
        }
        if to == nil { drag?.stroke.append(SIMD2(across(place.x), height(at: place.y))) }
    }

    override func mouseDown(with event: NSEvent) {
        let place = convert(event.locationInWindow, from: nil)
        let part = part(at: place)
        if event.clickCount == 2, case .point(let index) = part {
            if index != added {
                var shape = shape
                shape.removePoint(index)
                commit(shape, turnsOn: !isOn)
            }
            added = nil
            hover(at: place)
            return
        }
        if event.clickCount == 1 { added = nil }
        drag = Drag(part: part, start: place, shape: shape, wasOn: isOn, last: place)
        if part == .ground { drag?.stroke = [SIMD2(across(place.x), height(at: place.y))] }
        cursor(for: part, dragging: true).set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let place = convert(event.locationInWindow, from: nil)
        if !drag.hasMoved {
            guard hypot(place.x - drag.start.x, place.y - drag.start.y) >= 2.5 else { return }
            self.drag?.hasMoved = true
        }
        var shape = drag.shape
        switch drag.part {
        case .ground:
            extendStroke(to: place)
            return
        case .point(let index):
            shape.movePoint(index, to: snapped(across: place.x), snapped(up: place.y))
        case .jump(let index):
            shape.moveJump(index, to: snapped(across: place.x))
        case .line(let index):
            let rise = Double((drag.start.y - place.y) / plot.height)
            shape.bend(index, by: isUpsideDown ? -rise : rise)
        }
        if commit(shape, turnsOn: !drag.wasOn && !drag.hasEdited) { self.drag?.hasEdited = true }
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        var shape = drag.shape
        switch drag.part {
        case .ground where drag.hasMoved:
            shape.draw(drag.stroke)
            commit(shape, turnsOn: !drag.wasOn)
        case .line(let index) where !drag.hasMoved && event.clickCount == 1:
            // At a sixteenth close by on the clicked line, or else where it was clicked.
            let from = shape.points[index].x, to = shape.points[index + 1].x
            var x = snapped(across: drag.start.x)
            let snap = place(x, shape.height(at: x))
            if x <= from || x >= to || hypot(snap.x - drag.start.x, snap.y - drag.start.y) > 7 {
                x = nearestLine(to: drag.start).x
                // Past an end of the line there is no place for one.
                if x <= from || x >= to { x = (from + to) / 2 }
            }
            added = shape.addPoint(at: x)
            commit(shape, turnsOn: !drag.wasOn)
        default:
            break
        }
        hover(at: convert(event.locationInWindow, from: nil))
    }

    /// An edit of a preset becomes a drawn shape; one that changes nothing leaves it alone.
    @discardableResult
    private func commit(_ shape: FXDrawnShape, turnsOn: Bool) -> Bool {
        guard shape != self.shape else { return false }
        drawn(shape, turnsOn)
        return true
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                                         .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) { hover(at: convert(event.locationInWindow, from: nil)) }
    override func cursorUpdate(with event: NSEvent) { hover(at: convert(event.locationInWindow, from: nil)) }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        if drag == nil { NSCursor.arrow.set() }
    }

    private func hover(at place: NSPoint) {
        guard drag == nil else { return }
        guard bounds.contains(place) else {
            hovered = nil
            NSCursor.arrow.set()
            return
        }
        let part = part(at: place)
        hovered = part
        cursor(for: part, dragging: false).set()
    }

    private func cursor(for part: Part, dragging: Bool) -> NSCursor {
        switch part {
        case .point: return dragging ? .closedHand : .openHand
        case .jump: return .resizeLeftRight
        case .line: return .resizeUpDown
        case .ground: return .crosshair
        }
    }
}

/// Random's values, eight periods at a time with the one now lit.
final class FXRandomGraph: FXAutomationGraph {
    static let count = 8
    private let seed: UInt64
    private(set) var period: Int64 = 0

    init(seed: UInt64) {
        self.seed = seed
        super.init(frame: .zero)
        toolTip = "A new value each period"
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(move: FXAutomation.Move, isOn: Bool) {
        guard move != self.move || isOn != self.isOn else { return }
        self.move = move
        self.isOn = isOn
        needsDisplay = true
    }

    /// `position` in periods.
    func showNow(_ position: Double) {
        guard position.isFinite, abs(position) < 9e15 else { return }
        let period = Int64(position.rounded(.down))
        guard period != self.period else { return }
        self.period = period
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        drawGround()
        drawRest()
        let first = period - ((period % Int64(Self.count)) + Int64(Self.count)) % Int64(Self.count)
        dimmed {
            for index in 0..<Self.count {
                let isNow = isOn && first + Int64(index) == period
                let height = FXAutomation.Shape.random.height(phase: 0, period: first + Int64(index), seed: seed)
                let left = place(Double(index) / Double(Self.count), height)
                let rest = place(0, restHeight).y
                let width = plot.width / CGFloat(Self.count) - 2
                NSColor.systemCyan.withAlphaComponent(isNow ? 0.4 : 0.11).setFill()
                NSRect(x: left.x + 1, y: min(left.y, rest), width: width, height: abs(left.y - rest)).fill()
                (isNow ? NSColor.white : .systemCyan).setFill()
                NSRect(x: left.x + 1, y: left.y - 0.8, width: width, height: 1.6).fill()
            }
        }
    }
}

/// The bands of the sound (#131) with their levels: a click picks the one to follow.
final class FXBandPicker: FXAutomationGraph, NSViewToolTipOwner {
    private static let shapes = FXAutomation.Shape.soundShapes
    private static let barWidth: CGFloat = 18
    private static let barTop: CGFloat = 12
    private static let barHeight: CGFloat = 54

    var picked: (FXAutomation.Shape) -> Void = { _ in }
    private(set) var selected: FXAutomation.Shape?
    private(set) var levels: [Float] = [0, 0, 0, 0]
    /// Layers, so a level that changes every frame draws nothing again.
    private let bars = FXBandPicker.shapes.map { _ in CALayer() }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for bar in bars { bar.zPosition = 1 }
    }

    required init?(coder: NSCoder) { fatalError() }

    func rect(of index: Int) -> NSRect {
        let width = (bounds.width - 10) / CGFloat(Self.shapes.count)
        return NSRect(x: 5 + width * CGFloat(index), y: 5, width: width, height: bounds.height - 10).insetBy(dx: 1, dy: 0)
    }

    func show(_ selected: FXAutomation.Shape?, isOn: Bool) {
        guard selected != self.selected || isOn != self.isOn else { return }
        self.selected = selected
        self.isOn = isOn
        needsDisplay = true
        placeBars()
    }

    func showNow(_ levels: [Float]) {
        guard levels != self.levels, levels.count == bars.count else { return }
        self.levels = levels
        placeBars()
    }

    override func layout() {
        super.layout()
        placeBars()
        removeAllToolTips()
        for index in bars.indices { addToolTip(rect(of: index), owner: self, userData: nil) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        switch Self.shapes[band(at: point.x)] {
        case .low: return "Kicks and bass, below 250 Hz"
        case .mid: return "Snares, claps and voices, 250 Hz to 4 kHz"
        case .high: return "Hi-hats and cymbals, above 4 kHz"
        default: return "The whole sound"
        }
    }

    private func isLit(_ index: Int) -> Bool { isOn && Self.shapes[index] == selected }

    private func placeBars() {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            if bar.superlayer == nil { layer.addSublayer(bar) }
            let height = Self.barHeight * CGFloat(min(max(levels[index], 0), 1))
            bar.frame = CGRect(x: rect(of: index).midX - Self.barWidth / 2, y: Self.barTop + Self.barHeight - height,
                               width: Self.barWidth, height: height)
            bar.cornerRadius = min(3, height / 2)
            bar.backgroundColor = (isLit(index) ? NSColor.systemCyan : .white.withAlphaComponent(0.42)).cgColor
        }
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        drawGround()
        for (index, shape) in Self.shapes.enumerated() {
            let rect = rect(of: index)
            let isLit = isLit(index)
            if shape == selected {
                NSColor.systemCyan.withAlphaComponent(isLit ? 0.16 : 0.07).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
            }
            NSColor.white.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: NSRect(x: rect.midX - Self.barWidth / 2, y: Self.barTop, width: Self.barWidth,
                                             height: Self.barHeight), xRadius: 3, yRadius: 3).fill()
            let text = NSAttributedString(string: shape.title, attributes: [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .medium),
                .foregroundColor: isLit ? NSColor(srgbRed: 0.85, green: 0.95, blue: 1, alpha: 1) : .white.withAlphaComponent(0.65),
            ])
            text.draw(at: NSPoint(x: round(rect.midX - text.size().width / 2), y: 70))
        }
    }

    private func band(at x: CGFloat) -> Int { Self.shapes.indices.first { x < rect(of: $0).maxX + 1 } ?? Self.shapes.count - 1 }

    override func mouseDown(with event: NSEvent) {
        picked(Self.shapes[band(at: convert(event.locationInWindow, from: nil).x)])
    }
}
