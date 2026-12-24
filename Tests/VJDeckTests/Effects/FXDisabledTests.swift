import XCTest

/// Settings' Disable FX: nothing of the effects runs or can be reached, and the chains come back as
/// they were.
@MainActor
final class FXDisabledTests: XCTestCase {
    private var directory: URL!
    private var library: FXPresetLibrary!
    private var autosave: FXChainAutosave!
    private var master: MasterOutputViewModel!
    private var engine: FXMappingEngine!
    private var players: [PlayerViewModel] = []
    private var deck: PlayerViewModel { players[0] }
    private var autosaveURL: URL { directory.appendingPathComponent("effect-chains.json") }

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-FXDisabledTests-\(UUID().uuidString)", isDirectory: true)
        library = FXPresetLibrary(directory: directory.appendingPathComponent("Effect Presets", isDirectory: true))
        autosave = FXChainAutosave(url: autosaveURL, delay: 60)
        master = MasterOutputViewModel()
        players = [PlayerViewModel(), PlayerViewModel()]
        engine = FXMappingEngine(master: master, liveInputsEnabled: false, presets: library, autosave: autosave)
        engine.updateDecks([1: deck])
    }

    override func tearDown() async throws {
        engine.midi.cancelMapping()
        players.forEach { $0.cleanup() }
        // XCTest keeps every test case alive until the suite ends.
        players = []
        engine = nil
        master = nil
        autosave = nil
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private var blur: FXInstance { FXInstance(.blur, parameters: ["radius": .slider(0.05)]) }
    private let radius = FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .parameter("radius"))
    private let onOff = FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .on)

    func testTheChainsDrawNothingAndComeBackAsTheyWere() {
        let chain = FXChain([blur, FXInstance(.invert, enabled: false)])
        engine.set(chain, for: .deck(1))
        engine.set(FXChain([FXInstance(.invert)]), for: .master)
        XCTAssertTrue(deck.hasActiveFX)
        XCTAssertFalse(master.renderSnapshot().fxChain.steps.isEmpty)

        engine.setDisabled(true)
        XCTAssertFalse(deck.hasActiveFX)
        XCTAssertFalse(master.hasActiveFX)
        XCTAssertTrue(master.renderSnapshot().fxChain.steps.isEmpty)
        XCTAssertNil(engine.chain(for: .deck(1)))
        XCTAssertNil(engine.chain(for: .master))

        engine.setDisabled(false)
        XCTAssertTrue(deck.hasActiveFX)
        XCTAssertFalse(master.renderSnapshot().fxChain.steps.isEmpty)
        XCTAssertEqual(engine.chain(for: .deck(1))?.effects.map(\.id), chain.effects.map(\.id))
        XCTAssertEqual(engine.chain(for: .deck(1))?.effects.map(\.enabled), [true, false])
    }

    func testInputsAndPresetsChangeNothing() throws {
        engine.set(FXChain([blur]), for: .deck(1))
        let preset = try library.save(named: "Inverted", chain: FXChain([FXInstance(.invert)]))
        engine.setDisabled(true)
        engine.apply(.value(1), to: radius)
        engine.apply(.press(.toggle), to: onOff)
        engine.set(1, of: radius)
        engine.hold(radius, at: 1, from: .dashboard(UUID()))
        XCTAssertFalse(engine.pressPreset(preset.id, into: .deck(1)))
        engine.set(FXChain(), for: .deck(1))
        engine.flush()
        engine.setDisabled(false)
        XCTAssertEqual(engine.value(of: radius), 0.05)
        XCTAssertEqual(engine.value(of: onOff), 1)
    }

    /// A value not yet published is kept, and a button that is down lets go.
    func testWhatIsUnderWayEnds() {
        engine.set(FXChain([blur, FXInstance(.invert, enabled: false)]), for: .deck(1))
        let invert = FXMappingTarget(scope: .deck(1), kindID: "invert", number: 1, control: .on)
        engine.hold(invert, at: 1, from: .input(.midi))
        engine.set(0.08, of: radius)
        engine.setDisabled(true)
        engine.endHold(invert, from: .input(.midi))
        engine.setDisabled(false)
        XCTAssertEqual(engine.value(of: invert), 0)
        XCTAssertEqual(engine.value(of: radius), 0.08)
    }

    func testTheChainsAreSavedAndRestoredWhileDisabled() throws {
        engine.set(FXChain([blur]), for: .deck(1))
        engine.set(FXChain([FXInstance(.invert)]), for: .master)
        engine.setDisabled(true)
        autosave.flush()

        // The next launch starts disabled.
        let relaunched = FXChainAutosave(url: autosaveURL, delay: 60)
        let newMaster = MasterOutputViewModel()
        let next = FXMappingEngine(master: newMaster, liveInputsEnabled: false, presets: library, autosave: relaunched,
                                   isDisabled: true)
        next.updateDecks([1: players[1]])
        XCTAssertTrue(players[1].isFXDisabled)
        XCTAssertFalse(players[1].hasActiveFX)
        XCTAssertTrue(newMaster.isFXDisabled)
        XCTAssertTrue(newMaster.renderSnapshot().fxChain.steps.isEmpty)
        // A deck closed meanwhile keeps its chain too.
        next.updateDecks([:])
        XCTAssertEqual(relaunched.chains[.deck(1)]?.effects.map(\.kindID), ["blur"])
        let reopened = PlayerViewModel()
        players.append(reopened)
        next.updateDecks([1: reopened])
        next.setDisabled(false)
        XCTAssertTrue(reopened.hasActiveFX)
        XCTAssertTrue(newMaster.hasActiveFX)
    }

    func testWebPagesCloseAndNoSoundIsHeard() {
        var browsers: [FXPageModelTests.Browser] = []
        let pages = FXPageModel(store: FXPageStore()) { page, _, _, send in
            browsers.append(FXPageModelTests.Browser(page, send: send))
            return browsers.last
        }
        let engine = FXMappingEngine(master: master, liveInputsEnabled: false, pages: pages)
        engine.updateDecks([1: deck])
        engine.set(FXChain([
            FXInstance(.browserSource, parameters: ["page": .text("https://example.com/")]),
            FXInstance(.blur, automations: [.parameter("radius"): FXAutomation(shape: .low)]),
        ]), for: .deck(1))
        pages.endTurn()
        XCTAssertEqual(browsers.count, 1)
        XCTAssertTrue(engine.audio.listens(.deck(1)))
        engine.setDisabled(true)
        pages.endTurn()
        XCTAssertEqual(browsers[0].taken(), ["close"])
        XCTAssertFalse(engine.audio.listens(.deck(1)))
        engine.setDisabled(false)
        pages.endTurn()
        XCTAssertEqual(browsers.count, 2)
        XCTAssertTrue(engine.audio.listens(.deck(1)))
    }
}
