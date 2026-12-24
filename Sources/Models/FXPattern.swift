import Foundation

/// A switch or a dropdown that changes with the beat (#241), for values a shape
/// (`FXAutomation`) cannot swing: 16 cells for On/Off and checkboxes, or a new option every few
/// beats for dropdowns. Like the shapes it moves from the value set by hand or a mapping, and
/// the render thread finds the current cell for each frame (`FXPatternCurve`).
///
/// - A checkbox is the opposite of its set value in a lit cell.
/// - On/Off runs the effect in lit cells and passes the picture through in dark ones, only while
///   the effect is on: Off always wins.
/// - A dropdown goes on from its set option.
struct FXPattern: Equatable, Sendable {
    enum Order: String, CaseIterable, Sendable {
        /// The options in turn.
        case next
        /// Any other option than the one before.
        case random

        var title: String {
            switch self {
            case .next: return "Next"
            case .random: return "Random"
            }
        }
    }

    enum Kind: Equatable, Sendable {
        /// Which cells are lit: cell n is bit n.
        case cells(UInt16)
        case options(Order)
    }

    static let cellCount = 16
    /// Every other cell: beats 1 and 3 at a step of one beat.
    static let alternating: UInt16 = 0x5555
    /// The lengths of a cell the popover offers, in beats: a quarter, half, one and a bar of four.
    static let stepChoices: [Double] = [0.25, 0.5, 1, 4]

    var isOn: Bool
    /// The length of a cell, in beats.
    var step: Double {
        didSet { step = Self.clampedStep(step) }
    }
    var kind: Kind

    init(_ kind: Kind, step: Double = 1, isOn: Bool = true) {
        self.kind = kind
        self.step = Self.clampedStep(step)
        self.isOn = isOn
    }

    /// The same bounds as a shape's period.
    private static func clampedStep(_ beats: Double) -> Double {
        let range = FXAutomation.everyRange
        return beats.isFinite ? min(max(beats, range.lowerBound), range.upperBound) : 1
    }

    /// The lit cells, or none for a dropdown's.
    var cells: UInt16 {
        get {
            if case .cells(let cells) = kind { return cells }
            return 0
        }
        set { if case .cells = kind { kind = .cells(newValue) } }
    }

    func isLit(_ cell: Int) -> Bool { cells & (1 << UInt16(cell)) != 0 }

    mutating func setLit(_ cell: Int, _ isLit: Bool) {
        guard (0..<Self.cellCount).contains(cell) else { return }
        if isLit { cells |= 1 << UInt16(cell) } else { cells &= ~(1 << UInt16(cell)) }
    }

    /// "Steps · 1", "Next · Bar" or "Random · ½", what a marker shows for a control that moves.
    var shortTitle: String {
        let name = if case .options(let order) = kind { order.title } else { "Steps" }
        return "\(name) · \(FXAutomation.everyTitle(step))"
    }

    /// The index of the popover's step, or of the nearest one for a step it does not offer.
    var stepIndex: Int {
        let choices = Self.stepChoices
        return choices.indices.min { abs(log2(choices[$0] / step)) < abs(log2(choices[$1] / step)) } ?? 2
    }

    /// The cell `beats` into the BPM Clock's count is in, counted from the clock's first beat.
    static func cell(atBeats beats: Double, step: Double) -> Int64 {
        let position = (beats / step).rounded(.down)
        return position.isFinite ? Int64(min(max(position, -9e18), 9e18)) : 0
    }

    /// The lit or dark cell playing `beats` in, 0..<16. At a step of one beat, the BPM Clock
    /// window lights the same one.
    static func cellIndex(atBeats beats: Double, step: Double) -> Int {
        Int(cell(atBeats: beats, step: step) & Int64(cellCount - 1))
    }
}

extension FXPattern: Codable {
    private enum CodingKeys: String, CodingKey { case on, step, cells, order }

    /// Needs the cells, 16 of "0" and "1" from the first, or the order. One this build does not
    /// know fails, so the record is kept as read. A missing On and step take their defaults.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind: Kind
        if let text = try container.decodeIfPresent(String.self, forKey: .cells) {
            guard text.utf8.count == Self.cellCount, text.allSatisfy({ $0 == "0" || $0 == "1" }) else {
                throw DecodingError.dataCorruptedError(forKey: .cells, in: container, debugDescription: "Bad cells")
            }
            kind = .cells(text.enumerated().reduce(0) { $1.element == "1" ? $0 | 1 << UInt16($1.offset) : $0 })
        } else {
            guard let order = Order(rawValue: try container.decode(String.self, forKey: .order)) else {
                throw DecodingError.dataCorruptedError(forKey: .order, in: container, debugDescription: "Unknown order")
            }
            kind = .options(order)
        }
        let step = try container.decodeIfPresent(Double.self, forKey: .step) ?? 1
        guard step.isFinite, step > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .step, in: container, debugDescription: "Bad step")
        }
        self.init(kind, step: step, isOn: try container.decodeIfPresent(Bool.self, forKey: .on) ?? true)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isOn, forKey: .on)
        try container.encode(step, forKey: .step)
        switch kind {
        case .cells:
            try container.encode(String((0..<Self.cellCount).map { isLit($0) ? "1" : "0" }), forKey: .cells)
        case .options(let order):
            try container.encode(order.rawValue, forKey: .order)
        }
    }
}

/// One control's pattern resolved against its set value, as the render thread and the Effects
/// window use it.
struct FXPatternCurve: Equatable, Sendable {
    let kind: FXPattern.Kind
    let step: Double
    /// The value set by hand or a mapping: 0 or 1, or an option's index.
    let base: Int
    /// 2 for a switch, or how many options the dropdown has.
    let count: Int
    /// The beats at which a dropdown's set option shows: when it was last picked.
    let start: Double
    /// Tells controls' Random options apart.
    let seed: UInt64

    init(_ pattern: FXPattern, base: Int, count: Int, start: Double = 0, seed: UInt64 = 0) {
        kind = pattern.kind
        step = pattern.step
        self.base = base
        self.count = max(1, count)
        self.start = start
        self.seed = seed
    }

    /// Whether the cell playing `beats` in is lit.
    func isLit(atBeats beats: Double) -> Bool {
        guard case .cells(let cells) = kind else { return false }
        return cells & (1 << UInt16(FXPattern.cellIndex(atBeats: beats, step: step))) != 0
    }

    /// A checkbox's 0 or 1, or a dropdown's option index, `beats` into the BPM Clock's count.
    func value(atBeats beats: Double) -> Float {
        switch kind {
        case .cells:
            return isLit(atBeats: beats) == (base == 0) ? 1 : 0
        case .options(let order):
            let cell = FXPattern.cell(atBeats: beats, step: step)
            let first = FXPattern.cell(atBeats: start, step: step)
            return Float(wrapped(Int64(base) + Int64(offset(cell, order)) - Int64(offset(first, order))))
        }
    }

    /// Lit cells in a row.
    struct LitRun: Equatable {
        /// The first one, counted from the clock's first beat (`FXPattern.cell`).
        let first: Int64
        /// The beats since it lit.
        let beats: Double

        /// Whether a frame drawn in the run that started at `earlier` belongs to this one: the
        /// same run, or the same cells of an earlier pass that a loop took the clock back to.
        func goesOn(from earlier: Int64) -> Bool {
            first <= earlier && (earlier &- first) % Int64(FXPattern.cellCount) == 0
        }
    }

    /// The run of lit cells `beats` is in, in a lit cell. All cells lit never start, so they are
    /// not a pattern to the chain (`FXInstance.gateCurve`).
    func litRun(atBeats beats: Double) -> LitRun {
        guard case .cells(let cells) = kind, beats.isFinite else { return LitRun(first: 0, beats: 0) }
        var first = FXPattern.cell(atBeats: beats, step: step)
        for _ in 1..<FXPattern.cellCount {
            guard cells & (1 << UInt16((first &- 1) & Int64(FXPattern.cellCount - 1))) != 0 else { break }
            first &-= 1
        }
        return LitRun(first: first, beats: beats - Double(first) * step)
    }

    /// The one value it holds, when its cells are all alike: it moves nothing.
    var fixedValue: Float? {
        let values = values
        return values.count == 1 ? values[0] : nil
    }

    /// Every value it moves through.
    var values: [Float] {
        switch kind {
        case .cells(let cells):
            var values: [Float] = []
            if cells != .max { values.append(base == 0 ? 0 : 1) }
            if cells != 0 { values.append(base == 0 ? 1 : 0) }
            return values
        case .options:
            return (0..<count).map(Float.init)
        }
    }

    private func wrapped(_ index: Int64) -> Int {
        let remainder = Int(index % Int64(count))
        return remainder < 0 ? remainder + count : remainder
    }

    /// The option at a cell, before it is lined up with the set one, 0..<count. Random draws
    /// even cells freely and odd ones from what neither neighbor shows, so no option follows
    /// itself and any cell is worked out alone. Two options can only take turns.
    private func offset(_ cell: Int64, _ order: FXPattern.Order) -> Int {
        guard order == .random, count > 2 else { return wrapped(cell) }
        func draw(_ cell: Int64, _ count: Int) -> Int {
            Int(FXAutomation.Shape.randomBits(UInt64(bitPattern: cell), seed: seed) % UInt64(count))
        }
        guard cell & 1 != 0 else { return draw(cell, count) }
        let before = draw(cell &- 1, count), after = draw(cell &+ 1, count)
        var left = draw(cell, before == after ? count - 1 : count - 2)
        for option in 0..<count where option != before && option != after {
            if left == 0 { return option }
            left -= 1
        }
        return wrapped(Int64(before) + 1)
    }
}

extension FXDefinition {
    /// How many values a pattern moves the control through: 2 for On/Off and a checkbox, the
    /// options of a dropdown. Nil for a control patterns do not move.
    func patternCount(_ control: FXControl) -> Int? {
        switch control {
        case .on:
            return 2
        case .parameter(let id):
            guard let parameter = parameters.first(where: { $0.id == id }), parameter.automatable else { return nil }
            switch parameter.kind {
            case .toggle: return 2
            case .dropdown(let options, _): return options.count
            case .slider, .color, .point, .text, .time, .font, .page, .pageSize, .css: return nil
            }
        case .mix, .axis:
            return nil
        }
    }

    /// The pattern a control starts with: every other cell a beat long, or the next option
    /// every bar. Nil for a control patterns do not move.
    func defaultPattern(_ control: FXControl) -> FXPattern? {
        guard patternCount(control) != nil else { return nil }
        if case .parameter(let id) = control, case .dropdown = parameters.first(where: { $0.id == id })?.kind {
            return FXPattern(.options(.next), step: 4)
        }
        return FXPattern(.cells(FXPattern.alternating))
    }

    /// Whether the control takes this pattern: cells for a switch, an order for a dropdown.
    func canRun(_ pattern: FXPattern, on control: FXControl) -> Bool {
        switch (defaultPattern(control)?.kind, pattern.kind) {
        case (.cells, .cells), (.options, .options): return true
        default: return false
        }
    }
}

extension FXInstance {
    /// The checkbox's or dropdown's pattern resolved against its set value; nil when it has
    /// none, or it is off. On/Off's is `gateCurve`.
    func patternCurve(for control: FXControl) -> FXPatternCurve? {
        guard control != .on, let pattern = patterns[control], pattern.isOn, let base = value(of: control),
              let count = definition.patternCount(control) else { return nil }
        return FXPatternCurve(pattern, base: Int(base), count: count, start: patternStarts[control] ?? 0,
                              seed: FXAutomationCurve.seed(for: control))
    }

    /// A dropdown's set option shows now, `beats` into the BPM Clock's count, and its pattern goes
    /// on from there. A switch's cells stay where the clock has them.
    mutating func startPattern(_ control: FXControl, atBeats beats: Double) {
        if case .options = patterns[control]?.kind { patternStarts[control] = beats }
    }

    /// On/Off's pattern: the effect runs in its lit cells while it is on. Nil when it has none,
    /// it is off or every cell is lit, which is the effect simply being on.
    var gateCurve: FXPatternCurve? {
        guard let pattern = patterns[.on], pattern.isOn, pattern.cells != .max else { return nil }
        return FXPatternCurve(pattern, base: 1, count: 2)
    }
}
