import Combine
import QuartzCore
import XCTest

/// Cues on real decks, Master Output and effects: how things are after them, whatever they were.
@MainActor
final class CueStageTests: XCTestCase {
    private static let suite = "CueStageTests"
    private var defaults: UserDefaults!
    private var restoreMaster: () -> Void = {}
    private var directory: URL!
    private var players: [PlayerViewModel] = []
    private var quantizer: BeatQuantizer!
    private var master: MasterOutputViewModel!
    private var presets: FXPresetLibrary!
    private var effects: FXMappingEngine!
    private var stage: CueStage!
    private var start: CFTimeInterval = 0

    override func setUp() async throws {
        try await super.setUp()
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        restoreMaster = MasterOutputViewModelLifecycleTests.isolateMasterOutputState()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        PlaylistViewModel.shared.activeDecks = [:]
        start = CACurrentMediaTime()
        let clock = BeatClock()
        clock.setSource(.free(BeatTimeline(bpm: 120, anchorTime: start, beatAtAnchor: 0.5)))
        quantizer = BeatQuantizer(clock: clock, defaults: defaults)
        master = MasterOutputViewModel(quantizer: quantizer)
        master.crossfade = 0
        master.masterOpacity = 1
        presets = FXPresetLibrary(directory: directory.appendingPathComponent("Presets"))
        effects = FXMappingEngine(master: master, liveInputsEnabled: false, presets: presets)
        stage = CueStage(master: master, effects: effects)
    }

    override func tearDown() async throws {
        stage = nil
        effects = nil
        presets = nil
        master = nil
        quantizer = nil
        for player in players { player.cleanup() }
        players = []
        MiniDeckRegistry.shared.unregister(101)
        restoreMaster()
        removeCachedMetadata()
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: Self.suite)
        try await super.tearDown()
    }

    private func openDeck(_ number: Int) -> PlayerViewModel {
        let player = PlayerViewModel(defaults: defaults)
        players.append(player)
        if MiniDeckNumbers.isMini(number) {
            MiniDeckRegistry.shared.register(number, player: player)
        } else {
            PlaylistViewModel.shared.activeDecks[number] = player
        }
        effects.updateDecks(PlaylistViewModel.shared.activeDecks.merging(MiniDeckRegistry.shared.decks) { deck, _ in deck })
        return player
    }

    /// What the cache has kept of `media`: hot cues, ranges.
    private func removeCachedMetadata() {
        _ = WaveformCache.flushPendingHotCueWrites()
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VJDeck/waveforms", isDirectory: true)
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] where !file.hasDirectoryPath {
            for suffix in [".json", ".metadata.json"] {
                try? FileManager.default.removeItem(at: cache.appendingPathComponent(WaveformCache.hotCueSourceIdentifier(for: file) + suffix))
            }
        }
    }

    /// Never touches a microphone.
    private final class IdleOrchestrator: AudioSyncOrchestrating {
        var latencyCompensation: Double = 0
        func prepareVideoAudio(url: URL) async -> Bool { false }
        func resetPreparedVideoAudio() {}
        func setInputDevice(_ selection: AudioDeviceSelection) {}
        func startListening() async throws -> AsyncStream<AudioSyncEvent> { AsyncStream { $0.finish() } }
        func updateLocalTrackingEstimate(_ estimate: AudioSyncClockEstimate?) {}
        func activitySnapshot() -> AudioSyncActivitySnapshot? { nil }
        func reportRuntimeFailure(_ message: String) {}
        func stopListening() {}
    }

    /// A copy: its hot cues are its own.
    private func media(_ fixture: String) throws -> URL {
        let url = directory.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(fixture)")
        try FileManager.default.copyItem(at: TestPaths.fixture(fixture), to: url)
        return url
    }

    private func cue(_ target: CueTarget, _ kind: Cue.Kind, _ change: (inout Cue) -> Void = { _ in }) -> Cue {
        var cue = Cue(time: 0, target: target, kind: kind)
        change(&cue)
        return cue
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 5
        while !condition(), CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what)
    }

    /// The stage knows the files once it has read them, off the main thread.
    private func follow(_ urls: [URL]) async throws -> [CueFile] {
        let files = try urls.map(CueFile.init)
        stage.follow(Set(files))
        try await waitUntil("files read") { files.allSatisfy(self.stage.hasRead) }
        return files
    }

    private func load(_ url: URL, on player: PlayerViewModel) async throws {
        XCTAssertTrue(player.loadVideo(url: url))
        try await waitUntil("loaded") { player.audioProcessing == .ready && player.isVideoLoaded }
    }

    private func isSame(_ player: PlayerViewModel, _ url: URL) -> Bool {
        player.loadedVideoURL?.resolvingSymlinksInPath() == url.resolvingSymlinksInPath()
    }

    // MARK: Disable FX

    /// The effect cues say why they would not work and change nothing; Master's own still run.
    func testEffectCuesDoNothingWhileFXIsDisabled() throws {
        let deck = openDeck(1)
        effects.set(FXChain([FXInstance(.blur, enabled: false)]), for: .deck(1))
        let on = cue(.effects(.deck(1)), .on) { $0.effect = CueEffect(kindID: "blur", number: 1) }
        let clear = cue(.effects(.master), .preset), off = cue(.master, .off)
        XCTAssertNil(stage.problem(for: on, after: [], isNear: false))
        effects.setDisabled(true)
        for cue in [on, clear] { XCTAssertEqual(stage.problem(for: cue, after: [], isNear: false), "FX is disabled in Settings") }
        XCTAssertNotEqual(stage.problem(for: off, after: [], isNear: false), "FX is disabled in Settings")
        let now = CACurrentMediaTime()
        stage.arm([on, clear, off], at: now)
        XCTAssertEqual(stage.run([on, clear, off], at: now), [on.id, clear.id])
        XCTAssertEqual(master.masterOpacity, 0)
        effects.setDisabled(false)
        XCTAssertEqual(deck.fxChain.effects.map(\.enabled), [false])
        XCTAssertNil(stage.problem(for: on, after: [], isNear: false))
    }

    // MARK: Master

    /// Frames that show at the cues' time have all of them, before the main thread's turn.
    func testMasterCuesChangeInTheFrameThatShowsAtTheirTime() {
        let cues = [cue(.master, .fadeToB), cue(.master, .opacity) { $0.opacity = 0.4 }, cue(.abLayer, .hide)]
        let time = start + 1
        stage.arm(cues, at: time)
        let before = master.renderSnapshot(at: time - 0.001)
        XCTAssertEqual(before.crossfade, 0)
        XCTAssertEqual(before.masterOpacity, 1)
        XCTAssertTrue(before.layerStack.isABMixerEnabled)
        XCTAssertEqual(master.crossfade, 0)
        var writes: [MasterOutputViewModel.RenderSnapshot] = [master.renderSnapshot(at: time)]
        master.renderStateWriteObserver = { [master] _ in writes.append(master!.renderSnapshot(at: time)) }
        XCTAssertEqual(stage.run(cues, at: time), [])
        master.renderStateWriteObserver = nil
        for snapshot in writes {
            XCTAssertEqual(snapshot.crossfade, 1)
            XCTAssertEqual(snapshot.masterOpacity, 0.4)
            XCTAssertFalse(snapshot.layerStack.isABMixerEnabled)
        }
        XCTAssertEqual(master.crossfade, 1)
        XCTAssertEqual(master.masterOpacity, 0.4)
        XCTAssertFalse(master.layerStack.isABMixerEnabled)
    }

    func testDisarmedCuesChangeNothing() {
        stage.arm([cue(.master, .off), cue(.master, .fadeToB)], at: start)
        stage.disarm()
        XCTAssertEqual(master.renderSnapshot(at: start + 1).masterOpacity, 1)
        XCTAssertEqual(master.renderSnapshot(at: start + 1).crossfade, 0)
    }

    func testAFadeTakesItsSecondsFromItsTime() {
        let fade = cue(.master, .fadeToB) { $0.length = .seconds(2) }
        let time = CACurrentMediaTime()
        // Late by a tenth of a second.
        XCTAssertEqual(stage.run([fade], at: time - 0.1), [])
        XCTAssertEqual(master.renderSnapshot(at: time - 0.1).crossfade, 0, accuracy: 1e-4)
        XCTAssertEqual(master.renderSnapshot(at: time + 0.9).crossfade, 0.5, accuracy: 1e-4)
        XCTAssertEqual(master.renderSnapshot(at: time + 1.9).crossfade, 1)
        // The other way over beats, from where it is by then. The BPM is 120.
        stage.run([cue(.master, .fadeToA) { $0.length = .beats(4) }], at: time + 0.9)
        XCTAssertEqual(master.renderSnapshot(at: time + 1.9).crossfade, 0.25, accuracy: 1e-3)
        XCTAssertEqual(master.renderSnapshot(at: time + 2.9).crossfade, 0, accuracy: 1e-4)
        // At once, in place of the one on its way there.
        stage.run([cue(.master, .fadeToA)], at: time + 1)
        XCTAssertEqual(master.renderSnapshot(at: time + 1).crossfade, 0)
        XCTAssertEqual(master.crossfade, 0)
        XCTAssertEqual(master.fadeBeats, 0, "the button's own length stays")
    }

    func testCuesSetAndNeverToggle() {
        for _ in 1...2 {
            stage.run([cue(.master, .off)], at: start)
            XCTAssertEqual(master.masterOpacity, 0)
        }
        for _ in 1...2 {
            stage.run([cue(.master, .on)], at: start)
            XCTAssertEqual(master.masterOpacity, 1)
        }
    }

    /// A cue does not wait for the beat, and what waits on its control goes.
    func testCuesTakeThePlaceOfPressesThatWait() throws {
        _ = openDeck(3)
        master.setLayersModeEnabled(true)
        let layer = try XCTUnwrap(master.regularLayer(forDeck: 3))
        quantizer.setMode(.bar)
        master.pressMasterToggle()
        master.pressCrossfade(to: 1)
        master.pressLayerEnabled(id: layer.id)
        let cues = [cue(.master, .opacity) { $0.opacity = 0.5 }, cue(.master, .fadeToA), cue(.layer(3), .show)]
        stage.arm(cues, at: start + 0.1)
        XCTAssertEqual(master.renderSnapshot(at: start + 0.2).masterOpacity, 1, "Quantize has the renderer's one moment")
        stage.run(cues, at: start + 0.1)
        XCTAssertNil(quantizer.moment)
        let after = master.renderSnapshot(at: start + 5)
        XCTAssertEqual(after.masterOpacity, 0.5)
        XCTAssertEqual(after.crossfade, 0)
        XCTAssertEqual(after.layerStack.regularLayer(forDeck: 3)?.enabled, true)
    }

    /// The other way round: a press that starts to wait once cues are armed.
    func testAPressThatWaitsLeavesArmedCuesToTheMainThread() {
        quantizer.setMode(.bar)
        stage.arm([cue(.master, .off)], at: start + 0.1)
        master.pressCrossfade(to: 1)
        stage.run([cue(.master, .off)], at: start + 0.1)
        XCTAssertEqual(master.renderSnapshot(at: start + 0.2).masterOpacity, 0)
        XCTAssertEqual(master.renderSnapshot(at: start + 0.2).crossfade, 0)
        XCTAssertNotNil(quantizer.moment, "the press still waits")
        XCTAssertEqual(master.renderSnapshot(at: start + 1.76).crossfade, 1)
        XCTAssertEqual(master.renderSnapshot(at: start + 1.76).masterOpacity, 0)
    }

    // MARK: Layers

    func testLayerCuesChangeTogether() throws {
        _ = openDeck(3)
        _ = openDeck(101)
        master.setLayersModeEnabled(true)
        let cues = [cue(.layer(3), .hide), cue(.layer(101), .show), cue(.layer(101), .opacity) { $0.opacity = 0.3 }]
        stage.arm(cues, at: start)
        XCTAssertEqual(Set(master.renderSnapshot(at: start).layerPlayers.keys), [101])
        XCTAssertEqual(stage.run(cues, at: start), [])
        XCTAssertEqual(master.regularLayer(forDeck: 3)?.enabled, false)
        XCTAssertEqual(master.regularLayer(forDeck: 101)?.opacity, 0.3)
        XCTAssertEqual(Set(master.renderSnapshot(at: start).layerPlayers.keys), [101])
    }

    /// Deck 1 is A: it has a layer of its own only once the A/B layer is hidden.
    func testHidingABGivesItsDecksTheirLayersInTheSameFrame() {
        _ = openDeck(1)
        master.setDeckA(1)
        master.setLayersModeEnabled(true)
        master.activate()
        let show = cue(.layer(1), .show), hideAB = cue(.abLayer, .hide)
        XCTAssertEqual(stage.problem(for: show, after: [], isNear: false), "Deck 1 is in A/B")
        XCTAssertNil(stage.problem(for: show, after: [hideAB], isNear: false))
        XCTAssertEqual(stage.run([show], at: start), [show.id])
        stage.arm([show, hideAB], at: start)
        XCTAssertEqual(Set(master.renderSnapshot(at: start).layerPlayers.keys), [1])
        XCTAssertEqual(stage.run([show, hideAB], at: start), [])
        XCTAssertEqual(master.regularLayer(forDeck: 1)?.enabled, true)
    }

    // MARK: Effects

    func testPresetCuesLoadAtTheirTime() throws {
        let deck = openDeck(2)
        let glow = try presets.save(named: "Glow", chain: FXChain([FXInstance(.invert)]))
        let named = CuePreset(id: glow.id, name: glow.name)
        let cues = [cue(.effects(.master), .preset) { $0.preset = named }, cue(.effects(.deck(2)), .preset) { $0.preset = named }]
        stage.arm(cues, at: start + 1)
        XCTAssertTrue(master.renderSnapshot(at: start + 0.99).fxChain.effects.isEmpty)
        let armed = master.renderSnapshot(at: start + 1).fxChain
        XCTAssertEqual(armed.effects.map(\.kindID), glow.chain.effects.map(\.kindID))
        XCTAssertTrue(master.fxChain.effects.isEmpty)
        XCTAssertEqual(stage.run(cues, at: start + 1), [])
        XCTAssertEqual(master.fxChain.version, armed.version, "the chain the frames had already")
        XCTAssertEqual(deck.fxChain.effects.count, 1)
        // None.
        stage.run([cue(.effects(.master), .preset)], at: start + 2)
        XCTAssertTrue(master.fxChain.effects.isEmpty)
        // Taken back.
        stage.arm(cues, at: start)
        stage.disarm()
        XCTAssertTrue(master.renderSnapshot(at: start + 1).fxChain.effects.isEmpty)
        // Gone.
        presets.delete(glow.id)
        XCTAssertEqual(stage.run([cues[0]], at: start), [cues[0].id])
        XCTAssertEqual(stage.problem(for: cues[0], after: [], isNear: false), "Preset “Glow” deleted")
    }

    private func turn(_ kind: Cue.Kind, _ effect: CueEffect?, _ scope: FXScope = .master) -> Cue {
        cue(.effects(scope), kind) { $0.effect = effect }
    }
    private let blur = CueEffect(kindID: "blur", number: 1), blur2 = CueEffect(kindID: "blur", number: 2)
    private let invert = CueEffect(kindID: "invert", number: 1)
    private func states(_ chain: FXChain) -> [Bool] { chain.effects.map(\.enabled) }

    func testEffectsTurnOnAndOffAtTheirTime() {
        effects.set(FXChain([FXInstance(.blur), FXInstance(.invert, enabled: false), FXInstance(.blur, enabled: false)]), for: .master)
        let ids = master.fxChain.effects.map(\.id)
        let cues = [turn(.off, blur), turn(.on, blur2)]
        stage.arm(cues, at: start + 1)
        XCTAssertEqual(states(master.renderSnapshot(at: start + 0.99).fxChain), [true, false, false])
        let armed = master.renderSnapshot(at: start + 1).fxChain
        XCTAssertEqual(states(armed), [false, false, true])
        XCTAssertEqual(states(master.fxChain), [true, false, false])
        XCTAssertEqual(stage.run(cues, at: start + 1), [])
        XCTAssertEqual(master.fxChain.version, armed.version, "the chain the frames had already")
        XCTAssertEqual(states(master.renderSnapshot(at: start).fxChain), [false, false, true])
        // Again: as they are.
        XCTAssertEqual(stage.run(cues, at: start + 2), [])
        XCTAssertEqual(states(master.fxChain), [false, false, true])
        XCTAssertEqual(master.fxChain.effects.map(\.id), ids)
        // Taken back.
        stage.arm([turn(.on, invert)], at: start)
        stage.disarm()
        XCTAssertEqual(states(master.renderSnapshot(at: start + 1).fxChain), [false, false, true])
    }

    func testAllEffectsOffComesBeforeSingleOnes() {
        effects.set(FXChain([FXInstance(.blur), FXInstance(.invert, enabled: false)]), for: .master)
        XCTAssertEqual(stage.run([turn(.on, invert), turn(.off, nil)], at: start), [])
        XCTAssertEqual(states(master.fxChain), [false, true])
        XCTAssertEqual(stage.run([turn(.off, nil)], at: start), [])
        XCTAssertEqual(states(master.fxChain), [false, false])
        // Two for the same effect: the last.
        stage.run([turn(.off, blur), turn(.on, blur)], at: start)
        XCTAssertEqual(states(master.fxChain), [true, false])
    }

    /// A knob moved between arming and the cue's time stays where it was put.
    func testAnArmedOnKeepsEditsMadeMeanwhile() {
        effects.set(FXChain([FXInstance(.blur), FXInstance(.invert, enabled: false)]), for: .master)
        let cues = [turn(.on, invert)]
        stage.arm(cues, at: start + 1)
        effects.apply(.value(0.25), to: FXMappingTarget(scope: .master, kindID: "blur", number: 1, control: .mix))
        effects.flush()
        XCTAssertEqual(master.renderSnapshot(at: start + 1).fxChain.effects[0].mix, 0.25)
        XCTAssertEqual(states(master.renderSnapshot(at: start + 1).fxChain), [true, true])
        // Not published yet at the cue's time.
        effects.apply(.value(0.5), to: FXMappingTarget(scope: .master, kindID: "blur", number: 1, control: .mix))
        XCTAssertEqual(stage.run(cues, at: start + 1), [])
        XCTAssertEqual(master.fxChain.effects[0].mix, 0.5)
        XCTAssertEqual(states(master.fxChain), [true, true])
    }

    func testAPresetLoadsBeforeEffectsOfItsTimeTurn() throws {
        let wash = try presets.save(named: "Wash", chain: FXChain([FXInstance(.blur), FXInstance(.invert, enabled: false)]))
        let load = cue(.effects(.master), .preset) { $0.preset = CuePreset(id: wash.id, name: wash.name) }
        let cues = [turn(.on, invert), load, turn(.off, blur)]
        master.activate()
        XCTAssertEqual(stage.problem(for: cues[0], after: [], isNear: false), "Invert not in Master")
        XCTAssertNil(stage.problem(for: cues[0], after: [load], isNear: false))
        XCTAssertEqual(stage.effects(in: .master, after: [load]), [blur, invert])
        stage.arm(cues, at: start)
        XCTAssertEqual(states(master.renderSnapshot(at: start).fxChain), [false, true])
        XCTAssertEqual(stage.run(cues, at: start), [])
        XCTAssertEqual(states(master.fxChain), [false, true])
        XCTAssertEqual(stage.problem(for: turn(.on, blur2), after: [load], isNear: false), "Blur 2 not in “Wash”")
        // None leaves nothing to turn on, and a preset that is gone changes nothing.
        XCTAssertEqual(stage.problem(for: cues[0], after: [cue(.effects(.master), .preset)], isNear: false), "Invert not in Master")
        presets.delete(wash.id)
        XCTAssertNil(stage.problem(for: cues[0], after: [load], isNear: false))
        XCTAssertEqual(stage.run([load, turn(.on, blur)], at: start), [load.id])
        XCTAssertEqual(states(master.fxChain), [true, true])
    }

    func testAnEffectThatIsNotThereFails() {
        master.activate()
        effects.set(FXChain([FXInstance(.blur, enabled: false)]), for: .master)
        let cues = [turn(.on, blur), turn(.on, invert), turn(.on, nil), turn(.off, blur, .deck(3))]
        XCTAssertEqual(stage.run(cues, at: start), Set(cues.dropFirst().map(\.id)))
        XCTAssertEqual(states(master.fxChain), [true])
        XCTAssertEqual(cues.map { stage.problem(for: $0, after: [], isNear: false) },
                       [nil, "Invert not in Master", "No effect", "Deck 3 closed"])
        XCTAssertNil(stage.problem(for: turn(.off, nil), after: [], isNear: false))
    }

    /// What waits on the same effect goes; the rest still waits.
    func testAnEffectCueTakesThePlaceOfItsPressThatWaits() {
        effects.set(FXChain([FXInstance(.blur), FXInstance(.invert, enabled: false)]), for: .master)
        let ids = master.fxChain.effects.map(\.id)
        quantizer.setMode(.bar)
        effects.pressOnOff(ids[0], in: .master)
        effects.pressOnOff(ids[1], in: .master)
        stage.run([turn(.on, blur)], at: start)
        XCTAssertEqual(states(master.renderSnapshot(at: start).fxChain), [true, false])
        XCTAssertEqual(states(master.renderSnapshot(at: start + 5).fxChain), [true, true])
    }

    /// The hand has the effect until it lets go; then it is as the cue set it.
    func testAHeldEffectGoesToTheCuesStateOnRelease() {
        effects.set(FXChain([FXInstance(.blur)]), for: .master)
        let target = FXMappingTarget(scope: .master, kindID: "blur", number: 1, control: .on)
        let cues = [turn(.off, blur)]
        stage.arm(cues, at: start)
        effects.apply(.press(.hold), to: target)
        XCTAssertEqual(states(master.renderSnapshot(at: start).fxChain), [true], "held after the cue was armed")
        stage.run(cues, at: start)
        XCTAssertEqual(states(master.fxChain), [true])
        effects.apply(.release(.hold), to: target)
        effects.flush()
        XCTAssertEqual(states(master.fxChain), [false])
    }

    /// Turned off by hand under a button still down, an Off leaves it off.
    func testAnOffCueNeverTurnsAHeldEffectOn() {
        effects.set(FXChain([FXInstance(.blur, enabled: false)]), for: .master)
        let target = FXMappingTarget(scope: .master, kindID: "blur", number: 1, control: .on)
        effects.apply(.press(.hold), to: target)
        effects.apply(.nearest(0), to: target)
        effects.flush()
        XCTAssertEqual(states(master.fxChain), [false])
        for off in [turn(.off, nil), turn(.off, blur)] {
            stage.arm([off], at: start)
            XCTAssertEqual(states(master.renderSnapshot(at: start).fxChain), [false])
            stage.run([off], at: start)
            XCTAssertEqual(states(master.fxChain), [false])
        }
    }

    func testAChainSaysWhenItHasOtherEffects() {
        var count = 0
        let subscription = stage.chainChanges.sink { count += 1 }
        effects.set(FXChain([FXInstance(.blur)]), for: .master)
        XCTAssertEqual(count, 1)
        var chain = master.fxChain
        chain.effects[0].mix = 0.5
        effects.set(chain, for: .master)
        XCTAssertEqual(count, 1, "a value is none")
        subscription.cancel()
    }

    /// Until its time the chain there keeps its trails and frames: they are on the screen.
    func testAnArmedPresetLeavesTheChainBeforeItAlone() throws {
        let renderer = try XCTUnwrap(MasterMixerRenderer())
        effects.set(FXChain([FXInstance(.feedback)]), for: .master)
        master.attachFXRenderer(renderer)
        let trails = try presets.save(named: "Trails", chain: FXChain([FXInstance(.feedback)]))
        let cues = [cue(.effects(.master), .preset) { $0.preset = CuePreset(id: trails.id, name: trails.name) }]
        let time = CACurrentMediaTime() + 60
        stage.arm(cues, at: time)
        XCTAssertEqual(renderer.fxPrepareCount, 1)
        stage.disarm()
        XCTAssertEqual(renderer.fxPrepareCount, 1)
        // A frame that shows at its time was drawn ahead: from then on an edit leaves the new one's alone.
        stage.arm(cues, at: time)
        _ = master.renderSnapshot(at: time)
        effects.set(master.fxChain, for: .master)
        XCTAssertEqual(renderer.fxPrepareCount, 2)
        stage.run(cues, at: time)
        XCTAssertEqual(renderer.fxPrepareCount, 2)
    }

    func testAFaderMovedAfterArmingStillFades() {
        let cues = [cue(.master, .fadeToA)]
        stage.arm(cues, at: start + 1)
        master.crossfade = 0.7
        stage.run(cues, at: start + 1)
        XCTAssertEqual(master.crossfade, 0)
    }

    // MARK: Decks

    func testAFileOpenedAheadPlaysAtItsTime() async throws {
        let deck = openDeck(1)
        master.activate()
        master.setDeckA(2)
        master.setDeckB(nil)
        let url = try media("core-long-silent.mp4")
        let file = try await follow([url])[0]
        let play = cue(.deck(1), .play) { $0.file = file }
        XCTAssertNil(stage.problem(for: play, after: [], isNear: true))
        XCTAssertTrue(stage.loadAhead(play, after: []))
        XCTAssertEqual(stage.readiness(of: play), .loading)
        try await waitUntil("ready") { stage.readiness(of: play) == .ready }
        XCTAssertEqual(deck.playbackState, .paused)
        let time = CACurrentMediaTime()
        XCTAssertEqual(stage.run([play], at: time), [])
        let took = CACurrentMediaTime() - time
        XCTAssertEqual(deck.playbackState, .playing, "at once")
        print("[Cue List] the play call of an open file took \(took * 1000) ms")
        // Again, as after a restart: from its start.
        deck.seek(toNormalized: 0.5)
        stage.run([play], at: time)
        XCTAssertEqual(deck.playbackState, .playing)
        XCTAssertEqual(deck.normalizedPosition, 0, accuracy: 0.05)
        XCTAssertTrue(isSame(deck, url))
    }

    func testItSaysWhenAFileOpenedAheadIsReady() async throws {
        _ = openDeck(1)
        let file = try await follow([try media("core-long-silent.mp4")])[0]
        let play = cue(.deck(1), .play) { $0.file = file }
        var said: CueReadiness?
        let subscription = stage.changes.sink { [stage] in said = stage!.readiness(of: play) }
        defer { subscription.cancel() }
        XCTAssertTrue(stage.loadAhead(play, after: []))
        XCTAssertEqual(stage.readiness(of: play), .loading)
        try await waitUntil("ready") { self.stage.readiness(of: play) == .ready }
        // It says so a turn of the main thread later.
        try await waitUntil("said") { said == .ready }
    }

    func testAFileNotOpenedAheadPlaysOnceItIsThere() async throws {
        let deck = openDeck(1)
        let url = try media("core-long-silent.mp4")
        let play = cue(.deck(1), .play) { $0.file = nil }
        XCTAssertEqual(stage.run([play], at: start), [play.id], "nothing there")
        let file = try await follow([url])[0]
        let open = cue(.deck(1), .play) { $0.file = file }
        let time = CACurrentMediaTime()
        XCTAssertEqual(stage.run([open], at: time), [])
        try await waitUntil("playing") { deck.playbackState == .playing }
        print("[Cue List] a file opened at its time played after \((CACurrentMediaTime() - time) * 1000) ms")
        XCTAssertTrue(isSame(deck, url))
    }

    /// The deck puts the file's range back a turn after the file is there, also with the main thread busy.
    func testAFileOpenedAtItsTimeStartsAtItsRange() async throws {
        let url = try media("core-long-silent.mp4")
        WaveformCache.savePlaybackRange(PlaybackRange(start: 0.5, end: 1), for: url)
        let file = try await follow([url])[0]
        let play = cue(.deck(1), .play) { $0.file = file }
        for busy in [0, 0.02, 0.02, 0.02, 0.02, 0.02, 0.06] {
            let controller = DeckController(
                player: PlayerViewModel(), sync: SyncViewModel(orchestrator: IdleOrchestrator(), inputDevice: Empty().eraseToAnyPublisher()),
                midi: MIDIViewModel(deck: 1, liveInputsEnabled: false))
            controller.start()
            let player = controller.player
            var startedAt: Double?
            let subscription = player.$playbackState.sink { state in
                if state == .playing, startedAt == nil { startedAt = player.normalizedPosition }
            }
            XCTAssertEqual(stage.run([play], at: start), [])
            let deadline = CACurrentMediaTime() + 5
            while startedAt == nil, CACurrentMediaTime() < deadline {
                usleep(UInt32(busy * 1_000_000))
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertGreaterThan(startedAt ?? 0, 0.45, "\(busy)")
            subscription.cancel()
            controller.stop()
        }
    }

    /// A mini deck too, which reads the rest of what the file has saved later.
    func testAMiniDeckStartsAtTheFilesRange() async throws {
        let url = try media("core-long-silent.mp4")
        WaveformCache.savePlaybackRange(PlaybackRange(start: 0.5, end: 1), for: url)
        let file = try await follow([url])[0]
        for _ in 0..<5 {
            let controller = MiniDeckController(number: 101, player: PlayerViewModel(miniDeckNumber: 101),
                                                midi: MIDIViewModel(deck: 101, liveInputsEnabled: false))
            controller.start()
            defer { controller.stop() }
            let player = controller.player
            var startedAt: Double?
            let subscription = player.$playbackState.sink { state in
                if state == .playing, startedAt == nil { startedAt = player.normalizedPosition }
            }
            defer { subscription.cancel() }
            XCTAssertEqual(stage.run([cue(.deck(101), .play) { $0.file = file }], at: start), [])
            try await waitUntil("playing") { startedAt != nil }
            XCTAssertEqual(startedAt ?? 0, 0.5, accuracy: 0.05)
        }
    }

    /// The video plays before its sound is there, with what the file has saved, and an edit made
    /// meanwhile stays.
    func testADeckHasTheFilesCuesBeforeItsSoundIsThere() async throws {
        let url = try media("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: url)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: url) }
        WaveformCache.savePlaybackRange(PlaybackRange(start: 0.25, end: 1), for: url)
        XCTAssertNotNil(WaveformCache.mutateHotCue(at: 0, mutation: .assignIfEmpty(0.5), for: url))
        let controller = DeckController(
            player: PlayerViewModel(), sync: SyncViewModel(orchestrator: IdleOrchestrator(), inputDevice: Empty().eraseToAnyPublisher()),
            midi: MIDIViewModel(deck: 1, liveInputsEnabled: false))
        controller.start()
        defer { controller.stop() }
        let player = controller.player
        players.append(player)
        player.playerService.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
        // Held before the deck hears of the sound.
        let (gate, open) = AsyncStream<Void>.makeStream()
        defer { open.finish() }
        player.playerService.soundExtractedGateForTesting = { for await _ in gate {} }
        XCTAssertTrue(player.loadVideo(url: url))
        try await waitUntil("the range") { player.playbackRange?.start == 0.25 }
        XCTAssertNil(player.earlyAudioURL)
        XCTAssertEqual(player.hotCues[0], 0.5)
        XCTAssertEqual(player.normalizedPosition, 0.25, accuracy: 0.01)
        // Not saved yet, as while an edge is dragged.
        player.setPlaybackRangeEdge(.start, to: 0.4, persist: false)

        open.finish()
        try await waitUntil("the sound") { player.earlyAudioURL != nil && controller.waveform.waveformData != nil }
        XCTAssertEqual(player.playbackRange?.start, 0.4)
        XCTAssertEqual(player.hotCues[0], 0.5)
    }

    /// Play on Load is for files opened by hand: a Load cue, or a file opened ahead, waits.
    func testCuesDoNotPlayOnLoad() async throws {
        let (first, second) = (try media("core-red-silent.mp4"), try media("core-blue-silent.mp4"))
        let files = try await follow([first, second])
        let player = openDeck(1)
        player.togglePlaysOnLoad()
        XCTAssertEqual(stage.run([cue(.deck(1), .load) { $0.file = files[0] }], at: start), [])
        try await waitUntil("loaded") { self.isSame(player, first) && player.audioProcessing == .ready }
        XCTAssertEqual(player.playbackState, .paused)
        // Once the Load cue is done with the deck.
        try await waitUntil("opens ahead") { self.stage.loadAhead(self.cue(.deck(1), .play) { $0.file = files[1] }, after: []) }
        try await waitUntil("opened ahead") { self.isSame(player, second) && player.audioProcessing == .ready }
        XCTAssertEqual(player.playbackState, .paused)
        // By hand again.
        XCTAssertTrue(player.loadVideo(url: first))
        try await waitUntil("plays") { self.isSame(player, first) && player.playbackState == .playing }
    }

    /// Load and a Hot Cue at one time: the hot cue of the new file.
    func testLoadAndHotCueAtOneTime() async throws {
        let deck = openDeck(1)
        let url = try media("core-long-silent.mp4")
        XCTAssertNotNil(WaveformCache.mutateHotCue(at: 2, mutation: .assignIfEmpty(0.5), for: url))
        let file = try await follow([url])[0]
        let load = cue(.deck(1), .load) { $0.file = file }
        let hot = cue(.deck(1), .hotCue) { $0.hotCue = 3 }
        let empty = cue(.deck(1), .hotCue) { $0.hotCue = 4 }
        XCTAssertNil(stage.problem(for: hot, after: [load], isNear: false))
        XCTAssertEqual(stage.problem(for: empty, after: [load], isNear: false), "Hot Cue 4 is empty in \(url.lastPathComponent)")
        XCTAssertEqual(stage.problem(for: hot, after: [], isNear: false), "Deck 1 is empty")
        XCTAssertEqual(stage.run([load, hot], at: start), [])
        try await waitUntil("playing") { deck.playbackState == .playing }
        XCTAssertGreaterThan(deck.normalizedPosition, 0.45)
        // Load alone stops it at its start.
        XCTAssertEqual(stage.run([load], at: start), [])
        XCTAssertEqual(deck.playbackState, .paused)
        XCTAssertEqual(deck.normalizedPosition, 0, accuracy: 0.05)
    }

    /// Buttons would set a cue point or a hot cue here.
    func testCueAndHotCueNeverSetOne() async throws {
        let deck = openDeck(1)
        try await load(try media("core-long-silent.mp4"), on: deck)
        XCTAssertTrue(deck.seek(toNormalized: 0.5))
        let hot = cue(.deck(1), .hotCue)
        XCTAssertEqual(stage.run([hot], at: start), [hot.id])
        XCTAssertEqual(deck.hotCues, HotCueSlots.empty)
        XCTAssertEqual(deck.playbackState, .paused)
        XCTAssertEqual(stage.run([cue(.deck(1), .cue)], at: start), [])
        XCTAssertEqual(deck.cuePoint, 0)
        XCTAssertEqual(deck.normalizedPosition, 0, accuracy: 0.02)
        for kind in [Cue.Kind.play, .play] {
            stage.run([cue(.deck(1), kind)], at: start)
            XCTAssertEqual(deck.playbackState, .playing)
        }
        for kind in [Cue.Kind.pause, .pause] {
            stage.run([cue(.deck(1), kind)], at: start)
            XCTAssertEqual(deck.playbackState, .paused)
        }
        stage.run([cue(.deck(1), .play)], at: start)
        stage.run([cue(.deck(1), .cue)], at: start)
        XCTAssertNotEqual(deck.playbackState, .playing)
    }

    func testADeckMasterShowsIsNotOpenedAhead() async throws {
        let deck = openDeck(1)
        master.setDeckA(1)
        let url = try media("core-long-silent.mp4")
        let file = try await follow([url])[0]
        let play = cue(.deck(1), .play) { $0.file = file }
        master.activate()
        XCTAssertFalse(stage.loadAhead(play, after: []))
        XCTAssertNil(deck.loadedVideoURL)
        XCTAssertEqual(stage.problem(for: play, after: [], isNear: true), "Deck 1 is on Master: opens at its time")
        XCTAssertNil(stage.problem(for: play, after: [], isNear: false), "no news before then")
        // Faded out, it may.
        master.crossfade = 1
        XCTAssertTrue(stage.loadAhead(play, after: []))
        // Master Output closed: a deck that plays is left alone.
        let other = openDeck(2)
        try await load(try media("core-long-silent.mp4"), on: other)
        master.deactivate()
        other.play()
        XCTAssertFalse(stage.loadAhead(cue(.deck(2), .play) { $0.file = file }, after: []))
        other.pause()
        // So is one that shows a live input.
        other.browserInputActive = true
        XCTAssertFalse(stage.loadAhead(cue(.deck(2), .play) { $0.file = file }, after: []))
        XCTAssertEqual(stage.problem(for: cue(.deck(2), .play) { $0.file = file }, after: [], isNear: true),
                       "Deck 2 is in use: opens at its time")
        other.browserInputActive = false
        XCTAssertTrue(stage.loadAhead(cue(.deck(2), .play) { $0.file = file }, after: []))
    }

    /// Opened ahead, a deck is ready once its sound is; at its time a cue plays the video without it.
    func testACueDoesNotWaitForTheSoundAtItsTime() async throws {
        let deck = openDeck(1)
        let sound = try media("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: sound)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: sound) }
        deck.playerService.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
        let (gate, open) = AsyncStream<Void>.makeStream()
        defer { open.finish() }
        deck.playerService.audioReadyGateForTesting = { _ in for await _ in gate {} }
        let file = try await follow([sound])[0]
        let play = cue(.deck(1), .play) { $0.file = file }
        XCTAssertTrue(stage.loadAhead(play, after: []))
        try await waitUntil("the video") { deck.isVideoLoaded }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(stage.readiness(of: play), .loading)
        XCTAssertNil(stage.problem(for: play, after: [], isNear: true))

        stage.run([play], at: CACurrentMediaTime())
        try await waitUntil("plays") { deck.playbackState == .playing }
        XCTAssertNil(deck.playerService.audioCurrentTime)
        open.finish()
        try await waitUntil("the sound joined") { deck.playerService.audioCurrentTime != nil }
        XCTAssertEqual(deck.playbackState, .playing)
    }

    /// Master does not show it, but its sound goes on until its file changes.
    func testAHiddenDeckThatIsHeardIsNotOpenedAhead() async throws {
        let deck = openDeck(1)
        _ = openDeck(2)
        master.setDeckA(2)
        master.activate()
        let sound = try media("core-green-audio.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: sound)
        deck.playerService.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
        let file = try await follow([try media("core-long-silent.mp4")])[0]
        let play = cue(.deck(1), .play) { $0.file = file }
        try await load(sound, on: deck)
        deck.isLooping = true
        deck.play()
        let heard = "Deck 1 is playing sound: opens at its time"
        XCTAssertFalse(stage.loadAhead(play, after: []))
        XCTAssertEqual(stage.problem(for: play, after: [], isNear: true), heard)
        XCTAssertNil(stage.problem(for: play, after: [], isNear: false), "no news before then")
        XCTAssertTrue(isSame(deck, sound))

        // Not heard, it may: whoever waits is told, but not at every step of the volume.
        var changes = 0
        let subscription = stage.changes.sink { _ in changes += 1 }
        defer { subscription.cancel() }
        for step in 1...100 { deck.volume = Float(step) / 100 }
        try await Task.sleep(for: .milliseconds(50))
        // What the deck did just before may still arrive.
        XCTAssertLessThan(changes, 50)
        let silences: [(PlayerViewModel) -> Void] = [{ $0.isMuted = true }, { $0.volume = 0 }, { $0.pause() }]
        for silence in silences {
            deck.isMuted = false
            deck.volume = 1
            deck.play()
            XCTAssertEqual(stage.problem(for: play, after: [], isNear: true), heard)
            try await Task.sleep(for: .milliseconds(50))
            changes = 0
            silence(deck)
            try await waitUntil("told") { changes > 0 }
            XCTAssertNil(stage.problem(for: play, after: [], isNear: true))
        }
        XCTAssertTrue(stage.loadAhead(play, after: []))
        try await waitUntil("ready") { self.stage.readiness(of: play) == .ready }

        // Nor does a clip without sound hold it back, or one whose audio track is empty.
        deck.play()
        let emptyTrack = try media("core-green-silent-track.mp4")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: emptyTrack)
        let files = try await follow([emptyTrack, try media("core-red-silent.mp4")])
        XCTAssertTrue(stage.loadAhead(cue(.deck(1), .play) { $0.file = files[0] }, after: []))
        try await waitUntil("empty track loaded") { self.isSame(deck, emptyTrack) && deck.audioProcessing == .ready }
        XCTAssertNotNil(deck.earlyAudioURL)
        deck.isMuted = false
        deck.volume = 1
        deck.play()
        XCTAssertTrue(stage.loadAhead(cue(.deck(1), .play) { $0.file = files[1] }, after: []))
    }

    /// A fade's target counts from its start, and so does what earlier cues will show.
    func testADeckMasterWillShowIsNotOpenedAhead() async throws {
        let deck = openDeck(1)
        _ = openDeck(2)
        master.setDeckA(1)
        master.setDeckB(2)
        master.crossfade = 1
        master.activate()
        let file = try await follow([try media("core-long-silent.mp4")])[0]
        var play = cue(.deck(1), .play) { $0.file = file }
        play.time = 10
        func at(_ time: Double, _ target: CueTarget, _ kind: Cue.Kind) -> Cue {
            cue(target, kind) { $0.time = time; $0.length = .seconds(1) }
        }
        func problem(after earlier: [Cue]) -> String? { stage.problem(for: play, after: earlier, isNear: true) }

        let fade = at(5, .master, .fadeToA)
        XCTAssertFalse(stage.loadAhead(play, after: [fade]))
        XCTAssertEqual(problem(after: [fade]), "Deck 1 shows on Master before: opens at its time")
        XCTAssertNil(problem(after: [at(5, .master, .fadeToB)]))
        XCTAssertNil(problem(after: [at(10, .master, .fadeToA)]), "together with it")
        // It has only begun: the fader itself is still at B.
        stage.run([fade], at: CACurrentMediaTime())
        XCTAssertEqual(master.crossfade, 1)
        XCTAssertFalse(stage.loadAhead(play, after: []))
        XCTAssertEqual(problem(after: []), "Deck 1 is on Master: opens at its time")
        XCTAssertNil(deck.loadedVideoURL)

        // Layers.
        master.crossfade = 1
        master.setLayersModeEnabled(true)
        let hide = at(5, .abLayer, .hide), hideDeck = at(5, .layer(1), .hide)
        XCTAssertFalse(stage.loadAhead(play, after: [hide]), "its own layer shows it then")
        XCTAssertNil(problem(after: [hide, hideDeck]))
        XCTAssertNil(deck.loadedVideoURL)
        XCTAssertTrue(stage.loadAhead(play, after: [hide, hideDeck]))
    }

    /// A cue may show the layer of a deck while another of the same time opens a file there: the
    /// picture that was hidden stays out of sight. One on Master stays until the file is there.
    func testAHiddenDecksPictureDoesNotComeBackWithItsNextFile() async throws {
        let deck = openDeck(3)
        master.activate()
        master.setLayersModeEnabled(true)
        let old = try media("core-red-silent.mp4"), new = try media("core-blue-silent.mp4")
        let files = try await follow([old, new])
        // Hidden before, shown together with the file.
        let turns: [(before: Cue?, with: Cue?)] = [
            (cue(.layer(3), .hide), cue(.layer(3), .show)), (cue(.master, .off), cue(.master, .on)), (nil, nil)
        ]
        for (turn, cues) in turns.enumerated() {
            try await load(old, on: deck)
            deck.play()
            XCTAssertEqual(stage.run([cues.before].compactMap { $0 }, at: start), [], "\(turn)")
            var isHeld: Bool?
            let subscription = deck.$isOpeningFile.dropFirst().filter { $0 }.sink { _ in
                isHeld = deck.frameOutput.copyMediaFrameSnapshot().pixelBuffer != nil
            }
            defer { subscription.cancel() }
            let play = cue(.deck(3), .play) { $0.file = files[1] }
            XCTAssertEqual(stage.run([play, cues.with].compactMap { $0 }, at: start), [], "\(turn)")
            // In the turn that shows the deck, not once the file's length was read.
            XCTAssertEqual(deck.frameOutput.copyMediaFrameSnapshot().pixelBuffer == nil, cues.before != nil, "\(turn)")
            try await waitUntil("opened") { self.isSame(deck, new) }
            XCTAssertEqual(isHeld, cues.before == nil, "\(turn)")
            try await waitUntil("played") { deck.playbackState == .playing }
            deck.pause()
        }
    }

    /// It would never play: its deck does not play yet, so nothing else says it is in use.
    func testAFileACueIsOpeningIsNotReplacedByTheNext() async throws {
        let deck = openDeck(1)
        let urls = [try media("core-long-silent.mp4"), try media("core-red-silent.mp4")]
        let files = try await follow(urls)
        let first = cue(.deck(1), .play) { $0.file = files[0] }, second = cue(.deck(1), .play) { $0.file = files[1] }
        XCTAssertEqual(stage.run([first], at: start), [])
        XCTAssertFalse(stage.loadAhead(second, after: []))
        try await waitUntil("playing") { deck.playbackState == .playing }
        XCTAssertTrue(isSame(deck, urls[0]))
    }

    /// Behind a keyer, or as another picture's source.
    func testADeckAnEffectShowsIsNotOpenedAhead() async throws {
        let deckA = openDeck(1), deckB = openDeck(2)
        master.setDeckA(1)
        master.setDeckB(2)
        master.crossfade = 0
        master.activate()
        let file = try await follow([try media("core-long-silent.mp4")])[0]
        let play = cue(.deck(2), .play) { $0.file = file }
        func isSeen() -> Bool { stage.problem(for: play, after: [], isNear: true) != nil }
        XCTAssertFalse(isSeen())
        effects.set(FXChain([FXInstance(.lumaKey)]), for: .deck(1))
        XCTAssertTrue(deckA.fxChain.producesAlpha)
        XCTAssertTrue(isSeen())
        XCTAssertFalse(stage.loadAhead(play, after: []))
        XCTAssertNil(deckB.loadedVideoURL)
        effects.set(FXChain(), for: .deck(1))
        XCTAssertFalse(isSeen())
        // Its source is Deck 2 unless set.
        effects.set(FXChain([FXInstance(.displace)]), for: .master)
        XCTAssertTrue(isSeen())
    }

    /// Effects that need no picture leave the other deck in sight around what they draw.
    func testADeckBehindAnEmptyDecksEffectsIsNotOpenedAhead() async throws {
        let deckA = openDeck(1)
        _ = openDeck(2)
        master.setDeckA(1)
        master.setDeckB(2)
        master.crossfade = 0
        master.activate()
        let files = try await follow([try media("core-long-silent.mp4"), try media("core-red-silent.mp4")])
        let play = cue(.deck(2), .play) { $0.file = files[0]; $0.time = 10 }
        func isSeen() -> Bool { stage.problem(for: play, after: [], isNear: true) != nil }
        effects.set(FXChain([FXInstance(.invert)]), for: .deck(1))
        XCTAssertFalse(isSeen())
        effects.set(FXChain([FXInstance(.title)]), for: .deck(1))
        XCTAssertTrue(isSeen())
        // Its own picture covers the deck behind.
        try await load(try media("core-red-silent.mp4"), on: deckA)
        XCTAssertFalse(isSeen())
        // A song has none, and neither has the deck once a cue has opened one.
        let song = try media("core-sound-only.m4a")
        let playSong = cue(.deck(1), .play) { $0.file = try? CueFile(url: song) }
        XCTAssertEqual(stage.problem(for: play, after: [playSong], isNear: true), "Deck 2 shows on Master before: opens at its time")
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: song)
        defer { FFmpegDecoder.setExecutableForTesting(nil, for: song) }
        deckA.playerService.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            return engine
        }
        try await load(song, on: deckA)
        try await waitUntil("the song") { self.isSame(deckA, song) && deckA.audioProcessing == .ready }
        XCTAssertTrue(isSeen())
        XCTAssertFalse(stage.loadAhead(play, after: []))
    }

    /// So will one that an effect shows only after a cue.
    func testADeckAnEffectWillShowIsNotOpenedAhead() async throws {
        _ = openDeck(1)
        let deckB = openDeck(2)
        master.setDeckA(1)
        master.setDeckB(2)
        master.crossfade = 0
        master.activate()
        let file = try await follow([try media("core-long-silent.mp4")])[0]
        let play = cue(.deck(2), .play) { $0.file = file; $0.time = 10 }
        let key = CueEffect(kindID: "luma-key", number: 1)
        func at(_ time: Double, _ kind: Cue.Kind, _ scope: FXScope, _ change: (inout Cue) -> Void) -> Cue {
            cue(.effects(scope), kind) { $0.time = time; change(&$0) }
        }
        effects.set(FXChain([FXInstance(.lumaKey, enabled: false)]), for: .deck(1))
        let on = at(5, .on, .deck(1)) { $0.effect = key }, off = at(5, .off, .deck(1)) { $0.effect = nil }
        XCTAssertNil(stage.problem(for: play, after: [], isNear: true))
        XCTAssertNil(stage.problem(for: play, after: [off], isNear: true))
        XCTAssertEqual(stage.problem(for: play, after: [on], isNear: true), "Deck 2 shows on Master before: opens at its time")
        XCTAssertFalse(stage.loadAhead(play, after: [on]))
        let source = try presets.save(named: "Source", chain: FXChain([FXInstance(.displace)]))
        let load = at(5, .preset, .master) { $0.preset = CuePreset(id: source.id, name: source.name) }
        XCTAssertFalse(stage.loadAhead(play, after: [load]))
        XCTAssertNil(deckB.loadedVideoURL)
        // Off in the same frame it loads.
        XCTAssertTrue(stage.loadAhead(play, after: [at(5, .off, .master) { $0.effect = nil }, load]))
    }

    /// Go right after another list is chosen: its files are not looked up yet.
    func testACueRunBeforeItsFileIsFoundWaitsForIt() async throws {
        let deck = openDeck(1)
        let there = try media("core-long-silent.mp4"), gone = try media("core-red-silent.mp4")
        let files = try [there, gone].map(CueFile.init)
        try FileManager.default.removeItem(at: gone)
        var failed: [UUID] = []
        let subscription = stage.failures.sink { failed.append($0) }
        defer { subscription.cancel() }
        stage.follow(Set(files))
        let load = cue(.deck(1), .load) { $0.file = files[0] }
        XCTAssertEqual(stage.run([load, cue(.deck(1), .play)], at: start), [])
        try await waitUntil("playing") { deck.playbackState == .playing }
        XCTAssertTrue(isSame(deck, there))
        XCTAssertEqual(failed, [])

        let missing = try CueFile(url: there), lost = cue(.deck(1), .play) { $0.file = files[1] }
        stage.follow([missing])
        stage.follow(Set(files))
        XCTAssertEqual(stage.run([lost], at: start), [])
        try await waitUntil("failed") { failed == [lost.id] }
        // Another list, before it was found.
        stage.follow([])
        stage.follow(Set(files))
        XCTAssertEqual(stage.run([lost], at: start), [])
        stage.follow([])
        XCTAssertEqual(failed, [lost.id, lost.id])
        XCTAssertTrue(isSame(deck, there))
    }

    // MARK: Problems

    func testProblemsBeforeRunning() async throws {
        let long = try media("thirty-one-minutes.mkv"), short = try media("core-red-silent.mp4"), gone = try media("core-blue-silent.mp4")
        let files = try [long, short, gone].map(CueFile.init)
        try FileManager.default.removeItem(at: gone)
        stage.follow(Set(files))
        try await waitUntil("files read") { files.allSatisfy(self.stage.hasRead) }
        func play(_ file: CueFile?) -> Cue { cue(.deck(1), .play) { $0.file = file } }
        func problem(_ cue: Cue) -> String? { stage.problem(for: cue, after: [], isNear: false) }

        XCTAssertEqual(problem(play(files[1])), "Deck 1 closed")
        XCTAssertEqual(stage.run([play(files[1])], at: start).count, 1)
        let deck = openDeck(1)
        XCTAssertNil(problem(play(files[1])))
        XCTAssertEqual(problem(play(files[0])), "\(long.lastPathComponent) is over 30 min: asks before opening")
        XCTAssertEqual(problem(play(files[2])), "\(gone.lastPathComponent) missing")
        XCTAssertEqual(stage.run([play(files[2])], at: start).count, 1)
        XCTAssertEqual(problem(play(nil)), "Deck 1 is empty")
        XCTAssertNil(stage.problem(for: play(nil), after: [play(files[1])], isNear: false))
        XCTAssertEqual(problem(cue(.deck(1), .load)), "No file")

        try await load(try media("core-long-silent.mp4"), on: deck)
        XCTAssertEqual(problem(cue(.deck(1), .hotCue)), "Hot Cue 1 is empty in \(deck.videoTitle)")
        deck.toggleMediaLoadLock()
        XCTAssertNil(problem(play(files[1])))
        deck.play()
        XCTAssertEqual(problem(play(files[1])), "Deck 1 media is locked")
        XCTAssertEqual(stage.run([play(files[1])], at: start).count, 1)

        XCTAssertEqual(problem(cue(.master, .on)), "Master Output closed")
        XCTAssertEqual(problem(cue(.layer(101), .show)), "Mini 1 closed")
        XCTAssertEqual(problem(cue(.effects(.deck(3)), .preset)), "Deck 3 closed")
        master.activate()
        XCTAssertNil(problem(cue(.master, .on)))
        XCTAssertEqual(problem(cue(.abLayer, .show)), "Layers is OFF")
        master.setLayersModeEnabled(true)
        XCTAssertNil(problem(cue(.abLayer, .show)))
    }

    /// Asking, then not opening, is a failure the row shows.
    func testALongFileThatIsNotConfirmedFails() async throws {
        let deck = openDeck(1)
        let file = try await follow([try media("thirty-one-minutes.mkv")])[0]
        let play = cue(.deck(1), .play) { $0.file = file }
        var failed: [UUID] = []
        let subscription = stage.failures.sink { failed.append($0) }
        XCTAssertFalse(stage.loadAhead(play, after: []), "it would ask")
        XCTAssertEqual(stage.run([play], at: start), [])
        try await waitUntil("asks") { deck.mediaLoadPreflight.needsConfirmation }
        XCTAssertEqual(failed, [])
        deck.mediaLoadPreflight.cancel()
        try await waitUntil("failed") { failed == [play.id] }
        subscription.cancel()
    }
}
