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
        library.add([clip("x")], to: one, at: 1)
        XCTAssertEqual(clips(one), ["a", "x", "b", "c"])
        let x = library.selected.clips[1].id
        library.move(x, to: one, at: 4)
        XCTAssertEqual(clips(one), ["a", "b", "c", "x"])
        library.move(x, to: one, at: 3)
        XCTAssertEqual(clips(one), ["a", "b", "c", "x"], "Before itself")
        library.move(x, to: one, at: 0)
        XCTAssertEqual(clips(one), ["x", "a", "b", "c"])
        let two = library.addTab()
        library.move(x, to: two)
        XCTAssertEqual(clips(one), ["a", "b", "c"])
        XCTAssertEqual(clips(two), ["x"])
        XCTAssertEqual(library.tab(of: x)?.id, two)
        library.remove(x)
        XCTAssertEqual(clips(two), [])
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
        tabs.append(["id": UUID().uuidString, "kind": "matrix", "name": "Show", "rows": [1, 2]])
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
            (.bank(4), "bank/4"), (.tab(id), "tab/\(id.uuidString)"), (.previousTab, "previousTab"), (.nextTab, "nextTab"), (.deck(101), "deck/101"),
        ]
        for (target, text) in all {
            XCTAssertEqual(target.rawValue, text)
            XCTAssertEqual(ClipMappingTarget(rawValue: text), target)
            let map = MIDIMap(target: .clip(target), channel: 0, noteOrCC: 36, isCC: false, deviceID: 0, deviceName: MIDIMap.allDevicesName)
            XCTAssertEqual(try JSONDecoder().decode(MIDIMap.self, from: JSONEncoder().encode(map)).target, .clip(target))
        }
        for text in ["", "bank", "bank/-1", "bank/x", "tab/1", "matrix/1/2"] { XCTAssertNil(ClipMappingTarget(rawValue: text), text) }
        XCTAssertEqual(ClipMappingTarget.bank(4).name, "Bank · 5")
        XCTAssertEqual(ClipMappingTarget.deck(102).name, "To · Mini 2")
        XCTAssertEqual(all.map(\.0).sorted().map(\.rawValue), ["bank/4", "deck/101", "previousTab", "nextTab", "tab/\(id.uuidString)"])
    }
}
