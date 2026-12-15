import XCTest

/// Presets as files of their own: exporting, importing, and what an import
/// does with taken names and IDs, effects from later builds and bad files.
@MainActor
final class FXPresetFileTests: XCTestCase {
    private var directory: URL!
    private var files: URL { directory.appendingPathComponent("Files", isDirectory: true) }

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-FXPresetFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func library(_ name: String = "Library") -> FXPresetLibrary {
        FXPresetLibrary(directory: directory.appendingPathComponent(name, isDirectory: true))
    }

    private func sampleChain() throws -> FXChain {
        FXChain([
            FXInstance(try XCTUnwrap(FXDefinition.byID["blur"]), parameters: ["radius": .slider(0.05)]),
            FXInstance(try XCTUnwrap(FXDefinition.byID["glow"]), enabled: false, mix: 0.5, blendMode: .add),
        ])
    }

    private func file(_ name: String, _ contents: String) throws -> URL {
        let url = files.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func export(_ id: UUID, from library: FXPresetLibrary, as name: String) throws -> URL {
        let url = files.appendingPathComponent(name)
        let done = expectation(description: "exported")
        var failure: Error?
        FXPresetTransfer.export(id, from: library, to: url) { error in
            failure = error
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertNil(failure)
        return url
    }

    private func importFiles(_ urls: [URL], into library: FXPresetLibrary) -> FXPresetTransfer.ImportReport {
        let done = expectation(description: "imported")
        var report = FXPresetTransfer.ImportReport()
        FXPresetTransfer.importFiles(urls, into: library) {
            report = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        return report
    }

    // MARK: - Round trip

    func testAnExportedPresetImportsAsTheSameChainWithItsID() throws {
        let source = library("Source")
        let wash = try source.save(named: "Wash", chain: try sampleChain())
        let url = try export(wash.id, from: source, as: "Wash.vjdeckfx")

        let exported = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(exported["formatVersion"] as? Int, FXPreset.formatVersion)
        XCTAssertEqual(exported["id"] as? String, wash.id.uuidString)
        XCTAssertEqual(exported["name"] as? String, "Wash")

        // Another Mac, or the same one after the preset was deleted.
        source.delete(wash.id)
        for target in [library("Other Mac"), source] {
            let report = importFiles([url], into: target)
            XCTAssertEqual(report.imported.map(\.preset.name), ["Wash"])
            XCTAssertNil(report.imported.first?.renamedFrom)
            XCTAssertTrue(report.failures.isEmpty)
            let imported = try XCTUnwrap(target.preset(id: wash.id), "the ID is kept, so mappings find it")
            XCTAssertTrue(imported.chain.hasSameContent(as: try sampleChain()))
        }
        FXStorage.flush()
        let reread = library("Other Mac")
        XCTAssertEqual(reread.presets.map(\.name), ["Wash"])
        XCTAssertTrue(try XCTUnwrap(reread.preset(id: wash.id)).chain.hasSameContent(as: try sampleChain()))
    }

    func testTheLibrarysOwnJSONFilesImportToo() throws {
        let source = library("Source")
        let wash = try source.save(named: "Wash", chain: try sampleChain())
        FXStorage.flush()
        let target = library("Target")
        XCTAssertEqual(importFiles([source.url(for: wash.id)], into: target).imported.map(\.preset.id), [wash.id])
    }

    // MARK: - Names and IDs

    func testATakenNameGetsANumberAndNothingIsOverwritten() throws {
        let target = library()
        let original = try target.save(named: "Wash", chain: FXChain())
        try target.save(named: "Wash 2", chain: FXChain())
        let url = try file("Wash.vjdeckfx", """
            {"formatVersion": 1, "id": "\(UUID().uuidString)", "name": "wash",
             "chain": {"formatVersion": 1, "effects": [{"kindID": "invert"}]}}
            """)

        let report = importFiles([url], into: target)
        XCTAssertEqual(report.imported.map(\.preset.name), ["wash 3"])
        XCTAssertEqual(report.imported.first?.renamedFrom, "wash")
        XCTAssertTrue(report.details.contains("“wash” was imported as “wash 3”"))
        XCTAssertTrue(try XCTUnwrap(target.preset(id: original.id)).chain.effects.isEmpty, "the existing preset is unchanged")
        XCTAssertEqual(target.presets.map(\.name), ["Wash", "Wash 2", "wash 3"])
    }

    func testANameOfAPresetFromALaterBuildIsTakenToo() throws {
        let target = library()
        let presets = target.directory
        try FileManager.default.createDirectory(at: presets, withIntermediateDirectories: true)
        let futureID = UUID()
        try Data("""
            {"formatVersion": 2, "id": "\(futureID.uuidString)", "name": "Future"}
            """.utf8).write(to: target.url(for: futureID))
        target.reload()
        let url = try file("Future.vjdeckfx", """
            {"formatVersion": 1, "id": "\(futureID.uuidString)", "name": "Future",
             "chain": {"formatVersion": 1, "effects": []}}
            """)
        let futureBytes = try Data(contentsOf: target.url(for: futureID))

        let imported = try XCTUnwrap(importFiles([url], into: target).imported.first?.preset)
        XCTAssertEqual(imported.name, "Future 2")
        XCTAssertNotEqual(imported.id, futureID, "the later build's file keeps its ID")
        FXStorage.flush()
        XCTAssertEqual(try Data(contentsOf: target.url(for: futureID)), futureBytes)
    }

    func testATakenIDGetsANewOneAndTheSamePresetIsNotImportedTwice() throws {
        let source = library("Source")
        let wash = try source.save(named: "Wash", chain: try sampleChain())
        let url = try export(wash.id, from: source, as: "Wash.vjdeckfx")

        var report = importFiles([url], into: source)
        XCTAssertTrue(report.imported.isEmpty)
        XCTAssertEqual(report.alreadyPresent, ["Wash"])
        XCTAssertEqual(report.title, "Already Imported")
        XCTAssertEqual(source.presets.count, 1)

        source.overwrite(wash.id, with: FXChain())
        report = importFiles([url], into: source)
        let copy = try XCTUnwrap(report.imported.first?.preset)
        XCTAssertNotEqual(copy.id, wash.id)
        XCTAssertEqual(copy.name, "Wash 2")
        XCTAssertTrue(copy.chain.hasSameContent(as: try sampleChain()))
        XCTAssertTrue(try XCTUnwrap(source.preset(id: wash.id)).chain.effects.isEmpty)
    }

    func testAFileWithoutAnIDOrNameTakesANewIDAndItsFileName() throws {
        let url = try file("Night Drive.json", """
            {"formatVersion": 1, "name": "  ", "chain": {"formatVersion": 1, "effects": []}}
            """)
        let target = library()
        let imported = try XCTUnwrap(importFiles([url], into: target).imported.first?.preset)
        XCTAssertEqual(imported.name, "Night Drive")
        FXStorage.flush()
        XCTAssertEqual(library().preset(id: imported.id)?.name, "Night Drive")
    }

    func testAFileWithNoUsableNameIsAnImportedPreset() throws {
        let url = try file("   .vjdeckfx", """
            {"formatVersion": 1, "chain": {"formatVersion": 1, "effects": []}}
            """)
        let report = importFiles([url], into: library())
        XCTAssertEqual(report.imported.map(\.preset.name), ["Imported Preset"])
        XCTAssertNil(report.imported.first?.renamedFrom)
        XCTAssertEqual(report.details, "")
    }

    func testFilesInOneImportThatShareANameEachGetTheirOwn() throws {
        let contents = """
            {"formatVersion": 1, "name": "Wash", "chain": {"formatVersion": 1, "effects": []}}
            """
        let first = try file("A.vjdeckfx", contents)
        let second = try file("B.vjdeckfx", contents)
        let report = importFiles([first, second], into: library())
        XCTAssertEqual(report.imported.map(\.preset.name), ["Wash", "Wash 2"])
        XCTAssertEqual(report.imported.map(\.renamedFrom), [nil, "Wash"])
    }

    func testALaterBuildsFileNamedInLowercaseKeepsItsID() throws {
        let target = library()
        try FileManager.default.createDirectory(at: target.directory, withIntermediateDirectories: true)
        let futureID = UUID()
        let futureJSON = #"{"formatVersion": 2, "name": "Future"}"#
        let futureFile = target.directory.appendingPathComponent(futureID.uuidString.lowercased() + ".json")
        try Data(futureJSON.utf8).write(to: futureFile)
        target.reload()
        let url = try file("Other.vjdeckfx", """
            {"formatVersion": 1, "id": "\(futureID.uuidString.lowercased())", "name": "Other",
             "chain": {"formatVersion": 1, "effects": []}}
            """)

        let imported = try XCTUnwrap(importFiles([url], into: target).imported.first?.preset)
        XCTAssertNotEqual(imported.id, futureID)
        FXStorage.flush()
        XCTAssertEqual(try String(contentsOf: futureFile, encoding: .utf8), futureJSON)
    }

    func testOnlyRegularFilesWithinTheSizeLimitAreRead() throws {
        let big = files.appendingPathComponent("Big.vjdeckfx")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: nil))
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(FXPresetFile.maximumSize + 1))
        try handle.close()
        let link = files.appendingPathComponent("Link.vjdeckfx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: big)
        let folder = files.appendingPathComponent("Folder.json", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let good = try file("Good.vjdeckfx", """
            {"formatVersion": 1, "name": "Good", "chain": {"formatVersion": 1, "effects": []}}
            """)
        let goodLink = files.appendingPathComponent("Good Link.vjdeckfx")
        try FileManager.default.createSymbolicLink(at: goodLink, withDestinationURL: good)

        let report = importFiles([big, link, folder, goodLink], into: library())
        XCTAssertEqual(report.failures.map(\.fileName), ["Big.vjdeckfx", "Link.vjdeckfx", "Folder.json"])
        XCTAssertEqual(report.failures.map(\.problem), [.unreadable, .unreadable, .unreadable])
        XCTAssertEqual(report.imported.map(\.preset.name), ["Good"], "a link to a preset still imports")
    }

    // MARK: - What a build cannot read

    func testEffectsThisBuildCannotUseAreKeptAndCounted() throws {
        let url = try file("Later.vjdeckfx", """
            {"formatVersion": 1, "id": "\(UUID().uuidString)", "name": "Later", "tags": ["club"],
             "chain": {"formatVersion": 1, "effects": [
               {"kindID": "sparkle-from-the-future", "parameters": {"glint": 3}},
               {"kindID": "blur", "parameters": {"radius": {"slider": {"_0": 0.05}}}},
               42
             ]}}
            """)
        let target = library()
        let report = importFiles([url], into: target)
        let imported = try XCTUnwrap(report.imported.first?.preset)
        XCTAssertEqual(imported.chain.effects.map(\.kindID), ["blur"])
        XCTAssertEqual(imported.chain.unknownEffects.count, 1)
        XCTAssertEqual(report.unusableEffects.map(\.count), [2])
        XCTAssertTrue(report.details.contains("“Later” has 2 effects this version of VJDeck cannot use."))

        // Exported again, the effect from the later build and the unknown field go along.
        let again = try export(imported.id, from: target, as: "Again.vjdeckfx")
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: again)) as? [String: Any])
        XCTAssertEqual(record["tags"] as? [String], ["club"])
        let effects = try XCTUnwrap((record["chain"] as? [String: Any])?["effects"] as? [Any])
        XCTAssertEqual(effects.compactMap { ($0 as? [String: Any])?["kindID"] as? String },
                       ["sparkle-from-the-future", "blur"])
    }

    func testBadFilesAreReportedAndTheOthersStillImport() throws {
        let good = try file("Good.vjdeckfx", """
            {"formatVersion": 1, "name": "Good", "chain": {"formatVersion": 1, "effects": []}}
            """)
        let broken = try file("Broken.vjdeckfx", "{\"formatVersion\": 1, \"name\": ")
        let text = try file("Notes.json", "just words")
        let other = try file("Settings.json", "{\"volume\": 3}")
        let newer = try file("Newer.vjdeckfx", """
            {"formatVersion": 2, "name": "Newer", "layers": []}
            """)
        let newerChain = try file("Newer Chain.vjdeckfx", """
            {"formatVersion": 1, "name": "Newer Chain", "chain": {"formatVersion": 2, "effects": []}}
            """)
        let missing = files.appendingPathComponent("Missing.vjdeckfx")
        let target = library()

        let report = importFiles([broken, text, good, other, newer, newerChain, missing], into: target)
        XCTAssertEqual(report.imported.map(\.preset.name), ["Good"])
        XCTAssertEqual(report.failures.map(\.fileName), ["Broken.vjdeckfx", "Notes.json", "Settings.json",
                                                         "Newer.vjdeckfx", "Newer Chain.vjdeckfx", "Missing.vjdeckfx"])
        XCTAssertEqual(report.failures.map(\.problem), [.unreadable, .unreadable, .notAPreset, .newer, .newer, .unreadable])
        XCTAssertEqual(report.title, "Imported 1 of 7 Presets")
        XCTAssertTrue(report.details.contains("“Newer.vjdeckfx” was made by a newer version of VJDeck."))
        XCTAssertTrue(report.details.contains("“Settings.json” is not an effect preset."))
        XCTAssertTrue(report.details.contains("“Broken.vjdeckfx” could not be read."))
        XCTAssertEqual(target.presets.map(\.name), ["Good"])

        XCTAssertEqual(importFiles([broken], into: target).title, "No Presets Imported")
    }

    func testLongReportsCountTheLinesTheyDoNotList() {
        var report = FXPresetTransfer.ImportReport()
        report.failures = (1...12).map { ("\($0).json", .unreadable) }
        let lines = report.details.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, FXPresetTransfer.ImportReport.maximumDetails)
        XCTAssertEqual(lines.last, "And 3 more.")
    }

    // MARK: - Exporting every preset

    func testExportAllWritesAFileEachAndReplacesNone() throws {
        let source = library()
        try source.save(named: "Wash", chain: try sampleChain())
        try source.save(named: "Dark/Light", chain: FXChain())
        try source.save(named: "Dark:Light", chain: FXChain())
        let existing = try file("Wash.vjdeckfx", "mine")

        let done = expectation(description: "exported")
        var failed: [String] = ["not called"]
        FXPresetTransfer.exportAll(from: source, to: files) {
            failed = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(failed, [])
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "mine")
        let names = try FileManager.default.contentsOfDirectory(atPath: files.path).sorted()
        XCTAssertEqual(names, ["Dark-Light 2.vjdeckfx", "Dark-Light.vjdeckfx", "Wash 2.vjdeckfx", "Wash.vjdeckfx"])

        let target = library("Target")
        let urls = names.filter { $0 != "Wash.vjdeckfx" }.map(files.appendingPathComponent)
        XCTAssertEqual(importFiles(urls, into: target).title, "Imported 3 Presets")
        XCTAssertEqual(Set(target.presets.map(\.id)), Set(source.presets.map(\.id)))
    }

    func testFileNamesKeepThePresetNameWhereFinderCan() {
        XCTAssertEqual(FXPresetFile.fileName(for: "Wash"), "Wash.vjdeckfx")
        XCTAssertEqual(FXPresetFile.fileName(for: "A/B: C"), "A-B- C.vjdeckfx")
        XCTAssertEqual(FXPresetFile.fileName(for: "..hidden"), "hidden.vjdeckfx")
        XCTAssertEqual(FXPresetFile.fileName(for: "..."), "Preset.vjdeckfx")
        XCTAssertEqual(FXPresetFile.fileName(for: ". .hidden"), "hidden.vjdeckfx")
        XCTAssertEqual(FXPresetFile.fileName(for: ". ."), "Preset.vjdeckfx")
        XCTAssertTrue(FXPresetFile.isImportable(URL(fileURLWithPath: "/tmp/A.VJDECKFX")))
        XCTAssertTrue(FXPresetFile.isImportable(URL(fileURLWithPath: "/tmp/A.json")))
        XCTAssertFalse(FXPresetFile.isImportable(URL(fileURLWithPath: "/tmp/A.mov")))
    }
}
