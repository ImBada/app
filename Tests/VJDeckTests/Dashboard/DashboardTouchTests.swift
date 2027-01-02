import AppKit
import XCTest

/// What the first values of an input tell about it (#336).
final class InputTouchTests: XCTestCase {
    /// Values 20 ms apart, and what they are once they tell. The second value is how many ms that took.
    private func read(_ values: [Double], isOSC: Bool = false) -> (InputTouch.Kind, Int) {
        var touch = InputTouch(values[0], isOSC: isOSC, at: 0)
        var time = 0
        for value in values.dropFirst() {
            if touch.isClear(at: UInt64(time) * 1_000_000) { return (touch.kind, time) }
            time += 20
            touch.add(value, at: UInt64(time) * 1_000_000)
        }
        while !touch.isClear(at: UInt64(time) * 1_000_000) { time += 10 }
        return (touch.kind, time)
    }

    private func check(_ values: [Double], isOSC: Bool = false, is kind: InputTouch.Kind, after time: Int, line: UInt = #line) {
        let result = read(values, isOSC: isOSC)
        XCTAssertEqual(result.0, kind, line: line)
        XCTAssertEqual(result.1, time, line: line)
    }

    func testPads() {
        check([127, 0], is: .button, after: 20)
        check([127], is: .button, after: 1000)
        // One that stays on until it is pressed again.
        check([0], is: .button, after: 300)
        check([0, 0, 0], is: .button, after: 300)
        check([1, 0], isOSC: true, is: .button, after: 20)
        check([1], isOSC: true, is: .button, after: 1000)
    }

    func testKnobsAndFaders() {
        check([40, 41, 43], is: .continuous, after: 300)
        check([40], is: .continuous, after: 300)
        check([0, 1, 2, 3], is: .continuous, after: 300)
        check([125, 126, 127], is: .continuous, after: 300)
        check([62, 63, 64, 65, 66], is: .continuous, after: 300)
        // The coarse half of a 14-bit knob comes again with each fine one.
        check([80, 80, 80, 81], is: .continuous, after: 300)
        check([0.2, 0.21, 0.22], isOSC: true, is: .continuous, after: 300)
        check([1, 0.98], isOSC: true, is: .continuous, after: 300)
    }

    func testEncoders() {
        check([1, 1, 2, 1], is: .steps(.twosComplement), after: 300)
        check([127, 127, 126], is: .steps(.twosComplement), after: 300)
        check([65, 65, 66], is: .steps(.binaryOffset), after: 300)
        check([63, 63], is: .steps(.binaryOffset), after: 300)
        check([1, 1, 65, 65], is: .steps(.signedBit), after: 300)
    }
}

/// Controls made by touching a controller while editing (#336).
@MainActor
final class DashboardTouchTests: DashboardTestCase {
    /// When the next message arrives. Messages carry their own times, so nothing here waits for them.
    private var time: UInt64 = 0

    override func setUp() async throws {
        try await super.setUp()
        model.setEditing(true)
    }

    private func wait(at x: Int, _ y: Int, upTo end: Int = 8) {
        model.startWaiting(at: (x, y), upTo: end)
        time = DispatchTime.now().uptimeNanoseconds
    }

    private func pass(_ milliseconds: Int) { time += UInt64(milliseconds) * 1_000_000 }

    /// To every handler there is, as the MIDI service does.
    private func send(_ status: UInt8, _ number: UInt8, _ value: UInt8) {
        let message = MIDIMessageWithSource(status: status, data1: number, data2: value, sourceID: 42, sourceName: "Test",
                                            receivedAtNanoseconds: time)
        for handler in dashboards.handlers + [engine.midi] { handler.processMIDIForTesting(message) }
    }

    private func send(_ address: String, _ values: Float..., startedAt: UInt64? = nil) {
        let message = OSCInputMessage(address: address, arguments: values.map(OSCArgument.float32), sender: "127.0.0.1:9000",
                                      receivedAtNanoseconds: time, streamStartedAtNanoseconds: startedAt)
        for handler in dashboards.handlers + [engine.midi] { handler.processOSCForTesting(message) }
    }

    /// Turns a knob or fader for a third of a second.
    private func turn(_ number: UInt8, from value: UInt8 = 40) {
        for step in 0...16 {
            send(0xB0, number, value + UInt8(step))
            pass(20)
        }
        pass(400)
    }

    private func turnEncoder(_ number: UInt8, _ value: UInt8) {
        for _ in 0...16 {
            send(0xB0, number, value)
            pass(20)
        }
        pass(400)
    }

    private func hit(_ number: UInt8) {
        send(0x90, number, 100)
        pass(80)
        send(0x80, number, 0)
        pass(120)
    }

    private var places: [DashboardPlace] { profile.controls.map(\.place) }
    private var inputs: [String] {
        profile.controls.map { control in
            midi.store.mappings(for: .dashboard(control.mappingTarget)).map(\.shortInput).joined(separator: " / ")
        }
    }

    /// The issue's own case.
    func testEightKnobsAndEightPads() throws {
        wait(at: 0, 0)
        for number in 21...28 { turn(UInt8(number)) }
        for number in 36...43 { hit(UInt8(number)) }
        XCTAssertEqual(profile.controls.map(\.kind), Array(repeating: .knob, count: 8) + Array(repeating: .button, count: 8))
        XCTAssertEqual(places, (0..<16).map { DashboardPlace(x: $0 % 8, y: $0 / 8) })
        XCTAssertEqual(inputs, (21...28).map { "CC \($0)" } + (36...43).map { "Note \($0)" })
        XCTAssertEqual(model.waiting?.cell, DashboardPlace(x: 0, y: 2))
        XCTAssertEqual(model.title(of: profile.controls[0]), "CC 21 (G1, Ch1)", "eight knobs called Knob would look the same")

        let knob = profile.controls[1], pad = profile.controls[8]
        setChain([FXInstance(.blur, enabled: false)])
        profile.set(profile.controls.map { control in
            var control = control
            if control.id == knob.id { control.links = [DashboardLink(target: radius(), from: 0, to: 0.1)] }
            if control.id == pad.id { control.links = [DashboardLink(target: target("blur", .on), from: 0, to: 1)] }
            return control
        })
        XCTAssertEqual(try control(knob.id).value, 0, "it turns nothing yet")
        model.setEditing(false)
        send(0xB0, 22, 127)
        hit(36)
        XCTAssertEqual(value(radius()), 0.1)
        XCTAssertEqual(value(target("blur", .on)), 1)
    }

    func testOneKnobMakesOneControl() throws {
        wait(at: 0, 0)
        for _ in 0..<3 { turn(21) }
        hit(36)
        hit(36)
        XCTAssertEqual(inputs, ["CC 21", "Note 36"])
        XCTAssertEqual(model.selection, [profile.controls[1].id])
        turn(21)
        XCTAssertEqual(model.selection, [profile.controls[0].id], "touched again, it is the one selected")
        XCTAssertEqual(model.waiting?.cell, DashboardPlace(x: 2, y: 0))
        XCTAssertEqual(profile.controls.count, 2)
    }

    /// Hands go from one to the next without a pause, and pads on a CC may stay down.
    func testTouchesInQuickSuccession() throws {
        wait(at: 0, 0)
        for step in 0..<4 {
            send(0xB0, 21, UInt8(40 + step))
            pass(10)
        }
        pass(110)
        send(0xB0, 22, 10)
        pass(150)
        send(0xB0, 50, 127)
        pass(150)
        send(0xB0, 51, 127)
        send(0xB0, 50, 0)
        pass(20)
        send(0xB0, 51, 0)
        XCTAssertEqual(inputs, ["CC 21", "CC 22", "CC 50", "CC 51"])
        XCTAssertEqual(profile.controls.map(\.kind), [.knob, .knob, .button, .button])
    }

    /// A pad that is down for long does nothing as it comes up, then or after the waiting.
    func testAHeldPad() async throws {
        wait(at: 0, 0)
        send(0xB0, 50, 127)
        pass(150)
        hit(36)
        model.select([])
        send(0xB0, 50, 0)
        pass(400)
        hit(37)
        XCTAssertEqual(inputs, ["CC 50", "Note 36", "Note 37"], "coming up is no touch")
        send(0x90, 60, 100)
        model.stopWaiting()
        let pad = try XCTUnwrap(profile.controls.last)
        send(0x80, 60, 0)
        XCTAssertFalse(model.isOn(pad))
        send(0x90, 60, 100)
        XCTAssertTrue(model.isOn(pad))
        send(0x80, 60, 0)
    }

    /// What looked like a pad, or is none, works again as soon as nothing waits.
    func testNoInputStaysSilent() throws {
        setChain([FXInstance(.blur)])
        XCTAssertTrue(engine.midi.store.setMapping(MIDIMap(
            target: .effect(radius()), channel: 0, noteOrCC: 1, isCC: true, deviceID: 0, deviceName: "All")))
        let encoder = add(.knob, [], at: .init(x: 0, y: 0))
        try map(encoder, cc: 16, relative: .twosComplement)
        profile.setValue(0.5, of: encoder)
        wait(at: 1, 0)
        // A fader pushed the last bit up, and an encoder turned one notch.
        send(0xB0, 1, 127)
        pass(1200)
        send(0xB0, 16, 127)
        pass(1200)
        hit(36)
        XCTAssertEqual(inputs, ["CC 16", "Note 36"])
        send(0xB0, 16, 127)
        pass(1200)
        // An encoder that was taken for a pad is one with more notches, once that is undone.
        send(0xB0, 17, 127)
        pass(1200)
        send(0x90, 37, 100)
        XCTAssertEqual(profile.controls.map(\.kind), [.knob, .button, .button, .button])
        model.undoManager.undo()
        model.undoManager.undo()
        turnEncoder(17, 127)
        XCTAssertEqual(profile.controls.map(\.kind), [.knob, .button, .knob])
        model.stopWaiting()
        let bounds = try XCTUnwrap(DashboardTarget.effect(radius()).bounds)
        send(0xB0, 1, 64)
        XCTAssertEqual(try XCTUnwrap(value(radius())), bounds.lowerBound + (bounds.upperBound - bounds.lowerBound) * 64 / 127, accuracy: 1e-5)
        send(0xB0, 16, 127)
        XCTAssertEqual(try control(encoder).value, 0.5 - 1 / 127, accuracy: 1e-5)
    }

    /// A stream that was there before is not the next touch, so it ends none.
    func testAStreamDoesNotCutATouchShort() {
        wait(at: 0, 0)
        let before = time - 1_000_000
        for step in 0..<24 {
            if step % 8 == 0 { send(0xB0, 16, 1) }
            pass(20)
            send("/accel", Float(step) / 24, startedAt: before)
        }
        XCTAssertEqual(profile.controls.map(\.kind), [.knob])
        XCTAssertEqual(midi.store.sortedMappings.map(\.relativeMode), [.twosComplement])
    }

    /// A value that comes alone is read after a while, by the clock.
    func testASingleValueIsEnough() async throws {
        wait(at: 0, 0)
        send(0xB0, 21, 40)
        XCTAssertTrue(profile.controls.isEmpty)
        let end = Date().addingTimeInterval(5)
        while profile.controls.isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(inputs, ["CC 21"])
    }

    /// The coarse half comes again with each fine value: at an end or in the middle, where many of
    /// them rest, it looks like a pad or an encoder.
    func testFourteenBitFaders() {
        for (number, start) in [(1, 0), (2, 1000), (3, 64 * 128 - 200), (4, 16383), (5, 127 * 128 - 100)] {
            for isFineFirst in [false, true] {
                model.setEditing(false)
                profile.set([])
                midi.store.mappings = [:]
                model.setEditing(true)
                wait(at: 0, 0)
                for step in 0..<80 {
                    let value = start + (start > 8000 ? -step * 8 : step * 8)
                    let halves = [(number, value >> 7), (number + 32, value & 127)]
                    for (number, value) in isFineFirst ? halves.reversed() : halves {
                        send(0xB0, UInt8(number), UInt8(value))
                        pass(1)
                    }
                    pass(3)
                }
                // Then one that sends only its fine values where the coarse one stays.
                pass(600)
                for value in 0..<40 {
                    send(0xB0, UInt8(number + 32), UInt8(value))
                    pass(10)
                }
                let name = "from \(start), \(isFineFirst ? "fine" : "coarse") first"
                XCTAssertEqual(inputs, ["CC \(number)"], name)
                XCTAssertEqual(profile.controls.map(\.kind), [.knob], name)
                XCTAssertNil(midi.store.sortedMappings.first?.relativeMode, name)
            }
        }
        // Two knobs whose numbers are 32 apart, one after the other, are two.
        turn(10)
        turn(42)
        XCTAssertEqual(inputs.suffix(2), ["CC 10", "CC 42"])
    }

    func testEncodersAreMappedByTheirSteps() throws {
        wait(at: 0, 0)
        turnEncoder(16, 1)
        turnEncoder(17, 65)
        turn(18)
        let modes = profile.controls.map { midi.store.mappings(for: .dashboard($0.mappingTarget)).first?.relativeMode }
        XCTAssertEqual(modes, [.twosComplement, .binaryOffset, nil])
        model.setEditing(false)
        send(0xB0, 16, 5)
        XCTAssertEqual(try control(profile.controls[0].id).value, 5 / 127, accuracy: 1e-5)
    }

    func testFadersAreHighAndTheNextRowGoesBelowThem() {
        add(.knob, [], at: .init(x: 3, y: 2))
        wait(at: 1, 1, upTo: 4)
        model.setTouchedKind(.fader)
        turn(1)
        turn(2)
        turn(3)
        hit(36)
        XCTAssertEqual(places.dropFirst(), [.init(x: 1, y: 1, height: 3), .init(x: 2, y: 1, height: 3), .init(x: 3, y: 1), .init(x: 3, y: 3)],
                       "one where there is no more room")
        XCTAssertEqual(profile.controls.map(\.kind), [.knob, .fader, .fader, .fader, .button])
        XCTAssertEqual(model.waiting?.cell, .init(x: 1, y: 4), "from the column where it began")
    }

    /// A moved input goes back with one undo, and comes again with one redo.
    func testAnInputThatADeckUsesMovesWhenTold() throws {
        let deck = MIDIMappingStore.forDeck(1), volume = MappingTarget.action(.volume)
        deck.setMapping(MIDIMap(target: volume, channel: 0, noteOrCC: 1, isCC: true, deviceID: 0, deviceName: "All"))
        wait(at: 0, 0)
        turn(1)
        XCTAssertTrue(profile.controls.isEmpty)
        XCTAssertEqual(model.waiting?.taken?.text, "CC 1: Deck 1 · Volume uses it")
        XCTAssertTrue(deck.hasMapping(for: volume))
        turn(2)
        XCTAssertNil(model.waiting?.taken, "another one takes its place")
        XCTAssertEqual(inputs, ["CC 2"])

        turn(1)
        model.moveInputHere()
        XCTAssertEqual(inputs, ["CC 2", "CC 1"])
        XCTAssertFalse(deck.hasMapping(for: volume))
        XCTAssertNil(model.waiting?.taken)
        model.undoManager.undo()
        XCTAssertEqual(inputs, ["CC 2"])
        XCTAssertEqual(deck.mappings(for: volume).map(\.noteOrCC), [1])
        model.undoManager.redo()
        XCTAssertEqual(inputs, ["CC 2", "CC 1"])
        XCTAssertFalse(deck.hasMapping(for: volume))

        // The fader has got another one meanwhile, which it keeps.
        deck.setMapping(MIDIMap(target: volume, channel: 0, noteOrCC: 9, isCC: true, deviceID: 0, deviceName: "All"))
        model.undoManager.undo()
        XCTAssertEqual(deck.mappings(for: volume).map(\.noteOrCC), [9])
    }

    /// The deck plays and lit its pad. The new control does nothing yet. Undone, the pad is the deck's again.
    func testAPadThatMovesHereGoesOut() async throws {
        let deck = MIDIViewModel(deck: 1, liveInputsEnabled: false)
        deck.onAction = { _ in }
        deck.onFeedbackSyncRequested = { [weak deck] in deck?.updateFeedback(action: .playPause, isOn: true) }
        app.add(deck)
        deck.store.setMapping(MIDIMap(target: .action(.playPause), channel: 0, noteOrCC: 36, isCC: false, deviceID: 0, deviceName: "All"))
        var sent: [[UInt8]] = []
        for handler in [midi!, deck] { handler.feedbackSenderForTesting = { sent.append([$0.data1, $0.data2]); return true } }
        deck.requestFeedbackSync()
        XCTAssertEqual(sent, [[36, 127]])
        wait(at: 0, 0)
        // Also into a profile that is off: the input is taken all the same.
        for isOn in [true, false] {
            model.setOn(isOn)
            time = DispatchTime.now().uptimeNanoseconds
            hit(36)
            await nextTurn()
            XCTAssertEqual(sent.last, [36, 127])
            model.moveInputHere()
            await nextTurn()
            XCTAssertEqual(sent.last, [36, 0], "\(isOn)")
            model.undoManager.undo()
            await nextTurn()
            XCTAssertEqual(sent.last, [36, 127], "\(isOn)")
        }
    }

    func testAnotherProfilesInputIsUsedTogether() throws {
        let other = dashboards.model(dashboards.add())
        other.setEditing(true)
        other.startWaiting(at: (0, 0), upTo: 8)
        time = DispatchTime.now().uptimeNanoseconds
        turn(21)
        XCTAssertEqual(other.controls.count, 1)
        XCTAssertFalse(model.isEditing)
        // Editing goes over to the other window, waiting or not.
        model.setEditing(true)
        XCTAssertTrue(model.isEditing)
        XCTAssertNil(other.waiting)
        wait(at: 0, 0)
        turn(21)
        XCTAssertEqual(inputs, ["CC 21"])
        XCTAssertEqual(other.controls.count, 1)
        XCTAssertEqual(other.midi.store.sortedMappings.count, 1)
    }

    func testUndoTakesTheControlAndItsInputAndWaitsThereAgain() throws {
        wait(at: 0, 0)
        turn(21)
        turn(22)
        model.undoManager.undo()
        XCTAssertEqual(inputs, ["CC 21"])
        XCTAssertEqual(midi.store.sortedMappings.count, 1)
        XCTAssertEqual(model.waiting?.cell, .init(x: 1, y: 0))
        hit(36)
        XCTAssertEqual(inputs, ["CC 21", "Note 36"])
        XCTAssertEqual(places, [.init(x: 0, y: 0), .init(x: 1, y: 0)])
        model.undoManager.undo()
        model.undoManager.undo()
        XCTAssertEqual(model.waiting?.cell, .init(x: 0, y: 0))
        XCTAssertTrue(midi.store.sortedMappings.isEmpty)
        model.undoManager.redo()
        XCTAssertEqual(inputs, ["CC 21"])
        XCTAssertEqual(model.waiting?.cell, .init(x: 1, y: 0))
        // Without waiting, undo starts none.
        model.stopWaiting()
        model.undoManager.undo()
        XCTAssertNil(model.waiting)
    }

    func testNothingElseMovesMeanwhile() throws {
        setChain([FXInstance(.blur)])
        engine.set(0.02, of: radius())
        let knob = add(.knob, [])
        try map(knob, cc: 30)
        var map = MIDIMap(target: .effect(radius()), channel: 0, noteOrCC: 31, isCC: true, deviceID: 0, deviceName: "All")
        map.switchMode = .toggle
        XCTAssertTrue(engine.midi.store.setMapping(map))
        wait(at: 1, 0)
        turn(30)
        turn(31)
        XCTAssertEqual(try control(knob).value, 0)
        XCTAssertEqual(try XCTUnwrap(value(radius())), 0.02, accuracy: 1e-6)
        XCTAssertEqual(model.waiting?.taken?.text, "CC 31: Deck 1 · Blur · Radius uses it")
        model.stopWaiting()
        send(0xB0, 30, 127)
        send(0xB0, 31, 0)
        XCTAssertEqual(try control(knob).value, 1)
        XCTAssertEqual(value(radius()), 0)
    }

    func testOSC() throws {
        wait(at: 0, 0)
        let before = time - 1_000_000
        // It was sending before the cell was pressed.
        for step in 0...20 {
            send("/accel", Float(step) / 20, startedAt: before)
            pass(20)
        }
        XCTAssertTrue(profile.controls.isEmpty)
        let fader = time
        for step in 0...20 {
            send("/1/fader1", Float(step) / 40, startedAt: fader)
            pass(20)
        }
        pass(400)
        send("/1/push1", 1)
        pass(60)
        send("/1/push1", 0)
        pass(200)
        send("/1/tap")
        XCTAssertEqual(profile.controls.map(\.kind), [.knob, .button, .button])
        XCTAssertEqual(inputs, ["/fader1", "/push1", "/tap"])
        model.setEditing(false)
        pass(400)
        send("/1/fader1", 0.75)
        XCTAssertEqual(try control(profile.controls[0].id).value, 0.75)
    }

    func testOtherWindowsAndTheEndOfEditingStopIt() throws {
        wait(at: 0, 0)
        let deck = MIDIViewModel(deck: 2, liveInputsEnabled: false)
        deck.toggleMappingMode()
        XCTAssertNil(model.waiting, "one window learns inputs at a time")
        XCTAssertTrue(model.isEditing)
        XCTAssertTrue(MIDIViewModel.activeMappingDeck == 2)
        deck.cancelMapping()
        hit(36)
        XCTAssertTrue(profile.controls.isEmpty)

        wait(at: 0, 0)
        MIDIMappingStore.stopWaitingForInput()
        XCTAssertNil(model.waiting)
        wait(at: 0, 0)
        model.setEditing(false)
        XCTAssertNil(model.waiting)
        XCTAssertFalse(MIDIMappingStore.isWaitingForMappingInput(onDeck: midi.store.deck))
        hit(36)
        XCTAssertTrue(profile.controls.isEmpty)

        model.setEditing(true)
        wait(at: 0, 0)
        midi.toggleMappingMode()
        XCTAssertNil(model.waiting)
        XCTAssertFalse(model.isEditing)
        XCTAssertEqual(MIDIViewModel.activeMappingDeck, midi.store.deck, "mapping mode has the inputs now")
        midi.cancelMapping()
    }

    func testTheCellMovesOnFromUnderAnotherControl() throws {
        let knob = add(.knob, [], at: .init(x: 5, y: 5))
        wait(at: 0, 0, upTo: 1)
        model.move([knob], by: -5, -5)
        XCTAssertEqual(model.waiting?.cell, .init(x: 0, y: 1))
        // At the end of the grid nothing is left to wait for.
        let last = [DashboardControl].gridLimit - 1
        wait(at: last, last, upTo: last + 1)
        hit(36)
        XCTAssertEqual(places.last, .init(x: last, y: last))
        XCTAssertNil(model.waiting)
        XCTAssertFalse(midi.store.isWaitingForTouch)
    }
}
