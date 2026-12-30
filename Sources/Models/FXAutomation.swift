import Foundation

/// A control that moves on its own with the beat (#130): a shape repeated every few beats of
/// the BPM Clock, one of the presets or drawn by hand, around, up or down from the value set by
/// hand or a mapping. Or with the sound (#131): as far as a band of the music is loud, falling
/// back after each hit. The
/// render thread works out the value for each frame from the clock or the track
/// (`FXAutomationCurve`); nothing is sent per frame.
///
/// Off keeps the shape, period, fall and depth, so turning it on again brings them back, and so
/// does a change between a beat shape and a band. Random and the bands also keep the LFO's shape.
struct FXAutomation: Equatable, Sendable {
    enum Shape: String, CaseIterable, Sendable {
        /// Jumps up on the beat and falls back over the period.
        case pulse
        /// A cosine: highest on the beat.
        case wave
        /// Rises over the period and drops back on the next beat.
        case ramp
        /// High for the first half of the period, low for the second.
        case gate
        /// Drawn by hand (`FXAutomation.drawing`).
        case drawn
        /// A new value each period.
        case random
        /// As high as a band of the sound is loud (`AudioBand`).
        case low, mid, high, all

        /// The LFO's presets, in the popover's order.
        static let presets: [Shape] = [.pulse, .wave, .ramp, .gate]
        /// The ones that follow the sound.
        static let soundShapes: [Shape] = [.low, .mid, .high, .all]

        /// The band of the sound it follows; nil for a shape that repeats with the beat.
        var band: AudioBand? {
            switch self {
            case .pulse, .wave, .ramp, .gate, .drawn, .random: return nil
            case .low: return .low
            case .mid: return .mid
            case .high: return .high
            case .all: return .all
            }
        }

        /// A preset or the drawn shape: the same every period.
        var isLFO: Bool { self == .drawn || Self.presets.contains(self) }

        var title: String {
            switch self {
            case .pulse: return "Pulse"
            case .wave: return "Wave"
            case .ramp: return "Ramp"
            case .gate: return "Gate"
            case .drawn: return "Custom"
            case .random: return "Random"
            case .low: return "Low"
            case .mid: return "Mid"
            case .high: return "High"
            case .all: return "All"
            }
        }

        /// Where it moves from the set value on its own: Pulse, Ramp and the sound rise from it, the
        /// others swing around it.
        var move: Move {
            switch self {
            case .pulse, .ramp, .drawn, .low, .mid, .high, .all: return .up
            case .wave, .gate, .random: return .around
            }
        }

        /// How high in its swing the shape is, 0...1, `phase` (0..<1) into period number `period`.
        /// A band of the sound has no periods and rests here at 0, and so does a drawn shape, whose
        /// height is in its drawing.
        func height(phase: Double, period: Int64, seed: UInt64) -> Double {
            switch self {
            case .pulse:
                let rest = 1 - phase
                return rest * rest * rest
            case .wave:
                return (cos(2 * Double.pi * phase) + 1) / 2
            case .ramp:
                return phase
            case .gate:
                return phase < 0.5 ? 1 : 0
            case .random:
                let bits = Self.randomBits(UInt64(bitPattern: period), seed: seed)
                return Double(bits >> 11) / Double(1 << 53)
            case .drawn, .low, .mid, .high, .all:
                return 0
            }
        }

        /// The same numbers on every chain and in the Effects window.
        static func randomBits(_ index: UInt64, seed: UInt64) -> UInt64 {
            mix(index &+ seed &* 0x9E37_79B9_7F4A_7C15)
        }

        /// SplitMix64's finalizer.
        private static func mix(_ value: UInt64) -> UInt64 {
            var z = value &+ 0x9E37_79B9_7F4A_7C15
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Where a control moves from its set value.
    enum Move: String, CaseIterable, Codable, Sendable {
        case up, around, down

        /// How far from the set value a shape is at a height of 0...1, in depths.
        func offset(_ height: Float) -> Float {
            switch self {
            case .up: return height
            case .around: return height - 0.5
            case .down: return height - 1
            }
        }
    }

    /// The periods the popover offers, in beats: half a beat, one, two, a bar of four and four bars.
    static let everyChoices: [Double] = [0.5, 1, 2, 4, 16]
    /// Periods a record may hold, in beats: a later build may offer more.
    static let everyRange: ClosedRange<Double> = 1.0 / 64...256

    var isOn: Bool
    var shape: Shape {
        didSet { keepLFO() }
    }
    /// The LFO's shape: `shape`, or the last one before Random or a band.
    private(set) var lfo: Shape
    /// The shape drawn by hand, while the LFO's is.
    private(set) var drawing: FXDrawnShape?
    /// The controls whose automations have the same one share the drawn shape
    /// (`FXMappingEngine.show(_:on:)`). Nil for a shape of its own.
    private(set) var link: UUID?
    /// Where it moves, when set by hand: then for every shape. Nil leaves it to the shape.
    var ownMove: Move?
    /// The period, in beats.
    var every: Double {
        didSet { every = Self.clampedEvery(every) }
    }
    /// How fast a band of the sound falls back after a hit.
    var fall: AudioFall
    /// How much of the control's range it moves through, 0...1.
    var depth: Float {
        didSet { depth = Self.clampedDepth(depth) }
    }

    init(shape: Shape, every: Double = 1, fall: AudioFall = .medium, depth: Float = 0.5, isOn: Bool = true,
         move: Move? = nil) {
        self.isOn = isOn
        self.shape = shape
        lfo = .pulse
        ownMove = move
        self.every = Self.clampedEvery(every)
        self.fall = fall
        self.depth = Self.clampedDepth(depth)
        keepLFO()
    }

    init(drawing: FXDrawnShape, every: Double = 1, depth: Float = 0.5, move: Move? = nil) {
        self.init(shape: .pulse, every: every, depth: depth, move: move)
        draw(drawing)
    }

    /// Makes a drawn shape the LFO's, and the automation's.
    mutating func draw(_ drawing: FXDrawnShape) {
        self.drawing = drawing
        shape = .drawn
    }

    /// The same with a shape that others have too.
    mutating func draw(_ drawing: FXDrawnShape, link: UUID) {
        draw(drawing)
        self.link = link
    }

    /// Lets others share the drawn shape.
    mutating func share(_ link: UUID) {
        if drawing != nil { self.link = link }
    }

    /// Takes the shape the others have now, whatever moves the control.
    mutating func follow(_ drawing: FXDrawnShape) {
        if self.drawing != nil { self.drawing = drawing }
    }

    /// Keeps the shape, for itself.
    mutating func unlink() { link = nil }

    var unlinked: FXAutomation {
        var copy = self
        copy.unlink()
        return copy
    }

    /// `lfo` follows the shape, and a preset takes a drawn shape's place.
    private mutating func keepLFO() {
        if shape.isLFO { lfo = shape }
        drawing = lfo == .drawn ? drawing ?? FXDrawnShape(.pulse) : nil
        if drawing == nil { link = nil }
    }

    /// The LFO's shape as points, to draw on from.
    var lfoPoints: FXDrawnShape { drawing ?? FXDrawnShape(lfo) }

    /// Where the shape moves on its own.
    private var shapeMove: Move { shape == .drawn ? drawing?.move ?? shape.move : shape.move }

    /// Where it moves. Setting what the shape does anyway leaves it to the shape again.
    var move: Move {
        get { ownMove ?? shapeMove }
        set { ownMove = newValue == shapeMove ? nil : newValue }
    }

    static func clampedEvery(_ beats: Double) -> Double {
        beats.isFinite ? min(max(beats, everyRange.lowerBound), everyRange.upperBound) : 1
    }

    private static func clampedDepth(_ depth: Float) -> Float {
        depth.isFinite ? min(max(depth, 0), 1) : 0
    }

    /// "⅛", "½", "1", "Bar" or "4 Bars"; other periods in beats or bars.
    static func everyTitle(_ beats: Double) -> String {
        switch beats {
        case 0.5: return "½"
        case 0.25: return "¼"
        case 0.125: return "⅛"
        case 4: return "Bar"
        default:
            if beats > 4, beats.truncatingRemainder(dividingBy: 4) == 0 { return "\(Int(beats / 4)) Bars" }
            if beats == beats.rounded() { return "\(Int(beats))" }
            return String(format: "%g", beats)
        }
    }

    /// "Pulse · 1" or "♪ Low", what a marker shows for a control that moves.
    var shortTitle: String {
        shape.band == nil ? "\(shape.title) · \(Self.everyTitle(every))" : "♪ \(shape.title)"
    }

    /// The index of the popover's period, or of the nearest one for a period it does not offer.
    var everyIndex: Int {
        Self.everyChoices.indices.min { abs(log2(Self.everyChoices[$0] / every)) < abs(log2(Self.everyChoices[$1] / every)) } ?? 1
    }
}

extension FXAutomation: Codable {
    private enum CodingKeys: String, CodingKey { case on, shape, every, fall, depth, move, lfo, drawing, link }

    /// The shape is required, and one this build does not know fails, so the record is kept as
    /// read; so does an unknown fall, direction, drawing or link. Missing On, period, fall and depth take
    /// their defaults.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .shape)
        guard let shape = Shape(rawValue: name) else {
            throw DecodingError.dataCorruptedError(forKey: .shape, in: container, debugDescription: "Unknown shape")
        }
        let every = try container.decodeIfPresent(Double.self, forKey: .every) ?? 1
        let depth = try container.decodeIfPresent(Float.self, forKey: .depth) ?? 0.5
        guard every.isFinite, every > 0, depth.isFinite else {
            throw DecodingError.dataCorruptedError(forKey: .every, in: container, debugDescription: "Bad period or depth")
        }
        var fall = AudioFall.medium
        if let name = try container.decodeIfPresent(String.self, forKey: .fall) {
            guard let known = AudioFall(rawValue: name) else {
                throw DecodingError.dataCorruptedError(forKey: .fall, in: container, debugDescription: "Unknown fall")
            }
            fall = known
        }
        self.init(shape: shape, every: every, fall: fall, depth: depth,
                  isOn: try container.decodeIfPresent(Bool.self, forKey: .on) ?? true,
                  move: try container.decodeIfPresent(Move.self, forKey: .move))
        guard !Shape.presets.contains(shape) else { return }
        if let drawing = try container.decodeIfPresent(FXDrawnShape.self, forKey: .drawing) {
            self.drawing = drawing
            lfo = .drawn
            link = try container.decodeIfPresent(UUID.self, forKey: .link)
        } else if shape == .drawn {
            throw DecodingError.dataCorruptedError(forKey: .drawing, in: container, debugDescription: "No drawing")
        } else if let name = try container.decodeIfPresent(String.self, forKey: .lfo) {
            guard let known = Shape(rawValue: name), Shape.presets.contains(known) else {
                throw DecodingError.dataCorruptedError(forKey: .lfo, in: container, debugDescription: "Unknown LFO")
            }
            lfo = known
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isOn, forKey: .on)
        try container.encode(shape.rawValue, forKey: .shape)
        try container.encode(every, forKey: .every)
        // Only when it says something, so a beat automation is written as before.
        if shape.band != nil || fall != .medium { try container.encode(fall.rawValue, forKey: .fall) }
        try container.encode(depth, forKey: .depth)
        // The same for these.
        try container.encodeIfPresent(ownMove, forKey: .move)
        try container.encodeIfPresent(drawing, forKey: .drawing)
        try container.encodeIfPresent(link, forKey: .link)
        if !shape.isLFO, drawing == nil, lfo != .pulse { try container.encode(lfo.rawValue, forKey: .lfo) }
    }
}

/// One control's automation resolved against its range and set value, as the render thread and
/// the Effects window use it.
struct FXAutomationCurve: Equatable, Sendable {
    let shape: FXAutomation.Shape
    /// The drawn shape, when that is the one.
    let drawing: FXDrawnShape?
    let move: FXAutomation.Move
    let every: Double
    let fall: AudioFall
    /// The value set by hand or a mapping.
    let base: Float
    /// Depth × the range's width.
    let span: Float
    let range: ClosedRange<Float>
    /// Whole-number sliders move in whole steps.
    let whole: Bool
    /// Tells controls' Random numbers apart.
    let seed: UInt64

    init(_ automation: FXAutomation, base: Float, range: ClosedRange<Float>, whole: Bool, seed: UInt64) {
        shape = automation.shape
        drawing = automation.shape == .drawn ? automation.drawing : nil
        move = automation.move
        every = automation.every
        fall = automation.fall
        self.base = base
        span = automation.depth * (range.upperBound - range.lowerBound)
        self.range = range
        self.whole = whole
        self.seed = seed
    }

    /// The value `beats` into the BPM Clock's count, or for a band of the sound at `sound`; nil
    /// when nothing is heard.
    func value(atBeats beats: Double, sound: AudioReading? = nil) -> Float {
        let offset: Float
        if let band = shape.band {
            let level = sound?.level(band, fall: fall) ?? 0
            // Down, silence rests at the set value and a hit goes down from it.
            offset = move == .down ? -level : move.offset(level)
        } else {
            let position = beats / every
            guard position.isFinite else { return base }
            let period = position.rounded(.down)
            offset = move.offset(Float(drawing?.height(at: position - period)
                ?? shape.height(phase: position - period, period: Int64(max(min(period, 9e18), -9e18)), seed: seed)))
        }
        let value = base + offset * span
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        return whole ? clamped.rounded() : clamped
    }

    /// The values it moves through, within the range.
    var band: ClosedRange<Float> {
        let heights = drawing?.heights ?? 0...1
        let low = base + move.offset(Float(heights.lowerBound)) * span
        let high = base + move.offset(Float(heights.upperBound)) * span
        func clamp(_ v: Float) -> Float { min(max(v, range.lowerBound), range.upperBound) }
        return clamp(low)...clamp(high)
    }

    /// A seed for a control's Random numbers that stays the same across launches: FNV-1a of its
    /// path ("radius", "position/x", "mix").
    static func seed(for control: FXControl) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in control.path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }
}

extension FXParameter {
    /// Whether a beat automation can move it: sliders and points, unless their value shapes
    /// stored frames (`FXFrameHistory`), which the chain sets up for one value.
    var isAutomatable: Bool {
        guard automatable else { return false }
        switch kind {
        case .slider, .point: return true
        case .toggle, .dropdown, .color, .text, .time, .font, .page, .pageSize, .css: return false
        }
    }
}

extension FXDefinition {
    /// Mix, sliders and each axis of a point. Not colors; On/Off, checkboxes and dropdowns take
    /// a pattern instead (`patternCount(_:)`).
    func canAutomate(_ control: FXControl) -> Bool {
        switch control {
        case .on: return false
        case .mix: return true
        case .parameter(let id):
            guard let parameter = parameters.first(where: { $0.id == id }), case .slider = parameter.kind else {
                return false
            }
            return parameter.isAutomatable
        case .axis(let id, _):
            guard let parameter = parameters.first(where: { $0.id == id }), case .point = parameter.kind else {
                return false
            }
            return parameter.isAutomatable
        }
    }
}

extension FXInstance {
    /// One of its controls is set to move with the sound (#131).
    var listensForSound: Bool {
        automations.contains { $0.value.isOn && $0.value.shape.band != nil && definition.canAutomate($0.key) }
    }

    /// The control's automation resolved against its current value and range; nil when it has
    /// none, it is off or the control cannot move.
    func automationCurve(for control: FXControl) -> FXAutomationCurve? {
        guard let automation = automations[control], automation.isOn, definition.canAutomate(control) else {
            return nil
        }
        let seed = FXAutomationCurve.seed(for: control)
        switch control {
        case .on:
            return nil
        case .mix:
            return FXAutomationCurve(automation, base: mix, range: 0...1, whole: false, seed: seed)
        case .parameter(let id):
            guard let parameter = definition.parameters.first(where: { $0.id == id }),
                  case .slider(let range, _) = parameter.kind else { return nil }
            return FXAutomationCurve(automation, base: parameter.uniform(parameters[id]).x, range: range,
                                     whole: parameter.format.isWhole, seed: seed)
        case .axis(let id, let axis):
            guard let parameter = definition.parameters.first(where: { $0.id == id }) else { return nil }
            let point = parameter.uniform(parameters[id])
            return FXAutomationCurve(automation, base: axis == .x ? point.x : point.y, range: 0...1, whole: false,
                                     seed: seed)
        }
    }
}

extension FXInstance {
    /// Its automations and patterns that are on, as a step runs them: parameters in definition
    /// order, each axis of a point, then Mix. On/Off's pattern is the step's gate instead.
    var stepAutomations: [FXChain.Step.Automation] {
        guard !automations.isEmpty || !patterns.isEmpty else { return [] }
        var steps: [FXChain.Step.Automation] = []
        for (index, parameter) in definition.parameters.enumerated() {
            switch parameter.kind {
            case .slider:
                if let curve = automationCurve(for: .parameter(parameter.id)) {
                    steps.append(.init(slot: index, component: 0, motion: .curve(curve)))
                }
            case .point:
                for (component, axis) in FXAxis.allCases.enumerated() {
                    if let curve = automationCurve(for: .axis(parameter.id, axis)) {
                        steps.append(.init(slot: index, component: component, motion: .curve(curve)))
                    }
                }
            case .toggle, .dropdown:
                if let curve = patternCurve(for: .parameter(parameter.id)) {
                    steps.append(.init(slot: index, component: 0, motion: .pattern(curve)))
                }
            case .color, .text, .time, .font, .page, .pageSize, .css:
                continue
            }
        }
        if let curve = automationCurve(for: .mix) {
            steps.append(.init(slot: nil, component: 0, motion: .curve(curve)))
        }
        return steps
    }
}
