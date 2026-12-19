import AppKit
import XCTest

/// Learned MIDI, OSC and keyboard mappings driving effect controls.
@MainActor
final class FXMappingBehaviorTests: XCTestCase {
    private var master: MasterOutputViewModel!
    private var player: PlayerViewModel!
    private var engine: FXMappingEngine!
    private var effects: MIDIMappingStore { .effects }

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

    private func target(_ kind: String, _ control: FXControl, scope: FXScope = .deck(1), number: Int = 1) -> FXMappingTarget {
        FXMappingTarget(scope: scope, kindID: kind, number: number, control: control)
    }

    private func cc(_ number: UInt8, _ value: UInt8, channel: UInt8 = 0) -> MIDIMessageWithSource {
        MIDIMessageWithSource(status: 0xB0 | channel, data1: number, data2: value, sourceID: 42, sourceName: "Test")
    }

    private func note(_ number: UInt8, on: Bool) -> MIDIMessageWithSource {
        MIDIMessageWithSource(status: on ? 0x90 : 0x80, data1: number, data2: on ? 100 : 0, sourceID: 42, sourceName: "Test")
    }

    private func osc(_ address: String, _ arguments: OSCArgument..., streamStartedAt: UInt64? = nil) -> OSCInputMessage {
        OSCInputMessage(address: address, arguments: arguments, sender: "127.0.0.1:9000",
                        streamStartedAtNanoseconds: streamStartedAt)
    }

    private func key(_ type: NSEvent.EventType, isARepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                         characters: "s", charactersIgnoringModifiers: "s", isARepeat: isARepeat, keyCode: 1)!
    }

    private func map(_ target: FXMappingTarget, cc number: UInt8, relative: MIDIRelativeMode? = nil) {
        var map = MIDIMap(target: .effect(target), channel: 0, noteOrCC: number, isCC: true, deviceID: 0, deviceName: "All")
        map.relativeMode = relative
        XCTAssertTrue(effects.setMapping(map))
    }

    private func map(_ target: FXMappingTarget, note number: UInt8, mode: FXSwitchMode = .toggle, isCC: Bool = false) {
        var map = MIDIMap(target: .effect(target), channel: 0, noteOrCC: number, isCC: isCC, deviceID: 0, deviceName: "All")
        map.switchMode = mode
        XCTAssertTrue(effects.setMapping(map))
    }

    private func send(_ messages: MIDIMessageWithSource...) {
        messages.forEach(engine.midi.processMIDIForTesting)
    }

    @discardableResult
    private func setChain(_ effects: [FXInstance], scope: FXScope = .deck(1)) -> [UUID] {
        engine.flush()
        engine.set(FXChain(effects), for: scope)
        return effects.map(\.id)
    }

    private func effect(_ id: UUID, in scope: FXScope = .deck(1)) -> FXInstance? {
        engine.flush()
        return engine.chain(for: scope)?.effects.first { $0.id == id }
    }

    private func value(_ id: UUID, _ control: FXControl, in scope: FXScope = .deck(1)) -> Float? {
        effect(id, in: scope)?.value(of: control)
    }

    // MARK: - Done conditions

    /// #122: a MIDI knob learned in the Effects window moves Deck 1's Blur
    /// radius, and keeps moving the same Blur after the chain is reordered.
    func testLearnedKnobMovesDeck1BlurRadiusThroughReordering() throws {
        let model = EffectsViewModel(engine: engine)
        model.updateDecks([1: player])
        model.select(.deck(1))
        let blur = model.add(.blur)
        let invert = model.add(.invert)
        let radius = target("blur", .parameter("radius"))

        engine.midi.toggleMappingMode()
        engine.midi.selectEffectForMapping(radius)
        XCTAssertTrue(MIDIMappingStore.isWaitingForMappingInput(onDeck: MIDIMappingStore.effectsDeck))
        send(cc(21, 30))
        XCTAssertNil(engine.midi.pendingEffect)
        XCTAssertEqual(effects.mappings(for: radius).first?.noteOrCC, 21)
        XCTAssertEqual(value(blur, .parameter("radius")), 0.01, "the learning packet is not applied")
        engine.midi.toggleMappingMode()

        send(cc(21, 127))
        XCTAssertEqual(value(blur, .parameter("radius")), 0.1)
        model.move(invert, to: 0)
        XCTAssertEqual(player.fxChain.effects.map(\.id), [invert, blur])
        send(cc(21, 0))
        XCTAssertEqual(value(blur, .parameter("radius")), 0)
        send(cc(21, 64))
        XCTAssertEqual(try XCTUnwrap(value(blur, .parameter("radius"))), 0.1 * 64 / 127, accuracy: 0.00001)
        XCTAssertEqual(value(invert, .on), 1)
    }

    func testValuesWaitForOnePublishAndOnlyChangesPublish() {
        let ids = setChain([FXInstance(.blur)])
        map(target("blur", .parameter("radius")), cc: 21)
        let version = player.fxChain.version
        send(cc(21, 10), cc(21, 20), cc(21, 30))
        XCTAssertEqual(player.fxChain.version, version, "nothing is published per message")
        engine.flush()
        XCTAssertGreaterThan(player.fxChain.version, version)
        XCTAssertEqual(engine.publishCount, 1)
        XCTAssertEqual(try XCTUnwrap(value(ids[0], .parameter("radius"))), 0.1 * 30 / 127, accuracy: 0.00001)

        let published = player.fxChain.version
        send(cc(21, 30))
        engine.flush()
        XCTAssertEqual(player.fxChain.version, published, "an unchanged value publishes nothing")
        XCTAssertEqual(engine.publishCount, 1)
    }

    func testPublishHappensOnTheNextTurnWithoutAFlush() {
        let ids = setChain([FXInstance(.blur)])
        map(target("blur", .mix), cc: 21)
        send(cc(21, 0))
        let published = expectation(description: "published")
        let subscription = engine.published.sink { scope in
            XCTAssertEqual(scope, .deck(1))
            published.fulfill()
        }
        wait(for: [published], timeout: 1)
        subscription.cancel()
        XCTAssertEqual(player.fxChain.effects.first { $0.id == ids[0] }?.mix, 0)
    }

    /// Loading a preset replaces every instance ID. Mappings find effects by
    /// kind and number, so they keep working; with no Blur they do nothing.
    func testNewInstanceIDsKeepWorkingAndMissingEffectsDoNothing() {
        map(target("blur", .parameter("radius")), cc: 21)
        setChain([FXInstance(.blur)])
        send(cc(21, 127))
        let preset = setChain([FXInstance(.invert), FXInstance(.blur)])
        send(cc(21, 0))
        XCTAssertEqual(value(preset[1], .parameter("radius")), 0)

        setChain([FXInstance(.invert)])
        let version = player.fxChain.version
        let count = engine.publishCount
        send(cc(21, 90))
        engine.flush()
        XCTAssertEqual(player.fxChain.version, version)
        XCTAssertEqual(engine.publishCount, count)

        map(target("blur", .on, scope: .deck(3)), note: 60)
        send(note(60, on: true), note(60, on: false))
        engine.flush()
        XCTAssertEqual(engine.publishCount, count, "Deck 3 is not open")
    }

    /// The row titled "Blur 2" is the second Blur from the top. Swapping two
    /// Blurs swaps which one each mapping moves.
    func testSecondEffectOfAKindIsNumberTwoAndSwapsWithIt() {
        let ids = setChain([FXInstance(.blur), FXInstance(.invert), FXInstance(.blur)])
        map(target("blur", .parameter("radius"), number: 2), cc: 22)
        send(cc(22, 127))
        XCTAssertEqual(value(ids[2], .parameter("radius")), 0.1)
        XCTAssertEqual(value(ids[0], .parameter("radius")), 0.01)

        let current = engine.chain(for: .deck(1))!.effects
        setChain([current[2], current[1], current[0]])
        send(cc(22, 0))
        XCTAssertEqual(value(ids[0], .parameter("radius")), 0)
        XCTAssertEqual(value(ids[2], .parameter("radius")), 0.1)
    }

    func testMasterAndOtherScopesAreIndependent() {
        let deckBlur = setChain([FXInstance(.blur)])
        let masterBlur = setChain([FXInstance(.blur)], scope: .master)
        map(target("blur", .mix, scope: .master), cc: 23)
        send(cc(23, 0))
        XCTAssertEqual(value(masterBlur[0], .mix, in: .master), 0)
        XCTAssertEqual(master.renderSnapshot().fxChain.effects[0].mix, 0)
        XCTAssertEqual(value(deckBlur[0], .mix), 1)
    }

    // MARK: - On/Off

    func testHoldRestoresTheStateFromBeforeThePress() {
        let ids = setChain([FXInstance(.strobe), FXInstance(.blur, enabled: false)])
        map(target("strobe", .on), note: 60, mode: .hold)
        map(target("blur", .on), note: 61, mode: .hold)

        // Already on: holding it must not turn it off on release.
        send(note(60, on: true))
        XCTAssertEqual(value(ids[0], .on), 1)
        send(note(60, on: false))
        XCTAssertEqual(value(ids[0], .on), 1)

        send(note(61, on: true))
        XCTAssertEqual(value(ids[1], .on), 1)
        XCTAssertEqual(player.fxChain.steps.map(\.kindID), ["strobe", "blur"])
        send(note(61, on: false))
        XCTAssertEqual(value(ids[1], .on), 0)

        // CC 127/0 and OSC 1/0 hold the same way, and two inputs keep it on until both release.
        map(target("blur", .on), note: 62, mode: .hold, isCC: true)
        var oscHold = MIDIMap(target: .effect(target("blur", .on)), oscAddress: "/hold")
        oscHold.switchMode = .hold
        XCTAssertTrue(effects.setMapping(oscHold))
        send(cc(62, 127))
        engine.midi.processOSCForTesting(osc("/hold", .float32(1)))
        send(cc(62, 0))
        XCTAssertEqual(value(ids[1], .on), 1)
        engine.midi.processOSCForTesting(osc("/hold", .float32(0)))
        XCTAssertEqual(value(ids[1], .on), 0)
        // A message without a value has no release; it only toggles.
        engine.midi.processOSCForTesting(osc("/hold"))
        XCTAssertEqual(value(ids[1], .on), 1)
    }

    /// #141: release restores the effect the press turned on, not whichever
    /// effect has its title by then.
    func testHoldRestoresOnlyTheEffectItPressed() {
        let model = EffectsViewModel(engine: engine)
        model.updateDecks([1: player])
        model.select(.deck(1))
        map(target("strobe", .on), note: 60, mode: .hold)
        map(target("blur", .on), note: 61, mode: .hold)

        let strobe = model.add(.strobe)
        model.update(strobe) { $0.enabled = false }
        send(note(60, on: true))
        XCTAssertEqual(value(strobe, .on), 1)
        model.remove(strobe)
        let added = model.add(.strobe)
        send(note(60, on: false))
        XCTAssertEqual(value(added, .on), 1, "the Strobe added while held stays on")

        let first = model.add(.blur)
        let second = model.add(.blur)
        model.update(first) { $0.enabled = false }
        send(note(61, on: true))
        XCTAssertEqual(value(first, .on), 1)
        model.move(second, to: 1)
        XCTAssertEqual(player.fxChain.effects.map(\.id), [added, second, first])
        send(note(61, on: false))
        XCTAssertEqual(value(first, .on), 0, "the held Blur, now Blur 2, turns back off")
        XCTAssertEqual(value(second, .on), 1, "the Blur now first keeps its state")
    }

    /// #141 review: each Hold button's release ends its own press, and an
    /// effect turns back off only when the last button holding it is
    /// released. A target takes one input of each kind, so the second button
    /// on one target is an OSC one.
    func testEachHoldButtonEndsItsOwnPress() {
        let model = EffectsViewModel(engine: engine)
        model.updateDecks([1: player])
        model.select(.deck(1))
        func oscHold(_ target: FXMappingTarget, _ address: String) {
            var map = MIDIMap(target: .effect(target), oscAddress: address)
            map.switchMode = .hold
            XCTAssertTrue(effects.setMapping(map))
        }
        func osc(_ address: String, down: Bool) {
            engine.midi.processOSCForTesting(self.osc(address, .float32(down ? 1 : 0)))
        }
        map(target("blur", .on), note: 70, mode: .hold)
        map(target("blur", .on, number: 2), note: 71, mode: .hold)
        oscHold(target("blur", .on), "/blur")
        let x = model.add(.blur)
        let y = model.add(.blur)
        model.update(x) { $0.enabled = false }
        model.update(y) { $0.enabled = false }

        // X held as "Blur", then again as "Blur 2" after Y moves above it.
        send(note(70, on: true))
        model.move(y, to: 0)
        send(note(71, on: true))
        send(note(70, on: false))
        XCTAssertEqual(value(x, .on), 1, "still held as Blur 2")
        send(note(71, on: false))
        XCTAssertEqual(value(x, .on), 0)

        // Two buttons on "Blur" hold Y, then X after Y moves below it, and
        // are released the other way round.
        send(note(70, on: true))
        model.move(y, to: 2)
        osc("/blur", down: true)
        osc("/blur", down: false)
        XCTAssertEqual(value(x, .on), 0, "the OSC button ends its own press")
        XCTAssertEqual(value(y, .on), 1)
        send(note(70, on: false))
        XCTAssertEqual(value(y, .on), 0)

        // A press before the effect exists holds nothing, and its release does nothing.
        map(target("strobe", .on), note: 73, mode: .hold)
        oscHold(target("strobe", .on), "/strobe")
        send(note(73, on: true))
        let strobe = model.add(.strobe)
        model.update(strobe) { $0.enabled = false }
        osc("/strobe", down: true)
        send(note(73, on: false))
        XCTAssertEqual(value(strobe, .on), 1, "the press that found nothing ends")
        osc("/strobe", down: false)
        XCTAssertEqual(value(strobe, .on), 0)

        // A second press of a button already down, which inputs never send,
        // holds nothing more: one release ends it.
        engine.apply(.press(.hold), to: target("strobe", .on), from: .osc)
        engine.apply(.press(.hold), to: target("strobe", .on), from: .osc)
        engine.apply(.release(.hold), to: target("strobe", .on), from: .osc)
        XCTAssertEqual(value(strobe, .on), 0)
    }

    func testToggleFlipsOnPressOnly() {
        let ids = setChain([FXInstance(.blur)])
        map(target("blur", .on), note: 60)
        send(note(60, on: true))
        XCTAssertEqual(value(ids[0], .on), 0)
        send(note(60, on: false))
        XCTAssertEqual(value(ids[0], .on), 0)
        send(note(60, on: true), note(60, on: false))
        XCTAssertEqual(value(ids[0], .on), 1)
        // A zero CC alone is not a press.
        map(target("blur", .on), note: 63, isCC: true)
        send(cc(63, 0))
        XCTAssertEqual(value(ids[0], .on), 1)
    }

    func testKeyboardDownAndUpHoldAndRepeatsAreIgnored() {
        let ids = setChain([FXInstance(.strobe, enabled: false)])
        var map = MIDIMap(target: .effect(target("strobe", .on)), keyboardInput: KeyboardInput(keyCode: 1, characters: "s", modifiers: 0))
        map.switchMode = .hold
        XCTAssertTrue(effects.setMapping(map))

        XCTAssertTrue(engine.midi.processKeyboardEventForTesting(key(.keyDown)))
        XCTAssertEqual(value(ids[0], .on), 1)
        XCTAssertTrue(engine.midi.processKeyboardEventForTesting(key(.keyDown, isARepeat: true)))
        XCTAssertEqual(value(ids[0], .on), 1)
        XCTAssertTrue(engine.midi.processKeyboardEventForTesting(key(.keyUp)))
        XCTAssertEqual(value(ids[0], .on), 0)

        map.switchMode = .toggle
        XCTAssertTrue(effects.setMapping(map))
        engine.midi.processKeyboardEventForTesting(key(.keyDown))
        engine.midi.processKeyboardEventForTesting(key(.keyUp))
        XCTAssertEqual(value(ids[0], .on), 1)
    }

    func testLeavingTheAppReleasesHeldEffects() {
        let ids = setChain([FXInstance(.strobe, enabled: false)])
        map(target("strobe", .on), note: 60, mode: .hold)
        send(note(60, on: true))
        XCTAssertEqual(value(ids[0], .on), 1)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(value(ids[0], .on), 0)
    }

    // MARK: - Other controls

    func testDropdownsSplitFadersAndStepOnButtons() {
        let ids = setChain([FXInstance(.invert), FXInstance(.mirror)])
        map(target("invert", .parameter("channel")), cc: 30)
        send(cc(30, 63))
        XCTAssertEqual(value(ids[0], .parameter("channel")), 0)
        send(cc(30, 64))
        XCTAssertEqual(effect(ids[0])?.parameters["channel"], .dropdown("Luma only"))
        send(cc(30, 127))
        XCTAssertEqual(value(ids[0], .parameter("channel")), 1)
        send(cc(30, 0))
        XCTAssertEqual(effect(ids[0])?.parameters["channel"], .dropdown("RGB"))

        map(target("mirror", .parameter("mode")), note: 31)
        var modes: [FXValue?] = []
        for _ in 0..<3 {
            send(note(31, on: true), note(31, on: false))
            modes.append(effect(ids[1])?.parameters["mode"])
        }
        XCTAssertEqual(modes, [.dropdown("Top → Bottom"), .dropdown("Quad"), .dropdown("Left → Right")])
    }

    /// #122 review: a pad that sends CC 127 on press and 0 on release steps a
    /// dropdown once per press in Step mode. Position stays the default.
    func testStepModeLetsCCPadsStepDropdowns() throws {
        let ids = setChain([FXInstance(.mirror)])
        let mode = target("mirror", .parameter("mode"))
        map(mode, cc: 32)
        XCTAssertEqual(effects.mappings(for: mode).first?.choiceMode, .position)
        var step = try XCTUnwrap(effects.mappings(for: mode).first)
        step.choiceMode = .step
        XCTAssertTrue(effects.setMapping(step))

        var values: [Float?] = []
        for _ in 0..<3 {
            send(cc(32, 127), cc(32, 127), cc(32, 90))
            values.append(value(ids[0], .parameter("mode")))
            send(cc(32, 0))
            values.append(value(ids[0], .parameter("mode")))
        }
        XCTAssertEqual(values, [1, 1, 2, 2, 0, 0], "one step per press; values while held and the release do nothing")
    }

    /// #122 review: an OSC push button (1, then 0) steps a dropdown in Step mode.
    func testStepModeLetsOSCPushButtonsStepDropdowns() {
        let ids = setChain([FXInstance(.mirror), FXInstance(.waveWarp)])
        let mode = target("mirror", .parameter("mode"))
        var push = MIDIMap(target: .effect(mode), oscAddress: "/1/push3")
        push.choiceMode = .step
        XCTAssertTrue(effects.setMapping(push))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(target("wave-warp", .parameter("direction"))), oscAddress: "/1/fader4")))

        var values: [Float?] = []
        for _ in 0..<3 {
            engine.midi.processOSCForTesting(osc("/1/push3", .float32(1)))
            engine.midi.processOSCForTesting(osc("/1/push3", .float32(1)))
            values.append(value(ids[0], .parameter("mode")))
            engine.midi.processOSCForTesting(osc("/1/push3", .float32(0)))
            values.append(value(ids[0], .parameter("mode")))
        }
        XCTAssertEqual(values, [1, 1, 2, 2, 0, 0], "one step per press; a repeated press and the release do nothing")
        engine.midi.processOSCForTesting(osc("/1/push3"))
        XCTAssertEqual(value(ids[0], .parameter("mode")), 1, "a message without a value still steps")

        engine.midi.processOSCForTesting(osc("/1/fader4", .float32(1)))
        XCTAssertEqual(value(ids[1], .parameter("direction")), 1, "Position picks by value")
        engine.midi.processOSCForTesting(osc("/1/fader4", .float32(0)))
        XCTAssertEqual(value(ids[1], .parameter("direction")), 0)
    }

    func testPointAxesMapSeparatelyAndWholeNumbersRound() {
        let ids = setChain([FXInstance(.transform), FXInstance(.posterize)])
        map(target("transform", .axis("position", .x)), cc: 40)
        map(target("transform", .axis("position", .y)), cc: 41)
        send(cc(40, 0))
        XCTAssertEqual(effect(ids[0])?.parameters["position"], .point(SIMD2(0, 0.5)))
        send(cc(41, 127))
        XCTAssertEqual(effect(ids[0])?.parameters["position"], .point(SIMD2(0, 1)))

        map(target("posterize", .parameter("levels")), cc: 42)
        send(cc(42, 64))
        XCTAssertEqual(effect(ids[1])?.parameters["levels"], .slider(9))
    }

    func testRelativeEncodersStepSlidersAndWholeNumbers() {
        let ids = setChain([FXInstance(.blur), FXInstance(.posterize)])
        map(target("blur", .parameter("radius")), cc: 50, relative: .binaryOffset)
        map(target("posterize", .parameter("levels")), cc: 51, relative: .twosComplement)
        send(cc(50, 65), cc(50, 65))
        XCTAssertEqual(try XCTUnwrap(value(ids[0], .parameter("radius"))), 0.01 + 2 * 0.1 / 127, accuracy: 0.00001)
        send(cc(50, 64))
        XCTAssertEqual(try XCTUnwrap(value(ids[0], .parameter("radius"))), 0.01 + 2 * 0.1 / 127, accuracy: 0.00001)
        send(cc(50, 0))
        XCTAssertEqual(value(ids[0], .parameter("radius")), 0, "clamped at the bottom")
        send(cc(51, 1), cc(51, 127), cc(51, 127))
        XCTAssertEqual(value(ids[1], .parameter("levels")), 5)
    }

    func testLearnedOSCAddressesDriveEffects() {
        let ids = setChain([FXInstance(.blur), FXInstance(.invert)])
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(target("blur", .parameter("radius"))), oscAddress: "/1/fader3")))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(target("blur", .on)), oscAddress: "/1/push1")))
        XCTAssertTrue(effects.setMapping(MIDIMap(target: .effect(target("invert", .parameter("channel"))), oscAddress: "/1/push2")))
        engine.midi.processOSCForTesting(osc("/1/fader3", .float32(0.5)))
        XCTAssertEqual(value(ids[0], .parameter("radius")), 0.05)
        engine.midi.processOSCForTesting(osc("/1/fader3", .float32(4)))
        XCTAssertEqual(value(ids[0], .parameter("radius")), 0.1)
        engine.midi.processOSCForTesting(osc("/1/push1", .float32(1)))
        engine.midi.processOSCForTesting(osc("/1/push1", .float32(1)))
        engine.midi.processOSCForTesting(osc("/1/push1", .float32(0)))
        XCTAssertEqual(value(ids[0], .on), 0, "a repeated press is one press")
        engine.midi.processOSCForTesting(osc("/1/push1"))
        XCTAssertEqual(value(ids[0], .on), 1, "a message without a value taps")
        engine.midi.processOSCForTesting(osc("/1/push2", .impulse))
        XCTAssertEqual(effect(ids[1])?.parameters["channel"], .dropdown("Luma only"))
    }

    // MARK: - Learning

    /// The Effects window learns through the deck mapping code: the learning
    /// gesture does nothing, and an OSC stream already running is not learned.
    func testLearningReusesDeckSuppressionAndSkipsRunningOSCStreams() {
        let ids = setChain([FXInstance(.blur)])
        let on = target("blur", .on)
        engine.midi.toggleMappingMode()
        engine.midi.selectEffectForMapping(on)
        send(note(70, on: true))
        XCTAssertNil(engine.midi.pendingEffect)
        send(note(70, on: false))
        engine.midi.toggleMappingMode()
        XCTAssertEqual(value(ids[0], .on), 1, "the learning press and its release do nothing")
        send(note(70, on: true), note(70, on: false))
        XCTAssertEqual(value(ids[0], .on), 0)

        let radius = target("blur", .parameter("radius"))
        engine.midi.toggleMappingMode()
        engine.midi.selectEffectForMapping(radius)
        engine.midi.processOSCForTesting(osc("/accel/x", .float32(0.3), streamStartedAt: 1))
        XCTAssertEqual(engine.midi.pendingEffect, radius, "already streaming")
        engine.midi.processOSCForTesting(osc("/radius"))
        XCTAssertEqual(engine.midi.pendingEffect, radius, "a fader needs a value")
        engine.midi.processOSCForTesting(osc("/radius", .float32(0.9)))
        XCTAssertNil(engine.midi.pendingEffect)
        engine.midi.toggleMappingMode()
        XCTAssertEqual(value(ids[0], .parameter("radius")), 0.01, "the learning packet is skipped")
        engine.midi.processOSCForTesting(osc("/radius", .float32(0.5)))
        XCTAssertEqual(value(ids[0], .parameter("radius")), 0.05)

        // Notes and keys cannot drive a slider.
        engine.midi.toggleMappingMode()
        engine.midi.selectEffectForMapping(radius)
        send(note(71, on: true))
        XCTAssertEqual(engine.midi.pendingEffect, radius)
        engine.midi.cancelMapping()
    }

    /// The existing rule decides between a deck action and an effect: one input
    /// drives one target, and whichever was learned last keeps it.
    func testDeckActionAndEffectOnOneInputFollowTheLastLearned() {
        let ids = setChain([FXInstance(.blur)])
        let deck = MIDIViewModel(deck: 1, liveInputsEnabled: false)
        var volumes: [Float] = []
        deck.onCCValue = { if $0 == .volume { volumes.append($1) } }
        func both(_ message: MIDIMessageWithSource) {
            deck.processMIDIForTesting(message)
            engine.midi.processMIDIForTesting(message)
        }
        deck.toggleMappingMode()
        deck.selectActionForMapping(.volume)
        both(cc(21, 5))
        deck.toggleMappingMode()
        both(cc(21, 127))
        XCTAssertEqual(volumes, [1])

        engine.midi.toggleMappingMode()
        engine.midi.selectEffectForMapping(target("blur", .mix))
        both(cc(21, 5))
        engine.midi.toggleMappingMode()
        XCTAssertNil(MIDIMappingStore.forDeck(1).midiMapping(for: .volume))
        both(cc(21, 0))
        XCTAssertEqual(volumes, [1])
        XCTAssertEqual(value(ids[0], .mix), 0)

        deck.toggleMappingMode()
        deck.selectActionForMapping(.volume)
        both(cc(21, 5))
        deck.toggleMappingMode()
        XCTAssertFalse(effects.hasMapping(for: target("blur", .mix)))
        both(cc(21, 127))
        XCTAssertEqual(volumes, [1, 1])
        XCTAssertEqual(value(ids[0], .mix), 0)
    }

    // MARK: - Window edits

    func testWindowEditsApplyOnTopOfPendingMappedValues() {
        let model = EffectsViewModel(engine: engine)
        model.updateDecks([1: player])
        model.select(.deck(1))
        let id = model.add(.blur)
        map(target("blur", .mix), cc: 21)
        send(cc(21, 0))
        model.update(id) { $0.parameters["radius"] = .slider(0.05) }
        XCTAssertEqual(player.fxChain.effects[0].mix, 0)
        XCTAssertEqual(player.fxChain.effects[0].parameters["radius"], .slider(0.05))
        send(cc(21, 127))
        model.update(id) { $0.mix = 0.25 }
        XCTAssertEqual(player.fxChain.effects[0].mix, 0.25, "the later window edit wins")
    }

    // MARK: - Performance

    /// #122: about 1000 CC messages a second for 5 seconds. Publishing, and its
    /// `prepare()`, happen about once a frame instead of once a message.
    func testKnobFloodPublishesAboutOncePerFrame() throws {
        let ids = setChain([FXInstance(.blur), FXInstance(.invert), FXInstance(.glow)])
        map(target("blur", .parameter("radius")), cc: 21)
        let count = 5000
        let start = DispatchTime.now().uptimeNanoseconds
        var handling: UInt64 = 0
        var slowest: UInt64 = 0
        for i in 0..<count {
            let due = start + UInt64(i) * 1_000_000
            while DispatchTime.now().uptimeNanoseconds < due {
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.0002))
            }
            let before = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            engine.midi.processMIDIForTesting(cc(21, UInt8(i % 128)))
            let spent = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - before
            handling += spent
            slowest = max(slowest, spent)
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        let frames = Int(elapsed / FXMappingEngine.publishInterval)

        XCTAssertLessThanOrEqual(engine.publishCount, frames + 2)
        XCTAssertGreaterThan(engine.publishCount, frames / 2)
        XCTAssertEqual(try XCTUnwrap(value(ids[0], .parameter("radius"))), 0.1 * Float((count - 1) % 128) / 127, accuracy: 0.00001)

        // For scale, back to back with warm caches: the same messages here and
        // on an existing deck fader mapping, the best of three rounds each.
        let deck = MIDIViewModel(deck: 2, liveInputsEnabled: false)
        XCTAssertTrue(deck.store.setMapping(MIDIMap(action: .volume, channel: 0, noteOrCC: 22, isCC: true, deviceID: 0, deviceName: "All")))
        var volume: Float = 0
        deck.onCCValue = { volume = $1 }
        func backToBack(_ handler: MIDIViewModel, cc number: UInt8) -> UInt64 {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            for i in 0..<count { handler.processMIDIForTesting(cc(number, UInt8((i + 1) % 128))) }
            return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        }
        var fxBackToBack = UInt64.max
        var deckBackToBack = UInt64.max
        for _ in 0..<3 {
            fxBackToBack = min(fxBackToBack, backToBack(engine.midi, cc: 21))
            deckBackToBack = min(deckBackToBack, backToBack(deck, cc: 22))
        }
        XCTAssertEqual(volume, Float(count % 128) / 127)

        print(String(
            format: "[FX flood] %d CC in %.2f s: %d publishes (%d frames at 120 Hz), handling %.2f ms (%.2f µs/message, slowest %.1f µs), publishing %.2f ms (%.1f µs/publish); back to back: effect %.2f µs/message, deck fader %.2f µs/message",
            count, Double(elapsed) / 1e9, engine.publishCount, frames, Double(handling) / 1e6,
            Double(handling) / Double(count) / 1e3, Double(slowest) / 1e3,
            Double(engine.publishNanoseconds) / 1e6, Double(engine.publishNanoseconds) / Double(max(1, engine.publishCount)) / 1e3,
            Double(fxBackToBack) / Double(count) / 1e3, Double(deckBackToBack) / Double(count) / 1e3
        ))
    }
}
