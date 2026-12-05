import XCTest

/// Which cookies the in-memory waveform fetcher replays. Niconico's HLS keys live on
/// `delivery.domand.nicovideo.jp` and need the `.nicovideo.jp` `domand_bid` cookie set by the
/// `www.nicovideo.jp` page, so same-site domain cookies must reach sibling hosts.
final class WebBrowserCookieScopeTests: XCTestCase {

    private let nicoPage = "https://www.nicovideo.jp/watch/sm47117220"

    // MARK: - Scope Mode

    func testSameOriginSendsAllCookies() {
        XCTAssertEqual(
            VJDeckCookieScope.mode(forTargetURL: "https://www.nicovideo.jp/api/x", pageOriginURL: nicoPage),
            .all
        )
        XCTAssertEqual(
            VJDeckCookieScope.mode(forTargetURL: "https://WWW.nicovideo.jp:443/a", pageOriginURL: nicoPage),
            .all
        )
    }

    func testOtherHostSameSchemeSendsOnlyPageDomainCookies() {
        XCTAssertEqual(
            VJDeckCookieScope.mode(
                forTargetURL: "https://delivery.domand.nicovideo.jp/hlsbid/x/keys/a.key",
                pageOriginURL: nicoPage
            ),
            .pageDomainCookies
        )
        XCTAssertEqual(
            VJDeckCookieScope.mode(forTargetURL: "https://www.nicovideo.jp:8443/a", pageOriginURL: nicoPage),
            .pageDomainCookies
        )
    }

    func testSchemeMismatchOrMissingPageSendsNothing() {
        XCTAssertEqual(
            VJDeckCookieScope.mode(forTargetURL: "http://delivery.domand.nicovideo.jp/k", pageOriginURL: nicoPage),
            .none
        )
        XCTAssertEqual(
            VJDeckCookieScope.mode(forTargetURL: "https://delivery.domand.nicovideo.jp/k", pageOriginURL: nil),
            .none
        )
        XCTAssertEqual(
            VJDeckCookieScope.mode(forTargetURL: "ftp://www.nicovideo.jp/k", pageOriginURL: "ftp://www.nicovideo.jp/"),
            .none
        )
    }

    // MARK: - Cookie Domain Filter

    func testSiteDomainCookieCoversPageHost() {
        XCTAssertTrue(VJDeckCookieScope.cookieDomain(".nicovideo.jp", coversPageHost: "www.nicovideo.jp"))
        XCTAssertTrue(VJDeckCookieScope.cookieDomain(".nicovideo.jp", coversPageHost: "nicovideo.jp"))
        XCTAssertTrue(VJDeckCookieScope.cookieDomain(".NicoVideo.jp", coversPageHost: "www.nicovideo.jp."))
    }

    func testHostOnlyCookieOfOtherHostIsDropped() {
        // A cookie the key server set for itself only must not ride along.
        XCTAssertFalse(VJDeckCookieScope.cookieDomain("delivery.domand.nicovideo.jp", coversPageHost: "www.nicovideo.jp"))
        // A deeper domain cookie that does not cover the page host is dropped too.
        XCTAssertFalse(VJDeckCookieScope.cookieDomain(".domand.nicovideo.jp", coversPageHost: "www.nicovideo.jp"))
    }

    func testUnrelatedOrBareDomainsAreDropped() {
        XCTAssertFalse(VJDeckCookieScope.cookieDomain(".example.com", coversPageHost: "www.nicovideo.jp"))
        // Suffix match must fall on a label boundary.
        XCTAssertFalse(VJDeckCookieScope.cookieDomain(".icovideo.jp", coversPageHost: "www.nicovideo.jp"))
        XCTAssertFalse(VJDeckCookieScope.cookieDomain(".jp", coversPageHost: "www.nicovideo.jp"))
        XCTAssertFalse(VJDeckCookieScope.cookieDomain(".", coversPageHost: "www.nicovideo.jp"))
        XCTAssertFalse(VJDeckCookieScope.cookieDomain("", coversPageHost: "www.nicovideo.jp"))
    }

    // MARK: - Niconico Playlist Shape

    /// domand lists `EXT-X-MAP` before `EXT-X-KEY`: the init section is clear, segments are AES-128.
    func testNiconicoMediaPlaylistKeepsInitClearAndSegmentsEncrypted() {
        let text = """
        #EXTM3U
        #EXT-X-VERSION:6
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:1
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-MAP:URI="https://asset.domand.nicovideo.jp/v/audio/init01.cmfa?session=s"
        #EXT-X-KEY:METHOD=AES-128,URI="https://delivery.domand.nicovideo.jp/hlsbid/v/keys/audio-aac-64kbps.key?session=s",IV=0xE8D056F7E3B68E37B1892CA995972553
        #EXTINF:6.037,
        https://asset.domand.nicovideo.jp/v/audio/01.cmfa?session=s
        #EXTINF:6.000,
        https://asset.domand.nicovideo.jp/v/audio/02.cmfa?session=s
        #EXT-X-ENDLIST
        """
        let base = URL(string: "https://delivery.domand.nicovideo.jp/hlsbid/v/playlists/media/audio-aac-64kbps.m3u8")!
        guard case .media(let plan) = HLSManifestParser.parse(text: text, baseURL: base) else {
            return XCTFail("expected a media playlist")
        }
        XCTAssertNil(plan.initSegment?.encryption)
        XCTAssertEqual(plan.segments.count, 2)
        XCTAssertEqual(plan.segments.first?.encryption?.keyURL.host, "delivery.domand.nicovideo.jp")
        XCTAssertNotNil(plan.segments.first?.encryption?.iv)
    }
}
