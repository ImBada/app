import Combine
import Foundation

/// A Dashboard with a name (#334): its controls, where they are and what they link to.
final class DashboardProfile {
    static let firstName = "Dashboard"

    /// The number of the store with its input mappings too (`MIDIMappingStore.deck`). A deleted
    /// profile's is not used again: layouts know a profile by it.
    let id: Int
    fileprivate(set) var name: String
    /// Whether MIDI, OSC and keys reach the controls.
    private(set) var isOn: Bool
    private(set) var controls: [DashboardControl]
    /// Controls this build cannot read, such as a later build's kind. They are not shown but stay in
    /// the file as they were.
    fileprivate var unreadControls: [JSONValue]
    fileprivate weak var store: DashboardStore?

    fileprivate init(id: Int, name: String, isOn: Bool = true, controls: [DashboardControl] = [], unreadControls: [JSONValue] = []) {
        self.id = id
        self.name = name
        self.isOn = isOn
        self.controls = controls
        self.unreadControls = unreadControls
    }

    /// Its name where other things are listed too, such as Settings: "Dashboard · Mixer", but not
    /// "Dashboard · Dashboard 2".
    var title: String { name.hasPrefix(Self.firstName) ? name : "\(Self.firstName) · \(name)" }

    func control(_ id: UUID) -> DashboardControl? { controls.first { $0.id == id } }

    func setOn(_ isOn: Bool) {
        guard isOn != self.isOn else { return }
        store?.objectWillChange.send()
        self.isOn = isOn
        store?.scheduleSave()
    }

    /// Replaces the controls: an edit, not a value on the move.
    func set(_ controls: [DashboardControl]) {
        guard controls != self.controls else { return }
        store?.objectWillChange.send()
        self.controls = controls
        store?.scheduleSave()
    }

    fileprivate func replace(name: String, isOn: Bool, controls: [DashboardControl], unreadControls: [JSONValue]) {
        self.name = name
        self.isOn = isOn
        self.controls = controls
        self.unreadControls = unreadControls
    }

    /// Where a knob or fader stands now.
    func setValue(_ value: Float, of id: UUID) {
        guard let index = controls.firstIndex(where: { $0.id == id }), controls[index].value != value else { return }
        controls[index].value = value
        store?.scheduleSave()
    }
}

/// The Dashboard's profiles (#132, #334), in one file (`dashboard.json` beside the effect chains),
/// read once and written soon after a change. The first launch has one, and all can be deleted.
final class DashboardStore: ObservableObject {
    static let shared = DashboardStore(url: FXStorage.directory.appendingPathComponent("dashboard.json"))

    let url: URL
    /// The longest a change waits to be written. A turning knob changes a hundred times a second.
    let delay: TimeInterval
    /// In the order they were added.
    private(set) var profiles: [DashboardProfile] = []
    /// What this build cannot read as a profile, written back as it was.
    private var unreadProfiles: [JSONValue] = []
    private var nextID = MIDIMappingStore.addedDashboards.lowerBound
    private var isScheduled = false
    #if VJDECK_TESTING
    private(set) var writeCount = 0
    #endif

    /// The file as read: each profile, and each control in it, on its own.
    private struct File: Decodable {
        struct Profile: Decodable {
            let id: Int
            let name: String
            let isOn: Bool?
            let controls: [JSONValue]
        }

        var profiles: [JSONValue]?
        var nextID: Int?
        /// Before profiles (format 1): the only Dashboard's.
        var controls: [JSONValue]?
    }

    /// The file as written.
    private struct Contents: Encodable, Sendable {
        struct Profile: Encodable, Sendable {
            let id: Int
            let name: String
            let isOn: Bool
            let controls: [DashboardControl]
            let unreadControls: [JSONValue]

            private enum CodingKeys: String, CodingKey { case id, name, isOn, controls }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(id, forKey: .id)
                try container.encode(name, forKey: .name)
                try container.encode(isOn, forKey: .isOn)
                var records = container.nestedUnkeyedContainer(forKey: .controls)
                for control in controls { try records.encode(control) }
                for record in unreadControls { try records.encode(record) }
            }
        }

        let profiles: [Profile]
        let unreadProfiles: [JSONValue]
        let nextID: Int

        private enum CodingKeys: String, CodingKey { case formatVersion, profiles, nextID }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(2, forKey: .formatVersion)
            try container.encode(nextID, forKey: .nextID)
            var records = container.nestedUnkeyedContainer(forKey: .profiles)
            for profile in profiles { try records.encode(profile) }
            for record in unreadProfiles { try records.encode(record) }
        }
    }

    init(url: URL, delay: TimeInterval = 1) {
        self.url = url
        self.delay = delay
        if !load() { insert(DashboardProfile(id: MIDIMappingStore.dashboardDeck, name: DashboardProfile.firstName)) }
    }

    func profile(_ id: Int) -> DashboardProfile? { profiles.first { $0.id == id } }

    /// The control with that ID, whichever profile it is in.
    func control(_ id: UUID) -> DashboardControl? { profiles.lazy.compactMap { $0.control(id) }.first }

    // MARK: - Profiles

    /// Why `name` cannot name a new profile, or `renaming` one, or nil if it can. Names compare as
    /// effect preset names do.
    func problem(with name: String, renaming id: Int? = nil) -> FXPresetNameProblem? {
        let key = FXPreset.key(for: name)
        guard !key.isEmpty else { return .empty }
        return profiles.first { $0.id != id && FXPreset.key(for: $0.name) == key }.map { .taken($0.name) }
    }

    /// Adds a profile named `name`, or with a number after it where that is taken.
    @discardableResult
    func add(named name: String, controls: [DashboardControl] = []) -> DashboardProfile {
        var free = name
        var number = 2
        while problem(with: free) != nil {
            free = "\(name) \(number)"
            number += 1
        }
        let profile = DashboardProfile(id: nextID, name: free, controls: controls)
        nextID += 1
        objectWillChange.send()
        insert(profile)
        scheduleSave()
        return profile
    }

    func rename(_ id: Int, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let profile = profile(id), profile.name != name, problem(with: name, renaming: id) == nil else { return }
        objectWillChange.send()
        profile.name = name
        scheduleSave()
    }

    func remove(_ id: Int) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        objectWillChange.send()
        profiles.remove(at: index)
        scheduleSave()
    }

    /// Every profile, as a layout keeps it.
    var layoutState: [LayoutState.Dashboard] {
        profiles.map { profile in
            let controls = profile.controls.compactMap { Self.decode(JSONValue.self, from: $0) }
            return .init(id: profile.id, name: profile.name, isOn: profile.isOn, controls: controls + profile.unreadControls)
        }
    }

    /// Makes the profiles those of a layout, in its order. One that is there already stays the same
    /// object.
    func replaceAll(with saved: [LayoutState.Dashboard]) {
        objectWillChange.send()
        let old = profiles
        profiles = []
        for record in saved where MIDIMappingStore.isDashboard(record.id) && profile(record.id) == nil {
            let (controls, unread) = Self.controls(from: record.controls)
            if let profile = old.first(where: { $0.id == record.id }) {
                profile.replace(name: record.name, isOn: record.isOn, controls: controls, unreadControls: unread)
                profiles.append(profile)
            } else {
                insert(DashboardProfile(id: record.id, name: record.name, isOn: record.isOn, controls: controls, unreadControls: unread))
            }
        }
        nextID = max(nextID, (profiles.map(\.id).max() ?? 0) + 1)
        scheduleSave()
    }

    private func insert(_ profile: DashboardProfile) {
        profile.store = self
        profiles.append(profile)
    }

    // MARK: - File

    /// False without a file that this build can read.
    private func load() -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.profiles != nil || file.controls != nil else {
            // The next change writes a new file: this one is kept beside it.
            let kept = url.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: kept)
            try? FileManager.default.moveItem(at: url, to: kept)
            print("[Dashboard] Could not read \(url.lastPathComponent): kept as \(kept.lastPathComponent)")
            return false
        }
        if let controls = file.controls {
            insert(id: MIDIMappingStore.dashboardDeck, name: DashboardProfile.firstName, records: controls)
        }
        for record in file.profiles ?? [] {
            guard let profile = Self.decode(File.Profile.self, from: record), MIDIMappingStore.isDashboard(profile.id),
                  self.profile(profile.id) == nil else {
                unreadProfiles.append(record)
                continue
            }
            insert(id: profile.id, name: profile.name, isOn: profile.isOn ?? true, records: profile.controls)
        }
        nextID = max(file.nextID ?? 0, nextID, (profiles.map(\.id).max() ?? 0) + 1)
        return true
    }

    private func insert(id: Int, name: String, isOn: Bool = true, records: [JSONValue]) {
        let (controls, unread) = Self.controls(from: records)
        insert(DashboardProfile(id: id, name: name, isOn: isOn, controls: controls, unreadControls: unread))
    }

    /// The controls this build can read, and the records of the rest.
    private static func controls(from records: [JSONValue]) -> ([DashboardControl], unread: [JSONValue]) {
        var controls: [DashboardControl] = []
        var unread: [JSONValue] = []
        for record in records {
            if let control = decode(DashboardControl.self, from: record) { controls.append(control) } else { unread.append(record) }
        }
        return (controls.separated, unread)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from record: some Encodable) -> T? {
        try? JSONDecoder().decode(type, from: JSONEncoder().encode(record))
    }

    fileprivate func scheduleSave() {
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.saveIfScheduled() }
    }

    private func saveIfScheduled() {
        guard isScheduled else { return }
        isScheduled = false
        #if VJDECK_TESTING
        writeCount += 1
        #endif
        // Off the main thread, which a knob on the move would hold up every second, and one write
        // after another, so the newest lands last.
        let contents = Contents(
            profiles: profiles.map {
                Contents.Profile(id: $0.id, name: $0.name, isOn: $0.isOn, controls: $0.controls, unreadControls: $0.unreadControls)
            },
            unreadProfiles: unreadProfiles, nextID: nextID
        )
        FXStorage.write(to: url) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try encoder.encode(contents)
        }
    }

    /// Writes any pending change now and waits for it, as the app quits.
    func flush() {
        saveIfScheduled()
        FXStorage.flush()
    }
}
