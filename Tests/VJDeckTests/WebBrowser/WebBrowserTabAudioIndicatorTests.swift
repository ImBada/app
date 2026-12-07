import XCTest

@MainActor
final class WebBrowserTabAudioIndicatorTests: XCTestCase {
    private func makeTab() -> WebBrowserTab {
        let tab = WebBrowserTab()
        tab.audioIndicatorHold = .milliseconds(60)
        return tab
    }

    private func waitPastHold() async throws {
        try await Task.sleep(for: .milliseconds(200))
    }

    func testIndicatorOutlastsShortSilence() async throws {
        let tab = makeTab()
        tab.isAudible = true
        XCTAssertTrue(tab.showsAudioIndicator)

        tab.isAudible = false
        XCTAssertTrue(tab.showsAudioIndicator, "a gap shorter than the hold keeps the icon")
        tab.isAudible = true
        try await waitPastHold()
        XCTAssertTrue(tab.showsAudioIndicator, "sound resumed within the hold")

        tab.isAudible = false
        try await waitPastHold()
        XCTAssertFalse(tab.showsAudioIndicator)
    }

    func testUnmutingAPlayingTabShowsTheSpeakerImmediately() async throws {
        let tab = makeTab()
        tab.isAudible = true
        tab.setMuted(true)
        // The page reports its muted media: silent now, but sound once unmuted.
        tab.isAudibleIfUnmuted = true
        tab.isAudible = false
        try await waitPastHold()
        XCTAssertFalse(tab.showsAudioIndicator)

        tab.setMuted(false)
        XCTAssertTrue(tab.showsAudioIndicator, "no blank frame before the page reports sound again")
        tab.isAudible = true
        try await waitPastHold()
        XCTAssertTrue(tab.showsAudioIndicator)
    }

    func testUnmutingASilentTabDoesNotShowTheSpeaker() {
        // e.g. a canvas visualizer without sound, or a video with no audio track.
        let tab = makeTab()
        tab.setMuted(true)
        tab.setMuted(false)
        XCTAssertFalse(tab.showsAudioIndicator)
    }

    func testRaisingVolumeOnAMutedTabUnmutesAndShowsTheSpeaker() async throws {
        let tab = makeTab()
        tab.setMuted(true)
        tab.isAudibleIfUnmuted = true
        try await waitPastHold()
        XCTAssertFalse(tab.showsAudioIndicator)

        tab.setVolume(0.5)
        XCTAssertFalse(tab.isPageMuted)
        XCTAssertTrue(tab.showsAudioIndicator)
    }

    func testNavigationClearsTheIndicatorWithoutTheHold() {
        let tab = makeTab()
        tab.isAudible = true
        tab.isAudibleIfUnmuted = true
        tab.clearAudioIndicator()
        XCTAssertFalse(tab.showsAudioIndicator)
        XCTAssertFalse(tab.isAudible)
        XCTAssertFalse(tab.isAudibleIfUnmuted)
    }
}
