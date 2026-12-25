import Foundation

/// The saved cue lists, all in one file (`cue-lists.json` beside the effect chains), read once and
/// written on every change. There is always one. A list this build cannot read, such as one a
/// later build wrote, is not shown but stays in the file as it was.
@MainActor
final class CueListLibrary {
    let url: URL
    private(set) var lists: [CueList] = []
    private(set) var selectedID: UUID
    private var unreadableRecords: [Any] = []

    var selected: CueList { lists.first { $0.id == selectedID } ?? lists[0] }

    init(url: URL = FXStorage.directory.appendingPathComponent("cue-lists.json"), newListSource: TimecodeSource = .generated) {
        self.url = url
        selectedID = UUID()
        load()
        if lists.isEmpty { lists = [CueList(name: "List 1", source: newListSource)] }
        if !lists.contains(where: { $0.id == selectedID }) { selectedID = lists[0].id }
    }

    func select(_ id: UUID) {
        guard id != selectedID, lists.contains(where: { $0.id == id }) else { return }
        selectedID = id
        write()
    }

    func update(_ list: CueList) {
        guard let index = lists.firstIndex(where: { $0.id == list.id }), lists[index] != list else { return }
        lists[index] = list
        write()
    }

    /// Why `name` cannot name a new list, or `renaming` one, or nil if it can. Names compare as
    /// effect preset names do.
    func problem(with name: String, renaming id: UUID? = nil) -> FXPresetNameProblem? {
        let key = FXPreset.key(for: name)
        guard !key.isEmpty else { return .empty }
        return lists.first { $0.id != id && FXPreset.key(for: $0.name) == key }.map { .taken($0.name) }
    }

    /// Adds an empty list and selects it.
    func add(named name: String, source: TimecodeSource) throws {
        if let problem = problem(with: name) { throw problem }
        let list = CueList(name: name.trimmingCharacters(in: .whitespacesAndNewlines), source: source)
        lists.append(list)
        selectedID = list.id
        write()
    }

    /// Adds a list read from a file and selects it. A taken name gets a number: no list is replaced.
    func add(_ list: CueList) {
        var list = list
        let name = list.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = name.isEmpty ? "Imported List" : name
        list.name = base
        var number = 2
        while case .taken? = problem(with: list.name) {
            list.name = "\(base) \(number)"
            number += 1
        }
        lists.append(list)
        selectedID = list.id
        write()
    }

    func rename(_ id: UUID, to name: String) throws {
        if let problem = problem(with: name, renaming: id) { throw problem }
        guard let index = lists.firstIndex(where: { $0.id == id }) else { return }
        lists[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        write()
    }

    /// Deletes a list and selects the one in its place. An empty one takes the last one's.
    func delete(_ id: UUID) {
        guard let index = lists.firstIndex(where: { $0.id == id }) else { return }
        let source = lists.remove(at: index).source
        if lists.isEmpty { lists = [CueList(name: "List 1", source: source)] }
        if selectedID == id { selectedID = lists[min(index, lists.count - 1)].id }
        write()
    }

    /// Replaces every list with a layout's. There is always one: without any nothing changes.
    func replaceAll(with lists: [CueList], selecting id: UUID) {
        guard let first = lists.first else { return }
        self.lists = lists
        selectedID = lists.contains { $0.id == id } ? id : first.id
        write()
    }

    // MARK: - File

    private func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        guard let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let records = file["lists"] as? [Any] else {
            // The next change writes a new file: this one is kept beside it.
            let kept = url.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: kept)
            try? FileManager.default.moveItem(at: url, to: kept)
            print("[Cue List] Could not read \(url.lastPathComponent): kept as \(kept.lastPathComponent)")
            return
        }
        for record in records {
            guard JSONSerialization.isValidJSONObject(record),
                  let data = try? JSONSerialization.data(withJSONObject: record),
                  let list = try? JSONDecoder().decode(CueList.self, from: data),
                  !lists.contains(where: { $0.id == list.id }) else {
                unreadableRecords.append(record)
                continue
            }
            lists.append(list)
        }
        if let id = (file["selected"] as? String).flatMap(UUID.init) { selectedID = id }
    }

    /// Off the main thread, one write after another (`FXStorage`), so the newest lands last.
    private func write() {
        do {
            let written = try lists.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
            let file: [String: Any] = ["selected": selectedID.uuidString, "lists": written + unreadableRecords]
            FXStorage.write(try JSONSerialization.data(withJSONObject: file, options: [.prettyPrinted, .sortedKeys]), to: url)
        } catch {
            print("[Cue List] Could not save the lists: \(error)")
        }
    }
}
