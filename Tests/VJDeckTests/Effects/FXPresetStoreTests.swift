import XCTest

/// Preset files and the autosaved chains: names, reading what can be read,
/// files from later builds, and how often the autosave writes.
@MainActor
final class FXPresetStoreTests: XCTestCase {
    private var directory: URL!
    private var presetsDirectory: URL { directory.appendingPathComponent("Effect Presets", isDirectory: true) }
    private var autosaveURL: URL { directory.appendingPathComponent("effect-chains.json") }

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-FXPresetStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: presetsDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func definition(_ id: String) throws -> FXDefinition {
        try XCTUnwrap(FXDefinition.byID[id])
    }

    private func sampleChain() throws -> FXChain {
        FXChain([
            FXInstance(try definition("blur"), parameters: ["radius": .slider(0.05)]),
            FXInstance(try definition("glow"), enabled: false, mix: 0.5, blendMode: .add),
        ])
    }

    private func writePreset(_ json: String, id: UUID = UUID()) throws -> URL {
        let url = presetsDirectory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
        try Data(json.utf8).write(to: url)
        return url
    }

    private func json(at url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    /// Every effect record of the tolerance fixture. Only Blur, Glow, RGB Shift
    /// and Invert can be read; each takes defaults where its record is wrong.
    private static let tolerantEffects = """
        [
          {"kindID": "sparkle-from-the-future", "enabled": true, "mix": 1, "blendMode": 0, "parameters": {}},
          {"kindID": "blur", "id": "8A1E9F3C-1111-4C7A-9E43-2B7C2E3D4F50", "enabled": true, "mix": 0.75, "blendMode": 0,
           "parameters": {"radius": {"slider": {"_0": 0.05}}, "shimmer": {"slider": {"_0": 3}}}},
          {"kindID": "glow", "blendMode": 99, "parameters": {"intensity": {"slider": {"_0": 2}}}},
          {"kindID": "rgb-shift", "enabled": "yes", "mix": "half", "blendMode": "screen",
           "parameters": {"distance": {"toggle": {"_0": true}}, "angle": "big"}},
          {"kindID": "invert"},
          {"enabled": true},
          42
        ]
        """

    private func assertTolerantChain(_ chain: FXChain, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(chain.effects.map(\.kindID), ["blur", "glow", "rgb-shift", "invert"], file: file, line: line)
        guard chain.effects.count == 4 else { return }
        let blur = chain.effects[0]
        XCTAssertEqual(blur.id.uuidString, "8A1E9F3C-1111-4C7A-9E43-2B7C2E3D4F50", file: file, line: line)
        XCTAssertEqual(blur.mix, 0.75, file: file, line: line)
        XCTAssertEqual(blur.value(of: .parameter("radius")), 0.05, file: file, line: line)
        XCTAssertEqual(Set(blur.parameters.keys), ["radius"], "the unknown parameter is skipped", file: file, line: line)
        let glow = chain.effects[1]
        XCTAssertEqual(glow.blendMode, .normal, "a blend mode from a later build reads as Normal", file: file, line: line)
        XCTAssertTrue(glow.enabled, file: file, line: line)
        XCTAssertEqual(glow.mix, 1, file: file, line: line)
        XCTAssertEqual(glow.value(of: .parameter("intensity")), 2, file: file, line: line)
        let shift = chain.effects[2]
        XCTAssertTrue(shift.enabled, "On/Off of the wrong type takes the default", file: file, line: line)
        XCTAssertEqual(shift.mix, 1, file: file, line: line)
        XCTAssertEqual(shift.blendMode, .normal, file: file, line: line)
        XCTAssertEqual(shift.value(of: .parameter("distance")), 0.01, "a value of another type uses the default",
                       file: file, line: line)
        XCTAssertEqual(shift.value(of: .parameter("angle")), 0, file: file, line: line)
        let invert = chain.effects[3]
        XCTAssertTrue(invert.enabled, file: file, line: line)
        XCTAssertEqual(invert.mix, 1, file: file, line: line)
        XCTAssertEqual(invert.blendMode, .normal, file: file, line: line)
        XCTAssertTrue(invert.parameters.isEmpty, file: file, line: line)
    }

    // MARK: - Names

    func testPresetNamesAreTrimmedAndCompareWithoutCaseOrNormalization() throws {
        let library = FXPresetLibrary(directory: presetsDirectory)
        let chain = try sampleChain()
        XCTAssertEqual(library.problem(with: ""), .empty)
        XCTAssertEqual(library.problem(with: "  \n\t "), .empty)

        let wash = try library.save(named: "  Wash \n", chain: chain)
        XCTAssertEqual(wash.name, "Wash")
        XCTAssertEqual(library.problem(with: "wash"), .taken("Wash"))
        XCTAssertEqual(library.problem(with: " WASH "), .taken("Wash"))
        XCTAssertThrowsError(try library.save(named: "wAsH", chain: chain)) { error in
            XCTAssertEqual(error as? FXPresetNameProblem, .taken("Wash"))
        }
        XCTAssertThrowsError(try library.save(named: "   ", chain: chain)) { error in
            XCTAssertEqual(error as? FXPresetNameProblem, .empty)
        }

        // Precomposed é against e + combining acute, in either case.
        let cafe = try library.save(named: "Caf\u{E9}", chain: chain)
        XCTAssertEqual(library.problem(with: "Cafe\u{301}"), .taken("Caf\u{E9}"))
        XCTAssertEqual(library.problem(with: "CAFE\u{301}"), .taken("Caf\u{E9}"))
        XCTAssertNil(library.problem(with: "Cafe"))
        XCTAssertEqual(library.preset(named: " CAFE\u{301} ")?.id, cafe.id)
        XCTAssertEqual(library.preset(named: "wash")?.id, wash.id)

        // A rename may keep its own name in another case, but not take another's.
        XCTAssertNil(library.problem(with: "WASH", renaming: wash.id))
        XCTAssertThrowsError(try library.rename(cafe.id, to: "wash"))
        try library.rename(wash.id, to: " WASH ")
        XCTAssertEqual(library.preset(id: wash.id)?.name, "WASH")
        XCTAssertEqual(library.presets.count, 2)
    }

    func testPresetsAreListedInFinderOrder() throws {
        let library = FXPresetLibrary(directory: presetsDirectory)
        for name in ["Preset 10", "preset 2", "Alpha", "beta"] {
            try library.save(named: name, chain: FXChain())
        }
        XCTAssertEqual(library.presets.map(\.name), ["Alpha", "beta", "preset 2", "Preset 10"])
        FXStorage.flush()
        XCTAssertEqual(FXPresetLibrary(directory: presetsDirectory).presets.map(\.name),
                       ["Alpha", "beta", "preset 2", "Preset 10"])
    }

    // MARK: - Files

    func testPresetFilesAreNamedByIDAndReadAtLaunch() throws {
        let library = FXPresetLibrary(directory: presetsDirectory)
        let wash = try library.save(named: "Wash", chain: try sampleChain())
        FXStorage.flush()

        let file = try json(at: library.url(for: wash.id))
        XCTAssertEqual(library.url(for: wash.id).lastPathComponent, "\(wash.id.uuidString).json")
        XCTAssertEqual(file["formatVersion"] as? Int, 1)
        XCTAssertEqual(file["id"] as? String, wash.id.uuidString)
        XCTAssertEqual(file["name"] as? String, "Wash")
        XCTAssertEqual((file["chain"] as? [String: Any])?["formatVersion"] as? Int, 1)

        let reread = FXPresetLibrary(directory: presetsDirectory)
        let loaded = try XCTUnwrap(reread.preset(id: wash.id))
        XCTAssertEqual(loaded.name, "Wash")
        XCTAssertTrue(loaded.chain.hasSameContent(as: try sampleChain()))
    }

    func testOverwriteAndDeleteChangeOnlyThatPreset() throws {
        let library = FXPresetLibrary(directory: presetsDirectory)
        let wash = try library.save(named: "Wash", chain: try sampleChain())
        let dark = try library.save(named: "Dark", chain: FXChain([FXInstance(try definition("invert"))]))
        library.overwrite(wash.id, with: FXChain([FXInstance(try definition("vhs"))]))
        library.delete(dark.id)
        FXStorage.flush()

        XCTAssertFalse(FileManager.default.fileExists(atPath: library.url(for: dark.id).path))
        let reread = FXPresetLibrary(directory: presetsDirectory)
        XCTAssertEqual(reread.presets.map(\.name), ["Wash"])
        XCTAssertEqual(reread.preset(id: wash.id)?.chain.effects.map(\.kindID), ["vhs"])
    }

    func testPresetChainReadsWhatItCanAndSkipsTheRest() throws {
        let id = UUID()
        _ = try writePreset("""
            {"formatVersion": 1, "id": "\(id.uuidString)", "name": "Odd",
             "chain": {"formatVersion": 1, "effects": \(Self.tolerantEffects)}}
            """, id: id)
        let library = FXPresetLibrary(directory: presetsDirectory)
        try assertTolerantChain(try XCTUnwrap(library.preset(id: id)).chain)
    }

    func testPresetsFromALaterBuildAreListedButNeverChanged() throws {
        let futureID = UUID()
        let futureFile = try writePreset("""
            {"formatVersion": 2, "id": "\(futureID.uuidString)", "name": "Future", "chain": {"layers": []}}
            """, id: futureID)
        let futureChainID = UUID()
        let futureChainFile = try writePreset("""
            {"formatVersion": 1, "id": "\(futureChainID.uuidString)", "name": "Later Chain",
             "chain": {"formatVersion": 2, "effects": []}}
            """, id: futureChainID)
        let bytes = try Data(contentsOf: futureFile)
        let chainBytes = try Data(contentsOf: futureChainFile)

        let library = FXPresetLibrary(directory: presetsDirectory)
        XCTAssertTrue(library.presets.isEmpty)
        XCTAssertEqual(library.newerPresets.map(\.name), ["Future", "Later Chain"])
        XCTAssertEqual(library.problem(with: "future"), .taken("Future"), "its name is still taken")
        XCTAssertNil(library.preset(named: "Future"), "it cannot be loaded")

        let wash = try library.save(named: "Wash", chain: try sampleChain())
        try library.rename(wash.id, to: "Ocean")
        library.overwrite(wash.id, with: FXChain())
        library.delete(wash.id)
        FXStorage.flush()
        XCTAssertEqual(try Data(contentsOf: futureFile), bytes)
        XCTAssertEqual(try Data(contentsOf: futureChainFile), chainBytes)
        XCTAssertEqual(FXPresetLibrary(directory: presetsDirectory).newerPresets.count, 2)
    }

    func testRenameRewritesOnlyTheName() throws {
        let id = UUID()
        let url = try writePreset("""
            {"formatVersion": 1, "id": "\(id.uuidString)", "name": "Wash", "tags": ["club"],
             "chain": {"formatVersion": 1, "effects": [
               {"kindID": "sparkle-from-the-future", "enabled": true, "mix": 1, "blendMode": 0, "parameters": {"glint": 3}},
               {"kindID": "blur", "id": "8A1E9F3C-1111-4C7A-9E43-2B7C2E3D4F50", "enabled": true, "mix": 1, "blendMode": 0,
                "parameters": {"radius": {"slider": {"_0": 0.05}}}}
             ]}}
            """, id: id)
        let library = FXPresetLibrary(directory: presetsDirectory)
        XCTAssertEqual(library.preset(id: id)?.chain.effects.map(\.kindID), ["blur"])

        try library.rename(id, to: "Ocean")
        FXStorage.flush()
        let file = try json(at: url)
        XCTAssertEqual(file["name"] as? String, "Ocean")
        XCTAssertEqual(file["tags"] as? [String], ["club"])
        let effects = try XCTUnwrap((file["chain"] as? [String: Any])?["effects"] as? [[String: Any]])
        XCTAssertEqual(effects.compactMap { $0["kindID"] as? String }, ["sparkle-from-the-future", "blur"],
                       "the effect this build cannot read stays in the file")
        XCTAssertEqual((effects[0]["parameters"] as? [String: Any])?["glint"] as? Int, 3)
        XCTAssertEqual(FXPresetLibrary(directory: presetsDirectory).preset(id: id)?.name, "Ocean")
    }

    // MARK: - Autosave

    func testAutosaveKeepsChainsAndCurrentPresetsBetweenLaunches() throws {
        let deck = try sampleChain()
        let master = FXChain([FXInstance(try definition("vhs"), mix: 0.25)])
        let presetID = UUID()
        let autosave = FXChainAutosave(url: autosaveURL)
        autosave.liveChain = { scope in
            switch scope {
            case .deck(1): return deck
            case .master: return master
            default: return nil
            }
        }
        autosave.chainDidChange()
        autosave.setCurrentPreset(presetID, for: .deck(1))
        autosave.flush()

        let reread = FXChainAutosave(url: autosaveURL)
        XCTAssertEqual(Set(reread.chains.keys), [.deck(1), .master])
        XCTAssertTrue(try XCTUnwrap(reread.chains[.deck(1)]).hasSameContent(as: deck))
        XCTAssertEqual(reread.chains[.deck(1)]?.effects.map(\.id), deck.effects.map(\.id))
        XCTAssertTrue(try XCTUnwrap(reread.chains[.master]).hasSameContent(as: master))
        XCTAssertEqual(reread.currentPresets, [.deck(1): presetID])
    }

    func testAutosaveChainsReadWhatTheyCan() throws {
        try Data("""
            {"formatVersion": 1,
             "chains": {"deck1": {"formatVersion": 1, "effects": \(Self.tolerantEffects)},
                        "deck2": "not a chain", "deck9": {"formatVersion": 1, "effects": []},
                        "master": {"formatVersion": 1, "effects": [{"kindID": "vhs"}]}},
             "presets": {"deck1": "not an id", "master": "8A1E9F3C-1111-4C7A-9E43-2B7C2E3D4F50"}}
            """.utf8).write(to: autosaveURL)
        let autosave = FXChainAutosave(url: autosaveURL)
        XCTAssertEqual(Set(autosave.chains.keys), [.deck(1), .master])
        try assertTolerantChain(try XCTUnwrap(autosave.chains[.deck(1)]))
        XCTAssertEqual(autosave.currentPresets[.master]?.uuidString, "8A1E9F3C-1111-4C7A-9E43-2B7C2E3D4F50")
        XCTAssertNil(autosave.currentPresets[.deck(1)])
    }

    func testThousandEditsWriteOnceAndQuittingWritesTheLastChain() async throws {
        var live = FXChain([FXInstance(try definition("blur"))])
        let autosave = FXChainAutosave(url: autosaveURL, delay: 0.05)
        autosave.liveChain = { $0 == .deck(1) ? live : nil }
        for step in 0..<1000 {
            live.effects[0].set(.parameter("radius"), to: Float(step) / 10_000)
            autosave.chainDidChange()
        }
        XCTAssertEqual(autosave.writeCount, 0, "nothing is written while the edits arrive")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(autosave.writeCount, 1)
        FXStorage.flush()
        XCTAssertEqual(FXChainAutosave(url: autosaveURL).chains[.deck(1)]?.effects.first?.value(of: .parameter("radius")),
                       0.0999)

        for step in 0..<1000 {
            live.effects[0].set(.parameter("radius"), to: Float(step) / 20_000)
            autosave.chainDidChange()
        }
        autosave.flush()
        XCTAssertEqual(autosave.writeCount, 2)
        XCTAssertEqual(FXChainAutosave(url: autosaveURL).chains[.deck(1)]?.effects.first?.value(of: .parameter("radius")),
                       0.04995, "the quit flush writes the last value")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(autosave.writeCount, 2, "the flushed change is not written again")
    }

    func testAutosaveFromALaterBuildIsKeptUntilTheFirstEdit() throws {
        let later = Data("""
            {"formatVersion": 2, "scenes": [{"deck1": {"formatVersion": 2, "effects": []}}]}
            """.utf8)
        try later.write(to: autosaveURL)
        let deck = try sampleChain()
        let autosave = FXChainAutosave(url: autosaveURL)
        autosave.liveChain = { $0 == .deck(1) ? deck : nil }
        XCTAssertTrue(autosave.chains.isEmpty, "a later format is not loaded")

        autosave.setCurrentPreset(UUID(), for: .deck(1))
        autosave.flush()
        XCTAssertEqual(try Data(contentsOf: autosaveURL), later, "choosing a preset is not a chain edit")

        autosave.chainDidChange()
        autosave.flush()
        let file = try json(at: autosaveURL)
        XCTAssertEqual(file["formatVersion"] as? Int, 1)
        XCTAssertNotNil((file["chains"] as? [String: Any])?["deck1"])
    }

    func testAutosaveWithAChainFromALaterBuildIsKeptUntilTheFirstEdit() throws {
        let later = Data("""
            {"formatVersion": 1,
             "chains": {"deck1": {"formatVersion": 2, "effects": [{"kindID": "blur"}], "lanes": []},
                        "deck2": "not a chain",
                        "master": {"formatVersion": 1, "effects": [{"kindID": "vhs"}]}},
             "presets": {"master": "8A1E9F3C-1111-4C7A-9E43-2B7C2E3D4F50"}}
            """.utf8)
        try later.write(to: autosaveURL)
        let deck = try sampleChain()
        let autosave = FXChainAutosave(url: autosaveURL)
        autosave.liveChain = { $0 == .deck(1) ? deck : nil }
        XCTAssertTrue(autosave.chains.isEmpty, "one later chain keeps the whole file from loading")
        XCTAssertTrue(autosave.currentPresets.isEmpty)

        autosave.setCurrentPreset(UUID(), for: .deck(1))
        autosave.flush()
        XCTAssertEqual(try Data(contentsOf: autosaveURL), later, "the later chain is not dropped")

        autosave.chainDidChange()
        autosave.flush()
        let chains = try XCTUnwrap(try json(at: autosaveURL)["chains"] as? [String: Any])
        XCTAssertEqual((chains["deck1"] as? [String: Any])?["formatVersion"] as? Int, 1)
    }

    func testUnreadableAutosaveIsKeptUntilTheFirstEdit() throws {
        let garbage = Data("{\"formatVersion\": ".utf8)
        try garbage.write(to: autosaveURL)
        let autosave = FXChainAutosave(url: autosaveURL)
        autosave.liveChain = { _ in FXChain() }
        autosave.flush()
        XCTAssertEqual(try Data(contentsOf: autosaveURL), garbage)
        autosave.chainDidChange()
        autosave.flush()
        XCTAssertEqual(try json(at: autosaveURL)["formatVersion"] as? Int, 1)
    }
}
