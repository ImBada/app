import AppKit
import Combine
import XCTest

/// What a layout keeps besides the windows and the mappings: each part is saved, changed and
/// restored. Master and the Dashboard have theirs in MasterLayersTests and DashboardProfileTests.
@MainActor
final class LayoutStateTests: XCTestCase {
    private static let suite = "LayoutStateTests"
    private var directory: URL!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-LayoutStateTests-\(UUID().uuidString)", isDirectory: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: Self.suite)
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    /// As it comes back from the layouts' file.
    private func stored<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    // MARK: - Settings

    /// A new setting must be added to one of the two lists: see CONTRIBUTING.md, "Layouts".
    func testEverySettingIsInTheLayoutsOrLeftOutOnPurpose() {
        let published = Set(Mirror(reflecting: AppSettings.shared).children.compactMap(\.label)
            .filter { $0.hasPrefix("_") }.map { String($0.dropFirst()) })
        XCTAssertGreaterThan(published.count, 20, "The settings are found by their @Published")
        let kept = LayoutSetting.all.map(\.name)
        XCTAssertEqual(Set(kept).count, kept.count)
        XCTAssertEqual(Set(kept).union(LayoutSetting.leftOut), published)
        XCTAssertTrue(LayoutSetting.leftOut.isDisjoint(with: kept))
        XCTAssertEqual(Set(LayoutSetting.values(of: .shared).keys), Set(kept), "Each can be written")
    }

    func testSettingsComeBack() throws {
        let settings = AppSettings.shared
        let before = LayoutSetting.values(of: settings)
        defer { LayoutSetting.apply(before, to: settings) }
        settings.slowRate = 0.7
        settings.waveformColorStyle = .energy
        settings.smoothWaveform = true
        settings.outputBackground = .black
        settings.oscAllowedSenders = "10.0.0.1"
        let saved = try stored(LayoutSetting.values(of: settings))
        settings.slowRate = 0.9
        settings.waveformColorStyle = .classic
        settings.smoothWaveform = false
        settings.outputBackground = .transparent
        settings.oscAllowedSenders = ""

        var writes = 0
        let subscription = settings.$masterTempo.dropFirst().sink { _ in writes += 1 }
        var partial = saved
        partial["oscAllowedSenders"] = nil
        partial["slowRate"] = .string("fast")
        LayoutSetting.apply(partial, to: settings)
        XCTAssertEqual(settings.waveformColorStyle, .energy)
        XCTAssertTrue(settings.smoothWaveform)
        XCTAssertEqual(settings.outputBackground, .black)
        XCTAssertEqual(settings.oscAllowedSenders, "", "One the layout lacks stays")
        XCTAssertEqual(settings.slowRate, 0.9, "And one that cannot be read")
        LayoutSetting.apply(saved, to: settings)
        XCTAssertEqual(settings.slowRate, 0.7)
        XCTAssertEqual(settings.oscAllowedSenders, "10.0.0.1")
        XCTAssertEqual(writes, 0, "One that is the same is not set")
        subscription.cancel()
    }

    // MARK: - The file

    func testALayoutKeepsTheStateInItsFile() throws {
        let url = directory.appendingPathComponent("layouts.json")
        let library = LayoutPresetLibrary(url: url)
        let state = LayoutState(
            master: nil,
            effects: .init(chains: ["deck1": FXChain([FXInstance(.invert)])], presets: [:], audio: ["deck1": "mic"]),
            effectPresets: [.object(["name": .string("Wash")])],
            cueLists: nil,
            clips: [.init(id: 13, name: "Clips", tabs: [.object(["name": .string("Loops")])], selected: UUID(), tileStep: 2,
                          isSidebarVisible: false, sidebarWidth: 150),
                    .init(id: 1001, name: "Logos", tabs: [], selected: UUID(), tileStep: 0, isSidebarVisible: true, sidebarWidth: 140)],
            dashboards: nil,
            timecode: .init(source: "timeOfDay", rate: 25),
            clock: nil,
            decks: [2: .init(volume: 0.5, isMuted: true, isLooping: false, rate: 1.05, isMediaLoadLocked: true,
                             audioOutput: .device(uid: "uid", name: "Speakers"))],
            decksPlayingOnLoad: [1, 101],
            decksQuantized: [2],
            waveformSeconds: 8,
            settings: ["slowRate": .number(0.7)]
        )
        let full = try library.save(named: "Full", windows: WindowLayout(), mappings: [:], state: state)
        let old = try library.save(named: "Old", windows: WindowLayout(), mappings: [:])
        FXStorage.flush()

        // Another build wrote a part that this one cannot read.
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        let index = try XCTUnwrap(records.firstIndex { $0["name"] as? String == "Full" })
        var written = try XCTUnwrap(records[index]["state"] as? [String: Any])
        written["cueLists"] = "later"
        records[index]["state"] = written
        try JSONSerialization.data(withJSONObject: records).write(to: url)

        let loaded = LayoutPresetLibrary(url: url)
        let read = try XCTUnwrap(loaded.preset(id: full.id)?.state)
        XCTAssertEqual(read.timecode, state.timecode)
        XCTAssertEqual(read.decks, state.decks)
        XCTAssertEqual(read.effects?.chains["deck1"]?.effects.map(\.kindID), ["invert"])
        XCTAssertEqual(read.effectPresets, state.effectPresets)
        XCTAssertEqual(read.clips, state.clips)
        XCTAssertEqual(read.decksPlayingOnLoad, [1, 101])
        XCTAssertEqual(read.decksQuantized, [2])
        XCTAssertEqual(read.waveformSeconds, 8)
        XCTAssertEqual(read.settings, state.settings)
        XCTAssertNil(read.cueLists, "It costs only itself")
        XCTAssertNil(loaded.preset(id: old.id)?.state, "A layout from before has none")

        loaded.overwrite(old.id, windows: WindowLayout(), mappings: [:], state: state)
        FXStorage.flush()
        XCTAssertEqual(LayoutPresetLibrary(url: url).preset(id: old.id)?.state?.timecode, state.timecode)
    }

    // MARK: - Effects

    func testEveryChainIsReplaced() throws {
        for isDisabled in [false, true] {
            let autosave = FXChainAutosave(url: directory.appendingPathComponent("\(isDisabled).json"), delay: 60)
            let master = MasterOutputViewModel()
            let players = [PlayerViewModel(), PlayerViewModel()]
            defer { players.forEach { $0.cleanup() } }
            let engine = FXMappingEngine(master: master, liveInputsEnabled: false, autosave: autosave)
            defer { engine.midi.cancelMapping() }
            engine.updateDecks([1: players[0]])
            engine.set(FXChain([FXInstance(.blur, parameters: ["radius": .slider(0.05)])]), for: .deck(1))
            engine.set(FXChain([FXInstance(.invert, enabled: false)]), for: .master)
            engine.audio.setSource(.microphone, for: .master)
            let preset = UUID()
            autosave.setCurrentPreset(preset, for: .master)
            let saved = try stored(XCTUnwrap(engine.layoutState))

            engine.set(FXChain(), for: .master)
            engine.set(FXChain([FXInstance(.invert)]), for: .deck(1))
            engine.audio.setSource(.auto, for: .master)
            autosave.setCurrentPreset(nil, for: .master)
            autosave.remember(FXChain([FXInstance(.invert)]), for: .deck(3))
            engine.setDisabled(isDisabled)

            // The decks close, as they do for a layout, and one opens again.
            engine.updateDecks([:])
            engine.restore(saved)
            engine.updateDecks([1: players[1]])
            engine.setDisabled(false)
            XCTAssertEqual(engine.chain(for: .master)?.effects.map(\.kindID), ["invert"])
            XCTAssertEqual(engine.chain(for: .master)?.effects.map(\.enabled), [false])
            XCTAssertEqual(engine.chain(for: .deck(1))?.effects.map(\.kindID), ["blur"])
            XCTAssertEqual(engine.chain(for: .deck(1))?.effects.first?.value(of: .parameter("radius")), 0.05)
            XCTAssertEqual(engine.audio.source(for: .master), .microphone)
            XCTAssertEqual(autosave.currentPresets, [.master: preset])
            XCTAssertNil(autosave.chains[.deck(3)], "A chain the layout lacks goes")
        }
    }

    /// What waits for the beat belongs to the chain that goes.
    func testAPressThatWaitsForTheBeatDoesNotReachTheLayout() throws {
        let quantizer = BeatQuantizer(clock: BeatClock(now: CACurrentMediaTime()), defaults: defaults)
        let engine = FXMappingEngine(master: MasterOutputViewModel(quantizer: quantizer), liveInputsEnabled: false,
                                     autosave: FXChainAutosave(url: directory.appendingPathComponent("chains.json"), delay: 60))
        defer { engine.midi.cancelMapping() }
        let effect = FXInstance(.invert, enabled: false)
        engine.set(FXChain([effect]), for: .master)
        let saved = try XCTUnwrap(engine.layoutState)
        quantizer.setMode(.bar)
        engine.pressOnOff(effect.id, in: .master)
        XCTAssertNotNil(quantizer.moment)
        engine.restore(saved)
        XCTAssertNil(quantizer.moment)
        quantizer.setMode(.off)
        XCTAssertEqual(engine.chain(for: .master)?.effects.map(\.enabled), [false])
    }

    /// The library itself, with what this build cannot read in a preset, and a later build's file left alone.
    func testEveryEffectPresetIsReplaced() throws {
        let folder = directory.appendingPathComponent("Effect Presets", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func write(_ json: String, _ id: UUID) throws {
            try Data(json.utf8).write(to: folder.appendingPathComponent("\(id.uuidString).json"))
        }
        let odd = UUID()
        try write("""
            {"formatVersion": 1, "id": "\(odd.uuidString)", "name": "Odd", "tags": ["club"],
             "chain": {"formatVersion": 1, "effects": [{"kindID": "from-the-future", "enabled": true}]}}
            """, odd)
        let library = FXPresetLibrary(directory: folder)
        let wash = try library.save(named: "Wash", chain: FXChain([FXInstance(.blur, parameters: ["radius": .slider(0.05)])]))
        let gone = try library.save(named: "Gone", chain: FXChain([FXInstance(.invert)]))
        let saved = try stored(library.layoutState)
        XCTAssertEqual(saved.count, 3)

        library.delete(gone.id)
        library.overwrite(wash.id, with: FXChain())
        try library.rename(wash.id, to: "Ocean")
        try library.rename(odd, to: "Even")
        let since = try library.save(named: "Wash", chain: FXChain())
        FXStorage.flush()
        // A later build saved one of the layout's presets again.
        let later = "{\"formatVersion\": 99, \"id\": \"\(gone.id.uuidString)\", \"name\": \"Later\"}"
        try write(later, gone.id)
        library.reload()

        library.replaceAll(with: saved)
        FXStorage.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.url(for: since.id).path))
        XCTAssertEqual(try Data(contentsOf: library.url(for: gone.id)), Data(later.utf8))
        for library in [library, FXPresetLibrary(directory: folder)] {
            XCTAssertEqual(library.presets.map(\.name), ["Odd", "Wash"])
            XCTAssertEqual(library.newerPresets.map(\.name), ["Later"])
            XCTAssertEqual(library.preset(named: "Wash")?.id, wash.id, "Mappings and cues find it again")
            XCTAssertEqual(library.preset(id: wash.id)?.chain.effects.first?.value(of: .parameter("radius")), 0.05)
            let file = try XCTUnwrap(library.fileData(for: odd))
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: file) as? [String: Any])
            XCTAssertEqual(record["tags"] as? [String], ["club"])
            let effects = (record["chain"] as? [String: Any])?["effects"] as? [[String: Any]]
            XCTAssertEqual(effects?.first?["kindID"] as? String, "from-the-future")
        }

        library.replaceAll(with: [])
        FXStorage.flush()
        XCTAssertTrue(FXPresetLibrary(directory: folder).presets.isEmpty)
    }

    // MARK: - Cue List, Timecode and BPM Clock

    func testCueListsAndTimecodeComeBack() throws {
        let timecode = TimecodeModel(clock: TimecodeClock(), midi: nil, defaults: defaults)
        let url = directory.appendingPathComponent("cue-lists.json")
        let stage = FakeCueStage()
        let model = CueListModel(library: CueListLibrary(url: url), timecode: timecode, stage: stage, midi: nil, defaults: defaults)
        timecode.select(.fps25)
        timecode.locate(to: Timecode(seconds: 5, rate: .fps25))
        let first = model.library.selectedID
        for (name, time) in [("Past", 1.0), ("To Come", 60)] {
            let id = model.addCue()
            model.editCue(id) {
                $0.name = name
                $0.time = time
            }
        }
        try model.addList(named: "Encore")
        model.selectList(first)
        model.toggleLocked()
        model.toggleArmed()
        let saved = try stored(model.layoutState)
        let savedTimecode = try stored(timecode.layoutState)

        model.deleteList()
        try model.addList(named: "Since")
        model.toggleLocked()
        model.toggleArmed()
        timecode.select(.fps60)
        timecode.select(.timeOfDay)

        timecode.restore(savedTimecode)
        model.restore(saved)
        XCTAssertEqual(timecode.source, .generated)
        XCTAssertEqual(timecode.rate, .fps25)
        XCTAssertEqual(model.library.lists, saved.lists)
        XCTAssertEqual(model.library.lists.map(\.name), ["List 1", "Encore"])
        XCTAssertEqual(model.library.selectedID, first)
        XCTAssertTrue(model.isLocked)
        XCTAssertFalse(model.isArmed)
        XCTAssertEqual(model.next.map(\.cue.name), ["To Come"])
        XCTAssertTrue(stage.runs.isEmpty, "Nothing runs because it was loaded")
        FXStorage.flush()
        XCTAssertEqual(CueListLibrary(url: url).lists, saved.lists)
    }

    func testTheBPMClockComesBack() throws {
        let quantizer = BeatQuantizer(clock: BeatClock(now: CACurrentMediaTime()), defaults: defaults)
        let midiClock = MIDIClockOutput(clock: quantizer.clock, defaults: defaults) { _ in }
        defer { midiClock.setOn(false) }
        midiClock.setOn(false)
        let model = BeatClockModel(clock: quantizer.clock, master: MasterOutputViewModel(quantizer: quantizer),
                                   decks: Just([:]).eraseToAnyPublisher(), midi: nil, midiClock: midiClock)
        model.select(.tap)
        model.nudge(by: 7)
        let bpm = quantizer.clock.reading(at: CACurrentMediaTime()).bpm
        quantizer.setMode(.bar)
        midiClock.setOffset(0.02)
        let saved = try stored(model.layoutState)

        model.nudge(by: 20)
        model.select(.auto)
        quantizer.setMode(.off)
        midiClock.setOffset(0)
        model.restore(saved)
        XCTAssertEqual(model.status.mode, .tap)
        XCTAssertEqual(quantizer.clock.reading(at: CACurrentMediaTime()).bpm, bpm, accuracy: 0.001)
        XCTAssertEqual(quantizer.mode, .bar)
        XCTAssertEqual(midiClock.offset, 0.02)
        XCTAssertFalse(midiClock.isOn)

        model.restore(.init(source: "deck3", quantize: "off"))
        XCTAssertEqual(model.status.mode, .auto, "A deck that is not open cannot be followed")
    }

    // MARK: - Decks

    func testWhatIsSetOnADeckComesBackOnANewOne() throws {
        let player = PlayerViewModel()
        let reopened = PlayerViewModel()
        defer { [player, reopened].forEach { $0.cleanup() } }
        player.volume = 0.4
        player.isMuted = true
        player.isLooping = false
        player.setBasePlaybackRate(1.05)
        player.toggleMediaLoadLock()
        let saved = try stored(player.layoutState)
        XCTAssertNotEqual(reopened.layoutState, saved)
        reopened.restore(saved)
        XCTAssertEqual(reopened.layoutState, saved)
        XCTAssertEqual(reopened.volume, 0.4)
        XCTAssertTrue(reopened.isMediaLoadLocked)
        XCTAssertEqual(reopened.deckAudioOutput, .appDefault)
    }
}
