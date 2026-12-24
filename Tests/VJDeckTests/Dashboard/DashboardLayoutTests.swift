import XCTest

/// The Dashboard's cells, links and file (#132).
final class DashboardLayoutTests: XCTestCase {
    private var url: URL!

    override func setUp() {
        super.setUp()
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/dashboard.json")
    }

    override func tearDown() {
        FXStorage.flush()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        super.tearDown()
    }

    private func control(_ x: Int, _ y: Int, _ width: Int = 1, _ height: Int = 1, _ kind: DashboardControl.Kind = .knob) -> DashboardControl {
        DashboardControl(kind: kind, place: DashboardPlace(x: x, y: y, width: width, height: height))
    }

    private func target(_ kind: String, _ control: FXControl) -> FXMappingTarget {
        FXMappingTarget(scope: .deck(1), kindID: kind, number: 1, control: control)
    }

    private var radius: FXMappingTarget { target("blur", .parameter("radius")) }
    private var channel: FXMappingTarget { target("invert", .parameter("channel")) }

    // MARK: Cells

    func testControlsMoveWhereThereIsRoomAndLeaveTheGapsAlone() {
        var controls = [control(0, 0), control(2, 0), control(5, 3, 2, 2)]
        let (a, b, big) = (controls[0].id, controls[1].id, controls[2].id)
        XCTAssertTrue(controls.move([a], by: 1, 4))
        XCTAssertEqual(controls.map(\.place), [.init(x: 1, y: 4), .init(x: 2, y: 0), .init(x: 5, y: 3, width: 2, height: 2)])

        // Out of the grid, or partly on another one, it stays.
        XCTAssertFalse(controls.move([b], by: -3, 0))
        XCTAssertFalse(controls.move([b], by: 0, -1))
        XCTAssertFalse(controls.move([big], by: -4, 0))
        XCTAssertFalse(controls.move([big], by: 98, 0))
        XCTAssertEqual(controls.map(\.place), [.init(x: 1, y: 4), .init(x: 2, y: 0), .init(x: 5, y: 3, width: 2, height: 2)])
        XCTAssertTrue(controls.move([big], by: 0, 1), "over its own cells")
    }

    func testTwoOfOneSizeSwapAndSeveralMoveTogether() {
        var controls = [control(0, 0), control(1, 0), control(3, 0, 1, 2), control(4, 0)]
        let ids = controls.map(\.id)
        XCTAssertEqual(controls.landing(of: [ids[0]], by: 1, 0).swapped, ids[1])
        XCTAssertTrue(controls.move([ids[0]], by: 1, 0))
        XCTAssertEqual(controls[0].place, .init(x: 1, y: 0))
        XCTAssertEqual(controls[1].place, .init(x: 0, y: 0))
        XCTAssertFalse(controls.move([ids[0]], by: 2, 0), "another size")
        XCTAssertFalse(controls.move([ids[0], ids[1]], by: 3, 0), "more than one swaps with nothing")
        // Onto cells that move away with it.
        XCTAssertTrue(controls.move([ids[0], ids[1]], by: 1, 0))
        XCTAssertEqual(controls[0].place.x, 2)
        XCTAssertEqual(controls[1].place.x, 1)
    }

    func testAControlGrowsAsFarAsThereIsRoom() {
        let controls = [control(0, 0), control(2, 0), control(0, 2)]
        let id = controls[0].id
        XCTAssertEqual(controls.resized(id, width: 2, height: 2), .init(x: 0, y: 0, width: 2, height: 2))
        XCTAssertEqual(controls.resized(id, width: 5, height: 1), .init(x: 0, y: 0, width: 2, height: 1))
        XCTAssertEqual(controls.resized(id, width: 5, height: 5), .init(x: 0, y: 0, width: 2, height: 2), "up to the others")
        XCTAssertEqual(controls.resized(id, width: 0, height: -4), .init(x: 0, y: 0))
        // Past a control beside it that is lower, either less wide or less high.
        let corner = [control(0, 0), control(1, 1)]
        XCTAssertEqual(corner.resized(corner[0].id, width: 4, height: 3), .init(x: 0, y: 0, width: 4, height: 1))
        XCTAssertEqual(corner.resized(corner[0].id, width: 3, height: 4), .init(x: 0, y: 0, width: 1, height: 4))
        XCTAssertEqual([control(98, 99)].map { [$0].resized($0.id, width: 9, height: 9) }, [.init(x: 98, y: 99, width: 2, height: 1)])
        XCTAssertNil(controls.resized(UUID(), width: 1, height: 1))
    }

    func testNewOnesFillTheFirstFreePlace() {
        let controls = [control(0, 0), control(1, 0, 1, 2), control(3, 1)]
        XCTAssertEqual(controls.firstFree(columns: 4), .init(x: 2, y: 0))
        XCTAssertEqual(controls.firstFree(height: 3, columns: 4), .init(x: 2, y: 0, width: 1, height: 3))
        XCTAssertEqual(controls.firstFree(width: 3, columns: 4), .init(x: 0, y: 2, width: 3, height: 1))
        XCTAssertEqual([DashboardControl]().firstFree(height: 3, columns: 1), .init(x: 0, y: 0, width: 1, height: 3))
        XCTAssertEqual([control(0, 0)].firstFree(columns: 1), .init(x: 0, y: 1), "a full row goes on below")
    }

    func testDuplicatesKeepTheirArrangement() throws {
        var controls = [control(0, 0), control(1, 1, 1, 2, .fader), control(4, 0, 1, 1, .button)]
        controls[0].name = "Wash"
        controls[0].links = [DashboardLink(target: radius, from: 0, to: 0.1)]
        controls[2].mode = .hold
        let ids = controls.map(\.id)
        let copies = controls.duplicate([ids[0], ids[1]])
        XCTAssertEqual(copies.count, 2)
        XCTAssertTrue(copies.isDisjoint(with: ids))
        // Beside them: one would be on the button's column but not on it.
        XCTAssertEqual(controls[3].place, .init(x: 2, y: 0))
        XCTAssertEqual(controls[4].place, .init(x: 3, y: 1, width: 1, height: 2))
        XCTAssertEqual(controls[3].name, "Wash")
        XCTAssertEqual(controls[3].links, controls[0].links)
        // No room on the right, so below.
        _ = controls.duplicate([ids[0]])
        XCTAssertEqual(controls[5].place, .init(x: 1, y: 0))
        _ = controls.duplicate([ids[0]])
        XCTAssertEqual(controls[6].place, .init(x: 0, y: 1))
        let button = controls.duplicate([ids[2]])
        XCTAssertEqual(controls.first { button.contains($0.id) }?.mode, .hold)
        XCTAssertEqual(controls.count, 8)
        for control in controls { XCTAssertTrue(controls.isFree(control.place, except: [control.id])) }
        XCTAssertEqual(controls.duplicate([]), [])
    }

    // MARK: Links

    func testALinkGoesBetweenItsValuesEitherWay() {
        let link = DashboardLink(target: radius, from: 0.02, to: 0.06)
        XCTAssertEqual(link.value(at: 0), 0.02)
        XCTAssertEqual(link.value(at: 0.5), 0.04, accuracy: 1e-6)
        XCTAssertEqual(link.value(at: 1), 0.06)
        XCTAssertEqual(try XCTUnwrap(link.position(of: 0.03)), 0.25, accuracy: 1e-5)
        XCTAssertEqual(link.position(of: 0.1), 1)
        let reversed = DashboardLink(target: radius, from: 0.1, to: 0)
        XCTAssertEqual(reversed.value(at: 0.25), 0.075, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(reversed.position(of: 0.075)), 0.25, accuracy: 1e-5)
        XCTAssertNil(DashboardLink(target: radius, from: 0.05, to: 0.05).position(of: 0.05))
    }

    func testAKnobGivesEachOptionAnEqualShare() throws {
        let last = try XCTUnwrap(DashboardTarget.effect(channel).bounds?.upperBound)
        let link = DashboardLink(target: channel, from: 0, to: last)
        let count = last + 1
        for option in stride(from: Float(0), through: last, by: 1) {
            XCTAssertEqual(link.value(at: (option + 0.5) / count), option)
        }
        XCTAssertEqual(link.value(at: 1), last)
        let reversed = DashboardLink(target: channel, from: last, to: 0)
        XCTAssertEqual(reversed.value(at: 0), last)
        XCTAssertEqual(reversed.value(at: 0.5 / count), last)
        XCTAssertEqual(reversed.value(at: 1), 0)
    }

    /// Nothing jumps when a control is linked: it starts from where the effect is.
    func testANewLinkStartsAtTheValueNow() throws {
        XCTAssertEqual(DashboardControl.newLink(to: radius, at: 0.01, for: .knob), DashboardLink(target: radius, from: 0.01, to: 0.1))
        XCTAssertEqual(DashboardControl.newLink(to: radius, at: 0.1, for: .button), DashboardLink(target: radius, from: 0, to: 0.1), "at its top")
        XCTAssertEqual(DashboardControl.newLink(to: radius, at: nil, for: .fader), DashboardLink(target: radius, from: 0, to: 0.1))
        let on = target("blur", .on)
        XCTAssertNil(DashboardControl.newLink(to: on, at: 1, for: .knob), "a knob has no On/Off")
        XCTAssertEqual(DashboardControl.newLink(to: on, at: 1, for: .button), DashboardLink(target: on, from: 0, to: 1))
        let last = try XCTUnwrap(DashboardTarget.effect(channel).bounds?.upperBound)
        XCTAssertEqual(DashboardControl.newLink(to: channel, at: 1, for: .knob), DashboardLink(target: channel, from: 0, to: last))
        XCTAssertEqual(DashboardControl.newLink(to: channel, at: 1, for: .button), DashboardLink(target: channel, from: 1, to: last == 1 ? 0 : 2))
        XCTAssertEqual(DashboardControl.newLink(to: channel, at: last, for: .button), DashboardLink(target: channel, from: last, to: 0))
        XCTAssertNil(DashboardControl.newLink(to: target("title", .parameter("text")), at: nil, for: .button), "not one number")
    }

    func testAControlIsNamedAfterItsFirstLink() {
        var control = control(0, 0, 1, 1, .button)
        XCTAssertEqual(control.title, "Button")
        for (target, title) in [(radius, "Radius"), (target("blur", .on), "Blur"), (target("blur", .mix), "Blur Mix"),
                                (target("transform", .axis("position", .x)), "Position X")] {
            control.links = [DashboardLink(target: target, from: 0, to: 1), DashboardLink(target: channel, from: 0, to: 1)]
            XCTAssertEqual(control.title, title)
        }
        control.name = "Drop"
        XCTAssertEqual(control.title, "Drop")
    }

    // MARK: File

    private func savedProfiles() throws -> [(name: String?, controls: [[String: Any]])] {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(json["profiles"] as? [[String: Any]]).map { ($0["name"] as? String, $0["controls"] as? [[String: Any]] ?? []) }
    }

    /// Written out: users' files have these keys.
    func testTheFileKeepsItsKeys() throws {
        var knob = control(2, 1, 2, 2)
        knob.name = "Wash"
        knob.value = 0.25
        knob.links = [DashboardLink(target: radius, from: 0, to: 0.5)]
        var button = control(0, 0, 1, 1, .button)
        button.mode = .hold
        let store = DashboardStore(url: url, delay: 60)
        store.profiles[0].set([knob, button])
        store.flush()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(json as NSDictionary, [
            "formatVersion": 2,
            "nextID": 201,
            "profiles": [["id": 11, "name": "Dashboard", "isOn": true, "controls": [
                ["id": knob.id.uuidString, "kind": "knob", "x": 2, "y": 1, "width": 2, "height": 2, "name": "Wash", "value": 0.25,
                 "links": [["effect": try JSONSerialization.jsonObject(with: JSONEncoder().encode(radius)), "from": 0, "to": 0.5] as [String: Any]]],
                ["id": button.id.uuidString, "kind": "button", "x": 0, "y": 0, "width": 1, "height": 1, "mode": "hold", "links": [Any]()],
            ] as [[String: Any]]] as [String: Any]],
        ] as NSDictionary)
        XCTAssertEqual(DashboardStore(url: url).profiles[0].controls, [knob, button])
    }

    func testLinksToTheAppKeepTheirKeys() throws {
        let preset = UUID()
        var button = control(0, 0, 1, 1, .button)
        button.links = [
            DashboardLink(target: .app(.init(surface: 2, action: .playPause)), from: 1, to: 0),
            DashboardLink(target: .app(.init(surface: 1, action: .hotCue1))),
            DashboardLink(target: .preset(.init(scope: .master, id: preset))),
        ]
        let store = DashboardStore(url: url, delay: 60)
        store.profiles[0].set([button])
        store.flush()
        XCTAssertEqual(try savedProfiles().first?.controls.first?["links"] as? NSArray, [
            ["app": ["surface": 2, "action": "Play/Pause"], "from": 1, "to": 0],
            ["app": ["surface": 1, "action": "Hot Cue 1"]],
            ["preset": try JSONSerialization.jsonObject(with: JSONEncoder().encode(FXPresetTarget(scope: .master, id: preset)))],
        ] as NSArray)
        XCTAssertEqual(DashboardStore(url: url).profiles[0].controls, [button])
    }

    /// A later build's kind of control or link is not shown, but a change here does not lose it.
    func testWhatThisBuildCannotReadStaysInTheFile() throws {
        let knob = UUID()
        let json = """
        {"formatVersion": 1, "controls": [
          {"id": "\(UUID().uuidString)", "kind": "xy", "x": 0, "y": 0, "width": 2, "height": 2, "spring": true},
          {"id": "\(knob.uuidString)", "kind": "knob", "x": 0, "y": 0, "width": 1, "height": 1, "links": [
            {"action": "playPause", "deck": 1}, {"app": {"surface": 1, "action": "Moonwalk"}}]}]}
        """
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
        let store = DashboardStore(url: url, delay: 60)
        XCTAssertEqual(store.profiles[0].controls.map(\.id), [knob])
        XCTAssertEqual(store.profiles[0].controls[0].links, [])
        store.profiles[0].setValue(0.5, of: knob)
        store.flush()
        let controls = try XCTUnwrap(savedProfiles().first?.controls)
        XCTAssertEqual(controls.count, 2)
        XCTAssertEqual((controls.first { $0["kind"] as? String == "xy" })?["spring"] as? Bool, true)
        XCTAssertEqual((controls.first { $0["kind"] as? String == "knob" }?["links"] as? [NSDictionary]),
                       [["action": "playPause", "deck": 1], ["app": ["surface": 1, "action": "Moonwalk"] as [String: Any]]])
    }

    func testAFileThatIsNoDashboardIsKeptAside() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let store = DashboardStore(url: url, delay: 60)
        XCTAssertEqual(store.profiles[0].controls, [])
        store.profiles[0].set([control(0, 0)])
        store.flush()
        XCTAssertEqual(DashboardStore(url: url).profiles[0].controls.count, 1)
        let kept = url.deletingLastPathComponent().appendingPathComponent("dashboard.unreadable.json")
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "not json")
    }

    func testControlsOnTopOfAnotherAreMovedApart() throws {
        let controls = [control(0, 0, 2, 2), control(1, 1), control(-3, 0), control(5, 5)]
        let separated = controls.separated
        XCTAssertEqual(separated.map(\.id), controls.map(\.id))
        XCTAssertEqual(separated[0].place, controls[0].place)
        XCTAssertEqual(separated[3].place, controls[3].place)
        for control in separated { XCTAssertTrue(separated.isFree(control.place, except: [control.id])) }
    }

    /// A turning knob is written at most once each `delay`, with the last value.
    func testValuesAreWrittenTogether() throws {
        let store = DashboardStore(url: url, delay: 60)
        let knob = control(0, 0)
        store.profiles[0].set([knob])
        for step in 1...100 { store.profiles[0].setValue(Float(step) / 100, of: knob.id) }
        XCTAssertEqual(store.writeCount, 0)
        store.flush()
        XCTAssertEqual(store.writeCount, 1)
        XCTAssertEqual(DashboardStore(url: url).profiles[0].controls.first?.value, 1)
        store.profiles[0].setValue(1, of: knob.id)
        store.flush()
        XCTAssertEqual(store.writeCount, 1, "nothing changed")
    }
}
