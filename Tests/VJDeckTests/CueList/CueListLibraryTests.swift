import XCTest

@MainActor
final class CueListLibraryTests: XCTestCase {
    private var directory: URL!
    private var url: URL { directory.appendingPathComponent("cue-lists.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        FXStorage.flush()
        try FileManager.default.removeItem(at: directory)
    }

    private func everyCue() throws -> [Cue] {
        let media = directory.appendingPathComponent("Opening.mp4")
        try Data([1]).write(to: media)
        let targets: [CueTarget] = [.deck(3), .master, .abLayer, .layer(2), .layer(104), .effects(.master), .effects(.deck(1)), .effects(.deck(101))]
        var cues = try targets.flatMap { target in
            try target.kinds.map { kind in
                var cue = Cue(time: 86_399.5, target: target, kind: kind)
                cue.name = "\(target.title) \(kind.title)"
                if kind.usesFile { cue.file = try CueFile(url: media) }
                if kind == .hotCue { cue.hotCue = 8 }
                if kind == .opacity { cue.opacity = 0.25 }
                if case .effects = target, kind == .on { cue.effect = CueEffect(kindID: "blur", number: 2) }
                if kind == .preset { cue.preset = CuePreset(id: UUID(), name: "Glow") }
                return cue
            }
        }
        for length in CueLength.all {
            var cue = Cue(time: 1, target: .master, kind: .fadeToB)
            cue.length = length
            cue.isOn = false
            cues.append(cue)
        }
        cues.append(Cue(time: 0, target: .effects(.master)))
        return cues
    }

    func testEveryCueIsSaved() throws {
        let library = CueListLibrary(url: url)
        var list = library.selected
        list.cues = try everyCue()
        list.source = .timeOfDay
        list.dayStart = 12 * 3600
        list.loadAhead = 30
        library.update(list)
        try library.add(named: "Another", source: .generated)
        library.select(list.id)
        FXStorage.flush()
        let loaded = CueListLibrary(url: url)
        XCTAssertEqual(loaded.selected, list)
        XCTAssertEqual(loaded.lists.map(\.name), ["List 1", "Another"])
        XCTAssertEqual(loaded.selected.cues[0].file?.resolve()?.lastPathComponent, "Opening.mp4")
    }

    func testAMovedFileIsFoundAndADeletedOneIsNot() throws {
        let media = directory.appendingPathComponent("a.mp4")
        try Data([1]).write(to: media)
        let file = try CueFile(url: media)
        let moved = directory.appendingPathComponent("b.mp4")
        try FileManager.default.moveItem(at: media, to: moved)
        XCTAssertEqual(file.resolve()?.lastPathComponent, "b.mp4")
        try FileManager.default.removeItem(at: moved)
        XCTAssertNil(file.resolve())
    }

    /// A later build's list is not shown, and is not lost either.
    func testAListThisBuildCannotReadStaysInTheFile() throws {
        let library = CueListLibrary(url: url)
        library.update(library.selected.with { $0.cues = [Cue(time: 1)] })
        FXStorage.flush()
        var file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var lists = try XCTUnwrap(file["lists"] as? [[String: Any]])
        var later = lists[0]
        later["id"] = UUID().uuidString
        later["name"] = "Later"
        later["cues"] = [["id": UUID().uuidString, "time": 1, "target": "laser", "action": "pew"]]
        lists.append(later)
        file["lists"] = lists
        try JSONSerialization.data(withJSONObject: file).write(to: url)

        let loaded = CueListLibrary(url: url)
        XCTAssertEqual(loaded.lists.map(\.name), ["List 1"])
        try loaded.rename(loaded.selectedID, to: "Mine")
        FXStorage.flush()
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual((written["lists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }, ["Mine", "Later"])
    }

    func testAnUnreadableFileIsKeptBesideTheNewOne() throws {
        try Data("not json".utf8).write(to: url)
        let library = CueListLibrary(url: url)
        XCTAssertEqual(library.lists.count, 1)
        try library.rename(library.selectedID, to: "New")
        FXStorage.flush()
        XCTAssertEqual(CueListLibrary(url: url).selected.name, "New")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("cue-lists.unreadable.json"), encoding: .utf8), "not json")
    }

    func testChangingTheTargetKeepsAnActionItHas() {
        var cue = Cue(time: 0, target: .deck(1), kind: .hotCue)
        cue.setTarget(.deck(2))
        XCTAssertEqual(cue.kind, .hotCue)
        cue.setTarget(.master)
        XCTAssertEqual(cue.kind, .fadeToA)
        cue.setKind(.opacity)
        cue.setTarget(.layer(101))
        XCTAssertEqual(cue.kind, .opacity)
        cue.setKind(.play)
        XCTAssertEqual(cue.kind, .opacity, "a layer does not play")
        XCTAssertEqual(cue.title, "Opacity 100%")
    }
}

private extension CueList {
    func with(_ change: (inout CueList) -> Void) -> CueList {
        var copy = self
        change(&copy)
        return copy
    }
}
