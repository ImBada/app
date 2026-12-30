import Combine
import Foundation

/// How far a Play cue's file is.
enum CueReadiness: Equatable {
    case loading
    /// Open and paused at its start.
    case ready
}

/// What the cues act on. Tests put another in its place.
@MainActor
protocol CueStaging: AnyObject {
    /// Something changed that `problem` or `readiness` may depend on.
    var changes: AnyPublisher<Void, Never> { get }
    /// A chain has other effects: `effects` may be others too.
    var chainChanges: AnyPublisher<Void, Never> { get }
    /// A cue's file could not be opened after `run` began to.
    var failures: AnyPublisher<UUID, Never> { get }
    /// The files the list's cues open.
    func follow(_ files: Set<CueFile>)
    /// Looks again whether they are there.
    func checkFiles()
    /// Why the cue would not work, or not as meant; `earlier` run before it. `isNear`: its file
    /// should be open by now.
    func problem(for cue: Cue, after earlier: [Cue], isNear: Bool) -> String?
    /// Opens the cue's file ahead, unless the audience would see that, also once `earlier` ran, or
    /// hear it. True once it is on its way.
    func loadAhead(_ cue: Cue, after earlier: [Cue]) -> Bool
    func readiness(of cue: Cue) -> CueReadiness?
    /// The effects a chain has once `earlier` ran, for a cue to turn on or off.
    func effects(in scope: FXScope, after earlier: [Cue]) -> [CueEffect]
    /// The cues will run together at `time` (`CACurrentMediaTime` seconds).
    func arm(_ cues: [Cue], at time: CFTimeInterval)
    func disarm()
    /// Runs the cues, whose time was `time`. Returns those that could not.
    func run(_ cues: [Cue], at time: CFTimeInterval) -> Set<UUID>
}

/// Runs cues on the decks, Master and the effects. A cue sets how things are, never the other way
/// round from what they are, and does not wait for Quantize.
@MainActor
final class CueStage: CueStaging {
    private let master: MasterOutputViewModel
    private let effects: FXMappingEngine
    private var decks: [Int: PlayerViewModel] = [:]
    private let files = CueFiles()

    private let changed = PassthroughSubject<Void, Never>()
    private let failed = PassthroughSubject<UUID, Never>()
    var changes: AnyPublisher<Void, Never> { changed.eraseToAnyPublisher() }
    var chainChanges: AnyPublisher<Void, Never> { effects.restructured.map { _ in }.eraseToAnyPublisher() }
    var failures: AnyPublisher<UUID, Never> { failed.eraseToAnyPublisher() }

    /// What a deck does once the file it is opening is there.
    private enum Start {
        case nothing
        case play
        case hotCue(Int)
    }
    private struct Opening {
        let file: CueFile
        /// Nil until it is known where the file is.
        let url: URL?
        var start: Start
        /// The cue to report when it fails: none for a file opened ahead.
        var cue: UUID?
        let id = UUID()
        /// The file is there, and `start` comes in the next turn.
        var isThere = false
    }
    private var openings: [Int: Opening] = [:]
    private var subscriptions: Set<AnyCancellable> = []
    private var deckSubscriptions: Set<AnyCancellable> = []

    init(master: MasterOutputViewModel, effects: FXMappingEngine,
         decks: AnyPublisher<[Int: PlayerViewModel], Never>? = nil) {
        self.master = master
        self.effects = effects
        (decks ?? MiniDeckRegistry.decksAndMiniDecks()).sink { [weak self] in self?.follow($0) }.store(in: &subscriptions)
        // Published values are stored after they are sent: whoever listens looks in the next turn.
        Publishers.MergeMany(
            master.$isActive.map { _ in }.eraseToAnyPublisher(),
            master.$layerStack.map { _ in }.eraseToAnyPublisher(),
            master.$deckA.map { _ in }.eraseToAnyPublisher(),
            master.$deckB.map { _ in }.eraseToAnyPublisher(),
            master.$crossfade.map { _ in }.eraseToAnyPublisher(),
            files.changes.eraseToAnyPublisher()
        )
        .sink { [weak self] in self?.changed.send() }
        .store(in: &subscriptions)
        files.changes.sink { [weak self] in self?.openFoundFiles() }.store(in: &subscriptions)
        effects.presets?.$presets.sink { [weak self] _ in self?.changed.send() }.store(in: &subscriptions)
    }

    private func follow(_ decks: [Int: PlayerViewModel]) {
        for (number, player) in self.decks where decks[number] !== player { openings[number] = nil }
        self.decks = decks
        deckSubscriptions = []
        for (number, player) in decks {
            Publishers.MergeMany(
                player.$isVideoLoaded.map { _ in }.eraseToAnyPublisher(),
                player.$loadedVideoURL.map { _ in }.eraseToAnyPublisher(),
                player.$audioProcessing.map { _ in }.eraseToAnyPublisher(),
                player.$playbackState.map { _ in }.eraseToAnyPublisher(),
                player.$hotCues.map { _ in }.eraseToAnyPublisher(),
                player.$isMediaLoadLocked.map { _ in }.eraseToAnyPublisher(),
                player.$browserInputActive.map { _ in }.eraseToAnyPublisher(),
                player.$syphonInputActive.map { _ in }.eraseToAnyPublisher(),
                // Not at every step of the volume.
                player.$volume.combineLatest(player.$isMuted) { $0 > 0 && !$1 }.removeDuplicates().map { _ in }
                    .eraseToAnyPublisher(),
                player.mediaLoadPreflight.$state.map { _ in }.eraseToAnyPublisher()
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.finishOpening(on: number)
                self?.changed.send()
            }
            .store(in: &deckSubscriptions)
        }
        changed.send()
    }

    func follow(_ files: Set<CueFile>) {
        self.files.follow(files)
        openFoundFiles()
    }
    func checkFiles() { files.read() }
    #if VJDECK_TESTING
    func hasRead(_ file: CueFile) -> Bool { files.infos[file] != nil }
    #endif

    // MARK: - Problems

    func problem(for cue: Cue, after earlier: [Cue], isNear: Bool) -> String? {
        switch cue.target {
        case .deck(let number): return deckProblem(for: cue, on: number, after: earlier, isNear: isNear)
        case .master, .effects(.master):
            if effects.isDisabled, cue.target != .master { return Self.fxDisabled }
            if let missing = effectsProblem(for: cue, after: earlier) { return missing }
            return master.isActive ? nil : "Master Output closed"
        case .effects(.deck(let number)):
            if effects.isDisabled { return Self.fxDisabled }
            return decks[number] == nil ? "\(MiniDeckNumbers.title(for: number)) closed" : effectsProblem(for: cue, after: earlier)
        case .abLayer: return layersProblem
        case .layer(let deck):
            guard decks[deck] != nil else { return "\(MiniDeckNumbers.title(for: deck)) closed" }
            if let layersProblem { return layersProblem }
            // The A/B layer shows it, until a cue before this one hides that.
            let hidesAB = earlier.contains { $0.target == .abLayer && $0.kind == .hide }
            return master.regularLayer(forDeck: deck) != nil || hidesAB ? nil : "\(MiniDeckNumbers.title(for: deck)) is in A/B"
        }
    }

    private static let fxDisabled = "FX is disabled in Settings"

    private var layersProblem: String? {
        guard master.isActive else { return "Master Output closed" }
        return master.isLayersModeEnabled ? nil : "Layers is OFF"
    }

    private func effectsProblem(for cue: Cue, after earlier: [Cue]) -> String? {
        if cue.switchesEffects, case .effects(let scope) = cue.target {
            guard let effect = cue.effect else { return cue.kind == .on ? "No effect" : nil }
            let (chain, preset) = chain(in: scope, after: earlier)
            guard !CueEffect.all(in: chain).contains(effect) else { return nil }
            return "\(effect.title) not in " + (preset.map { "“\($0)”" } ?? scope.title)
        }
        guard cue.kind == .preset, let preset = cue.preset, presetIsGone(cue) else { return nil }
        return "Preset “\(preset.name)” deleted"
    }

    /// The chain once `earlier` ran, as far as which effects it has, and the name of the preset that
    /// one of them loads. One that is gone will not.
    private func chain(in scope: FXScope, after earlier: [Cue]) -> (chain: FXChain, preset: String?) {
        for cue in earlier.reversed() where cue.target == .effects(scope) && cue.kind == .preset {
            guard let id = cue.preset?.id else { return (FXChain(), nil) }
            if let preset = effects.presets?.preset(id: id) { return (preset.chain, preset.name) }
        }
        // A closed deck's comes back with it, and while FX is disabled, all do later.
        return (effects.chain(for: scope) ?? effects.autosave?.chains[scope] ?? FXChain(), nil)
    }

    func effects(in scope: FXScope, after earlier: [Cue]) -> [CueEffect] {
        CueEffect.all(in: chain(in: scope, after: earlier).chain)
    }

    private func deckProblem(for cue: Cue, on number: Int, after earlier: [Cue], isNear: Bool) -> String? {
        guard let player = decks[number] else { return "Deck \(number) closed" }
        // What the deck will have by then, where a cue opens it.
        let expected = earlier.last { $0.target == cue.target && $0.kind.usesFile && $0.file != nil }?.file
        if cue.kind.usesFile, let file = cue.file {
            guard let info = files.infos[file] else { return nil }
            guard let url = info.url else { return "\(file.name) missing" }
            if has(url, player) { return nil }
            if player.isMediaChangeBlocked { return "Deck \(number) media is locked" }
            if info.asksBeforeOpening {
                return info.duration == nil ? "\(file.name) asks before opening" : "\(file.name) is over 30 min: asks before opening"
            }
            guard cue.kind == .play, isNear, openings[number]?.url != url else { return nil }
            if isSeen(number) { return "Deck \(number) is \(master.isActive ? "on Master" : "in use"): opens at its time" }
            if isHeard(player) { return "Deck \(number) is playing sound: opens at its time" }
            return isSeen(number, after: earlier.filter { $0.time != cue.time })
                ? "Deck \(number) shows on Master before: opens at its time" : nil
        }
        switch cue.kind {
        case .load: return "No file"
        case .play:
            return expected != nil || openings[number] != nil || hasMedia(player) ? nil : "Deck \(number) is empty"
        case .hotCue:
            let slot = cue.hotCue - 1
            if let expected {
                guard let info = files.infos[expected], info.url != nil, info.hotCues[slot] == nil else { return nil }
                return "Hot Cue \(cue.hotCue) is empty in \(expected.name)"
            }
            if openings[number] != nil { return nil }
            guard hasMedia(player) else { return "Deck \(number) is empty" }
            return player.hotCues[slot] == nil ? "Hot Cue \(cue.hotCue) is empty in \(player.videoTitle)" : nil
        default: return nil
        }
    }

    private func hasMedia(_ player: PlayerViewModel) -> Bool { player.isVideoLoaded || player.browserInputActive }

    /// The deck has no picture: it is empty, or plays a song without a cover.
    private func hasNoPicture(_ number: Int) -> Bool {
        guard let player = decks[number], !player.syphonInputActive, !player.browserInputActive else { return false }
        return !player.isVideoLoaded || !player.frameOutput.copyMediaFrameSnapshot().hasPicture
    }

    /// The file can be played there. Its sound may still be on its way, and joins it then.
    private func has(_ url: URL, _ player: PlayerViewModel) -> Bool {
        player.isVideoLoaded && player.loadedVideoURL?.standardizedFileURL == url.standardizedFileURL
    }

    /// Whether the audience would see the deck's file change: Master shows the deck, or will once
    /// a fade is there or `earlier` ran. With Master Output closed, its own output has it: it
    /// plays, or shows a picture or a live input.
    private func isSeen(_ number: Int, after earlier: [Cue] = []) -> Bool {
        guard master.isActive else {
            guard let player = decks[number] else { return false }
            return player.playbackState == .playing || player.syphonInputActive || player.browserInputActive
                || (player.isVideoLoaded && player.isStillImage)
                || (hasNoPicture(number) && effects.chain(for: .deck(number))?.drawsAlone == true)
        }
        var stack = master.layerStack
        // Those that `earlier` changed.
        var chains: [FXScope: FXChain] = [:]
        func chain(_ scope: FXScope) -> FXChain? { chains[scope] ?? effects.chain(for: scope) }
        // Decks where `earlier` opens a song, which may have no picture.
        var songs: Set<Int> = []
        func isShown(_ crossfade: Float) -> Bool {
            let visibility = BeatClockSourceRules.visibility(
                layersEnabled: master.isLayersModeEnabled, stack: stack, deckA: master.deckA, deckB: master.deckB,
                crossfade: Double(crossfade), openDecks: Set(decks.keys))
            var shown = Set(visibility.filter { $0.value.weight > 0 }.keys)
            // A keyer shows the other deck behind its own, and so do effects on a deck without a picture.
            func hasGaps(_ number: Int) -> Bool {
                guard let chain = chain(.deck(number)) else { return false }
                return chain.producesAlpha || (chain.drawsAlone && (songs.contains(number) || hasNoPicture(number)))
            }
            if !master.isLayersModeEnabled || stack.isABMixerEffectivelyVisible, let a = master.deckA, let b = master.deckB {
                if shown.contains(a), hasGaps(a) { shown.insert(b) }
                if shown.contains(b), hasGaps(b) { shown.insert(a) }
            }
            // So does an effect that takes its picture.
            let readers = [chain(.master)].compactMap { $0 } + shown.compactMap { chain(.deck($0)) }
            return shown.contains(number) || readers.contains { $0.sourceDecks & (1 << UInt64(number)) != 0 }
        }
        let faders = [master.crossfade] + master.fadeTargets
        if faders.contains(where: isShown) { return true }
        var fader = faders.last ?? 0
        var layers: [MasterOutputViewModel.CueChange.Layer] = []
        var together: [Cue] = []
        for (index, cue) in earlier.enumerated() {
            switch cue.target {
            case .master where cue.kind.usesLength: fader = cue.kind == .fadeToA ? 0 : 1
            case .abLayer, .layer:
                layers.append(layerChange(cue))
                stack = master.layerStack(after: layers)
            case .deck(let deck):
                if cue.kind.usesFile, let file = cue.file, MediaFileSupport.isSong(named: file.name) { songs.insert(deck) }
            default: break
            }
            // Those of one time change together.
            together.append(cue)
            if index + 1 < earlier.count, earlier[index + 1].time == cue.time { continue }
            for (scope, change) in effectChanges(together) {
                if let chain = chain(scope) { chains[scope] = effects.chain(chain, after: change, in: scope) }
            }
            together = []
            if isShown(fader) { return true }
        }
        return false
    }

    /// Whether opening a file would cut off the sound of the deck's own, which plays wherever its
    /// picture is. A routed tab's goes on without the deck.
    private func isHeard(_ player: PlayerViewModel) -> Bool {
        player.playbackState == .playing && !player.isMuted && player.volume > 0 && player.mediaHasSound
    }

    // MARK: - Opening files

    func loadAhead(_ cue: Cue, after earlier: [Cue]) -> Bool {
        guard cue.kind == .play, let file = cue.file, case .deck(let number) = cue.target, let player = decks[number],
              let info = files.infos[file], let url = info.url else { return false }
        // A cue that ran still waits for its own file there.
        guard openings[number]?.cue == nil else { return false }
        if openings[number]?.url == url { return true }
        guard !info.asksBeforeOpening, !player.isMediaChangeBlocked, !isHeard(player),
              !isSeen(number, after: earlier) else { return false }
        if has(url, player) {
            // Already there, wherever it is: its time puts it at its start.
            guard player.playbackState != .playing else { return true }
            player.returnToStart()
            return true
        }
        return open(file, at: url, on: number, player, then: .nothing, for: nil)
    }

    func readiness(of cue: Cue) -> CueReadiness? {
        guard cue.kind == .play, let file = cue.file, case .deck(let number) = cue.target, let player = decks[number],
              let url = files.infos[file]?.url else { return nil }
        if openings[number]?.url == url { return player.mediaLoadPreflight.needsConfirmation ? nil : .loading }
        guard has(url, player), player.playbackState != .playing else { return nil }
        return player.audioProcessing == .processing ? .loading : .ready
    }

    private func open(_ file: CueFile, at url: URL, on number: Int, _ player: PlayerViewModel, then start: Start, for cue: UUID?) -> Bool {
        // Set first: a still picture may be there before this returns.
        openings[number] = Opening(file: file, url: url, start: start, cue: cue)
        // A cue of the same time may show the deck, or turn Master on: not with the picture nobody saw.
        let holdsPicture = !master.isActive || (master.masterOpacity > 0 && isSeen(number))
        // Its length is known already. Reading it again would leave that picture up meanwhile.
        let checksLength = files.infos[file]?.asksBeforeOpening ?? true
        guard player.loadVideo(url: url, holdsPicture: holdsPicture, checksLength: checksLength,
                               allowsPlayOnLoad: false) else {
            openings[number] = nil
            return false
        }
        return true
    }

    /// Does what waited for the deck's file, once it is there.
    private func finishOpening(on number: Int) {
        guard let opening = openings[number], let url = opening.url, let player = decks[number] else { return }
        let id = opening.id
        if has(url, player) {
            guard !opening.isThere else { return }
            openings[number]?.isThere = true
            // The deck publishes that its file is there before it has put back what was kept of it.
            DispatchQueue.main.async { [weak self] in
                guard let self, let opening = self.openings[number], opening.id == id, let player = self.decks[number] else { return }
                self.openings[number] = nil
                let isStarted = self.has(url, player) && self.start(opening.start, player, url: url)
                if !isStarted, let cue = opening.cue { self.failed.send(cue) }
                self.changed.send()
            }
            return
        }
        // Still asking, or opening.
        guard !player.mediaLoadPreflight.isActive, player.audioProcessing != .processing else { return }
        // A picture has no audio to wait for: its file is still on its way.
        if !player.isVideoLoaded, player.currentLoadID() != nil { return }
        // Not opened, not confirmed, or another file was opened instead.
        openings[number] = nil
        if let cue = opening.cue { failed.send(cue) }
    }

    /// Cues ran before it was known where their files are.
    private func openFoundFiles() {
        for (number, opening) in openings where opening.url == nil {
            let info = files.infos[opening.file]
            // Still being looked for.
            if info == nil, files.files.contains(opening.file) { continue }
            openings[number] = nil
            guard let url = info?.url, let player = decks[number],
                  begin(opening.file, at: url, on: number, player, then: opening.start, for: opening.cue) else {
                if let cue = opening.cue { failed.send(cue) }
                continue
            }
        }
    }

    /// Does `start` with the file from its start, opened first if it is not there.
    private func begin(_ file: CueFile, at url: URL, on number: Int, _ player: PlayerViewModel, then start: Start, for cue: UUID?) -> Bool {
        guard has(url, player) else { return open(file, at: url, on: number, player, then: start, for: cue) }
        openings[number] = nil
        if case .nothing = start { player.pause() }
        player.returnToStart()
        return self.start(start, player, url: url)
    }

    private func start(_ start: Start, _ player: PlayerViewModel, url: URL) -> Bool {
        switch start {
        case .nothing: return true
        case .play:
            player.playForCue()
            return true
        case .hotCue(let index):
            let saved = files.infos.values.first { $0.url == url }?.hotCues[index]
            return player.playHotCue(at: index, saved: saved)
        }
    }

    // MARK: - Running

    func arm(_ cues: [Cue], at time: CFTimeInterval) {
        disarm()
        if let change = masterChange(cues) { master.armCues(change, at: time) }
        for (scope, change) in effectChanges(cues) { effects.armCue(change, in: scope, at: time) }
    }

    func disarm() {
        master.disarmCues()
        effects.disarmCues()
    }

    @discardableResult
    func run(_ cues: [Cue], at time: CFTimeInterval) -> Set<UUID> {
        var failures: Set<UUID> = []
        // The renderers have the rest already: a deck starts only now.
        for cue in cues {
            guard case .deck(let number) = cue.target else { continue }
            guard let player = decks[number], runOnDeck(cue, number, player) else {
                failures.insert(cue.id)
                continue
            }
        }
        if let change = masterChange(cues) { master.runCues(change, at: time) }
        for (scope, change) in effectChanges(cues) {
            let misses = effects.runCue(change, in: scope)
            for cue in cues where cue.target == .effects(scope) && isMissed(cue, misses) { failures.insert(cue.id) }
        }
        for cue in cues {
            if case .layer(let deck) = cue.target, master.regularLayer(forDeck: deck) == nil { failures.insert(cue.id) }
        }
        return failures
    }

    /// Everything the cues change on Master, as one. The last cue wins where two change the same.
    private func masterChange(_ cues: [Cue]) -> MasterOutputViewModel.CueChange? {
        var change = MasterOutputViewModel.CueChange()
        var isEmpty = true
        for cue in cues {
            switch (cue.target, cue.kind) {
            case (.master, .on): change.opacity = 1
            case (.master, .off): change.opacity = 0
            case (.master, .opacity): change.opacity = cue.opacity
            case (.master, .fadeToA): change.fade = (0, cue.length.fade)
            case (.master, .fadeToB): change.fade = (1, cue.length.fade)
            case (.abLayer, _), (.layer, _): change.layers.append(layerChange(cue))
            default: continue
            }
            isEmpty = false
        }
        return isEmpty ? nil : change
    }

    private func layerChange(_ cue: Cue) -> MasterOutputViewModel.CueChange.Layer {
        let deck: Int? = if case .layer(let deck) = cue.target { deck } else { nil }
        return MasterOutputViewModel.CueChange.Layer(
            deck: deck,
            enabled: cue.kind == .show ? true : cue.kind == .hide ? false : nil,
            opacity: cue.kind == .opacity ? cue.opacity : nil)
    }

    /// Everything the cues change on each chain. The last cue wins where two change the same.
    private func effectChanges(_ cues: [Cue]) -> [FXScope: FXCueChange] {
        cues.reduce(into: [:]) { result, cue in
            guard case .effects(let scope) = cue.target else { return }
            var change = result[scope] ?? FXCueChange()
            if cue.kind == .preset {
                change.load = cue.preset.map { .preset($0.id) } ?? .nothing
            } else if let effect = cue.effect {
                change.states[effect] = cue.kind == .on
            } else if cue.kind == .off {
                change.turnsAllOff = true
            }
            result[scope] = change
        }
    }

    /// `misses` are nil when the deck is gone.
    private func isMissed(_ cue: Cue, _ misses: FXMappingEngine.CueMisses?) -> Bool {
        guard let misses else { return true }
        if cue.kind == .preset { return misses.preset && presetIsGone(cue) }
        return cue.effect.map(misses.effects.contains) ?? (cue.kind == .on)
    }

    private func presetIsGone(_ cue: Cue) -> Bool { cue.preset.map { effects.presets?.preset(id: $0.id) == nil } ?? false }

    private func runOnDeck(_ cue: Cue, _ number: Int, _ player: PlayerViewModel) -> Bool {
        if cue.kind.usesFile, let file = cue.file {
            let start: Start = cue.kind == .play ? .play : .nothing
            guard let info = files.infos[file] else {
                openings[number] = Opening(file: file, url: nil, start: start, cue: cue.id)
                return true
            }
            guard let url = info.url else { return false }
            if openings[number]?.url == url {
                openings[number]?.start = start
                openings[number]?.cue = cue.id
                return true
            }
            return begin(file, at: url, on: number, player, then: start, for: cue.id)
        }
        if openings[number] != nil {
            // The file it is for is still opening.
            switch cue.kind {
            case .play: openings[number]?.start = .play
            case .hotCue: openings[number]?.start = .hotCue(cue.hotCue - 1)
            case .pause, .cue, .stop: openings[number]?.start = .nothing
            default: return false
            }
            openings[number]?.cue = cue.id
            return true
        }
        switch cue.kind {
        case .play:
            guard hasMedia(player) else { return false }
            player.playForCue()
        case .pause: player.pause()
        case .cue: player.returnToCuePoint()
        case .hotCue: return player.playHotCue(at: cue.hotCue - 1)
        case .stop: player.stop()
        default: return false
        }
        return true
    }
}

private extension CueLength {
    var fade: MasterFade.Length {
        switch self {
        case .instant: return .beats(0)
        case .seconds(let seconds): return .seconds(seconds)
        case .beats(let beats): return .beats(Double(beats))
        }
    }
}
