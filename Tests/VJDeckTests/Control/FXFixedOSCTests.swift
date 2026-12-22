import XCTest

/// Fixed OSC addresses (`/deck1/fx/blur/radius`) that reach effects without learning.
@MainActor
final class FXFixedOSCTests: XCTestCase {
    private var master: MasterOutputViewModel!
    private var player: PlayerViewModel!
    private var engine: FXMappingEngine!

    override func setUp() async throws {
        try await super.setUp()
        resetStores()
        master = MasterOutputViewModel()
        player = PlayerViewModel()
        engine = FXMappingEngine(master: master, liveInputsEnabled: false)
        engine.updateDecks([1: player])
    }

    override func tearDown() async throws {
        engine.midi.cancelMapping()
        player.cleanup()
        // XCTest keeps every test case alive until the suite ends: a Master view model left here
        // keeps following the registered decks and saving its layers over later tests' state.
        engine = nil
        player = nil
        master = nil
        resetStores()
        UserDefaults.standard.removeObject(forKey: MIDIMappingStore.effectStorageKey)
        try await super.tearDown()
    }

    private func resetStores() {
        for store in MIDIMappingStore.shared.values {
            store.pendingAction = nil
            store.pendingEffect = nil
            store.isMappingMode = false
            store.mappings = [:]
            store.effectMappings = [:]
        }
        MIDIViewModel.activeMappingDeck = nil
    }

    // MARK: - Helpers

    private func send(_ address: String, _ arguments: OSCArgument...) {
        engine.midi.processOSCForTesting(OSCInputMessage(address: address, arguments: arguments, sender: "127.0.0.1:9000"))
    }

    @discardableResult
    private func setChain(_ effects: [FXInstance], scope: FXScope = .deck(1)) -> [UUID] {
        engine.flush()
        engine.set(FXChain(effects), for: scope)
        return effects.map(\.id)
    }

    private func value(_ id: UUID, _ control: FXControl, in scope: FXScope = .deck(1)) -> Float? {
        engine.flush()
        return engine.chain(for: scope)?.effects.first { $0.id == id }?.value(of: control)
    }

    private func target(_ kind: String, _ control: FXControl, scope: FXScope = .deck(1), number: Int = 1) -> FXMappingTarget {
        FXMappingTarget(scope: scope, kindID: kind, number: number, control: control)
    }

    // MARK: - Done condition

    /// #122: the four addresses from the issue change values and On/Off without learning.
    func testIssueAddressesWorkWithoutLearning() throws {
        let blur = setChain([FXInstance(.blur)])[0]
        let shift = setChain([FXInstance(.rgbShift)], scope: .master)[0]

        send("/deck1/fx/blur/radius", .float32(0.5))
        XCTAssertEqual(try XCTUnwrap(value(blur, .parameter("radius"))), 0.05, accuracy: 0.00001)
        send("/deck1/fx/blur/on", .int32(0))
        XCTAssertEqual(value(blur, .on), 0)
        send("/deck1/fx/blur/on", .float32(1))
        XCTAssertEqual(value(blur, .on), 1)
        send("/deck1/fx/blur/on", .bool(false))
        XCTAssertEqual(value(blur, .on), 0)
        send("/deck1/fx/blur/on")
        XCTAssertEqual(value(blur, .on), 1, "an impulse toggles")
        send("/deck1/fx/blur/on", .impulse)
        XCTAssertEqual(value(blur, .on), 0)
        send("/deck1/fx/blur/mix", .float32(0.25))
        XCTAssertEqual(value(blur, .mix), 0.25)
        send("/deck1/fx/blur/mix", .float32(7))
        XCTAssertEqual(value(blur, .mix), 1, "values are clamped to 0–1")

        send("/master/fx/rgb-shift/distance", .float32(1))
        XCTAssertEqual(value(shift, .parameter("distance"), in: .master), 0.05)
        send("/master/fx/rgb-shift/distance", .double(0))
        XCTAssertEqual(value(shift, .parameter("distance"), in: .master), 0)
        XCTAssertEqual(value(blur, .mix), 1, "Master addresses leave decks alone")
    }

    // MARK: - Addresses

    func testAddressesParseToTheirTargets() {
        XCTAssertEqual(FXFixedAddress("/deck1/fx/blur/radius"), .control(target("blur", .parameter("radius"))))
        XCTAssertEqual(FXFixedAddress("/deck4/fx/blur-2/on"), .control(target("blur", .on, scope: .deck(4), number: 2)))
        XCTAssertEqual(FXFixedAddress("/master/fx/rgb-shift-3/mix"), .control(target("rgb-shift", .mix, scope: .master, number: 3)))
        XCTAssertEqual(FXFixedAddress("/deck2/fx/transform/position/y"), .control(target("transform", .axis("position", .y), scope: .deck(2))))
        XCTAssertEqual(FXFixedAddress("/deck2/fx/transform/position"), .point(
            x: target("transform", .axis("position", .x), scope: .deck(2)),
            y: target("transform", .axis("position", .y), scope: .deck(2))
        ))
        // Every mappable target's own address leads back to it.
        for definition in FXDefinition.all {
            for number in [1, 2] {
                var controls: [FXControl] = [.on, .mix]
                for parameter in definition.parameters {
                    if case .point = parameter.kind {
                        controls += [.axis(parameter.id, .x), .axis(parameter.id, .y)]
                    } else {
                        controls.append(.parameter(parameter.id))
                    }
                }
                for control in controls {
                    let mapped = target(definition.id, control, scope: .master, number: number)
                    guard mapped.role != nil else { continue }
                    XCTAssertEqual(FXFixedAddress(mapped.oscAddress), .control(mapped), mapped.oscAddress)
                }
            }
        }

        for outside in ["/deck1/play", "/deck1", "/deck", "/master/crossfader", "/fx/blur/on", "/master", "blur/on"] {
            XCTAssertNil(FXFixedAddress(outside), outside)
        }
        let invalid = [
            "/deck0/fx/blur/on", "/deck5/fx/blur/on", "/decks/fx/blur/on", "/deck1/fx/bloom/on",
            "/deck1/fx/blur/size", "/deck1/fx/blur", "/deck1/fx/blur/on/x", "/deck1/fx/blur/radius/x",
            "/deck1/fx/blur/on/", "/deck1/fx/blur-1/on", "/deck1/fx/blur-02/on", "/deck1/fx/blur-/on",
            "/deck1/fx/blur-0/on", "/deck1/fx/blur-x/on", "/deck1/fx/strobe/color", "/deck1/fx/transform/position/z",
            "/deck1/fx/transform/position/x/y", "/master/fx/", "/deck1/fx/rgb/on",
        ]
        for address in invalid {
            XCTAssertEqual(FXFixedAddress(address), .invalid, address)
        }
    }

    func testSecondEffectOfAKindIsNumberTwo() {
        let ids = setChain([FXInstance(.blur), FXInstance(.invert), FXInstance(.blur)])
        send("/deck1/fx/blur-2/radius", .float32(1))
        XCTAssertEqual(value(ids[2], .parameter("radius")), 0.1)
        XCTAssertEqual(value(ids[0], .parameter("radius")), 0.01)
        send("/deck1/fx/blur-3/radius", .float32(0))
        XCTAssertEqual(value(ids[0], .parameter("radius")), 0.01, "a third Blur is not in the chain")
        XCTAssertEqual(value(ids[2], .parameter("radius")), 0.1)
    }

    func testMissingEffectsAndClosedDecksDoNothing() {
        let ids = setChain([FXInstance(.invert)])
        send("/deck1/fx/blur/on", .int32(0))
        send("/deck3/fx/invert/on", .int32(0))
        send("/master/fx/invert/on", .int32(0))
        XCTAssertEqual(value(ids[0], .on), 1)
        XCTAssertTrue(engine.chain(for: .master)?.effects.isEmpty ?? false)
    }

    // MARK: - Values

    func testPointsTakeTwoArgumentsOrOneAxis() throws {
        let transform = setChain([FXInstance(.transform)])[0]
        send("/deck1/fx/transform/position", .float32(0.2), .float32(0.8))
        XCTAssertEqual(try XCTUnwrap(value(transform, .axis("position", .x))), 0.2, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(value(transform, .axis("position", .y))), 0.8, accuracy: 0.00001)
        send("/deck1/fx/transform/position/x", .float32(0.4))
        XCTAssertEqual(try XCTUnwrap(value(transform, .axis("position", .x))), 0.4, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(value(transform, .axis("position", .y))), 0.8, accuracy: 0.00001)
        send("/deck1/fx/transform/position/y", .int32(2))
        XCTAssertEqual(value(transform, .axis("position", .y)), 1)
        send("/deck1/fx/transform/position", .float32(0.1))
        send("/deck1/fx/transform/position")
        XCTAssertEqual(try XCTUnwrap(value(transform, .axis("position", .x))), 0.4, accuracy: 0.00001, "one argument sets nothing")
        send("/deck1/fx/transform/position", .string("a"), .float32(0), .int32(1))
        XCTAssertEqual(value(transform, .axis("position", .x)), 0, "the first two numbers")
        XCTAssertEqual(value(transform, .axis("position", .y)), 1)
        send("/deck1/fx/transform/scale")
        XCTAssertEqual(value(transform, .parameter("scale")), 1, "a slider needs a value")
    }

    func testWholeNumbersDropdownsAndCheckboxesTakeTheNearestValue() {
        let ids = setChain([FXInstance(.posterize), FXInstance(.mirror), FXInstance(.tile)])
        // Levels 2–16: 0.5 is 9, 0.52 is 9.28 → 9, 0.54 is 9.56 → 10.
        send("/deck1/fx/posterize/levels", .float32(0.52))
        XCTAssertEqual(value(ids[0], .parameter("levels")), 9)
        send("/deck1/fx/posterize/levels", .float32(0.54))
        XCTAssertEqual(value(ids[0], .parameter("levels")), 10)

        // Three modes sit at 0, 0.5 and 1.
        send("/deck1/fx/mirror/mode", .float32(1))
        XCTAssertEqual(value(ids[1], .parameter("mode")), 2)
        send("/deck1/fx/mirror/mode", .float32(0.3))
        XCTAssertEqual(value(ids[1], .parameter("mode")), 1)
        send("/deck1/fx/mirror/mode", .float32(0.2))
        XCTAssertEqual(value(ids[1], .parameter("mode")), 0)
        send("/deck1/fx/mirror/mode")
        XCTAssertEqual(value(ids[1], .parameter("mode")), 1, "an impulse steps to the next option")
        send("/deck1/fx/mirror/mode", .impulse)
        send("/deck1/fx/mirror/mode", .impulse)
        XCTAssertEqual(value(ids[1], .parameter("mode")), 0, "and wraps")

        send("/deck1/fx/tile/mirror", .float32(0.7))
        XCTAssertEqual(value(ids[2], .parameter("mirror")), 1)
        send("/deck1/fx/tile/mirror", .float32(0.3))
        XCTAssertEqual(value(ids[2], .parameter("mirror")), 0)
        send("/deck1/fx/tile/mirror")
        XCTAssertEqual(value(ids[2], .parameter("mirror")), 1, "an impulse toggles")
        send("/deck1/fx/tile/columns", .float32(1))
        XCTAssertEqual(value(ids[2], .parameter("columns")), 16)
    }

    func testInvalidAddressesAreIgnoredAndLoggedOnce() {
        let ids = setChain([FXInstance(.blur), FXInstance(.strobe)])
        engine.flush()
        let before = engine.chain(for: .deck(1))?.version
        for address in ["/deck1/fx/blur/size", "/deck1/fx/strobe/color", "/deck5/fx/blur/on", "/deck1/fx/blur-1/on"] {
            send(address, .float32(0))
            send(address, .float32(0))
            XCTAssertTrue(engine.hasLoggedInvalidAddress(address), address)
        }
        send("/deck1/play", .float32(1))
        XCTAssertFalse(engine.hasLoggedInvalidAddress("/deck1/play"), "other addresses are not ours to report")
        engine.flush()
        XCTAssertEqual(engine.chain(for: .deck(1))?.version, before)
        XCTAssertEqual(value(ids[0], .on), 1)
    }

    // MARK: - Learned mappings and learning

    func testLearnedAddressesTakeOverAndLearningPausesFixedAddresses() throws {
        let blur = setChain([FXInstance(.blur)])[0]
        // Learned to a deck action, the address no longer reaches the effect.
        XCTAssertTrue(MIDIMappingStore.forDeck(1).setMapping(MIDIMap(action: .playPause, oscAddress: "/deck1/fx/blur/on")))
        send("/deck1/fx/blur/on", .int32(0))
        XCTAssertEqual(value(blur, .on), 1)
        MIDIMappingStore.forDeck(1).mappings = [:]
        send("/deck1/fx/blur/on", .int32(0))
        XCTAssertEqual(value(blur, .on), 0)

        // Learned to another effect control, it drives that control instead.
        XCTAssertTrue(MIDIMappingStore.effects.setMapping(MIDIMap(target: .effect(target("blur", .mix)), oscAddress: "/deck1/fx/blur/radius")))
        send("/deck1/fx/blur/radius", .float32(0.5))
        XCTAssertEqual(value(blur, .mix), 0.5)
        XCTAssertEqual(value(blur, .parameter("radius")), 0.01)

        // While a target waits for input, the address is learned, not applied.
        engine.midi.toggleMappingMode()
        engine.midi.selectEffectForMapping(target("blur", .on))
        send("/deck1/fx/blur/on", .int32(1))
        XCTAssertEqual(value(blur, .on), 0)
        XCTAssertEqual(MIDIMappingStore.effects.mappings(for: target("blur", .on)).first?.oscAddress, "/deck1/fx/blur/on")
    }

    func testFixedValuesJoinTheFramesPublish() {
        let blur = setChain([FXInstance(.blur)])[0]
        let published = engine.publishCount
        for step in 0...100 { send("/deck1/fx/blur/mix", .float32(Float(step) / 100)) }
        send("/deck1/fx/blur/on", .int32(0))
        XCTAssertEqual(engine.publishCount, published, "nothing is published per message")
        engine.flush()
        XCTAssertEqual(engine.publishCount, published + 1)
        XCTAssertEqual(value(blur, .mix), 1)
        XCTAssertEqual(value(blur, .on), 0)
    }

    // MARK: - Automation (#130)

    func testAutomationAddressesParseOnlyForControlsThatCanMove() {
        XCTAssertEqual(FXFixedAddress("/deck1/fx/blur/radius/auto/on"), .automation(target("blur", .parameter("radius")), .on))
        XCTAssertEqual(FXFixedAddress("/master/fx/blur-2/mix/auto/every"),
                       .automation(target("blur", .mix, scope: .master, number: 2), .every))
        XCTAssertEqual(FXFixedAddress("/deck3/fx/transform/position/y/auto/depth"),
                       .automation(target("transform", .axis("position", .y), scope: .deck(3)), .depth))
        XCTAssertEqual(FXFixedAddress("/deck1/fx/blur/on/auto/on"), .automation(target("blur", .on), .on))
        XCTAssertEqual(FXFixedAddress("/deck1/fx/blur/mix/auto/fall"), .automation(target("blur", .mix), .fall))
        XCTAssertEqual(FXFixedAddress("/deck1/fx/halftone/shape/auto/every"),
                       .automation(target("halftone", .parameter("shape")), .every))
        XCTAssertEqual(FXFixedAddress("/deck1/fx/echo/interval/auto/on"),
                       .automation(target("echo", .parameter("interval")), .on))
        for address in [
            "/deck1/fx/blur/on/auto/depth", "/deck1/fx/blur/on/auto/fall", "/deck1/fx/strobe/speed/auto/fall", "/deck1/fx/halftone/shape/auto/depth", "/deck1/fx/blur/radius/auto/shape", "/deck1/fx/blur/size/auto/on",
            "/deck1/fx/transform/position/auto/on", "/deck1/fx/echo/interval/auto/depth", "/deck1/fx/time-glitch/delay/auto/on", "/deck1/fx/strobe/color/auto/on",
            "/deck9/fx/blur/radius/auto/on", "/deck1/fx/blur/auto/on", "/deck1/fx/blur/radius/auto",
        ] {
            XCTAssertEqual(FXFixedAddress(address), .invalid, address)
        }
    }

    func testAutomationAddressesTurnOnSetPeriodAndDepth() throws {
        let blur = setChain([FXInstance(.blur)])[0]
        func automation() -> FXAutomation? {
            engine.flush()
            return engine.chain(for: .deck(1))?.effects.first { $0.id == blur }?.automations[.parameter("radius")]
        }
        // A period or depth alone leaves it off.
        send("/deck1/fx/blur/radius/auto/depth", .float32(0.8))
        XCTAssertEqual(automation(), FXAutomation(shape: .pulse, depth: 0.8, isOn: false))
        send("/deck1/fx/blur/radius/auto/depth")
        XCTAssertEqual(automation()?.depth, 0.8, "depth needs a value")
        send("/deck1/fx/blur/radius/auto/on", .int32(1))
        XCTAssertEqual(automation()?.isOn, true)
        send("/deck1/fx/blur/radius/auto/on")
        XCTAssertEqual(automation()?.isOn, false, "an impulse toggles")
        send("/deck1/fx/blur/radius/auto/on", .float32(0.9))
        XCTAssertEqual(automation()?.isOn, true)

        send("/deck1/fx/blur/radius/auto/every", .float32(1))
        XCTAssertEqual(automation()?.every, 16)
        send("/deck1/fx/blur/radius/auto/every", .float32(0))
        XCTAssertEqual(automation()?.every, 0.5)
        send("/deck1/fx/blur/radius/auto/every", .float32(0.5))
        XCTAssertEqual(automation()?.every, 2)
        send("/deck1/fx/blur/radius/auto/every")
        XCTAssertEqual(automation()?.every, 4, "an impulse steps to the next period")
        send("/deck1/fx/blur/radius/auto/every", .impulse)
        send("/deck1/fx/blur/radius/auto/every", .impulse)
        XCTAssertEqual(automation()?.every, 0.5, "and wraps around")
        XCTAssertEqual(value(blur, .parameter("radius")), 0.01, "the set value stays")

        // The fall of one that follows the sound (#131).
        send("/deck1/fx/blur/radius/auto/fall", .float32(1))
        XCTAssertEqual(automation()?.fall, .slow)
        send("/deck1/fx/blur/radius/auto/fall", .float32(0.4))
        XCTAssertEqual(automation()?.fall, .medium)
        send("/deck1/fx/blur/radius/auto/fall", .float32(0))
        XCTAssertEqual(automation()?.fall, .fast)
        for fall in [AudioFall.medium, .slow, .fast] {
            send("/deck1/fx/blur/radius/auto/fall")
            XCTAssertEqual(automation()?.fall, fall)
        }

        // A control without an automation turned on starts a Pulse every beat.
        send("/deck1/fx/blur/mix/auto/on", .int32(1))
        engine.flush()
        XCTAssertEqual(engine.chain(for: .deck(1))?.effects.first?.automations[.mix], FXAutomation(shape: .pulse))
        let published = engine.publishCount
        send("/deck1/fx/blur/mix/auto/on", .int32(1))
        engine.flush()
        XCTAssertEqual(engine.publishCount, published, "no change, no publish")
        // Off for a control without one changes nothing.
        setChain([FXInstance(.blur, id: blur)])
        engine.flush()
        let before = engine.publishCount
        send("/deck1/fx/blur/radius/auto/on", .int32(0))
        engine.flush()
        XCTAssertNil(engine.chain(for: .deck(1))?.effects.first?.automations[.parameter("radius")])
        XCTAssertEqual(engine.publishCount, before)
        // A chain without the effect is left alone.
        send("/deck2/fx/blur/radius/auto/on", .int32(1))
        XCTAssertNil(engine.chain(for: .deck(2))?.effects.first)
    }

    /// On/Off, checkboxes and dropdowns take a pattern (#241) at the same addresses.
    func testAutomationAddressesTurnOnAndStepPatterns() throws {
        let id = setChain([FXInstance(.halftone)])[0]
        func pattern(_ control: FXControl) -> FXPattern? {
            engine.flush()
            return engine.chain(for: .deck(1))?.effects.first { $0.id == id }?.patterns[control]
        }
        let shape = FXControl.parameter("shape")
        send("/deck1/fx/halftone/on/auto/on", .int32(0))
        XCTAssertNil(pattern(.on))
        send("/deck1/fx/halftone/on/auto/on", .int32(1))
        XCTAssertEqual(pattern(.on), FXPattern(.cells(FXPattern.alternating)))
        send("/deck1/fx/halftone/on/auto/on")
        XCTAssertEqual(pattern(.on)?.isOn, false, "an impulse toggles")
        send("/deck1/fx/halftone/shape/auto/every", .float32(0))
        XCTAssertEqual(pattern(shape), FXPattern(.options(.next), step: 0.25, isOn: false), "a step alone leaves it off")
        send("/deck1/fx/halftone/shape/auto/every")
        XCTAssertEqual(pattern(shape)?.step, 0.5)
        send("/deck1/fx/halftone/shape/auto/every", .float32(1))
        send("/deck1/fx/halftone/shape/auto/every")
        XCTAssertEqual(pattern(shape)?.step, 0.25, "and wraps around")
    }

    func testAutomationAddressesSetASpeedInBeats() throws {
        let id = setChain([FXInstance(.strobe)])[0]
        let speed = FXControl.parameter("speed")
        func snap() -> FXBeatSnap? {
            engine.flush()
            return engine.chain(for: .deck(1))?.effects.first { $0.id == id }?.snaps[speed]
        }
        send("/deck1/fx/strobe/speed/auto/on", .int32(0))
        XCTAssertNil(snap())
        send("/deck1/fx/strobe/speed/auto/on", .int32(1))
        XCTAssertEqual(snap(), FXBeatSnap(every: 1))
        send("/deck1/fx/strobe/speed/auto/every", .float32(0))
        XCTAssertEqual(snap(), FXBeatSnap(every: 0.25))
        send("/deck1/fx/strobe/speed/auto/every")
        XCTAssertEqual(snap()?.every, 0.5, "an impulse steps to the next period")
        send("/deck1/fx/strobe/speed/auto/every", .float32(1))
        send("/deck1/fx/strobe/speed/auto/every")
        XCTAssertEqual(snap()?.every, 0.25, "and wraps around")
        send("/deck1/fx/strobe/speed/auto/on")
        XCTAssertEqual(snap(), FXBeatSnap(every: 0.25, isOn: false))
        send("/deck1/fx/strobe/speed", .float32(1))
        XCTAssertEqual(value(id, speed), 30, "its own value")

        // A period alone leaves it off.
        setChain([FXInstance(.strobe, id: id)])
        send("/deck1/fx/strobe/speed/auto/every", .float32(0.75))
        XCTAssertEqual(snap(), FXBeatSnap(every: 2, isOn: false))
    }

    /// Setting a dropdown that a pattern moves shows that option now, and a button steps on
    /// from the one it shows.
    func testADropdownsPatternGoesOnFromTheOptionSet() throws {
        let clock = BeatClock()
        func jump(to beats: Double) {
            // Too slow to move while the test runs.
            clock.setSource(.free(BeatTimeline(bpm: 0.001, anchorTime: CACurrentMediaTime(), beatAtAnchor: beats)))
        }
        engine.beatClock = clock
        let shape = FXControl.parameter("shape")
        let id = setChain([FXInstance(.halftone, patterns: [shape: FXPattern(.options(.next))])])[0]
        func shown(_ beats: Double) -> Float? {
            engine.flush()
            return engine.chain(for: .deck(1))?.effects.first { $0.id == id }?.patternCurve(for: shape)?.value(atBeats: beats)
        }
        XCTAssertEqual(shown(4.5), 1)
        jump(to: 4.5)
        send("/deck1/fx/halftone/shape", .float32(0))
        XCTAssertEqual([4.5, 5.5, 6.5, 7.5].map(shown), [0, 1, 2, 0], "the set option again, from now")
        XCTAssertEqual(value(id, shape), 0)
        jump(to: 5.5)
        send("/deck1/fx/halftone/shape")
        XCTAssertEqual([5.5, 6.5].map(shown), [2, 0], "the next after Line, which shows")
        XCTAssertEqual(value(id, shape), 2)
        // The option that shows still becomes the set one.
        jump(to: 6.5)
        XCTAssertEqual(shown(6.5), 0)
        send("/deck1/fx/halftone/shape", .float32(0))
        XCTAssertEqual(value(id, shape), 0)
        XCTAssertEqual([6.5, 7.5].map(shown), [0, 1])
        send("/deck1/fx/halftone/shape", .float32(1))
        // Off, a button steps on from the set option again.
        send("/deck1/fx/halftone/shape/auto/on", .int32(0))
        send("/deck1/fx/halftone/shape")
        XCTAssertEqual(value(id, shape), 0)
        // Turned on again, it starts from the set option.
        jump(to: 9.5)
        send("/deck1/fx/halftone/shape/auto/on", .int32(1))
        XCTAssertEqual([9.5, 10.5].map(shown), [0, 1])
    }

    /// The window's edit starts from a mapped change not yet published.
    func testAWindowEditKeepsAnAutomationChangeWaitingToPublish() throws {
        let blur = setChain([FXInstance(.blur, automations: [.parameter("radius"): FXAutomation(shape: .wave)])])[0]
        let model = EffectsViewModel(engine: engine)
        model.updateDecks([1: player])
        model.select(.deck(1))
        send("/deck1/fx/blur/radius/auto/depth", .float32(0.8))
        model.setAutomation(blur, .parameter("radius")) { $0?.every = 4 }
        engine.flush()
        let automation = engine.chain(for: .deck(1))?.effects.first?.automations[.parameter("radius")]
        XCTAssertEqual(automation, FXAutomation(shape: .wave, every: 4, depth: 0.8))
    }
}
