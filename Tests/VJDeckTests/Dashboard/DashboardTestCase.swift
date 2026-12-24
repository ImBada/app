import AppKit
import XCTest

/// A Dashboard with its own file, on decks 1 and 2 and a Master of its own.
@MainActor
class DashboardTestCase: XCTestCase {
    var url: URL!
    var players: [PlayerViewModel] = []
    var engine: FXMappingEngine!
    var store: DashboardStore!
    var midi: MIDIViewModel!
    var app: AppControls!
    var model: DashboardModel!

    override func setUp() async throws {
        try await super.setUp()
        resetStores()
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/dashboard.json")
        players = [PlayerViewModel(), PlayerViewModel()]
        engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false)
        engine.updateDecks([1: players[0], 2: players[1]])
        store = DashboardStore(url: url, delay: 60)
        midi = MIDIViewModel(deck: MIDIMappingStore.dashboardDeck, liveInputsEnabled: false)
        app = AppControls()
        model = DashboardModel(store: store, engine: engine, app: app, midi: midi)
    }

    override func tearDown() async throws {
        midi.cancelMapping()
        engine.midi.cancelMapping()
        players.forEach { $0.cleanup() }
        // XCTest keeps every test case alive until the suite ends: a Master view model left here
        // keeps following the registered decks and saving its layers over later tests' state.
        model = nil
        app = nil
        midi = nil
        store = nil
        engine = nil
        players = []
        FXStorage.flush()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        resetStores()
        for key in [MIDIMappingStore.effectStorageKey, MIDIMappingStore.dashboardStorageKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try await super.tearDown()
    }

    private func resetStores() {
        for store in MIDIMappingStore.shared.values {
            store.clearPendingTargets()
            store.isMappingMode = false
            store.mappings = [:]
        }
        MIDIViewModel.activeMappingDeck = nil
    }

    // MARK: Helpers

    func target(_ kind: String, _ control: FXControl, deck: Int = 1, number: Int = 1) -> FXMappingTarget {
        FXMappingTarget(scope: .deck(deck), kindID: kind, number: number, control: control)
    }

    func radius(deck: Int = 1, number: Int = 1) -> FXMappingTarget { target("blur", .parameter("radius"), deck: deck, number: number) }

    func setChain(_ effects: [FXInstance], deck: Int = 1) {
        engine.flush()
        engine.set(FXChain(effects), for: .deck(deck))
    }

    /// The published value.
    func value(_ target: FXMappingTarget) -> Float? {
        engine.flush()
        return engine.value(of: target)
    }

    /// A control with these links, placed beside the others.
    @discardableResult
    func add(_ kind: DashboardControl.Kind, _ links: [DashboardLink], mode: FXSwitchMode = .toggle, name: String = "",
             at place: DashboardPlace? = nil) -> UUID {
        var control = DashboardControl(kind: kind, place: place ?? store.controls.firstFree(columns: 8))
        control.links = links
        control.mode = mode
        control.name = name
        store.set(store.controls + [control])
        return control.id
    }

    func control(_ id: UUID) throws -> DashboardControl { try XCTUnwrap(store.control(id)) }
    func place(_ id: UUID) -> DashboardPlace? { store.control(id)?.place }

    func cc(_ number: UInt8, _ value: UInt8) {
        midi.processMIDIForTesting(MIDIMessageWithSource(status: 0xB0, data1: number, data2: value, sourceID: 42, sourceName: "Test"))
    }

    func note(_ number: UInt8, on: Bool) {
        midi.processMIDIForTesting(MIDIMessageWithSource(status: on ? 0x90 : 0x80, data1: number, data2: on ? 100 : 0,
                                                         sourceID: 42, sourceName: "Test"))
    }

    func map(_ id: UUID, cc number: UInt8, relative: MIDIRelativeMode? = nil) throws {
        var map = MIDIMap(target: .dashboard(try control(id).mappingTarget), channel: 0, noteOrCC: number, isCC: true,
                          deviceID: 0, deviceName: "All")
        map.relativeMode = relative
        XCTAssertTrue(MIDIMappingStore.dashboard.setMapping(map))
    }

    func map(_ id: UUID, note number: UInt8) throws {
        XCTAssertTrue(MIDIMappingStore.dashboard.setMapping(MIDIMap(
            target: .dashboard(try control(id).mappingTarget), channel: 0, noteOrCC: number, isCC: false, deviceID: 0, deviceName: "All")))
    }

    /// Lets the main queue run what the window scheduled.
    func nextTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
}

/// Links to effect controls, as most tests have them.
extension DashboardLink {
    init(target: FXMappingTarget, from: Float, to: Float) { self.init(target: .effect(target), from: from, to: to) }
}

extension DashboardControl {
    static func newLink(to target: FXMappingTarget, at value: Float?, for kind: Kind) -> DashboardLink? {
        newLink(to: .effect(target), at: value, for: kind)
    }
}

@MainActor
extension DashboardModel {
    @discardableResult
    func add(_ kind: DashboardControl.Kind, linking target: FXMappingTarget) -> UUID? { add(kind, linking: .effect(target)) }
    func toggleLink(to target: FXMappingTarget, of id: UUID) { toggleLink(to: .effect(target), of: id) }
    func reverseLink(_ target: FXMappingTarget, of id: UUID) { reverseLink(.effect(target), of: id) }
    func setLink(_ target: FXMappingTarget, of id: UUID, from: Float? = nil, to: Float? = nil, gesture: String? = nil) {
        setLink(.effect(target), of: id, from: from, to: to, gesture: gesture)
    }
}
