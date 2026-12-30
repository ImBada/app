import Combine
import Foundation

/// What the cues of one time change on a chain: its preset loads first, then its effects turn on
/// or off, all of them before single ones.
struct FXCueChange: Equatable {
    enum Load: Equatable {
        case preset(UUID)
        /// No preset: an empty chain.
        case nothing
    }
    var load: Load?
    var turnsAllOff = false
    var states: [CueEffect: Bool] = [:]
}

/// The live chains of every deck, mini deck and Master, for the Effects window and for
/// effect mappings. A knob sends hundreds of messages a second; each one only
/// changes a value in a working copy of its chain. The copy is published,
/// with one `FXChain.prepare()`, at most once a frame, so the render thread
/// receives values and never looks anything up.
@MainActor
final class FXMappingEngine {
    /// The shortest interval between two publishes of mapped values, one frame at 120 Hz.
    static let publishInterval: UInt64 = 8_333_333

    /// The Effects window's mapping surface: learns, and decodes inputs for `apply`.
    let midi: MIDIViewModel
    private let master: MasterOutputViewModel
    private(set) var decks: [Int: PlayerViewModel] = [:]
    /// Nil for engines of their own, such as in tests and previews.
    let presets: FXPresetLibrary?
    let autosave: FXChainAutosave?
    /// The sound each scope's effects react to (#131).
    let audio: FXAudioModel
    /// The web pages that effects show. Nil in tests, previews and builds without the Web Browser.
    let pages: FXPageModel?
    /// Sent after mapped values reach a chain, so the Effects window can show them.
    let published = PassthroughSubject<FXScope, Never>()
    /// Sent once a chain has other effects, or in another order.
    let restructured = PassthroughSubject<FXScope, Never>()
    /// Sent whenever chains can be other than they were, whoever changed them. The Dashboard shows
    /// their values.
    let changed = PassthroughSubject<Void, Never>()

    private struct Effect: Hashable {
        let kindID: String
        let number: Int
    }
    /// (kind, number) → index, for one chain structure.
    private struct Lookup {
        var structureVersion: UInt64 = 0
        var indices: [Effect: Int] = [:]
    }
    private var lookups: [FXScope: Lookup] = [:]
    private struct Working {
        let structureVersion: UInt64
        var effects: [FXInstance]
    }
    /// Values changed since the last publish.
    private var working: [FXScope: Working] = [:]
    private struct HeldControl: Hashable {
        let scope: FXScope
        let effect: UUID
        let control: FXControl
    }
    private struct Hold {
        var before: Float
        /// The buttons that are down, the last one pressed at the end, and what each holds it at.
        var buttons: [(press: Press, value: Float)] = []
    }
    /// Controls of effect instances that Hold buttons keep on or at a value, with the value
    /// from before the first press, restored when the last button is released.
    /// Release finds the instance wherever it is then, and nothing if it is
    /// gone, so an effect removed and added again while a button is down, or
    /// two Blurs swapped, keep their own state.
    private var holds: [HeldControl: Hold] = [:]
    /// A Hold button.
    enum HoldSource: Hashable {
        /// A mapped one: a target has at most one mapping of each input kind.
        /// Calls without an input kind share one button per target.
        case input(MappingInputKind?)
        /// One of the Dashboard's (#132).
        case dashboard(UUID)
    }
    private struct Press: Hashable {
        let target: FXMappingTarget
        let source: HoldSource
    }
    /// The instance each Hold button still down holds. A press that
    /// found no effect holds nothing, and its release does nothing.
    private var presses: [Press: UUID] = [:]
    /// Parsed fixed OSC addresses. Senders repeat a few addresses many times a second.
    private var fixedAddresses: [String: FXFixedAddress] = [:]
    private var loggedAddresses = Set<String>()
    /// Where a dropdown's pattern (#241) goes on from when the option is set. Tests set their own.
    var beatClock = BeatClock.shared
    /// Fixed preset addresses and names that matched no preset, logged once each.
    private var loggedPresetNames = Set<String>()
    private var publishScheduled = false
    /// Effects whose On/Off waits for a beat or bar (#243), with what it will be.
    private var waitingOn: [FXScope: [UUID: Bool]] = [:]
    /// A preset waiting to load, with its chain as it will be: the renderer has it already.
    private struct WaitingPreset {
        let id: UUID
        let chain: FXChain
    }
    private var waitingPresets: [FXScope: WaitingPreset] = [:]
    /// Each waiting scope's chain once its wait is over.
    private var nextChains: [FXScope: FXChain] = [:]
    /// Chains the renderer has for cues whose time is near.
    private struct ArmedCue {
        let change: FXCueChange
        /// The preset's chain. Without one the cue changes what is there, and follows its edits.
        let loaded: FXChain?
        var chain: FXChain
        let moment: BeatMoment
    }
    private var armedCues: [FXScope: ArmedCue] = [:]
    /// Whether no chain is there (`setDisabled`).
    private(set) var isDisabled: Bool
    /// Sent after `isDisabled` has changed.
    let availabilityChanged = PassthroughSubject<Void, Never>()
    /// The app's engine follows the open decks (AppDelegate).
    var deckSubscription: AnyCancellable?
    private var masterSubscription: AnyCancellable?
    private var lastPublishAt: UInt64 = 0
    #if VJDECK_TESTING
    private(set) var publishCount = 0
    private(set) var publishNanoseconds: UInt64 = 0
    #endif

    init(master: MasterOutputViewModel, liveInputsEnabled: Bool = true,
         presets: FXPresetLibrary? = nil, autosave: FXChainAutosave? = nil, microphone: FXMicrophone? = nil,
         pages: FXPageModel? = nil, isDisabled: Bool = false) {
        self.master = master
        self.isDisabled = isDisabled
        master.setFXDisabled(isDisabled)
        self.pages = pages
        self.presets = presets
        self.autosave = autosave
        audio = FXAudioModel(master: master, storage: autosave, microphone: microphone)
        midi = MIDIViewModel(deck: MIDIMappingStore.effectsDeck, liveInputsEnabled: liveInputsEnabled)
        midi.onEffect = { [weak self] target, event, input in self?.apply(event, to: target, from: input) }
        midi.onPreset = { [weak self] target in self?.pressPreset(target.id, into: target.scope) }
        midi.onUnmappedOSC = { [weak self] message in self?.receiveFixedOSC(message) }
        audio.listens = { [weak self] scope in self?.chain(for: scope)?.listensForSound == true }
        if let autosave {
            autosave.liveChain = { [weak self] scope in self?.keptChain(for: scope) }
            // The engine starts before Master's window, so before its first frame.
            if let chain = autosave.chains[.master] { master.setFXChain(chain) }
        }
        if pages != nil {
            // Sent before the value is stored.
            masterSubscription = master.$isActive.sink { [weak self] in self?.showPages(in: .master, isShown: $0) }
        }
    }

    /// Gives the pages what the scope's chains show: its own, or `chain` that is about to take its
    /// place, and the one that waits. Master's chain runs only while its window is open.
    private func showPages(of chain: FXChain? = nil, in scope: FXScope, isShown: Bool = true) {
        guard let pages else { return }
        guard isShown, let chain = chain ?? self.chain(for: scope) else { return pages.set([], in: scope) }
        pages.set(chain.pages, next: (nextChains[scope] ?? armedCues[scope]?.chain)?.pages ?? [], in: scope)
    }

    /// A deck's chain belongs to its number: a closing deck's chain is kept,
    /// and a new player under that number starts with it.
    func updateDecks(_ players: [Int: PlayerViewModel]) {
        // A Hold button still down on a chain that is leaving ends now, while its player is
        // here to take the state from before the press: its release would find no chain, and
        // the held value would be saved for the number.
        let leaving = Set(decks.compactMap { number, player in players[number] === player ? nil : FXScope.deck(number) })
        // So does what waits for a beat on it.
        settle(leaving)
        // Before a new player gets its chain.
        for player in players.values { player.setFXDisabled(isDisabled) }
        if let autosave {
            for (number, player) in decks where players[number] !== player {
                autosave.remember(player.fxChain, for: .deck(number))
            }
            for (number, player) in players where decks[number] !== player {
                if let chain = autosave.chainToRestore(for: player, deck: number) { player.setFXChain(chain) }
            }
        }
        let old = decks
        decks = players
        audio.updateDecks(players)
        for number in Set(old.keys).union(players.keys) where old[number] !== players[number] { showPages(in: .deck(number)) }
        changed.send()
    }

    /// Ends what is held or waits on those chains, and publishes what is not yet.
    private func settle(_ scopes: Set<FXScope>) {
        for press in presses.keys where scopes.contains(press.target.scope) { endHold(press) }
        flush()
        for scope in scopes {
            for id in (waitingOn.removeValue(forKey: scope) ?? [:]).keys { quantizer.cancel(.effect(scope, id)) }
            if waitingPresets.removeValue(forKey: scope) != nil { quantizer.cancel(.preset(scope)) }
            nextChains[scope] = nil
            armedCues[scope] = nil
        }
    }

    // MARK: - Disable FX

    /// Settings' Disable FX. No chain is there while it is on, as if its deck were closed: nothing
    /// draws, listens to sound or opens a web page, and no input, cue or window reaches one. The
    /// decks and Master keep theirs as they are, which come back once it is off.
    func setDisabled(_ isDisabled: Bool) {
        guard isDisabled != self.isDisabled else { return }
        let scopes = decks.keys.map(FXScope.deck) + [.master]
        if isDisabled {
            midi.cancelMapping()
            settle(Set(scopes))
            // The cues' editor still lists their effects, as it does a closed deck's.
            for scope in scopes { keptChain(for: scope).map { autosave?.remember($0, for: scope) } }
        }
        self.isDisabled = isDisabled
        for scope in scopes {
            // First, as in `set(_:for:)`.
            showPages(in: scope, isShown: scope != .master || master.isActive)
            switch scope {
            case .deck(let number): decks[number]?.setFXDisabled(isDisabled)
            case .master: master.setFXDisabled(isDisabled)
            }
            audio.chainDidChange(for: scope)
            restructured.send(scope)
            published.send(scope)
        }
        changed.send()
        availabilityChanged.send()
    }

    /// Nil while the scope's deck is closed, or FX is disabled.
    func chain(for scope: FXScope) -> FXChain? { isDisabled ? nil : keptChain(for: scope) }

    /// The scope's chain, FX disabled or not.
    private func keptChain(for scope: FXScope) -> FXChain? {
        switch scope {
        case .deck(let number): return decks[number]?.fxChain
        case .master: return master.fxChain
        }
    }

    /// Publishes a chain built from the latest one. Call `flush()` first, as
    /// the Effects window does, so pending mapped values are part of it.
    func set(_ chain: FXChain, for scope: FXScope) {
        guard !isDisabled else { return }
        // An edit made while something waits stays once the wait is over.
        nextChains[scope] = chainAfterWait(from: chain, in: scope)
        if let armed = armedCues[scope], armed.loaded == nil {
            armedCues[scope]?.chain = turned(chain, to: states(after: armed.change, in: chain), in: scope)
        }
        let isRestructured = self.chain(for: scope)?.structureVersion != chain.structureVersion
        let next = nextChains[scope].flatMap { next in quantizer.moment.map { FXChainNext(chain: next, moment: $0) } }
            ?? armedCues[scope].map { FXChainNext(chain: $0.chain, moment: $0.moment) }
        // First, so that a page that is open already is there in the chain's first frame.
        showPages(of: chain, in: scope, isShown: scope != .master || master.isActive)
        switch scope {
        case .deck(let number): decks[number]?.setFXChain(chain, next: next)
        case .master: master.setFXChain(chain, next: next)
        }
        autosave?.chainDidChange()
        audio.chainDidChange(for: scope)
        if isRestructured { restructured.send(scope) }
        changed.send()
    }

    // MARK: - Layouts

    /// Every chain with its preset and audio source; nil without an autosave.
    var layoutState: LayoutState.Effects? {
        flush()
        return autosave?.layoutState
    }

    /// Replaces every chain, preset and audio source with a layout's, FX disabled or not. A chain the
    /// layout lacks ends up empty. A deck that is closed gets its chain when it opens.
    func restore(_ saved: LayoutState.Effects) {
        settle(Set(FXScope.all))
        autosave?.replaceAll(with: saved)
        audio.reloadSources()
        for scope in decks.keys.map(FXScope.deck) + [.master] {
            let chain = saved.chains[scope.path]?.withNewInstanceIDs() ?? FXChain()
            guard isDisabled else {
                set(chain, for: scope)
                published.send(scope)
                continue
            }
            switch scope {
            case .deck(let number): decks[number]?.setFXChain(chain)
            case .master: master.setFXChain(chain)
            }
        }
    }

    // MARK: - Waiting for a beat (#243)

    /// Presses here wait for its beat or bar while it is on.
    var quantizer: BeatQuantizer { master.quantizer }

    /// `chain` once what waits on it has changed; nil when nothing waits.
    private func chainAfterWait(from chain: FXChain, in scope: FXScope) -> FXChain? {
        if let preset = waitingPresets[scope] { return preset.chain }
        guard let waiting = waitingOn[scope], !waiting.isEmpty else { return nil }
        return turned(chain, to: waiting, in: scope)
    }

    /// `chain` with those effects on or off.
    private func turned(_ chain: FXChain, to states: [UUID: Bool], in scope: FXScope) -> FXChain {
        guard !states.isEmpty else { return chain }
        var effects = chain.effects
        for index in effects.indices {
            guard let isOn = states[effects[index].id] else { continue }
            // Under a held button it stays on until the release, unless it was turned off meanwhile.
            effects[index].enabled = isOn
                || (effects[index].enabled && holds[heldOnOff(effects[index].id, in: scope)] != nil)
        }
        var next = chain
        next.effects = effects
        return next
    }

    private func heldOnOff(_ id: UUID, in scope: FXScope) -> HeldControl {
        HeldControl(scope: scope, effect: id, control: .on)
    }

    /// Gives the renderer the scope's chain again, after what waits on it changed.
    private func setNext(for scope: FXScope) {
        flush()
        if let chain = chain(for: scope) { set(chain, for: scope) }
    }

    /// Turns the effect on or off, or while Quantize is on waits to. `isOn` nil is a press of its
    /// button, which takes the press before it back while that waits; a given state only changes
    /// what is waited for.
    func pressOnOff(_ id: UUID, in scope: FXScope, to isOn: Bool? = nil) {
        quantizer.settle()
        flush()
        guard let effect = chain(for: scope)?.effects.first(where: { $0.id == id }) else { return }
        if let waiting = waitingOn[scope]?[id] {
            guard isOn != waiting else { return }
            waitingOn[scope]?[id] = nil
            quantizer.cancel(.effect(scope, id))
            setNext(for: scope)
            return
        }
        let target = isOn ?? !effect.enabled
        guard target != effect.enabled else { return }
        guard quantizer.isOn else {
            setEnabled([id: target], in: scope)
            return
        }
        waitingOn[scope, default: [:]][id] = target
        quantizer.wait(for: .effect(scope, id)) { [weak self] in self?.applyWaitingOnOff(in: scope) }
        setNext(for: scope)
    }

    private func setEnabled(_ states: [UUID: Bool], in scope: FXScope) {
        guard var chain = chain(for: scope) else { return }
        var effects = chain.effects
        for index in effects.indices {
            if let isOn = states[effects[index].id] { effects[index].enabled = isOn }
        }
        chain.effects = effects
        set(chain, for: scope)
        published.send(scope)
    }

    /// All of the scope's waiting On/Offs at once, as the chain the renderer has turned to.
    private func applyWaitingOnOff(in scope: FXScope) {
        guard let waiting = waitingOn[scope], !waiting.isEmpty else { return }
        flush()
        waitingOn[scope] = nil
        // The release of a button held over the beat goes to the new state, not back to the old.
        for (id, isOn) in waiting { holds[heldOnOff(id, in: scope)]?.before = isOn ? 1 : 0 }
        // A preset waiting too takes the effects away.
        guard waitingPresets[scope] == nil, let next = nextChains[scope] else { return }
        set(next, for: scope)
        published.send(scope)
    }

    /// Loads the preset, or while Quantize is on waits to. `isPress`: a button, which takes the
    /// press before it back while that waits. Another preset takes the place of the one waiting.
    /// True when it loaded now.
    @discardableResult
    func pressPreset(_ id: UUID, into scope: FXScope, isPress: Bool = true) -> Bool {
        quantizer.settle()
        guard quantizer.isOn else { return loadPreset(id, into: scope) }
        guard let preset = presets?.preset(id: id), chain(for: scope) != nil else { return false }
        if waitingPresets[scope]?.id == id {
            if isPress { stopWaitingForPreset(in: scope) }
            return false
        }
        // Made now, so the frames before and after the main thread's turn run the same chain.
        waitingPresets[scope] = WaitingPreset(id: id, chain: preset.chain.withNewInstanceIDs().withOwnLinks())
        quantizer.wait(for: .preset(scope)) { [weak self] in self?.applyWaitingPreset(in: scope) }
        setNext(for: scope)
        return false
    }

    private func stopWaitingForPreset(in scope: FXScope) {
        guard waitingPresets.removeValue(forKey: scope) != nil else { return }
        quantizer.cancel(.preset(scope))
        setNext(for: scope)
    }

    private func applyWaitingPreset(in scope: FXScope) {
        guard let waiting = waitingPresets.removeValue(forKey: scope) else { return }
        for id in (waitingOn.removeValue(forKey: scope) ?? [:]).keys { quantizer.cancel(.effect(scope, id)) }
        replaceChain(with: waiting.chain, preset: waiting.id, in: scope)
    }

    /// What the effect's On/Off shows now while it waits, where that is not what it is.
    func waitingOnLook(_ id: UUID, in scope: FXScope) -> Bool? {
        guard let isOn = waitingOn[scope]?[id], quantizer.showsNext(.effect(scope, id)) == true else { return nil }
        return isOn
    }

    /// The preset waiting to load, and whether its name shows now rather than the current one's.
    func waitingPreset(in scope: FXScope) -> (preset: FXPreset, shows: Bool)? {
        guard let waiting = waitingPresets[scope], let preset = presets?.preset(id: waiting.id) else { return nil }
        return (preset, quantizer.showsNext(.preset(scope)) == true)
    }

    // MARK: - Presets

    /// The preset last loaded into or saved from the scope's chain.
    func currentPreset(for scope: FXScope) -> FXPreset? {
        guard let id = autosave?.currentPresets[scope] else { return nil }
        return presets?.preset(id: id)
    }

    /// The chain no longer matches its current preset. IDs do not count.
    func isEdited(_ scope: FXScope) -> Bool {
        guard let preset = currentPreset(for: scope) else { return false }
        return !(chain(for: scope) ?? FXChain()).hasSameContent(as: preset.chain)
    }

    /// Replaces the chain with the preset's, with new effect IDs, in one
    /// publish: the render thread never sees a chain in between. Mapped values
    /// not yet published on that chain are dropped with it. Hold buttons down
    /// on it restore nothing on release, as their effects are gone.
    @discardableResult
    func loadPreset(_ id: UUID, into scope: FXScope) -> Bool {
        guard let preset = presets?.preset(id: id), chain(for: scope) != nil else { return false }
        replaceChain(with: preset.chain.withNewInstanceIDs().withOwnLinks(), preset: id, in: scope)
        return true
    }

    // MARK: - Cues

    /// Gives the renderer the chain as `runCue` will change it at `time`, so it changes in the frame
    /// that shows then. Not while something on it waits for Quantize.
    func armCue(_ change: FXCueChange, in scope: FXScope, at time: CFTimeInterval) {
        guard nextChains[scope] == nil else { return }
        flush()
        guard let chain = chain(for: scope) else { return }
        let loaded = loadedChain(change)
        let base = loaded ?? chain
        let moment = BeatMoment(clock: quantizer.clock, period: 1)
        moment.come(at: time)
        armedCues[scope] = ArmedCue(change: change, loaded: loaded,
                                    chain: turned(base, to: states(after: change, in: base), in: scope), moment: moment)
        setNext(for: scope)
    }

    /// The armed cues will not run, or not then.
    func disarmCues() {
        for scope in armedCues.keys {
            armedCues[scope] = nil
            setNext(for: scope)
        }
    }

    /// What of a change could not be done.
    struct CueMisses: Equatable {
        /// The preset is gone.
        var preset = false
        /// Not in the chain.
        var effects: Set<CueEffect> = []
    }

    /// Changes the chain now. What waits for Quantize goes with an effect the cue turns on or off,
    /// or all of it with the old chain. Nil when the deck is gone.
    @discardableResult
    func runCue(_ change: FXCueChange, in scope: FXScope) -> CueMisses? {
        quantizer.settle()
        let armed = armedCues[scope]
        let loaded = armed?.loaded ?? loadedChain(change)
        // Mapped values not yet published go with the chain they are for.
        if loaded != nil { working[scope] = nil }
        flush()
        // As the last edit left it.
        let armedChain = armedCues.removeValue(forKey: scope)?.chain
        guard let chain = chain(for: scope) else { return nil }
        let base = loaded ?? chain
        let states = states(after: change, in: base)
        let there = Set(CueEffect.all(in: base))
        let misses = CueMisses(preset: change.load != nil && loaded == nil,
                               effects: Set(change.states.keys.filter { !there.contains($0) }))
        guard loaded != nil || armedChain != nil || !states.isEmpty else { return misses }
        for id in (waitingOn[scope] ?? [:]).keys where loaded != nil || states[id] != nil {
            waitingOn[scope]?[id] = nil
            quantizer.cancel(.effect(scope, id))
        }
        // The release of a button held over the cue goes to the new state, not back to the old.
        for (id, isOn) in states { holds[heldOnOff(id, in: scope)]?.before = isOn ? 1 : 0 }
        let next = armedChain ?? turned(base, to: states, in: scope)
        if loaded != nil {
            if waitingPresets.removeValue(forKey: scope) != nil { quantizer.cancel(.preset(scope)) }
            var preset: UUID?
            if case .preset(let id) = change.load { preset = id }
            replaceChain(with: next, preset: preset, in: scope)
        } else {
            set(next, for: scope)
            published.send(scope)
        }
        return misses
    }

    /// `chain` once a cue has changed it, to see ahead what it will show.
    func chain(_ chain: FXChain, after change: FXCueChange, in scope: FXScope) -> FXChain {
        let base = loadedChain(change) ?? chain
        return turned(base, to: states(after: change, in: base), in: scope)
    }

    /// The chain a cue loads, with IDs of its own; nil when it loads none, or one that is gone.
    private func loadedChain(_ change: FXCueChange) -> FXChain? {
        switch change.load {
        case .preset(let id)?: return presets?.preset(id: id)?.chain.withNewInstanceIDs().withOwnLinks()
        case .nothing?: return FXChain()
        case nil: return nil
        }
    }

    /// The effects of `chain` that the change turns on or off.
    private func states(after change: FXCueChange, in chain: FXChain) -> [UUID: Bool] {
        var states: [UUID: Bool] = [:]
        for (key, effect) in zip(CueEffect.all(in: chain), chain.effects) {
            if let isOn = change.states[key] ?? (change.turnsAllOff ? false : nil) { states[effect.id] = isOn }
        }
        return states
    }

    private func replaceChain(with chain: FXChain, preset id: UUID?, in scope: FXScope) {
        working[scope] = nil
        flush()
        set(chain, for: scope)
        autosave?.setCurrentPreset(id, for: scope)
        published.send(scope)
    }

    @discardableResult
    func savePreset(named name: String, from scope: FXScope) throws -> FXPreset? {
        guard let presets else { return nil }
        flush()
        let preset = try presets.save(named: name, chain: chain(for: scope) ?? FXChain())
        autosave?.setCurrentPreset(preset.id, for: scope)
        return preset
    }

    /// Stores the scope's chain in its current preset.
    func overwriteCurrentPreset(from scope: FXScope) {
        guard let preset = currentPreset(for: scope) else { return }
        flush()
        presets?.overwrite(preset.id, with: chain(for: scope) ?? FXChain())
    }

    func renamePreset(_ id: UUID, to name: String) throws {
        try presets?.rename(id, to: name)
    }

    /// Deletes the preset and every input that loads it. Returns how many inputs went.
    @discardableResult
    func deletePreset(_ id: UUID) -> Int {
        presets?.delete(id)
        autosave?.forgetPreset(id)
        for (scope, waiting) in waitingPresets where waiting.id == id { stopWaitingForPreset(in: scope) }
        // A button pressed next must not learn a preset that is gone.
        if midi.store.pendingPreset?.id == id { midi.store.pendingPreset = nil }
        return MIDIMappingStore.effects.removePresetMappings(id)
    }

    // MARK: - A control's value

    /// The control as one number, with mapped values that are still to be published. Nil while the
    /// chain has no such effect.
    func value(of target: FXMappingTarget) -> Float? { effect(of: target)?.value(of: target.control) }

    /// The value the control has once what waits for a beat is over.
    func valueAfterWait(of target: FXMappingTarget) -> Float? {
        guard let effect = effect(of: target) else { return nil }
        if target.control == .on, let isOn = waitingOn[target.scope]?[effect.id] { return isOn ? 1 : 0 }
        return effect.value(of: target.control)
    }

    /// The value the control shows now: an On/Off that waits for a beat turns between its two.
    func shownValue(of target: FXMappingTarget) -> Float? {
        guard let effect = effect(of: target) else { return nil }
        if target.control == .on, let isOn = waitingOnLook(effect.id, in: target.scope) { return isOn ? 1 : 0 }
        return effect.value(of: target.control)
    }

    /// Sets the control, with `value` in its own units. An On/Off waits while Quantize is on.
    func set(_ value: Float, of target: FXMappingTarget) {
        if case .onOff = target.role {
            apply(.nearest(value > 0 ? 1 : 0), to: target)
        } else if target.role != nil {
            put(target) { _ in value }
        }
    }

    private func effect(of target: FXMappingTarget) -> FXInstance? {
        let live = working[target.scope] == nil ? chain(for: target.scope) : nil
        guard let structureVersion = working[target.scope]?.structureVersion ?? live?.structureVersion,
              let index = index(of: target, structureVersion: structureVersion, chain: live) else { return nil }
        return working[target.scope]?.effects[index] ?? live?.effects[index]
    }

    // MARK: - Mapped input

    /// `input` is the kind of input that sent the event. A target has at most
    /// one mapping of each kind, so it tells which button a Hold release ends.
    func apply(_ event: FXInputEvent, to target: FXMappingTarget, from input: MappingInputKind? = nil) {
        guard let role = target.role else { return }
        if target.control == .on, quantizer.isOn, waitForOnOff(event, target) { return }
        switch (role, event) {
        case (.range(let range, let whole), .value(let value)), (.range(let range, let whole), .nearest(let value)):
            let scaled = range.lowerBound + value * (range.upperBound - range.lowerBound)
            update(target) { _ in whole ? scaled.rounded() : scaled }
        case (.range(let range, let whole), .steps(let steps)):
            // One encoder tick moves a 127th of the range, or one whole number.
            let step = whole ? 1 : (range.upperBound - range.lowerBound) / 127
            update(target) { current in
                min(max((whole ? current.rounded() : current) + Float(steps) * step, range.lowerBound), range.upperBound)
            }
        case (.onOff, .value(let value)):
            update(target) { _ in value > 0 ? 1 : 0 }
        case (.onOff, .nearest(let value)):
            update(target) { _ in value >= 0.5 ? 1 : 0 }
        case (.onOff, .press(.toggle)), (.onOff, .tap):
            update(target) { current in current > 0 ? 0 : 1 }
        case (.onOff, .press(.hold)):
            hold(target, at: 1, from: .input(input))
        case (.onOff, .release(.hold)):
            endHold(target, from: .input(input))
        case (.choice(let options), .value(let value)):
            // Each option gets an equal share of the fader's travel.
            choose(target) { _ in Float(min(options.count - 1, Int(value * Float(options.count)))) }
        case (.choice(let options), .nearest(let value)):
            choose(target) { _ in (value * Float(options.count - 1)).rounded() }
        case (.choice(let options), .press), (.choice(let options), .tap):
            choose(target) { shown in Float((Int(shown) + 1) % options.count) }
        default:
            return
        }
    }

    /// An On/Off input while Quantize is on. False for a Hold button, which acts at once: the
    /// hand plays it, press and release.
    private func waitForOnOff(_ event: FXInputEvent, _ target: FXMappingTarget) -> Bool {
        let isOn: Bool?
        switch event {
        case .value(let value): isOn = value > 0
        case .nearest(let value): isOn = value >= 0.5
        case .press(.toggle), .tap: isOn = nil
        default: return false
        }
        if let id = modify(target, { _ in false }) { pressOnOff(id, in: target.scope, to: isOn) }
        return true
    }

    /// Keeps the control at `value` until `endHold` from the same button.
    func hold(_ target: FXMappingTarget, at value: Float, from source: HoldSource) {
        let press = Press(target: target, source: source)
        // Inputs send no second press before the release (MIDIViewModel),
        // and one from a direct call holds nothing more.
        guard target.role != nil, presses[press] == nil else { return }
        var before: Float = 0
        guard let effect = put(target, { current in before = current; return value }) else { return }
        presses[press] = effect
        holds[HeldControl(scope: target.scope, effect: effect, control: target.control),
              default: Hold(before: before)].buttons.append((press, value))
        holdDidChange(effect, target)
    }

    /// Releases what the button's press holds: the control goes back to what the button pressed
    /// before it holds, and with the last release to its value from before the first press.
    func endHold(_ target: FXMappingTarget, from source: HoldSource) {
        endHold(Press(target: target, source: source))
    }

    private func endHold(_ press: Press) {
        guard let effect = presses.removeValue(forKey: press) else { return }
        let key = HeldControl(scope: press.target.scope, effect: effect, control: press.target.control)
        guard var hold = holds[key], let index = hold.buttons.firstIndex(where: { $0.press == press }) else { return }
        let released = hold.buttons.remove(at: index)
        if let last = hold.buttons.last {
            holds[key] = hold
            if index == hold.buttons.count, last.value != released.value {
                put(press.target, effect: effect) { _ in last.value }
            }
            return
        }
        holds[key] = nil
        put(press.target, effect: effect) { _ in hold.before }
        holdDidChange(effect, press.target)
    }

    /// An On/Off that waits, or a cue's, comes out otherwise while a button holds the effect on.
    private func holdDidChange(_ effect: UUID, _ target: FXMappingTarget) {
        guard target.control == .on else { return }
        if waitingOn[target.scope]?[effect] != nil || armedCues[target.scope] != nil { setNext(for: target.scope) }
    }

    /// An OSC message no learned mapping claimed. Addresses under `/deck{n}/fx/`,
    /// `/mini{n}/fx/` and `/master/fx/` reach effects without learning (docs/osc.md).
    private func receiveFixedOSC(_ message: OSCInputMessage) {
        let address = message.address
        let fixed: FXFixedAddress
        if let cached = fixedAddresses[address] {
            fixed = cached
        } else {
            guard let parsed = FXFixedAddress(address) else { return }
            fixed = parsed
            if fixedAddresses.count < 512 { fixedAddresses[address] = parsed }
        }
        // A learned address belongs to its mapping, wherever it was learned.
        guard !MIDIMappingStore.hasLearnedOSCAddress(address) else { return }
        switch fixed {
        case .control(let target):
            guard let value = message.normalizedValue else {
                // No value (impulse): toggles On/Off and checkboxes, steps dropdowns.
                apply(.tap, to: target)
                return
            }
            apply(.nearest(value), to: target)
        case .point(let x, let y):
            let values = message.arguments.compactMap(\.numericValue).map { Float(min(1, max(0, $0))) }
            guard values.count >= 2 else { return }
            apply(.nearest(values[0]), to: x)
            apply(.nearest(values[1]), to: y)
        case .automation(let target, let setting):
            applyAutomation(setting, value: message.normalizedValue, to: target)
        case .preset(let scope):
            let name: String
            switch message.arguments.first {
            case .string(let value)?, .symbol(let value)?: name = value
            default: return
            }
            guard let preset = presets?.preset(named: name) else {
                let key = address + "\u{0}" + name
                if loggedPresetNames.count < 64, loggedPresetNames.insert(key).inserted {
                    print("[OSC] Effects: ignored \(address) \"\(name)\", which names no preset")
                    #if VJDECK_TESTING
                    presetNameLogCount += 1
                    #endif
                }
                return
            }
            pressPreset(preset.id, into: scope, isPress: false)
        case .invalid:
            if loggedAddresses.count < 64, loggedAddresses.insert(address).inserted {
                print("[OSC] Effects: ignored \(address), which names no mappable effect control (docs/osc.md)")
            }
        }
    }

    #if VJDECK_TESTING
    func hasLoggedInvalidAddress(_ address: String) -> Bool { loggedAddresses.contains(address) }
    private(set) var presetNameLogCount = 0
    #endif

    /// A fixed automation address's value (`FXAutomationSetting`), nil for a message without one.
    func applyAutomation(_ setting: FXAutomationSetting, value: Float?, to target: FXMappingTarget) {
        guard let definition = target.definition, target.number >= 1 else { return }
        let control = target.control
        if let pattern = definition.defaultPattern(control) {
            applyPattern(setting, value: value, to: target, startingWith: pattern)
            return
        }
        if let choices = definition.beatChoices(control) {
            applySnap(setting, value: value, to: target, choices: choices)
            return
        }
        guard definition.canAutomate(control) else { return }
        modify(target) { effect in
            let current = effect.automations[control]
            // Off for a control without one changes nothing (and keeps a later build's record).
            if current == nil, setting == .on, let value, value < 0.5 { return false }
            var next = current ?? FXAutomation(shape: .pulse)
            switch setting {
            case .on:
                next.isOn = value.map { $0 >= 0.5 } ?? !(current?.isOn ?? false)
            case .every:
                let choices = FXAutomation.everyChoices
                let index = value.map { Int(($0 * Float(choices.count - 1)).rounded()) }
                    ?? (next.everyIndex + 1) % choices.count
                next.every = choices[min(max(index, 0), choices.count - 1)]
            case .fall:
                let choices = AudioFall.allCases
                let current = choices.firstIndex(of: next.fall) ?? 0
                let index = value.map { Int(($0 * Float(choices.count - 1)).rounded()) } ?? (current + 1) % choices.count
                next.fall = choices[min(max(index, 0), choices.count - 1)]
            case .depth:
                guard let value else { return false }
                next.depth = value
            }
            // Setting a period, fall or depth leaves an automation that is not there off.
            if current == nil, setting != .on { next.isOn = false }
            guard next != current else { return false }
            effect.automations[control] = next
            return true
        }
    }

    /// The same for On/Off, a checkbox or a dropdown, whose pattern (#241) has no depth.
    private func applyPattern(_ setting: FXAutomationSetting, value: Float?, to target: FXMappingTarget,
                              startingWith initial: FXPattern) {
        let control = target.control
        modify(target) { effect in
            let current = effect.patterns[control]
            if current == nil, setting == .on, let value, value < 0.5 { return false }
            var next = current ?? initial
            switch setting {
            case .on:
                next.isOn = value.map { $0 >= 0.5 } ?? !(current?.isOn ?? false)
            case .every:
                let choices = FXPattern.stepChoices
                let index = value.map { Int(($0 * Float(choices.count - 1)).rounded()) }
                    ?? (next.stepIndex + 1) % choices.count
                next.step = choices[min(max(index, 0), choices.count - 1)]
            case .fall, .depth:
                return false
            }
            if current == nil, setting != .on { next.isOn = false }
            guard next != current else { return false }
            effect.patterns[control] = next
            if next.isOn, current?.isOn != true { effect.startPattern(control, atBeats: beatClock.automationBeats) }
            return true
        }
    }

    /// The same for a speed or an interval set in beats (#242), which has no depth either.
    private func applySnap(_ setting: FXAutomationSetting, value: Float?, to target: FXMappingTarget,
                           choices: FXBeatChoices) {
        let control = target.control
        modify(target) { effect in
            let current = effect.snaps[control]
            if current == nil, setting == .on, let value, value < 0.5 { return false }
            var next = current ?? FXBeatSnap(every: choices.initial, isOn: false)
            switch setting {
            case .on:
                next.isOn = value.map { $0 >= 0.5 } ?? !next.isOn
            case .every:
                let periods = choices.periods
                let index = value.map { Int(($0 * Float(periods.count - 1)).rounded()) }
                    ?? (choices.index(nearest: next.every) + 1) % periods.count
                next.every = periods[min(max(index, 0), periods.count - 1)]
            case .fall, .depth:
                return false
            }
            guard next != current else { return false }
            effect.snaps[control] = next
            return true
        }
    }

    /// Sets a dropdown's option. One that a pattern moves shows the new option at once and goes
    /// on from it, and a button steps on from the option it shows.
    @discardableResult
    private func choose(_ target: FXMappingTarget, effect: UUID? = nil, _ next: (Float) -> Float) -> UUID? {
        modify(target, effect: effect) { effect in
            guard let current = effect.value(of: target.control) else { return false }
            guard let curve = effect.patternCurve(for: target.control) else {
                let value = next(current)
                guard value != current else { return false }
                effect.set(target.control, to: value)
                return true
            }
            let beats = beatClock.automationBeats
            let shown = curve.value(atBeats: beats)
            let value = next(shown)
            // The option already showing still becomes the set one.
            guard value != shown || value != current else { return false }
            effect.set(target.control, to: value)
            effect.startPattern(target.control, atBeats: beats)
            return true
        }
    }

    /// Sets a control of any kind.
    @discardableResult
    private func put(_ target: FXMappingTarget, effect: UUID? = nil, _ next: (Float) -> Float) -> UUID? {
        if case .choice = target.role { return choose(target, effect: effect, next) }
        return update(target, effect: effect, next)
    }

    /// Reads the control in the newest values, and changes it if `next`
    /// returns a different number. The effect is the instance `effect` if
    /// given, wherever it is, or else the target's kind and number. A chain
    /// without it is left alone. Returns the instance read, changed or not.
    @discardableResult
    private func update(_ target: FXMappingTarget, effect: UUID? = nil, _ next: (Float) -> Float) -> UUID? {
        modify(target, effect: effect) { instance in
            guard let current = instance.value(of: target.control) else { return false }
            let value = next(current)
            guard value != current else { return false }
            instance.set(target.control, to: value)
            return true
        }
    }

    /// Finds the effect as `update` does and lets `change` edit it in the newest values,
    /// publishing if it returns true. `change` must leave the effect as it was when it returns
    /// false. Returns the instance found, changed or not.
    @discardableResult
    private func modify(_ target: FXMappingTarget, effect: UUID? = nil, _ change: (inout FXInstance) -> Bool) -> UUID? {
        let scope = target.scope
        let pending = working[scope] != nil
        let live = pending ? nil : chain(for: scope)
        guard let structureVersion = pending ? working[scope]?.structureVersion : live?.structureVersion else {
            return nil
        }
        let found = if let effect {
            (pending ? working[scope]?.effects : live?.effects)?.firstIndex { $0.id == effect }
        } else {
            index(of: target, structureVersion: structureVersion, chain: live)
        }
        guard let index = found else { return nil }
        if pending {
            // In place: the working copy is the only reference to its array.
            guard let id = working[scope]?.effects[index].id else { return nil }
            if change(&working[scope]!.effects[index]) { schedulePublish() }
            return id
        }
        guard let live else { return nil }
        var instance = live.effects[index]
        guard change(&instance) else { return instance.id }
        working[scope] = Working(structureVersion: structureVersion, effects: live.effects)
        working[scope]?.effects[index] = instance
        schedulePublish()
        return instance.id
    }

    private func index(of target: FXMappingTarget, structureVersion: UInt64, chain: FXChain?) -> Int? {
        let key = Effect(kindID: target.kindID, number: target.number)
        if let lookup = lookups[target.scope], lookup.structureVersion == structureVersion {
            return lookup.indices[key]
        }
        guard let effects = chain?.effects ?? working[target.scope]?.effects else { return nil }
        var lookup = Lookup(structureVersion: structureVersion)
        var counts: [String: Int] = [:]
        for (index, effect) in effects.enumerated() {
            let number = counts[effect.kindID, default: 0] + 1
            counts[effect.kindID] = number
            lookup.indices[Effect(kindID: effect.kindID, number: number)] = index
        }
        lookups[target.scope] = lookup
        return lookup.indices[key]
    }

    // MARK: - Publishing

    private func schedulePublish() {
        guard !publishScheduled else { return }
        publishScheduled = true
        // Messages already queued on the main thread join this publish.
        let due = lastPublishAt &+ Self.publishInterval
        let now = DispatchTime.now().uptimeNanoseconds
        if now >= due {
            DispatchQueue.main.async { [weak self] in self?.publishIfScheduled() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: due)) { [weak self] in
                self?.publishIfScheduled()
            }
        }
    }

    private func publishIfScheduled() {
        guard publishScheduled else { return }
        flush()
    }

    /// Publishes mapped values now. Anything else that edits a chain calls
    /// this first, so later edits apply on top of earlier ones.
    func flush() {
        publishScheduled = false
        guard !working.isEmpty else { return }
        #if VJDECK_TESTING
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        #endif
        let changes = working
        working.removeAll(keepingCapacity: true)
        lastPublishAt = DispatchTime.now().uptimeNanoseconds
        for (scope, change) in changes {
            // Nothing else changes a chain's structure without publishing first.
            guard var chain = chain(for: scope), chain.structureVersion == change.structureVersion else { continue }
            chain.effects = change.effects
            set(chain, for: scope)
            #if VJDECK_TESTING
            publishCount += 1
            #endif
        }
        #if VJDECK_TESTING
        publishNanoseconds += clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        #endif
        for scope in changes.keys { published.send(scope) }
    }
}
