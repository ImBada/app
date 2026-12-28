import Combine
import Foundation

/// One Clips: its name, and its tabs with their clips, all in one file (`clips.json` beside the cue
/// lists), read once and written on every change. There is always a tab. One this build cannot read, such
/// as one of a kind that a later build has, is not shown but stays in the file as it was. `ClipLibraries`
/// has every Clips.
final class ClipLibrary {
    static let firstName = "Clips"
    static let selectedKey = "clipsSelectedTab"

    /// The number of the store with its input mappings too (`MIDIMappingStore.deck`). A deleted one's is
    /// not used again: layouts know a Clips by it.
    let id: Int
    fileprivate(set) var name: String
    let url: URL
    private let defaults: UserDefaults
    private(set) var tabs: [ClipTab] = []
    /// The tab shown. Kept outside of the file: it changes much more often than the clips do.
    private(set) var selectedID: UUID
    private var unreadTabs: [JSONValue] = []
    /// It was deleted: what still comes, such as files that were being read, is not written.
    private var isDeleted = false
    /// Sent after anything above changed.
    let changes = PassthroughSubject<Void, Never>()

    init(id: Int = MIDIMappingStore.clipsDeck, name: String = firstName, url: URL, defaults: UserDefaults = .standard) {
        self.id = id
        self.name = name
        self.url = url
        self.defaults = defaults
        selectedID = defaults.string(forKey: Self.key(Self.selectedKey, id)).flatMap(UUID.init) ?? UUID()
        load()
        keepOneTab()
    }

    /// What is kept for each Clips under `name`. The first one's keep the names from before there were more.
    static func key(_ name: String, _ id: Int) -> String { id == MIDIMappingStore.clipsDeck ? name : "\(name)_\(id)" }

    static func fileName(of id: Int) -> String { id == MIDIMappingStore.clipsDeck ? "clips.json" : "clips-\(id).json" }

    /// Its name where other things are listed too, such as Settings: "Clips · Logos", but not "Clips · Clips 2".
    var title: String { name.hasPrefix(Self.firstName) ? name : "\(Self.firstName) · \(name)" }

    private func keepOneTab() {
        if tabs.isEmpty { tabs = [ClipTab(name: "Bank 1")] }
        if !tabs.contains(where: { $0.id == selectedID }) { selectedID = tabs[0].id }
    }

    var selected: ClipTab { tab(selectedID) ?? tabs[0] }
    func tab(_ id: UUID) -> ClipTab? { tabs.first { $0.id == id } }
    var clips: [Clip] { tabs.flatMap(\.allClips) }

    func clip(_ id: UUID) -> Clip? {
        for tab in tabs { if let place = tab.place(of: id) { return tab.clip(at: place) } }
        return nil
    }

    /// The tab that has the clip.
    func tab(of clip: UUID) -> ClipTab? { tabs.first { $0.place(of: clip) != nil } }

    // MARK: - Tabs

    func select(_ id: UUID) {
        guard id != selectedID, tab(id) != nil else { return }
        selectedID = id
        saveSelection()
        changes.send()
    }

    /// The tab that is `offset` after the one shown, round and round.
    func select(offset: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedID }) else { return }
        select(tabs[((index + offset) % tabs.count + tabs.count) % tabs.count].id)
    }

    /// Why `name` cannot name a new tab, or `renaming` one, or nil if it can.
    func problem(with name: String, renaming id: UUID? = nil) -> FXPresetNameProblem? {
        let key = FXPreset.key(for: name)
        guard !key.isEmpty else { return .empty }
        return tabs.first { $0.id != id && FXPreset.key(for: $0.name) == key }.map { .taken($0.name) }
    }

    /// Adds an empty tab at the end, "Bank 2", and shows it. `rows`: the decks of a Matrix.
    @discardableResult
    func addTab(_ kind: ClipTab.Kind = .bank, rows: [Int] = []) -> UUID {
        var number = 1
        while problem(with: "\(kind.title) \(number)") != nil { number += 1 }
        return insert(ClipTab(kind: kind, name: "\(kind.title) \(number)", rows: rows), at: tabs.count)
    }

    /// Adds a copy after the tab and shows it.
    @discardableResult
    func duplicateTab(_ id: UUID) -> UUID? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        var number = 2
        while problem(with: "\(tabs[index].name) \(number)") != nil { number += 1 }
        return insert(tabs[index].copy(named: "\(tabs[index].name) \(number)"), at: index + 1)
    }

    private func insert(_ tab: ClipTab, at index: Int) -> UUID {
        tabs.insert(tab, at: index)
        selectedID = tab.id
        saveSelection()
        didChange()
        return tab.id
    }

    func renameTab(_ id: UUID, to name: String) {
        guard problem(with: name, renaming: id) == nil else { return }
        edit(id) { $0.name = name.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Deletes a tab and shows the one in its place. An empty Bank takes the last one's.
    func deleteTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index)
        if selectedID == id, !tabs.isEmpty { selectedID = tabs[min(index, tabs.count - 1)].id }
        keepOneTab()
        saveSelection()
        didChange()
    }

    /// Puts a tab before the one at `index`, counted as they are now.
    func moveTab(_ id: UUID, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }), from != index, from + 1 != index else { return }
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: min(index > from ? index - 1 : index, tabs.count))
        didChange()
    }

    func setDeck(_ number: Int, of id: UUID) { edit(id) { $0.deck = number } }

    // MARK: - Clips

    /// Adds clips to the tab at a place, as `ClipTab.put` does.
    func add(_ clips: [Clip], to id: UUID, at place: ClipPlace? = nil) {
        guard !clips.isEmpty else { return }
        edit(id) { $0.put(clips, at: place) }
    }

    /// Moves a clip to a place of the tab, counted as they are now, wherever it was. In a Matrix it
    /// takes the place: of a clip of the same tab, which goes where this one was, else instead of it.
    func move(_ clip: UUID, to id: UUID, at place: ClipPlace? = nil) {
        guard let source = tabs.firstIndex(where: { $0.place(of: clip) != nil }), let from = tabs[source].place(of: clip),
              let moved = tabs[source].clip(at: from), let target = tab(id), target.hasRoom(at: place),
              tabs[source].id != id || from != place else { return }
        guard tabs[source].id == id else {
            tabs[source].set(nil, at: from)
            // Both at once: a file between the two would have lost it.
            return edit(id) { $0.put([moved], at: place) }
        }
        edit(id) { tab in
            switch (from, place) {
            case (.matrix, let place?):
                tab.set(tab.clip(at: place), at: from)
                tab.set(moved, at: place)
            case (.bank(let old), _):
                var index = tab.clips.count
                if case .bank(let place)? = place { index = min(place, index) }
                tab.set(nil, at: from)
                tab.put([moved], at: .bank(old < index ? index - 1 : index))
            default: break
            }
        }
    }

    func remove(_ clip: UUID) {
        guard let tab = tab(of: clip), let place = tab.place(of: clip) else { return }
        edit(tab.id) { $0.set(nil, at: place) }
    }

    func editClip(_ id: UUID, _ change: (inout Clip) -> Void) {
        guard let tab = tab(of: id), let place = tab.place(of: id), var clip = tab.clip(at: place) else { return }
        change(&clip)
        edit(tab.id) { $0.set(clip, at: place) }
    }

    // MARK: - Rows and columns of a Matrix

    func addRow(_ deck: Int, to id: UUID) { edit(id) { $0.addRow(deck) } }
    func removeRow(_ deck: Int, from id: UUID) { edit(id) { $0.removeRow(deck) } }
    /// Before the column at `index`, at the end without one.
    func addColumn(to id: UUID, at index: Int? = nil) { edit(id) { $0.addColumn(at: index) } }
    func removeColumn(_ index: Int, from id: UUID) { edit(id) { $0.removeColumn(index) } }
    /// Takes the clips at these places away.
    func clear(_ places: [ClipPlace], of id: UUID) {
        guard tab(id)?.kind == .matrix else { return }
        edit(id) { tab in for place in places { tab.set(nil, at: place) } }
    }

    private func edit(_ id: UUID, _ change: (inout ClipTab) -> Void) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        var tab = tabs[index]
        change(&tab)
        guard tab != tabs[index] else { return }
        tabs[index] = tab
        didChange()
    }

    // MARK: - Layouts

    /// Every tab as in the file, those this build cannot read too.
    var records: [JSONValue] {
        tabs.compactMap { try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode($0)) } + unreadTabs
    }

    /// Replaces every tab with a layout's.
    func replaceAll(with records: [JSONValue], selecting id: UUID?) {
        tabs = []
        unreadTabs = []
        read(records)
        if let id { selectedID = id }
        keepOneTab()
        saveSelection()
        didChange()
    }

    /// Replaces every tab with copies of another library's, and shows the one that it shows.
    func replaceAll(withCopyOf other: ClipLibrary) {
        tabs = other.tabs.map { $0.copy(named: $0.name) }
        if let index = other.tabs.firstIndex(where: { $0.id == other.selectedID }) { selectedID = tabs[index].id }
        saveSelection()
        didChange()
    }

    // MARK: - File

    private struct File: Codable {
        var formatVersion = 1
        var tabs: [JSONValue]
    }

    private struct Contents: Encodable, Sendable {
        let tabs: [ClipTab]
        let unread: [JSONValue]

        private enum CodingKeys: String, CodingKey { case formatVersion, tabs }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(1, forKey: .formatVersion)
            var records = container.nestedUnkeyedContainer(forKey: .tabs)
            for tab in tabs { try records.encode(tab) }
            for record in unread { try records.encode(record) }
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else {
            return FXStorage.setAside(url, for: "Clips")
        }
        read(file.tabs)
    }

    private func read(_ records: [JSONValue]) {
        for record in records {
            guard let data = try? JSONEncoder().encode(record), let tab = try? JSONDecoder().decode(ClipTab.self, from: data),
                  self.tab(tab.id) == nil else {
                unreadTabs.append(record)
                continue
            }
            tabs.append(tab)
        }
    }

    private func saveSelection() {
        if !isDeleted { defaults.set(selectedID.uuidString, forKey: Self.key(Self.selectedKey, id)) }
    }

    /// Nothing of it is kept.
    fileprivate func delete() {
        isDeleted = true
        FXStorage.remove(url)
        defaults.removeObject(forKey: Self.key(Self.selectedKey, id))
    }

    private func didChange() {
        defer { changes.send() }
        guard !isDeleted else { return }
        let contents = Contents(tabs: tabs, unread: unreadTabs)
        FXStorage.write(to: url) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try encoder.encode(contents)
        }
    }
}

/// Every Clips. Their names and order are in one file (`clips-windows.json`), read once and written on
/// every change, and the tabs of each in one of its own (`clips.json`, `clips-1001.json`). The first launch
/// has one, and all can be deleted.
final class ClipLibraries: ObservableObject {
    static let shared = ClipLibraries(directory: FXStorage.directory)

    private let directory: URL
    private let defaults: UserDefaults
    /// In the order they were added.
    private(set) var all: [ClipLibrary] = []
    /// What this build cannot read as one, written back as it was.
    private var unread: [JSONValue] = []
    private var nextID = MIDIMappingStore.addedClips.lowerBound

    init(directory: URL, defaults: UserDefaults = .standard) {
        self.directory = directory
        self.defaults = defaults
        // Before there could be more, only its tabs were in a file.
        if !load() {
            insert(MIDIMappingStore.clipsDeck, ClipLibrary.firstName)
            // The files of those in a list that could not be read stay theirs.
            let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            let ids = files.compactMap { Int($0.dropFirst("clips-".count).dropLast(".json".count)) }.filter(MIDIMappingStore.isClips)
            nextID = max(nextID, (ids.max() ?? 0) + 1)
        }
    }

    func library(_ id: Int) -> ClipLibrary? { all.first { $0.id == id } }
    /// The tab with that ID, whichever it is in.
    func tab(_ id: UUID) -> ClipTab? { all.lazy.compactMap { $0.tab(id) }.first }

    /// Why `name` cannot name a new one, or `renaming` one, or nil if it can.
    func problem(with name: String, renaming id: Int? = nil) -> FXPresetNameProblem? {
        let key = FXPreset.key(for: name)
        guard !key.isEmpty else { return .empty }
        return all.first { $0.id != id && FXPreset.key(for: $0.name) == key }.map { .taken($0.name) }
    }

    /// Adds one named `name`, or with a number after it where that is taken.
    func add(named name: String) -> ClipLibrary {
        var free = name
        var number = 2
        while problem(with: free) != nil {
            free = "\(name) \(number)"
            number += 1
        }
        objectWillChange.send()
        let library = insert(nextID, free)
        nextID += 1
        save()
        return library
    }

    func rename(_ id: Int, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let library = library(id), library.name != name, problem(with: name, renaming: id) == nil else { return }
        objectWillChange.send()
        library.name = name
        save()
        library.changes.send()
    }

    func remove(_ id: Int) {
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        objectWillChange.send()
        all.remove(at: index).delete()
        save()
    }

    /// Makes them those of a layout, by its names and in its order. The ones it lacks were removed. Their
    /// tabs come with `ClipLibrary.replaceAll`. One that is there already stays the same object.
    func arrange(as saved: [(id: Int, name: String)]) {
        objectWillChange.send()
        let old = all
        all = []
        for (id, name) in saved where MIDIMappingStore.isClips(id) && library(id) == nil {
            if let library = old.first(where: { $0.id == id }) {
                library.name = name
                all.append(library)
            } else {
                insert(id, name)
            }
        }
        nextID = max(nextID, (all.map(\.id).max() ?? 0) + 1)
        save()
    }

    @discardableResult
    private func insert(_ id: Int, _ name: String) -> ClipLibrary {
        let library = ClipLibrary(id: id, name: name, url: directory.appendingPathComponent(ClipLibrary.fileName(of: id)), defaults: defaults)
        all.append(library)
        return library
    }

    // MARK: - File

    private var url: URL { directory.appendingPathComponent("clips-windows.json") }

    private struct Entry: Codable {
        let id: Int
        let name: String
    }

    private struct File: Codable {
        var formatVersion = 1
        var nextID: Int
        var clips: [JSONValue]
    }

    /// False without a file that this build can read.
    private func load() -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else {
            FXStorage.setAside(url, for: "Clips")
            return false
        }
        for record in file.clips {
            guard let entry = try? JSONDecoder().decode(Entry.self, from: JSONEncoder().encode(record)), MIDIMappingStore.isClips(entry.id),
                  library(entry.id) == nil else {
                unread.append(record)
                continue
            }
            insert(entry.id, entry.name)
        }
        nextID = max(file.nextID, nextID, (all.map(\.id).max() ?? 0) + 1)
        return true
    }

    private func save() {
        let entries = all.map { Entry(id: $0.id, name: $0.name) }
        let (unread, nextID) = (unread, nextID)
        FXStorage.write(to: url) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let records = try entries.map { try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode($0)) }
            return try encoder.encode(File(nextID: nextID, clips: records + unread))
        }
    }
}
