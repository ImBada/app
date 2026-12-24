import Foundation

/// A control that moves on its own with the beat (#130): a shape repeated every few beats of
/// the BPM Clock, around or up from the value set by hand or a mapping. Or with the sound (#131):
/// up from that value as far as a band of the music is loud, falling back after each hit. The
/// render thread works out the value for each frame from the clock or the track
/// (`FXAutomationCurve`); nothing is sent per frame.
///
/// Off keeps the shape, period, fall and depth, so turning it on again brings them back, and so
/// does a change between a beat shape and a band.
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
        /// A new value each period.
        case random
        /// As high as a band of the sound is loud (`AudioBand`).
        case low, mid, high, all

        /// The shapes that repeat with the beat, in the popover's order.
        static let beatShapes: [Shape] = [.pulse, .wave, .ramp, .gate, .random]
        /// The ones that follow the sound.
        static let soundShapes: [Shape] = [.low, .mid, .high, .all]

        /// The band of the sound it follows; nil for a shape that repeats with the beat.
        var band: AudioBand? {
            switch self {
            case .pulse, .wave, .ramp, .gate, .random: return nil
            case .low: return .low
            case .mid: return .mid
            case .high: return .high
            case .all: return .all
            }
        }

        var title: String {
            switch self {
            case .pulse: return "Pulse"
            case .wave: return "Wave"
            case .ramp: return "Ramp"
            case .gate: return "Gate"
            case .random: return "Random"
            case .low: return "Low"
            case .mid: return "Mid"
            case .high: return "High"
            case .all: return "All"
            }
        }

        /// Pulse, Ramp and the sound rise from the set value; the others swing around it.
        var isUpward: Bool { self == .pulse || self == .ramp || band != nil }

        /// How far into its swing the shape is, `phase` (0..<1) into period number `period`:
        /// 0...1 for upward shapes, −1...1 for the others. A band of the sound has no periods and
        /// rests here at 0.
        func level(phase: Double, period: Int64, seed: UInt64) -> Float {
            switch self {
            case .pulse:
                let rest = 1 - phase
                return Float(rest * rest * rest)
            case .wave:
                return Float(cos(2 * Double.pi * phase))
            case .ramp:
                return Float(phase)
            case .gate:
                return phase < 0.5 ? 1 : -1
            case .random:
                let bits = Self.randomBits(UInt64(bitPattern: period), seed: seed)
                return Float(Double(bits >> 11) / Double(1 << 53)) * 2 - 1
            case .low, .mid, .high, .all:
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

    /// The periods the popover offers, in beats: half a beat, one, two, a bar of four and four bars.
    static let everyChoices: [Double] = [0.5, 1, 2, 4, 16]
    /// Periods a record may hold, in beats: a later build may offer more.
    static let everyRange: ClosedRange<Double> = 1.0 / 64...256

    var isOn: Bool
    var shape: Shape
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

    init(shape: Shape, every: Double = 1, fall: AudioFall = .medium, depth: Float = 0.5, isOn: Bool = true) {
        self.isOn = isOn
        self.shape = shape
        self.every = Self.clampedEvery(every)
        self.fall = fall
        self.depth = Self.clampedDepth(depth)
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
    private enum CodingKeys: String, CodingKey { case on, shape, every, fall, depth }

    /// The shape is required, and one this build does not know fails, so the record is kept as
    /// read; so does an unknown fall. Missing On, period, fall and depth take their defaults.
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
                  isOn: try container.decodeIfPresent(Bool.self, forKey: .on) ?? true)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isOn, forKey: .on)
        try container.encode(shape.rawValue, forKey: .shape)
        try container.encode(every, forKey: .every)
        // Only when it says something, so a beat automation is written as before.
        if shape.band != nil || fall != .medium { try container.encode(fall.rawValue, forKey: .fall) }
        try container.encode(depth, forKey: .depth)
    }
}

/// One control's automation resolved against its range and set value, as the render thread and
/// the Effects window use it.
struct FXAutomationCurve: Equatable, Sendable {
    let shape: FXAutomation.Shape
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
        let level: Float
        if let band = shape.band {
            level = sound?.level(band, fall: fall) ?? 0
        } else {
            let position = beats / every
            guard position.isFinite else { return base }
            let period = position.rounded(.down)
            level = shape.level(phase: position - period, period: Int64(max(min(period, 9e18), -9e18)), seed: seed)
        }
        let value = base + (shape.isUpward ? level * span : level * span / 2)
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        return whole ? clamped.rounded() : clamped
    }

    /// The values it moves through: up from the set value for Pulse, Ramp and the sound, around
    /// it for the others, within the range.
    var band: ClosedRange<Float> {
        let low = shape.isUpward ? base : base - span / 2
        let high = shape.isUpward ? base + span : base + span / 2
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
