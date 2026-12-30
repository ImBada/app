import Foundation
import Synchronization

enum FXBlendMode: UInt32, Codable, Sendable {
    case normal = 0, add = 1, multiply = 2, screen = 3
    // Numbered as in MasterLayerBlendMode: both shaders share these (BlendModes.h).
    case colorBurn = 4, softLight = 5, hardLight = 6, difference = 7, exclusion = 8, subtract = 9, divide = 10

    /// Whether a Feedback step blends its trail only for show. With these modes, a trail read back
    /// blended would cancel itself out: Difference turns black, and Divide flips every frame.
    var blendsAfterHistory: Bool { rawValue >= Self.colorBurn.rawValue }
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
    /// Automations by control, with the beat (#130) or the sound (#131). Only controls the effect
    /// can automate (`FXDefinition.canAutomate`) are read; saving writes the rest back as read.
    var automations: [FXControl: FXAutomation] {
        didSet { if automations != oldValue { dropUnread(.automation) } }
    }
    /// Beat patterns of On/Off, checkboxes and dropdowns (#241), saved beside the automations.
    /// Only ones the control takes (`FXDefinition.canRun`) are kept.
    var patterns: [FXControl: FXPattern] {
        didSet { if patterns != oldValue { dropUnread(.automation) } }
    }
    /// Speeds and intervals set in beats (#242), saved beside the automations. Only controls the
    /// effect can set so (`FXDefinition.beatChoices`) are kept.
    var snaps: [FXControl: FXBeatSnap] {
        didSet { if snaps != oldValue { dropUnread(.automation) } }
    }
    /// The beats at which each dropdown with a pattern was last set: its set option shows then,
    /// and the pattern goes on from it. Belongs to the running clock, so it is neither saved nor
    /// compared.
    var patternStarts: [FXControl: Double] = [:]
    /// What this build could not read in the effect's record, such as a
    /// parameter or blend mode from a later build, kept as read until this
    /// build changes that value.
    private var unread = Unread()

    private struct Unread: Equatable, Sendable {
        /// Record keys this build lacks, and known ones whose value it could not read.
        var fields: [String: JSONValue] = [:]
        /// The same for parameter IDs.
        var parameters: [String: JSONValue] = [:]
        /// The same for automations, by control path: a control or shape from a later build.
        var automations: [String: JSONValue] = [:]
    }

    init(_ definition: FXDefinition, id: UUID = UUID(), enabled: Bool = true,
         mix: Float = 1, blendMode: FXBlendMode = .normal, parameters: [String: FXValue] = [:],
         automations: [FXControl: FXAutomation] = [:], patterns: [FXControl: FXPattern] = [:],
         snaps: [FXControl: FXBeatSnap] = [:]) {
        self.id = id
        self.definition = definition
        self.enabled = enabled
        self.mix = min(max(mix, 0), 1)
        self.blendMode = blendMode
        self.parameters = parameters
        self.automations = automations.filter { definition.canAutomate($0.key) }
        self.patterns = patterns.filter { definition.canRun($0.value, on: $0.key) }
        self.snaps = snaps.filter { definition.beatChoices($0.key) != nil }
    }

    private struct RecordKey: CodingKey, Hashable {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { nil }

        static let id = Self("id"), kindID = Self("kindID"), enabled = Self("enabled"), mix = Self("mix")
        static let blendMode = Self("blendMode"), parameters = Self("parameters"), automation = Self("automation")
        static let known: Set<Self> = [id, kindID, enabled, mix, blendMode, parameters, automation]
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
        var automations: [FXControl: FXAutomation] = [:]
        var patterns: [FXControl: FXPattern] = [:]
        var snaps: [FXControl: FXBeatSnap] = [:]
        if let records = try? container.nestedContainer(keyedBy: RecordKey.self, forKey: .automation) {
            // As for parameters: a control or shape this build lacks keeps only that entry.
            for key in records.allKeys {
                if let control = FXControl(path: key.stringValue), definition.canAutomate(control),
                   let automation = try? records.decode(FXAutomation.self, forKey: key) {
                    automations[control] = automation
                } else if let control = FXControl(path: key.stringValue),
                          let pattern = try? records.decode(FXPattern.self, forKey: key),
                          definition.canRun(pattern, on: control) {
                    patterns[control] = pattern
                } else if let control = FXControl(path: key.stringValue), definition.beatChoices(control) != nil,
                          let snap = try? records.decode(FXBeatSnap.self, forKey: key) {
                    snaps[control] = snap
                } else {
                    unread.automations[key.stringValue] = try? records.decode(JSONValue.self, forKey: key)
                }
            }
        } else if container.contains(.automation), (try? container.decodeNil(forKey: .automation)) == false {
            unread.fields[RecordKey.automation.stringValue] = try? container.decode(JSONValue.self, forKey: .automation)
        }
        self.init(
            definition,
            id: (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID(),
            enabled: read(Bool.self, .enabled) ?? true,
            mix: read(Float.self, .mix) ?? 1,
            blendMode: read(FXBlendMode.self, .blendMode) ?? .normal,
            parameters: parameters,
            automations: automations,
            patterns: patterns,
            snaps: snaps
        )
        self.unread = unread
    }

    private mutating func dropUnread(_ key: RecordKey) {
        if !unread.fields.isEmpty { unread.fields[key.stringValue] = nil }
    }

    /// The unread values saving writes back. A parameter's goes once this
    /// build gives it an override.
    private var keptUnread: Unread {
        guard !unread.parameters.isEmpty || !unread.automations.isEmpty else { return unread }
        var kept = unread
        kept.parameters = unread.parameters.filter { parameters[$0.key] == nil }
        kept.automations = unread.automations.filter { key, _ in
            FXControl(path: key).map { automations[$0] == nil && patterns[$0] == nil && snaps[$0] == nil } ?? true
        }
        return kept
    }

    /// Back to the parameter's default, dropping any value from a later build.
    mutating func resetParameter(_ id: String) {
        parameters[id] = nil
        unread.parameters[id] = nil
    }

    /// Stops the control moving with the beat, dropping any automation from a later build.
    mutating func removeAutomation(_ control: FXControl) {
        automations[control] = nil
        patterns[control] = nil
        snaps[control] = nil
        unread.automations[control.path] = nil
    }

    /// The same effect with a new instance ID, as a loaded preset needs.
    func withNewID() -> FXInstance {
        var copy = FXInstance(definition, enabled: enabled, mix: mix, blendMode: blendMode, parameters: parameters,
                              automations: automations, patterns: patterns, snaps: snaps)
        copy.unread = unread
        return copy
    }

    /// Same kind, On/Off, Mix, blend, effective parameter values, automations,
    /// patterns, beat times and kept unread values; the ID does not count, and an override equal to
    /// the default matches its absence. Links are the chain's to compare.
    func hasSameContent(as other: FXInstance) -> Bool {
        kindID == other.kindID && enabled == other.enabled && mix == other.mix && blendMode == other.blendMode
            && definition.parameters.allSatisfy { $0.uniform(parameters[$0.id]) == $0.uniform(other.parameters[$0.id])
                && $0.text(parameters[$0.id]) == $0.text(other.parameters[$0.id])
                && $0.font(parameters[$0.id]) == $0.font(other.parameters[$0.id])
                && $0.pageText(parameters[$0.id]) == $0.pageText(other.parameters[$0.id]) }
            && automations.mapValues(\.unlinked) == other.automations.mapValues(\.unlinked) && patterns == other.patterns && snaps == other.snaps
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
        // Only when there is one, so a chain without automations is written as before.
        if kept.fields[RecordKey.automation.stringValue] == nil,
           !automations.isEmpty || !patterns.isEmpty || !snaps.isEmpty || !kept.automations.isEmpty {
            var records = container.nestedContainer(keyedBy: RecordKey.self, forKey: .automation)
            for (control, automation) in automations { try records.encode(automation, forKey: RecordKey(control.path)) }
            for (control, pattern) in patterns { try records.encode(pattern, forKey: RecordKey(control.path)) }
            for (control, snap) in snaps { try records.encode(snap, forKey: RecordKey(control.path)) }
            for (path, record) in kept.automations { try records.encode(record, forKey: RecordKey(path)) }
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
        /// Set for effects whose time is the time of day.
        let timeOfDay: Bool
        /// The beats in one cycle of the effect's time, set when its speed is set in beats (#242):
        /// the time then counts cycles from the BPM Clock's first beat, also for an effect whose
        /// time otherwise starts when it appears.
        let cycleBeats: Double?
        let mipmappedInput: Bool
        /// Smallest pyramid texel, as a fraction of the frame height. Nil when
        /// the effect does not use a pyramid.
        let pyramidTexel: Float?
        /// The deck whose picture the step reads (`FXDefinition.sourceDeckWhen`), at the set values.
        let sourceDeck: Int?
        /// Set for effects that show a web page (`FXDefinition.webPage`).
        let page: Page?
        /// Set for effects that read past inputs (`FXDefinition.frames`).
        let frames: Frames?
        /// Set for effects that draw a text (`FXDefinition.textLookup`).
        let text: Text?
        /// Set for effects that show numbers in a chosen font (`FXDefinition.glyphLookup`).
        let glyphs: Text?
        /// It can leave transparent parts, at some value its controls move through.
        let producesAlpha: Bool
        /// The set values. Automated controls move from these each frame (`uniforms(atBeats:sound:)`).
        var uniforms: FXUniforms
        /// Controls that move with the beat (#130, #241) or the sound (#131), empty for most steps.
        var automations: [Automation] = []
        /// On/Off's pattern (#241): in its dark cells the step passes the picture through. It
        /// stays in the chain, so no cell sets the chain up again.
        var gate: FXPatternCurve?
        /// The texel for the frame's values, set when a parameter moves and the effect uses a
        /// pyramid: the level follows a moving radius rather than sitting at its finest.
        var movingPyramidTexel: (@Sendable (FXParameterValues) -> Float)?
        /// The deck for the frame's values, set when a parameter moves and the effect reads one.
        var movingSourceDeck: (@Sendable (FXParameterValues) -> Int)?
        /// The definition's parameters, for `movingPyramidTexel` and `movingSourceDeck`.
        var parameters: [FXParameter] = []

        /// The pyramid texel for the frame's `uniforms` (`uniforms(atBeats:sound:)`).
        func pyramidTexel(with uniforms: FXUniforms) -> Float? {
            guard let movingPyramidTexel else { return pyramidTexel }
            return movingPyramidTexel(FXParameterValues(parameters: parameters, uniforms: uniforms))
        }

        /// The deck to read for the frame's `uniforms` (`uniforms(atBeats:sound:)`).
        func sourceDeck(with uniforms: FXUniforms) -> Int? {
            guard let movingSourceDeck else { return sourceDeck }
            return movingSourceDeck(FXParameterValues(parameters: parameters, uniforms: uniforms))
        }

        struct Automation: Sendable {
            /// The parameter's slot (`FXUniforms.parameters`), or nil for Mix.
            let slot: Int?
            /// 0 for x, 1 for a point's y.
            let component: Int
            let motion: Motion
        }

        enum Motion: Sendable {
            case curve(FXAutomationCurve)
            case pattern(FXPatternCurve)

            /// It moves with the sound rather than the beat.
            var hearsSound: Bool {
                if case .curve(let curve) = self { return curve.shape.band != nil }
                return false
            }

            func value(atBeats beats: Double, sound: AudioReading?) -> Float {
                switch self {
                case .curve(let curve): return curve.value(atBeats: beats, sound: sound)
                case .pattern(let curve): return curve.value(atBeats: beats)
                }
            }
        }

        /// The uniforms with each automated control where it is `beats` into the BPM Clock's
        /// count and at the sound heard then. Render thread, once a frame.
        func uniforms(atBeats beats: Double, sound: AudioReading? = nil) -> FXUniforms {
            var uniforms = self.uniforms
            for automation in automations {
                let value = automation.motion.value(atBeats: beats, sound: sound)
                guard let slot = automation.slot else {
                    uniforms.mix = value
                    continue
                }
                withUnsafeMutableBytes(of: &uniforms.parameters) { bytes in
                    bytes.bindMemory(to: SIMD4<Float>.self)[slot][automation.component] = value
                }
            }
            return uniforms
        }

        struct Page: Equatable, Sendable {
            /// The effect's instance ID, which its page's pictures are found by (`FXPageStore`).
            let id: UUID
            /// The page's size, in CSS pixels.
            let size: SIMD2<Float>
            /// The largest it is shown, where 1 just fits in the frame.
            let scale: Float
        }

        struct Text: Equatable, Sendable {
            /// The effect's instance ID, which owns the text's texture.
            let id: UUID
            let content: FXText
        }

        struct Frames: Sendable {
            /// The effect's instance ID, which owns the stored frames.
            let id: UUID
            let capacity: Int
            /// Seconds between stored frames at the current values.
            let interval: TimeInterval
            /// `FXFrameHistory.taps` at the current values.
            let taps: [TimeInterval]
            /// The beats between stored frames, set when the interval is set in beats (#242): a
            /// frame is stored as each period starts, and a tap n intervals old is the nth frame
            /// before the newest.
            let beats: Double?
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
    /// Some running step has a control that moves with the beat.
    private(set) var followsBeat = false
    /// Some running step has a control that moves with the sound (#131).
    private(set) var hearsSound = false
    /// Some effect, on or off, has a control set to move with the sound. What it hears, such as
    /// the microphone, takes a moment to open, so it is there before the effect turns on.
    private(set) var listensForSound = false
    private(set) var producesAlpha = false
    /// Some running step draws without a picture (`FXDefinition.drawsAlone`).
    private(set) var drawsAlone = false
    /// Effects that keep a previous frame, enabled or not. Bypass keeps their
    /// storage for the next frame they run. Removal frees it.
    private(set) var historyCount = 0
    /// Any effect in the chain can need mips, enabled or not, so only edits that
    /// add or remove such an effect change it. Slider and bypass changes never do.
    private(set) var mipmappedTextures = false
    /// Like `mipmappedTextures`, for effects that blur on a pyramid.
    private(set) var usesPyramid = false
    /// Like `mipmappedTextures`, for effects with scratch passes that are not on a pyramid: each
    /// `FXDefinition.divisor`, ascending.
    private(set) var scratchDivisors: [Int] = []
    /// Like `mipmappedTextures`, for effects that can enlarge their input.
    private(set) var magnifies = false
    /// The decks the steps read, as bits: deck n is `1 << n`.
    private(set) var sourceDecks: UInt64 = 0
    /// Effects that keep past inputs, enabled or not, like `historyCount`.
    /// Bypass keeps their storage. Removal frees it.
    private(set) var frameIDs: [UUID] = []
    /// What the effects write, enabled or not, so that it is there when one turns on.
    private(set) var texts: [Text] = []
    /// The web pages the effects show, enabled or not, so that they are there when one turns on.
    private(set) var pages: [FXWebPage.Use] = []

    struct Text: Equatable, Sendable {
        let kindID: String
        let text: Step.Text?
        let glyphs: Step.Text?
    }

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

    /// Some running step shows a web page.
    var showsPages: Bool { steps.contains { $0.page != nil } }

    /// Each view draws the chain for when its own screen shows it, so what moves with the beat
    /// or the sound changes on it in all of them. Other chains draw once for every view. So do
    /// those that must run in playback order, which views at different times would break: ones
    /// that keep earlier frames, or read a deck whose chain may.
    var drawsForEachView: Bool { (followsBeat || hearsSound) && !runsInOrder }

    /// Its frames must run in playback order: it keeps earlier frames, or reads a deck whose
    /// chain may.
    var runsInOrder: Bool { keepsHistory || sourceDecks != 0 }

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
        followsBeat = false
        hearsSound = false
        listensForSound = effects.contains(where: \.listensForSound)
        producesAlpha = false
        drawsAlone = false
        mipmappedTextures = effects.contains { $0.definition.mipmappedInputWhen != nil }
        usesPyramid = effects.contains { $0.definition.pyramidTexelWhen != nil }
        scratchDivisors = Set(effects.compactMap { $0.definition.scratchDivisor }).sorted()
        magnifies = effects.contains { $0.definition.magnifies }
        historyCount = effects.count(where: { $0.definition.needsPreviousFrame })
        frameIDs = effects.compactMap { $0.definition.frames == nil ? nil : $0.id }
        texts = effects.compactMap { effect in
            let text = effect.definition.text(effect.parameters), glyphs = effect.definition.glyphs(effect.parameters)
            guard text != nil || glyphs != nil else { return nil }
            return Text(kindID: effect.kindID, text: text.map { Step.Text(id: effect.id, content: $0) },
                        glyphs: glyphs.map { Step.Text(id: effect.id, content: $0) })
        }
        pages = effects.compactMap { effect in effect.definition.webPage?(effect) }
        historySignature.historyIDs.removeAll(keepingCapacity: true)
        historySignature.frameStepIDs.removeAll(keepingCapacity: true)
        historySignature.clockIDs.removeAll(keepingCapacity: true)
        historySignature.historyCount = historyCount
        sourceDecks = 0
        historySignature.frameIDs = frameIDs
        for effect in effects where effect.enabled {
            let definition = effect.definition
            var automations = effect.stepAutomations
            // An automated Mix runs the step whenever it rises above 0.
            guard (effect.automationCurve(for: .mix)?.band.upperBound ?? effect.mix) > 0 else { continue }
            let page = definition.webPage.map { $0(effect) }
            // Without an address there is nothing to show.
            if case .some(nil) = page { continue }
            // A period in beats, for the parameter that can be set so.
            var cycleBeats: Double?
            var frameBeats: Double?
            // With every cell dark it never runs.
            let gate = effect.gateCurve
            if let gate, gate.kind == .cells(0) { continue }
            var uniforms = FXUniforms()
            uniforms.mix = effect.mix
            uniforms.blendMode = effect.blendMode.rawValue
            withUnsafeMutableBytes(of: &uniforms.parameters) { bytes in
                let slots = bytes.bindMemory(to: SIMD4<Float>.self)
                for (index, parameter) in definition.parameters.enumerated() {
                    slots[index] = parameter.uniform(effect.parameters[parameter.id])
                    guard let choices = parameter.beats,
                          let snap = effect.activeSnap(for: .parameter(parameter.id)) else { continue }
                    switch choices.use {
                    case .rate:
                        cycleBeats = snap.every
                        slots[index].x = slots[index].x < 0 ? -1 : 1
                    case .frameInterval:
                        frameBeats = snap.every
                    }
                }
                // A pattern with its cells all alike sets its control and moves nothing.
                automations.removeAll { automation in
                    guard let slot = automation.slot, case .pattern(let curve) = automation.motion,
                          let value = curve.fixedValue else { return false }
                    slots[slot][automation.component] = value
                    return true
                }
            }
            let values = FXParameterValues(parameters: definition.parameters, uniforms: uniforms)
            let moving = automations.contains { $0.slot != nil }
            // Other blend modes combine the input with an unchanged wet copy,
            // which is not the input itself. A parameter that moves may leave
            // the identity at any frame, so the step stays.
            if effect.blendMode == .normal && !moving && definition.identityWhen?(values) == true { continue }
            // Conditions hold for every value the parameters move through.
            let samples = moving ? Self.samples(of: uniforms, moving: automations, parameters: definition.parameters)
                : [values]

            needsPreviousFrame = needsPreviousFrame || definition.needsPreviousFrame
            isAnimated = isAnimated || definition.animated || definition.needsPreviousFrame
                || definition.frames != nil || !automations.isEmpty || gate != nil
            let hears = automations.contains(where: \.motion.hearsSound)
            hearsSound = hearsSound || hears
            followsBeat = followsBeat || gate != nil || cycleBeats != nil || frameBeats != nil
                || (hears ? automations.contains { !$0.motion.hearsSound } : !automations.isEmpty)
            let stepAlpha = samples.contains { definition.producesAlpha(for: $0) }
            producesAlpha = producesAlpha || stepAlpha
            drawsAlone = drawsAlone || definition.drawsAlone
            if definition.needsPreviousFrame { historySignature.historyIDs.append(effect.id) }
            if definition.frames != nil { historySignature.frameStepIDs.append(effect.id) }
            let clockID = definition.timeFromAppearance && cycleBeats == nil ? effect.id : nil
            if let clockID { historySignature.clockIDs.append(clockID) }
            if let sourceDeckWhen = definition.sourceDeckWhen {
                // Every deck a moving Source comes to is drawn, so its picture is there on the beat.
                for deck in samples.map(sourceDeckWhen) where (0..<64).contains(deck) { sourceDecks |= 1 << UInt64(deck) }
            }
            steps.append(Step(kindID: effect.kindID,
                              historyID: definition.needsPreviousFrame ? effect.id : nil,
                              clockID: clockID,
                              timeOfDay: definition.timeOfDay,
                              cycleBeats: cycleBeats,
                              mipmappedInput: definition.mipmappedInputWhen.map { when in samples.contains(where: when) }
                                  ?? false,
                              // The finest any value needs; a moving step works its level out each frame.
                              pyramidTexel: definition.pyramidTexelWhen.flatMap { when in samples.map(when).min() },
                              sourceDeck: definition.sourceDeckWhen?(values),
                              page: page.flatMap { $0 }.map { use in
                                  Step.Page(id: effect.id, size: SIMD2(Float(use.page.width), Float(use.page.height)),
                                            scale: samples.map(use.scale).max() ?? 1)
                              },
                              frames: definition.frames.map {
                                  Step.Frames(id: effect.id, capacity: $0.capacity, interval: $0.interval(values),
                                              taps: $0.taps?(values) ?? [], beats: frameBeats)
                              },
                              text: definition.text(effect.parameters).map { Step.Text(id: effect.id, content: $0) },
                              glyphs: definition.glyphs(effect.parameters).map { Step.Text(id: effect.id, content: $0) },
                              producesAlpha: stepAlpha,
                              uniforms: uniforms,
                              automations: automations,
                              gate: gate,
                              movingPyramidTexel: moving ? definition.pyramidTexelWhen : nil,
                              movingSourceDeck: moving ? definition.sourceDeckWhen : nil,
                              parameters: moving ? definition.parameters : []))
        }
    }

    /// The values an automated step's conditions are asked about. Controls move together, each
    /// with its own shape or pattern and period, so any mix of their values can show: every
    /// combination of each band's ends and middle (its ends alone past five shapes) with every
    /// value of each pattern, and each shape alone at a quarter and three quarters of its band.
    private static func samples(of uniforms: FXUniforms, moving automations: [Step.Automation],
                                parameters: [FXParameter]) -> [FXParameterValues] {
        let moving = automations.filter { $0.slot != nil }
        func values(_ set: [(Step.Automation, Float)]) -> FXParameterValues {
            var copy = uniforms
            withUnsafeMutableBytes(of: &copy.parameters) { bytes in
                let slots = bytes.bindMemory(to: SIMD4<Float>.self)
                for (automation, value) in set { slots[automation.slot!][automation.component] = value }
            }
            return FXParameterValues(parameters: parameters, uniforms: copy)
        }
        func at(_ curve: FXAutomationCurve, _ fraction: Float) -> Float {
            let value = curve.band.lowerBound + (curve.band.upperBound - curve.band.lowerBound) * fraction
            return curve.whole ? value.rounded() : value
        }
        var samples = [values([])]
        var curves = 0
        for automation in moving {
            guard case .curve(let curve) = automation.motion else { continue }
            curves += 1
            for fraction: Float in [0.25, 0.75] { samples.append(values([(automation, at(curve, fraction))])) }
        }
        // 3^5 = 243; past five moving shapes (none has more than a few), ends only.
        let fractions: [Float] = curves <= 5 ? [0, 0.5, 1] : [0, 1]
        let choices = moving.map { automation -> [Float] in
            switch automation.motion {
            case .curve(let curve): return fractions.map { at(curve, $0) }
            case .pattern(let curve): return curve.values
            }
        }
        var combination = [Int](repeating: 0, count: moving.count)
        while true {
            samples.append(values(moving.indices.map { (moving[$0], choices[$0][combination[$0]]) }))
            guard let next = combination.indices.first(where: { combination[$0] < choices[$0].count - 1 }) else { break }
            for index in 0..<next { combination[index] = 0 }
            combination[next] += 1
        }
        return samples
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

    /// The same chain with links of its own (`FXAutomation.link`): controls that share a drawn shape
    /// here still do, and none shares one with another chain. For a preset, which loads as it was
    /// saved and can load on several decks.
    func withOwnLinks() -> FXChain {
        let shared = sharedLinks.mapValues { _ in UUID() }
        var copy = self
        copy.effects = effects.map { effect in
            var effect = effect
            for (control, var automation) in effect.automations {
                guard let link = automation.link else { continue }
                if let own = shared[link] { automation.share(own) } else { automation.unlink() }
                effect.automations[control] = automation
            }
            return effect
        }
        return copy
    }

    /// The links that two or more controls of this chain have, with those controls.
    private var sharedLinks: [UUID: Set<String>] {
        var controls: [UUID: Set<String>] = [:]
        for (index, effect) in effects.enumerated() {
            for (control, automation) in effect.automations {
                if let link = automation.link { controls[link, default: []].insert("\(index)/\(control.path)") }
            }
        }
        return controls.filter { $0.value.count > 1 }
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
    /// the same unknown effects in the same places. The same controls share a drawn shape; whether
    /// others in another chain do too does not count.
    func hasSameContent(as other: FXChain) -> Bool {
        effects.count == other.effects.count && zip(effects, other.effects).allSatisfy { $0.hasSameContent(as: $1) }
            && unknownEffects.map(\.record) == other.unknownEffects.map(\.record)
            && unknownPlacements == other.unknownPlacements
            && Set(sharedLinks.values) == Set(other.sharedLinks.values)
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
