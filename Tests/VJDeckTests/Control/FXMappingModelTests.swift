import AppKit
import XCTest

/// Effect mapping targets and their storage, next to the action formats that
/// builds before effect mappings must keep reading.
@MainActor
final class FXMappingModelTests: XCTestCase {
    /// Written by the build before effect mappings (5d6810a), MIDI and keyboard key.
    private static let midiFixture = #"[{"action":"Play\/Pause","channel":0,"deviceID":1234567,"deviceName":"DDJ-400","group":0,"inputKind":"midi","isCC":false,"noteOrCC":36,"relativeDirection":1},{"action":"Volume","channel":255,"deviceID":0,"deviceName":"All","inputKind":"midi","isCC":true,"noteOrCC":21,"relativeDirection":1},{"action":"Jog Wheel","channel":1,"deviceID":42,"deviceName":"CDJ","group":0,"inputKind":"midi","isCC":true,"noteOrCC":33,"relativeDirection":-1,"relativeMode":"binaryOffset"},{"action":"Cue","channel":0,"deviceID":0,"deviceName":"Keyboard","inputKind":"keyboard","isCC":false,"keyboardInput":{"characters":" ","keyCode":49,"modifiers":0},"noteOrCC":0,"relativeDirection":1},{"action":"Hot Cue 1","channel":0,"deviceID":0,"deviceName":"Keyboard","inputKind":"keyboard","isCC":false,"keyboardInput":{"characters":"1","keyCode":18,"modifiers":131072},"noteOrCC":0,"relativeDirection":1}]"#
    /// The same build's OSC key.
    private static let oscFixture = #"[{"action":"Play\/Pause","channel":0,"deviceID":0,"deviceName":"OSC","inputKind":"osc","isCC":false,"noteOrCC":0,"oscAddress":"\/deck1\/play","relativeDirection":1},{"action":"Volume","channel":0,"deviceID":0,"deviceName":"OSC","inputKind":"osc","isCC":false,"noteOrCC":0,"oscAddress":"\/1\/fader1","relativeDirection":1}]"#

    private let defaults = UserDefaults.standard

    override func setUp() async throws {
        try await super.setUp()
        resetStores()
    }

    override func tearDown() async throws {
        resetStores()
        defaults.removeObject(forKey: MIDIMappingStore.effectStorageKey)
        MIDIMappingStore.effects.reloadForTesting()
        try await super.tearDown()
    }

    private func resetStores() {
        for store in MIDIMappingStore.shared.values {
            store.pendingAction = nil
            store.pendingEffect = nil
            store.isMappingMode = false
            store.mappings = [:]
        }
        MIDIViewModel.activeMappingDeck = nil
    }

    private func records(_ data: Data?) throws -> Set<NSDictionary> {
        let array = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [NSDictionary])
        return Set(array)
    }

    private func blur(_ control: FXControl = .parameter("radius"), scope: FXScope = .deck(1), number: Int = 1) -> FXMappingTarget {
        FXMappingTarget(scope: scope, kindID: "blur", number: number, control: control)
    }

    private func cc(_ target: MappingTarget, _ number: UInt8, channel: UInt8 = 0) -> MIDIMap {
        MIDIMap(target: target, channel: channel, noteOrCC: number, isCC: true, deviceID: 0, deviceName: "All")
    }

    private func note(_ target: MappingTarget, _ number: UInt8) -> MIDIMap {
        MIDIMap(target: target, channel: 0, noteOrCC: number, isCC: false, deviceID: 0, deviceName: "All")
    }

    // MARK: - Earlier formats

    func testMappingsStoredBeforeEffectMappingsLoadWorkAndKeepTheirFormat() throws {
        let midiKey = "MIDIMappings_deck2", oscKey = "OSCMappings_deck2"
        defaults.set(Data(Self.midiFixture.utf8), forKey: midiKey)
        defaults.set(Data(Self.oscFixture.utf8), forKey: oscKey)
        let store = MIDIMappingStore.forDeck(2)
        store.reloadForTesting()

        XCTAssertEqual(store.mappings(for: .playPause).map(\.kind), [.midi, .osc])
        XCTAssertEqual(store.mappings(for: .volume).map(\.kind), [.midi, .osc])
        XCTAssertEqual(store.midiMapping(for: .jogWheel)?.relativeMode, .binaryOffset)
        XCTAssertEqual(store.midiMapping(for: .jogWheel)?.relativeDirection, -1)
        XCTAssertEqual(store.mappings(for: .cue).first?.keyboardInput?.keyCode, 49)
        XCTAssertEqual(store.mappings(for: .hotCue1).first?.keyboardInput?.modifiers, NSEvent.ModifierFlags.shift.rawValue)

        let midi = MIDIViewModel(deck: 2, liveInputsEnabled: false)
        var actions: [MIDIAction] = []
        var values: [Float] = []
        var jog: [Int] = []
        midi.onAction = { actions.append($0) }
        midi.onCCValue = { if $0 == .volume { values.append($1) } }
        midi.onRelativeCCValue = { action, delta, _ in if action == .jogWheel { jog.append(delta) } }
        midi.processMIDIForTesting(MIDIMessageWithSource(status: 0x90, data1: 36, data2: 127, sourceID: 1234567, sourceName: "DDJ-400"))
        midi.processMIDIForTesting(MIDIMessageWithSource(status: 0xB3, data1: 21, data2: 127, sourceID: 9, sourceName: "Any"))
        midi.processMIDIForTesting(MIDIMessageWithSource(status: 0xB1, data1: 33, data2: 66, sourceID: 42, sourceName: "CDJ"))
        midi.processOSCForTesting(OSCInputMessage(address: "/deck1/play", arguments: [.float32(1)], sender: "127.0.0.1:9000"))
        midi.processOSCForTesting(OSCInputMessage(address: "/1/fader1", arguments: [.float32(0.5)], sender: "127.0.0.1:9000"))
        XCTAssertEqual(actions, [.playPause, .playPause])
        XCTAssertEqual(values, [1, 0.5])
        XCTAssertEqual(jog, [-2])

        // Saving writes the same records back, without effect fields.
        store.removeMapping(for: .stop, kind: .midi)
        XCTAssertEqual(try records(defaults.data(forKey: midiKey)), try records(Data(Self.midiFixture.utf8)))
        XCTAssertEqual(try records(defaults.data(forKey: oscKey)), try records(Data(Self.oscFixture.utf8)))
        XCTAssertNil(defaults.data(forKey: MIDIMappingStore.effectStorageKey))
    }

    func testMappingsFromBeforeDeviceScopesStillLoad() throws {
        defaults.set(Data(#"[{"action":"Stop","channel":0,"noteOrCC":40,"isCC":false}]"#.utf8), forKey: "MIDIMappings_deck4")
        let store = MIDIMappingStore.forDeck(4)
        store.reloadForTesting()
        let map = try XCTUnwrap(store.midiMapping(for: .stop))
        XCTAssertEqual(map.deviceID, MIDIMap.allDevicesID)
        XCTAssertEqual(map.noteOrCC, 40)
        XCTAssertEqual(store.mapping(forMessage: MIDIMessageWithSource(status: 0x90, data1: 40, data2: 100, sourceID: 5, sourceName: "X"))?.action, .stop)
    }

    // MARK: - Effect storage

    func testEffectMappingsUseTheirOwnKeyAndReadablePaths() throws {
        let effects = MIDIMappingStore.effects
        let deck = MIDIMappingStore.forDeck(1)
        deck.setMapping(MIDIMap(action: .volume, channel: 0, noteOrCC: 7, isCC: true, deviceID: 0, deviceName: "All"))
        let deckData = defaults.data(forKey: "MIDIMappings_deck1")

        var on = note(.effect(blur(.on)), 60)
        on.switchMode = .hold
        XCTAssertTrue(effects.setMapping(cc(.effect(blur()), 21)))
        XCTAssertTrue(effects.setMapping(on))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(blur(.mix, scope: .master, number: 2)), oscAddress: "/tablet/mix")))
        let position = FXMappingTarget(scope: .deck(2), kindID: "transform", number: 1, control: .axis("position", .x))
        XCTAssertTrue(effects.setMapping(cc(.effect(position), 40)))
        XCTAssertFalse(effects.setMapping(MIDIMap(target: .effect(position), keyboardInput: KeyboardInput(keyCode: 1, characters: "s", modifiers: 0))),
                       "an axis takes faders only")

        XCTAssertEqual(defaults.data(forKey: "MIDIMappings_deck1"), deckData, "action keys are untouched")
        XCTAssertNil(defaults.data(forKey: "MIDIMappings_deck7"))
        XCTAssertNil(defaults.data(forKey: "OSCMappings_deck7"))
        let stored = try JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: MIDIMappingStore.effectStorageKey))) as? [[String: Any]]
        let targets = try XCTUnwrap(stored).compactMap { $0["effect"] as? NSDictionary }
        XCTAssertEqual(targets, [
            ["scope": "deck1", "kind": "blur", "number": 1, "control": "on"] as NSDictionary,
            ["scope": "deck1", "kind": "blur", "number": 1, "control": "radius"],
            ["scope": "deck2", "kind": "transform", "number": 1, "control": "position/x"],
            ["scope": "master", "kind": "blur", "number": 2, "control": "mix"],
        ])
        XCTAssertEqual(try XCTUnwrap(stored).compactMap { $0["switchMode"] as? String }, ["hold"])
        XCTAssertTrue(try XCTUnwrap(stored).allSatisfy { $0["action"] == nil })

        effects.reloadForTesting()
        XCTAssertEqual(effects.mappings(for: .effect(blur(.on))).first?.switchMode, .hold)
        XCTAssertEqual(effects.mappings(for: .effect(blur())).first?.noteOrCC, 21)
        XCTAssertEqual(effects.mappings(for: .effect(position)).first?.noteOrCC, 40)
        XCTAssertEqual(effects.mapping(forOSCAddress: "/tablet/mix")?.effect, blur(.mix, scope: .master, number: 2))
        XCTAssertTrue(MIDIMappingStore.hasLearnedOSCAddress("/tablet/mix"))
        XCTAssertFalse(MIDIMappingStore.hasLearnedOSCAddress("/deck1/fx/blur/mix"))
    }

    /// Step is written only when chosen; records without it, from before the
    /// mode, read as Position. Action mappings never carry it.
    func testDropdownModeIsStoredOnlyForStep() throws {
        let effects = MIDIMappingStore.effects
        let mode = FXMappingTarget(scope: .deck(1), kindID: "mirror", number: 1, control: .parameter("mode"))
        let direction = FXMappingTarget(scope: .deck(1), kindID: "wave-warp", number: 1, control: .parameter("direction"))
        var step = cc(.effect(mode), 32)
        step.choiceMode = .step
        XCTAssertTrue(effects.setMapping(step))
        XCTAssertTrue(effects.setMapping(cc(.effect(direction), 33)))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(direction), oscAddress: "/1/fader4")))

        let stored = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(defaults.data(forKey: MIDIMappingStore.effectStorageKey))) as? [[String: Any]])
        XCTAssertEqual(stored.count, 3)
        XCTAssertEqual(stored.compactMap { $0["choiceMode"] as? String }, ["step"])
        XCTAssertEqual((stored.first { $0["choiceMode"] != nil }?["effect"] as? NSDictionary)?["control"] as? String, "mode")

        effects.reloadForTesting()
        XCTAssertEqual(effects.mappings(for: .effect(mode)).first?.choiceMode, .step)
        XCTAssertEqual(effects.mappings(for: .effect(direction)).map(\.choiceMode), [.position, .position])

        let earlier = #"{"effect":{"scope":"deck1","kind":"mirror","number":1,"control":"mode"},"channel":0,"deviceID":0,"deviceName":"All","inputKind":"midi","isCC":true,"noteOrCC":32,"relativeDirection":1}"#
        XCTAssertEqual(try JSONDecoder().decode(MIDIMap.self, from: Data(earlier.utf8)).choiceMode, .position)

        var action = MIDIMap(action: .volume, channel: 0, noteOrCC: 7, isCC: true, deviceID: 0, deviceName: "All")
        action.choiceMode = .step
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(action)) as? [String: Any])
        XCTAssertNil(encoded["choiceMode"])
    }

    func testEffectRecordsThisBuildCannotReadSurviveEdits() throws {
        let valid = #"{"effect":{"scope":"deck1","kind":"blur","number":1,"control":"radius"},"inputKind":"midi","channel":0,"noteOrCC":1,"isCC":true,"deviceID":0,"deviceName":"All","relativeDirection":1}"#
        let preset = #"{"preset":{"scope":"deck1","name":"Wash"},"inputKind":"midi","channel":0,"noteOrCC":2,"isCC":false,"deviceID":0,"deviceName":"All","relativeDirection":1}"#
        let futureEffect = #"{"effect":{"scope":"deck1","kind":"bloom","number":1,"control":"amount"},"inputKind":"osc","channel":0,"noteOrCC":0,"isCC":false,"deviceID":0,"deviceName":"OSC","oscAddress":"\/bloom","relativeDirection":1}"#
        defaults.set(Data("[\(valid),\(preset),\(futureEffect),42]".utf8), forKey: MIDIMappingStore.effectStorageKey)
        let effects = MIDIMappingStore.effects
        effects.reloadForTesting()
        XCTAssertEqual(effects.sortedMappings.map(\.noteOrCC), [1])
        let unreadable = try records(Data("[\(preset),\(futureEffect)]".utf8))

        XCTAssertTrue(effects.setMapping(note(.effect(blur(.on)), 3)))
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: MIDIMappingStore.effectStorageKey))) as? [Any])
        XCTAssertEqual(stored.count, 5)
        XCTAssertTrue(unreadable.isSubset(of: Set(stored.compactMap { $0 as? NSDictionary })))
        XCTAssertTrue(stored.contains { ($0 as? Int) == 42 })

        effects.mappings = [:]
        stored = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: MIDIMappingStore.effectStorageKey))) as? [Any])
        XCTAssertEqual(stored.count, 3)
        XCTAssertTrue(unreadable.isSubset(of: Set(stored.compactMap { $0 as? NSDictionary })))
    }

    // MARK: - Order and writes

    /// Actions in `MIDIAction` order, then effects in the Effects window's order, then presets,
    /// in storage and in layout presets, whatever order they were learned in.
    func testRecordsKeepTheirOrderWhateverWasLearnedFirst() throws {
        let deck = MIDIMappingStore.forDeck(1), effects = MIDIMappingStore.effects
        for (action, number) in [(MIDIAction.volume, 3), (.cue, 2), (.playPause, 1)] {
            XCTAssertTrue(deck.setMapping(cc(.action(action), UInt8(number))))
        }
        XCTAssertTrue(deck.setMapping(MIDIMap(action: .volume, oscAddress: "/v")))
        XCTAssertTrue(deck.setMapping(MIDIMap(action: .playPause, oscAddress: "/p")))
        XCTAssertTrue(effects.setMapping(note(.preset(FXPresetTarget(scope: .master, id: UUID())), 14)))
        XCTAssertTrue(effects.setMapping(note(.preset(FXPresetTarget(scope: .deck(1), id: UUID())), 13)))
        XCTAssertTrue(effects.setMapping(cc(.effect(blur(scope: .master)), 12)))
        XCTAssertTrue(effects.setMapping(note(.effect(blur(.on)), 11)))

        func numbers(_ key: String) throws -> [Int] {
            let stored = try JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: key))) as? [[String: Any]]
            return try XCTUnwrap(stored).compactMap { $0["noteOrCC"] as? Int }
        }
        XCTAssertEqual(try numbers("MIDIMappings_deck1"), [1, 2, 3])
        XCTAssertEqual(try numbers(MIDIMappingStore.effectStorageKey), [11, 12, 13, 14])
        let all = MIDIMappingStore.allMappings()
        XCTAssertEqual(all[1]?.compactMap(\.action), [.playPause, .playPause, .cue, .volume, .volume])
        XCTAssertEqual(all[MIDIMappingStore.effectsDeck]?.map(\.noteOrCC), [11, 12, 13, 14])
    }

    /// As at launch: the lower deck keeps a shared input, an action keeps it over an effect even
    /// on a mini deck, and an effect keeps it over a preset.
    func testSharedInputsGoToTheLowerDeckThenActionsThenEffects() {
        let preset = MappingTarget.preset(FXPresetTarget(scope: .deck(1), id: UUID()))
        MIDIMappingStore.replaceAllMappings(with: [
            2: [note(.action(.stop), 1)],
            1: [note(.action(.cue), 1), note(.action(.playPause), 1), note(.action(.stop), 5)],
            101: [note(.action(.playPause), 2)],
            MIDIMappingStore.effectsDeck: [
                note(preset, 4), MIDIMap(target: preset, oscAddress: "/kept"),
                note(.effect(blur(.on)), 2), note(.effect(blur(.on, number: 2)), 4),
            ],
        ]) { _ in true }

        let all = MIDIMappingStore.allMappings()
        XCTAssertEqual(all.keys.sorted(), [1, MIDIMappingStore.effectsDeck, 101])
        XCTAssertEqual(all[1]?.map(\.target), [.action(.playPause), .action(.stop)])
        XCTAssertEqual(all[101]?.map(\.target), [.action(.playPause)])
        XCTAssertEqual(all[MIDIMappingStore.effectsDeck]?.map(\.target), [.effect(blur(.on, number: 2)), preset])
        XCTAssertEqual(all[MIDIMappingStore.effectsDeck]?.map(\.kind), [.midi, .osc])
    }

    /// A learned input publishes and writes only the stores it changes.
    func testOnlyChangedStoresPublishAndSave() {
        let deck1 = MIDIMappingStore.forDeck(1), deck2 = MIDIMappingStore.forDeck(2), effects = MIDIMappingStore.effects
        let preset = MappingTarget.preset(FXPresetTarget(scope: .deck(1), id: UUID()))
        XCTAssertTrue(deck2.setMapping(note(.action(.cue), 2)))
        XCTAssertTrue(effects.setMapping(note(.effect(blur(.on)), 3)))
        XCTAssertTrue(effects.setMapping(note(preset, 4)))

        let marker = Data("untouched".utf8)
        let keys = ["MIDIMappings_deck2", MIDIMappingStore.effectStorageKey]
        for key in keys { defaults.set(marker, forKey: key) }
        func isUntouched(_ key: String) -> Bool { defaults.data(forKey: key) == marker }
        var changes: [Int] = []
        let watches = [deck1, deck2, effects].map { store in store.objectWillChange.sink { changes.append(store.deck) } }
        defer { watches.forEach { $0.cancel() } }

        XCTAssertTrue(deck1.setMapping(note(.action(.playPause), 1)))
        XCTAssertEqual(changes, [1])
        XCTAssertTrue(keys.allSatisfy(isUntouched))

        XCTAssertTrue(deck1.setMapping(note(.action(.playPause), 2)))
        XCTAssertEqual(changes.sorted(), [1, 1, 2])
        XCTAssertFalse(isUntouched("MIDIMappings_deck2"))
        XCTAssertTrue(isUntouched(MIDIMappingStore.effectStorageKey))

        changes = []
        XCTAssertTrue(deck1.setMapping(note(.action(.playPause), 4)))
        XCTAssertEqual(changes.sorted(), [1, MIDIMappingStore.effectsDeck])
        XCTAssertFalse(isUntouched(MIDIMappingStore.effectStorageKey))
        XCTAssertEqual(MIDIMappingStore.allMappings()[MIDIMappingStore.effectsDeck]?.map(\.target), [.effect(blur(.on))])

        changes = []
        defaults.set(marker, forKey: MIDIMappingStore.effectStorageKey)
        XCTAssertEqual(effects.removePresetMappings(UUID()), 0)
        XCTAssertEqual(changes, [], "no input loaded that preset")
        XCTAssertTrue(isUntouched(MIDIMappingStore.effectStorageKey))
    }

    /// The Effects window refreshes for effect and preset inputs, and for no other store's.
    func testEffectMappingChangesCoverEffectsAndPresets() {
        let midi = MIDIViewModel(deck: MIDIMappingStore.effectsDeck, liveInputsEnabled: false)
        var changes = 0
        let watch = midi.effectMappingChanges.sink { changes += 1 }
        defer { watch.cancel() }
        changes = 0
        XCTAssertTrue(midi.store.setMapping(note(.effect(blur(.on)), 1)))
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(midi.store.setMapping(note(.preset(FXPresetTarget(scope: .deck(1), id: UUID())), 2)))
        XCTAssertEqual(changes, 2)
        XCTAssertTrue(MIDIMappingStore.forDeck(1).setMapping(note(.action(.cue), 3)))
        XCTAssertEqual(changes, 2)
    }

    /// Loading writes storage back only to drop records it cleaned up, and never while the
    /// other key is unreadable.
    func testLoadingRewritesStorageOnlyAfterACleanup() throws {
        let store = MIDIMappingStore.forDeck(4)
        let midiKey = "MIDIMappings_deck4", oscKey = "OSCMappings_deck4"
        let stop = #"{"action":"Stop","channel":0,"noteOrCC":40,"isCC":false}"#
        let later = #"{"action":"Stop","channel":0,"noteOrCC":41,"isCC":false}"#
        let invalid = #"{"action":"Volume","channel":0,"noteOrCC":7,"isCC":false}"#
        func load(_ midi: [String], osc: String? = nil) -> Data {
            let data = Data("[\(midi.joined(separator: ","))]".utf8)
            defaults.set(data, forKey: midiKey)
            defaults.set(osc.map { Data($0.utf8) }, forKey: oscKey)
            store.reloadForTesting()
            return data
        }

        var data = load([stop])
        XCTAssertEqual(defaults.data(forKey: midiKey), data)
        for dropped in [invalid, later] {
            data = load([stop, dropped], osc: #"[{"action":"Future Action"}]"#)
            XCTAssertEqual(defaults.data(forKey: midiKey), data, "the OSC key is unreadable")
            data = load([stop, dropped])
            XCTAssertNotEqual(defaults.data(forKey: midiKey), data)
            XCTAssertEqual(try records(defaults.data(forKey: midiKey)).count, 1)
        }
        XCTAssertEqual(store.midiMapping(for: .stop)?.noteOrCC, 41, "the last record of a kind wins")

        let effects = MIDIMappingStore.effects
        let effectKey = MIDIMappingStore.effectStorageKey
        let id = UUID().uuidString
        for target in [#""effect":{"scope":"deck1","kind":"blur","number":1,"control":"on"}"#,
                       #""preset":{"scope":"deck1","id":"\#(id)"}"#] {
            let first = "{\(target),\"channel\":0,\"noteOrCC\":1,\"isCC\":false}"
            let second = "{\(target),\"channel\":0,\"noteOrCC\":2,\"isCC\":false}"
            defaults.set(Data("[\(first),42]".utf8), forKey: effectKey)
            effects.reloadForTesting()
            XCTAssertEqual(defaults.data(forKey: effectKey), Data("[\(first),42]".utf8))
            defaults.set(Data("[\(first),\(second),42]".utf8), forKey: effectKey)
            effects.reloadForTesting()
            let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: effectKey))) as? [Any])
            XCTAssertEqual(stored.compactMap { ($0 as? [String: Any])?["noteOrCC"] as? Int }, [2])
            XCTAssertEqual(stored.last as? Int, 42)
        }

        let unreadable = Data("not a list".utf8)
        defaults.set(unreadable, forKey: effectKey)
        effects.reloadForTesting()
        XCTAssertEqual(defaults.data(forKey: effectKey), unreadable)
        XCTAssertNil(MIDIMappingStore.allMappings()[MIDIMappingStore.effectsDeck])
    }

    // MARK: - Targets

    func testKindIDsNeverEndInANumberAndControlsHaveAddresses() {
        var kinds = Set<String>()
        for definition in FXDefinition.all {
            XCTAssertTrue(kinds.insert(definition.id).inserted, definition.id)
            XCTAssertNil(definition.id.range(of: #"-[0-9]+$"#, options: .regularExpression),
                         "\(definition.id) would read as a numbered instance in /deck1/fx/<kind>-<n>")
            XCTAssertNil(definition.id.range(of: "/"), definition.id)
            for parameter in definition.parameters {
                XCTAssertFalse(["on", "mix", ""].contains(parameter.id), "\(definition.id).\(parameter.id)")
                XCTAssertNil(parameter.id.range(of: "/"), parameter.id)
            }
            for control in Self.controls(of: definition) {
                for number in [1, 2] {
                    let target = FXMappingTarget(scope: .master, kindID: definition.id, number: number, control: control)
                    XCTAssertTrue(OSCAddress.isValidMappingAddress(target.oscAddress), target.oscAddress)
                    XCTAssertEqual(FXControl(path: control.path), control)
                    XCTAssertNotNil(target.role, target.oscAddress)
                }
            }
        }
        XCTAssertEqual(FXDefinition.byID.count, FXDefinition.all.count)
    }

    /// Every mappable control: colors and texts are not, and points map per axis.
    static func controls(of definition: FXDefinition) -> [FXControl] {
        [.on, .mix] + definition.parameters.flatMap { parameter -> [FXControl] in
            switch parameter.kind {
            case .color, .text, .time, .font, .page, .pageSize, .css: return []
            case .point: return FXAxis.allCases.map { .axis(parameter.id, $0) }
            default: return [.parameter(parameter.id)]
            }
        }
    }

    func testTitlesAndFixedAddresses() {
        XCTAssertEqual(blur().title, "Deck 1 · Blur · Radius")
        XCTAssertEqual(blur().oscAddress, "/deck1/fx/blur/radius")
        let shift = FXMappingTarget(scope: .master, kindID: "rgb-shift", number: 2, control: .parameter("distance"))
        XCTAssertEqual(shift.title, "Master · RGB Shift 2 · Distance")
        XCTAssertEqual(shift.oscAddress, "/master/fx/rgb-shift-2/distance")
        let pad = FXMappingTarget(scope: .deck(3), kindID: "kaleidoscope", number: 1, control: .axis("center", .y))
        XCTAssertEqual(pad.title, "Deck 3 · Kaleidoscope · Center Y")
        XCTAssertEqual(pad.oscAddress, "/deck3/fx/kaleidoscope/center/y")
        XCTAssertEqual(blur(.on, scope: .deck(4), number: 3).title, "Deck 4 · Blur 3 · On/Off")
        var map = cc(.effect(blur()), 21)
        map.deviceID = 77
        map.deviceName = "X1"
        XCTAssertEqual(map.displayString, "CC 21 (Ch1) — X1")
        map.relativeMode = .twosComplement
        XCTAssertEqual(map.inputDisplayString, "CC 21 (Ch1) [Relative 0 (1 / 127)]")
    }

    func testEachControlTakesTheInputsItsRoleAllows() {
        let key = KeyboardInput(keyCode: 0, characters: "a", modifiers: 0)
        func inputs(_ target: FXMappingTarget) -> [Bool] {
            var relative = cc(.effect(target), 1)
            relative.relativeMode = .binaryOffset
            return [cc(.effect(target), 1), note(.effect(target), 1), MIDIMap(target: .effect(target), keyboardInput: key),
                    MIDIMap(target: .effect(target), oscAddress: "/a"), relative].map(\.isValidForAction)
        }
        //                                                 CC    note   key    OSC   relative CC
        XCTAssertEqual(inputs(blur()), [true, false, false, true, true])
        XCTAssertEqual(inputs(blur(.mix)), [true, false, false, true, true])
        XCTAssertEqual(inputs(blur(.on)), [true, true, true, true, false])
        let invert = FXMappingTarget(scope: .deck(1), kindID: "luma-key", number: 1, control: .parameter("invert"))
        XCTAssertEqual(inputs(invert), [true, true, true, true, false])
        let channel = FXMappingTarget(scope: .deck(1), kindID: "invert", number: 1, control: .parameter("channel"))
        XCTAssertEqual(channel.role, .choice(["RGB", "Luma only"]))
        XCTAssertEqual(inputs(channel), [true, true, true, true, false])
        let axis = FXMappingTarget(scope: .deck(1), kindID: "transform", number: 1, control: .axis("position", .y))
        XCTAssertEqual(inputs(axis), [true, false, false, true, true])
        let levels = FXMappingTarget(scope: .deck(1), kindID: "posterize", number: 1, control: .parameter("levels"))
        XCTAssertEqual(levels.role, .range(2...16, whole: true))

        let notMappable = [
            FXMappingTarget(scope: .deck(1), kindID: "duotone", number: 1, control: .parameter("shadows")),
            FXMappingTarget(scope: .deck(1), kindID: "transform", number: 1, control: .parameter("position")),
            FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .parameter("amount")),
            FXMappingTarget(scope: .deck(1), kindID: "bloom", number: 1, control: .on),
            FXMappingTarget(scope: .deck(1), kindID: "blur", number: 0, control: .on),
        ]
        for target in notMappable {
            XCTAssertNil(target.role, target.oscAddress)
            XCTAssertEqual(inputs(target), [false, false, false, false, false], target.oscAddress)
        }

        // Effects belong to the Effects store, actions to the others.
        XCTAssertFalse(MIDIMappingStore.forDeck(1).setMapping(cc(.effect(blur()), 5)))
        XCTAssertFalse(MIDIMappingStore.effects.setMapping(cc(.action(.volume), 5)))
    }

    /// One input drives one target. Storing a mapping removes the same input
    /// from every deck, Playlist, Master, Browser and effect mapping.
    func testOneInputDrivesOneTargetAcrossDecksAndEffects() {
        let deck1 = MIDIMappingStore.forDeck(1)
        let master = MIDIMappingStore.master
        let effects = MIDIMappingStore.effects
        XCTAssertTrue(deck1.setMapping(cc(.action(.volume), 21)))
        XCTAssertTrue(effects.setMapping(cc(.effect(blur()), 21)))
        XCTAssertNil(deck1.midiMapping(for: .volume), "the effect learned last wins")
        XCTAssertEqual(effects.mapping(forMessage: MIDIMessageWithSource(status: 0xB0, data1: 21, data2: 9, sourceID: 1, sourceName: "X"))?.effect, blur())

        XCTAssertTrue(master.setMapping(cc(.action(.masterOpacity), 21, channel: 255)))
        XCTAssertFalse(effects.hasMapping(for: .effect(blur())), "any channel overlaps channel 1")
        XCTAssertNil(effects.mapping(forMessage: MIDIMessageWithSource(status: 0xB0, data1: 21, data2: 9, sourceID: 1, sourceName: "X")))

        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(blur(.on)), oscAddress: "/b1")))
        XCTAssertTrue(deck1.setMapping(MIDIMap(action: .playPause, oscAddress: "/b1")))
        XCTAssertFalse(effects.hasMapping(for: .effect(blur(.on))))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(blur(.on, number: 2)), oscAddress: "/b1")))
        XCTAssertNil(deck1.oscMapping(for: .playPause))

        let space = KeyboardInput(keyCode: 49, characters: " ", modifiers: 0)
        XCTAssertTrue(deck1.setMapping(MIDIMap(action: .cue, keyboardInput: space)))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(blur(.on)), keyboardInput: space)))
        XCTAssertTrue(deck1.mappings(for: .cue).isEmpty)
        XCTAssertEqual(effects.mapping(forKeyboardInput: space)?.effect, blur(.on))

        // Different input kinds never conflict, and one control keeps one input per kind.
        XCTAssertTrue(effects.setMapping(note(.effect(blur(.on)), 21)))
        XCTAssertTrue(effects.setMapping(note(.effect(blur(.on)), 22)))
        XCTAssertEqual(effects.mappings(for: .effect(blur(.on))).map(\.kind), [.midi, .keyboard])
        XCTAssertEqual(effects.mappings(for: .effect(blur(.on))).first?.noteOrCC, 22)
        XCTAssertEqual(master.midiMapping(for: .masterOpacity)?.noteOrCC, 21, "a note is not a CC")
    }
}
