import AppKit
import XCTest

/// The Dashboard's profiles: their file, their inputs and their windows (#334).
@MainActor
final class DashboardProfileTests: DashboardTestCase {
    private var windows: DashboardWindows!
    private let first = MIDIMappingStore.dashboardDeck

    override func setUp() async throws {
        try await super.setUp()
        removeWindowKeys()
        windows = DashboardWindows(dashboards: dashboards)
    }

    override func tearDown() async throws {
        for id in windows.open { windows.controller(id).window?.close() }
        windows = nil
        // A save still to come would write after the keys are gone.
        RunLoop.main.run(until: Date().addingTimeInterval(WindowStateRecorder.settleDelay + 0.1))
        AppTermination.hasBegun = false
        removeWindowKeys()
        try await super.tearDown()
    }

    private func removeWindowKeys() {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("dashboard") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: Layouts

    func testALayoutReplacesEveryProfile() throws {
        let kept = try knob(in: first, cc: 20)
        let second = dashboards.add()
        dashboards.rename(second, to: "Mixer")
        let fader = try knob(in: second, cc: 21)
        store.profile(second)?.setValue(0.4, of: fader)
        dashboards.model(second).setOn(false)
        windows.show(first)
        let saved = try JSONDecoder().decode([LayoutState.Dashboard].self, from: JSONEncoder().encode(store.layoutState))
        let mappings = MIDIMappingStore.allMappings()

        // One changes, one goes, one is new.
        store.profile(first)?.set([])
        dashboards.rename(first, to: "Changed")
        windows.delete(second)
        let third = dashboards.add()
        windows.show(third)
        let sameModel = dashboards.model(first)

        windows.restore(saved)
        MIDIMappingStore.replaceAllMappings(with: mappings, hasControl: { self.store.control($0) != nil }, hasPreset: { _ in true })
        XCTAssertEqual(store.profiles.map(\.id), [first, second])
        XCTAssertEqual(store.profiles.map(\.name), [DashboardProfile.firstName, "Mixer"])
        XCTAssertEqual(store.layoutState, saved)
        XCTAssertNotNil(store.profile(first)?.control(kept))
        XCTAssertEqual(store.profile(second)?.control(fader)?.value, 0.4)
        XCTAssertEqual([ccs(first), ccs(second)], [[20], [21]])
        XCTAssertFalse(dashboards.model(second).midi.store.isOn)
        XCTAssertTrue(dashboards.model(first) === sameModel, "Its window goes on")
        XCTAssertEqual(windows.open, [first], "The window of a profile the layout lacks closes")
        XCTAssertGreaterThan(dashboards.add(), third, "No number is used again")
        XCTAssertEqual(reopened().profiles.prefix(2).map(\.name), [DashboardProfile.firstName, "Mixer"])
    }

    // MARK: Helpers

    private func write(_ json: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    private func reopened() -> DashboardStore {
        store.flush()
        return DashboardStore(url: url, delay: 60)
    }

    /// Ends this run and starts the next, with the windows that were open.
    private func relaunch() {
        AppTermination.hasBegun = true
        windows.saveState()
        for id in windows.open { windows.controller(id).window?.close() }
        AppTermination.hasBegun = false
        store = reopened()
        for number in MIDIMappingStore.shared.keys where MIDIMappingStore.isDashboard(number) {
            MIDIMappingStore.forDeck(number).reloadForTesting()
        }
        makeDashboards()
        windows = DashboardWindows(dashboards: dashboards)
        windows.restore()
    }

    /// Adds a knob to a profile, on a CC.
    @discardableResult
    private func knob(in id: Int, cc number: UInt8, _ links: [DashboardLink] = []) throws -> UUID {
        let profile = try XCTUnwrap(store.profile(id))
        var control = DashboardControl(kind: .knob, place: profile.controls.firstFree(columns: 8))
        control.links = links
        profile.set(profile.controls + [control])
        XCTAssertTrue(MIDIMappingStore.forDeck(id).setMapping(input(control, number)))
        return control.id
    }

    private func input(_ control: DashboardControl, _ number: UInt8) -> MIDIMap {
        MIDIMap(target: .dashboard(control.mappingTarget), channel: 0, noteOrCC: number, isCC: true, deviceID: 0, deviceName: "All")
    }

    private func volume(_ number: UInt8) -> MIDIMap {
        MIDIMap(action: .volume, channel: 0, noteOrCC: number, isCC: true, deviceID: 0, deviceName: "All")
    }

    /// To every profile's handler, as `MIDIService` sends it.
    private func send(_ number: UInt8, _ value: UInt8) {
        for id in store.profiles.map(\.id) {
            dashboards.model(id).midi.processMIDIForTesting(
                MIDIMessageWithSource(status: 0xB0, data1: number, data2: value, sourceID: 42, sourceName: "Test"))
        }
    }

    private func ccs(_ id: Int) -> [UInt8] { MIDIMappingStore.forDeck(id).sortedMappings.map(\.noteOrCC).sorted() }

    private func menuItem(_ title: String, in id: Int) throws -> NSMenuItem {
        try XCTUnwrap(windows.makeMenu(for: id).item(withTitle: title), title)
    }

    private func choose(_ title: String, in id: Int) throws {
        let item = try menuItem(title, in: id)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    private func window(_ id: Int) throws -> NSWindow { try XCTUnwrap(windows.controller(id).openWindow) }

    private func corner(_ window: NSWindow) -> NSPoint { NSPoint(x: window.frame.minX, y: window.frame.maxY) }

    // MARK: File

    /// Before profiles there was one Dashboard: its controls and inputs go on in the first profile.
    func testTheDashboardFromBeforeBecomesTheFirstProfile() throws {
        let knob = DashboardControl(kind: .knob, place: DashboardPlace(x: 3, y: 1))
        UserDefaults.standard.set(try JSONEncoder().encode([input(knob, 21)]), forKey: "DashboardMappings")
        MIDIMappingStore.forDeck(first).reloadForTesting()
        try write("""
        {"formatVersion": 1, "controls": [
          {"id": "\(knob.id.uuidString)", "kind": "knob", "x": 3, "y": 1, "width": 1, "height": 1, "name": "Wash", "links": []},
          {"kind": "xy", "spring": true}]}
        """)
        store = DashboardStore(url: url, delay: 60)
        makeDashboards()
        XCTAssertEqual(store.profiles.map(\.id), [11])
        XCTAssertEqual(store.profiles.map(\.title), ["Dashboard"])
        XCTAssertEqual(profile.controls.map(\.title), ["Wash"])
        cc(21, 127)
        XCTAssertEqual(try control(knob.id).value, 1)

        XCTAssertEqual(store.add(named: "Dashboard").title, "Dashboard 2")
        store.flush()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(json["formatVersion"] as? Int, 2)
        let profiles = try XCTUnwrap(json["profiles"] as? [[String: Any]])
        XCTAssertEqual(profiles.map { $0["id"] as? Int }, [11, 201])
        XCTAssertEqual((profiles[0]["controls"] as? [[String: Any]])?.last as? NSDictionary, ["kind": "xy", "spring": true])
    }

    func testProfilesKeepTheirNamesAndOrderAndNoNumberComesTwice() throws {
        store.rename(first, to: " Main ")
        let a = store.add(named: "Mixer", controls: [DashboardControl(kind: .fader, place: DashboardPlace(x: 0, y: 0))])
        let b = store.add(named: "Encore")
        XCTAssertEqual([a.id, b.id], [201, 202])
        store.remove(b.id)
        var next = reopened()
        XCTAssertEqual(next.profiles.map(\.name), ["Main", "Mixer"])
        XCTAssertEqual(next.profiles.map(\.title), ["Dashboard · Main", "Dashboard · Mixer"])
        XCTAssertEqual(next.profiles[1].controls, a.controls)
        XCTAssertEqual(next.control(a.controls[0].id), a.controls[0], "in any of them")
        XCTAssertEqual(next.add(named: "mixer").id, 203)
        XCTAssertEqual(next.profiles.map(\.name), ["Main", "Mixer", "mixer 2"])

        // Also with all of them gone.
        for id in [first, 201, 203] { next.remove(id) }
        next.flush()
        next = DashboardStore(url: url)
        XCTAssertEqual(next.profiles.map(\.id), [])
        XCTAssertEqual(next.add(named: "Main").id, 204)
    }

    func testAProfileNeedsANameOfItsOwn() {
        let other = store.add(named: "Mixer")
        XCTAssertEqual(store.problem(with: "  "), .empty)
        XCTAssertEqual(store.problem(with: " MIXER"), .taken("Mixer"))
        XCTAssertNil(store.problem(with: "MIXER", renaming: other.id))
        store.rename(first, to: "mixer")
        XCTAssertEqual(profile.name, "Dashboard")
    }

    /// Such as a later build's. One with a deck's number would take that deck's inputs.
    func testAProfileThisBuildCannotReadStaysInTheFile() throws {
        try write("""
        {"formatVersion": 3, "nextID": 230, "profiles": [
          {"id": 220, "name": "Mixer", "controls": []}, {"id": 221, "title": "Later"}, {"id": 2, "name": "Deck", "controls": []},
          {"id": 220, "name": "Again", "controls": []}]}
        """)
        store = DashboardStore(url: url, delay: 60)
        XCTAssertEqual(store.profiles.map(\.name), ["Mixer"])
        XCTAssertEqual(store.add(named: "New").id, 230)
        store.flush()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual((json["profiles"] as? [[String: Any]])?.map { $0["id"] as? Int }, [220, 230, 221, 2, 220])
    }

    // MARK: Inputs

    /// The same knob does one thing in one profile and another in the next. With anything else an
    /// input still has one target.
    func testProfilesShareInputsWithEachOtherOnly() throws {
        let other = dashboards.add()
        try knob(in: first, cc: 21)
        try knob(in: other, cc: 21)
        try knob(in: other, cc: 22)
        XCTAssertEqual([ccs(first), ccs(other)], [[21], [21, 22]])
        try knob(in: other, cc: 22)
        XCTAssertEqual(ccs(other), [21, 22], "one each in a profile")

        let deck = MIDIMappingStore.forDeck(1)
        XCTAssertFalse(MIDIMappingStore.forDeck(first).isInputFree(input(DashboardControl(kind: .knob, place: .init(x: 0, y: 0)), 21)))
        XCTAssertTrue(MIDIMappingStore.forDeck(first).isInputFree(input(DashboardControl(kind: .knob, place: .init(x: 0, y: 0)), 22)))
        XCTAssertFalse(deck.isInputFree(volume(22)))
        deck.setMapping(volume(21))
        XCTAssertEqual([ccs(first), ccs(other)], [[], [22]], "a deck takes it from both")
        try knob(in: first, cc: 21)
        XCTAssertEqual([ccs(1), ccs(first), ccs(other)], [[], [21], [22]], "and gives it to one")

        // An effect too.
        let effects = MIDIMappingStore.effects
        effects.setMapping(MIDIMap(target: .effect(radius()), channel: 0, noteOrCC: 22, isCC: true, deviceID: 0, deviceName: "All"))
        XCTAssertEqual([ccs(effects.deck), ccs(other)], [[22], []])
    }

    /// Mappings that came to be in two places are sorted out at launch: decks, the Dashboard, effects.
    func testSharedInputsStayAtLaunch() throws {
        let other = dashboards.add()
        func stored(_ id: Int, _ maps: [MIDIMap], _ key: String) throws {
            UserDefaults.standard.set(try JSONEncoder().encode(maps), forKey: key)
            MIDIMappingStore.forDeck(id).reloadForTesting()
        }
        let knobs = (0..<4).map { DashboardControl(kind: .knob, place: DashboardPlace(x: $0, y: 0)) }
        try stored(first, [input(knobs[0], 21), input(knobs[1], 23)], "DashboardMappings")
        try stored(other, [input(knobs[2], 21), input(knobs[3], 22)], "DashboardMappings_201")
        try stored(1, [volume(23)], "MIDIMappings_deck1")
        try stored(MIDIMappingStore.effectsDeck, [22, 24].map {
            MIDIMap(target: .effect(target("blur", $0 == 22 ? .mix : .on)), channel: 0, noteOrCC: $0, isCC: true, deviceID: 0, deviceName: "All")
        }, MIDIMappingStore.effectStorageKey)
        MIDIMappingStore.addDashboards([])
        XCTAssertEqual([ccs(1), ccs(first), ccs(other), ccs(MIDIMappingStore.effectsDeck)], [[23], [21], [21, 22], [24]])
    }

    /// Whether or not they have a window, until they are deleted.
    func testEveryProfileFollowsItsInputs() throws {
        setChain([FXInstance(.blur)])
        let other = dashboards.add()
        let a = try knob(in: first, cc: 21), b = try knob(in: other, cc: 21, [DashboardLink(target: radius(), from: 0, to: 0.1)])
        func values() -> [Float?] { [store.control(a)?.value, store.control(b)?.value] }

        send(21, 127)
        XCTAssertEqual(values(), [1, 1], "without a window")
        XCTAssertEqual(value(radius()), 0.1)
        windows.show(first)
        send(21, 0)
        XCTAssertEqual(values(), [0, 0], "with that of the other")
        windows.choose(other, in: first)
        send(21, 127)
        XCTAssertEqual(values(), [1, 1])
        try window(other).close()
        send(21, 0)
        XCTAssertEqual(values(), [0, 0])
        relaunch()
        XCTAssertEqual(windows.open, [])
        send(21, 127)
        XCTAssertEqual(values(), [1, 1], "from launch")

        let deleted = dashboards.model(other).midi
        dashboards.delete(other)
        send(21, 0)
        deleted.processMIDIForTesting(MIDIMessageWithSource(status: 0xB0, data1: 21, data2: 0, sourceID: 42, sourceName: "Test"))
        XCTAssertEqual(values(), [0, nil])
        XCTAssertEqual(value(radius()), 0.1)
    }

    /// OSC and keys too. An address of a deleted one is free for the effects again.
    func testOSCAndKeysWorkWithoutAWindow() throws {
        let other = dashboards.add()
        var button = DashboardControl(kind: .button, place: DashboardPlace(x: 0, y: 0))
        button.mode = .hold
        store.profile(other)?.set([button])
        let maps = MIDIMappingStore.forDeck(other)
        maps.setMapping(MIDIMap(target: .dashboard(button.mappingTarget), oscAddress: "/deck1/fx/blur/on"))
        maps.setMapping(MIDIMap(target: .dashboard(button.mappingTarget), keyboardInput: KeyboardInput(keyCode: 11, characters: "b", modifiers: 0)))
        let model = dashboards.model(other)
        func osc(_ value: Int32) { model.midi.processOSCForTesting(OSCInputMessage(address: "/deck1/fx/blur/on", arguments: [.int32(value)], sender: "127.0.0.1:9000")) }
        func key(_ type: NSEvent.EventType) -> Bool {
            model.midi.processKeyboardEventForTesting(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11)!)
        }
        XCTAssertTrue(MIDIMappingStore.hasLearnedOSCAddress("/deck1/fx/blur/on"))
        osc(1)
        XCTAssertTrue(model.isOn(button))
        osc(0)
        XCTAssertFalse(model.isOn(button))
        XCTAssertTrue(key(.keyDown))
        XCTAssertTrue(model.isOn(button))
        XCTAssertTrue(key(.keyUp))
        XCTAssertFalse(model.isOn(button))
        dashboards.delete(other)
        XCTAssertFalse(MIDIMappingStore.hasLearnedOSCAddress("/deck1/fx/blur/on"))
        XCTAssertFalse(key(.keyDown), "the key is for something else")
    }

    /// OFF, MIDI does nothing in the profile, with a window or without, until it is ON again. The
    /// pointer does.
    func testAProfileThatIsOffLeavesItsInputsAlone() throws {
        setChain([FXInstance(.blur)])
        let other = dashboards.add()
        let link = DashboardLink(target: radius(), from: 0, to: 0.08)
        let a = try knob(in: first, cc: 21), b = try knob(in: other, cc: 21)
        let button = add(.button, [link], mode: .hold)
        try map(button, note: 36)
        func values() -> [Float?] { [store.control(a)?.value, store.control(b)?.value] }
        let before = try XCTUnwrap(value(radius()))

        note(36, on: true)
        XCTAssertEqual(value(radius()), 0.08)
        model.setOn(false)
        XCTAssertEqual(value(radius()), before, "what it held is let go")
        note(36, on: false)
        note(36, on: true)
        note(36, on: false)
        XCTAssertEqual(value(radius()), before)
        send(21, 127)
        XCTAssertEqual(values(), [0, 1], "the other goes on")
        XCTAssertFalse(MIDIMappingStore.forDeck(1).isInputFree(volume(21)), "it is still taken")
        model.press(button, from: .pointer)
        XCTAssertEqual(value(radius()), 0.08)
        model.release(button, from: .pointer)

        // It can still learn.
        let new = add(.knob, [])
        midi.toggleMappingMode()
        midi.selectDashboardForMapping(try control(new).mappingTarget)
        cc(30, 64)
        midi.cancelMapping()
        XCTAssertEqual(ccs(first), [21, 30, 36])
        cc(30, 127)
        XCTAssertEqual(try control(new).value, 0)

        relaunch()
        XCTAssertEqual(store.profiles.map(\.isOn), [false, true])
        send(21, 0)
        send(21, 64)
        XCTAssertEqual(values(), [0, 64 / 127])
        model.setOn(true)
        send(21, 127)
        XCTAssertEqual(values(), [1, 1])
    }

    /// Keys and addresses go on to what else uses them.
    func testKeysAndAddressesOfAnOffProfileAreFree() throws {
        let button = add(.button, [], mode: .hold)
        let target = try control(button).mappingTarget
        midi.store.setMapping(MIDIMap(target: .dashboard(target), oscAddress: "/deck1/fx/blur/on"))
        midi.store.setMapping(MIDIMap(target: .dashboard(target), keyboardInput: KeyboardInput(keyCode: 11, characters: "b", modifiers: 0)))
        func key(_ type: NSEvent.EventType) -> Bool {
            midi.processKeyboardEventForTesting(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11)!)
        }
        XCTAssertTrue(key(.keyDown))
        XCTAssertTrue(model.isOn(try control(button)))
        model.setOn(false)
        XCTAssertFalse(model.isOn(try control(button)))
        XCTAssertFalse(key(.keyUp))
        XCTAssertFalse(key(.keyDown))
        XCTAssertFalse(MIDIMappingStore.hasLearnedOSCAddress("/deck1/fx/blur/on"))
        midi.processOSCForTesting(OSCInputMessage(address: "/deck1/fx/blur/on", arguments: [.int32(1)], sender: "127.0.0.1:9000"))
        XCTAssertFalse(model.isOn(try control(button)))
        model.setOn(true)
        XCTAssertTrue(MIDIMappingStore.hasLearnedOSCAddress("/deck1/fx/blur/on"))
        XCTAssertTrue(key(.keyDown))
        XCTAssertTrue(key(.keyUp))
    }

    /// An encoder that counts from its last value starts from where it is when the profile is ON again.
    func testAnEncoderDoesNotJumpAfterOff() throws {
        let knob = add(.knob, [])
        try map(knob, cc: 21, relative: .absolute)
        cc(21, 10)
        cc(21, 12)
        XCTAssertEqual(try control(knob).value, 2 / 127, accuracy: 1e-5)
        model.setOn(false)
        cc(21, 60)
        model.setOn(true)
        cc(21, 61)
        cc(21, 62)
        XCTAssertEqual(try control(knob).value, 3 / 127, accuracy: 1e-5)
    }

    /// The windows have no part in what an input holds. It is let go when the profile is deleted.
    func testHeldButtonsStayDownWithoutTheWindow() throws {
        setChain([FXInstance(.blur)])
        let other = dashboards.add()
        let before = try XCTUnwrap(value(radius()))
        let button = add(.button, [DashboardLink(target: radius(), from: 0, to: 0.08)], mode: .hold)
        try map(button, note: 36)
        windows.show(first)
        note(36, on: true)
        windows.choose(other, in: first)
        XCTAssertEqual(value(radius()), 0.08)
        windows.choose(first, in: other)
        try window(first).close()
        XCTAssertEqual(value(radius()), 0.08)
        note(36, on: false)
        XCTAssertEqual(value(radius()), before)

        note(36, on: true)
        XCTAssertEqual(value(radius()), 0.08)
        windows.delete(first)
        XCTAssertEqual(value(radius()), before)
    }

    /// Showing another profile moves nothing.
    func testChoosingAProfileLeavesValuesAlone() throws {
        setChain([FXInstance(.blur)])
        let other = dashboards.add()
        let link = [DashboardLink(target: radius(), from: 0, to: 0.1)]
        let a = try knob(in: first, cc: 21, link), b = try knob(in: other, cc: 21, link)
        windows.show(first)
        send(21, 64)
        let now = try XCTUnwrap(value(radius()))
        let stood = try [XCTUnwrap(store.control(a)).value, XCTUnwrap(store.control(b)).value]
        windows.choose(other, in: first)
        windows.choose(first, in: other)
        windows.choose(other, in: first)
        XCTAssertEqual(value(radius()), now)
        XCTAssertEqual([store.control(a)?.value, store.control(b)?.value], stood)
        XCTAssertEqual(dashboards.model(other).shownValue(of: try XCTUnwrap(store.control(b))), now / 0.1, accuracy: 1e-5, "it shows where that is")
    }

    // MARK: Windows

    func testAWindowTakesThePlaceOfTheOther() throws {
        let other = dashboards.add(), third = dashboards.add()
        windows.show(first)
        let place = try window(first).screen!.visibleFrame
        let frame = NSRect(x: place.minX + 80, y: place.maxY - 420, width: 380, height: 300)
        try window(first).setFrame(frame, display: false)
        dashboards.model(first).setEditing(true)
        try choose("Dashboard 2", in: first)
        XCTAssertEqual(windows.open, [other])
        XCTAssertEqual(try window(other).frame, frame, "without the room for editing")
        XCTAssertFalse(dashboards.model(first).isEditing)
        // As large as it last was, from the same corner.
        try window(other).setContentSize(NSSize(width: 300, height: 200))
        let topLeft = corner(try window(other))
        try choose("Dashboard", in: other)
        XCTAssertEqual(try window(first).frame.size, frame.size)
        XCTAssertEqual(corner(try window(first)), topLeft)
        try choose("Dashboard 2", in: first)
        XCTAssertEqual(try window(other).frame.size, NSSize(width: 300, height: 200))

        // Open already, it comes forward and both stay.
        try choose("New Window", in: other)
        XCTAssertEqual(windows.open, [other, first])
        XCTAssertNotEqual(corner(try window(first)), corner(try window(other)), "not on top of it")
        try choose("Dashboard 2", in: first)
        XCTAssertEqual(windows.open, [first, other])
        try choose("New Window", in: other)
        XCTAssertEqual(windows.open, [first, other, third])
        XCTAssertEqual(store.profiles.count, 3)
        try choose("New Window", in: third)
        XCTAssertEqual(store.profiles.map(\.name).last, "Dashboard 4", "a new one when all are open")
        XCTAssertEqual(windows.open.count, 4)
        let corners = try windows.open.map { corner(try window($0)) }
        XCTAssertEqual(Set(corners.map { "\($0)" }).count, 4)
    }

    func testTheMenuListsTheProfiles() throws {
        let other = dashboards.add()
        store.rename(other, to: "Mixer")
        _ = dashboards.add()
        windows.show(first)
        windows.show(other)
        let menu = windows.makeMenu(for: first)
        XCTAssertEqual(menu.items.map(\.title), ["Dashboard", "Mixer", "Dashboard 2", "", "New Profile", "Duplicate “Dashboard”",
                                                 "Rename “Dashboard”…", "Delete “Dashboard”…", "", "New Window"])
        XCTAssertEqual(menu.items.prefix(3).map(\.state), [.on, .off, .off])
        XCTAssertEqual(menu.items.prefix(3).map { $0.badge?.stringValue }, [nil, "Open", nil])
    }

    func testTheSwitchInTheHeader() async throws {
        let other = dashboards.add()
        windows.show(first)
        windows.show(other)
        let view = try XCTUnwrap(window(first).contentView as? DashboardWindowView)
        let buttons = view.onOffSwitch.subviews.compactMap { $0 as? RoundedControlButton }
        XCTAssertTrue(view.onOffSwitch.isOn)
        buttons[0].performClick(nil)
        XCTAssertEqual([model.isOn, dashboards.model(other).isOn], [false, true])
        await nextTurn()
        XCTAssertFalse(view.onOffSwitch.isOn)
        XCTAssertEqual(view.scrollView.alphaValue, 0.52, accuracy: 0.01)
        XCTAssertEqual(windows.makeMenu(for: first).items.prefix(2).map { $0.badge?.stringValue }, ["OFF", "Open"])
        XCTAssertEqual(windows.makeMenu(for: other).items.prefix(2).map { $0.badge?.stringValue }, ["Open · OFF", nil])
        // The controls are worked on in full view.
        model.setEditing(true)
        await nextTurn()
        XCTAssertEqual(view.scrollView.alphaValue, 1)
        model.setEditing(false)
        buttons[1].performClick(nil)
        await nextTurn()
        XCTAssertTrue(model.isOn)
        XCTAssertTrue(view.onOffSwitch.isOn)
        XCTAssertEqual(view.scrollView.alphaValue, 1)
    }

    func testTheHeaderAndTheWindowHaveTheProfilesName() async throws {
        windows.show(first)
        let window = try window(first)
        let view = try XCTUnwrap(window.contentView as? DashboardWindowView)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual([view.profileButton.name, window.title], ["Dashboard", "Dashboard"])
        XCTAssertEqual(view.profileButton.borderWidth, 0, "it takes no input")
        let width = view.profileButton.frame.width
        dashboards.rename(first, to: "Mixer")
        await nextTurn()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual([view.profileButton.name, window.title], ["Mixer", "Dashboard · Mixer"])
        XCTAssertLessThan(view.profileButton.frame.width, width)
        // A long one leaves the buttons their room.
        dashboards.rename(first, to: String(repeating: "Mixer ", count: 20))
        await nextTurn()
        window.setContentSize(DashboardWindowView.minimumSize)
        view.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(view.profileButton.frame.maxX, view.onOffSwitch.frame.minX)
        XCTAssertLessThanOrEqual(view.onOffSwitch.frame.maxX, view.addButton.frame.minX)
        XCTAssertGreaterThan(view.profileButton.frame.width, 60)
        // Its menu is the one for this window.
        XCTAssertEqual(view.makeProfileMenu().items.first?.state, .on)
    }

    /// A control that waits for its input would learn or swallow what is typed.
    func testTheSheetsGetTheKeys() throws {
        let other = dashboards.add()
        windows.show(other)
        windows.show(first)
        let sheets = ["Rename “Dashboard”…", "Delete “Dashboard”…"]
        // A control waits in this window, or in the other profile's.
        for (title, waiting) in zip(sheets + sheets, [first, first, other, other]) {
            try knob(in: waiting, cc: 21)
            let control = try XCTUnwrap(store.profile(waiting)?.controls.last)
            let midi = dashboards.model(waiting).midi
            midi.toggleMappingMode()
            midi.selectDashboardForMapping(control.mappingTarget)
            XCTAssertTrue(MIDIMappingStore.isWaitingForMappingInput(onDeck: waiting))
            try choose(title, in: first)
            XCTAssertFalse(MIDIMappingStore.isWaitingForMappingInput(onDeck: waiting), title)
            let window = try window(first)
            window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertSecondButtonReturn)
            midi.cancelMapping()
        }
    }

    /// The window it was made in stays with its profile.
    func testANewProfileOpensInAWindowOfItsOwn() throws {
        _ = dashboards.add()
        windows.show(first)
        let frame = try window(first).frame
        model.setEditing(true)
        let editing = try window(first).frame
        try choose("New Profile", in: first)
        XCTAssertEqual(store.profiles.map(\.name), ["Dashboard", "Dashboard 2", "Dashboard 3"])
        let new = store.profiles[2]
        XCTAssertEqual(new.controls, [])
        XCTAssertEqual(windows.open, [first, new.id], "not the closed one's")
        XCTAssertEqual(try window(first).frame, editing)
        XCTAssertTrue(model.isEditing)
        XCTAssertEqual(try window(new.id).frame.size, frame.size, "without the room for editing")
        XCTAssertNotEqual(corner(try window(new.id)), corner(try window(first)), "not on top of it")
    }

    /// AppKit keeps a window it opens on the screen, so a step past the edges would be undone.
    func testANewWindowIsNotOnTopOfOneInTheCornerOfTheScreen() throws {
        windows.show(first)
        let visible = try window(first).screen!.visibleFrame
        for (height, place) in [(CGFloat(260), "in the corner"), (visible.height, "along the edge")] {
            let source = NSRect(x: visible.maxX - 400, y: visible.minY, width: 400, height: height)
            try window(first).setFrame(source, display: false)
            let before = store.profiles.count
            for title in ["New Profile", "Duplicate “Dashboard”"] { try choose(title, in: first) }
            XCTAssertEqual(try window(first).frame, source, place)
            let new = store.profiles.dropFirst(before).map(\.id)
            XCTAssertEqual(try new.map { try window($0).frame.minX }, [source.minX - 30, source.minX - 60], place)
            for id in new { try window(id).close() }
        }
    }

    /// Dragged part way off the screen, where AppKit does not leave the ones it opens.
    func testANewWindowIsNotOnTopOfOneThatWasPushedOntoTheScreen() throws {
        windows.show(first)
        let visible = try window(first).screen!.visibleFrame
        let inside = NSRect(x: visible.midX - 200, y: visible.midY - 130, width: 400, height: 260)
        for (dx, dy) in [(visible.maxX - inside.maxX + 100, 0), (visible.minX - inside.minX - 100, 0), (0, visible.minY - inside.minY - 100)] {
            let source = inside.offsetBy(dx: dx, dy: dy)
            windows.show(first)
            try window(first).setFrame(source, display: false)
            let before = store.profiles.count
            for _ in 0..<2 { try choose("New Profile", in: first) }
            let new = store.profiles.dropFirst(before).map(\.id)
            XCTAssertNotEqual(corner(try window(new[0])), corner(try window(new[1])), "\(source)")
            for id in new { try window(id).close() }
            // One takes its place, and it comes back beside that.
            let other = new[1]
            windows.delete(new[0])
            windows.controller(other).forgetFrames()
            try choose(try XCTUnwrap(store.profile(other)).name, in: first)
            try choose("New Window", in: other)
            XCTAssertEqual(windows.open, [other, first])
            XCTAssertNotEqual(corner(try window(first)), corner(try window(other)), "\(source)")
            windows.delete(other)
        }
    }

    /// With the links but not the inputs, which both would follow.
    func testADuplicateHasItsOwnControls() throws {
        let link = DashboardLink(target: radius(), from: 0, to: 0.1)
        let a = try knob(in: first, cc: 21, [link])
        let b = add(.button, [link], mode: .hold, name: "Hit", at: .init(x: 4, y: 2, width: 2, height: 1))
        try map(b, note: 36)
        windows.show(first)
        try choose("Duplicate “Dashboard”", in: first)
        let copy = store.profiles[1]
        XCTAssertEqual(windows.open, [first, copy.id])
        XCTAssertNotEqual(corner(try window(copy.id)), corner(try window(first)))
        XCTAssertEqual(copy.controls.map(\.place), profile.controls.map(\.place))
        XCTAssertEqual(copy.controls.map(\.links), [[link], [link]])
        XCTAssertEqual(copy.controls.map(\.title), ["Radius", "Hit"])
        XCTAssertEqual(copy.controls[1].mode, .hold)
        XCTAssertTrue(Set(copy.controls.map(\.id)).isDisjoint(with: [a, b]))
        XCTAssertEqual([ccs(first), ccs(copy.id)], [[21, 36], []])
        send(21, 127)
        XCTAssertEqual([store.control(a)?.value, copy.controls[0].value], [1, 0])
    }

    func testDeletingAProfile() throws {
        let other = dashboards.add(), third = dashboards.add()
        try knob(in: other, cc: 21)
        XCTAssertNotNil(UserDefaults.standard.object(forKey: "DashboardMappings_201"))
        windows.show(first)
        weak var gone: DashboardModel?
        let place = try autoreleasepool {
            windows.show(other)
            gone = dashboards.model(other)
            let place = corner(try window(other))
            windows.delete(other)
            return place
        }
        XCTAssertEqual(store.profiles.map(\.id), [first, third])
        XCTAssertEqual(windows.open, [first, third], "its window shows one that had none")
        XCTAssertEqual(corner(try window(third)), place)
        XCTAssertNil(MIDIMappingStore.shared[other])
        for key in ["DashboardMappings_201", DashboardWindowController.stateKey(other), DashboardWindowController.lastFrameKey(other)] {
            XCTAssertNil(UserDefaults.standard.object(forKey: key), key)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(gone, "nothing of it goes on")
        XCTAssertNil(UserDefaults.standard.object(forKey: DashboardWindowController.stateKey(other)))

        // With all others open, the window closes.
        windows.delete(first)
        XCTAssertEqual(windows.open, [third])
    }

    /// Then there is none, also at the next launch, until a new one is needed.
    func testDeletingTheLastProfile() throws {
        setChain([FXInstance(.blur)])
        try knob(in: first, cc: 21)
        windows.show(first)
        XCTAssertTrue(try menuItem("Delete “Dashboard”…", in: first).isEnabled)
        windows.delete(first)
        XCTAssertEqual(windows.open, [])
        XCTAssertNil(windows.layout)
        XCTAssertNil(dashboards.front)
        XCTAssertNil(UserDefaults.standard.object(forKey: "DashboardMappings"))

        store = reopened()
        XCTAssertTrue(store.profiles.isEmpty)
        dashboards = Dashboards(store: store, engine: engine, app: app) { MIDIViewModel(deck: $0, liveInputsEnabled: false) }
        windows = DashboardWindows(dashboards: dashboards)
        windows.restore()
        XCTAssertEqual(windows.open, [])
        windows.applyLayout([.init(number: first, frame: NSRect(x: 100, y: 100, width: 300, height: 200))])
        XCTAssertEqual(windows.open, [])
        let effects = EffectsViewModel(engine: engine, dashboards: dashboards)
        let item = try XCTUnwrap(effects.dashboardItem(for: radius()))
        XCTAssertEqual(item.title, "Add to Dashboard")
        XCTAssertTrue(store.profiles.isEmpty, "only when it is chosen")
        let knob = try XCTUnwrap(item.submenu?.items.first)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(knob.action), to: knob.target, from: knob))
        let new = try XCTUnwrap(store.profiles.first)
        XCTAssertEqual([new.name, "\(new.id)"], ["Dashboard", "201"])
        XCTAssertEqual(new.controls.count, 1)
        XCTAssertEqual(windows.open, [new.id])

        // The menu bar's Open does too.
        windows.delete(new.id)
        windows.showFront()
        XCTAssertEqual(store.profiles.map(\.id), [202])
        XCTAssertEqual(windows.open, [202])
        XCTAssertEqual(store.profiles[0].controls, [])
    }

    /// The one used last, of those with a window if any has one.
    func testTheFrontOne() throws {
        let other = dashboards.add(), third = dashboards.add()
        func front() -> Int? { dashboards.front?.profile.id }
        XCTAssertEqual(front(), first)
        for id in [first, third, other] { windows.show(id) }
        XCTAssertEqual(front(), other)
        try window(other).close()
        XCTAssertEqual(front(), third)
        try window(first).close()
        try window(third).close()
        relaunch()
        XCTAssertEqual(front(), other)
        dashboards.delete(other)
        XCTAssertEqual(front(), third)
    }

    // MARK: Launch and layouts

    func testTheWindowsComeBackAtLaunch() throws {
        let other = dashboards.add()
        store.rename(other, to: "Mixer")
        _ = dashboards.add()
        windows.show(first)
        windows.show(other)
        let visible = try window(first).screen!.visibleFrame
        let frames = [NSRect(x: visible.minX + 40, y: visible.maxY - 400, width: 360, height: 260),
                      NSRect(x: visible.minX + 440, y: visible.maxY - 500, width: 420, height: 280)]
        try window(first).setFrame(frames[0], display: false)
        try window(other).setFrame(frames[1], display: false)
        // As a click in it does.
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: try window(first))
        XCTAssertEqual(windows.open, [other, first])
        relaunch()
        XCTAssertEqual(windows.open, [other, first], "the one used last in front")
        XCTAssertEqual(try [first, other].map { try window($0).frame }, frames)
        XCTAssertEqual(store.profiles.map(\.name), ["Dashboard", "Mixer", "Dashboard 2"])
        // Closed ones stay closed.
        try window(other).close()
        relaunch()
        XCTAssertEqual(windows.open, [first])
        // Builds before profiles saved no order.
        UserDefaults.standard.removeObject(forKey: Dashboards.recentKey)
        relaunch()
        XCTAssertEqual(windows.open, [first])
    }

    /// Before the OFF | ON switch a window could be 212 pt wide, which leaves the name no room.
    func testAFrameFromBeforeTheSwitchIsMadeWideEnough() throws {
        let minimum = DashboardWindowView.minimumSize
        windows.show(first)
        let visible = try window(first).screen!.visibleFrame
        let narrow = NSRect(x: visible.minX + 40, y: visible.maxY - 400, width: 212, height: 260)
        let wide = NSRect(x: narrow.minX, y: narrow.minY, width: minimum.width, height: narrow.height)
        func check(_ when: String) throws {
            let view = try XCTUnwrap(window(first).contentView as? DashboardWindowView)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(try window(first).frame, wide, when)
            XCTAssertGreaterThan(view.profileButton.frame.width, 60, when)
        }
        windows.applyLayout([.init(number: first, frame: narrow)])
        try check("a layout, open")
        try window(first).close()
        windows.applyLayout([.init(number: first, frame: narrow)])
        try check("a layout, closed")
        try window(first).setFrame(narrow, display: false)
        relaunch()
        try check("launch")
        try window(first).setFrame(narrow, display: false)
        try window(first).close()
        windows.show(first)
        try check("opened again")
    }

    func testLayoutsKeepEachWindowsProfile() throws {
        let other = dashboards.add(), third = dashboards.add()
        XCTAssertNil(windows.layout)
        windows.show(first)
        windows.show(other)
        let visible = try window(first).screen!.visibleFrame
        let frame = NSRect(x: visible.minX + 40, y: visible.maxY - 400, width: 360, height: 260)
        try window(other).setFrame(frame, display: false)
        let layout = try XCTUnwrap(windows.layout)
        XCTAssertEqual(layout.map(\.number), [first, other])
        try window(other).setFrame(frame.offsetBy(dx: 100, dy: -50), display: false)
        try window(first).close()
        windows.show(third)

        windows.applyLayout(layout + [.init(number: 299, frame: frame)])
        XCTAssertEqual(Set(windows.open), [first, other])
        XCTAssertEqual(try window(other).frame, frame)
        XCTAssertEqual(windows.open, [first, other])
        // Both are open already.
        windows.show(first)
        XCTAssertEqual(windows.open, [other, first])
        windows.applyLayout(layout)
        XCTAssertEqual(windows.open, [first, other], "the one used last when it was saved")
        windows.applyLayout([])
        XCTAssertEqual(windows.open, [])
        XCTAssertEqual(dashboards.front?.profile.id, other, "the one used last")

        // Written out: saved layouts have these keys.
        var saved = WindowLayout(dashboards: layout)
        XCTAssertFalse(saved.isEmpty)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        XCTAssertEqual((json["dashboards"] as? [[String: Any]])?.map { $0["number"] as? Int }, [first, other])
        // Before profiles it was one window.
        json["dashboards"] = nil
        json["dashboard"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(frame))
        saved = try JSONDecoder().decode(WindowLayout.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(saved.openDashboards, [.init(number: first, frame: frame)])
        XCTAssertEqual(WindowLayout().openDashboards, [])
    }

    /// A layout replaces the mappings of the profiles it knew, also of those that had none. One made
    /// since keeps its own.
    func testALayoutLeavesTheInputsOfNewerProfilesAlone() throws {
        let other = dashboards.add()
        try knob(in: first, cc: 21)
        let saved = MIDIMappingStore.allMappings()
        XCTAssertEqual(saved[other]?.count, 0)
        try knob(in: first, cc: 22)
        try knob(in: other, cc: 23)
        let newer = dashboards.add()
        try knob(in: newer, cc: 24)
        MIDIMappingStore.replaceAllMappings(with: saved, hasPreset: { _ in true })
        XCTAssertEqual([ccs(first), ccs(other), ccs(newer)], [[21], [], [24]])
        MIDIMappingStore.replaceAllMappings(with: [1: [volume(24)]], hasPreset: { _ in true })
        XCTAssertEqual([ccs(1), ccs(first), ccs(newer)], [[24], [21], []], "one input still has one target")
        MIDIMappingStore.forDeck(1).mappings = [:]

        // The layout's effect mappings win too: a profile made since took the input from one.
        let effects = MIDIMappingStore.forDeck(MIDIMappingStore.effectsDeck)
        let blur = FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .on)
        let map = MIDIMap(target: .effect(blur), channel: 0, noteOrCC: 21, isCC: true, deviceID: 0, deviceName: "All")
        MIDIMappingStore.replaceAllMappings(with: [MIDIMappingStore.effectsDeck: [map]], hasPreset: { _ in true })
        XCTAssertEqual([effects.sortedMappings.map(\.noteOrCC), ccs(first)], [[21], []])
        try knob(in: newer, cc: 21)
        try knob(in: newer, cc: 25)
        XCTAssertTrue(effects.sortedMappings.isEmpty)
        MIDIMappingStore.replaceAllMappings(with: [MIDIMappingStore.effectsDeck: [map]], hasPreset: { _ in true })
        XCTAssertEqual([effects.sortedMappings.map(\.noteOrCC), ccs(newer)], [[21], [25]])
        effects.mappings = [:]
    }

    // MARK: Editing

    /// The Effects window links to one control, so one Dashboard is edited at a time.
    func testOneIsEditedAtATime() throws {
        setChain([FXInstance(.blur)])
        let other = dashboards.add()
        let a = try knob(in: first, cc: 21), b = try knob(in: other, cc: 21)
        let effects = EffectsViewModel(engine: engine, dashboards: dashboards)
        windows.show(first)
        windows.show(other)
        let marker = FXLinkMarker(target: radius(), dashboards: dashboards)
        XCTAssertFalse(effects.isLinking)
        dashboards.model(first).setEditing(true)
        dashboards.model(first).select([a])
        XCTAssertTrue(effects.isLinking)
        marker.refresh()
        marker.performClick(nil)
        XCTAssertEqual(store.control(a)?.links.count, 1)

        dashboards.model(other).setEditing(true)
        XCTAssertFalse(dashboards.model(first).isEditing)
        XCTAssertFalse(effects.isLinking)
        dashboards.model(other).select([b])
        marker.refresh()
        marker.performClick(nil)
        XCTAssertEqual([store.control(a)?.links.count, store.control(b)?.links.count], [1, 1], "the same marker, for the other")
    }

    /// From the Effects window a control goes to the Dashboard used last, which opens for it.
    func testAddToDashboardGoesToTheOneUsedLast() throws {
        setChain([FXInstance(.blur)])
        let effects = EffectsViewModel(engine: engine, dashboards: dashboards)
        XCTAssertEqual(effects.dashboardItem(for: radius())?.title, "Add to Dashboard")
        let other = dashboards.add()
        store.rename(other, to: "Mixer")
        XCTAssertEqual(effects.dashboardItem(for: radius())?.title, "Add to Dashboard")
        windows.show(other)
        try window(other).close()
        let item = try XCTUnwrap(effects.dashboardItem(for: radius()))
        XCTAssertEqual(item.title, "Add to Dashboard · Mixer")
        XCTAssertEqual(effects.dashboardItem(for: target("transform", .axis("position", .x)))?.title, "Add X to Dashboard · Mixer")
        let knob = try XCTUnwrap(item.submenu?.items.first)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(knob.action), to: knob.target, from: knob))
        XCTAssertEqual(windows.open, [other])
        XCTAssertEqual(store.profile(other)?.controls.map(\.links.first?.target), [.effect(radius())])
        XCTAssertTrue(dashboards.model(other).isEditing)
        XCTAssertEqual(profile.controls, [])
    }
}
