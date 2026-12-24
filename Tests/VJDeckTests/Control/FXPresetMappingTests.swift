import AppKit
import XCTest

/// Buttons that load presets: learned notes, CC buttons, keys and OSC, and
/// the fixed `/deck1/fx/preset "Name"` addresses.
@MainActor
final class FXPresetMappingTests: XCTestCase {
    private var directory: URL!
    private var library: FXPresetLibrary { .shared }
    private var master: MasterOutputViewModel!
    private var player: PlayerViewModel!
    private var engine: FXMappingEngine!
    private var wash: FXPreset!
    private var dark: FXPreset!
    private var effects: MIDIMappingStore { .effects }

    override func setUp() async throws {
        try await super.setUp()
        resetStores()
        // Mapping titles name presets from the shared library, in the test directory.
        library.presets.forEach { library.delete($0.id) }
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-FXPresetMappingTests-\(UUID().uuidString)", isDirectory: true)
        master = MasterOutputViewModel()
        player = PlayerViewModel()
        engine = FXMappingEngine(master: master, liveInputsEnabled: false, presets: library,
                                 autosave: FXChainAutosave(url: directory.appendingPathComponent("effect-chains.json"), delay: 60))
        engine.updateDecks([1: player])
        wash = try library.save(named: "Wash", chain: FXChain([
            FXInstance(try XCTUnwrap(FXDefinition.byID["blur"]), parameters: ["radius": .slider(0.05)]),
            FXInstance(try XCTUnwrap(FXDefinition.byID["glow"]), mix: 0.5),
        ]))
        dark = try library.save(named: "Dark", chain: FXChain([FXInstance(try XCTUnwrap(FXDefinition.byID["invert"]))]))
    }

    override func tearDown() async throws {
        engine.midi.cancelMapping()
        player.cleanup()
        // XCTest keeps every test case alive until the suite ends.
        engine = nil
        player = nil
        master = nil
        resetStores()
        library.presets.forEach { library.delete($0.id) }
        UserDefaults.standard.removeObject(forKey: MIDIMappingStore.effectStorageKey)
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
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

    // MARK: - Helpers

    private func load(_ preset: FXPreset, on scope: FXScope = .deck(1)) -> MappingTarget {
        .preset(FXPresetTarget(scope: scope, id: preset.id))
    }

    private func cc(_ number: UInt8, _ value: UInt8) -> MIDIMessageWithSource {
        MIDIMessageWithSource(status: 0xB0, data1: number, data2: value, sourceID: 42, sourceName: "Test")
    }

    private func note(_ number: UInt8, on: Bool) -> MIDIMessageWithSource {
        MIDIMessageWithSource(status: on ? 0x90 : 0x80, data1: number, data2: on ? 100 : 0, sourceID: 42, sourceName: "Test")
    }

    private func osc(_ address: String, _ arguments: OSCArgument...) -> OSCInputMessage {
        OSCInputMessage(address: address, arguments: arguments, sender: "127.0.0.1:9000", streamStartedAtNanoseconds: nil)
    }

    private func key(_ type: NSEvent.EventType, isARepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                         characters: "p", charactersIgnoringModifiers: "p", isARepeat: isARepeat, keyCode: 35)!
    }

    private func send(_ messages: MIDIMessageWithSource...) {
        messages.forEach(engine.midi.processMIDIForTesting)
    }

    /// Which preset the deck's chain matches, by content.
    private var loaded: String? {
        guard let chain = engine.chain(for: .deck(1)), !chain.effects.isEmpty else { return nil }
        return [wash!, dark!].first { $0.chain.hasSameContent(as: chain) }?.name
    }

    private var loads: Int { player.fxChainSetCount }

    // MARK: - Inputs

    func testNotesAndCCButtonsLoadOnPressOnly() {
        XCTAssertTrue(effects.setMapping(MIDIMap(target: load(wash), channel: 0, noteOrCC: 36, isCC: false,
                                                 deviceID: 0, deviceName: "All")))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: load(dark), channel: 0, noteOrCC: 20, isCC: true,
                                                 deviceID: 0, deviceName: "All")))
        let before = loads
        send(note(36, on: true))
        XCTAssertEqual(loaded, "Wash")
        send(note(36, on: false))
        XCTAssertEqual(loads, before + 1, "the release loads nothing")

        send(cc(20, 0))
        XCTAssertEqual(loaded, "Wash", "a CC at 0 is a release, not a press")
        send(cc(20, 64))
        XCTAssertEqual(loaded, "Dark")
        send(cc(20, 127))
        XCTAssertEqual(loads, before + 2, "a held CC button loads once")
        send(cc(20, 0))
        send(note(36, on: true), note(36, on: false), cc(20, 1))
        XCTAssertEqual(loaded, "Dark")
        XCTAssertEqual(loads, before + 4)
    }

    func testKeysLoadOnKeyDownOnly() {
        XCTAssertTrue(effects.setMapping(MIDIMap(target: load(wash), keyboardInput: KeyboardInput(event: key(.keyDown)))))
        let before = loads
        XCTAssertTrue(engine.midi.processKeyboardEventForTesting(key(.keyDown)))
        XCTAssertTrue(engine.midi.processKeyboardEventForTesting(key(.keyDown, isARepeat: true)))
        XCTAssertTrue(engine.midi.processKeyboardEventForTesting(key(.keyUp)))
        XCTAssertEqual(loaded, "Wash")
        XCTAssertEqual(loads, before + 1)
    }

    func testOSCPushButtonsAndBareMessagesLoad() {
        XCTAssertTrue(effects.setMapping(MIDIMap(target: load(wash), oscAddress: "/1/push1")))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: load(dark), oscAddress: "/scene/dark")))
        let before = loads
        engine.midi.processOSCForTesting(osc("/1/push1", .float32(1)))
        engine.midi.processOSCForTesting(osc("/1/push1", .float32(1)))
        XCTAssertEqual(loaded, "Wash")
        engine.midi.processOSCForTesting(osc("/1/push1", .float32(0)))
        XCTAssertEqual(loads, before + 1, "a repeated press and the release load nothing")
        engine.midi.processOSCForTesting(osc("/scene/dark"))
        XCTAssertEqual(loaded, "Dark")
        engine.midi.processOSCForTesting(osc("/1/push1", .impulse))
        XCTAssertEqual(loaded, "Wash")
    }

    func testMappingsFollowARenameAndGoWithADelete() throws {
        XCTAssertTrue(effects.setMapping(MIDIMap(target: load(wash), channel: 0, noteOrCC: 36, isCC: false,
                                                 deviceID: 0, deviceName: "All")))
        XCTAssertEqual(load(wash).title, "Deck 1 · Preset · Wash")
        try engine.renamePreset(wash.id, to: "Ocean")
        XCTAssertEqual(load(wash).title, "Deck 1 · Preset · Ocean")
        send(note(36, on: true), note(36, on: false))
        XCTAssertEqual(loaded, "Wash", "the mapping names the preset by ID")

        XCTAssertEqual(engine.deletePreset(wash.id), 1)
        XCTAssertTrue(effects.mappings.keys.compactMap(\.preset).isEmpty)
        engine.set(FXChain(), for: .deck(1))
        send(note(36, on: true), note(36, on: false))
        XCTAssertNil(loaded)
        let stored = UserDefaults.standard.data(forKey: MIDIMappingStore.effectStorageKey)
        XCTAssertFalse(String(decoding: stored ?? Data(), as: UTF8.self).contains(wash.id.uuidString))
    }

    // MARK: - Learning

    func testLearningAPresetButtonLoadsNothingAndRefusesFaderValues() {
        let target = FXPresetTarget(scope: .deck(1), id: wash.id)
        XCTAssertFalse(MappingTarget.preset(target).learnsCCAsFader)
        engine.midi.toggleMappingMode()
        engine.midi.selectPresetForMapping(target)
        XCTAssertTrue(MIDIMappingStore.isWaitingForMappingInput(onDeck: MIDIMappingStore.effectsDeck))
        let before = loads
        send(cc(21, 0))
        XCTAssertEqual(engine.midi.pendingPreset, target, "a CC at 0 is not a button press")
        send(cc(21, 90))
        XCTAssertNil(engine.midi.pendingPreset)
        send(cc(21, 0))
        engine.midi.toggleMappingMode()
        XCTAssertEqual(effects.mappings(for: .preset(target)).map(\.isCC), [true])
        XCTAssertEqual(loads, before, "learning loads nothing")

        send(cc(21, 90))
        XCTAssertEqual(loaded, "Wash")

        // Keys and OSC buttons learn the same way.
        engine.set(FXChain(), for: .deck(1))
        engine.midi.toggleMappingMode()
        engine.midi.selectPresetForMapping(target)
        XCTAssertTrue(engine.midi.processKeyboardEventForTesting(key(.keyDown)))
        XCTAssertTrue(engine.midi.processKeyboardEventForTesting(key(.keyUp)))
        engine.midi.selectPresetForMapping(target)
        engine.midi.processOSCForTesting(osc("/1/push2", .float32(0)))
        XCTAssertEqual(engine.midi.pendingPreset, target, "a release is not a press")
        engine.midi.processOSCForTesting(osc("/1/push2", .float32(1)))
        engine.midi.processOSCForTesting(osc("/1/push2", .float32(0)))
        engine.midi.toggleMappingMode()
        XCTAssertNil(loaded, "learning loads nothing")
        XCTAssertEqual(Set(effects.mappings(for: .preset(target)).map(\.kind)), [.midi, .keyboard, .osc])
    }

    func testDeletingAPresetThatWaitsToBeLearnedLearnsNothing() {
        engine.midi.toggleMappingMode()
        engine.midi.selectPresetForMapping(FXPresetTarget(scope: .deck(1), id: wash.id))
        XCTAssertEqual(engine.deletePreset(dark.id), 0)
        XCTAssertNotNil(engine.midi.pendingPreset, "deleting another preset keeps the wait")

        XCTAssertEqual(engine.deletePreset(wash.id), 0)
        XCTAssertNil(engine.midi.pendingPreset)
        XCTAssertFalse(MIDIMappingStore.isWaitingForMappingInput(onDeck: MIDIMappingStore.effectsDeck))
        send(note(36, on: true), note(36, on: false))
        engine.midi.toggleMappingMode()
        XCTAssertTrue(effects.mappings.keys.compactMap(\.preset).isEmpty, "the next button learns no deleted preset")
        XCTAssertTrue(effects.mappings.keys.compactMap(\.effect).isEmpty)
    }

    func testOneInputDrivesAPresetOrAnEffectWhicheverWasLearnedLast() {
        let blur = FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .on)
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(blur), channel: 0, noteOrCC: 40, isCC: false,
                                                 deviceID: 0, deviceName: "All")))
        engine.midi.toggleMappingMode()
        engine.midi.selectPresetForMapping(FXPresetTarget(scope: .master, id: dark.id))
        send(note(40, on: true), note(40, on: false))
        engine.midi.toggleMappingMode()
        XCTAssertFalse(effects.hasMapping(for: .effect(blur)))
        XCTAssertTrue(effects.hasMapping(for: .preset(FXPresetTarget(scope: .master, id: dark.id))))

        engine.midi.toggleMappingMode()
        engine.midi.selectEffectForMapping(blur)
        send(note(40, on: true), note(40, on: false))
        engine.midi.toggleMappingMode()
        XCTAssertTrue(effects.mappings.keys.compactMap(\.preset).isEmpty)
        XCTAssertTrue(effects.hasMapping(for: .effect(blur)))
    }

    func testPresetMappingsAreStoredAsTheirOwnRecords() throws {
        let target = FXPresetTarget(scope: .master, id: wash.id)
        var map = MIDIMap(target: .preset(target), channel: 3, noteOrCC: 36, isCC: false, deviceID: 0, deviceName: "All")
        XCTAssertTrue(effects.setMapping(map))
        let data = try XCTUnwrap(UserDefaults.standard.data(forKey: MIDIMappingStore.effectStorageKey))
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(records.count, 1)
        XCTAssertNil(records[0]["effect"])
        XCTAssertNil(records[0]["action"])
        let preset = try XCTUnwrap(records[0]["preset"] as? [String: String])
        XCTAssertEqual(preset, ["scope": "master", "id": wash.id.uuidString])

        // Clearing the table also clears the key, so put the stored records back before reading them.
        effects.mappings = [:]
        UserDefaults.standard.set(data, forKey: MIDIMappingStore.effectStorageKey)
        effects.reloadForTesting()
        XCTAssertEqual(effects.mappings(for: .preset(target)).map(\.channel), [3])

        map.relativeMode = .binaryOffset
        map.isCC = true
        XCTAssertFalse(effects.setMapping(map), "a preset button has no encoder format")
        XCTAssertFalse(MIDIMappingStore.forDeck(1).setMapping(MIDIMap(target: .preset(target), oscAddress: "/x")),
                       "preset mappings belong to the Effects store")
    }

    // MARK: - Fixed addresses

    func testFixedPresetAddressesLoadByName() {
        XCTAssertNil(FXDefinition.byID["preset"], "no effect kind may be called preset")
        XCTAssertFalse(FXDefinition.all.contains { $0.id == "preset" })
        XCTAssertEqual(FXFixedAddress("/deck1/fx/preset"), .preset(.deck(1)))
        XCTAssertEqual(FXFixedAddress("/master/fx/preset"), .preset(.master))
        XCTAssertEqual(FXFixedAddress("/deck5/fx/preset"), .invalid)

        engine.midi.processOSCForTesting(osc("/deck1/fx/preset", .string("  wASH ")))
        XCTAssertEqual(loaded, "Wash", "names compare as preset names do")
        engine.midi.processOSCForTesting(osc("/deck1/fx/preset", .symbol("Dark")))
        XCTAssertEqual(loaded, "Dark")
        engine.midi.processOSCForTesting(osc("/master/fx/preset", .string("Wash")))
        XCTAssertTrue(master.fxChain.hasSameContent(as: wash.chain))

        let before = loads
        engine.midi.processOSCForTesting(osc("/deck1/fx/preset", .float32(1)))
        engine.midi.processOSCForTesting(osc("/deck1/fx/preset"))
        XCTAssertEqual(loads, before, "the name is a string argument")
    }

    func testUnknownPresetNamesAreIgnoredAndLoggedOnce() {
        let before = loads
        for _ in 0..<3 {
            engine.midi.processOSCForTesting(osc("/deck1/fx/preset", .string("Nope")))
        }
        XCTAssertEqual(loads, before)
        XCTAssertEqual(engine.presetNameLogCount, 1)
        engine.midi.processOSCForTesting(osc("/deck1/fx/preset", .string("Other")))
        engine.midi.processOSCForTesting(osc("/master/fx/preset", .string("Nope")))
        engine.midi.processOSCForTesting(osc("/master/fx/preset", .string("Nope")))
        XCTAssertEqual(engine.presetNameLogCount, 3, "once per address and name")
    }
}
