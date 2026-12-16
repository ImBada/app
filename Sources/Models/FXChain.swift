import Foundation
import Synchronization

enum FXBlendMode: UInt32, Codable, Sendable {
    case normal = 0, add = 1, multiply = 2, screen = 3
}

struct FXInstance: Identifiable, Codable, Sendable {
    let id: UUID
    let definition: FXDefinition
    var kindID: String { definition.id }
    // The window may set a value it already shows, which keeps what a
    // later build wrote.
    var enabled: Bool {
        didSet { if enabled != oldValue { dropUnread(.enabled) } }
    }
    var mix: Float {
        didSet {
            mix = min(max(mix, 0), 1)
            if mix != oldValue { dropUnread(.mix) }
        }
    }
    var blendMode: FXBlendMode {
        didSet { if blendMode != oldValue { dropUnread(.blendMode) } }
    }
    /// Overrides keyed by stable parameter ID. Omitted entries use definition defaults.
    var parameters: [String: FXValue] {
        didSet { dropUnread(.parameters) }
    }
    /// What this build could not read in the effect's record, such as a
    /// parameter or blend mode from a later build, kept as read until this
    /// build changes that value.
    private var unread = Unread()

    private struct Unread: Equatable, Sendable {
        /// Record keys this build lacks, and known ones whose value it could not read.
        var fields: [String: JSONValue] = [:]
        /// The same for parameter IDs.
        var parameters: [String: JSONValue] = [:]
    }

    init(_ definition: FXDefinition, id: UUID = UUID(), enabled: Bool = true,
         mix: Float = 1, blendMode: FXBlendMode = .normal, parameters: [String: FXValue] = [:]) {
        self.id = id
        self.definition = definition
        self.enabled = enabled
        self.mix = min(max(mix, 0), 1)
        self.blendMode = blendMode
        self.parameters = parameters
    }

    private struct RecordKey: CodingKey, Hashable {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { nil }

        static let id = Self("id"), kindID = Self("kindID"), enabled = Self("enabled"), mix = Self("mix")
        static let blendMode = Self("blendMode"), parameters = Self("parameters")
        static let known: Set<Self> = [id, kindID, enabled, mix, blendMode, parameters]
    }
    fileprivate struct UnknownKind: Error {}

    /// Reads what it can. Only the kind is required: a missing or unreadable
    /// ID, On/Off, Mix or blend mode takes its default (a blend mode from a
    /// later build is Normal), and so does each parameter that is missing,
    /// unknown or of another type (`FXParameter.uniform`). What it cannot
    /// read, other than the ID, is kept for saving (`encode(to:)`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: RecordKey.self)
        let kind = try container.decode(String.self, forKey: .kindID)
        guard let definition = FXDefinition.byID[kind] else {
            throw UnknownKind()
        }
        var unread = Unread()
        for key in container.allKeys where !RecordKey.known.contains(key) {
            unread.fields[key.stringValue] = try? container.decode(JSONValue.self, forKey: key)
        }
        func read<T: Decodable>(_ type: T.Type, _ key: RecordKey) -> T? {
            do {
                return try container.decodeIfPresent(type, forKey: key)
            } catch {
                unread.fields[key.stringValue] = try? container.decode(JSONValue.self, forKey: key)
                return nil
            }
        }
        var parameters: [String: FXValue] = [:]
        if let overrides = try? container.nestedContainer(keyedBy: RecordKey.self, forKey: .parameters) {
            // A future value type should invalidate only that override.
            for key in overrides.allKeys {
                let id = key.stringValue
                if definition.parameters.contains(where: { $0.id == id }),
                   let value = try? overrides.decode(FXValue.self, forKey: key) {
                    parameters[id] = value
                } else {
                    unread.parameters[id] = try? overrides.decode(JSONValue.self, forKey: key)
                }
            }
        } else if (try? container.decodeNil(forKey: .parameters)) == false {
            unread.fields[RecordKey.parameters.stringValue] = try? container.decode(JSONValue.self, forKey: .parameters)
        }
        self.init(
            definition,
            id: (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID(),
            enabled: read(Bool.self, .enabled) ?? true,
            mix: read(Float.self, .mix) ?? 1,
            blendMode: read(FXBlendMode.self, .blendMode) ?? .normal,
            parameters: parameters
        )
        self.unread = unread
    }

    private mutating func dropUnread(_ key: RecordKey) {
        if !unread.fields.isEmpty { unread.fields[key.stringValue] = nil }
    }

    /// The unread values saving writes back. A parameter's goes once this
    /// build gives it an override.
    private var keptUnread: Unread {
        guard !unread.parameters.isEmpty else { return unread }
        var kept = unread
        kept.parameters = unread.parameters.filter { parameters[$0.key] == nil }
        return kept
    }

    /// Back to the parameter's default, dropping any value from a later build.
    mutating func resetParameter(_ id: String) {
        parameters[id] = nil
        unread.parameters[id] = nil
    }

    /// The same effect with a new instance ID, as a loaded preset needs.
    func withNewID() -> FXInstance {
        var copy = FXInstance(definition, enabled: enabled, mix: mix, blendMode: blendMode, parameters: parameters)
        copy.unread = unread
        return copy
    }

    /// Same kind, On/Off, Mix, blend, effective parameter values and kept
    /// unread values; the ID does not count, and an override equal to the
    /// default matches its absence.
    func hasSameContent(as other: FXInstance) -> Bool {
        kindID == other.kindID && enabled == other.enabled && mix == other.mix && blendMode == other.blendMode
            && definition.parameters.allSatisfy { $0.uniform(parameters[$0.id]) == $0.uniform(other.parameters[$0.id]) }
            && keptUnread == other.keptUnread
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: RecordKey.self)
        let kept = keptUnread
        // A kept value stands in for the default this build took.
        for (key, record) in kept.fields { try container.encode(record, forKey: RecordKey(key)) }
        try container.encode(id, forKey: .id)
        try container.encode(kindID, forKey: .kindID)
        if kept.fields[RecordKey.enabled.stringValue] == nil { try container.encode(enabled, forKey: .enabled) }
        if kept.fields[RecordKey.mix.stringValue] == nil { try container.encode(mix, forKey: .mix) }
        if kept.fields[RecordKey.blendMode.stringValue] == nil { try container.encode(blendMode, forKey: .blendMode) }
        if kept.fields[RecordKey.parameters.stringValue] == nil {
            var overrides = container.nestedContainer(keyedBy: RecordKey.self, forKey: .parameters)
            for (id, value) in parameters { try overrides.encode(value, forKey: RecordKey(id)) }
            for (id, record) in kept.parameters { try overrides.encode(record, forKey: RecordKey(id)) }
        }
    }
}

/// Mutate on the control side, then publish a value snapshot to the render thread.
/// Copies share a cache key until edited. Newly built and decoded chains always
/// get a fresh key, even when replacing a live chain with a preset.
struct FXChain: Codable, Sendable {
    static let formatVersion = 1
    private static let versions = Atomic<UInt64>(0)
    private(set) var version: UInt64 = 0
    /// Changes when effects are added, removed or reordered, not when a value
    /// changes. Mapping lookups by kind and number rebuild only then.
    private(set) var structureVersion: UInt64 = 0
    var effects: [FXInstance] {
        didSet {
            if !oldValue.elementsEqual(effects, by: { $0.id == $1.id }) {
                structureVersion = Self.versions.wrappingAdd(1, ordering: .relaxed).newValue
            }
            prepare()
        }
    }

    struct Step: Sendable {
        let kindID: String
        let historyID: UUID?
        /// Set for effects whose time starts when the step appears.
        let clockID: UUID?
        let mipmappedInput: Bool
        /// Smallest pyramid texel, as a fraction of the frame height. Nil when
        /// the effect does not use a pyramid.
        let pyramidTexel: Float?
        /// The deck whose picture the step reads (`FXDefinition.sourceDeckWhen`).
        let sourceDeck: Int?
        /// Set for effects that read past inputs (`FXDefinition.frames`).
        let frames: Frames?
        var uniforms: FXUniforms

        struct Frames: Sendable {
            /// The effect's instance ID, which owns the stored frames.
            let id: UUID
            let capacity: Int
            /// Seconds between stored frames at the current values.
            let interval: TimeInterval
            /// `FXFrameHistory.taps` at the current values.
            let taps: [TimeInterval]
        }
    }
    /// An effect of a kind this build lacks, such as one a later build added,
    /// kept as read so that saving the chain writes it back. The window and
    /// the renderer never see it.
    struct UnknownEffect: Equatable, Sendable {
        /// The readable effects before it in the file, nearest last. It is
        /// written back after the nearest of them still in the chain, so it
        /// keeps its neighbor when effects are added, removed or moved, or
        /// first if none is left.
        let precedingIDs: [UUID]
        let record: JSONValue
    }
    /// In file order. Edits to `effects` leave them alone.
    private(set) var unknownEffects: [UnknownEffect] = []

    private(set) var steps: [Step] = []
    private(set) var needsPreviousFrame = false
    private(set) var isAnimated = false
    private(set) var producesAlpha = false
    /// Effects that keep a previous frame, enabled or not. Bypass keeps their
    /// storage for the next frame they run. Removal frees it.
    private(set) var historyCount = 0
    /// Any effect in the chain can need mips, enabled or not, so only edits that
    /// add or remove such an effect change it. Slider and bypass changes never do.
    private(set) var mipmappedTextures = false
    /// Like `mipmappedTextures`, for effects that blur on a pyramid.
    private(set) var usesPyramid = false
    /// Like `mipmappedTextures`, for effects that can enlarge their input.
    private(set) var magnifies = false
    /// The decks the steps read, as bits: deck n is `1 << n`.
    private(set) var sourceDecks: UInt64 = 0
    /// Effects that keep past inputs, enabled or not, like `historyCount`.
    /// Bypass keeps their storage. Removal frees it.
    private(set) var frameIDs: [UUID] = []

    /// Everything `FXProcessor.prepareHistory` acts on: the steps that keep a
    /// previous frame, keep past inputs or start their own clock, in order,
    /// how many effects keep a frame, and which effects keep past inputs. A
    /// value edit leaves it unchanged.
    struct HistorySignature: Equatable, Sendable {
        fileprivate(set) var historyIDs: [UUID] = []
        fileprivate(set) var frameStepIDs: [UUID] = []
        fileprivate(set) var clockIDs: [UUID] = []
        fileprivate(set) var historyCount = 0
        fileprivate(set) var frameIDs: [UUID] = []
    }
    private(set) var historySignature = HistorySignature()

    /// Some running step feeds on earlier frames, its own previous output or
    /// past inputs, so it must get frames in playback order.
    var keepsHistory: Bool { needsPreviousFrame || !historySignature.frameStepIDs.isEmpty }

    init(_ effects: [FXInstance] = []) {
        self.effects = effects
        structureVersion = Self.versions.wrappingAdd(1, ordering: .relaxed).newValue
        prepare()
    }

    private mutating func prepare() {
        version = Self.versions.wrappingAdd(1, ordering: .relaxed).newValue
        steps.removeAll(keepingCapacity: true)
        needsPreviousFrame = false
        isAnimated = false
        producesAlpha = false
        mipmappedTextures = effects.contains { $0.definition.mipmappedInputWhen != nil }
        usesPyramid = effects.contains { $0.definition.pyramidTexelWhen != nil }
        magnifies = effects.contains { $0.definition.magnifies }
        historyCount = effects.count(where: { $0.definition.needsPreviousFrame })
        frameIDs = effects.compactMap { $0.definition.frames == nil ? nil : $0.id }
        historySignature.historyIDs.removeAll(keepingCapacity: true)
        historySignature.frameStepIDs.removeAll(keepingCapacity: true)
        historySignature.clockIDs.removeAll(keepingCapacity: true)
        historySignature.historyCount = historyCount
        sourceDecks = 0
        historySignature.frameIDs = frameIDs
        for effect in effects where effect.enabled && effect.mix > 0 {
            let definition = effect.definition
            var uniforms = FXUniforms()
            uniforms.mix = effect.mix
            uniforms.blendMode = effect.blendMode.rawValue
            withUnsafeMutableBytes(of: &uniforms.parameters) { bytes in
                let slots = bytes.bindMemory(to: SIMD4<Float>.self)
                for (index, parameter) in definition.parameters.enumerated() {
                    slots[index] = parameter.uniform(effect.parameters[parameter.id])
                }
            }
            let values = FXParameterValues(parameters: definition.parameters, uniforms: uniforms)
            // Other blend modes combine the input with an unchanged wet copy,
            // which is not the input itself.
            if effect.blendMode == .normal && definition.identityWhen?(values) == true { continue }

            needsPreviousFrame = needsPreviousFrame || definition.needsPreviousFrame
            isAnimated = isAnimated || definition.animated || definition.needsPreviousFrame
                || definition.frames != nil
            producesAlpha = producesAlpha || definition.producesAlpha(for: values)
            if definition.needsPreviousFrame { historySignature.historyIDs.append(effect.id) }
            if definition.frames != nil { historySignature.frameStepIDs.append(effect.id) }
            if definition.timeFromAppearance { historySignature.clockIDs.append(effect.id) }
            let sourceDeck = definition.sourceDeckWhen?(values)
            if let sourceDeck, (0..<64).contains(sourceDeck) { sourceDecks |= 1 << UInt64(sourceDeck) }
            steps.append(Step(kindID: effect.kindID,
                              historyID: definition.needsPreviousFrame ? effect.id : nil,
                              clockID: definition.timeFromAppearance ? effect.id : nil,
                              mipmappedInput: definition.mipmappedInputWhen?(values) ?? false,
                              pyramidTexel: definition.pyramidTexelWhen?(values),
                              sourceDeck: sourceDeck,
                              frames: definition.frames.map {
                                  Step.Frames(id: effect.id, capacity: $0.capacity, interval: $0.interval(values),
                                              taps: $0.taps?(values) ?? [])
                              },
                              uniforms: uniforms))
        }
    }

    private enum CodingKeys: CodingKey { case formatVersion, effects }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .formatVersion) == Self.formatVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .formatVersion, in: container, debugDescription: "Unsupported FX chain format"
            )
        }
        var records = try container.nestedUnkeyedContainer(forKey: .effects)
        var effects: [FXInstance] = []
        var unknown: [UnknownEffect] = []
        while !records.isAtEnd {
            let record = try records.superDecoder()
            // An effect of an unknown kind is kept for saving. Any other
            // record this build cannot read is left out. The rest still loads.
            do {
                effects.append(try FXInstance(from: record))
            } catch is FXInstance.UnknownKind {
                if let json = try? JSONValue(from: record) {
                    unknown.append(UnknownEffect(precedingIDs: effects.map(\.id), record: json))
                }
            } catch {}
        }
        self.init(effects)
        unknownEffects = unknown
    }

    /// The same effects with new instance IDs, so one preset loaded on two
    /// chains never shares an ID. Unknown effects keep their neighbors.
    func withNewInstanceIDs() -> FXChain {
        let renewed = effects.map { $0.withNewID() }
        var copy = FXChain(renewed)
        let newIDs = Dictionary(zip(effects.map(\.id), renewed.map(\.id)), uniquingKeysWith: { first, _ in first })
        copy.unknownEffects = unknownEffects.map {
            UnknownEffect(precedingIDs: $0.precedingIDs.compactMap { newIDs[$0] }, record: $0.record)
        }
        return copy
    }

    /// For each unknown effect, the index of the effect it is written after
    /// now, or -1 when it comes first.
    private var unknownPlacements: [Int] {
        guard !unknownEffects.isEmpty else { return [] }
        var indexByID: [UUID: Int] = [:]
        for (index, effect) in effects.enumerated() where indexByID[effect.id] == nil {
            indexByID[effect.id] = index
        }
        return unknownEffects.map { unknown in
            unknown.precedingIDs.reversed().lazy.compactMap { indexByID[$0] }.first ?? -1
        }
    }

    /// Same effects in the same order, by `FXInstance.hasSameContent`, and
    /// the same unknown effects in the same places.
    func hasSameContent(as other: FXChain) -> Bool {
        effects.count == other.effects.count && zip(effects, other.effects).allSatisfy { $0.hasSameContent(as: $1) }
            && unknownEffects.map(\.record) == other.unknownEffects.map(\.record)
            && unknownPlacements == other.unknownPlacements
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.formatVersion, forKey: .formatVersion)
        var records = container.nestedUnkeyedContainer(forKey: .effects)
        let placements = unknownPlacements
        for index in -1..<effects.count {
            if index >= 0 { try records.encode(effects[index]) }
            for (unknown, placement) in zip(unknownEffects, placements) where placement == index {
                try records.encode(unknown.record)
            }
        }
    }
}

/// A JSON value kept as read, for data this build cannot interpret.
enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
