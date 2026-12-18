import Foundation

/// The window edits the player's or Master's live chain. Only disclosure and
/// tab selection belong to the window, so closing it cannot stop an effect.
@MainActor
final class EffectsViewModel {
    typealias Target = FXScope

    let engine: FXMappingEngine
    private(set) var targets: [Target] = [.master]
    private(set) var selection: Target = .master
    private(set) var expanded = Set<UUID>()
    var reload: () -> Void = {}
    var updateMarkers: () -> Void = {}
    /// After an edit that keeps the rows, so the preset title can show "(edited)".
    var chainDidChange: () -> Void = {}
    /// After another tab is selected, by the user or because its deck went away.
    var selectionDidChange: () -> Void = {}

    init(engine: FXMappingEngine) {
        self.engine = engine
    }

    /// A window of its own, without live MIDI, OSC or keyboard input.
    convenience init(master: MasterOutputViewModel) {
        self.init(engine: FXMappingEngine(master: master, liveInputsEnabled: false))
    }

    func updateDecks(_ players: [Int: PlayerViewModel]) {
        engine.updateDecks(players)
        targets = players.keys.sorted().map(Target.deck) + [.master]
        if !targets.contains(selection) {
            // As in `select(_:)`: the next tab could not show a pick from the closed one.
            engine.midi.store.clearPendingTargets()
            selection = targets[0]
            selectionDidChange()
        }
        reload()
    }

    func select(_ target: Target) {
        guard targets.contains(target) else { return }
        // A control or preset picked for mapping on the tab left behind stops waiting: the
        // new tab could not show it.
        let changed = target != selection
        if changed { engine.midi.store.clearPendingTargets() }
        selection = target
        reload()
        if changed { selectionDidChange() }
    }

    func chain(for target: Target) -> FXChain {
        engine.chain(for: target) ?? FXChain()
    }

    var chain: FXChain { chain(for: selection) }

    private func edit(rebuild: Bool = false, _ change: (inout [FXInstance]) -> Void) {
        // Mapped values not yet published come first.
        engine.flush()
        var next = chain
        let wasEmpty = next.steps.isEmpty
        change(&next.effects)
        engine.set(next, for: selection)
        // Continuous edits keep the tracking control and scroll position intact.
        if rebuild { reload() }
        else {
            if wasEmpty != next.steps.isEmpty { updateMarkers() }
            chainDidChange()
        }
    }

    // MARK: - Presets

    var currentPreset: FXPreset? { engine.currentPreset(for: selection) }

    /// The current preset's name, "Wash (edited)" once the chain differs, or "Presets".
    var presetTitle: String {
        guard let preset = currentPreset else { return "Presets" }
        return engine.isEdited(selection) ? "\(preset.name) (edited)" : preset.name
    }

    func loadPreset(_ id: UUID) {
        guard engine.loadPreset(id, into: selection) else { return }
        // New effect IDs: the rows are rebuilt, collapsed.
        expanded.removeAll()
        reload()
    }

    /// Saves the chain of `scope`, the tab the name sheet opened on: a deck's
    /// FX button can select another tab while the sheet is up. False if that
    /// deck closed meanwhile.
    @discardableResult
    func savePreset(named name: String, from scope: Target) throws -> Bool {
        guard targets.contains(scope) else { return false }
        try engine.savePreset(named: name, from: scope)
        return true
    }

    /// Stores the scope's chain in the preset if it is still the scope's
    /// current one: a mapped input can load another while the alert is up.
    @discardableResult
    func overwritePreset(_ id: UUID, from scope: Target) -> Bool {
        guard targets.contains(scope), engine.currentPreset(for: scope)?.id == id else { return false }
        engine.overwriteCurrentPreset(from: scope)
        return true
    }

    func renameCurrentPreset(to name: String) throws {
        guard let preset = currentPreset else { return }
        try engine.renamePreset(preset.id, to: name)
    }

    @discardableResult
    func deleteCurrentPreset() -> Int {
        guard let preset = currentPreset else { return 0 }
        return engine.deletePreset(preset.id)
    }

    @discardableResult
    func add(_ definition: FXDefinition) -> UUID {
        let effect = FXInstance(definition)
        if !definition.parameters.isEmpty { expanded.insert(effect.id) }
        edit(rebuild: true) { $0.append(effect) }
        return effect.id
    }

    func remove(_ id: UUID) {
        expanded.remove(id)
        edit(rebuild: true) { $0.removeAll { $0.id == id } }
    }

    /// Insertion index in the original list, as shown by the drop indicator.
    func move(_ id: UUID, to gap: Int) {
        guard let from = chain.effects.firstIndex(where: { $0.id == id }),
              gap != from, gap != from + 1 else { return }
        edit(rebuild: true) { list in
            let effect = list.remove(at: from)
            list.insert(effect, at: gap > from ? gap - 1 : gap)
        }
    }

    func toggleDisclosure(_ id: UUID) {
        if !expanded.insert(id).inserted { expanded.remove(id) }
        reload()
    }

    func update(_ id: UUID, _ change: (inout FXInstance) -> Void) {
        guard let index = chain.effects.firstIndex(where: { $0.id == id }) else { return }
        edit { change(&$0[index]) }
    }

    func reset(_ id: UUID, parameter: String? = nil) {
        guard let index = chain.effects.firstIndex(where: { $0.id == id }) else { return }
        edit(rebuild: true) { list in
            if let parameter { list[index].resetParameter(parameter) }
            else { list[index] = FXInstance(list[index].definition, id: id) }
        }
    }
}
