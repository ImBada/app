import Foundation

/// Where effect presets and the autosaved chains live:
/// `~/Library/Application Support/VJDeck/`, or a per-run directory under test.
enum FXStorage {
    /// Files are written here, one after another, never on the main thread.
    static let queue = DispatchQueue(label: "com.bada.VJDeck.effects-storage", qos: .utility)

    #if VJDECK_TESTING
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "VJDeck-FXStorage-Tests-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
        isDirectory: true
    )
    #else
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VJDeck", isDirectory: true)
    #endif

    static func write(_ data: Data, to url: URL) { write(to: url) { data } }

    /// The same with `data` made there too.
    static func write(to url: URL, _ data: @escaping @Sendable () throws -> Data) {
        queue.async {
            do {
                let data = try data()
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                print("[FX] Could not write \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    /// Removes a file, after what is still to be written to it.
    static func remove(_ url: URL) {
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Keeps a file that this build cannot read beside the new one that the next change writes.
    static func setAside(_ url: URL, for name: String) {
        let kept = url.deletingPathExtension().appendingPathExtension("unreadable.json")
        try? FileManager.default.removeItem(at: kept)
        try? FileManager.default.moveItem(at: url, to: kept)
        print("[\(name)] Could not read \(url.lastPathComponent): kept as \(kept.lastPathComponent)")
    }

    /// Waits for every write queued so far.
    static func flush() {
        queue.sync {}
    }
}

/// A saved chain. Decks and Master share one list.
struct FXPreset: Identifiable {
    static let formatVersion = 1

    let id: UUID
    var name: String
    var chain: FXChain

    fileprivate struct File: Codable {
        var formatVersion = FXPreset.formatVersion
        let id: UUID
        var name: String
        var chain: FXChain
    }

    /// The name as presets compare it: trimmed, Unicode-normalized and case-folded.
    static func key(for name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(options: .caseInsensitive, locale: nil)
            .precomposedStringWithCanonicalMapping
    }
}

enum FXPresetNameProblem: Error, Equatable {
    case empty
    case taken(String)

    /// `kind`: what the name is for.
    func message(for kind: String) -> String {
        switch self {
        case .empty: return "Enter a name."
        case .taken(let name): return "A \(kind) named “\(name)” already exists."
        }
    }
}

/// Every preset, one file each in `Effect Presets/`, named by ID so names need no
/// escaping. All are read at launch, so a mapping loads one without touching the
/// disk. Files from a later build are listed but never changed or deleted.
final class FXPresetLibrary: ObservableObject {
    static let shared = FXPresetLibrary(directory: FXStorage.directory.appendingPathComponent("Effect Presets", isDirectory: true))

    /// A file this build cannot read because a later build wrote it.
    struct NewerPreset: Identifiable {
        let id: String
        let name: String
    }

    let directory: URL
    /// In `localizedStandardCompare` order.
    @Published private(set) var presets: [FXPreset] = [] {
        didSet { idsByKey = Dictionary(presets.map { (FXPreset.key(for: $0.name), $0.id) }, uniquingKeysWith: { first, _ in first }) }
    }
    @Published private(set) var newerPresets: [NewerPreset] = [] {
        didSet { newerKeys = Set(newerPresets.map { FXPreset.key(for: $0.name) }) }
    }
    /// Compared names, so a fixed OSC address finds its preset without normalizing every name.
    private var idsByKey: [String: UUID] = [:]
    private var newerKeys = Set<String>()
    /// Each preset's file as read or written, so a rename keeps what this build
    /// does not understand, such as effects from a later build.
    private var records: [UUID: [String: Any]] = [:]

    init(directory: URL) {
        self.directory = directory
        reload()
    }

    func reload() {
        var loaded: [FXPreset] = []
        var newer: [NewerPreset] = []
        records = [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                print("[FX] Skipped unreadable preset \(url.lastPathComponent)")
                continue
            }
            if Self.isFromLaterBuild(record) {
                let name = record["name"] as? String ?? url.deletingPathExtension().lastPathComponent
                newer.append(NewerPreset(id: url.lastPathComponent, name: name))
                continue
            }
            guard let file = try? JSONDecoder().decode(FXPreset.File.self, from: data),
                  url.deletingPathExtension().lastPathComponent == file.id.uuidString,
                  records[file.id] == nil else {
                print("[FX] Skipped unreadable preset \(url.lastPathComponent)")
                continue
            }
            records[file.id] = record
            loaded.append(FXPreset(id: file.id, name: file.name, chain: file.chain))
        }
        presets = Self.sorted(loaded)
        newerPresets = newer.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func isFromLaterBuild(_ record: [String: Any]) -> Bool {
        let version = record["formatVersion"] as? Int ?? 0
        let chainVersion = (record["chain"] as? [String: Any])?["formatVersion"] as? Int ?? 0
        return version > FXPreset.formatVersion || chainVersion > FXChain.formatVersion
    }

    func preset(id: UUID) -> FXPreset? {
        presets.first { $0.id == id }
    }

    /// Case and Unicode normalization do not matter, as for `problem(with:)`.
    func preset(named name: String) -> FXPreset? {
        idsByKey[FXPreset.key(for: name)].flatMap(preset(id:))
    }

    /// Why `name` cannot name a new preset, or `renaming` one, or nil if it can.
    func problem(with name: String, renaming id: UUID? = nil) -> FXPresetNameProblem? {
        let key = FXPreset.key(for: name)
        guard !key.isEmpty else { return .empty }
        if let taken = idsByKey[key], taken != id, let preset = preset(id: taken) {
            return .taken(preset.name)
        }
        if newerKeys.contains(key), let taken = newerPresets.first(where: { FXPreset.key(for: $0.name) == key }) {
            return .taken(taken.name)
        }
        return nil
    }

    @discardableResult
    func save(named name: String, chain: FXChain) throws -> FXPreset {
        if let problem = problem(with: name) { throw problem }
        let preset = FXPreset(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), chain: chain)
        write(preset)
        presets = Self.sorted(presets + [preset])
        return preset
    }

    func overwrite(_ id: UUID, with chain: FXChain) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        var preset = presets[index]
        preset.chain = chain
        write(preset)
        presets[index] = preset
    }

    /// Changes only the stored name, keeping the rest of the file as it was.
    func rename(_ id: UUID, to name: String) throws {
        if let problem = problem(with: name, renaming: id) { throw problem }
        guard let index = presets.firstIndex(where: { $0.id == id }), var record = records[id] else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        record["name"] = trimmed
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) else { return }
        records[id] = record
        FXStorage.write(data, to: url(for: id))
        var renamed = presets
        renamed[index].name = trimmed
        presets = Self.sorted(renamed)
    }

    func delete(_ id: UUID) {
        guard presets.contains(where: { $0.id == id }) else { return }
        records[id] = nil
        presets.removeAll { $0.id == id }
        removeFile(of: id)
    }

    func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    // MARK: - Files

    /// The preset's file as read or written, for an export: what this build
    /// does not understand goes along.
    func fileData(for id: UUID) -> Data? {
        guard let record = records[id] else { return nil }
        return try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
    }

    /// `name`, or the first of "name 2", "name 3"… that no preset has.
    func availableName(for name: String) -> String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard problem(with: base) != nil else { return base }
        var number = 2
        while problem(with: "\(base) \(number)") != nil { number += 1 }
        return "\(base) \(number)"
    }

    enum ImportOutcome {
        case added(FXPreset)
        /// A preset with the same ID, name and effects, left as it is.
        case alreadyPresent(FXPreset)
    }

    /// Adds a preset read from a file, never replacing one: a taken name gets
    /// a number, and a taken ID a new one. The file's ID stays otherwise, so
    /// a mapping that loads it by ID finds it again. The rest of its record is
    /// kept, as a rename keeps it.
    func add(_ file: FXPresetFile.Contents) -> ImportOutcome {
        if let id = file.id, let existing = preset(id: id),
           FXPreset.key(for: existing.name) == FXPreset.key(for: file.name), existing.chain.hasSameContent(as: file.chain) {
            return .alreadyPresent(existing)
        }
        var id = file.id ?? UUID()
        let newerFile = url(for: id).lastPathComponent
        // A later build's file may spell its ID in lowercase; APFS would still overwrite it.
        if records[id] != nil
            || newerPresets.contains(where: { $0.id.caseInsensitiveCompare(newerFile) == .orderedSame }) {
            id = UUID()
        }
        let preset = FXPreset(id: id, name: availableName(for: file.name), chain: file.chain)
        var record = file.record
        record["formatVersion"] = FXPreset.formatVersion
        record["id"] = id.uuidString
        record["name"] = preset.name
        if let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) {
            records[id] = record
            FXStorage.write(data, to: url(for: id))
        } else {
            write(preset)
        }
        presets = Self.sorted(presets + [preset])
        return .added(preset)
    }

    // MARK: - Layouts

    /// Every preset's file, as `fileData(for:)` has it. Those from a later build are not in a layout.
    var layoutState: [JSONValue] {
        presets.compactMap { preset in
            fileData(for: preset.id).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        }
    }

    /// Takes a layout's presets in place of all of them, under the IDs that mappings, cues and chains
    /// know them by. Files from a later build stay, also where the layout has an older one of the same ID.
    func replaceAll(with saved: [JSONValue]) {
        let laterFiles = Set(newerPresets.map { $0.id.lowercased() })
        var kept: [UUID: [String: Any]] = [:]
        var loaded: [FXPreset] = []
        for value in saved {
            guard let data = try? JSONEncoder().encode(value),
                  let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  !Self.isFromLaterBuild(record),
                  let file = try? JSONDecoder().decode(FXPreset.File.self, from: data),
                  kept[file.id] == nil,
                  !laterFiles.contains(url(for: file.id).lastPathComponent.lowercased()) else {
                print("[FX] Skipped an effect preset of the layout")
                continue
            }
            kept[file.id] = record
            loaded.append(FXPreset(id: file.id, name: file.name, chain: file.chain))
            // One that is the same is not written again.
            if let current = records[file.id], (current as NSDictionary).isEqual(to: record) { continue }
            FXStorage.write(data, to: url(for: file.id))
        }
        for id in records.keys where kept[id] == nil { removeFile(of: id) }
        records = kept
        presets = Self.sorted(loaded)
    }

    private func removeFile(of id: UUID) {
        let url = url(for: id)
        FXStorage.queue.async { try? FileManager.default.removeItem(at: url) }
    }

    private func write(_ preset: FXPreset) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(FXPreset.File(id: preset.id, name: preset.name, chain: preset.chain)),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        records[preset.id] = record
        FXStorage.write(data, to: url(for: preset.id))
    }

    private static func sorted(_ presets: [FXPreset]) -> [FXPreset] {
        presets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// Decks 1–4 and Master keep their chains between launches, in
/// `effect-chains.json`, with each scope's current preset and audio source. A chain belongs to its
/// deck number: closing a deck keeps it, and reopening that number brings it back.
/// Effects of kinds this build lacks stay in their chains (`FXChain.unknownEffects`),
/// and so do the fields and parameters of known effects that it cannot read.
@MainActor
final class FXChainAutosave {
    nonisolated static let formatVersion = 1
    static let shared = FXChainAutosave(url: FXStorage.directory.appendingPathComponent("effect-chains.json"))

    let url: URL
    /// The longest a change waits to be written. Changes in the meantime join it.
    let delay: TimeInterval
    /// Chains read at launch, and those of decks closed since.
    private(set) var chains: [FXScope: FXChain] = [:]
    /// The preset last loaded or saved on each scope, for the Effects window's title.
    private(set) var currentPresets: [FXScope: UUID] = [:]
    /// Whose sound each scope reacts to (#131), as `FXAudioSource.path`, where it is not Auto.
    /// One that a later build wrote stays as read until the scope's source is chosen here.
    private(set) var audioSources: [FXScope: String] = [:]
    /// The open chains, from the effect engine.
    var liveChain: (FXScope) -> FXChain? = { _ in nil }
    /// Set while the file is from a later build or unreadable: it is neither
    /// loaded nor replaced until the user first changes a chain.
    private(set) var preservesFile = false
    private var isScheduled = false
    /// Players whose chain was already restored, so a deck renumbered while
    /// open keeps its chain.
    private let restoredPlayers = NSHashTable<AnyObject>.weakObjects()
    #if VJDECK_TESTING
    private(set) var writeCount = 0
    #endif

    private struct File: Encodable {
        let formatVersion = FXChainAutosave.formatVersion
        let chains: [String: FXChain]
        let presets: [String: UUID]
        /// Left out when every scope is on Auto.
        let audio: [String: String]?
    }

    init(url: URL, delay: TimeInterval = 1) {
        self.url = url
        self.delay = delay
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let chainValues = (file?["chains"] as? [String: Any]) ?? [:]
        // A chain from a later build makes the whole file later, as it does for a preset.
        let hasLaterChain = chainValues.values.contains {
            (($0 as? [String: Any])?["formatVersion"] as? Int ?? 0) > FXChain.formatVersion
        }
        guard let file, let version = file["formatVersion"] as? Int, version <= Self.formatVersion,
              !hasLaterChain else {
            print("[FX] Keeping \(url.lastPathComponent) unchanged: it is from a later build or unreadable")
            preservesFile = true
            return
        }
        for (path, value) in chainValues {
            guard let scope = FXScope(path: path), JSONSerialization.isValidJSONObject(value),
                  let chainData = try? JSONSerialization.data(withJSONObject: value),
                  let chain = try? JSONDecoder().decode(FXChain.self, from: chainData) else { continue }
            chains[scope] = chain
        }
        for (path, value) in file["presets"] as? [String: Any] ?? [:] {
            guard let scope = FXScope(path: path), let id = (value as? String).flatMap(UUID.init) else { continue }
            currentPresets[scope] = id
        }
        for (path, value) in file["audio"] as? [String: Any] ?? [:] {
            guard let scope = FXScope(path: path), let source = value as? String else { continue }
            audioSources[scope] = source
        }
    }

    /// The saved chain for a deck's new player, once per player.
    func chainToRestore(for player: AnyObject, deck: Int) -> FXChain? {
        guard !restoredPlayers.contains(player) else { return nil }
        restoredPlayers.add(player)
        return chains[.deck(deck)]
    }

    /// Keeps a closing deck's chain for when its number opens again.
    func remember(_ chain: FXChain, for scope: FXScope) {
        chains[scope] = chain
    }

    func setCurrentPreset(_ id: UUID?, for scope: FXScope) {
        guard currentPresets[scope] != id else { return }
        currentPresets[scope] = id
        scheduleSave()
    }

    func setAudioSource(_ path: String?, for scope: FXScope) {
        guard audioSources[scope] != path else { return }
        audioSources[scope] = path
        scheduleSave()
    }

    /// A deleted preset is no scope's current preset.
    func forgetPreset(_ id: UUID) {
        for (scope, current) in currentPresets where current == id { setCurrentPreset(nil, for: scope) }
    }

    /// Every chain, of closed decks too, with its preset and audio source.
    var layoutState: LayoutState.Effects {
        for scope in FXScope.all {
            if let live = liveChain(scope) { chains[scope] = live }
        }
        func byPath<Value>(_ values: [FXScope: Value]) -> [String: Value] {
            Dictionary(uniqueKeysWithValues: values.map { ($0.key.path, $0.value) })
        }
        return .init(chains: byPath(chains), presets: byPath(currentPresets), audio: byPath(audioSources))
    }

    /// Takes a layout's in place of all of them. `FXMappingEngine.restore` gives the open chains theirs.
    func replaceAll(with saved: LayoutState.Effects) {
        func byScope<Value>(_ values: [String: Value]) -> [FXScope: Value] {
            var result: [FXScope: Value] = [:]
            for (path, value) in values { if let scope = FXScope(path: path) { result[scope] = value } }
            return result
        }
        chains = byScope(saved.chains)
        currentPresets = byScope(saved.presets)
        audioSources = byScope(saved.audio)
        chainDidChange()
    }

    /// Called for every published chain, up to once a frame while a mapping
    /// sweeps: the file is written at most once per `delay`.
    func chainDidChange() {
        preservesFile = false
        scheduleSave()
    }

    private func scheduleSave() {
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.saveIfScheduled() }
    }

    private func saveIfScheduled() {
        guard isScheduled else { return }
        save()
    }

    /// Writes any pending change now and waits for it, as the app quits.
    func flush() {
        if isScheduled { save() }
        FXStorage.flush()
    }

    private func save() {
        isScheduled = false
        guard !preservesFile else { return }
        let state = layoutState
        let file = File(chains: state.chains, presets: state.presets, audio: state.audio.isEmpty ? nil : state.audio)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(file) else { return }
        #if VJDECK_TESTING
        writeCount += 1
        #endif
        FXStorage.write(data, to: url)
    }
}
