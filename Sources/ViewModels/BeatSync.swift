import Combine
import Foundation
import QuartzCore

/// The Dual Deck window's BEAT SYNC: one of its two decks, the follower, plays at the other's tempo
/// and on its beats, whatever its rate fader's range. Which one is on is the deck's own
/// (`PlayerViewModel.isBeatSyncing`); this drives it while the window has both.
///
/// It ends when the other deck gets other media: what plays on the follower would otherwise jump to
/// the tempo of whatever is loaded there next. The follower itself may be loaded anew.
@MainActor
final class BeatSync {
    /// Only where decks can have a beat grid.
    nonisolated static var isSupported: Bool { DualDeckQuantize.isSupported }

    private var decks: [PlayerViewModel] = []
    private var subscriptions: Set<AnyCancellable> = []
    private var timer: Timer?
    private var run = Run()

    /// What is known of the pair while one follows.
    private struct Run {
        var leaderMedia: DeckMediaIdentity?
        var grids: (leader: BeatGrid, follower: BeatGrid)?
        var match: BeatMatch?
        var glide = BeatGlide()
    }

    // MARK: The pair

    /// The decks in the window. Changing sides is no change; another deck, or none, ends it.
    func setDecks(_ new: [PlayerViewModel]) {
        guard Set(new.map(ObjectIdentifier.init)) != Set(decks.map(ObjectIdentifier.init)) else { return }
        subscriptions = []
        for deck in decks {
            deck.endBeatSync()
            guard !new.contains(where: { $0 === deck }) else { continue }
            deck.beatSync = nil
            deck.canBeatSync = false
        }
        decks = new
        for deck in new {
            deck.beatSync = self
            Publishers.MergeMany(
                deck.$shownBeatGrid.map { _ in () }.eraseToAnyPublisher(),
                deck.$loadedVideoURL.map { _ in () }.eraseToAnyPublisher(),
                deck.$isStillImage.map { _ in () }.eraseToAnyPublisher(),
                deck.$browserInputTabID.map { _ in () }.eraseToAnyPublisher(),
                deck.$browserInputActive.map { _ in () }.eraseToAnyPublisher(),
                deck.$syphonInputActive.map { _ in () }.eraseToAnyPublisher()
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.mediaChanged() }
            .store(in: &subscriptions)
        }
        mediaChanged()
    }

    private func other(than deck: PlayerViewModel) -> PlayerViewModel? {
        decks.count == 2 ? decks.first { $0 !== deck } : nil
    }

    private var pair: (follower: PlayerViewModel, leader: PlayerViewModel)? {
        guard let follower = decks.first(where: \.isBeatSyncing), let leader = other(than: follower) else { return nil }
        return (follower, leader)
    }

    private func mediaChanged() {
        if let pair, !pair.follower.canFollowBeats || pair.leader.shownBeatGrid == nil
            || DeckMediaIdentity(pair.leader) != run.leaderMedia {
            pair.follower.endBeatSync()
        }
        for deck in decks {
            let can = deck.canFollowBeats && deck.shownBeatGrid != nil && other(than: deck)?.shownBeatGrid != nil
            if deck.canBeatSync != can { deck.canBeatSync = can }
        }
    }

    /// `follower` goes over to the other deck's tempo and beats, at once.
    func start(_ follower: PlayerViewModel) {
        guard let leader = other(than: follower), leader.shownBeatGrid != nil, follower.shownBeatGrid != nil,
              follower.canFollowBeats else { return }
        // One follows, the other leads.
        leader.endBeatSync()
        run = Run(leaderMedia: DeckMediaIdentity(leader))
        follower.beginBeatSync()
        follow(landsWithin: 0.01)
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.follow() }
        }
        timer.tolerance = 0.01
        // Also while the mouse is down.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// The deck was told to play: a follower does so on the beat, before anything of it is heard. One that
    /// was stopped is placed even where it is on the beat, as its sound would come late by the output's latency.
    func deckStarted(_ deck: PlayerViewModel, wasPlaying: Bool) {
        if deck.isBeatSyncing { follow(landsWithin: wasPlaying ? 0.01 : 0) }
    }

    // MARK: Following

    /// `landsWithin`: jumps onto the beat unless it is that near already, in seconds. Without it a small
    /// distance is made up by speed, and only one that stays large by a jump.
    private func follow(landsWithin: Double? = nil) {
        guard let (follower, leader) = pair else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard let leaderGrid = leader.shownBeatGrid, let followerGrid = follower.shownBeatGrid,
              let leaderPlaces = leader.beatPlaces, let followerPlaces = follower.beatPlaces else {
            run.glide = BeatGlide()
            return
        }
        if run.grids?.leader !== leaderGrid || run.grids?.follower !== followerGrid {
            // Another track, or a tempo halved or doubled.
            run.grids = (leaderGrid, followerGrid)
            run.match = nil
            run.glide = BeatGlide()
        }

        let now = CACurrentMediaTime()
        let reader = PlayerBeatClockReader(player: leader, media: PlayerBeatClockReader.media(of: leader))
        let leaderTime = leader.keepsTime ? reader.playbackSeconds(at: now, ahead: 0) : nil
        let followerTime = follower.keepsTime ? follower.playerService.playingAudioTime(at: now).seconds : nil
        // A stopped leader leaves the tempo as it is, however its fader moves.
        if leaderTime != nil || run.match == nil {
            let leaderBPM = leaderGrid.tempos.bpm(at: leaderTime ?? leader.currentTimeSeconds) * leader.sustainedTempo
            let followerBPM = followerGrid.tempos.bpm(at: followerTime ?? follower.currentTimeSeconds)
            run.match = BeatMatch(ratio: leaderBPM / followerBPM, after: run.match) ?? run.match
        }
        guard let match = run.match else { return }
        // A nudge of the leader, or Auto Sync's correction, takes the follower along.
        var push = 1.0
        if leaderTime != nil, leader.sustainedTempo > 0 {
            let speed = Double(leader.currentRate) / leader.sustainedTempo
            if speed > 0.5, speed < 2 { push = speed }
        }
        func play(correction: Double) {
            follower.followBeat(tempo: Float(match.tempo), rate: Float(match.tempo * push * (1 + correction)))
        }

        guard let leaderTime, let followerTime, follower.activeNudgeRate == nil else {
            run.glide = BeatGlide()
            play(correction: 0)
            return
        }
        let distance = match.distance(of: followerPlaces, at: followerTime, from: leaderPlaces, at: leaderTime)
        let correction = run.glide.correction(for: distance.seconds / match.tempo, step: distance.step / match.tempo,
                                              landsWithin: landsWithin)
        play(correction: correction ?? 0)
        if correction == nil {
            follower.moveOntoBeat(by: distance.seconds, every: distance.step, from: followerTime, at: now)
        }
    }
}

/// How a track plays along with another: at its tempo, or at half or twice that where it is nearer.
struct BeatMatch: Equatable {
    /// The follower's rate.
    let tempo: Double
    /// How often its tempo is doubled over the leader's, below 0 halved.
    let doublings: Int

    /// `ratio` is the leader's tempo over that of the follower's track. Keeps `previous`'s doublings
    /// where the ratio is about halfway, so that a small move of the leader's fader does not halve the tempo.
    init?(ratio: Double, after previous: BeatMatch? = nil) {
        guard ratio.isFinite, ratio > 0 else { return nil }
        if let previous, (0.66...1.5).contains(ratio * pow(2, Double(previous.doublings))) {
            doublings = previous.doublings
        } else {
            doublings = Int((-log2(ratio)).rounded())
        }
        tempo = ratio * pow(2, Double(doublings))
    }

    /// How far the follower is ahead of the leader's beats, in seconds of its track, and how far apart the
    /// places are where it would be on them: it is within half of that.
    func distance(of follower: BeatPlaces, at followerTime: Double,
                  from leader: BeatPlaces, at leaderTime: Double) -> (seconds: Double, step: Double) {
        let own = follower.phase(at: followerTime), others = leader.phase(at: leaderTime)
        let interval = follower.interval(at: followerTime)
        // One plays several beats to one of the other's.
        let count = pow(2, Double(abs(doublings)))
        let beats = doublings < 0 ? own * count - others : own - others * count
        let step = doublings < 0 ? interval / count : interval
        return ((beats - beats.rounded()) * step, step)
    }
}

/// Brings a follower back onto the beat: by a little more or less speed, or by a jump.
struct BeatGlide {
    /// In seconds that are heard. A small part of what the time between two beats varies by in a hand-played track.
    private static let near = 0.002
    /// Beyond it speed would take seconds.
    private static let far = 0.06
    private static let maximum = 0.03
    /// How long a correction takes: longer than the output's latency, after which its effect is heard.
    private static let duration = 1.2

    private var smoothed: Double?
    private var last: Double?
    private var farCount = 0

    /// How much faster to play for a follower `distance` seconds ahead; nil to jump. A jump waits until
    /// the distance has held for three calls: it does not while either deck is moved by hand.
    mutating func correction(for distance: Double, step: Double, landsWithin: Double?) -> Double? {
        let change = last.map { abs(distance - $0) } ?? .infinity
        last = distance
        if let landsWithin {
            self = BeatGlide()
            return abs(distance) >= landsWithin ? nil : 0
        }
        guard abs(distance) < min(Self.far, step / 4) else {
            smoothed = nil
            // A deck held at 1.2 times its speed changes it by 0.01 a call.
            farCount = change < 0.008 ? farCount + 1 : 1
            guard farCount >= 3 else { return 0 }
            self = BeatGlide()
            return nil
        }
        farCount = 0
        // The clocks are read to a millisecond or two.
        let distance = change < 0.02 ? smoothed.map { $0 + (distance - $0) * 0.4 } ?? distance : distance
        smoothed = distance
        guard abs(distance) > Self.near else { return 0 }
        let correction = min(Self.maximum, max(-Self.maximum, -distance / Self.duration))
        return (correction * 10_000).rounded() / 10_000
    }
}
