import AppKit
import Combine
import QuartzCore

/// The BPM Clock's main-thread side: which source the beat clock follows, tap tempo and the
/// window's buttons, and what the window shows. It works out the source again only when
/// something it depends on changes (a fader, a layer, a deck's playback or grid), never per
/// frame; the clock itself runs on from what it was last given.
@MainActor
final class BeatClockModel {
    /// What the source picker is set to. A pinned deck is followed only while it can give a BPM.
    enum Mode: Equatable {
        case auto
        case deck(Int)
        case tap
    }

    /// What a deck's tile shows where its BPM goes.
    enum TileStatus: Equatable {
        case bpm(Double)
        case empty
        case syphon
        case noGrid
        case paused
    }

    struct Tile: Equatable {
        let number: Int
        /// Its place on Master Output; nil while Master Output is closed or it is not on it.
        let role: BeatClockSourceRules.Role?
        let status: TileStatus
        /// How much of it Master Output shows, 0…1; nil while Master Output is closed.
        let visibility: Double?
        /// When it last started playing without a stop since, shown while Master Output is closed.
        let playStartedAt: CFTimeInterval?
        let isFollowed: Bool
    }

    struct Status: Equatable {
        var mode: Mode = .auto
        /// The deck the clock follows; nil in Tap and Hold.
        var followed: Int?
        var reason = "Hold · none visible"
        /// ×2 or ÷2 on the followed deck's BPM; 1 otherwise.
        var multiplier: Double = 1
        /// Open decks in number order.
        var tiles: [Tile] = []
        var masterIsActive = false

        /// −/+ change the BPM only while no deck is followed.
        var adjustsBPM: Bool { followed == nil }
    }

    /// The decks that can be followed: mini decks have no beat grid.
    static let deckNumbers = 1...4
    static let multiplierRange: ClosedRange<Double> = 0.25...4
    /// Where ×2, ÷2, − and + keep the BPM in Tap and Hold.
    static let freeBPMRange: ClosedRange<Double> = 20...480

    @Published private(set) var status = Status()
    let clock: BeatClock
    /// The window's Q button turns it.
    let quantizer: BeatQuantizer
    let midi: MIDIViewModel?
    private let master: MasterOutputViewModel
    /// Sends this clock to other apps. Nil in tests.
    private let midiClock: MIDIClockOutput?
    private let now: () -> CFTimeInterval

    private var decks: [Int: TrackedDeck] = [:]
    private var openPlayers: [Int: PlayerViewModel] = [:]
    private var tapTempo = BeatTapTempo()
    /// The deck, grid and input the clock follows, to tell when it must start following anew.
    private var followKey: FollowKey?
    private var subscriptions: Set<AnyCancellable> = []
    private var needsUpdate = false
    private var playRunCheck: DispatchWorkItem?

    private struct FollowKey {
        let deck: Int
        let grid: BeatGrid
        let media: PlayerBeatClockReader.Media

        func matches(_ other: FollowKey?) -> Bool {
            guard let other else { return false }
            return deck == other.deck && grid === other.grid && media.isSame(as: other.media)
        }
    }

    /// One open deck and what Auto needs from it.
    private final class TrackedDeck {
        let player: PlayerViewModel
        var subscription: AnyCancellable?
        var grid: BeatGrid?
        var map: BeatMap?
        var playStartedAt: CFTimeInterval?
        var media: DeckMediaIdentity?

        init(player: PlayerViewModel) {
            self.player = player
        }
    }

    init(clock: BeatClock = .shared, master: MasterOutputViewModel,
         decks: AnyPublisher<[Int: PlayerViewModel], Never>, midi: MIDIViewModel?,
         midiClock: MIDIClockOutput? = nil,
         now: @escaping () -> CFTimeInterval = { CACurrentMediaTime() }) {
        self.clock = clock
        self.master = master
        quantizer = master.quantizer
        self.midi = midi
        self.midiClock = midiClock
        self.now = now

        decks
            .sink { [weak self] players in
                self?.openPlayers = players.filter { Self.deckNumbers.contains($0.key) }
                self?.setNeedsUpdate()
            }
            .store(in: &subscriptions)
        let masterChanges: [AnyPublisher<Void, Never>] = [
            master.$isActive.map { _ in () }.eraseToAnyPublisher(),
            master.$deckA.map { _ in () }.eraseToAnyPublisher(),
            master.$deckB.map { _ in () }.eraseToAnyPublisher(),
            master.$crossfade.map { _ in () }.eraseToAnyPublisher(),
            master.$layerStack.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(masterChanges)
            .sink { [weak self] in self?.setNeedsUpdate() }
            .store(in: &subscriptions)

        if let midi {
            midi.onAction = { [weak self, weak midi] action in
                self?.perform(action, at: midi?.currentInputTime)
            }
            midi.onFeedbackSyncRequested = { [weak self, weak midi] in
                guard let self else { return }
                midi?.updateFeedback(action: .clockQuantize, isOn: self.quantizer.isOn)
            }
            quantizer.$mode
                .sink { [weak midi] mode in midi?.updateFeedback(action: .clockQuantize, isOn: mode != .off) }
                .store(in: &subscriptions)
            midi.onValueRequested = { [quantizer] action, _ in action == .clockQuantize ? (quantizer.isOn ? 1 : 0) : nil }
            AppControls.shared.add(midi)
        }
        update()
    }

    // MARK: Actions

    func select(_ mode: Mode) {
        if mode == .tap {
            enterTap()
        } else {
            status.mode = mode
            tapTempo.reset()
        }
        update()
    }

    /// A tap at `time`, when its input arrived (`CACurrentMediaTime` seconds; now when nil).
    /// Tapping switches to Tap, so Auto does not take the tapped tempo away.
    func tap(at time: CFTimeInterval? = nil) {
        let time = time ?? now()
        if status.mode != .tap { enterTap() }
        let timeline = currentFreeTimeline(at: time)
        let bpm = tapTempo.tap(at: time) ?? timeline.bpm
        clock.setSource(.free(BeatTimeline(bpm: bpm, anchorTime: time,
                                           beatAtAnchor: timeline.beats(at: time).rounded())))
        update()
    }

    /// ×2 or ÷2: on a followed deck for as long as it is followed, else on the BPM itself.
    func multiply(by factor: Double) {
        applyPendingUpdate()
        let time = now()
        switch clock.source {
        case .deck(let follow):
            let multiplier = min(max(follow.multiplier * factor, Self.multiplierRange.lowerBound),
                                 Self.multiplierRange.upperBound)
            clock.setSource(.deck(follow.with(multiplier: multiplier)))
        case .free(let timeline):
            let bpm = Self.steppedBPM(timeline.bpm, to: timeline.bpm * factor)
            clock.setSource(.free(timeline.withBPM(bpm, at: time)))
        }
        update()
    }

    /// − and + in Tap and Hold; nothing while a deck is followed.
    func nudge(by delta: Double) {
        applyPendingUpdate()
        guard case .free(let timeline) = clock.source else { return }
        let time = now()
        let bpm = Self.steppedBPM(timeline.bpm, to: timeline.bpm + delta)
        clock.setSource(.free(timeline.withBPM(bpm, at: time)))
        update()
    }

    /// `bpm` moved toward `target`, no further than `freeBPMRange` allows, and never the other
    /// way: Hold can start outside the range (a followed deck at ×4), and + must not lower it.
    static func steppedBPM(_ bpm: Double, to target: Double) -> Double {
        target > bpm
            ? min(target, max(bpm, freeBPMRange.upperBound))
            : max(target, min(bpm, freeBPMRange.lowerBound))
    }

    /// In Tap and Hold the moment of the press becomes bar 1, beat 1. Following a deck, the
    /// nearest beat becomes the first of a bar, until another deck is followed. MIDI Clock starts
    /// its receivers again on the next bar.
    func resync(at time: CFTimeInterval? = nil) {
        applyPendingUpdate()
        let time = time ?? now()
        switch clock.source {
        case .deck(let follow):
            let beat = follow.nearestBeat(at: time, now: now())
                ?? follow.with(barShift: 0).reading(at: time).beats.rounded()
            let shift = (beat.truncatingRemainder(dividingBy: 4) + 4).truncatingRemainder(dividingBy: 4)
            clock.setSource(.deck(follow.with(barShift: shift)))
        case .free(let timeline):
            clock.setSource(.free(BeatTimeline(bpm: timeline.bpm, anchorTime: time, beatAtAnchor: 0)))
        }
        midiClock?.requestStart()
        update()
    }

    // MARK: Layouts

    var layoutState: LayoutState.Clock {
        var saved = LayoutState.Clock(source: "auto", quantize: quantizer.mode.rawValue,
                                      sendsMIDIClock: midiClock?.isOn, midiClockOffset: midiClock?.offset)
        switch status.mode {
        case .auto: break
        case .deck(let number): saved.source = FXScope.deck(number).path
        case .tap:
            saved.source = "tap"
            saved.bpm = currentFreeTimeline(at: now()).bpm
        }
        return saved
    }

    /// Takes a layout's settings. A deck it follows must be open already.
    func restore(_ saved: LayoutState.Clock) {
        if saved.source == "tap" {
            select(.tap)
            if let bpm = saved.bpm, bpm.isFinite {
                let bpm = min(max(bpm, Self.freeBPMRange.lowerBound), Self.freeBPMRange.upperBound)
                clock.setSource(.free(currentFreeTimeline(at: now()).withBPM(bpm, at: now())))
                update()
            }
        } else if case .deck(let number)? = FXScope(path: saved.source) {
            select(.deck(number))
        } else {
            select(.auto)
        }
        BeatQuantizer.Mode(rawValue: saved.quantize).map(quantizer.setMode)
        saved.midiClockOffset.map { midiClock?.setOffset($0) }
        saved.sendsMIDIClock.map { midiClock?.setOn($0) }
    }

    private func perform(_ action: MIDIAction, at time: CFTimeInterval?) {
        switch action {
        case .clockTap: tap(at: time)
        case .clockHalf: multiply(by: 0.5)
        case .clockDouble: multiply(by: 2)
        case .clockDown: nudge(by: -0.1)
        case .clockUp: nudge(by: 0.1)
        case .clockResync: resync(at: time)
        case .clockQuantize: quantizer.cycle()
        default: break
        }
    }

    private func enterTap() {
        if case .deck = clock.source { clock.freeze(at: now()) }
        followKey = nil
        status.mode = .tap
        tapTempo.reset()
    }

    private func currentFreeTimeline(at time: CFTimeInterval) -> BeatTimeline {
        if case .free(let timeline) = clock.source { return timeline }
        return clock.freeze(at: time)
    }

    // MARK: Source

    /// A change still waiting for its turn is applied first, so an action reaches the source the
    /// change picks: an OSC bundle can move the fader and press ×2 in one go.
    private func applyPendingUpdate() {
        if needsUpdate { update() }
    }

    /// `@Published` sends before the value is stored, so the source is worked out on the next turn.
    private func setNeedsUpdate() {
        guard !needsUpdate else { return }
        needsUpdate = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsUpdate else { return }
            self.update()
        }
    }

    /// Brings the decks, the source and the window's status up to date.
    func update() {
        needsUpdate = false
        let time = now()
        syncDecks(at: time)

        if case .deck(let number) = status.mode, decks[number] == nil {
            // The pinned deck closed.
            status.mode = .auto
        }

        let visibility = master.isActive
            ? BeatClockSourceRules.visibility(
                layersEnabled: master.isLayersModeEnabled, stack: master.layerStack,
                deckA: master.deckA, deckB: master.deckB, crossfade: Double(master.crossfade),
                openDecks: Set(decks.keys))
            : nil

        let pick: BeatClockSourceRules.Pick
        switch status.mode {
        case .auto:
            let snapshots = decks.keys.sorted().map { number in
                BeatClockSourceRules.Deck(number: number, canBeFollowed: canGiveBPM(decks[number]!),
                                          playStartedAt: decks[number]!.playStartedAt)
            }
            pick = BeatClockSourceRules.autoPick(decks: snapshots, visibility: visibility,
                                                 current: followKey?.deck, now: time)
        case .deck(let number):
            pick = decks[number].map(canGiveBPM) == true
                ? .init(deck: number, reason: "Deck \(number) · pinned")
                : .init(deck: nil, reason: "Hold · Deck \(number) no BPM")
        case .tap:
            pick = .init(deck: nil, reason: tapTempo.count > 1 ? "Tap · \(tapTempo.count) taps" : "Tap")
        }
        follow(pick.deck, at: time)
        if case .deck = clock.source {
            // The deck's place now, so Hold has its BPM and beat even if no window or parameter
            // has read the clock since it was followed.
            _ = clock.reading(at: time)
        }

        var next = status
        next.followed = followKey?.deck
        next.reason = pick.reason
        if case .deck(let follow) = clock.source { next.multiplier = follow.multiplier } else { next.multiplier = 1 }
        next.masterIsActive = visibility != nil
        next.tiles = decks.keys.sorted().map { number in
            tile(for: number, deck: decks[number]!, visibility: visibility)
        }
        if next != status { status = next }
        schedulePlayRunCheck(at: time)
    }

    /// The BPM of open deck `number` where it is now, for the window between two statuses: a track
    /// that changes its tempo sends none.
    func playingBPM(ofDeck number: Int) -> Double? {
        decks[number]?.player.playingBPM
    }

    private func canGiveBPM(_ deck: TrackedDeck) -> Bool {
        let player = deck.player
        return deck.map != nil && player.playbackState == .playing
            && !player.syphonInputActive && !player.isStillImage
    }

    /// Starts following `number`, or runs free from where the clock is when it is nil.
    private func follow(_ number: Int?, at time: CFTimeInterval) {
        guard let number, let deck = decks[number], let grid = deck.grid, let map = deck.map else {
            if case .deck = clock.source { clock.freeze(at: time) }
            followKey = nil
            return
        }
        let media = PlayerBeatClockReader.media(of: deck.player)
        let key = FollowKey(deck: number, grid: grid, media: media)
        if key.matches(followKey), case .deck = clock.source { return }
        let reading = clock.reading(at: time)
        let fallback = BeatTimeline(bpm: reading.bpm, anchorTime: time, beatAtAnchor: reading.beats)
        let reader = PlayerBeatClockReader(player: deck.player, media: media)
        clock.setSource(.deck(BeatClockDeckFollow(deck: number, reader: reader, map: map, multiplier: 1,
                                                  barShift: 0, fallback: fallback,
                                                  startSeconds: deck.player.currentTimeSeconds)))
        followKey = key
    }

    private func tile(for number: Int, deck: TrackedDeck,
                      visibility: [Int: BeatClockSourceRules.Visibility]?) -> Tile {
        let player = deck.player
        let status: TileStatus
        if player.syphonInputActive {
            status = .syphon
        } else if !player.isVideoLoaded && !player.browserInputActive {
            status = .empty
        } else if deck.map == nil || player.isStillImage {
            status = .noGrid
        } else if player.playbackState != .playing {
            status = .paused
        } else {
            status = .bpm(player.playingBPM ?? 0)
        }
        return Tile(number: number, role: visibility?[number]?.role, status: status,
                    visibility: visibility.map { $0[number]?.weight ?? 0 },
                    playStartedAt: deck.playStartedAt, isFollowed: followKey?.deck == number)
    }

    // MARK: Decks

    private func syncDecks(at time: CFTimeInterval) {
        for number in decks.keys where openPlayers[number] !== decks[number]?.player {
            decks[number] = nil
        }
        for (number, player) in openPlayers where decks[number] == nil {
            let deck = TrackedDeck(player: player)
            let changes: [AnyPublisher<Void, Never>] = [
                player.$playbackState.map { _ in () }.eraseToAnyPublisher(),
                player.$shownBeatGrid.map { _ in () }.eraseToAnyPublisher(),
                player.$sustainedTempo.map { _ in () }.eraseToAnyPublisher(),
                player.$loadedVideoURL.map { _ in () }.eraseToAnyPublisher(),
                player.$isVideoLoaded.map { _ in () }.eraseToAnyPublisher(),
                player.$isStillImage.map { _ in () }.eraseToAnyPublisher(),
                player.$browserInputActive.map { _ in () }.eraseToAnyPublisher(),
                player.$browserInputTabID.map { _ in () }.eraseToAnyPublisher(),
                player.$syphonInputActive.map { _ in () }.eraseToAnyPublisher(),
            ]
            deck.subscription = Publishers.MergeMany(changes)
                .dropFirst(changes.count)
                .sink { [weak self] in self?.setNeedsUpdate() }
            decks[number] = deck
        }
        for deck in decks.values {
            let player = deck.player
            if player.shownBeatGrid !== deck.grid {
                deck.grid = player.shownBeatGrid
                deck.map = player.shownBeatGrid.flatMap(BeatMap.init)
            }
            let media = DeckMediaIdentity(player)
            if media != deck.media {
                deck.media = media
                deck.playStartedAt = nil
            }
            if player.playbackState == .playing {
                if deck.playStartedAt == nil { deck.playStartedAt = time }
            } else {
                deck.playStartedAt = nil
            }
        }
    }

    /// With Master Output closed, a deck becomes Auto's pick once it has played long enough:
    /// look again then.
    private func schedulePlayRunCheck(at time: CFTimeInterval) {
        playRunCheck?.cancel()
        playRunCheck = nil
        let due = decks.values.compactMap(\.playStartedAt)
            .map { $0 + BeatClockSourceRules.minimumPlayRun }
            .filter { $0 > time }
            .min()
        guard let due else { return }
        let work = DispatchWorkItem { [weak self] in self?.update() }
        playRunCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (due - time) + 0.01, execute: work)
    }
}

/// What a deck plays: a new file or another routed tab starts its play count again.
struct DeckMediaIdentity: Equatable {
    private let url: URL?
    private let browserTab: UUID?
    private let syphon: Bool

    @MainActor
    init(_ player: PlayerViewModel) {
        url = player.loadedVideoURL
        browserTab = player.browserInputActive ? player.browserInputTabID : nil
        syphon = player.syphonInputActive
    }
}

/// Reads a deck's place in its track for the beat clock, from any thread: the routed tab's clock,
/// or the file's audio and, without audio, its video position. Nil while the tab or the audio
/// holds, and once the deck plays other media than the reader was made for: another tab or file
/// is not read on the old grid before the clock picks again.
final class PlayerBeatClockReader: BeatClockDeckReader, @unchecked Sendable {
    /// What a deck plays, as the clock follows it.
    enum Media {
        /// The routed tab's clock: one per tab routed to the deck.
        case tab(WebBrowserDeckClock?)
        /// The file load.
        case file(loadID: Int?)

        func isSame(as other: Media) -> Bool {
            switch (self, other) {
            case let (.tab(clock), .tab(otherClock)): return clock === otherClock
            case let (.file(loadID), .file(otherLoadID)): return loadID == otherLoadID
            default: return false
            }
        }
    }

    private let player: PlayerViewModel
    let media: Media
    /// Without audio it is nil, rather than on the video's position.
    private let needsAudio: Bool

    @MainActor
    static func media(of player: PlayerViewModel) -> Media {
        player.browserInputActive ? .tab(player.frameOutput.browserVideoClock()) : .file(loadID: player.currentLoadID())
    }

    init(player: PlayerViewModel, media: Media, needsAudio: Bool = false) {
        self.player = player
        self.media = media
        self.needsAudio = needsAudio
    }

    func playbackSeconds(at time: CFTimeInterval, ahead: Double) -> Double? {
        switch media {
        case .tab(let clock):
            guard let clock, player.frameOutput.browserVideoClock() === clock,
                  let reading = clock.reading(atUptime: time, lead: ahead), reading.rate > 0 else { return nil }
            return reading.seconds
        case .file(let loadID):
            guard player.currentLoadID() == loadID else { return nil }
        }
        let audio = player.playerService.playingAudioTime(at: time, lead: ahead)
        if audio.hasAudio || needsAudio { return audio.seconds }
        // Without audio there is no play state off the main thread; this is the rare video whose
        // audio could not be prepared for playback.
        let snapshot = player.frameOutput.renderSnapshot()
        return snapshot.duration > 0 ? snapshot.normalizedPosition * snapshot.duration : nil
    }

    func tempo() -> Double {
        player.frameOutput.renderTempo()
    }

    func speed() -> Double {
        if case .file = media, let rate = player.playerService.audioRate { return rate }
        return player.frameOutput.renderTempo()
    }
}
