import Foundation

/// What a cue changes. Layers go by deck number, mini decks from 101 (`MiniDeckNumbers`).
enum CueTarget: Hashable, Sendable {
    case deck(Int)
    case master
    case abLayer
    case layer(Int)
    case effects(FXScope)

    static let deckNumbers = 1...4
    static let all: [CueTarget] = deckNumbers.map { .deck($0) } + [.master, .abLayer]
        + (Array(deckNumbers) + Array(MiniDeckNumbers.all)).map { .layer($0) } + FXScope.all.map { .effects($0) }

    /// As the file has it: never change these.
    var path: String {
        switch self {
        case .deck(let number): return FXScope.deck(number).path
        case .master: return "master"
        case .abLayer: return "layer/ab"
        case .layer(let deck): return "layer/" + FXScope.deck(deck).path
        case .effects(let scope): return "effects/" + scope.path
        }
    }

    init?(path: String) {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        switch (parts.count, parts.first) {
        case (1, "master"): self = .master
        case (2, "layer") where parts[1] == "ab": self = .abLayer
        case (2, "layer"):
            guard case .deck(let deck)? = FXScope(path: parts[1]) else { return nil }
            self = .layer(deck)
        case (2, "effects"):
            guard let scope = FXScope(path: parts[1]) else { return nil }
            self = .effects(scope)
        case (1, _):
            guard case .deck(let number)? = FXScope(path: path), Self.deckNumbers.contains(number) else { return nil }
            self = .deck(number)
        default: return nil
        }
    }

    /// As the TARGET column has it.
    var title: String {
        switch self {
        case .deck(let number): return "Deck \(number)"
        case .master: return "Master"
        case .abLayer: return "A/B"
        case .layer(let deck): return MiniDeckNumbers.isMini(deck) ? MiniDeckNumbers.badge(for: deck) : "Layer \(deck)"
        case .effects(.master): return "Master FX"
        case .effects(.deck(let number)):
            return (MiniDeckNumbers.isMini(number) ? MiniDeckNumbers.badge(for: number) : "Deck \(number)") + " FX"
        }
    }

    var kinds: [Cue.Kind] {
        switch self {
        case .deck: return [.play, .load, .pause, .cue, .hotCue, .stop]
        case .master: return [.fadeToA, .fadeToB, .on, .off, .opacity]
        case .abLayer, .layer: return [.show, .hide, .opacity]
        case .effects: return [.preset, .on, .off]
        }
    }
}

/// How long → A or → B takes.
enum CueLength: Hashable, Sendable {
    case instant
    case seconds(Double)
    case beats(Int)

    static let all: [CueLength] = [.instant, .seconds(0.5), .seconds(1), .seconds(2), .seconds(5),
                                   .beats(1), .beats(4), .beats(8)]

    var title: String {
        switch self {
        case .instant: return "Instant"
        case .seconds(let seconds): return seconds.formatted(.number.locale(Locale(identifier: "en_US_POSIX"))) + " s"
        case .beats(let beats): return beats == 1 ? "1 beat" : "\(beats) beats"
        }
    }
}

/// A local media file a cue opens, kept as a bookmark like a playlist's.
struct CueFile: Codable, Hashable, Sendable {
    /// Empty for a file that was not there: it is looked for at `path`.
    let bookmark: Data
    /// With its extension.
    let name: String
    /// Only without a bookmark.
    private(set) var path: String?

    init(url: URL) throws {
        bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        name = url.lastPathComponent
    }

    /// A file that is not there now, such as one on a disk that is not connected.
    init(missing url: URL) {
        bookmark = Data()
        name = url.lastPathComponent
        path = url.path
    }

    /// Where the file is, or was when it is gone. Reads the disk: not for the main thread.
    var lastKnownPath: String {
        resolve()?.path ?? path
            ?? URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path ?? name
    }

    /// Where the file is now; nil when it is gone. Reads the disk: not for the main thread.
    func resolve() -> URL? {
        if let path { return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withoutMounting, relativeTo: nil,
                                 bookmarkDataIsStale: &isStale),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
}

/// An effect preset, with its name for when it is gone.
struct CuePreset: Codable, Hashable, Sendable {
    let id: UUID
    let name: String
}

/// The n-th effect of one kind in a chain, as effect mappings have it (`FXMappingTarget`): a preset
/// gives its effects new IDs each time it loads.
struct CueEffect: Hashable, Sendable {
    let kindID: String
    /// 2 for "Blur 2".
    let number: Int

    /// As the Effects window titles the row.
    var title: String { FXMappingTarget.effectTitle(FXDefinition.byID[kindID]?.displayName ?? kindID, number: number) }

    /// The chain's effects, in its order.
    static func all(in chain: FXChain) -> [CueEffect] {
        var counts: [String: Int] = [:]
        return chain.effects.map { effect in
            counts[effect.kindID, default: 0] += 1
            return CueEffect(kindID: effect.kindID, number: counts[effect.kindID] ?? 1)
        }
    }
}

extension CueEffect: Codable {
    private enum CodingKeys: String, CodingKey { case kindID = "kind", number }
}

/// One row: one thing done at one time.
struct Cue: Identifiable, Equatable, Sendable {
    /// The raw values are saved.
    enum Kind: String, Sendable {
        case play, load, pause, cue, hotCue, stop
        case fadeToA, fadeToB, on, off
        case show, hide
        case opacity
        case preset

        var title: String {
            switch self {
            case .play: return "Play"
            case .load: return "Load"
            case .pause: return "Pause"
            case .cue: return "Cue"
            case .hotCue: return "Hot Cue"
            case .stop: return "Stop"
            case .fadeToA: return "→ A"
            case .fadeToB: return "→ B"
            case .on: return "On"
            case .off: return "Off"
            case .show: return "Show"
            case .hide: return "Hide"
            case .opacity: return "Opacity"
            case .preset: return "Preset"
            }
        }

        var usesFile: Bool { self == .play || self == .load }
        var usesLength: Bool { self == .fadeToA || self == .fadeToB }
    }

    var id = UUID()
    var isOn = true
    /// Seconds after 00:00:00:00, so another frame rate changes only how it is written.
    var time: Double
    private(set) var target: CueTarget = .deck(1)
    private(set) var kind: Kind = .play
    var name = ""
    // What `kind` needs, kept through a change of it for when it is changed back.
    /// Nil: what the deck has.
    var file: CueFile?
    /// 1…8.
    var hotCue = 1
    var length = CueLength.instant
    var opacity: Float = 1
    /// Nil: no preset, an empty chain.
    var preset: CuePreset?
    /// What On or Off changes in a chain. Nil: for Off all its effects, for On none chosen yet.
    var effect: CueEffect?

    init(time: Double, target: CueTarget = .deck(1), kind: Kind? = nil) {
        self.time = time
        self.target = target
        self.kind = kind.flatMap { target.kinds.contains($0) ? $0 : nil } ?? target.kinds[0]
    }

    /// The action stays where the new target has it too.
    mutating func setTarget(_ target: CueTarget) {
        self.target = target
        if !target.kinds.contains(kind) { kind = target.kinds[0] }
    }

    mutating func setKind(_ kind: Kind) {
        if target.kinds.contains(kind) { self.kind = kind }
    }

    /// Turns effects of a chain on or off.
    var switchesEffects: Bool {
        guard case .effects = target else { return false }
        return kind == .on || kind == .off
    }

    /// Those of `together`, the cues of one time in order, that turn an effect one way while the last
    /// for the same effect turns it the other. All effects off is no such cue: it comes first.
    static func overridden(in together: [Cue]) -> Set<UUID> {
        struct Switched: Hashable {
            let target: CueTarget
            let effect: CueEffect
        }
        var cues: [Switched: [Cue]] = [:]
        for cue in together where cue.switchesEffects {
            if let effect = cue.effect { cues[Switched(target: cue.target, effect: effect), default: []].append(cue) }
        }
        return Set(cues.values.flatMap { cues in cues.filter { $0.kind != cues.last?.kind }.map(\.id) })
    }

    /// The action, and what it is given: "Play" and "Opening.mp4".
    var actionTitle: String { kind.title }

    var valueTitle: String? {
        if switchesEffects { return effect?.title ?? (kind == .off ? "All effects" : "No effect") }
        switch kind {
        case .play: return file?.name
        case .load: return file?.name ?? "No file"
        case .hotCue: return "\(hotCue)"
        case .fadeToA, .fadeToB: return length.title
        case .opacity: return "\(Int((opacity * 100).rounded()))%"
        case .preset: return preset?.name ?? "None"
        case .pause, .cue, .stop, .on, .off, .show, .hide: return nil
        }
    }

    var title: String {
        guard name.isEmpty else { return name }
        let scope: String? = if case .effects = target { target.title } else { nil }
        return [scope, actionTitle, valueTitle].compactMap { $0 }.joined(separator: " ")
    }
}

extension Cue: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, isOn = "enabled", time, target, kind = "action", name, file, hotCue, seconds, beats, opacity, preset, effect
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let time = try container.decode(Double.self, forKey: .time)
        let path = try container.decode(String.self, forKey: .target)
        let kindName = try container.decode(String.self, forKey: .kind)
        // From a later build: the whole list is then left as it is.
        guard let target = CueTarget(path: path), let kind = Kind(rawValue: kindName), target.kinds.contains(kind),
              (0..<Timecode.secondsPerDay).contains(time) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "\(path) \(kindName)"))
        }
        self.init(time: time, target: target, kind: kind)
        id = try container.decode(UUID.self, forKey: .id)
        isOn = try container.decodeIfPresent(Bool.self, forKey: .isOn) ?? true
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        file = try container.decodeIfPresent(CueFile.self, forKey: .file)
        hotCue = min(max(try container.decodeIfPresent(Int.self, forKey: .hotCue) ?? 1, 1), HotCueSlots.count)
        if let seconds = try container.decodeIfPresent(Double.self, forKey: .seconds), seconds > 0 {
            length = .seconds(seconds)
        } else if let beats = try container.decodeIfPresent(Int.self, forKey: .beats), beats > 0 {
            length = .beats(beats)
        }
        opacity = min(max(try container.decodeIfPresent(Float.self, forKey: .opacity) ?? 1, 0), 1)
        preset = try container.decodeIfPresent(CuePreset.self, forKey: .preset)
        effect = try container.decodeIfPresent(CueEffect.self, forKey: .effect)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(isOn, forKey: .isOn)
        try container.encode(time, forKey: .time)
        try container.encode(target.path, forKey: .target)
        try container.encode(kind.rawValue, forKey: .kind)
        try container.encode(name, forKey: .name)
        if kind.usesFile { try container.encodeIfPresent(file, forKey: .file) }
        if kind == .hotCue { try container.encode(hotCue, forKey: .hotCue) }
        if kind.usesLength {
            switch length {
            case .instant: break
            case .seconds(let seconds): try container.encode(seconds, forKey: .seconds)
            case .beats(let beats): try container.encode(beats, forKey: .beats)
            }
        }
        if kind == .opacity { try container.encode(opacity, forKey: .opacity) }
        if kind == .preset { try container.encodeIfPresent(preset, forKey: .preset) }
        if switchesEffects { try container.encodeIfPresent(effect, forKey: .effect) }
    }
}

/// Cues, and the timecode they run on.
struct CueList: Identifiable, Codable, Equatable, Sendable {
    static let formatVersion = 1
    static let loadAheadChoices: [Double] = [5, 10, 20, 30]
    static let dayStartChoices: [Double] = [0, 6, 12, 18].map { $0 * 3600 }

    let id: UUID
    var name: String
    /// The timecode it follows; with the other one chosen it does not run.
    var source: TimecodeSource
    /// Where a Time of Day list's day begins, in seconds after midnight: 00:00 follows 23:59 there.
    var dayStart: Double = 6 * 3600
    /// How long before its time a Play cue's file is opened, in seconds.
    var loadAhead: Double = 10
    var cues: [Cue] = []

    init(id: UUID = UUID(), name: String, source: TimecodeSource, cues: [Cue] = []) {
        self.id = id
        self.name = name
        self.source = source
        self.cues = cues
    }

    /// Where the list's day begins, in seconds after 00:00:00:00.
    var startOfDay: Double { source == .timeOfDay ? dayStart : 0 }

    func offset(of time: Double) -> Double { Self.offset(of: time, startOfDay: startOfDay) }

    /// Seconds from the start of the day to a time after 00:00:00:00.
    static func offset(of time: Double, startOfDay: Double) -> Double {
        time < startOfDay ? time - startOfDay + Timecode.secondsPerDay : time - startOfDay
    }

    /// The cues in the order they run; at one time, in the order they were added.
    var ordered: [TimedCue] {
        let timed = cues.map { TimedCue(cue: $0, offset: offset(of: $0.time)) }
        let order = timed.indices.sorted { a, b in
            timed[a].offset == timed[b].offset ? a < b : timed[a].offset < timed[b].offset
        }
        return order.map { timed[$0] }
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion, id, name, source, dayStart, loadAhead, cues
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .formatVersion) <= Self.formatVersion,
              let source = TimecodeSource(rawValue: try container.decode(String.self, forKey: .source)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a later format"))
        }
        self.init(id: try container.decode(UUID.self, forKey: .id), name: try container.decode(String.self, forKey: .name),
                  source: source, cues: try container.decode([Cue].self, forKey: .cues))
        let dayStart = try container.decodeIfPresent(Double.self, forKey: .dayStart) ?? self.dayStart
        self.dayStart = (0..<Timecode.secondsPerDay).contains(dayStart) ? dayStart : self.dayStart
        let loadAhead = try container.decodeIfPresent(Double.self, forKey: .loadAhead) ?? self.loadAhead
        self.loadAhead = (0...600).contains(loadAhead) ? loadAhead : self.loadAhead
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.formatVersion, forKey: .formatVersion)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(source.rawValue, forKey: .source)
        try container.encode(dayStart, forKey: .dayStart)
        try container.encode(loadAhead, forKey: .loadAhead)
        try container.encode(cues, forKey: .cues)
    }
}

/// A cue and when it runs, in seconds from the start of its list's day.
struct TimedCue: Equatable, Sendable {
    let cue: Cue
    let offset: Double
}
