import Combine
import Foundation

/// The Dashboard's profiles at work (#334), each with a model of its own. All that are ON follow their
/// inputs, whether or not they have a window, until they are deleted.
@MainActor
final class Dashboards: WindowProfiles {
    /// Where `recent` is kept for the next launch.
    static let recentKey = "dashboardRecentProfiles"

    let store: DashboardStore
    let recent: RecentProfiles
    private var models: [Int: DashboardModel] = [:]
    private var subscriptions: [Int: [AnyCancellable]] = [:]
    /// The LEDs that were told whether they are lit, and by which handler.
    private var shownLEDs: [MIDIFeedbackLED: (isLit: Bool, midi: MIDIViewModel)] = [:]
    private var needsLEDs = false
    private var sendsAllLEDs = false
    /// Sent after a profile was added or deleted, and after `DashboardModel.changes` of any.
    let changes = PassthroughSubject<Void, Never>()
    /// Opens a profile's window or brings it forward.
    var showWindow: (Int) -> Void = { _ in }

    private let engine: FXMappingEngine
    private let app: AppControls
    private let makeMIDI: (Int) -> MIDIViewModel

    /// `makeMIDI` makes the input handler of the mapping store with that number.
    init(store: DashboardStore, engine: FXMappingEngine, app: AppControls, makeMIDI: @escaping (Int) -> MIDIViewModel) {
        self.store = store
        self.engine = engine
        self.app = app
        self.makeMIDI = makeMIDI
        recent = RecentProfiles(store.profiles.map(\.id), key: Self.recentKey)
        MIDIMappingStore.addProfiles(store.profiles.map(\.id))
        for profile in store.profiles { makeModel(of: profile) }
    }

    /// The model of a profile that is there.
    func model(_ id: Int) -> DashboardModel {
        guard let model = models[id] else { fatalError("No Dashboard profile \(id)") }
        return model
    }

    /// The profile follows its inputs from here on, while it is ON.
    private func makeModel(of profile: DashboardProfile) {
        let id = profile.id
        let model = DashboardModel(profile: profile, engine: engine, app: app, midi: makeMIDI(id))
        model.showWindow = { [weak self] in self?.showWindow(id) }
        models[id] = model
        model.midi.onFeedbackSyncRequested = { [weak self] in
            self?.sendsAllLEDs = true
            self?.setNeedsLEDs()
        }
        subscriptions[id] = [
            model.changes.sink { [weak self, weak model] in
                guard let self, let model else { return }
                // The Effects window links to one control at a time.
                if model.isEditing { for other in self.models.values where other !== model { other.setEditing(false) } }
                self.changes.send()
            },
            model.changes.merge(with: model.valueChanges, model.midi.store.$mappings.map { _ in () })
                .sink { [weak self] in self?.setNeedsLEDs() },
        ]
    }

    // MARK: - LEDs

    /// Values change hundreds of times a second: the LEDs look at theirs once on the next turn.
    private func setNeedsLEDs() {
        guard !needsLEDs else { return }
        needsLEDs = true
        DispatchQueue.main.async { [weak self] in self?.updateLEDs() }
    }

    /// Shows on the controllers' buttons whether the buttons they work are on. One that works buttons of
    /// several profiles is lit while any of them is on.
    func updateLEDs() {
        needsLEDs = false
        var leds: [MIDIFeedbackLED: (isLit: Bool, midi: MIDIViewModel)] = [:]
        for model in models.values {
            for (led, isLit) in model.leds { leds[led] = (isLit || leds[led]?.isLit == true, model.midi) }
        }
        // First those that work nothing here any more: what uses them now shows its own state after that.
        for (led, shown) in shownLEDs where shown.isLit && leds[led] == nil { shown.midi.light(led, isOn: false) }
        for (led, new) in leds where sendsAllLEDs || shownLEDs[led]?.isLit != new.isLit { new.midi.light(led, isOn: new.isLit) }
        shownLEDs = leds
        sendsAllLEDs = false
    }

    /// The one used last, of those with a window if any has one. Nil without profiles.
    var front: DashboardModel? { recent.front.map(model) }

    /// `front`, or a new profile's where there is none.
    var frontOrNew: DashboardModel { front ?? model(add()) }

    /// The one whose selected control links to what is clicked in the Effects window.
    var linking: DashboardModel? { models.values.first { $0.linkingControl != nil } }

    /// The profiles' input handlers.
    var handlers: [MIDIViewModel] { models.values.map(\.midi) }

    func endEditing() {
        for model in models.values { model.setEditing(false) }
    }

    /// Lets go of every button, as the app quits.
    func releaseAll() {
        for model in models.values { model.releaseAll() }
    }

    // MARK: - Profiles

    var names: [(id: Int, name: String)] { store.profiles.map { ($0.id, $0.name) } }

    func problem(with name: String, renaming id: Int?) -> FXPresetNameProblem? { store.problem(with: name, renaming: id) }

    /// Adds a profile without controls.
    func add() -> Int { added(store.add(named: DashboardProfile.firstName)) }

    /// Adds a copy with the same controls and links. Not the inputs: both would follow them, and a
    /// button would turn on what the other just turned off.
    func duplicate(_ id: Int) -> Int? {
        guard let original = store.profile(id) else { return nil }
        return added(store.add(named: original.name, controls: original.controls.map { $0.copy(at: $0.place) }))
    }

    private func added(_ profile: DashboardProfile) -> Int {
        MIDIMappingStore.addProfiles([profile.id])
        makeModel(of: profile)
        recent.add([profile.id])
        changes.send()
        return profile.id
    }

    func rename(_ id: Int, to name: String) {
        store.rename(id, to: name)
        models[id]?.changes.send()
    }

    /// Makes the profiles those of a layout. The windows of those it lacks are closed already. Its
    /// inputs come with its other mappings; until then the new profiles have none.
    func restore(_ saved: [LayoutState.Dashboard]) {
        for id in store.profiles.map(\.id) where !saved.contains(where: { $0.id == id }) { delete(id) }
        for model in models.values {
            model.setEditing(false)
            model.releaseAll()
        }
        store.replaceAll(with: saved)
        let added = store.profiles.filter { models[$0.id] == nil }
        MIDIMappingStore.addProfiles(added.map(\.id))
        for profile in added { makeModel(of: profile) }
        recent.add(added.map(\.id))
        for model in models.values { model.profileWasReplaced() }
        changes.send()
    }

    /// Deletes the profile, whose window is closed, with its inputs. What it held is let go.
    func delete(_ id: Int) {
        guard let model = models.removeValue(forKey: id) else { return }
        model.setEditing(false)
        model.releaseAll()
        model.midi.cancelMapping()
        store.remove(id)
        recent.remove(id)
        subscriptions[id] = nil
        MIDIMappingStore.removeProfile(id)
        setNeedsLEDs()
        changes.send()
    }
}
