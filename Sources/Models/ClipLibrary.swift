import Combine
import Foundation

/// The Clips window's tabs with their clips, all in one file (`clips.json` beside the cue lists),
/// read once and written on every change. There is always a tab. One this build cannot read, such
/// as one of a kind that a later build has, is not shown but stays in the file as it was.
final class ClipLibrary {
    static let shared = ClipLibrary()
    static let selectedKey = "clipsSelectedTab"

    let url: URL
    private let defaults: UserDefaults
    private(set) var tabs: [ClipTab] = []
    /// The tab shown. Kept outside of the file: it changes much more often than the clips do.
    private(set) var selectedID: UUID
    private var unreadTabs: [JSONValue] = []
    /// Sent after anything above changed.
    let changes = PassthroughSubject<Void, Never>()

    init(url: URL = FXStorage.directory.appendingPathComponent("clips.json"), defaults: UserDefaults = .standard) {
        self.url = url
        self.defaults = defaults
        selectedID = defaults.string(forKey: Self.selectedKey).flatMap(UUID.init) ?? UUID()
        load()
        keepOneTab()
    }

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
            // The next change writes a new file: this one is kept beside it.
            let kept = url.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: kept)
            try? FileManager.default.moveItem(at: url, to: kept)
            print("[Clips] Could not read \(url.lastPathComponent): kept as \(kept.lastPathComponent)")
            return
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

    private func saveSelection() { defaults.set(selectedID.uuidString, forKey: Self.selectedKey) }

    private func didChange() {
        let contents = Contents(tabs: tabs, unread: unreadTabs)
        FXStorage.write(to: url) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try encoder.encode(contents)
        }
        changes.send()
    }
}
