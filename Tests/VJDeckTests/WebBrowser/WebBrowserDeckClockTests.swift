import QuartzCore
import XCTest

/// A linked web video's waveform reads the video's time on its render thread: the page's exact
/// time carried forward, a seek or scratch the Deck made at once, eased from frame to frame.
final class WebBrowserDeckClockTests: XCTestCase {
    private let samples = WebBrowserPlaybackClockStore()
    private lazy var clock = WebBrowserDeckClock(samples: samples)

    private func linked(_ change: (inout WebBrowserDeckClock.LinkState) -> Void = { _ in }) {
        var state = WebBrowserDeckClock.LinkState()
        state.hasVideo = true
        state.duration = 180
        state.isPlaying = true
        change(&state)
        clock.update(state)
    }

    private func sample(_ time: Double, at wallTime: Double, rate: Double = 1, advancing: Bool = true,
                        duration: Double = 0, seeking: Bool = false) {
        samples.set(WebBrowserPlaybackClockSample(mediaTime: time, wallTime: wallTime, rate: rate,
                                                  isAdvancing: advancing, duration: duration, isSeeking: seeking))
    }

    private func read(wall: Double, uptime: CFTimeInterval = 0) -> WebBrowserDeckClock.Reading? {
        clock.reading(atUptime: uptime, wallTime: wall)
    }

    private func draw(_ seconds: Double, at target: CFTimeInterval, rate: Double = 1) {
        clock.noteDrawn(seconds: seconds, at: target, rate: rate, generation: clock.drawGeneration)
    }

    /// The page plays the video, at `seconds` now.
    private func playing(at seconds: Double, rate: Double = 1) {
        sample(seconds, at: Date().timeIntervalSince1970, rate: rate)
    }

    func testAPauseKeepsTheTimeTheWaveformDrewForTheComingVsync() throws {
        linked()
        playing(at: 49.96, rate: 1.5)
        let now = CACurrentMediaTime()
        draw(50, at: now + 0.008, rate: 1.5)
        XCTAssertEqual(try XCTUnwrap(clock.heldTime(at: now)), 50, accuracy: 1e-9)
        // A pause after that frame's vsync carries it on at its rate.
        XCTAssertEqual(try XCTUnwrap(clock.heldTime(at: now + 0.018)), 50.015, accuracy: 1e-9)
    }

    func testAPauseKeepsNoDrawnTimeThatHeldOrIsOld() {
        linked()
        playing(at: 50)
        let now = CACurrentMediaTime()
        draw(50, at: now, rate: 0)
        XCTAssertNil(clock.heldTime(at: now), "a held time is the page's own")
        // Carried on at its rate it would match the video's time now: only its age rules it out.
        draw(49.4, at: now - 0.6)
        XCTAssertNil(clock.heldTime(at: now), "the waveform stopped drawing")
    }

    func testAPauseKeepsNoDrawnTimeFarFromTheVideosTimeNow() {
        // The waveform drew 40 s, then its window was hidden; the page's own seek bar moved the
        // video to 70 s.
        linked()
        playing(at: 70)
        let now = CACurrentMediaTime()
        draw(40.05, at: now - 0.1)
        XCTAssertNil(clock.heldTime(at: now))
    }

    func testAPauseKeepsNoDrawnTimeFromBeforeTheVideoMoved() {
        linked()
        playing(at: 50)
        let now = CACurrentMediaTime()
        draw(50, at: now)
        clock.forgetDrawnFrame()
        XCTAssertNil(clock.heldTime(at: now))
        // A frame read before the move and noted after it is dropped too.
        let generation = clock.drawGeneration
        clock.forgetDrawnFrame()
        clock.noteDrawn(seconds: 50, at: now, rate: 1, generation: generation)
        XCTAssertNil(clock.heldTime(at: now))
        draw(50.03, at: now)
        XCTAssertEqual(clock.heldTime(at: now), 50.03)
    }

    func testAPauseRightBeforeWhereTheVideoStopsKeepsThePagesTime() throws {
        // Resumed within the page's margin of the range end, the page starts over at the in point.
        linked { $0.playbackRange = PlaybackRange(start: 0.1, end: 0.2) }  // 18–36 s
        playing(at: 35.92)
        let now = CACurrentMediaTime()
        draw(35.97, at: now)
        XCTAssertNil(clock.heldTime(at: now))
        draw(35.9, at: now)
        XCTAssertEqual(try XCTUnwrap(clock.heldTime(at: now)), 35.9, accuracy: 1e-9)
        // Without a range, the video's end.
        linked()
        playing(at: 179.92)
        draw(179.97, at: now)
        XCTAssertNil(clock.heldTime(at: now))
    }

    func testAPauseKeepsNoTimeBeforeThePlaybackRangesStart() throws {
        // A negative fine offset draws behind the page: just past the loop, before the in point.
        linked { $0.playbackRange = PlaybackRange(start: 0.1, end: 0.2) }  // 18–36 s
        playing(at: 18.02)
        let now = CACurrentMediaTime()
        draw(17.97, at: now)
        XCTAssertEqual(try XCTUnwrap(clock.heldTime(at: now)), 18, accuracy: 1e-9)
    }

    func testNothingToReadWithoutAVideo() {
        sample(10, at: 1000)
        XCTAssertNil(read(wall: 1000))
        linked { $0.hasVideo = false }
        XCTAssertNil(read(wall: 1000))
    }

    func testAPlayingVideoMovesOnFromThePagesExactTime() throws {
        linked()
        sample(10, at: 1000)
        let reading = try XCTUnwrap(read(wall: 1000.1))
        XCTAssertEqual(reading.seconds, 10.1, accuracy: 1e-9)
        XCTAssertEqual(reading.rate, 1)

        let stalled = try XCTUnwrap(read(wall: 1001))
        XCTAssertEqual(stalled.seconds, 10.6, accuracy: 1e-9, "no newer time: the page has stalled")
        XCTAssertEqual(stalled.rate, 0)
    }

    func testARateTheDeckSetsAppliesFromWhenItSetIt() throws {
        linked { $0.rate = 1.2; $0.rateWallTime = 1000.05 }
        sample(10, at: 1000)
        let reading = try XCTUnwrap(read(wall: 1000.15))
        XCTAssertEqual(reading.seconds, 10 + 0.05 + 0.1 * 1.2, accuracy: 1e-9)
        XCTAssertEqual(reading.rate, 1.2)

        // A sample read after the change carries its own rate.
        sample(10.2, at: 1000.2, rate: 1.2)
        XCTAssertEqual(try XCTUnwrap(read(wall: 1000.3)).seconds, 10.2 + 0.1 * 1.2, accuracy: 1e-9)
    }

    func testRateChangesBetweenTwoSamplesAddUp() throws {
        linked()
        sample(10, at: 1000)
        // A fader drag: the link notes where the time is at each change, as `WebBrowserDeckLink` does.
        var expected = 10.0
        var last = 1000.0
        var lastRate = 1.0
        for (wall, rate) in [(1000.02, 1.1), (1000.04, 1.2), (1000.06, 1.3)] {
            let carried = try XCTUnwrap(clock.carriedTime(atWallTime: wall))
            expected += (wall - last) * lastRate
            XCTAssertEqual(carried.seconds, expected, accuracy: 1e-9)
            linked {
                $0.rate = rate
                $0.rateWallTime = wall
                $0.rateMediaTime = carried.seconds
                $0.rateSampleWallTime = carried.sampleWallTime
            }
            last = wall
            lastRate = rate
        }
        let reading = try XCTUnwrap(read(wall: 1000.1))
        // Spelled out step by step: one long literal sum is too slow for CI's type checker.
        let steps: [Double] = [0.02 * 1.0, 0.02 * 1.1, 0.02 * 1.2, 0.04 * 1.3]
        let total: Double = steps.reduce(10, +)
        XCTAssertEqual(reading.seconds, total, accuracy: 1e-9)
        XCTAssertEqual(reading.rate, 1.3)
    }

    func testAPausedVideoShowsItsExactTime() throws {
        linked { $0.isPlaying = false; $0.anchorTime = 12.3 }
        sample(12.345, at: 1000, advancing: false)
        XCTAssertEqual(read(wall: 1005), .init(seconds: 12.345, rate: 0))
    }

    func testWhileAScratchSeekWaitsTheLinksClockShows() throws {
        // The page reports an earlier scratch seek after the Deck's next one, still unsent.
        sample(41.9, at: 1000.3, advancing: false)
        linked { $0.isPlaying = false; $0.anchorTime = 42; $0.followsLink = true }
        XCTAssertEqual(read(wall: 1000.4), .init(seconds: 42, rate: 0))

        // Sent: the tab holds its sample at the target.
        sample(42, at: 1000.4, advancing: false)
        linked { $0.isPlaying = false; $0.anchorTime = 42 }
        XCTAssertEqual(read(wall: 1000.5), .init(seconds: 42, rate: 0))

        // Scratching a playing video: a waiting seek shows at once too, not eased.
        linked { $0.anchorTime = 41.5; $0.anchorUptime = 100; $0.followsLink = true }
        let scratched = try XCTUnwrap(read(wall: 1000.5, uptime: 100.01))
        XCTAssertEqual(scratched.seconds, 41.51, accuracy: 1e-9)
        XCTAssertEqual(scratched.rate, 0)
    }

    func testWithoutExactTimesTheLinksClockRuns() throws {
        linked { $0.anchorTime = 5; $0.anchorUptime = 100 }
        let reading = try XCTUnwrap(read(wall: 0, uptime: 100.3))
        XCTAssertEqual(reading.seconds, 5.3, accuracy: 1e-9)
        XCTAssertEqual(reading.rate, 1)
        XCTAssertEqual(read(wall: 0, uptime: 102), .init(seconds: 5.8, rate: 0))
    }

    func testTheTimeStopsAtThePlaybackRangeEndAndTheVideoEnd() {
        linked { $0.playbackRange = PlaybackRange(start: 0.1, end: 0.2) }  // 18–36 s
        sample(35.95, at: 1000)
        XCTAssertEqual(read(wall: 1000.5), .init(seconds: 36, rate: 0))

        // Read a little past the end before the page looped: still the end.
        sample(36.2, at: 1000)
        XCTAssertEqual(read(wall: 1000.1), .init(seconds: 36, rate: 0))

        // Paused past the range end: there, up to the video's end.
        sample(100, at: 1000, advancing: false)
        XCTAssertEqual(read(wall: 1000.5), .init(seconds: 100, rate: 0))
        linked { $0.playbackRange = nil }
        sample(179.9, at: 1000)
        XCTAssertEqual(read(wall: 1000.5), .init(seconds: 180, rate: 0))
    }

    func testALoopingVideoGoesOnFromTheLoopsStartPastItsEnd() throws {
        linked { $0.isLooping = true; $0.playbackRange = PlaybackRange(start: 0.1, end: 0.2) }  // 18–36 s
        sample(35.95, at: 1000)
        let wrapped = try XCTUnwrap(read(wall: 1000.1))
        XCTAssertEqual(wrapped.seconds, 18.05, accuracy: 1e-9)
        XCTAssertEqual(wrapped.rate, 1)

        // Read past the end before the page looped it (a video with few frames is looped at a
        // timeupdate): from the start too.
        sample(36.2, at: 1000)
        let late = try XCTUnwrap(read(wall: 1000.1))
        XCTAssertEqual(late.seconds, 18.3, accuracy: 1e-9)
        XCTAssertEqual(late.rate, 1)

        // Paused at the end: there.
        linked { $0.isLooping = true; $0.isPlaying = false; $0.playbackRange = PlaybackRange(start: 0.1, end: 0.2) }
        sample(36, at: 1000, advancing: false)
        XCTAssertEqual(read(wall: 1000.5), .init(seconds: 36, rate: 0))

        // Without a range, the whole video loops.
        linked { $0.isLooping = true }
        sample(179.9, at: 1000)
        let whole = try XCTUnwrap(read(wall: 1000.3))
        XCTAssertEqual(whole.seconds, 0.2, accuracy: 1e-9)
        XCTAssertEqual(whole.rate, 1)
    }

    func testALoopingVideoLongerThanItsRoundedLengthStaysLooped() throws {
        // 10.04 s long, reported as 10.0: the page reads times past that end before it loops.
        linked { $0.isLooping = true; $0.duration = 10 }
        sample(9.975, at: 1000, rate: 0.25)
        XCTAssertEqual(try XCTUnwrap(read(wall: 1000.12)).seconds, 0.005, accuracy: 1e-9)
        sample(10.02, at: 1000.18, rate: 0.25)
        let later = try XCTUnwrap(read(wall: 1000.2))
        XCTAssertEqual(later.seconds, 0.025, accuracy: 1e-9)
        XCTAssertEqual(later.rate, 0.25)
    }

    func testThePagesLoopSeekRunsOnFromTheLoopsStart() throws {
        let range = PlaybackRange(start: 0.1, end: 0.2)  // 18–36 s
        linked { $0.isLooping = true; $0.playbackRange = range }
        // Read while the page seeks there to loop: it runs on from the start.
        sample(18, at: 1000, advancing: false, seeking: true)
        let seeking = try XCTUnwrap(read(wall: 1000.05))
        XCTAssertEqual(seeking.seconds, 18.05, accuracy: 1e-9)
        XCTAssertEqual(seeking.rate, 1)

        // Starved there, or held there by the Deck's own seek (Stop): it holds.
        sample(18, at: 1000, advancing: false)
        XCTAssertEqual(read(wall: 1000.05), .init(seconds: 18, rate: 0))

        // Seeking elsewhere, not looping or paused: it holds.
        sample(20, at: 1000, advancing: false, seeking: true)
        XCTAssertEqual(read(wall: 1000.05), .init(seconds: 20, rate: 0))
        sample(18, at: 1000, advancing: false, seeking: true)
        linked { $0.playbackRange = range }
        XCTAssertEqual(read(wall: 1000.05), .init(seconds: 18, rate: 0))
        linked { $0.isLooping = true; $0.isPlaying = false; $0.playbackRange = range }
        XCTAssertEqual(read(wall: 1000.05), .init(seconds: 18, rate: 0))
    }

    func testAVideoLoopsAtTheExactLengthItsTimeComesWith() throws {
        // 30.34 s long, reported as 30.3: it plays on to its exact end before it loops.
        linked { $0.isLooping = true; $0.duration = 30.3 }
        sample(30.3, at: 1000, rate: 0.25, duration: 30.34)
        let before = try XCTUnwrap(read(wall: 1000.08))
        XCTAssertEqual(before.seconds, 30.32, accuracy: 1e-9)
        XCTAssertEqual(before.rate, 0.25)
        XCTAssertEqual(try XCTUnwrap(read(wall: 1000.2)).seconds, 0.01, accuracy: 1e-9)

        // Not looping, it stops there; a stream without a length the link knows has no end.
        linked { $0.duration = 30.3 }
        XCTAssertEqual(read(wall: 1000.2), .init(seconds: 30.34, rate: 0))
        linked { $0.duration = 0 }
        XCTAssertEqual(try XCTUnwrap(read(wall: 1000.2)).seconds, 30.35, accuracy: 1e-9)
    }

    // MARK: Smoother

    func testANewExactTimeBendsTheMotionInsteadOfSteppingIt() {
        var smoother = WebBrowserDeckClock.Smoother()
        let frame = 1.0 / 60
        var shown: [Double] = []
        for i in 0..<60 {
            let t = Double(i) * frame
            // The page's next sample says the video is 20 ms further on than the last one did.
            let reading = 10 + t + (t >= 0.2 ? 0.02 : 0)
            shown.append(smoother.seconds(for: .init(seconds: reading, rate: 1), at: t))
        }
        let steps = zip(shown.dropFirst(), shown).map { $0 - $1 }
        XCTAssertLessThan(steps.max()! - frame, 0.004, "never more than a quarter of the step in a frame")
        XCTAssertGreaterThan(steps.min()!, 0, "always forward")
        XCTAssertEqual(shown.last!, 10 + 59 * frame + 0.02, accuracy: 0.0005, "caught up")
    }

    func testAHeldTimeASeekAndAGapShowAtOnce() {
        var smoother = WebBrowserDeckClock.Smoother()
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 10, rate: 1), at: 0), 10)
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 10.5, rate: 0), at: 0.016), 10.5, "paused")
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 10.517, rate: 1), at: 0.033), 10.517, accuracy: 1e-9,
                       "plays on from where it held")
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 30, rate: 1), at: 0.05), 30, "a seek")
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 29.9, rate: 1), at: 0.066), 29.9, "a short loop back")
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 30.1, rate: 1), at: 1), 30.1, "after a gap")
    }

    func testASlowVideoEasedBackHoldsInsteadOfSteppingBack() {
        var smoother = WebBrowserDeckClock.Smoother()
        let frame = 1.0 / 60
        XCTAssertEqual(smoother.seconds(for: .init(seconds: 10, rate: 0.5), at: 0), 10)
        // At half speed, a sample 70 ms behind pulls back more than a frame carries on.
        let shown = smoother.seconds(for: .init(seconds: 10 + 0.5 * frame - 0.07, rate: 0.5), at: frame)
        XCTAssertEqual(shown, 10)
    }
}

/// The Deck's link keeps the clock up to date as the tab reports and as the Deck seeks.
@MainActor
final class WebBrowserDeckClockLinkTests: XCTestCase {
    private let capture = WebBrowserCaptureService.shared
    private var browser: WebBrowserViewModel!
    private var tab: WebBrowserTab!
    private var deck: PlayerViewModel!
    /// The tab holds it weakly.
    private var page: ClockRecordingPageController!

    override func setUp() async throws {
        browser = WebBrowserViewModel(captureService: capture)
        tab = browser.selectedTab
        page = ClockRecordingPageController()
        tab.pageController = page
        deck = PlayerViewModel()
    }

    override func tearDown() async throws {
        deck.cleanup()
        capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        deck = nil
        tab = nil
        page = nil
        browser = nil
    }

    private func report(playing: Bool, time: Double, precise: (time: Double, wallTime: Double, advancing: Bool),
                        seekSerial: Int = 0) {
        browser.handleTrackerMessage([
            "found": true, "mode": "video", "sourceWidth": 1920, "sourceHeight": 1080,
            "isPlaying": playing, "isMuted": false, "volume": tab.volume, "isLooping": tab.isLooping,
            "playbackRate": 1.0, "currentTime": time, "duration": 180.0, "isLive": false,
            "count": 1, "activeIndex": 0, "corsBlocked": false,
            "preciseTime": precise.time, "clockWallMs": precise.wallTime * 1000,
            "clockAdvancing": precise.advancing, "seekSerial": seekSerial,
        ], for: tab.id)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    private func reading() -> WebBrowserDeckClock.Reading? {
        deck.frameOutput.browserVideoClock()?.reading(atUptime: CACurrentMediaTime())
    }

    private var scripts: [String] { page.scripts }

    /// The Deck's waveform plays a video and has just drawn `shown` for the coming vsync.
    private func playing(drawn shown: Double) throws -> WebBrowserDeckClock {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: true, time: 40.0, precise: (40.0, Date().timeIntervalSince1970, true), seekSerial: 1_000)
        let clock = try XCTUnwrap(deck.frameOutput.browserVideoClock())
        draw(shown, on: clock, at: CACurrentMediaTime() + 0.008)
        return clock
    }

    private func draw(_ seconds: Double, on clock: WebBrowserDeckClock, at target: CFTimeInterval) {
        clock.noteDrawn(seconds: seconds, at: target, rate: 1, generation: clock.drawGeneration)
    }

    func testAPauseFromTheDeckKeepsTheTimeTheWaveformShows() throws {
        _ = try playing(drawn: 40.05)
        let sent = scripts.count
        deck.pause()
        // Paused and moved in one call, so both act on the same video.
        XCTAssertEqual(Array(scripts.dropFirst(sent)).filter { $0.contains("__vjdeck") }.count, 1)
        XCTAssertTrue(scripts.dropFirst(sent).contains { $0.contains("__vjdeckPauseAt(40.05,") && $0.contains("false)") })
        let held = try XCTUnwrap(reading())
        XCTAssertEqual(held.seconds, 40.05, accuracy: 1e-9, "the waveform does not step back by the lead")
        XCTAssertEqual(held.rate, 0)

        // The page paused another video it then picked, or found the video paused already: the
        // time it reports shows, in the playback bar too.
        report(playing: false, time: 7.0, precise: (7.0, Date().timeIntervalSince1970, false), seekSerial: 1_000_000)
        XCTAssertEqual(try XCTUnwrap(tab.detectedMedia?.currentTime), 7, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(reading()).seconds, 7, accuracy: 1e-9)
    }

    func testThePlayButtonsPauseKeepsTheTimeTheWaveformShowsAndPlaysAgain() throws {
        _ = try playing(drawn: 40.05)
        var sent = scripts.count
        deck.togglePlayPause()
        XCTAssertFalse(scripts.dropFirst(sent).contains { $0.contains("__vjdeckTogglePlayPause") })
        XCTAssertTrue(scripts.dropFirst(sent).contains { $0.contains("__vjdeckPauseAt(40.05,") && $0.contains("true)") })
        XCTAssertEqual(try XCTUnwrap(reading()).seconds, 40.05, accuracy: 1e-9)

        // Pressed again before the waveform draws the paused video: it plays.
        sent = scripts.count
        deck.togglePlayPause()
        XCTAssertTrue(scripts.dropFirst(sent).contains { $0.contains("__vjdeckTogglePlayPause") })
        XCTAssertFalse(scripts.dropFirst(sent).contains { $0.contains("__vjdeckPauseAt") })
    }

    func testAPauseRightAfterAHotCueKeepsNoTimeFromBeforeIt() throws {
        _ = try playing(drawn: 40.05)
        // A hot cue 0.2 s on (40.2 s), before the waveform draws there: close enough that only
        // forgetting the frame keeps the pause from moving the video back.
        XCTAssertTrue(deck.seek(toNormalized: 40.2 / 180))
        let sent = scripts.count
        deck.pause()
        XCTAssertFalse(scripts.dropFirst(sent).contains { $0.contains("__vjdeckPauseAt") })
        XCTAssertEqual(try XCTUnwrap(reading()).seconds, 40.2, accuracy: 1e-6)
        XCTAssertNil(deck.startScratch(), "a jog starts from the Deck's clock, not the old frame")
    }

    func testAPauseRightAfterPickingAnotherSourceKeepsNoTimeFromBeforeIt() throws {
        let clock = try playing(drawn: 40.05)
        tab.selectDetectedSource(id: 1)
        XCTAssertNil(clock.lastDrawnFrame)
        draw(40.05, on: clock, at: CACurrentMediaTime() + 0.008)
        tab.cycleDetectedSource()
        XCTAssertNil(clock.lastDrawnFrame)
    }

    func testAVideoThePageLostOrReplacedKeepsNoDrawnTime() throws {
        let clock = try playing(drawn: 40.05)
        tab.clearPlaybackClockSample()
        XCTAssertNil(clock.lastDrawnFrame)
        // Drawn again before the new video reports, from the link's own clock.
        draw(40.05, on: clock, at: CACurrentMediaTime() + 0.008)
        tab.recordPlaybackClockSample(
            WebBrowserPlaybackClockSample(mediaTime: 1, wallTime: Date().timeIntervalSince1970, rate: 1, isAdvancing: true),
            seekSerial: 1_000, mediaSrc: "https://example.com/next.mp4")
        XCTAssertNil(clock.lastDrawnFrame, "the new video's first time comes from no source")
    }

    func testCUEKeepsNoDrawnTimeOfThePlayingVideo() throws {
        let clock = try playing(drawn: 40.05)
        tab.cuePress()
        XCTAssertNil(clock.lastDrawnFrame)
        tab.cueRelease()
    }

    func testAJogRightAfterThePagePausedStartsFromTheDecksClock() throws {
        let clock = try playing(drawn: 40.05)
        // The page reports the pause (a CUE back to 39.9 s) before the waveform draws it.
        report(playing: false, time: 39.9, precise: (39.9, Date().timeIntervalSince1970, false), seekSerial: 1_000)
        draw(40.05, on: clock, at: CACurrentMediaTime() + 0.008)
        XCTAssertNil(deck.startScratch())
    }

    func testStopDoesNotKeepTheTimeTheWaveformShows() throws {
        _ = try playing(drawn: 40.05)
        let sent = scripts.count
        deck.stop()
        XCTAssertFalse(scripts.dropFirst(sent).contains { $0.contains("__vjdeckPauseAt") })
        XCTAssertEqual(try XCTUnwrap(reading()).seconds, 0, accuracy: 1e-9)
    }

    func testAPauseKeepsThePagesTimeWithoutAWaveformDrawingIt() throws {
        let clock = try playing(drawn: 40.05)
        // The waveform last drew a while ago (its window was hidden).
        draw(40.05, on: clock, at: CACurrentMediaTime() - 0.6)
        let sent = scripts.count
        deck.pause()
        XCTAssertTrue(scripts.dropFirst(sent).contains { $0.contains("__vjdeckSetPlaying(false)") })
        XCTAssertFalse(scripts.dropFirst(sent).contains { $0.contains("__vjdeckPauseAt") })
    }

    func testAJogScratchWhilePlayingStartsWhereTheWaveformShows() throws {
        _ = try playing(drawn: 40.05)
        let start = try XCTUnwrap(deck.startScratch())
        XCTAssertEqual(start * 180, 40.05, accuracy: 1e-6)
        deck.endScratch()
    }

    func testAScratchSeekTheTabHasNotBeenSentShowsOverThePagesEarlierTime() throws {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        report(playing: false, time: 31.0, precise: (31.0, Date().timeIntervalSince1970, false))
        let link = WebBrowserDeckLink(tab: tab) { _ in }
        defer { link.invalidate() }
        let now = CACurrentMediaTime()
        link.scrubSeek(toSeconds: 40, now: now)
        link.scrubSeek(toSeconds: 41, now: now)  // within the throttle: waits
        // The page's report of the first seek arrives after the second.
        tab.recordPlaybackClockSample(
            WebBrowserPlaybackClockSample(mediaTime: 40, wallTime: Date().timeIntervalSince1970, rate: 1, isAdvancing: false),
            seekSerial: 1_000, mediaSrc: "")
        // So does the tab's change for the first seek (its time is now 40).
        link.refresh()
        XCTAssertEqual(link.clock.reading(atUptime: CACurrentMediaTime())?.seconds, 41)
        link.flushScrubSeek()
        XCTAssertEqual(link.clock.reading(atUptime: CACurrentMediaTime())?.seconds, 41)
    }

    func testTheLinkedVideosClockFollowsTheTabAndTheDeck() throws {
        XCTAssertNil(deck.frameOutput.browserVideoClock())
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        XCTAssertNil(reading(), "no video yet")

        report(playing: false, time: 31.0, precise: (31.007, Date().timeIntervalSince1970, false))
        XCTAssertEqual(try XCTUnwrap(reading()).seconds, 31.007, accuracy: 1e-9)
        XCTAssertEqual(deck.currentTimeSeconds, 31.007, accuracy: 1e-6, "the Deck clock shows the same time")

        // Paused there, CUE sets the cue where the waveform shows the playhead.
        tab.cuePress()
        tab.cueRelease()
        XCTAssertEqual(tab.cuePointSeconds, 31.007, accuracy: 1e-9)

        // Right after a paused scratch, CUE takes its last position even if not sent yet.
        deck.scratchSeek(toNormalized: 0.2)
        deck.scratchSeek(toNormalized: 0.21)
        deck.cuePress()
        deck.cueRelease()
        XCTAssertEqual(tab.cuePointSeconds, 37.8, accuracy: 1e-9)

        XCTAssertTrue(deck.seek(toNormalized: 0.5))
        XCTAssertEqual(try XCTUnwrap(reading()).seconds, 90, accuracy: 1e-9, "a seek shows at once")

        let before = Date().timeIntervalSince1970
        // The page has run the seek (its serial is at least the Deck's) and plays on from there.
        report(playing: true, time: 90.0, precise: (90.0, before, true), seekSerial: 1_000)
        let playing = try XCTUnwrap(reading())
        let after = Date().timeIntervalSince1970
        XCTAssertGreaterThanOrEqual(playing.seconds, 90)
        XCTAssertLessThanOrEqual(playing.seconds, 90 + (after - before) + 0.001)
        XCTAssertEqual(playing.rate, 1)

        deck.disconnectBrowserInput()
        XCTAssertNil(deck.frameOutput.browserVideoClock())
    }

    func testThePlaybackBarCuesAndStepsFromTheExactTime() throws {
        // Paused at an exact time the rounded report misses.
        report(playing: false, time: 31.0, precise: (31.007, Date().timeIntervalSince1970, false))
        tab.setCuePointHere()
        XCTAssertEqual(tab.cuePointSeconds, 31.007, accuracy: 1e-9)
        tab.seekBy(-5)
        XCTAssertEqual(try XCTUnwrap(tab.exactCurrentTime()), 26.007, accuracy: 1e-9)
        // A second step goes on from the first one's target, before the page reports it.
        tab.seekBy(-5)
        XCTAssertEqual(try XCTUnwrap(tab.exactCurrentTime()), 21.007, accuracy: 1e-9)

        // Playing: the rounded report lags; the exact time runs on from when the page read it.
        let read = Date().timeIntervalSince1970 - 0.15
        report(playing: true, time: 39.9, precise: (40.0, read, true), seekSerial: 1_000)
        tab.setCuePointHere()
        let elapsed = Date().timeIntervalSince1970 - read
        XCTAssertGreaterThanOrEqual(tab.cuePointSeconds, 40.15)
        XCTAssertLessThanOrEqual(tab.cuePointSeconds, 40 + elapsed)

        // Looping a range: not past its end, where the page has looped or stopped the video.
        tab.setPlaybackRange(PlaybackRange(start: 0.1, end: 0.2))  // 18–36 s
        report(playing: true, time: 35.9, precise: (35.95, Date().timeIntervalSince1970 - 0.3, true), seekSerial: 1_000)
        tab.setCuePointHere()
        XCTAssertEqual(tab.cuePointSeconds, 36, accuracy: 1e-9)
    }

    func testALinkedTabReadsTheDecksClock() throws {
        XCTAssertTrue(deck.connectBrowserInput(tab: tab))
        let clock = try XCTUnwrap(deck.frameOutput.browserVideoClock())
        XCTAssertTrue(tab.deckClocks.count == 1 && tab.deckClocks[0] === clock)

        // A second Deck's clock knows of its scratch seek still waiting; the tab's samples do not.
        report(playing: false, time: 31.0, precise: (31.007, Date().timeIntervalSince1970, false))
        let link = WebBrowserDeckLink(tab: tab) { _ in }
        XCTAssertEqual(tab.deckClocks.count, 2)
        let now = CACurrentMediaTime()
        link.scrubSeek(toSeconds: 40, now: now)
        link.scrubSeek(toSeconds: 41, now: now)  // within the throttle: waits
        XCTAssertEqual(tab.exactCurrentTime(), 41)

        // That Deck lets go: the first Deck's clock stays, until it lets go too.
        link.invalidate()
        XCTAssertTrue(tab.deckClocks.count == 1 && tab.deckClocks[0] === clock)
        deck.disconnectBrowserInput()
        XCTAssertTrue(tab.deckClocks.isEmpty)
    }

    func testASeekOnTheTabWinsOverAScratchSeekStillWaiting() throws {
        report(playing: false, time: 31.0, precise: (31.0, Date().timeIntervalSince1970, false))
        let link = WebBrowserDeckLink(tab: tab) { _ in }
        defer { link.invalidate() }
        let now = CACurrentMediaTime()
        link.scrubSeek(toSeconds: 40, now: now)
        link.scrubSeek(toSeconds: 41, now: now)  // within the throttle: waits

        // The playback bar's + steps on from where the scratch was going. The link reads the
        // tab before the throttle's timer fires, and shows the step.
        tab.seekBy(5)
        link.refresh()
        XCTAssertEqual(link.clock.reading(atUptime: CACurrentMediaTime())?.seconds, 46)
        link.flushScrubSeek()
        XCTAssertEqual(tab.detectedMedia?.currentTime, 46, "the waiting scratch seek is not sent")

        // The timer can also fire first.
        link.scrubSeek(toSeconds: 50, now: now)  // still within the throttle: waits
        tab.seekBy(5)
        link.flushScrubSeek()
        XCTAssertEqual(tab.detectedMedia?.currentTime, 55, "the waiting scratch seek is not sent")
        link.refresh()
        XCTAssertEqual(link.clock.reading(atUptime: CACurrentMediaTime())?.seconds, 55)
    }
}

private final class ClockRecordingPageController: WebBrowserPageController {
    func loadURLString(_ urlString: String) {}
    func goBack() {}
    func goForward() {}
    func reload() {}
    func stopLoading() {}
    private(set) var scripts: [String] = []
    func evaluateJavaScript(_ script: String) { scripts.append(script) }
    func setAudioMuted(_ muted: Bool) {}
    func updateMirrorSize(width: Int, height: Int) {}
    func close() {}
}
