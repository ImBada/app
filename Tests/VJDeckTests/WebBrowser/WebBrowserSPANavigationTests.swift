import XCTest

/// Niconico's related-video links first push `/watch/<id>?rf=…&ra=…`, the player fetches the new
/// HLS manifests, and only then `history.replaceState` strips the query. That cleanup must not
/// count as another video, or the manifests are dropped and the waveform fails. Only tracking
/// parameters qualify: dropping any other item can select another video.
final class WebBrowserSPANavigationTests: XCTestCase {

    private func url(_ string: String) -> URL { URL(string: string)! }

    func testQueryCleanupIsSameMediaPage() {
        XCTAssertTrue(WebBrowserViewModel.isSameMediaPage(
            url("https://www.nicovideo.jp/watch/sm47119286?rf=nvpc&rp=watch&ra=related_content&ra=recommendation"),
            url("https://www.nicovideo.jp/watch/sm47119286")
        ))
        XCTAssertTrue(WebBrowserViewModel.isSameMediaPage(
            url("https://www.youtube.com/watch?v=abc&si=xyz&utm_source=share"),
            url("https://www.youtube.com/watch?v=abc")
        ))
        XCTAssertTrue(WebBrowserViewModel.isSameMediaPage(
            url("https://www.bilibili.com/video/BV1xx?p=2&spm_id_from=333.1&vd_source=f"),
            url("https://www.bilibili.com/video/BV1xx?p=2")
        ))
        XCTAssertTrue(WebBrowserViewModel.isSameMediaPage(
            url("https://example.com/v?id=1#t=10"),
            url("https://example.com/v?id=1")
        ))
    }

    func testDifferentVideoIsNotSameMediaPage() {
        // A new path.
        XCTAssertFalse(WebBrowserViewModel.isSameMediaPage(
            url("https://www.nicovideo.jp/watch/sm47117220"),
            url("https://www.nicovideo.jp/watch/sm47119286?rf=nvpc")
        ))
        // A changed query value.
        XCTAssertFalse(WebBrowserViewModel.isSameMediaPage(
            url("https://www.youtube.com/watch?v=abc&list=PL1"),
            url("https://www.youtube.com/watch?v=def&list=PL1")
        ))
        // An added query item (e.g. Bilibili `?p=2`) can select another video.
        XCTAssertFalse(WebBrowserViewModel.isSameMediaPage(
            url("https://www.bilibili.com/video/BV1xx"),
            url("https://www.bilibili.com/video/BV1xx?p=2")
        ))
        // Codex review: so can a removed one (part 2 back to the default part).
        XCTAssertFalse(WebBrowserViewModel.isSameMediaPage(
            url("https://www.bilibili.com/video/BV1xx?p=2"),
            url("https://www.bilibili.com/video/BV1xx")
        ))
        XCTAssertFalse(WebBrowserViewModel.isSameMediaPage(
            url("https://www.youtube.com/watch?v=abc&list=PL1&index=2"),
            url("https://www.youtube.com/watch?v=abc")
        ))
        // Another host.
        XCTAssertFalse(WebBrowserViewModel.isSameMediaPage(
            url("https://a.example.com/v?x=1"),
            url("https://b.example.com/v")
        ))
    }

    @MainActor
    func testQueryCleanupKeepsObservedManifests() {
        let vm = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared)
        let tab = vm.selectedTab
        vm.handleAddressChange("https://www.nicovideo.jp/watch/sm47119286?rf=nvpc&ra=related_content", for: tab.id)
        tab.analysis.recordObservedManifest(WebBrowserObservedManifest(
            url: url("https://delivery.domand.nicovideo.jp/hlsbid/x/playlists/variants/v.m3u8"),
            mimeType: "application/vnd.apple.mpegurl",
            body: Data("#EXTM3U\n".utf8),
            headers: [:],
            observedAt: Date()
        ))

        vm.handleAddressChange("https://www.nicovideo.jp/watch/sm47119286", for: tab.id)
        XCTAssertEqual(tab.analysis.observedManifests.count, 1)

        vm.handleAddressChange("https://www.nicovideo.jp/watch/sm47117220", for: tab.id)
        XCTAssertTrue(tab.analysis.observedManifests.isEmpty)
    }
}
