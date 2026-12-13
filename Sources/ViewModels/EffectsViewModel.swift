import Foundation

/// The window edits the player's or Master's live chain. Only disclosure and
/// tab selection belong to the window, so closing it cannot stop an effect.
@MainActor
final class EffectsViewModel {
    enum Target: Equatable {
        case deck(Int)
        case master

        var title: String {
            switch self {
            case .deck(let number): return "Deck \(number)"
            case .master: return "Master"
            }
        }
    }

    private let master: MasterOutputViewModel
    private var decks: [Int: PlayerViewModel] = [:]
    private(set) var targets: [Target] = [.master]
    private(set) var selection: Target = .master
    private(set) var expanded = Set<UUID>()
    var reload: () -> Void = {}
    var updateMarkers: () -> Void = {}

    init(master: MasterOutputViewModel) {
        self.master = master
    }

    func updateDecks(_ players: [Int: PlayerViewModel]) {
        decks = players
        targets = players.keys.sorted().map(Target.deck) + [.master]
        if !targets.contains(selection) { selection = targets[0] }
        reload()
    }

    func select(_ target: Target) {
        guard targets.contains(target) else { return }
        selection = target
        reload()
    }

    func chain(for target: Target) -> FXChain {
        switch target {
        case .deck(let number): return decks[number]!.fxChain
        case .master: return master.fxChain
        }
    }

    var chain: FXChain { chain(for: selection) }

    private func edit(rebuild: Bool = false, _ change: (inout [FXInstance]) -> Void) {
        var next = chain
        let wasEmpty = next.steps.isEmpty
        change(&next.effects)
        switch selection {
        case .deck(let number): decks[number]?.setFXChain(next)
        case .master: master.setFXChain(next)
        }
        // Continuous edits keep the tracking control and scroll position intact.
        if rebuild { reload() }
        else if wasEmpty != next.steps.isEmpty { updateMarkers() }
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
            if let parameter { list[index].parameters[parameter] = nil }
            else { list[index] = FXInstance(list[index].definition, id: id) }
        }
    }
}
