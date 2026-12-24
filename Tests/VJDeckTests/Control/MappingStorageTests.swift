import XCTest

/// What the mapping stores keep in UserDefaults when part of it is unreadable, such as a later
/// build's actions after going back to this one.
@MainActor
final class MappingStorageTests: XCTestCase {
    private let defaults = UserDefaults.standard
    private let midiKey = "MIDIMappings_deck8", oscKey = "OSCMappings_deck8"
    private var clock: MIDIMappingStore { MIDIMappingStore.forDeck(MIDIMappingStore.clockDeck) }

    private static let future = #"{"action":"Future Action","inputKind":"midi","channel":3,"noteOrCC":9,"isCC":false,"deviceID":7,"deviceName":"Pad","relativeDirection":1,"extra":{"ratio":[1,2.5]}}"#
    private static let futureKey = #"{"action":"Future Action","inputKind":"keyboard","channel":0,"noteOrCC":0,"isCC":false,"keyboardInput":{"characters":"q","keyCode":12,"modifiers":0}}"#
    private static let futureOSC = #"{"action":"Future Action","inputKind":"osc","channel":0,"noteOrCC":0,"isCC":false,"oscAddress":"\/future"}"#
    private static let tap = #"{"action":"Tap Tempo","inputKind":"midi","channel":0,"noteOrCC":20,"isCC":false,"deviceID":0,"deviceName":"All","relativeDirection":1}"#
    private static let tapOSC = #"{"action":"Tap Tempo","inputKind":"osc","channel":0,"noteOrCC":0,"isCC":false,"deviceID":0,"deviceName":"OSC","oscAddress":"\/tap","relativeDirection":1}"#

    override func setUp() async throws {
        try await super.setUp()
        resetStorage()
    }

    override func tearDown() async throws {
        resetStorage()
        try await super.tearDown()
    }

    /// Clearing `mappings` keeps what is unreadable: the keys go too.
    private func resetStorage() {
        for store in MIDIMappingStore.shared.values {
            store.clearPendingTargets()
            store.isMappingMode = false
            store.mappings = [:]
        }
        for key in [midiKey, oscKey] {
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: key + ".unreadable")
        }
        clock.reloadForTesting()
    }

    private func store(midi: [String], osc: [String]) {
        defaults.set(list(midi), forKey: midiKey)
        defaults.set(list(osc), forKey: oscKey)
        clock.reloadForTesting()
    }

    private func list(_ records: [String]) -> Data { Data("[\(records.joined(separator: ","))]".utf8) }

    private func records(_ key: String) throws -> [NSDictionary] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: key))) as? [NSDictionary])
    }

    private func actions(_ key: String) throws -> [String] {
        try records(key).compactMap { $0["action"] as? String }
    }

    /// The three records of the unknown action, each once, unchanged and under its own key.
    private func assertFutureRecordsAreKept(_ step: String, line: UInt = #line) throws {
        func isFuture(_ record: NSDictionary) -> Bool { record["action"] as? String == "Future Action" }
        func parsed(_ records: [String]) throws -> [NSDictionary] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: list(records)) as? [NSDictionary])
        }
        XCTAssertEqual(try records(midiKey).filter(isFuture), try parsed([Self.future, Self.futureKey]), step, line: line)
        XCTAssertEqual(try records(oscKey).filter(isFuture), try parsed([Self.futureOSC]), step, line: line)
    }

    private func note(_ action: MIDIAction, _ number: UInt8) -> MIDIMap {
        MIDIMap(action: action, channel: 0, noteOrCC: number, isCC: false, deviceID: 0, deviceName: "All")
    }

    func testMappingsBesideAnUnknownActionWork() throws {
        store(midi: [Self.future, Self.tap, Self.futureKey], osc: [Self.futureOSC, Self.tapOSC])

        XCTAssertEqual(clock.sortedMappings.map(\.kind), [.midi, .osc])
        let press = MIDIMessageWithSource(status: 0x90, data1: 20, data2: 100, sourceID: 5, sourceName: "Pad")
        XCTAssertEqual(clock.mapping(forMessage: press)?.action, .clockTap)
        XCTAssertEqual(clock.mapping(forOSCAddress: "/tap")?.action, .clockTap)
        XCTAssertNil(clock.mapping(forOSCAddress: "/future"))
        XCTAssertEqual(defaults.data(forKey: midiKey), list([Self.future, Self.tap, Self.futureKey]), "loading writes nothing")
        XCTAssertEqual(defaults.data(forKey: oscKey), list([Self.futureOSC, Self.tapOSC]))
    }

    func testUnknownActionsSurviveEditsAndConflicts() throws {
        store(midi: [Self.future, Self.tap, Self.futureKey], osc: [Self.futureOSC, Self.tapOSC])

        XCTAssertTrue(clock.setMapping(note(.clockQuantize, 21)))
        try assertFutureRecordsAreKept("created")
        XCTAssertEqual(try actions(midiKey).filter { $0 != "Future Action" }.count, 2)

        XCTAssertTrue(clock.setMapping(note(.clockTap, 22)))
        XCTAssertTrue(clock.setMapping(MIDIMap(action: .clockTap, oscAddress: "/tap2")))
        try assertFutureRecordsAreKept("changed")

        clock.removeMapping(for: .clockQuantize, kind: .midi)
        try assertFutureRecordsAreKept("removed")

        let deck = MIDIMappingStore.forDeck(2)
        XCTAssertTrue(deck.setMapping(note(.cue, 22)))
        XCTAssertTrue(deck.setMapping(MIDIMap(action: .cue, oscAddress: "/tap2")))
        XCTAssertTrue(clock.mappings.isEmpty, "the deck took both inputs")
        try assertFutureRecordsAreKept("taken by another deck")
        XCTAssertEqual(try actions(midiKey) + actions(oscKey), Array(repeating: "Future Action", count: 3))
    }

    /// As for effect mappings: a layout replaces the mappings this build knows and leaves the rest.
    func testUnknownActionsSurviveLoadingALayout() throws {
        for maps in [[:], [MIDIMappingStore.clockDeck: [note(.clockTap, 30), MIDIMap(action: .clockTap, oscAddress: "/t")]]] {
            store(midi: [Self.future, Self.tap, Self.futureKey], osc: [Self.futureOSC, Self.tapOSC])
            MIDIMappingStore.replaceAllMappings(with: maps) { _ in true }
            try assertFutureRecordsAreKept("\(maps.count) stores in the layout")
            XCTAssertEqual(clock.sortedMappings.count, maps.values.joined().count)
            XCTAssertEqual(try actions(midiKey).count, 2 + maps.count)
            XCTAssertEqual(try actions(oscKey).count, 1 + maps.count)
        }
    }

    func testReloadingAndSavingAgainAddsNothing() throws {
        store(midi: [Self.future, Self.tap, Self.futureKey], osc: [Self.futureOSC, Self.tapOSC])
        for round in 1...3 {
            XCTAssertTrue(clock.setMapping(note(.clockTap, UInt8(20 + round))))
            clock.reloadForTesting()
            clock.reloadForTesting()
            try assertFutureRecordsAreKept("round \(round)")
            XCTAssertEqual(try records(midiKey).count, 3)
            XCTAssertEqual(try records(oscKey).count, 2)
            XCTAssertEqual(clock.midiMapping(for: .clockTap)?.noteOrCC, UInt8(20 + round))
        }
    }

    /// A value that is not a list stays where it is until mappings replace it, then under a key
    /// of its own.
    func testAValueThatIsNotAListIsKept() throws {
        let clockMaps = [note(.clockTap, 20), MIDIMap(action: .clockTap, oscAddress: "/tap")]
        for (key, map) in zip([midiKey, oscKey], clockMaps) {
            for original in [Data("not a list".utf8), Data(#"{"version":2,"mappings":[]}"#.utf8), Data()] {
                resetStorage()
                defaults.set(original, forKey: key)
                clock.reloadForTesting()
                XCTAssertTrue(clock.mappings.isEmpty)

                MIDIMappingStore.replaceAllMappings(with: [:]) { _ in true }
                XCTAssertEqual(defaults.data(forKey: key), original, key)

                XCTAssertTrue(clock.setMapping(map))
                XCTAssertEqual(try actions(key), ["Tap Tempo"])
                XCTAssertEqual(defaults.data(forKey: key + ".unreadable"), original, key)

                clock.reloadForTesting()
                clock.mappings = [:]
                XCTAssertEqual(defaults.data(forKey: key + ".unreadable"), original, key)
            }
        }
    }

    /// The effects list keeps its original the same way.
    func testAnEffectsValueThatIsNotAListIsKept() throws {
        let effects = MIDIMappingStore.effects, key = MIDIMappingStore.effectStorageKey
        let original = Data("not a list".utf8)
        defer {
            for key in [key, key + ".unreadable"] { defaults.removeObject(forKey: key) }
            effects.reloadForTesting()
        }
        defaults.set(original, forKey: key)
        effects.reloadForTesting()
        let blur = FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .on)
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(blur), oscAddress: "/blur")))
        XCTAssertEqual(try records(key).count, 1)
        XCTAssertEqual(defaults.data(forKey: key + ".unreadable"), original)
    }

    /// A record this build decodes but cannot use is dropped, as before.
    func testAnInvalidActionRecordIsStillDropped() throws {
        let fader = #"{"action":"Volume","channel":0,"noteOrCC":7,"isCC":false}"#
        store(midi: [Self.tap, fader], osc: [Self.tapOSC])
        XCTAssertEqual(try actions(midiKey), ["Tap Tempo"])
        XCTAssertEqual(clock.sortedMappings.count, 2)

        store(midi: [Self.tap, fader, Self.future, Self.futureKey], osc: [Self.futureOSC])
        XCTAssertTrue(clock.setMapping(note(.clockQuantize, 21)))
        try assertFutureRecordsAreKept("beside an invalid record")
        XCTAssertFalse(try actions(midiKey).contains("Volume"))
    }
}
