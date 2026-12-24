import Combine
import QuartzCore
import XCTest

/// What the Dashboard's controls do to the effects, played and edited (#132).
@MainActor
final class DashboardModelTests: DashboardTestCase {
    private func link(_ target: FXMappingTarget, _ from: Float, _ to: Float) -> DashboardLink {
        DashboardLink(target: target, from: from, to: to)
    }

    // MARK: Knobs and faders

    /// The issue's own case: one knob moves controls on two decks and Master, one of them the other way.
    func testOneKnobMovesControlsOnSeveralDecksAndMaster() throws {
        setChain([FXInstance(.blur)])
        setChain([FXInstance(.invert), FXInstance(.blur)], deck: 2)
        engine.set(FXChain([FXInstance(.glow)]), for: .master)
        let glow = FXMappingTarget(scope: .master, kindID: "glow", number: 1, control: .mix)
        let knob = add(.knob, [link(radius(), 0, 0.1), link(radius(deck: 2), 0.1, 0.02), link(glow, 0.5, 1)])
        model.turn(knob, to: 0.25)
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.025, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(value(radius(deck: 2))), 0.08, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(value(glow)), 0.625, accuracy: 1e-6)
        XCTAssertEqual(try control(knob).value, 0.25)

        // The effect keeps its knob wherever it goes in the chain.
        let effects = players[1].fxChain.effects
        setChain(effects.reversed(), deck: 2)
        model.turn(knob, to: 1)
        engine.flush()
        XCTAssertEqual(players[1].fxChain.effects[0].value(of: .parameter("radius")), 0.02)
        XCTAssertEqual(value(glow), 1)
        model.turn(knob, to: 7)
        XCTAssertEqual(try control(knob).value, 1, "no further than its end")
    }

    func testALinkWaitsForItsEffect() throws {
        let knob = add(.knob, [link(radius(), 0, 0.1), link(radius(number: 2), 0, 0.1)])
        model.turn(knob, to: 0.5)
        XCTAssertNil(value(radius()))
        XCTAssertEqual(try control(knob).value, 0.5)
        setChain([FXInstance(.blur)])
        XCTAssertEqual(value(radius()), 0.01, "its effect coming changes nothing")
        model.turn(knob, to: 1)
        XCTAssertEqual(value(radius()), 0.1)
        setChain([FXInstance(.blur), FXInstance(.blur)])
        model.turn(knob, to: 0)
        XCTAssertEqual(value(radius(number: 2)), 0)
    }

    /// However fast it turns, a chain changes once a frame.
    func testATurningKnobPublishesOnceAFrame() throws {
        setChain([FXInstance(.blur)])
        let knob = add(.knob, [link(radius(), 0, 0.1)])
        try map(knob, cc: 21)
        let version = players[0].fxChain.version
        let publishes = engine.publishCount
        var changes = 0
        let subscription = model.valueChanges.sink { changes += 1 }
        for step in 0...127 { cc(21, UInt8(step)) }
        XCTAssertEqual(players[0].fxChain.version, version)
        engine.flush()
        XCTAssertEqual(engine.publishCount, publishes + 1)
        XCTAssertEqual(players[0].fxChain.effects[0].value(of: .parameter("radius")), 0.1)
        XCTAssertGreaterThan(changes, 0)
        XCTAssertEqual(store.writeCount, 0, "nor is the file written for each")
        subscription.cancel()
    }

    /// With one link the knob shows where the effect is; with more it stays as it was put.
    func testAKnobFollowsItsOnlyLink() throws {
        setChain([FXInstance(.blur), FXInstance(.invert)])
        let one = add(.knob, [link(radius(), 0.1, 0)])
        engine.apply(.value(0.25), to: radius())
        XCTAssertEqual(model.shownValue(of: try control(one)), 0.75, accuracy: 1e-5, "it turns the other way")
        let two = add(.knob, [link(radius(), 0, 0.1), link(target("blur", .mix), 0, 1)])
        model.turn(two, to: 0.4)
        engine.apply(.value(1), to: radius())
        XCTAssertEqual(model.shownValue(of: try control(two)), 0.4)
        XCTAssertEqual(model.shownValue(of: try control(one)), 0)

        // One option has many positions: the knob keeps its own, and goes to another only when the
        // option is another.
        let channel = target("invert", .parameter("channel"))
        let last = try XCTUnwrap(DashboardTarget.effect(channel).bounds?.upperBound)
        let choice = add(.fader, [link(channel, 0, last)])
        model.turn(choice, to: 0.98)
        XCTAssertEqual(value(channel), last)
        XCTAssertEqual(model.shownValue(of: try control(choice)), 0.98)
        engine.set(0, of: channel)
        XCTAssertEqual(model.shownValue(of: try control(choice)), 0)
    }

    // MARK: Buttons

    func testAToggleGoesBetweenTheOnAndOffValues() throws {
        setChain([FXInstance(.blur, enabled: false), FXInstance(.invert)])
        let on = target("blur", .on), invert = target("invert", .on), missing = target("glow", .on)
        // Turns one on and the other off.
        let button = add(.button, [link(on, 0, 1), link(invert, 1, 0), link(radius(), 0.01, 0.06), link(missing, 0, 1)])
        XCTAssertFalse(model.isOn(try control(button)))
        model.press(button, from: .pointer)
        model.release(button, from: .pointer)
        XCTAssertEqual([value(on), value(invert), value(radius())], [1, 0, 0.06])
        XCTAssertTrue(model.isOn(try control(button)), "a link without its effect does not count")
        // On is all of them: with one changed elsewhere, a press brings it back.
        engine.set(1, of: invert)
        XCTAssertFalse(model.isOn(try control(button)))
        model.press(button, from: .pointer)
        XCTAssertEqual([value(on), value(invert), value(radius())], [1, 0, 0.06])
        model.press(button, from: .pointer)
        XCTAssertEqual([value(on), value(invert), value(radius())], [0, 1, 0.01])
        XCTAssertFalse(model.isOn(try control(button)))
        XCTAssertFalse(model.isOn(try control(add(.button, []))), "linked to nothing")
    }

    func testAHoldPutsBackTheValuesFromBefore() throws {
        setChain([FXInstance(.blur, enabled: false), FXInstance(.invert)])
        let on = target("blur", .on), channel = target("invert", .parameter("channel"))
        engine.set(0.033, of: radius())
        let button = add(.button, [link(on, 0, 1), link(radius(), 0, 0.09), link(channel, 0, 1)], mode: .hold)
        try map(button, note: 36)
        model.press(button, from: .pointer)
        XCTAssertEqual([value(on), value(radius()), value(channel)], [1, 0.09, 1])
        XCTAssertTrue(model.isOn(try control(button)))
        // The pad joins the pointer: the last one up ends it.
        note(36, on: true)
        model.release(button, from: .pointer)
        XCTAssertEqual(value(on), 1)
        note(36, on: false)
        XCTAssertEqual([value(on), value(channel)], [0, 0])
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.033, accuracy: 1e-6)
        XCTAssertFalse(model.isOn(try control(button)))

        // Unlinked while it is down, its release still puts back what the press took.
        model.press(button, from: .pointer)
        model.setEditing(true)
        model.toggleLink(to: on, of: button)
        model.release(button, from: .pointer)
        XCTAssertEqual([value(on), value(channel)], [0, 0])
        // And so does deleting it.
        model.press(button, from: .pointer)
        XCTAssertEqual(value(radius()), 0.09)
        model.select([button])
        model.deleteSelection()
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.033, accuracy: 1e-6)
    }

    /// Two Hold buttons on one control, and one mapped straight to it: the value from before the
    /// first press comes back at the last release.
    func testHoldsOnOneControlEndWithTheLastRelease() throws {
        setChain([FXInstance(.blur, enabled: false)])
        let on = target("blur", .on)
        let a = add(.button, [link(on, 0, 1)], mode: .hold), b = add(.button, [link(on, 0, 1)], mode: .hold)
        model.press(a, from: .pointer)
        engine.apply(.press(.hold), to: on, from: .midi)
        model.press(b, from: .pointer)
        model.release(a, from: .pointer)
        engine.apply(.release(.hold), to: on, from: .midi)
        XCTAssertEqual(value(on), 1)
        model.releaseAll()
        XCTAssertEqual(value(on), 0, "as the app quits")
    }

    /// Each release goes back to what is still held: the button pressed before it.
    func testHoldsAtOtherValuesGoBackToTheOneStillDown() throws {
        setChain([FXInstance(.blur)])
        let a = add(.button, [link(radius(), 0, 0.05)], mode: .hold), b = add(.button, [link(radius(), 0, 0.09)], mode: .hold)
        model.press(a, from: .pointer)
        model.press(b, from: .pointer)
        XCTAssertEqual(value(radius()), 0.09)
        model.release(b, from: .pointer)
        XCTAssertEqual(value(radius()), 0.05)
        model.press(b, from: .pointer)
        model.release(a, from: .pointer)
        XCTAssertEqual(value(radius()), 0.09, "the last one pressed is still down")
        model.release(b, from: .pointer)
        XCTAssertEqual(value(radius()), 0.01)
    }

    func testAnOnOffWaitsForTheBeatWithQuantize() throws {
        let suite = "DashboardModelTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = BeatClock()
        let start = CACurrentMediaTime()
        clock.setSource(.free(BeatTimeline(bpm: 60, anchorTime: start, beatAtAnchor: 0.5)))
        let quantizer = BeatQuantizer(clock: clock, defaults: defaults)
        let engine = FXMappingEngine(master: MasterOutputViewModel(quantizer: quantizer), liveInputsEnabled: false)
        let model = DashboardModel(profile: profile, engine: engine, app: AppControls(), midi: midi)
        engine.updateDecks([1: players[0]])
        engine.set(FXChain([FXInstance(.blur, enabled: false)]), for: .deck(1))
        let on = target("blur", .on)
        let button = add(.button, [link(on, 0, 1), link(radius(), 0.01, 0.05)])
        quantizer.setMode(.bar)
        model.press(button, from: .pointer)
        engine.flush()
        XCTAssertEqual([engine.value(of: on), engine.value(of: radius())], [0, 0.05], "the slider does not wait")
        XCTAssertEqual(engine.valueAfterWait(of: on), 1)
        XCTAssertTrue(model.isOn(try control(button)), "it shows what it will be, then turns every half beat")
        model.press(button, from: .pointer)
        engine.flush()
        XCTAssertNil(quantizer.moment, "pressed again, it does not come")
        XCTAssertEqual([engine.value(of: on), engine.value(of: radius())], [0, 0.01])
        model.press(button, from: .pointer)
        quantizer.runIfDue(at: start + 10)
        engine.flush()
        XCTAssertEqual(engine.value(of: on), 1)
        XCTAssertTrue(model.isOn(try control(button)))
    }

    // MARK: Inputs

    func testKnobsLearnMIDIAndOSCAndEncoders() throws {
        setChain([FXInstance(.blur)])
        let knob = add(.knob, [link(radius(), 0, 0.1)])
        midi.toggleMappingMode()
        midi.selectDashboardForMapping(try control(knob).mappingTarget)
        XCTAssertTrue(MIDIMappingStore.isWaitingForMappingInput(onDeck: MIDIMappingStore.dashboardDeck))
        note(36, on: true)
        XCTAssertNotNil(midi.store.pendingDashboard, "a knob takes no note")
        cc(21, 30)
        XCTAssertNil(midi.store.pendingDashboard)
        XCTAssertEqual(value(radius()), 0.01, "the learning packet is not applied")
        midi.toggleMappingMode()
        cc(21, 127)
        XCTAssertEqual(value(radius()), 0.1)

        midi.processOSCForTesting(osc("/dash/1", .float32(0.5)))
        XCTAssertEqual(value(radius()), 0.1, "not learned yet")
        midi.toggleMappingMode()
        midi.selectDashboardForMapping(try control(knob).mappingTarget)
        midi.processOSCForTesting(osc("/dash/1", .float32(0.5)))
        midi.toggleMappingMode()
        midi.processOSCForTesting(osc("/dash/1", .float32(0.25)))
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.025, accuracy: 1e-6)
        XCTAssertEqual(midi.store.mappings(for: .dashboard(try control(knob).mappingTarget)).count, 2)

        // An encoder turns it on from where the effect is, whoever moved that.
        try map(knob, cc: 22, relative: .binaryOffset)
        engine.set(0.05, of: radius())
        cc(22, 64 + 13)
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.05 + 0.1 * 13 / 127, accuracy: 1e-5)
    }

    func testButtonsLearnNotesKeysAndOSC() throws {
        setChain([FXInstance(.blur, enabled: false)])
        let on = target("blur", .on)
        let button = add(.button, [link(on, 0, 1)])
        try map(button, note: 36)
        note(36, on: true)
        note(36, on: false)
        XCTAssertEqual(value(on), 1)
        note(36, on: true)
        XCTAssertEqual(value(on), 0)
        note(36, on: false)

        midi.toggleMappingMode()
        midi.selectDashboardForMapping(try control(button).mappingTarget)
        midi.processOSCForTesting(osc("/dash/hit", .int32(1)))
        midi.toggleMappingMode()
        midi.processOSCForTesting(osc("/dash/hit", .int32(0)))
        midi.processOSCForTesting(osc("/dash/hit", .int32(1)))
        XCTAssertEqual(value(on), 1)
        midi.processOSCForTesting(osc("/dash/hit", .int32(0)))

        // Held: a message with no value has no release, so it switches instead.
        model.setMode(.hold, of: button)
        midi.processOSCForTesting(osc("/dash/hit", .int32(1)))
        XCTAssertEqual(value(on), 1)
        midi.processOSCForTesting(osc("/dash/hit", .int32(0)))
        XCTAssertEqual(value(on), 1, "as it was before")
        midi.processOSCForTesting(osc("/dash/hit"))
        XCTAssertEqual(value(on), 0)
        midi.processOSCForTesting(osc("/dash/hit"))
        XCTAssertEqual(value(on), 1)
    }

    private func osc(_ address: String, _ arguments: OSCArgument...) -> OSCInputMessage {
        OSCInputMessage(address: address, arguments: arguments, sender: "127.0.0.1:9000")
    }

    /// The Dashboard's mappings are stored under their own key and come back at launch.
    func testMappingsAreStored() throws {
        let knob = try control(add(.knob, [])), button = try control(add(.button, []))
        try map(knob.id, cc: 21)
        try map(button.id, note: 36)
        XCTAssertNotNil(UserDefaults.standard.object(forKey: "DashboardMappings"))
        let dashboard = MIDIMappingStore.forDeck(MIDIMappingStore.dashboardDeck)
        dashboard.reloadForTesting()
        XCTAssertEqual(Set(dashboard.mappings.keys), [.dashboard(knob.mappingTarget), .dashboard(button.mappingTarget)])
        XCTAssertEqual(dashboard.mappings(for: .dashboard(knob.mappingTarget)).map(\.noteOrCC), [21])
        // One input drives one thing: a deck's action takes the CC away.
        XCTAssertTrue(MIDIMappingStore.forDeck(1).setMapping(
            MIDIMap(action: .volume, channel: 0, noteOrCC: 21, isCC: true, deviceID: 0, deviceName: "All")))
        XCTAssertFalse(dashboard.hasMapping(for: .dashboard(knob.mappingTarget)))
        MIDIMappingStore.forDeck(1).mappings = [:]
    }

    // MARK: Editing

    func testEditsAreUndoneOneAtATime() throws {
        setChain([FXInstance(.blur)])
        model.setEditing(true)
        let id = try XCTUnwrap(model.add(.knob, at: (2, 1)))
        XCTAssertEqual(model.selection, [id])
        model.toggleLink(to: radius(), of: id)
        XCTAssertEqual(try control(id).links, [link(radius(), 0.01, 0.1)])
        model.move([id], by: 1, 0)
        model.move([id], by: -9, 0)
        XCTAssertEqual(place(id), .init(x: 3, y: 1), "where it cannot go, it stays")
        for step in 1...5 { model.setLink(radius(), of: id, to: 0.1 - Float(step) / 100, gesture: "drag") }
        model.endEdit()
        model.setLink(radius(), of: id, from: 0, gesture: "drag")
        model.endEdit()
        model.rename(id, to: "  Wash ")
        XCTAssertEqual(try control(id).title, "Wash")

        let undo = model.undoManager
        undo.undo()
        XCTAssertEqual(try control(id).title, "Radius", "named after its link")
        undo.undo()
        XCTAssertEqual(try control(id).links.first?.from, 0.01)
        XCTAssertEqual(try XCTUnwrap(control(id).links.first?.to), 0.05, accuracy: 1e-6)
        undo.undo()
        XCTAssertEqual(try control(id).links.first?.to, 0.1, "a drag is one edit")
        undo.undo()
        XCTAssertEqual(place(id), .init(x: 2, y: 1))
        undo.undo()
        XCTAssertEqual(try control(id).links, [])
        undo.undo()
        XCTAssertTrue(model.controls.isEmpty)
        XCTAssertFalse(undo.canUndo)
        for _ in 0..<6 { undo.redo() }
        XCTAssertFalse(undo.canRedo)
        XCTAssertEqual(try control(id).title, "Wash")
        XCTAssertEqual(place(id), .init(x: 3, y: 1))
        model.setEditing(false)
        XCTAssertFalse(undo.canUndo)
    }

    /// A deleted control's inputs are free, and come back with it unless something took them.
    func testUndoingADeleteBringsTheInputsBack() throws {
        model.setEditing(true)
        let a = try XCTUnwrap(model.add(.knob)), b = try XCTUnwrap(model.add(.knob))
        try map(a, cc: 21)
        try map(b, cc: 22)
        let maps = midi.store
        model.turn(a, to: 0.5)
        model.select([a, b])
        model.deleteSelection()
        XCTAssertTrue(model.controls.isEmpty)
        XCTAssertTrue(maps.mappings.isEmpty)
        MIDIMappingStore.forDeck(1).setMapping(
            MIDIMap(action: .volume, channel: 0, noteOrCC: 22, isCC: true, deviceID: 0, deviceName: "All"))
        model.undoManager.undo()
        XCTAssertEqual(model.selection, [a, b])
        XCTAssertEqual(try control(a).value, 0.5)
        XCTAssertEqual(maps.mappings.values.joined().map(\.noteOrCC), [21])
        model.undoManager.redo()
        XCTAssertTrue(maps.mappings.isEmpty)
    }

    /// A knob turned on the controller after an edit stays there when the edit is undone.
    func testUndoLeavesTurnedKnobsAlone() throws {
        model.setEditing(true)
        let id = try XCTUnwrap(model.add(.knob, at: (0, 0)))
        model.move([id], by: 2, 0)
        model.turn(id, to: 0.7)
        model.undoManager.undo()
        XCTAssertEqual(place(id), .init(x: 0, y: 0))
        XCTAssertEqual(try control(id).value, 0.7)
    }

    /// Undoing the drag of a link's end takes the effect back too, as the drag took it along.
    func testUndoingALinksEndMovesTheEffectBack() throws {
        setChain([FXInstance(.blur)])
        model.setEditing(true)
        let one = try XCTUnwrap(model.add(.knob, linking: radius())), undo = model.undoManager
        model.turn(one, to: 1)
        for end in [Float(0.08), 0.06] { model.setLink(radius(), of: one, to: end, gesture: "drag") }
        model.endEdit()
        XCTAssertEqual(value(radius()), 0.06)
        undo.undo()
        XCTAssertEqual(value(radius()), 0.1)
        XCTAssertEqual(model.shownValue(of: try control(one)), 1)
        undo.redo()
        XCTAssertEqual(value(radius()), 0.06)
        XCTAssertEqual(model.shownValue(of: try control(one)), 1)

        // Neither reversing a link nor making one moves anything, and undoing those does not either.
        engine.set(0.03, of: radius())
        model.reverseLink(radius(), of: one)
        undo.undo()
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.03, accuracy: 1e-6)
        model.toggleLink(to: target("blur", .mix), of: one)
        undo.undo()
        XCTAssertEqual(value(target("blur", .mix)), 1)
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.03, accuracy: 1e-6)
    }

    /// Linking moves nothing, so with a second link the effect may stand anywhere. Undoing a drag
    /// of that link's end takes it back there, not to where the link would put it.
    func testUndoingASecondLinksEndMovesTheEffectBack() throws {
        setChain([FXInstance(.blur)])
        model.setEditing(true)
        let mix = target("blur", .mix)
        let one = try XCTUnwrap(model.add(.knob, linking: radius())), undo = model.undoManager
        model.turn(one, to: 0.5)
        let blurred = try XCTUnwrap(value(radius()))
        model.toggleLink(to: mix, of: one)
        for end in [Float(0.8), 0.6] { model.setLink(mix, of: one, to: end, gesture: "drag") }
        model.endEdit()
        XCTAssertEqual(try XCTUnwrap(value(mix)), 0.3, accuracy: 1e-6)
        undo.undo()
        XCTAssertEqual(value(mix), 1)
        undo.redo()
        XCTAssertEqual(try XCTUnwrap(value(mix)), 0.3, accuracy: 1e-6)
        undo.undo()
        undo.undo()
        XCTAssertEqual(value(mix), 1)
        XCTAssertEqual(try control(one).links.map(\.target), [.effect(radius())])
        XCTAssertEqual(try XCTUnwrap(value(radius())), blurred, accuracy: 1e-6)

        // Turned since, the knob has moved it, and it goes where the link puts it.
        undo.redo()
        undo.redo()
        model.turn(one, to: 1)
        undo.undo()
        XCTAssertEqual(value(mix), 1)
        undo.redo()
        XCTAssertEqual(try XCTUnwrap(value(mix)), 0.6, accuracy: 1e-6)
        model.turn(one, to: 0.25)
        undo.undo()
        XCTAssertEqual(try XCTUnwrap(value(mix)), 0.25, accuracy: 1e-6)
    }

    /// A link's end is found by eye: the effect goes along, and the knob stays where it stands.
    func testALinksEndMovesTheEffectAlong() throws {
        setChain([FXInstance(.blur)])
        model.setEditing(true)
        let id = try XCTUnwrap(model.add(.knob, linking: radius()))
        XCTAssertEqual(value(radius()), 0.01, "linking moves nothing")
        model.turn(id, to: 1)
        model.setLink(radius(), of: id, to: 0.06)
        XCTAssertEqual(value(radius()), 0.06)
        XCTAssertEqual(model.shownValue(of: try control(id)), 1)
        model.reverseLink(radius(), of: id)
        XCTAssertEqual(value(radius()), 0.06)
        XCTAssertEqual(model.shownValue(of: try control(id)), 0)

        // A second link does not make it jump either.
        engine.set(0.03, of: radius())
        let shown = model.shownValue(of: try control(id))
        model.toggleLink(to: target("blur", .mix), of: id)
        XCTAssertEqual(model.shownValue(of: try control(id)), shown, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.03, accuracy: 1e-6)
        // A button's values are tried with a press.
        let button = try XCTUnwrap(model.add(.button, linking: radius()))
        model.setLink(radius(), of: button, to: 0.09)
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.03, accuracy: 1e-6)
    }

    func testAFaderIsLongAndAKnobSquare() throws {
        model.setEditing(true)
        let id = try XCTUnwrap(model.add(.fader, at: (0, 0)))
        XCTAssertEqual(place(id), .init(x: 0, y: 0, width: 1, height: 3))
        model.setKind(.knob, of: id)
        XCTAssertEqual(place(id), .init(x: 0, y: 0))
        let below = try XCTUnwrap(model.add(.knob, at: (0, 2)))
        model.setKind(.fader, of: id)
        XCTAssertEqual(place(id), .init(x: 0, y: 0, width: 1, height: 2), "as long as there is room")
        model.setKind(.button, of: below)
        XCTAssertEqual(try control(below).kind, .knob, "a button is another thing")
        XCTAssertEqual(try place(XCTUnwrap(model.add(.fader, at: (1, 1)))), .init(x: 1, y: 1, width: 1, height: 3))
        XCTAssertEqual(try place(XCTUnwrap(model.add(.knob, at: (2, 1)))), .init(x: 2, y: 1))
        XCTAssertNil(model.add(.fader, at: (2, 1)), "taken")
        XCTAssertEqual(try place(XCTUnwrap(model.add(.fader, at: (2, 0)))), .init(x: 2, y: 0), "one cell")
    }

    /// Edit mode and input mapping never run at once.
    func testEditingAndMappingEndEachOther() throws {
        model.setEditing(true)
        let id = try XCTUnwrap(model.add(.knob))
        XCTAssertEqual(model.linkingControl?.id, id)
        midi.toggleMappingMode()
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(model.selection, [])
        XCTAssertNil(model.linkingControl)
        model.setEditing(true)
        XCTAssertFalse(midi.isMappingMode)
        XCTAssertNil(MIDIViewModel.activeMappingDeck)
    }
}
