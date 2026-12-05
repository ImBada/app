import XCTest

/// Which requests the in-memory waveform fetcher replays cookies to. Niconico's HLS keys live on
/// `delivery.domand.nicovideo.jp` and need the `.nicovideo.jp` `domand_bid` cookie set while on
/// `www.nicovideo.jp`, so same-site requests must get cookies; cross-site ones must not, with sites
/// split exactly where Chromium splits them (Public Suffix List, private section included).
final class WebBrowserCookieScopeTests: XCTestCase {

    private let nicoPage = "https://www.nicovideo.jp/watch/sm47117220"

    private func replays(_ target: String, _ page: String?) -> Bool {
        VJDeckCookieScope.shouldReplayCookies(forTargetURL: target, pageOriginURL: page)
    }

    // MARK: - Same-Site Decision

    func testSameOriginAndSameSiteHostsReplayCookies() {
        XCTAssertTrue(replays("https://www.nicovideo.jp/api/x", nicoPage))
        XCTAssertTrue(replays("https://WWW.nicovideo.jp:443/a", nicoPage))
        XCTAssertTrue(replays("https://delivery.domand.nicovideo.jp/hlsbid/x/keys/a.key", nicoPage))
        XCTAssertTrue(replays("https://nicovideo.jp/", nicoPage))
        // Ports do not split a site.
        XCTAssertTrue(replays("https://www.nicovideo.jp:8443/a", nicoPage))
    }

    func testCrossSiteOrSchemeMismatchReplaysNothing() {
        XCTAssertFalse(replays("https://cdn.example.com/a.key", nicoPage))
        XCTAssertFalse(replays("http://delivery.domand.nicovideo.jp/k", nicoPage))
        XCTAssertFalse(replays("https://delivery.domand.nicovideo.jp/k", nil))
        XCTAssertFalse(replays("ftp://www.nicovideo.jp/k", "ftp://www.nicovideo.jp/"))
        XCTAssertFalse(replays("not a url", nicoPage))
    }

    func testICANNSuffixesSplitSites() {
        XCTAssertFalse(replays("https://b.co.jp/k", "https://a.co.jp/"))
        XCTAssertTrue(replays("https://cdn.example.co.jp/k", "https://www.example.co.jp/"))
        XCTAssertFalse(replays("https://b.example.com/k", "https://a.example.net/"))
    }

    /// Codex review: `.amazonaws.com` covers both hosts, but `s3.amazonaws.com` is a private suffix.
    func testPrivateSuffixesSplitSites() {
        XCTAssertFalse(replays("https://api.amazonaws.com/k", "https://tenant.s3.amazonaws.com/"))
        XCTAssertFalse(replays("https://bob.github.io/k", "https://alice.github.io/"))
        XCTAssertTrue(replays("https://cdn.alice.github.io/k", "https://alice.github.io/"))
        // Chromium 150's list still has `adaptable.app` (newer upstream snapshots dropped it).
        XCTAssertFalse(replays("https://b.adaptable.app/k", "https://a.adaptable.app/"))
    }

    /// Codex review: Chromium makes a wildcard rule's own domain a registry (`*.compute.amazonaws.com`).
    func testWildcardRuleDomainIsItsOwnSite() {
        XCTAssertFalse(replays("https://ec2.amazonaws.com/k", "https://compute.amazonaws.com/"))
        XCTAssertFalse(replays("https://b.compute.amazonaws.com/k", "https://a.compute.amazonaws.com/"))
        // "a.compute.amazonaws.com" is a registry itself, so its subdomains are separate sites…
        XCTAssertFalse(replays("https://x.a.compute.amazonaws.com/k", "https://a.compute.amazonaws.com/"))
        // …and one level deeper they share the site "x.a.compute.amazonaws.com".
        XCTAssertTrue(replays("https://cdn.x.a.compute.amazonaws.com/k", "https://www.x.a.compute.amazonaws.com/"))
    }

    /// Chromium excludes unknown registries: a host under a TLD no rule covers is its own site.
    func testUnknownTLDHostsAreTheirOwnSite() {
        XCTAssertFalse(replays("https://b.box.local/k", "https://a.box.local/"))
        XCTAssertTrue(replays("https://a.box.local:8443/k", "https://a.box.local/"))
    }

    /// Codex review: Chromium keeps a trailing dot as part of the host, so "x." and "x" differ.
    func testTrailingDotHostIsAnotherSite() {
        XCTAssertFalse(replays("https://www.nicovideo.jp/k", "https://www.nicovideo.jp./watch/1"))
        XCTAssertTrue(replays("https://delivery.nicovideo.jp./k", "https://www.nicovideo.jp./watch/1"))
    }

    func testIPAddressesAreTheirOwnSite() {
        XCTAssertTrue(replays("http://192.168.0.10:8080/k", "http://192.168.0.10/"))
        XCTAssertFalse(replays("http://192.168.0.11/k", "http://192.168.0.10/"))
        XCTAssertTrue(replays("http://[::1]:8080/k", "http://[::1]/"))
    }

    // MARK: - Site Computation

    func testSiteForHost() {
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "delivery.domand.nicovideo.jp"), "nicovideo.jp")
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "WWW.Example.CO.UK"), "example.co.uk")
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "tenant.s3.amazonaws.com"), "tenant.s3.amazonaws.com")
        // A public suffix or a single label is its own site.
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "co.jp"), "co.jp")
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "localhost"), "localhost")
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "a.b.internal"), "a.b.internal")
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "compute.amazonaws.com"), "compute.amazonaws.com")
        // Wildcard and exception rules (`*.ck`, `!www.ck`).
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "a.b.foo.ck"), "b.foo.ck")
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "a.www.ck"), "www.ck")
        // IDN rules are matched in their IDNA form (`公司.cn`); Unicode hosts are encoded first.
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "a.b.xn--55qx5d.cn"), "b.xn--55qx5d.cn")
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "a.b.公司.cn"), "b.xn--55qx5d.cn")
        XCTAssertEqual(VJDeckCookieScope.site(forHost: "www.example.com."), "example.com.")
        XCTAssertNil(VJDeckCookieScope.site(forHost: ""))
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
