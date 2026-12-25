import Combine
import Foundation
import QuartzCore

/// Whose sound each Effects tab reacts to (#131): the tab's choice, and the deck that Auto comes
/// to. It works them out again only when something they depend on changes (a fader, a layer, a
/// deck's playback or media), never per frame, and gives each deck's and Master's listener the
/// deck or the microphone to hear; the render thread reads on from there. The microphone is on
/// only while a tab that chose it reacts, or shows its levels.
@MainActor
final class FXAudioModel {
    private let master: MasterOutputViewModel
    /// Keeps the tabs' choices between launches; nil in tests and previews.
    private let storage: FXChainAutosave?
    /// Nil where tabs cannot choose it: tests and previews.
    let microphone: FXMicrophone?
    private let now: () -> CFTimeInterval
    /// Whether the scope's chain has a control set to react to the sound.
    var listens: (FXScope) -> Bool = { _ in false }
    /// After a tab's source, the deck it hears or the microphone's state changes.
    let changes = PassthroughSubject<Void, Never>()
    /// The tab whose levels a window shows.
    var meteredScope: FXScope? {
        didSet { if meteredScope != oldValue { update() } }
    }

    private var sources: [FXScope: FXAudioSource] = [:]
    /// The deck each tab hears.
    private(set) var heardDecks: [FXScope: Int] = [:]
    private var decks: [Int: TrackedDeck] = [:]
    /// What each listener was given last.
    private var follows: [FXScope: Follow] = [:]
    /// The scopes whose chains reacted when last asked.
    private var listening = Set<FXScope>()
    private var subscriptions: Set<AnyCancellable> = []
    private var needsUpdate = false

    private final class TrackedDeck {
        let player: PlayerViewModel
        var subscription: AnyCancellable?
        /// When it last started playing without a stop since; nil while it does not play.
        var playStartedAt: CFTimeInterval?
        var media: DeckMediaIdentity?

        init(player: PlayerViewModel) {
            self.player = player
        }
    }

    private enum Follow {
        case deck(PlayerViewModel, PlayerBeatClockReader.Media, WaveformDetail)
        case microphone(LiveSoundLevels)

        func matches(_ other: Follow?) -> Bool {
            switch (self, other) {
            case let (.deck(player, media, track), .deck(otherPlayer, otherMedia, otherTrack)):
                return player === otherPlayer && track === otherTrack && media.isSame(as: otherMedia)
            case (.microphone, .microphone):
                return true
            default:
                return false
            }
        }

        @MainActor
        var source: FXAudioListener.Source {
            switch self {
            case let .deck(player, media, track):
                return .deck(PlayerBeatClockReader(player: player, media: media, needsAudio: true), track)
            case .microphone(let levels):
                return .microphone(levels)
            }
        }
    }

    init(master: MasterOutputViewModel, storage: FXChainAutosave? = nil, microphone: FXMicrophone? = nil,
         now: @escaping () -> CFTimeInterval = { CACurrentMediaTime() }) {
        self.master = master
        self.storage = storage
        self.microphone = microphone
        self.now = now
        for (scope, path) in storage?.audioSources ?? [:] { sources[scope] = FXAudioSource(path: path) }
        let masterChanges: [AnyPublisher<Void, Never>] = [
            master.$isActive.map { _ in () }.eraseToAnyPublisher(),
            master.$deckA.map { _ in () }.eraseToAnyPublisher(),
            master.$deckB.map { _ in () }.eraseToAnyPublisher(),
            master.$crossfade.map { _ in () }.eraseToAnyPublisher(),
            master.$layerStack.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(masterChanges)
            .dropFirst(masterChanges.count)
            .sink { [weak self] in self?.setNeedsUpdate() }
            .store(in: &subscriptions)
        microphone?.didChange = { [weak self] in self?.changes.send() }
    }

    // MARK: The window

    /// Open decks and mini decks, which a tab can choose.
    var openDecks: [Int] { decks.keys.sorted() }

    func source(for scope: FXScope) -> FXAudioSource {
        sources[scope] ?? .auto
    }

    func setSource(_ source: FXAudioSource, for scope: FXScope) {
        storage?.setAudioSource(source == .auto ? nil : source.path, for: scope)
        // Choosing the microphone again asks for it again.
        if source == .microphone { microphone?.retry() }
        guard source != self.source(for: scope) else { return }
        sources[scope] = source == .auto ? nil : source
        update()
        changes.send()
    }

    /// Takes the tabs' sources from the storage again, after a layout replaced them there.
    func reloadSources() {
        sources = [:]
        for (scope, path) in storage?.audioSources ?? [:] { sources[scope] = FXAudioSource(path: path) }
        update()
        changes.send()
    }

    /// What the scope's effects hear, for the window's meters and moving dots.
    func listener(for scope: FXScope) -> FXAudioListener? {
        switch scope {
        case .deck(let number): return decks[number]?.player.fxAudio
        case .master: return master.fxAudio
        }
    }

    // MARK: Changes

    func updateDecks(_ players: [Int: PlayerViewModel]) {
        for (number, deck) in decks where players[number] !== deck.player {
            decks[number] = nil
            // Its listener may hold the player itself.
            follows[.deck(number)] = nil
            deck.player.fxAudio.listen(to: nil)
            if deck.player.needsSound { deck.player.needsSound = false }
        }
        for (number, player) in players where decks[number] == nil {
            let deck = TrackedDeck(player: player)
            let changes: [AnyPublisher<Void, Never>] = [
                player.$playbackState.map { _ in () }.eraseToAnyPublisher(),
                player.$shownSound.map { _ in () }.eraseToAnyPublisher(),
                player.$loadedVideoURL.map { _ in () }.eraseToAnyPublisher(),
                player.$isVideoLoaded.map { _ in () }.eraseToAnyPublisher(),
                player.$browserInputActive.map { _ in () }.eraseToAnyPublisher(),
                player.$browserInputTabID.map { _ in () }.eraseToAnyPublisher(),
                player.$syphonInputActive.map { _ in () }.eraseToAnyPublisher(),
            ]
            deck.subscription = Publishers.MergeMany(changes)
                .dropFirst(changes.count)
                .sink { [weak self] in self?.setNeedsUpdate() }
            decks[number] = deck
        }
        update()
        changes.send()
    }

    /// The scope's chain changed: the first control that reacts, or the last one gone, may turn
    /// the microphone on or off, or start or end the reading of a mini deck's levels.
    func chainDidChange(for scope: FXScope) {
        if listens(scope) != listening.contains(scope) { setNeedsUpdate() }
    }

    /// `@Published` sends before the value is stored, so the decks are read on the next turn.
    private func setNeedsUpdate() {
        guard !needsUpdate else { return }
        needsUpdate = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsUpdate else { return }
            self.update()
        }
    }

    /// Brings what each tab hears up to date.
    func update() {
        needsUpdate = false
        let time = now()
        for deck in decks.values {
            let media = DeckMediaIdentity(deck.player)
            if media != deck.media {
                deck.media = media
                deck.playStartedAt = nil
            }
            if deck.player.playbackState != .playing {
                deck.playStartedAt = nil
            } else if deck.playStartedAt == nil {
                deck.playStartedAt = time
            }
        }
        let scopes = decks.keys.map(FXScope.deck) + [.master]
        var heard: [FXScope: Int] = [:]
        for scope in scopes {
            var follow: Follow?
            switch source(for: scope) {
            case .microphone: follow = (microphone?.levels).map(Follow.microphone)
            case .deck(let number): heard[scope] = decks[number] == nil ? nil : number
            case .auto:
                if case .deck(let number) = scope { heard[scope] = number } else { heard[scope] = deckMasterHears(at: time) }
            }
            if let player = heard[scope].flatMap({ decks[$0]?.player }) { follow = self.follow(player) }
            guard follow != nil || follows[scope] != nil, follow?.matches(follows[scope]) != true else { continue }
            follows[scope] = follow
            listener(for: scope)?.listen(to: follow?.source)
        }
        listening = Set(scopes.filter(listens))
        let read = Set(heard.filter { listening.contains($0.key) || $0.key == meteredScope }.values)
        for (number, deck) in decks where deck.player.needsSound != read.contains(number) {
            deck.player.needsSound = read.contains(number)
        }
        microphone?.setListening(scopes.contains { scope in
            guard source(for: scope) == .microphone else { return false }
            // Master's chain runs only while Master Output is open.
            return scope == meteredScope || (listening.contains(scope) && (scope != .master || master.isActive))
        })
        if heard != heardDecks {
            heardDecks = heard
            changes.send()
        }
    }

    private func follow(_ player: PlayerViewModel) -> Follow? {
        player.shownSound.track.map { .deck(player, PlayerBeatClockReader.media(of: player), $0) }
    }

    /// For Master's Auto: of the decks that sound, the one Master Output shows most, by the BPM
    /// Clock's rule. When it shows none of them, or is closed, the one that started playing last.
    private func deckMasterHears(at time: CFTimeInterval) -> Int? {
        let sounding = decks.keys.sorted().map { number in
            BeatClockSourceRules.Deck(number: number, canBeFollowed: canBeHeard(decks[number]!.player),
                                      playStartedAt: decks[number]!.playStartedAt)
        }
        let current = heardDecks[.master]
        if master.isActive {
            let visibility = BeatClockSourceRules.visibility(
                layersEnabled: master.isLayersModeEnabled, stack: master.layerStack,
                deckA: master.deckA, deckB: master.deckB, crossfade: Double(master.crossfade), openDecks: Set(decks.keys)
            )
            let shown = BeatClockSourceRules.autoPick(decks: sounding, visibility: visibility, current: current, now: time)
            if let deck = shown.deck { return deck }
        }
        return BeatClockSourceRules.autoPick(decks: sounding, visibility: nil, current: current, now: time,
                                             minimumPlayRun: 0).deck
    }

    private func canBeHeard(_ player: PlayerViewModel) -> Bool {
        guard player.playbackState == .playing, !player.syphonInputActive else { return false }
        if case .none = player.shownSound { return false }
        return true
    }
}
