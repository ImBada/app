import AppKit
import Combine

/// The window edits the player's or Master's live chain. Only disclosure and
/// tab selection belong to the window, so closing it cannot stop an effect.
@MainActor
final class EffectsViewModel {
    typealias Target = FXScope

    let engine: FXMappingEngine
    /// Their controls link to effect controls here (#132).
    let dashboards: Dashboards?
    private(set) var targets: [Target] = [.master]
    private(set) var selection: Target = .master
    private(set) var expanded = Set<UUID>()
    /// Effects whose field for a page's CSS is unfolded.
    private(set) var unfoldedCSS = Set<UUID>()
    var reload: () -> Void = {}
    var updateMarkers: () -> Void = {}
    /// After a row became taller or shorter, with the same controls.
    var rowsDidResize: () -> Void = {}
    /// After an edit that keeps the rows, so the preset title can show "(edited)".
    var chainDidChange: () -> Void = {}
    /// After another tab is selected, by the user or because its deck went away.
    var selectionDidChange: () -> Void = {}

    /// Automation mode (#130): the window covers each control that can move with the beat with a
    /// marker that opens its settings. It belongs to the window, like input mapping mode, and
    /// the two never show at once.
    private(set) var isAutomating = false
    /// After automation mode turns on or off.
    var automationModeDidChange: () -> Void = {}
    /// After whose sound a tab hears changes (#131).
    var audioDidChange: () -> Void = {}
    private var audioSubscription: AnyCancellable?
    /// After an automation changes, so the controls show its band.
    var automationDidChange: () -> Void = {}
    /// Opens a control's automation settings, pointing at `anchor`. Set by the window.
    var openAutomation: (UUID, FXControl, NSView) -> Void = { _, _, _ in }

    init(engine: FXMappingEngine, dashboards: Dashboards? = nil) {
        self.engine = engine
        self.dashboards = dashboards
        audioSubscription = engine.audio.changes.sink { [weak self] in self?.audioDidChange() }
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
            showLevels()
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
        showLevels()
        reload()
        if changed { selectionDidChange() }
    }

    func setAutomating(_ isOn: Bool) {
        guard isOn != isAutomating else { return }
        isAutomating = isOn
        if isOn, engine.midi.isMappingMode { engine.midi.cancelMapping() }
        showLevels()
        automationModeDidChange()
    }

    /// Automation mode shows the levels of the tab's sound, also before any control reacts.
    private func showLevels() {
        engine.audio.meteredScope = isAutomating ? selection : nil
    }

    // MARK: - Sound (#131)

    /// Whose sound the selected tab reacts to.
    var audioSource: FXAudioSource {
        get { engine.audio.source(for: selection) }
        set { engine.audio.setSource(newValue, for: selection) }
    }

    /// The deck the selected tab hears now, nil for none.
    var heardDeck: Int? { engine.audio.heardDecks[selection] }

    /// What the selected tab hears `ahead` seconds after `time`.
    func sound(at time: CFTimeInterval, ahead: Double = 0) -> AudioReading? {
        engine.audio.listener(for: selection)?.reading(at: time, ahead: ahead)
    }

    /// The control's automation in the selected chain.
    func automation(_ id: UUID, _ control: FXControl) -> FXAutomation? {
        chain.effects.first { $0.id == id }?.automations[control]
    }

    /// Edits the control's automation; nil removes it. A drawn shape changes on the controls that
    /// share it too.
    func setAutomation(_ id: UUID, _ control: FXControl, _ change: (inout FXAutomation?) -> Void) {
        // A mapped change not yet published comes first, so the edit starts from it.
        engine.flush()
        guard let effect = chain.effects.first(where: { $0.id == id }), effect.definition.canAutomate(control) else {
            return
        }
        var automation = effect.automations[control]
        change(&automation)
        guard automation != effect.automations[control] else { return }
        update(id) {
            if let automation { $0.automations[control] = automation } else { $0.removeAutomation(control) }
        }
        if let link = automation?.link, let shape = automation?.drawing { engine.show(shape, on: link) }
        automationDidChange()
    }

    /// The controls on the open tabs with a drawn shape, but for this one.
    func drawnControls(except id: UUID, _ control: FXControl) -> [FXMappingEngine.DrawnControl] {
        engine.drawnControls.filter { targets.contains($0.target.scope) && !isControl(id, control, $0) }
    }

    /// The other controls that share the control's drawn shape, on closed decks too.
    func linkedControls(_ id: UUID, _ control: FXControl) -> [FXMappingTarget] {
        guard let link = automation(id, control)?.link else { return [] }
        return engine.drawnControls.filter { $0.link == link && !isControl(id, control, $0) }.map(\.target)
    }

    private func isControl(_ id: UUID, _ control: FXControl, _ drawn: FXMappingEngine.DrawnControl) -> Bool {
        drawn.target.scope == selection && drawn.effect == id && drawn.target.control == control
    }

    /// Moves the control with the other's drawn shape, which the two then share: an edit of one
    /// shows on both. If the other is gone meanwhile, the control gets the shape alone.
    func link(_ id: UUID, _ control: FXControl, to drawn: FXMappingEngine.DrawnControl) {
        let shared = engine.link(of: drawn)
        setAutomation(id, control) { automation in
            var linked = automation ?? FXAutomation(shape: .pulse)
            // Not on to the controls it shared a shape with before.
            linked.unlink()
            if let shared { linked.draw(shared.shape, link: shared.link) } else { linked.draw(drawn.shape) }
            linked.isOn = true
            automation = linked
        }
    }

    /// The control's beat pattern in the selected chain (#241).
    func pattern(_ id: UUID, _ control: FXControl) -> FXPattern? {
        chain.effects.first { $0.id == id }?.patterns[control]
    }

    /// Edits the control's pattern; nil removes it. Turning on a dropdown's starts it from the
    /// set option.
    func setPattern(_ id: UUID, _ control: FXControl, _ change: (inout FXPattern?) -> Void) {
        engine.flush()
        guard let effect = chain.effects.first(where: { $0.id == id }) else { return }
        let current = effect.patterns[control]
        var pattern = current
        change(&pattern)
        guard pattern != current, pattern.map({ effect.definition.canRun($0, on: control) }) ?? true else { return }
        update(id) { effect in
            if let pattern { effect.patterns[control] = pattern } else { effect.removeAutomation(control) }
            if pattern?.isOn == true, current?.isOn != true {
                effect.startPattern(control, atBeats: engine.beatClock.automationBeats)
            }
        }
        automationDidChange()
    }

    /// The control's period in beats in the selected chain (#242).
    func snap(_ id: UUID, _ control: FXControl) -> FXBeatSnap? {
        chain.effects.first { $0.id == id }?.snaps[control]
    }

    /// Edits the control's period in beats.
    func setSnap(_ id: UUID, _ control: FXControl, _ snap: FXBeatSnap) {
        engine.flush()
        guard let effect = chain.effects.first(where: { $0.id == id }), effect.definition.beatChoices(control) != nil,
              effect.snaps[control] != snap else { return }
        update(id) { $0.snaps[control] = snap }
        automationDidChange()
    }

    /// Picks a dropdown's option. One that a pattern moves shows it at once and goes on from it.
    func choose(_ option: String, _ id: UUID, parameter: String) {
        update(id) { effect in
            effect.parameters[parameter] = .dropdown(option)
            effect.startPattern(.parameter(parameter), atBeats: engine.beatClock.automationBeats)
        }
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
        // One that waits for Quantize shows once it loads.
        guard engine.pressPreset(id, into: selection) else { return }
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

    /// The effect's On/Off button: while Quantize is on it waits for the next beat or bar (#243).
    func pressOnOff(_ id: UUID) {
        engine.pressOnOff(id, in: selection)
        // It shows at once, and its pattern goes on or rests with it.
        automationDidChange()
    }

    func toggleDisclosure(_ id: UUID) {
        if !expanded.insert(id).inserted { expanded.remove(id) }
        reload()
    }

    /// Unfolds or folds the field for the CSS of the effect's page. Returns whether it is unfolded.
    func toggleCSS(_ id: UUID) -> Bool {
        let isUnfolded = unfoldedCSS.insert(id).inserted
        if !isUnfolded { unfoldedCSS.remove(id) }
        rowsDidResize()
        return isUnfolded
    }

    func update(_ id: UUID, _ change: (inout FXInstance) -> Void) {
        guard let index = chain.effects.firstIndex(where: { $0.id == id }) else { return }
        edit { change(&$0[index]) }
    }

    func reset(_ id: UUID, parameter: String? = nil) {
        guard let index = chain.effects.firstIndex(where: { $0.id == id }) else { return }
        edit(rebuild: true) { list in
            if let parameter {
                list[index].resetParameter(parameter)
                // As when it is picked: it shows at once, and a pattern goes on from it.
                list[index].startPattern(.parameter(parameter), atBeats: engine.beatClock.automationBeats)
            } else {
                list[index] = FXInstance(list[index].definition, id: id)
            }
        }
    }
}
