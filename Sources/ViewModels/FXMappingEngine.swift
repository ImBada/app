import Combine
import Foundation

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
    /// Sent after mapped values reach a chain, so the Effects window can show them.
    let published = PassthroughSubject<FXScope, Never>()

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
        let wasOn: Float
        var count: Int
    }
    /// Controls of effect instances that Hold buttons keep on, with the state
    /// from before the first press, restored when the last button is released.
    /// Release finds the instance wherever it is then, and nothing if it is
    /// gone, so an effect removed and added again while a button is down, or
    /// two Blurs swapped, keep their own state.
    private var holds: [HeldControl: Hold] = [:]
    /// A Hold button: a target has at most one mapping of each input kind.
    /// Calls without an input kind share one button per target.
    private struct Press: Hashable {
        let target: FXMappingTarget
        let input: MappingInputKind?
    }
    /// The instance each Hold button still down turned on. A press that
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
    /// The app's engine follows the open decks (AppDelegate).
    var deckSubscription: AnyCancellable?
    private var lastPublishAt: UInt64 = 0
    #if VJDECK_TESTING
    private(set) var publishCount = 0
    private(set) var publishNanoseconds: UInt64 = 0
    #endif

    init(master: MasterOutputViewModel, liveInputsEnabled: Bool = true,
         presets: FXPresetLibrary? = nil, autosave: FXChainAutosave? = nil) {
        self.master = master
        self.presets = presets
        self.autosave = autosave
        midi = MIDIViewModel(deck: MIDIMappingStore.effectsDeck, liveInputsEnabled: liveInputsEnabled)
        midi.onEffect = { [weak self] target, event, input in self?.apply(event, to: target, from: input) }
        midi.onPreset = { [weak self] target in self?.loadPreset(target.id, into: target.scope) }
        midi.onUnmappedOSC = { [weak self] message in self?.receiveFixedOSC(message) }
        if let autosave {
            autosave.liveChain = { [weak self] scope in self?.chain(for: scope) }
            // The engine starts before Master's window, so before its first frame.
            if let chain = autosave.chains[.master] { master.setFXChain(chain) }
        }
    }

    /// A deck's chain belongs to its number: a closing deck's chain is kept,
    /// and a new player under that number starts with it.
    func updateDecks(_ players: [Int: PlayerViewModel]) {
        // A Hold button still down on a chain that is leaving ends now, while its player is
        // here to take the state from before the press: its release would find no chain, and
        // the held value would be saved for the number.
        let leaving = Set(decks.compactMap { number, player in players[number] === player ? nil : FXScope.deck(number) })
        for press in presses.keys where leaving.contains(press.target.scope) { endHold(press) }
        flush()
        if let autosave {
            for (number, player) in decks where players[number] !== player {
                autosave.remember(player.fxChain, for: .deck(number))
            }
            for (number, player) in players where decks[number] !== player {
                if let chain = autosave.chainToRestore(for: player, deck: number) { player.setFXChain(chain) }
            }
        }
        decks = players
    }

    func chain(for scope: FXScope) -> FXChain? {
        switch scope {
        case .deck(let number): return decks[number]?.fxChain
        case .master: return master.fxChain
        }
    }

    /// Publishes a chain built from the latest one. Call `flush()` first, as
    /// the Effects window does, so pending mapped values are part of it.
    func set(_ chain: FXChain, for scope: FXScope) {
        switch scope {
        case .deck(let number): decks[number]?.setFXChain(chain)
        case .master: master.setFXChain(chain)
        }
        autosave?.chainDidChange()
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
        working[scope] = nil
        flush()
        set(preset.chain.withNewInstanceIDs(), for: scope)
        autosave?.setCurrentPreset(id, for: scope)
        published.send(scope)
        return true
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
        // A button pressed next must not learn a preset that is gone.
        if midi.store.pendingPreset?.id == id { midi.store.pendingPreset = nil }
        return MIDIMappingStore.effects.removePresetMappings(id)
    }

    // MARK: - Mapped input

    /// `input` is the kind of input that sent the event. A target has at most
    /// one mapping of each kind, so it tells which button a Hold release ends.
    func apply(_ event: FXInputEvent, to target: FXMappingTarget, from input: MappingInputKind? = nil) {
        guard let role = target.role else { return }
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
            let press = Press(target: target, input: input)
            // Inputs send no second press before the release (MIDIViewModel),
            // and one from a direct call holds nothing more.
            guard presses[press] == nil else { return }
            var wasOn: Float = 0
            guard let effect = update(target, { current in wasOn = current; return 1 }) else { return }
            presses[press] = effect
            holds[HeldControl(scope: target.scope, effect: effect, control: target.control),
                  default: Hold(wasOn: wasOn, count: 0)].count += 1
        case (.onOff, .release(.hold)):
            endHold(Press(target: target, input: input))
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

    /// Releases what the button's press holds on: the last release on an
    /// effect restores its state from before the first press.
    private func endHold(_ press: Press) {
        guard let effect = presses.removeValue(forKey: press) else { return }
        let key = HeldControl(scope: press.target.scope, effect: effect, control: press.target.control)
        guard var hold = holds[key] else { return }
        hold.count -= 1
        guard hold.count == 0 else {
            holds[key] = hold
            return
        }
        holds[key] = nil
        update(press.target, effect: effect) { _ in hold.wasOn }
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
            loadPreset(preset.id, into: scope)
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
            case .depth:
                guard let value else { return false }
                next.depth = value
            }
            // Setting a period or depth leaves an automation that is not there off.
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
            case .depth:
                return false
            }
            if current == nil, setting != .on { next.isOn = false }
            guard next != current else { return false }
            effect.patterns[control] = next
            if next.isOn, current?.isOn != true { effect.startPattern(control, atBeats: beatClock.currentBeats) }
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
            case .depth:
                return false
            }
            guard next != current else { return false }
            effect.snaps[control] = next
            return true
        }
    }

    /// Sets a dropdown's option. One that a pattern moves shows the new option at once and goes
    /// on from it, and a button steps on from the option it shows.
    private func choose(_ target: FXMappingTarget, _ next: (Float) -> Float) {
        modify(target) { effect in
            guard let current = effect.value(of: target.control) else { return false }
            guard let curve = effect.patternCurve(for: target.control) else {
                let value = next(current)
                guard value != current else { return false }
                effect.set(target.control, to: value)
                return true
            }
            let beats = beatClock.currentBeats
            let shown = curve.value(atBeats: beats)
            let value = next(shown)
            // The option already showing still becomes the set one.
            guard value != shown || value != current else { return false }
            effect.set(target.control, to: value)
            effect.startPattern(target.control, atBeats: beats)
            return true
        }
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
