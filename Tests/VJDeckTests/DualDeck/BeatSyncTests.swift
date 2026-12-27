import AppKit
import Combine
import XCTest

/// The Dual Deck window's BEAT SYNC: one deck at the other's tempo and on its beats.
@MainActor
final class BeatSyncTests: XCTestCase {
    /// A deck with the fixture's 2.5 s of sound, looping, on an engine that a pump plays.
    private struct Deck {
        let player: PlayerViewModel
        let pump: RealTimePump
        let file: URL
        let interval: Double

        @MainActor
        func heard(at time: CFTimeInterval) throws -> Double {
            try XCTUnwrap(player.playerService.playingAudioTime(at: time).seconds)
        }
    }

    private var decks: [Deck] = []
    private let sync = BeatSync()

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() async throws {
        sync.setDecks([])
        for deck in decks {
            deck.pump.stop()
            deck.player.cleanup()
            FFmpegDecoder.setExecutableForTesting(nil, for: deck.file)
            let key = WaveformCache.hotCueSourceIdentifier(for: deck.file)
            let cache = WaveformCache.beatGridFile(for: deck.file).deletingLastPathComponent()
            for saved in (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
            where saved.lastPathComponent.hasPrefix(key) {
                try? FileManager.default.removeItem(at: saved)
            }
            try? FileManager.default.removeItem(at: deck.file)
        }
        decks = []
        try await super.tearDown()
    }

    /// `interval` divides the fixture's length, so that a loop goes on with the beat.
    private func makeDeck(interval: Double, firstBeat: Double = 0.1, outputLatency: Double) async throws -> Deck {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("beat-sync-\(UUID().uuidString).mp4")
        try FileManager.default.copyItem(at: TestPaths.fixture("core-long-gop-audio.mp4"), to: file)
        FFmpegDecoder.setExecutableForTesting(try BundledFFmpegForTests.executablePath(), for: file)
        let player = PlayerViewModel()
        player.playerService.makeOfflineAudioEngineForTesting = { samples in
            let engine = PCMAudioEngine()
            engine.prepareOffline(samples: samples)
            engine.setOutputLatencyForTesting(outputLatency)
            return engine
        }
        player.isLooping = true
        XCTAssertTrue(player.loadVideo(url: file, displayTitle: "Beat Sync"))
        try await waitUntil("the file and its sound") { player.loadedVideoURL == file && player.playerService.audioRate != nil }
        let beats = (0..<Int((player.durationSeconds / interval).rounded())).map { firstBeat + Double($0) * interval }
        player.shownBeatGrid = BeatGrid(bpm: 60 / interval, beats: beats, bars: [])
        let deck = Deck(player: player, pump: RealTimePump(try XCTUnwrap(player.playerService.currentAudioEngineForTesting)),
                        file: file, interval: interval)
        decks.append(deck)
        return deck
    }

    /// The leader at 120 BPM and a follower at another tempo, through outputs that lag differently.
    private func makePair(followerInterval: Double = 0.625) async throws -> (leader: Deck, follower: Deck) {
        let leader = try await makeDeck(interval: 0.5, outputLatency: 0.1)
        let follower = try await makeDeck(interval: followerInterval, firstBeat: 0.23, outputLatency: 0.03)
        sync.setDecks([leader.player, follower.player])
        return (leader, follower)
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 10
        while CACurrentMediaTime() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("\(what) did not come within ten seconds")
        throw CancellationError()
    }

    private func pass(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }

    /// How far the follower's beats are from the leader's, in seconds heard; below 0 it is behind.
    private func distance(_ follower: Deck, _ leader: Deck) throws -> Double {
        let now = CACurrentMediaTime()
        let own = (try follower.heard(at: now) - 0.23) / follower.interval
        let others = (try leader.heard(at: now) - 0.1) / leader.interval
        let beats = own - others
        return (beats - beats.rounded()) * leader.interval / leader.player.sustainedTempo
    }

    func testFollowsAtOnceOutsideTheFadersRangeAndStays() async throws {
        let (leader, follower) = try await makePair()
        leader.player.play()
        try await pass(0.17)
        follower.player.play()
        try await pass(0.25)
        XCTAssertTrue(follower.player.canBeatSync)
        sync.start(follower.player)
        XCTAssertTrue(follower.player.isBeatSyncing)
        XCTAssertEqual(follower.player.basePlaybackRate, 1.25, accuracy: 1e-5)
        XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.004, "right away")
        for _ in 0..<4 {
            try await pass(0.4)
            XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.008)
            XCTAssertEqual(follower.player.sustainedTempo, 1.25, accuracy: 1e-5, "what the waveform and the BPM show")
        }
        // It stays at that tempo.
        follower.player.endBeatSync()
        XCTAssertEqual(follower.player.basePlaybackRate, 1.25, accuracy: 1e-5)
        XCTAssertEqual(try XCTUnwrap(follower.player.playerService.audioRate), 1.25, accuracy: 1e-5)
    }

    func testFollowsTheLeadersFaderAndNudges() async throws {
        let (leader, follower) = try await makePair()
        leader.player.play()
        follower.player.play()
        try await pass(0.3)
        sync.start(follower.player)
        leader.player.setBasePlaybackRate(1.08)
        try await pass(0.15)
        XCTAssertEqual(follower.player.basePlaybackRate, 1.35, accuracy: 1e-4)
        leader.player.setJogNudgeRate(1.2)
        try await pass(0.4)
        XCTAssertEqual(follower.player.basePlaybackRate, 1.35, accuracy: 1e-4, "a nudge is no tempo")
        XCTAssertEqual(follower.player.currentRate, 1.5, accuracy: 0.05)
        leader.player.setJogNudgeRate(nil)
        try await pass(1.6)
        XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.01)
        XCTAssertEqual(follower.player.currentRate, 1.35, accuracy: 0.02)
        // A stopped leader leaves the tempo alone.
        leader.player.pause()
        leader.player.setBasePlaybackRate(0.95)
        try await pass(0.15)
        XCTAssertEqual(follower.player.basePlaybackRate, 1.35, accuracy: 1e-4)
        XCTAssertEqual(follower.player.currentRate, 1.35, accuracy: 1e-4)
        // Fast held on it only moves it.
        leader.player.setRate(1.2)
        XCTAssertEqual(leader.player.playbackState, .playing)
        try await pass(0.2)
        XCTAssertEqual(follower.player.basePlaybackRate, 1.35, accuracy: 1e-4)
        XCTAssertEqual(follower.player.currentRate, 1.35, accuracy: 1e-4)
        leader.player.setRate(1)
    }

    func testJumpsBackOntoTheBeatAfterTheLeaderLeavesIt() async throws {
        let (leader, follower) = try await makePair()
        leader.player.play()
        follower.player.play()
        try await pass(0.3)
        sync.start(follower.player)
        leader.player.seek(toNormalized: leader.player.normalizedPosition < 0.5 ? 0.777 : 0.123)
        try await pass(0.6)
        XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.008)
        // Its own nudge has its way, for as long as it is held.
        follower.player.setRate(0.8)
        try await pass(0.4)
        XCTAssertEqual(follower.player.currentRate, 0.8)
        XCTAssertGreaterThan(abs(try distance(follower, leader)), 0.06)
        follower.player.setRate(1)
        try await pass(0.6)
        XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.008)
        XCTAssertTrue(follower.player.isBeatSyncing)
    }

    func testStartsAndJumpsOnTheBeat() async throws {
        let (leader, follower) = try await makePair()
        leader.player.play()
        try await pass(0.3)
        sync.start(follower.player)
        XCTAssertEqual(follower.player.basePlaybackRate, 1.25, accuracy: 1e-5, "paused too")
        follower.player.seek(toNormalized: 0.5)
        follower.player.togglePlayPause()
        XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.004, "before it is heard")
        XCTAssertEqual(try follower.heard(at: CACurrentMediaTime()), 1.25, accuracy: 0.625 / 2 + 0.03)
        try await pass(0.2)
        XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.008)
        // Without Q.
        XCTAssertFalse(follower.player.isQuantized)
        follower.player.restoreHotCues([0.31])
        follower.player.triggerHotCue(at: 0)
        XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.012)
        XCTAssertEqual(try follower.heard(at: CACurrentMediaTime()), 0.31 * 2.5, accuracy: 0.625 / 2 + 0.03)
    }

    /// Its sound comes later by the output's latency unless it is placed for that.
    func testStartsOnTheBeatAlsoWhereItStoodOnIt() async throws {
        let (leader, follower) = try await makePair()
        leader.player.play()
        try await pass(0.3)
        sync.start(follower.player)
        follower.player.seek(toNormalized: (0.23 + 0.625) / 2.5)
        let own = (follower.player.currentTimeSeconds - 0.23) / 0.625
        try await waitUntil("the beat it stands on") {
            guard let heard = try? leader.heard(at: CACurrentMediaTime()) else { return false }
            let beats = own - (heard - 0.1) / 0.5
            return abs(beats - beats.rounded()) * 0.5 < 0.006
        }
        follower.player.togglePlayPause()
        try await pass(0.06)
        XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.008)
    }

    /// CUE is heard from its point each time, and goes on the beat when Play keeps it.
    func testAHeldCueStaysWhereItIsUntilPlayKeepsIt() async throws {
        let (leader, follower) = try await makePair()
        leader.player.play()
        try await pass(0.3)
        sync.start(follower.player)
        follower.player.cuePress()
        if !follower.player.isCueHeld { follower.player.cuePress() }
        XCTAssertTrue(follower.player.isCuePreviewing)
        let start = CACurrentMediaTime()
        try await pass(0.35)
        let now = CACurrentMediaTime()
        XCTAssertEqual(try follower.heard(at: now), (follower.player.cuePoint ?? 0) + (now - start - 0.03) * 1.25, accuracy: 0.05)
        follower.player.cueLockPlay()
        XCTAssertEqual(try distance(follower, leader), 0, accuracy: 0.012)
        follower.player.cueRelease()
        XCTAssertEqual(follower.player.playbackState, .playing)
    }

    func testTakesHalfOrTwiceTheTempoWhereThatIsNearer() async throws {
        // 48 against 120 BPM: a beat to two.
        let (leader, follower) = try await makePair(followerInterval: 1.25)
        leader.player.play()
        follower.player.play()
        try await pass(0.3)
        sync.start(follower.player)
        XCTAssertEqual(follower.player.basePlaybackRate, 1.25, accuracy: 1e-5, "at 60 BPM")
        try await pass(0.3)
        let now = CACurrentMediaTime()
        let own = (try follower.heard(at: now) - 0.23) / 1.25, others = (try leader.heard(at: now) - 0.1) / 0.5
        let beats = own * 2 - others
        XCTAssertEqual(beats, beats.rounded(), accuracy: 0.02)
    }

    // MARK: What ends it

    func testTheUsersRateEndsItAndTheRangeDoesNot() async throws {
        let percent = AppSettings.shared.playbackRateRangePercent
        defer { AppSettings.shared.playbackRateRangePercent = percent }
        AppSettings.shared.playbackRateRangePercent = 50
        let (_, follower) = try await makePair()
        sync.start(follower.player)
        AppSettings.shared.playbackRateRangePercent = 10
        XCTAssertEqual(follower.player.basePlaybackRate, 1.25, accuracy: 1e-5)
        // Its tempo stays after it too.
        follower.player.endBeatSync()
        AppSettings.shared.playbackRateRangePercent = 16
        XCTAssertEqual(follower.player.basePlaybackRate, 1.25, accuracy: 1e-5)
        AppSettings.shared.playbackRateRangePercent = 10
        sync.start(follower.player)
        follower.player.setBasePlaybackRate(1.05)
        XCTAssertFalse(follower.player.isBeatSyncing)
        XCTAssertEqual(follower.player.currentRate, 1.05)
        XCTAssertEqual(follower.player.sustainedTempo, 1.05, accuracy: 1e-5)
        follower.player.setBasePlaybackRate(1.09)
        AppSettings.shared.playbackRateRangePercent = 6
        XCTAssertEqual(follower.player.basePlaybackRate, 1.06, accuracy: 1e-5, "the user's own is in the range")
    }

    func testOneFollowsAtATimeAndOnlyWhileTheOthersMediaStays() async throws {
        let (leader, follower) = try await makePair()
        sync.start(follower.player)
        sync.start(leader.player)
        XCTAssertFalse(follower.player.isBeatSyncing)
        XCTAssertTrue(leader.player.isBeatSyncing)
        sync.start(follower.player)
        sync.setDecks([follower.player, leader.player])
        XCTAssertTrue(follower.player.isBeatSyncing, "changing sides")

        // Its own track may change: it waits for the new one's beats.
        let grid = follower.player.shownBeatGrid
        follower.player.shownBeatGrid = nil
        try await pass(0.05)
        XCTAssertTrue(follower.player.isBeatSyncing)
        XCTAssertFalse(leader.player.canBeatSync)
        follower.player.shownBeatGrid = grid
        leader.player.shownBeatGrid = nil
        try await pass(0.05)
        XCTAssertFalse(follower.player.isBeatSyncing)
        XCTAssertFalse(follower.player.canBeatSync)
        XCTAssertEqual(follower.player.basePlaybackRate, 1.25, accuracy: 1e-5, "the tempo stays")
        sync.start(follower.player)
        XCTAssertFalse(follower.player.isBeatSyncing, "nothing to follow")

        leader.player.shownBeatGrid = BeatGrid(bpm: 120, beats: [0, 0.5, 1], bars: [])
        try await pass(0.05)
        sync.start(follower.player)
        XCTAssertTrue(follower.player.isBeatSyncing)
        sync.setDecks([follower.player])
        XCTAssertFalse(follower.player.isBeatSyncing)
        XCTAssertNil(leader.player.beatSync)
        XCTAssertFalse(follower.player.canBeatSync)
    }

    // MARK: The numbers

    func testAMatchKeepsItsDoublingsNearTheMiddle() throws {
        XCTAssertEqual(try XCTUnwrap(BeatMatch(ratio: 128.0 / 90)).tempo, 128.0 / 180, accuracy: 1e-9)
        let plain = try XCTUnwrap(BeatMatch(ratio: 1.38))
        XCTAssertEqual(plain.doublings, 0)
        XCTAssertEqual(BeatMatch(ratio: 1.45, after: plain)?.doublings, 0)
        XCTAssertEqual(BeatMatch(ratio: 1.55, after: plain)?.doublings, -1)
        XCTAssertEqual(try XCTUnwrap(BeatMatch(ratio: 0.5)).tempo, 1)
        XCTAssertNil(BeatMatch(ratio: 0))
        XCTAssertNil(BeatMatch(ratio: .infinity))
    }

    func testAFarDistanceIsJumpedOnceItHasSettled() {
        var glide = BeatGlide()
        // Moved by hand, it is another one each time.
        for distance in [0.1, 0.15, 0.2, 0.12, -0.2] {
            XCTAssertEqual(glide.correction(for: distance, step: 0.5, landsWithin: nil), 0)
        }
        XCTAssertEqual(glide.correction(for: -0.2, step: 0.5, landsWithin: nil), 0)
        XCTAssertNil(glide.correction(for: -0.2, step: 0.5, landsWithin: nil))
        // A near one is made up by speed: slower for a deck ahead.
        XCTAssertEqual(glide.correction(for: 0.05, step: 0.5, landsWithin: nil), -0.03)
        XCTAssertEqual(glide.correction(for: 0.001, step: 0.5, landsWithin: nil), 0)
        XCTAssertEqual(glide.correction(for: 0.009, step: 0.5, landsWithin: 0.01), 0)
        XCTAssertNil(glide.correction(for: 0.011, step: 0.5, landsWithin: 0.01))
        XCTAssertNil(glide.correction(for: 0, step: 0.5, landsWithin: 0), "started from a stop")
        // One held at 1.2 times its speed is no settled one.
        for call in 0..<20 {
            XCTAssertEqual(glide.correction(for: 0.1 + Double(call) * 0.01, step: 1, landsWithin: nil), 0)
        }
    }
}
