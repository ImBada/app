import Foundation

/// A chain that effect mappings reach: a deck's (1–4), a mini deck's (by its number,
/// `MiniDeckNumbers`) or Master's.
enum FXScope: Hashable, Sendable {
    case deck(Int)
    case master

    static let all: [FXScope] = (1...4).map(FXScope.deck) + MiniDeckNumbers.all.map(FXScope.deck) + [.master]

    /// "deck1"…"deck4", "mini1"…"mini8" or "master", in fixed OSC addresses and in storage.
    var path: String {
        switch self {
        case .deck(let number):
            return MiniDeckNumbers.isMini(number) ? "mini\(MiniDeckNumbers.index(of: number))" : "deck\(number)"
        case .master: return "master"
        }
    }

    init?<S: StringProtocol>(path: S) {
        if path == "master" {
            self = .master
        } else if path.count == 5, path.hasPrefix("deck"), let number = Int(path.dropFirst(4)), (1...4).contains(number) {
            self = .deck(number)
        } else if path.count == 5, path.hasPrefix("mini"), let index = Int(path.dropFirst(4)),
                  (1...MiniDeckNumbers.count).contains(index) {
            self = .deck(MiniDeckNumbers.first + index - 1)
        } else {
            return nil
        }
    }

    /// "Deck 1", "Mini 1" or "Master".
    var title: String {
        switch self {
        case .deck(let number): return MiniDeckNumbers.title(for: number)
        case .master: return "Master"
        }
    }

    /// Decks, then mini decks, then Master.
    var order: Int {
        switch self {
        case .deck(let number): return number
        case .master: return Int.max
        }
    }
}

enum FXAxis: String, Sendable, CaseIterable {
    case x, y
}

/// One mappable control of an effect. Point parameters map each axis on its own.
enum FXControl: Hashable, Sendable {
    case on
    case mix
    case parameter(String)
    case axis(String, FXAxis)

    /// "on", "mix", "radius" or "position/x": the end of the fixed OSC address.
    /// Parameter IDs are never "on" or "mix" (FXMappingModelTests).
    var path: String {
        switch self {
        case .on: return "on"
        case .mix: return "mix"
        case .parameter(let id): return id
        case .axis(let id, let axis): return "\(id)/\(axis.rawValue)"
        }
    }

    init?<S: StringProtocol>(path: S) {
        switch path {
        case "on": self = .on
        case "mix": self = .mix
        default:
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 1, !parts[0].isEmpty {
                self = .parameter(String(parts[0]))
            } else if parts.count == 2, !parts[0].isEmpty, let axis = FXAxis(rawValue: String(parts[1])) {
                self = .axis(String(parts[0]), axis)
            } else {
                return nil
            }
        }
    }
}

/// How a control takes input. Colors are not mappable.
enum FXControlRole: Equatable, Sendable {
    /// Faders and knobs: 0–1 spans the range. Whole-number sliders round.
    case range(ClosedRange<Float>, whole: Bool)
    /// On/Off and checkboxes. Buttons toggle or hold (`FXSwitchMode`).
    case onOff
    /// Dropdowns. Notes and keys step to the next option; CC and OSC values
    /// pick by position, or step in `FXChoiceMode.step`.
    case choice([String])
}

/// How CC and OSC values drive a dropdown. Notes and keys always step.
enum FXChoiceMode: String, Codable, CaseIterable, Sendable {
    /// The value picks the option at that position: a knob or a fader
    /// shares its travel among the options.
    case position
    /// A value above 0 is a press that steps to the next option, and 0 its
    /// release: a pad that sends CC 127/0, or an OSC push button.
    case step

    var title: String {
        switch self {
        case .position: return "Position"
        case .step: return "Step"
        }
    }
}

/// How a button drives On/Off or a checkbox.
enum FXSwitchMode: String, Codable, CaseIterable, Sendable {
    /// Each press flips the state.
    case toggle
    /// Piano: on while held. Release restores the state from before the press,
    /// so holding an effect that was already on leaves it on.
    case hold

    var title: String {
        switch self {
        case .toggle: return "Toggle"
        case .hold: return "Hold"
        }
    }
}

/// A control of the n-th effect of one kind in a chain. Mappings find their
/// effect by kind and number, not by instance ID, because loading a preset
/// creates new IDs. Reordering a chain keeps a lone Blur mapped. Swapping two
/// Blurs swaps which one "Blur" and "Blur 2" mean, by design: the number
/// follows the row titles in the Effects window, top to bottom. Only a Hold
/// release goes by instance: it restores the effect its press turned on,
/// wherever that is by then (`FXMappingEngine`).
///
/// Mappings to other things, such as loading a preset (#123), get their own
/// stored record. This build keeps records it cannot read (`MIDIMappingStore`).
struct FXMappingTarget: Hashable, Comparable, Sendable {
    var scope: FXScope
    var kindID: String
    /// 1 for the chain's first effect of this kind, 2 for "Blur 2", and so on.
    var number: Int
    var control: FXControl

    var definition: FXDefinition? { FXDefinition.byID[kindID] }

    /// Nil for colors, and for effects and controls this build does not have.
    var role: FXControlRole? {
        guard number >= 1, let definition else { return nil }
        switch control {
        case .on:
            return .onOff
        case .mix:
            return .range(0...1, whole: false)
        case .parameter(let id):
            guard let parameter = definition.parameters.first(where: { $0.id == id }) else { return nil }
            switch parameter.kind {
            case .slider(let range, _): return .range(range, whole: parameter.format.isWhole)
            case .toggle: return .onOff
            case .dropdown(let options, _): return .choice(options)
            case .color, .point, .text, .time, .font, .page, .pageSize, .css: return nil
            }
        case .axis(let id, _):
            guard case .point = definition.parameters.first(where: { $0.id == id })?.kind else { return nil }
            return .range(0...1, whole: false)
        }
    }

    /// "Blur" or "Blur 2", as the Effects window titles the row.
    var effectTitle: String {
        Self.effectTitle(definition?.displayName ?? kindID, number: number)
    }

    static func effectTitle(_ name: String, number: Int) -> String {
        number > 1 ? "\(name) \(number)" : name
    }

    var controlTitle: String {
        switch control {
        case .on: return "On/Off"
        case .mix: return "Mix"
        case .parameter(let id):
            return definition?.parameters.first { $0.id == id }?.displayName ?? id
        case .axis(let id, let axis):
            let name = definition?.parameters.first { $0.id == id }?.displayName ?? id
            return "\(name) \(axis.rawValue.uppercased())"
        }
    }

    /// "Deck 1 · Blur 2 · Radius"
    var title: String { "\(scope.title) · \(effectTitle) · \(controlTitle)" }

    /// The fixed address that reaches this control without learning,
    /// e.g. "/deck1/fx/blur-2/radius".
    var oscAddress: String {
        "/\(scope.path)/fx/\(kindID)\(number > 1 ? "-\(number)" : "")/\(control.path)"
    }

    /// Scope, then the picker's effect order, then number, then the row's control order.
    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.sortKey.lexicographicallyPrecedes(rhs.sortKey)
    }

    private var sortKey: [Int] {
        let kinds = FXDefinition.all
        let parameters = definition?.parameters ?? []
        let control: [Int]
        switch self.control {
        case .on: control = [0, 0]
        case .mix: control = [1, 0]
        case .parameter(let id): control = [2 + (parameters.firstIndex { $0.id == id } ?? parameters.count), 0]
        case .axis(let id, let axis):
            control = [2 + (parameters.firstIndex { $0.id == id } ?? parameters.count), axis == .x ? 1 : 2]
        }
        return [scope.order, kinds.firstIndex { $0.id == kindID } ?? kinds.count, number] + control
    }
}

extension FXMappingTarget: Codable {
    private enum CodingKeys: String, CodingKey { case scope, kind, number, control }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let scopePath = try container.decode(String.self, forKey: .scope)
        let controlPath = try container.decode(String.self, forKey: .control)
        guard let scope = FXScope(path: scopePath) else {
            throw DecodingError.dataCorruptedError(forKey: .scope, in: container, debugDescription: "Unknown scope")
        }
        guard let control = FXControl(path: controlPath) else {
            throw DecodingError.dataCorruptedError(forKey: .control, in: container, debugDescription: "Unknown control")
        }
        self.init(scope: scope, kindID: try container.decode(String.self, forKey: .kind),
                  number: try container.decode(Int.self, forKey: .number), control: control)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scope.path, forKey: .scope)
        try container.encode(kindID, forKey: .kind)
        try container.encode(number, forKey: .number)
        try container.encode(control.path, forKey: .control)
    }
}

/// Loads a preset into a deck's or Master's chain: what a preset mapping drives.
/// It names the preset by ID, so it survives a rename.
struct FXPresetTarget: Hashable, Comparable, Sendable {
    var scope: FXScope
    var id: UUID

    /// "Deck 1 · Preset · Wash"
    var title: String { "\(scope.title) · Preset · \(name)" }

    var name: String { FXPresetLibrary.shared.preset(id: id)?.name ?? "Deleted Preset" }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.scope.order, lhs.id.uuidString) < (rhs.scope.order, rhs.id.uuidString)
    }
}

extension FXPresetTarget: Codable {
    private enum CodingKeys: String, CodingKey { case scope, id }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let scope = FXScope(path: try container.decode(String.self, forKey: .scope)) else {
            throw DecodingError.dataCorruptedError(forKey: .scope, in: container, debugDescription: "Unknown scope")
        }
        self.init(scope: scope, id: try container.decode(UUID.self, forKey: .id))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scope.path, forKey: .scope)
        try container.encode(id, forKey: .id)
    }
}

/// What a fixed OSC address reaches, without learning (docs/osc.md):
/// `/deck1/fx/blur/radius`, `/master/fx/rgb-shift-2/on`, `/deck2/fx/transform/position/x`,
/// `/mini1/fx/blur/on`.
enum FXFixedAddress: Equatable, Sendable {
    case control(FXMappingTarget)
    /// A point parameter's own address takes both axes as two arguments.
    case point(x: FXMappingTarget, y: FXMappingTarget)
    /// `/deck1/fx/preset "Wash"` loads a preset by name. No effect kind is
    /// called "preset" (FXFixedOSCTests), so the address is unambiguous.
    case preset(FXScope)
    /// `/deck1/fx/blur/radius/auto/depth`: a control's automation (#130, #131), pattern (#241) or
    /// period in beats (#242).
    case automation(FXMappingTarget, FXAutomationSetting)
    /// Starts like an effect address but names nothing mappable. Ignored and logged.
    case invalid

    /// Nil for addresses outside `/deck{n}/fx/`, `/mini{n}/fx/` and `/master/fx/`.
    init?(_ address: String) {
        guard address.hasPrefix("/deck") || address.hasPrefix("/mini") || address.hasPrefix("/master/fx/") else {
            return nil
        }
        let parts = address.split(separator: "/", omittingEmptySubsequences: false)
        // "", scope, "fx", effect, control[, axis]
        guard parts.count >= 3, parts[2] == "fx" else { return nil }
        if parts.count == 4, parts[3] == "preset", let scope = FXScope(path: parts[1]) {
            self = .preset(scope)
            return
        }
        // "auto" is no control's path segment: parameter IDs are single words and axes x or y.
        if (7...8).contains(parts.count), parts[parts.count - 2] == "auto" {
            guard let setting = FXAutomationSetting(rawValue: String(parts[parts.count - 1])),
                  let scope = FXScope(path: parts[1]),
                  case let (kindID, number)? = Self.effect(parts[3]),
                  let control = FXControl(path: parts[4..<(parts.count - 2)].joined(separator: "/")),
                  let definition = FXDefinition.byID[kindID],
                  // A pattern and a period in beats have no fall or depth.
                  definition.canAutomate(control) || ((setting == .on || setting == .every)
                      && (definition.patternCount(control) != nil || definition.beatChoices(control) != nil)) else {
                self = .invalid
                return
            }
            self = .automation(FXMappingTarget(scope: scope, kindID: kindID, number: number, control: control), setting)
            return
        }
        guard (5...6).contains(parts.count),
              let scope = FXScope(path: parts[1]),
              case let (kindID, number)? = Self.effect(parts[3]),
              let control = FXControl(path: parts[4...].joined(separator: "/")) else {
            self = .invalid
            return
        }
        let target = FXMappingTarget(scope: scope, kindID: kindID, number: number, control: control)
        if target.role != nil {
            self = .control(target)
        } else if case .parameter(let id) = control,
                  case .point = target.definition?.parameters.first(where: { $0.id == id })?.kind {
            self = .point(x: FXMappingTarget(scope: scope, kindID: kindID, number: number, control: .axis(id, .x)),
                          y: FXMappingTarget(scope: scope, kindID: kindID, number: number, control: .axis(id, .y)))
        } else {
            self = .invalid
        }
    }

    /// "blur" is the first Blur and "blur-2" the second. No kind ID ends in
    /// "-" and digits (FXMappingModelTests), so the suffix is unambiguous.
    private static func effect(_ segment: Substring) -> (String, Int)? {
        if FXDefinition.byID[String(segment)] != nil { return (String(segment), 1) }
        guard let dash = segment.lastIndex(of: "-") else { return nil }
        let kindID = String(segment[..<dash])
        let suffix = segment[segment.index(after: dash)...]
        guard FXDefinition.byID[kindID] != nil, let number = Int(suffix), number >= 2,
              String(number) == suffix else { return nil }
        return (kindID, number)
    }
}

/// What a fixed automation address sets: `…/auto/on`, `…/auto/every`, `…/auto/fall` or `…/auto/depth`.
enum FXAutomationSetting: String, Sendable {
    /// 1 turns it on, 0 off; no value toggles. Turning on a control without an automation
    /// starts a Pulse every beat at half depth, its first pattern (`defaultPattern`) or its first
    /// period in beats (`FXBeatChoices.initial`).
    case on
    /// 0–1 picks among the popover's periods, or a pattern's steps, by position; no value steps
    /// to the next.
    case every
    /// 0–1 picks Fast, Medium or Slow by position, for an automation that follows the sound
    /// (#131); no value steps to the next.
    case fall
    /// 0–1 of the control's range.
    case depth
}

/// One input to an effect control, decoded from MIDI, OSC or a key.
enum FXInputEvent: Equatable, Sendable {
    /// A fader position, 0–1.
    case value(Float)
    /// A value sent to a fixed OSC address, 0–1. Sliders span their range;
    /// whole numbers, dropdowns and On/Off take the nearest value.
    case nearest(Float)
    /// Encoder ticks from a relative CC.
    case steps(Int)
    /// A button went down or up. On/Off and checkboxes follow the mapping's mode;
    /// dropdowns step on a press.
    case press(FXSwitchMode)
    case release(FXSwitchMode)
    /// An OSC message without a value: toggles, or steps a dropdown.
    case tap
}

extension FXInstance {
    /// A control as one number: 0 or 1 for On/Off and checkboxes, the option
    /// index for a dropdown. Nil for colors, texts and controls the effect lacks.
    func value(of control: FXControl) -> Float? {
        switch control {
        case .on:
            return enabled ? 1 : 0
        case .mix:
            return mix
        case .parameter(let id):
            guard let parameter = definition.parameters.first(where: { $0.id == id }) else { return nil }
            switch parameter.kind {
            case .slider, .toggle, .dropdown: return parameter.uniform(parameters[id]).x
            case .color, .point, .text, .time, .font, .page, .pageSize, .css: return nil
            }
        case .axis(let id, let axis):
            guard let parameter = definition.parameters.first(where: { $0.id == id }),
                  case .point = parameter.kind else { return nil }
            let point = parameter.uniform(parameters[id])
            return axis == .x ? point.x : point.y
        }
    }

    /// Sets a control from the number `value(of:)` reads, clamped to its range.
    mutating func set(_ control: FXControl, to value: Float) {
        switch control {
        case .on:
            enabled = value > 0
        case .mix:
            mix = value
        case .parameter(let id):
            guard let parameter = definition.parameters.first(where: { $0.id == id }) else { return }
            switch parameter.kind {
            case .slider(let range, _):
                parameters[id] = .slider(min(max(value, range.lowerBound), range.upperBound))
            case .toggle:
                parameters[id] = .toggle(value > 0)
            case .dropdown(let options, _):
                let index = Int(value)
                guard options.indices.contains(index) else { return }
                parameters[id] = .dropdown(options[index])
            case .color, .point, .text, .time, .font, .page, .pageSize, .css:
                return
            }
        case .axis(let id, let axis):
            guard let parameter = definition.parameters.first(where: { $0.id == id }),
                  case .point = parameter.kind else { return }
            let current = parameter.uniform(parameters[id])
            var point = SIMD2(current.x, current.y)
            point[axis == .x ? 0 : 1] = min(max(value, 0), 1)
            parameters[id] = .point(point)
        }
    }
}
