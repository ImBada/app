import Foundation

/// Every Clips at work, each with a model of its own: its tabs, how its window is set and its inputs.
/// They know from launch which clips are open, also without a window, and share the pictures and downloads.
@MainActor
final class ClipsProfiles: WindowProfiles {
    /// Where `recent` is kept for the next launch.
    static let recentKey = "clipsRecentWindows"

    let libraries: ClipLibraries
    let recent: RecentProfiles
    private var models: [Int: ClipsModel] = [:]
    private let makeModel: (ClipLibrary) -> ClipsModel

    /// `makeModel` makes the model of a library, with the input handler of the mapping store of its number.
    init(libraries: ClipLibraries, defaults: UserDefaults = .standard, makeModel: @escaping (ClipLibrary) -> ClipsModel) {
        self.libraries = libraries
        self.makeModel = makeModel
        recent = RecentProfiles(libraries.all.map(\.id), key: Self.recentKey, defaults: defaults)
        addModels()
    }

    /// Of those that have none yet.
    private func addModels() {
        let new = libraries.all.filter { models[$0.id] == nil }
        MIDIMappingStore.addProfiles(new.map(\.id))
        for library in new {
            let id = library.id
            let model = makeModel(library)
            model.others = { [weak self] in self?.models.values.filter { $0.library.id != id } ?? [] }
            models[id] = model
        }
    }

    /// The model of one that is there.
    func model(_ id: Int) -> ClipsModel {
        guard let model = models[id] else { fatalError("No Clips \(id)") }
        return model
    }

    /// The input handlers of all.
    var handlers: [MIDIViewModel] { models.values.map(\.midi) }

    // MARK: - WindowProfiles

    var names: [(id: Int, name: String)] { libraries.all.map { ($0.id, $0.name) } }

    func problem(with name: String, renaming id: Int?) -> FXPresetNameProblem? { libraries.problem(with: name, renaming: id) }

    /// Adds one with an empty Bank.
    func add() -> Int { add(named: ClipLibrary.firstName) }

    private func add(named name: String) -> Int {
        let id = libraries.add(named: name).id
        addModels()
        recent.add([id])
        return id
    }

    /// Adds a copy with the same tabs and look. Not the inputs: a pad would play the clip of both.
    func duplicate(_ id: Int) -> Int? {
        guard let original = models[id], let name = libraries.library(id)?.name else { return nil }
        let copy = add(named: name)
        models[copy]?.show(copyOf: original)
        return copy
    }

    func rename(_ id: Int, to name: String) { libraries.rename(id, to: name) }

    func delete(_ id: Int) {
        guard let model = models.removeValue(forKey: id) else { return }
        model.willDelete()
        libraries.remove(id)
        recent.remove(id)
        MIDIMappingStore.removeProfile(id)
    }

    // MARK: - Layouts

    var layoutState: [LayoutState.Clips] { libraries.all.compactMap { models[$0.id]?.layoutState } }

    /// Makes them those of a layout. The windows of those it lacks are closed already. Its inputs come with
    /// its other mappings; until then the new ones have none.
    func restore(_ saved: [LayoutState.Clips]) {
        for id in libraries.all.map(\.id) where !saved.contains(where: { $0.id == id }) { delete(id) }
        libraries.arrange(as: saved.map { ($0.id, $0.name) })
        let new = libraries.all.map(\.id).filter { models[$0] == nil }
        addModels()
        recent.add(new)
        for state in saved { models[state.id]?.restore(state) }
    }
}
