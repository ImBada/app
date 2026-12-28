import XCTest

/// The Clips window's tabs and clips, and their file.
final class ClipLibraryTests: XCTestCase {
    private static let suite = "ClipLibraryTests"
    private var defaults: UserDefaults!
    private var url: URL!
    private var library: ClipLibrary!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: Self.suite)
        defaults.removePersistentDomain(forName: Self.suite)
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/clips.json")
        library = ClipLibrary(url: url, defaults: defaults)
    }

    override func tearDown() {
        library = nil
        FXStorage.flush()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        defaults.removePersistentDomain(forName: Self.suite)
        super.tearDown()
    }

    private func reloaded() -> ClipLibrary {
        FXStorage.flush()
        return ClipLibrary(url: url, defaults: defaults)
    }

    private func clip(_ name: String) -> Clip { Clip(name: name, file: CueFile(missing: URL(fileURLWithPath: "/tmp/\(name).mp4"))) }
    private var names: [String] { library.tabs.map(\.name) }
    private func clips(_ tab: UUID) -> [String] { library.tab(tab)?.clips.map(\.name) ?? [] }

    func testThereIsAlwaysABank() {
        XCTAssertEqual(names, ["Bank 1"])
        XCTAssertEqual(library.selected.kind, .bank)
        let first = library.selectedID
        library.deleteTab(first)
        XCTAssertEqual(names, ["Bank 1"])
        XCTAssertNotEqual(library.selectedID, first)
    }

    func testTabsAreAddedCopiedMovedAndDeleted() throws {
        let one = library.selectedID
        library.add([clip("a")], to: one)
        library.setDeck(2, of: one)
        let two = library.addTab()
        XCTAssertEqual(names, ["Bank 1", "Bank 2"])
        XCTAssertEqual(library.selectedID, two)
        let copy = try XCTUnwrap(library.duplicateTab(one))
        XCTAssertEqual(names, ["Bank 1", "Bank 1 2", "Bank 2"])
        XCTAssertEqual(library.selectedID, copy)
        XCTAssertEqual(library.tab(copy)?.deck, 2)
        XCTAssertEqual(clips(copy), ["a"])
        XCTAssertNotEqual(library.tab(copy)?.clips[0].id, library.tab(one)?.clips[0].id)

        library.renameTab(copy, to: " Loops ")
        library.renameTab(two, to: "loops")
        XCTAssertEqual(names, ["Bank 1", "Loops", "Bank 2"], "A name is taken once")
        library.moveTab(two, to: 0)
        XCTAssertEqual(names, ["Bank 2", "Bank 1", "Loops"])
        library.moveTab(two, to: 3)
        XCTAssertEqual(names, ["Bank 1", "Loops", "Bank 2"])

        library.select(offset: 1)
        XCTAssertEqual(library.selectedID, two)
        library.select(offset: 1)
        XCTAssertEqual(library.selectedID, one, "Round and round")
        library.select(offset: -1)
        XCTAssertEqual(library.selectedID, two)
        library.deleteTab(two)
        XCTAssertEqual(library.selectedID, copy, "The last one, in its place")
    }

    func testClipsGoWhereTheyAreDropped() throws {
        let one = library.selectedID
        library.add([clip("a"), clip("b"), clip("c")], to: one)
        library.add([clip("x")], to: one, at: .bank(1))
        XCTAssertEqual(clips(one), ["a", "x", "b", "c"])
        let x = library.selected.clips[1].id
        library.move(x, to: one, at: .bank(4))
        XCTAssertEqual(clips(one), ["a", "b", "c", "x"])
        library.move(x, to: one, at: .bank(3))
        XCTAssertEqual(clips(one), ["a", "b", "c", "x"], "Before itself")
        library.move(x, to: one, at: .bank(0))
        XCTAssertEqual(clips(one), ["x", "a", "b", "c"])
        let two = library.addTab()
        library.move(x, to: two)
        XCTAssertEqual(clips(one), ["a", "b", "c"])
        XCTAssertEqual(clips(two), ["x"])
        XCTAssertEqual(library.tab(of: x)?.id, two)
        library.move(x, to: one, at: .bank(0))
        XCTAssertEqual(clips(one), ["x", "a", "b", "c"], "To the same place of another tab")
        XCTAssertEqual(clips(two), [])
        library.remove(x)
        XCTAssertEqual(clips(one), ["a", "b", "c"])
    }

    private func row(_ deck: Int, _ tab: UUID? = nil) -> [String?] {
        (library.tab(tab ?? library.selectedID)?.row(of: deck)?.clips ?? []).map { $0?.name }
    }

    func testAMatrixHasARowForEachDeck() {
        let matrix = library.addTab(.matrix, rows: [1, 101, 2])
        XCTAssertEqual(names, ["Bank 1", "Matrix 1"])
        XCTAssertEqual(library.selected.rows.map(\.deck), [101, 2, 1], "From the top, as they lie over each other")
        XCTAssertEqual(library.selected.columns, 6)
        XCTAssertEqual(row(1), Array(repeating: nil, count: 6))
        XCTAssertEqual(library.selected.allClips.count, 0)
        library.addRow(102, to: matrix)
        library.addRow(3, to: matrix)
        library.addRow(3, to: matrix)
        XCTAssertEqual(library.selected.rows.map(\.deck), [102, 101, 3, 2, 1])
        library.removeRow(2, from: matrix)
        XCTAssertEqual(library.selected.rows.map(\.deck), [102, 101, 3, 1])

        library.add([clip("a")], to: matrix, at: .matrix(deck: 1, column: 0))
        library.addColumn(to: matrix, at: 0)
        XCTAssertEqual(row(1), [nil, "a", nil, nil, nil, nil, nil])
        library.addColumn(to: matrix)
        XCTAssertEqual(library.selected.columns, 8)
        library.removeColumn(0, from: matrix)
        XCTAssertEqual(row(1).first, "a")
        library.removeColumn(0, from: matrix)
        XCTAssertEqual(library.selected.allClips.count, 0)
        for _ in 0..<10 { library.removeColumn(0, from: matrix) }
        XCTAssertEqual(library.selected.columns, 1, "The last one stays")
    }

    func testClipsHaveTheirPlaceInAMatrix() throws {
        let bank = library.selectedID
        library.add([clip("b")], to: bank)
        let matrix = library.addTab(.matrix, rows: [1, 2])
        library.add([clip("x")], to: matrix)
        library.add([clip("x")], to: matrix, at: .bank(0))
        library.add([clip("x")], to: matrix, at: .matrix(deck: 3, column: 0))
        XCTAssertEqual(library.selected.allClips.count, 0, "Not without a place that is there")
        library.add([clip("a")], to: matrix, at: .matrix(deck: 1, column: 1))
        // The first takes the place, the others the free ones after it.
        library.add([clip("c"), clip("d"), clip("e")], to: matrix, at: .matrix(deck: 1, column: 0))
        XCTAssertEqual(row(1), ["c", "a", "d", "e", nil, nil])
        library.add([clip("f"), clip("g"), clip("h")], to: matrix, at: .matrix(deck: 1, column: 5))
        XCTAssertEqual(row(1), ["c", "a", "d", "e", nil, "f", "g", "h"])
        XCTAssertEqual(row(2).count, 8, "Every row has the new columns")

        // Within a Matrix the two change places.
        let a = try XCTUnwrap(library.selected.clip(at: .matrix(deck: 1, column: 1))).id
        library.move(a, to: matrix, at: .matrix(deck: 1, column: 0))
        XCTAssertEqual(row(1).prefix(2), ["a", "c"])
        library.move(a, to: matrix, at: .matrix(deck: 2, column: 3))
        XCTAssertEqual(row(1).prefix(2), [nil, "c"])
        XCTAssertEqual(library.selected.place(of: a), .matrix(deck: 2, column: 3))
        library.move(a, to: matrix, at: .matrix(deck: 2, column: 3))
        library.move(a, to: matrix)
        XCTAssertEqual(library.selected.place(of: a), .matrix(deck: 2, column: 3))

        // From elsewhere it takes the place.
        let b = try XCTUnwrap(library.tab(bank)?.clips.first).id
        library.move(b, to: matrix, at: .matrix(deck: 2, column: 3))
        XCTAssertEqual(row(2)[3], "b")
        XCTAssertNil(library.clip(a))
        XCTAssertEqual(clips(bank), [])
        library.move(b, to: bank)
        XCTAssertEqual(clips(bank), ["b"])
        XCTAssertNil(row(2)[3])

        library.editClip(try XCTUnwrap(library.selected.clip(at: .matrix(deck: 1, column: 1))).id) { $0.name = "C" }
        XCTAssertEqual(row(1)[1], "C")
        library.clear([.matrix(deck: 1, column: 1), .matrix(deck: 1, column: 2)], of: matrix)
        XCTAssertEqual(row(1), [nil, nil, nil, "e", nil, "f", "g", "h"])

        let copy = try XCTUnwrap(library.duplicateTab(matrix))
        XCTAssertEqual(names, ["Bank 1", "Matrix 1", "Matrix 1 2"])
        XCTAssertEqual(row(1, copy), row(1, matrix))
        XCTAssertTrue(Set(library.tab(copy)!.allClips.map(\.id)).isDisjoint(with: library.tab(matrix)!.allClips.map(\.id)))
        XCTAssertEqual(reloaded().tabs, library.tabs)

        let e = try XCTUnwrap(library.tab(matrix)?.clip(at: .matrix(deck: 1, column: 3))).id
        library.move(e, to: copy, at: .matrix(deck: 1, column: 3))
        XCTAssertEqual(library.tab(copy)?.clip(at: .matrix(deck: 1, column: 3))?.id, e, "To the same place of another one")
        XCTAssertNil(library.tab(matrix)?.clip(at: .matrix(deck: 1, column: 3)))
    }

    /// The columns of a row that was written with fewer are there too.
    func testRowsOfAnotherLengthAreFilledUp() throws {
        let clip = try JSONSerialization.jsonObject(with: JSONEncoder().encode(clip("a")))
        let record: [String: Any] = ["id": UUID().uuidString, "kind": "matrix", "name": "Show", "columns": 2,
                                     "rows": [["deck": 1, "clips": [clip, NSNull(), clip]], ["deck": 2, "clips": []]]]
        let tab = try JSONDecoder().decode(ClipTab.self, from: JSONSerialization.data(withJSONObject: record))
        XCTAssertEqual(tab.columns, 3)
        XCTAssertEqual(tab.rows.map(\.clips.count), [3, 3])
        XCTAssertEqual(tab.placedClips.map(\.place), [.matrix(deck: 1, column: 0), .matrix(deck: 1, column: 2)])
    }

    func testEverythingIsThereAfterARelaunch() throws {
        let one = library.selectedID
        var web = Clip(webURL: try XCTUnwrap(URL(string: "https://example.com/watch")))
        web.isLooping = false
        web.pictureTime = 3.5
        library.add([clip("a"), web], to: one)
        library.setDeck(101, of: one)
        library.addTab()
        library.select(one)
        let again = reloaded()
        XCTAssertEqual(again.tabs, library.tabs)
        XCTAssertEqual(again.selectedID, one)
        XCTAssertEqual(again.clip(web.id)?.title, "example.com", "Until its title is known")
    }

    /// One of a kind that a later build has.
    func testATabThatCannotBeReadStays() throws {
        library.add([clip("a")], to: library.selectedID)
        FXStorage.flush()
        var file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var tabs = try XCTUnwrap(file["tabs"] as? [[String: Any]])
        tabs.append(["id": UUID().uuidString, "kind": "timeline", "name": "Show", "rows": [1, 2]])
        file["tabs"] = tabs
        try JSONSerialization.data(withJSONObject: file).write(to: url)

        library = reloaded()
        XCTAssertEqual(names, ["Bank 1"])
        XCTAssertEqual(library.records.count, 2, "In layouts too")
        library.addTab()
        FXStorage.flush()
        file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        tabs = try XCTUnwrap(file["tabs"] as? [[String: Any]])
        XCTAssertEqual(tabs.last?["rows"] as? [Int], [1, 2])
    }

    func testADamagedFileIsKeptBesideTheNewOne() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: url)
        library = reloaded()
        XCTAssertEqual(names, ["Bank 1"])
        let kept = url.deletingPathExtension().appendingPathExtension("unreadable.json")
        XCTAssertEqual(try Data(contentsOf: kept), Data("{".utf8))
    }

    /// Written out: they are in users' mappings and layouts.
    func testMappingTargetsKeepTheirNames() throws {
        let id = UUID()
        let all: [(ClipMappingTarget, String)] = [
            (.place(.bank(4)), "bank/4"), (.place(.matrix(deck: 101, column: 4)), "matrix/101/4"), (.column(2), "column/2"),
            (.tab(id), "tab/\(id.uuidString)"), (.previousTab, "previousTab"), (.nextTab, "nextTab"), (.deck(101), "deck/101"),
        ]
        for (target, text) in all {
            XCTAssertEqual(target.rawValue, text)
            XCTAssertEqual(ClipMappingTarget(rawValue: text), target)
            let map = MIDIMap(target: .clip(target), channel: 0, noteOrCC: 36, isCC: false, deviceID: 0, deviceName: MIDIMap.allDevicesName)
            XCTAssertEqual(try JSONDecoder().decode(MIDIMap.self, from: JSONEncoder().encode(map)).target, .clip(target))
        }
        for text in ["", "bank", "bank/-1", "bank/x", "tab/1", "matrix/1", "matrix/1/-2", "column/x"] { XCTAssertNil(ClipMappingTarget(rawValue: text), text) }
        XCTAssertEqual(ClipMappingTarget.place(.bank(4)).name, "Bank · 5")
        XCTAssertEqual(ClipMappingTarget.place(.matrix(deck: 101, column: 4)).name, "Matrix · Mini 1 · 5")
        XCTAssertEqual(ClipMappingTarget.column(2).name, "Matrix · Column 3")
        XCTAssertEqual(ClipMappingTarget.deck(102).name, "To · Mini 2")
        XCTAssertEqual(all.map(\.0).sorted().map(\.rawValue), ["bank/4", "deck/101", "matrix/101/4", "column/2", "previousTab", "nextTab", "tab/\(id.uuidString)"])
    }
}
