import XCTest

/// Loading presets into live chains, and the chains that come back after a
/// relaunch or when a deck number opens again.
@MainActor
final class FXPresetEngineTests: XCTestCase {
    private var directory: URL!
    private var library: FXPresetLibrary!
    private var autosave: FXChainAutosave!
    private var master: MasterOutputViewModel!
    private var deck1: PlayerViewModel!
    private var deck2: PlayerViewModel!
    private var engine: FXMappingEngine!
    private var players: [PlayerViewModel] = []

    private var autosaveURL: URL { directory.appendingPathComponent("effect-chains.json") }

    override func setUp() async throws {
        try await super.setUp()
        resetStores()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-FXPresetEngineTests-\(UUID().uuidString)", isDirectory: true)
        library = FXPresetLibrary(directory: directory.appendingPathComponent("Effect Presets", isDirectory: true))
        autosave = FXChainAutosave(url: autosaveURL, delay: 60)
        master = MasterOutputViewModel()
        deck1 = makePlayer()
        deck2 = makePlayer()
        engine = FXMappingEngine(master: master, liveInputsEnabled: false, presets: library, autosave: autosave)
        engine.updateDecks([1: deck1, 2: deck2])
    }

    override func tearDown() async throws {
        engine.midi.cancelMapping()
        players.forEach { $0.cleanup() }
        // XCTest keeps every test case alive until the suite ends.
        players = []
        deck1 = nil
        deck2 = nil
        engine = nil
        master = nil
        resetStores()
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

    private func makePlayer() -> PlayerViewModel {
        let player = PlayerViewModel()
        players.append(player)
        return player
    }

    private func definition(_ id: String) throws -> FXDefinition {
        try XCTUnwrap(FXDefinition.byID[id])
    }

    private func washChain() throws -> FXChain {
        FXChain([
            FXInstance(try definition("blur"), parameters: ["radius": .slider(0.05)]),
            FXInstance(try definition("glow"), mix: 0.5, blendMode: .add),
            FXInstance(try definition("feedback"), enabled: false),
        ])
    }

    private func darkChain() throws -> FXChain {
        FXChain([
            FXInstance(try definition("glitch")),
            FXInstance(try definition("vhs"), parameters: ["noise": .slider(0.8)]),
            FXInstance(try definition("kaleidoscope")),
        ])
    }

    private func ids(_ chain: FXChain?) -> Set<UUID> {
        Set(chain?.effects.map(\.id) ?? [])
    }

    // MARK: - Loading

    func testPresetLoadsTheSameChainWithNewIDsEverywhere() throws {
        engine.set(try washChain(), for: .deck(1))
        let wash = try XCTUnwrap(try engine.savePreset(named: "Wash", from: .deck(1)))

        XCTAssertTrue(engine.loadPreset(wash.id, into: .deck(2)))
        XCTAssertTrue(engine.loadPreset(wash.id, into: .master))
        let source = try XCTUnwrap(engine.chain(for: .deck(1)))
        let onDeck2 = try XCTUnwrap(engine.chain(for: .deck(2)))
        let onMaster = try XCTUnwrap(engine.chain(for: .master))
        XCTAssertTrue(onDeck2.hasSameContent(as: source))
        XCTAssertTrue(onMaster.hasSameContent(as: source))
        XCTAssertEqual(onDeck2.effects.count, 3)
        XCTAssertTrue(ids(onDeck2).isDisjoint(with: ids(source)))
        XCTAssertTrue(ids(onMaster).isDisjoint(with: ids(onDeck2)))
        XCTAssertTrue(ids(onMaster).isDisjoint(with: ids(wash.chain)))
        XCTAssertEqual(onDeck2.effects.count, ids(onDeck2).count)

        XCTAssertEqual(engine.currentPreset(for: .deck(1))?.id, wash.id)
        XCTAssertEqual(engine.currentPreset(for: .deck(2))?.id, wash.id)
        XCTAssertEqual(engine.currentPreset(for: .master)?.id, wash.id)
    }

    /// Controls that share a drawn shape in a preset do so wherever it loads, but not with the
    /// chain it was saved from or another it loads into.
    func testAPresetSharesShapesWithinItsChainOnly() throws {
        let inside = UUID(), across = UUID()
        func drawn(_ link: UUID?) -> FXAutomation {
            var automation = FXAutomation(drawing: FXDrawnShape(.ramp))
            if let link { automation.share(link) }
            return automation
        }
        func links(_ scope: FXScope) throws -> [UUID?] {
            let effects = try XCTUnwrap(engine.chain(for: scope)).effects
            return [effects[0].automations[.mix]?.link, effects[1].automations[.mix]?.link, effects[2].automations[.mix]?.link]
        }
        engine.set(FXChain([
            FXInstance(try definition("blur"), automations: [.mix: drawn(inside)]),
            FXInstance(try definition("glow"), automations: [.mix: drawn(inside)]),
            FXInstance(try definition("vhs"), automations: [.mix: drawn(across)]),
        ]), for: .deck(1))
        let preset = try XCTUnwrap(try engine.savePreset(named: "Shared", from: .deck(1)))
        engine.loadPreset(preset.id, into: .deck(2))
        engine.loadPreset(preset.id, into: .master)
        let deck2 = try links(.deck(2)), master = try links(.master)
        XCTAssertNotNil(deck2[0])
        XCTAssertEqual(deck2[0], deck2[1])
        XCTAssertNil(deck2[2])
        XCTAssertNotNil(master[0])
        XCTAssertEqual(master[0], master[1])
        XCTAssertEqual(Set([inside, deck2[0], master[0]]).count, 3)
        XCTAssertFalse(engine.isEdited(.deck(2)))

        // An edit stays in its chain. Taking the controls apart is an edit too.
        var edited = FXDrawnShape(.gate)
        edited.moveJump(1, to: 0.25)
        engine.show(edited, on: try XCTUnwrap(deck2[0]))
        func shapes(_ scope: FXScope) -> [FXDrawnShape?] {
            engine.chain(for: scope)?.effects.map { $0.automations[.mix]?.drawing } ?? []
        }
        XCTAssertEqual(shapes(.deck(2)), [edited, edited, FXDrawnShape(.ramp)])
        XCTAssertEqual(shapes(.deck(1)), Array(repeating: FXDrawnShape(.ramp), count: 3))
        XCTAssertEqual(shapes(.master), shapes(.deck(1)))
        var apart = try XCTUnwrap(engine.chain(for: .master))
        apart.effects[1].automations[.mix]?.unlink()
        XCTAssertFalse(apart.hasSameContent(as: preset.chain))
    }

    func testLoadingAPresetPublishesOneChain() throws {
        let dark = try library.save(named: "Dark", chain: try darkChain())
        engine.set(try washChain(), for: .deck(2))
        // A mapped value not yet published on the chain being replaced.
        engine.apply(.value(0.25), to: FXMappingTarget(scope: .deck(2), kindID: "blur", number: 1, control: .mix))
        let deckSets = deck2.fxChainSetCount
        let masterSets = master.fxChainSetCount
        var published: [FXScope] = []
        let subscription = engine.published.sink { published.append($0) }
        defer { subscription.cancel() }

        engine.loadPreset(dark.id, into: .deck(2))
        engine.loadPreset(dark.id, into: .master)
        XCTAssertEqual(deck2.fxChainSetCount, deckSets + 1, "no chain in between reaches the deck")
        XCTAssertEqual(master.fxChainSetCount, masterSets + 1)
        XCTAssertTrue(try XCTUnwrap(engine.chain(for: .deck(2))).hasSameContent(as: dark.chain))
        XCTAssertEqual(published, [.deck(2), .master])

        engine.flush()
        XCTAssertEqual(deck2.fxChainSetCount, deckSets + 1, "the dropped value is not published later")
    }

    func testLoadingAPresetForgetsHoldsOnThatChainOnly() throws {
        var held = try washChain()
        held.effects[0].enabled = false
        engine.set(held, for: .deck(1))
        engine.set(held, for: .deck(2))
        let wash = try library.save(named: "Wash", chain: try washChain())
        let blurOnDeck1 = FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .on)
        let blurOnDeck2 = FXMappingTarget(scope: .deck(2), kindID: "blur", number: 1, control: .on)
        engine.apply(.press(.hold), to: blurOnDeck1)
        engine.apply(.press(.hold), to: blurOnDeck2)
        engine.flush()

        engine.loadPreset(wash.id, into: .deck(2))
        engine.apply(.release(.hold), to: blurOnDeck2)
        engine.apply(.release(.hold), to: blurOnDeck1)
        engine.flush()
        XCTAssertEqual(engine.chain(for: .deck(2))?.effects.first?.enabled, true,
                       "a hold from the old chain restores nothing on the preset")
        XCTAssertEqual(engine.chain(for: .deck(1))?.effects.first?.enabled, false, "other chains keep their holds")
    }

    func testEditedFollowsContentNotIDs() throws {
        engine.set(try washChain(), for: .deck(1))
        let wash = try XCTUnwrap(try engine.savePreset(named: "Wash", from: .deck(1)))
        XCTAssertFalse(engine.isEdited(.deck(1)))
        XCTAssertNil(engine.currentPreset(for: .deck(2)))
        XCTAssertFalse(engine.isEdited(.deck(2)), "no preset, nothing to differ from")

        var chain = try XCTUnwrap(engine.chain(for: .deck(1)))
        chain.effects[1].mix = 0.25
        engine.set(chain, for: .deck(1))
        XCTAssertTrue(engine.isEdited(.deck(1)))
        chain.effects[1].mix = 0.5
        engine.set(chain, for: .deck(1))
        XCTAssertFalse(engine.isEdited(.deck(1)))
        chain.effects.swapAt(0, 1)
        engine.set(chain, for: .deck(1))
        XCTAssertTrue(engine.isEdited(.deck(1)), "order counts")

        engine.loadPreset(wash.id, into: .deck(1))
        XCTAssertFalse(engine.isEdited(.deck(1)))
        engine.set(FXChain(try washChain().effects.map { $0.withNewID() }), for: .deck(1))
        XCTAssertFalse(engine.isEdited(.deck(1)), "IDs do not count")

        engine.set(FXChain(), for: .deck(1))
        engine.overwriteCurrentPreset(from: .deck(1))
        XCTAssertEqual(library.preset(id: wash.id)?.chain.effects.count, 0)
        XCTAssertFalse(engine.isEdited(.deck(1)))
    }

    func testDeletingAPresetRemovesTheInputsThatLoadIt() throws {
        let wash = try library.save(named: "Wash", chain: try washChain())
        let dark = try library.save(named: "Dark", chain: try darkChain())
        engine.loadPreset(wash.id, into: .deck(1))
        let effects = MIDIMappingStore.effects
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .preset(FXPresetTarget(scope: .deck(1), id: wash.id)),
                                                 channel: 0, noteOrCC: 36, isCC: false, deviceID: 0, deviceName: "All")))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .preset(FXPresetTarget(scope: .master, id: wash.id)),
                                                 oscAddress: "/pad/1")))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .preset(FXPresetTarget(scope: .master, id: dark.id)),
                                                 oscAddress: "/pad/2")))
        XCTAssertEqual(effects.presetMappingCount(wash.id), 2)

        XCTAssertEqual(engine.deletePreset(wash.id), 2)
        XCTAssertEqual(effects.mappings.keys.compactMap(\.preset), [FXPresetTarget(scope: .master, id: dark.id)])
        XCTAssertNil(engine.currentPreset(for: .deck(1)))
        XCTAssertNil(autosave.currentPresets[.deck(1)])
        XCTAssertNil(library.preset(id: wash.id))
        XCTAssertFalse(MIDIMappingStore.hasLearnedOSCAddress("/pad/1"))
    }

    // MARK: - Autosave and restore

    func testRelaunchRestoresMasterFirstAndEachDeckWhenItRegisters() throws {
        let wash = try library.save(named: "Wash", chain: try washChain())
        engine.set(try washChain(), for: .deck(1))
        engine.loadPreset(wash.id, into: .master)
        engine.set(try darkChain(), for: .deck(2))
        autosave.flush()

        let relaunched = FXChainAutosave(url: autosaveURL, delay: 60)
        let newMaster = MasterOutputViewModel()
        let newEngine = FXMappingEngine(master: newMaster, liveInputsEnabled: false, presets: library, autosave: relaunched)
        XCTAssertEqual(newMaster.fxChainSetCount, 1)
        XCTAssertTrue(newMaster.fxChain.hasSameContent(as: wash.chain), "Master is restored before its first frame")
        XCTAssertEqual(newEngine.currentPreset(for: .master)?.id, wash.id)
        XCTAssertFalse(newEngine.isEdited(.master))

        let newDeck1 = makePlayer()
        let newDeck2 = makePlayer()
        newEngine.updateDecks([1: newDeck1])
        XCTAssertTrue(newDeck1.fxChain.hasSameContent(as: try washChain()))
        newEngine.updateDecks([1: newDeck1, 2: newDeck2])
        XCTAssertTrue(newDeck2.fxChain.hasSameContent(as: try darkChain()))
        XCTAssertEqual(newDeck1.fxChainSetCount, 1, "a deck already open is not restored again")
    }

    func testAClosedDeckNumberGetsItsChainBack() throws {
        engine.set(try darkChain(), for: .deck(2))
        engine.updateDecks([1: deck1])

        let reopened = makePlayer()
        engine.updateDecks([1: deck1, 2: reopened])
        XCTAssertTrue(reopened.fxChain.hasSameContent(as: try darkChain()))

        engine.updateDecks([1: deck1])
        autosave.flush()
        XCTAssertTrue(try XCTUnwrap(FXChainAutosave(url: autosaveURL).chains[.deck(2)]).hasSameContent(as: try darkChain()),
                      "a closed deck's chain is still saved")
    }

    func testARenumberedDeckKeepsItsChain() throws {
        // Deck 3's chain from an earlier session.
        let dark = try darkChain()
        let earlier = FXChainAutosave(url: autosaveURL, delay: 60)
        earlier.liveChain = { scope in scope == .deck(3) ? dark : nil }
        earlier.chainDidChange()
        earlier.flush()
        let relaunched = FXChainAutosave(url: autosaveURL, delay: 60)
        let newEngine = FXMappingEngine(master: master, liveInputsEnabled: false, presets: library, autosave: relaunched)
        let player = makePlayer()
        newEngine.updateDecks([1: player])
        player.setFXChain(try washChain())

        // Syphon gave the deck a new number while it stayed open.
        newEngine.updateDecks([3: player])
        XCTAssertTrue(player.fxChain.hasSameContent(as: try washChain()))
        XCTAssertTrue(try XCTUnwrap(relaunched.chains[.deck(1)]).hasSameContent(as: try washChain()))
    }

    /// Going back to an earlier build and editing the chain there keeps the
    /// effects only the later build has.
    func testEditingAChainFromALaterBuildKeepsItsUnknownEffects() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("""
            {"formatVersion": 1, "chains": {"deck1": {"formatVersion": 1, "effects": [
              {"kindID": "blur", "blendMode": 99, "parameters": {"radius": {"slider": {"_0": 0.05}}, "edge": 2}},
              {"kindID": "sparkle-from-the-future", "parameters": {"glint": 3}},
              {"kindID": "invert"}
            ]}}, "presets": {}}
            """.utf8).write(to: autosaveURL)
        let relaunched = FXChainAutosave(url: autosaveURL, delay: 60)
        let newEngine = FXMappingEngine(master: master, liveInputsEnabled: false, presets: library, autosave: relaunched)
        let model = EffectsViewModel(engine: newEngine)
        let player = makePlayer()
        model.updateDecks([1: player])
        model.select(.deck(1))
        XCTAssertEqual(model.chain.effects.map(\.kindID), ["blur", "invert"])

        let blur = model.chain.effects[0].id
        model.update(blur) { $0.set(.parameter("radius"), to: 0.1) }
        model.remove(model.chain.effects[1].id)
        model.add(.glow)
        let saved = try library.save(named: "Later", chain: model.chain)
        relaunched.flush()

        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: autosaveURL)) as? [String: Any])
        let deck = try XCTUnwrap((file["chains"] as? [String: Any])?["deck1"] as? [String: Any])
        let effects = try XCTUnwrap(deck["effects"] as? [[String: Any]])
        XCTAssertEqual(effects.compactMap { $0["kindID"] as? String }, ["blur", "sparkle-from-the-future", "glow"])
        XCTAssertEqual((effects[1]["parameters"] as? [String: Any])?["glint"] as? Int, 3)
        XCTAssertEqual(effects[0]["blendMode"] as? Int, 99, "a later build's blend mode stays")
        XCTAssertEqual((effects[0]["parameters"] as? [String: Any])?["edge"] as? Int, 2)
        XCTAssertEqual(FXChainAutosave(url: autosaveURL).chains[.deck(1)]?.effects[0].value(of: .parameter("radius")), 0.1)

        // A preset saved from it, and that preset loaded elsewhere, keep it too.
        let reread = FXPresetLibrary(directory: library.directory)
        XCTAssertEqual(reread.preset(id: saved.id)?.chain.unknownEffects.count, 1)
        let other = makePlayer()
        newEngine.updateDecks([1: player, 2: other])
        newEngine.loadPreset(saved.id, into: .deck(2))
        XCTAssertEqual(other.fxChain.unknownEffects.map(\.record), model.chain.unknownEffects.map(\.record))
        XCTAssertFalse(newEngine.isEdited(.deck(2)))
    }

    func testCurrentPresetsSurviveARelaunch() throws {
        let wash = try library.save(named: "Wash", chain: try washChain())
        engine.loadPreset(wash.id, into: .deck(2))
        autosave.flush()
        XCTAssertEqual(FXChainAutosave(url: autosaveURL).currentPresets, [.deck(2): wash.id])
    }
}
