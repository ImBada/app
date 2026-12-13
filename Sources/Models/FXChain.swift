import Foundation

enum FXBlendMode: UInt32, Codable, Sendable {
    case normal = 0, add = 1, multiply = 2, screen = 3
}

struct FXInstance: Identifiable, Codable, Sendable {
    let id: UUID
    let definition: FXDefinition
    var kindID: String { definition.id }
    var enabled: Bool
    var mix: Float {
        didSet { mix = min(max(mix, 0), 1) }
    }
    var blendMode: FXBlendMode
    /// Overrides keyed by stable parameter ID. Omitted entries use definition defaults.
    var parameters: [String: FXValue]

    init(_ definition: FXDefinition, id: UUID = UUID(), enabled: Bool = true,
         mix: Float = 1, blendMode: FXBlendMode = .normal, parameters: [String: FXValue] = [:]) {
        self.id = id
        self.definition = definition
        self.enabled = enabled
        self.mix = min(max(mix, 0), 1)
        self.blendMode = blendMode
        self.parameters = parameters
    }

    private enum CodingKeys: CodingKey { case id, kindID, enabled, mix, blendMode, parameters }
    fileprivate struct UnknownKind: Error {}

    // A future value type should invalidate only that override.
    private struct Override: Decodable {
        let value: FXValue?
        init(from decoder: Decoder) throws { value = try? FXValue(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kindID)
        guard let definition = FXDefinition.all.first(where: { $0.id == kind }) else {
            throw UnknownKind()
        }
        let overrides = try container.decodeIfPresent([String: Override].self, forKey: .parameters) ?? [:]
        var parameters: [String: FXValue] = [:]
        for parameter in definition.parameters {
            parameters[parameter.id] = overrides[parameter.id]?.value
        }
        self.init(
            definition,
            id: try container.decode(UUID.self, forKey: .id),
            enabled: try container.decode(Bool.self, forKey: .enabled),
            mix: try container.decode(Float.self, forKey: .mix),
            blendMode: try container.decode(FXBlendMode.self, forKey: .blendMode),
            parameters: parameters
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kindID, forKey: .kindID)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(mix, forKey: .mix)
        try container.encode(blendMode, forKey: .blendMode)
        try container.encode(parameters, forKey: .parameters)
    }
}

/// Mutate on the control side, then publish a value snapshot to the render thread.
/// The runtime edit counter is local to this chain. Load a preset by replacing
/// effects on the live chain so cache keys advance even across preset changes.
struct FXChain: Codable, Sendable {
    static let formatVersion = 1
    private(set) var version: UInt64 = 0
    var effects: [FXInstance] {
        didSet {
            version &+= 1
            prepare()
        }
    }

    struct Step: Sendable {
        let kindID: String
        var uniforms: FXUniforms
    }
    private(set) var steps: [Step] = []
    private(set) var needsPreviousFrame = false
    private(set) var isAnimated = false

    init(_ effects: [FXInstance] = []) {
        self.effects = effects
        prepare()
    }

    private mutating func prepare() {
        steps.removeAll(keepingCapacity: true)
        needsPreviousFrame = false
        isAnimated = false
        for effect in effects where effect.enabled {
            let definition = effect.definition
            needsPreviousFrame = needsPreviousFrame || definition.needsPreviousFrame
            isAnimated = isAnimated || definition.animated || definition.needsPreviousFrame

            var uniforms = FXUniforms()
            uniforms.mix = effect.mix
            uniforms.blendMode = effect.blendMode.rawValue
            withUnsafeMutableBytes(of: &uniforms.parameters) { bytes in
                let slots = bytes.bindMemory(to: SIMD4<Float>.self)
                for (index, parameter) in definition.parameters.enumerated() {
                    slots[index] = parameter.uniform(effect.parameters[parameter.id])
                }
            }
            steps.append(Step(kindID: effect.kindID, uniforms: uniforms))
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
        while !records.isAtEnd {
            let record = try records.superDecoder()
            do {
                effects.append(try FXInstance(from: record))
            } catch is FXInstance.UnknownKind {
                continue
            }
        }
        self.init(effects)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.formatVersion, forKey: .formatVersion)
        try container.encode(effects, forKey: .effects)
    }
}
