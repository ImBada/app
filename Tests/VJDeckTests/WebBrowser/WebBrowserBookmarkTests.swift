import AppKit
import XCTest

final class WebBrowserBookmarkTests: XCTestCase {
    private func makeDefaults(file: StaticString = #filePath, line: UInt = #line) throws -> (UserDefaults, String) {
        let suite = "WebBrowserBookmarkTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite), file: file, line: line)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (defaults, suite)
    }

    @MainActor
    func testFreshStoreStartsWithDefaultSitesAndPersistsChanges() throws {
        let (defaults, _) = try makeDefaults()
        let store = WebBrowserBookmarkStore(defaults: defaults)
        XCTAssertEqual(store.bookmarks.map(\.title), WebBrowserBookmarkStore.defaultSites.map(\.title))
        XCTAssertTrue(store.hasAllDefaultSites)

        let page = try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=AAA"))
        let added = store.addBookmark(title: "Set Opener", url: page)
        store.removeBookmark(store.bookmarks[1].id) // Twitch

        let reloaded = WebBrowserBookmarkStore(defaults: defaults)
        XCTAssertEqual(reloaded.bookmarks, store.bookmarks)
        XCTAssertEqual(reloaded.bookmarks.last?.id, added.id)
        XCTAssertFalse(reloaded.bookmarks.contains { $0.title == "Twitch" })
    }

    @MainActor
    func testRemovingEveryBookmarkStaysEmptyAfterReload() throws {
        let (defaults, _) = try makeDefaults()
        let store = WebBrowserBookmarkStore(defaults: defaults)
        for bookmark in store.bookmarks {
            store.removeBookmark(bookmark.id)
        }
        XCTAssertTrue(WebBrowserBookmarkStore(defaults: defaults).bookmarks.isEmpty)
    }

    @MainActor
    func testMatchingIgnoresSchemeCaseFragmentAndTrailingSlash() throws {
        let (defaults, _) = try makeDefaults()
        let store = WebBrowserBookmarkStore(defaults: defaults)
        let page = try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=AAA"))
        store.addBookmark(title: "A", url: page)

        XCTAssertTrue(store.isBookmarked(URL(string: "http://WWW.YouTube.com/watch?v=AAA#t=10")))
        XCTAssertFalse(store.isBookmarked(URL(string: "https://www.youtube.com/watch?v=BBB")))
        // Default "https://www.youtube.com" matches the home page with or without the slash.
        XCTAssertTrue(store.isBookmarked(URL(string: "https://www.youtube.com/")))
        XCTAssertFalse(store.isBookmarked(nil))
    }

    @MainActor
    func testAddingSamePageReturnsExistingAndBlankTitleFallsBackToHost() throws {
        let (defaults, _) = try makeDefaults()
        let store = WebBrowserBookmarkStore(defaults: defaults)
        let page = try XCTUnwrap(URL(string: "https://www.example.com/visuals/"))
        let first = store.addBookmark(title: "   ", url: page)
        XCTAssertEqual(first.title, "example.com")

        let count = store.bookmarks.count
        let again = store.addBookmark(title: "Other", url: try XCTUnwrap(URL(string: "https://www.example.com/visuals")))
        XCTAssertEqual(again.id, first.id)
        XCTAssertEqual(store.bookmarks.count, count)
    }

    @MainActor
    func testUpdateNormalizesAddressAndRejectsUnusableInput() throws {
        let (defaults, _) = try makeDefaults()
        let store = WebBrowserBookmarkStore(defaults: defaults)
        let id = store.bookmarks[0].id

        XCTAssertEqual(store.updateBookmark(id, title: " My Mix ", address: "vimeo.com/123"), .saved)
        XCTAssertEqual(store.bookmarks[0].title, "My Mix")
        XCTAssertEqual(store.bookmarks[0].urlString, "https://vimeo.com/123")

        // Search terms are not turned into a search URL.
        XCTAssertEqual(store.updateBookmark(id, title: "Broken", address: "   "), .invalidAddress)
        XCTAssertEqual(store.updateBookmark(id, title: "Broken", address: "my set"), .invalidAddress)
        XCTAssertEqual(store.updateBookmark(id, title: "Broken", address: "youtube"), .invalidAddress)
        XCTAssertEqual(store.bookmarks[0].title, "My Mix")
        XCTAssertEqual(store.bookmarks[0].urlString, "https://vimeo.com/123")
        XCTAssertEqual(store.updateBookmark(UUID(), title: "Missing", address: "vimeo.com"), .missing)
        XCTAssertNotNil(WebBrowserBookmarkStore.UpdateResult.invalidAddress.errorMessage)
    }

    @MainActor
    func testUpdateRejectsAddressAnotherBookmarkUses() throws {
        let (defaults, _) = try makeDefaults()
        let store = WebBrowserBookmarkStore(defaults: defaults)
        let twitch = store.bookmarks[1]

        XCTAssertEqual(
            store.updateBookmark(twitch.id, title: "Twitch", address: "http://WWW.youtube.com/"),
            .duplicate(title: "YouTube")
        )
        XCTAssertEqual(store.bookmarks[1], twitch)
        // Keeping its own address is fine.
        XCTAssertEqual(store.updateBookmark(twitch.id, title: "Streams", address: "twitch.tv"), .saved)
        XCTAssertEqual(store.bookmark(matching: URL(string: "https://twitch.tv"))?.title, "Streams")
    }

    @MainActor
    func testLookupFollowsMovesAndRemovals() throws {
        let (defaults, _) = try makeDefaults()
        let store = WebBrowserBookmarkStore(defaults: defaults)
        store.moveBookmarks(fromOffsets: IndexSet(integer: 0), toOffset: 5) // YouTube last
        XCTAssertEqual(store.bookmark(matching: URL(string: "https://www.youtube.com"))?.title, "YouTube")
        XCTAssertEqual(store.bookmark(matching: URL(string: "https://www.twitch.tv"))?.title, "Twitch")
        store.removeBookmark(store.bookmarks[0].id) // Twitch
        XCTAssertNil(store.bookmark(matching: URL(string: "https://www.twitch.tv")))
        XCTAssertEqual(store.bookmark(matching: URL(string: "https://vimeo.com"))?.title, "Vimeo")
    }

    @MainActor
    func testUnreadableEntriesAreBackedUpAndTheRestKept() throws {
        let (defaults, _) = try makeDefaults()
        let good = WebBrowserBookmark(title: "Mine", urlString: "https://example.com/set")
        let goodJSON = String(decoding: try JSONEncoder().encode(good), as: UTF8.self)
        let raw = Data("[\(goodJSON), {\"title\": 42}]".utf8)
        defaults.set(raw, forKey: WebBrowserBookmarkStore.storageKey)

        let store = WebBrowserBookmarkStore(defaults: defaults)
        XCTAssertEqual(store.bookmarks, [good])
        let backups = defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix(WebBrowserBookmarkStore.unreadableBackupKeyPrefix)
        }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(defaults.data(forKey: try XCTUnwrap(backups.first)), raw)
    }

    @MainActor
    func testUnreadableDataIsBackedUpOnlyOnce() throws {
        let (defaults, _) = try makeDefaults()
        let raw = Data("[{\"title\": 42}]".utf8)
        defaults.set(raw, forKey: WebBrowserBookmarkStore.storageKey)
        // A backup an earlier launch already wrote.
        let earlierBackup = WebBrowserBookmarkStore.unreadableBackupKeyPrefix + "1"
        defaults.set(raw, forKey: earlierBackup)

        _ = WebBrowserBookmarkStore(defaults: defaults)
        let backups = defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix(WebBrowserBookmarkStore.unreadableBackupKeyPrefix)
        }
        XCTAssertEqual(backups, [earlierBackup])
    }

    @MainActor
    func testDataThatIsNotAListIsBackedUpAndDefaultsShown() throws {
        let (defaults, _) = try makeDefaults()
        defaults.set(Data("not json".utf8), forKey: WebBrowserBookmarkStore.storageKey)
        let store = WebBrowserBookmarkStore(defaults: defaults)
        XCTAssertEqual(store.bookmarks.map(\.title), WebBrowserBookmarkStore.defaultSites.map(\.title))
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.contains {
            $0.hasPrefix(WebBrowserBookmarkStore.unreadableBackupKeyPrefix)
        })
    }

    func testAddressDisplayStringElidesSchemeAndWWW() {
        XCTAssertEqual(WebBrowserURLResolver.displayString(for: "https://www.youtube.com/"), "youtube.com")
        XCTAssertEqual(
            WebBrowserURLResolver.displayString(for: "https://gametechmall.com/product/detail.html?product_no=1326"),
            "gametechmall.com/product/detail.html?product_no=1326"
        )
        XCTAssertEqual(WebBrowserURLResolver.displayString(for: "http://localhost:8080/"), "localhost:8080")
        XCTAssertEqual(WebBrowserURLResolver.displayString(for: "https://a.tv/x/"), "a.tv/x/")
        XCTAssertEqual(WebBrowserURLResolver.displayString(for: "https://www.com/"), "www.com")
        XCTAssertEqual(WebBrowserURLResolver.displayString(for: "about:blank"), "about:blank")
        XCTAssertEqual(WebBrowserURLResolver.displayString(for: "my search"), "my search")
    }

    @MainActor
    func testAddressDraftDoesNotReplaceTheCommittedAddress() throws {
        let tab = WebBrowserTab(initialURLString: "https://www.youtube.com/")
        tab.urlText = "https://example.com/typed-but-not-submitted"
        XCTAssertEqual(tab.committedAddress, "https://www.youtube.com/")
        tab.load(url: try XCTUnwrap(URL(string: "https://vimeo.com/1")))
        XCTAssertEqual(tab.committedAddress, "https://vimeo.com/1")
    }

    func testHomeURLFallsBackToDefaultForMissingOrInvalidValues() {
        let fallback = WebBrowserURLResolver.defaultHomeURL
        XCTAssertEqual(WebBrowserURLResolver.homeURL(from: nil), fallback)
        XCTAssertEqual(WebBrowserURLResolver.homeURL(from: ""), fallback)
        XCTAssertEqual(WebBrowserURLResolver.homeURL(from: "my set"), fallback)
        XCTAssertEqual(WebBrowserURLResolver.homeURL(from: "vimeo.com").absoluteString, "https://vimeo.com")
        XCTAssertEqual(WebBrowserURLResolver.homeURL(from: "https://www.twitch.tv/x").absoluteString, "https://www.twitch.tv/x")
    }

    @MainActor
    func testNewTabOpensHomePageFromSettings() {
        let defaults = UserDefaults.standard
        let key = WebBrowserURLResolver.homePageDefaultsKey
        let settings = AppSettings.shared
        let savedDefault = defaults.object(forKey: key)
        let savedSetting = settings.webBrowserHomePage
        defer {
            settings.webBrowserHomePage = savedSetting
            if let savedDefault {
                defaults.set(savedDefault, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }

        settings.webBrowserHomePage = "https://vimeo.com/home-page-test"
        let viewModel = WebBrowserViewModel(captureService: .shared)
        let tab = viewModel.openNewTab()
        XCTAssertEqual(tab.committedAddress, "https://vimeo.com/home-page-test")

        settings.webBrowserHomePage = "not a web address"
        XCTAssertEqual(viewModel.openNewTab().committedAddress, WebBrowserURLResolver.defaultHomeURL.absoluteString)
    }

    func testWebAddressResolverRejectsSearchTerms() {
        XCTAssertEqual(WebBrowserURLResolver.resolveWebAddress("vimeo.com/1")?.absoluteString, "https://vimeo.com/1")
        XCTAssertEqual(WebBrowserURLResolver.resolveWebAddress("localhost:8080")?.absoluteString, "http://localhost:8080")
        XCTAssertEqual(WebBrowserURLResolver.resolveWebAddress("http://a.tv/x")?.absoluteString, "http://a.tv/x")
        XCTAssertNil(WebBrowserURLResolver.resolveWebAddress("my set"))
        XCTAssertNil(WebBrowserURLResolver.resolveWebAddress("youtube"))
        // The address bar still searches.
        XCTAssertEqual(WebBrowserURLResolver.resolve("youtube")?.host, "www.google.com")
    }

    @MainActor
    func testMoveAndRestoreDefaultSites() throws {
        let (defaults, _) = try makeDefaults()
        let store = WebBrowserBookmarkStore(defaults: defaults)
        store.removeBookmark(store.bookmarks[0].id) // YouTube
        store.moveBookmarks(fromOffsets: IndexSet(integer: 3), toOffset: 0) // Bilibili first
        XCTAssertEqual(store.bookmarks.map(\.title), ["Bilibili", "Twitch", "Vimeo", "Shadertoy", "Niconico"])
        XCTAssertFalse(store.hasAllDefaultSites)

        store.restoreDefaultSites()
        XCTAssertEqual(store.bookmarks.map(\.title), ["Bilibili", "Twitch", "Vimeo", "Shadertoy", "Niconico", "YouTube"])
        XCTAssertTrue(store.hasAllDefaultSites)
    }

    @MainActor
    func testViewModelBookmarksCurrentPageWithReadableTitle() throws {
        let (defaults, _) = try makeDefaults()
        let store = WebBrowserBookmarkStore(defaults: defaults)
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }
        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab

        vm.handleAddressChange("about:blank", for: tab.id)
        XCTAssertNil(vm.bookmarkablePage)
        XCTAssertNil(vm.bookmarkCurrentPage(in: store))

        // Before the page reports a title, the bookmark is named after the site.
        vm.handleAddressChange("https://www.shadertoy.com/view/abc", for: tab.id)
        tab.title = "Web Browser"
        let untitled = try XCTUnwrap(vm.bookmarkCurrentPage(in: store))
        XCTAssertEqual(untitled.title, "shadertoy.com")
        store.removeBookmark(untitled.id)

        vm.handleTitleChange("Seascape", for: tab.id)
        let titled = try XCTUnwrap(vm.bookmarkCurrentPage(in: store))
        XCTAssertEqual(titled.title, "Seascape")
        XCTAssertEqual(titled.urlString, "https://www.shadertoy.com/view/abc")
        XCTAssertTrue(store.isBookmarked(tab.currentURL))
    }

    func testPlaceholderTitlesAreNotUsedAsBookmarkNames() throws {
        let url = try XCTUnwrap(URL(string: "https://www.example.com/page"))
        for title in ["", "Web Browser", "New Tab", "www.example.com", "www.example.com/page", "https://www.example.com/page"] {
            XCTAssertTrue(WebBrowserViewModel.isPlaceholderTitle(title, for: url), title)
        }
        XCTAssertFalse(WebBrowserViewModel.isPlaceholderTitle("Example Page", for: url))
    }

    func testFallbackIconURLUsesSiteRoot() {
        XCTAssertEqual(
            WebBrowserFaviconStore.fallbackIconURL(for: URL(string: "http://vimeo.com/123?x=1")!)?.absoluteString,
            "https://vimeo.com/favicon.ico"
        )
        XCTAssertNil(WebBrowserFaviconStore.fallbackIconURL(for: URL(string: "about:blank")!))
        XCTAssertEqual(WebBrowserFaviconStore.key(for: URL(string: "https://WWW.Twitch.tv/x")), "twitch.tv")
    }

    func testNormalizedIconIsSquarePNG() throws {
        let image = NSImage(size: NSSize(width: 32, height: 16), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let png = try XCTUnwrap(WebBrowserFaviconStore.normalizedPNG(from: tiff, side: 64))
        let rep = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(rep.pixelsWide, 64)
        XCTAssertEqual(rep.pixelsHigh, 64)
        XCTAssertNil(WebBrowserFaviconStore.normalizedPNG(from: Data("<html></html>".utf8), side: 64))
    }

    // MARK: - Favicon downloads (data: URLs, no network)

    private func pngDataURL(color: NSColor, padding: Int = 0) throws -> URL {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
        let png = try XCTUnwrap(WebBrowserFaviconStore.normalizedPNG(from: try XCTUnwrap(image.tiffRepresentation), side: 16))
        var payload = png
        if padding > 0 { payload.append(Data(count: padding)) }
        return try XCTUnwrap(URL(string: "data:image/png;base64," + payload.base64EncodedString()))
    }

    @MainActor
    private func waitForDownloads(_ store: WebBrowserFaviconStore) async throws {
        for _ in 0..<200 where store.hasDownloadsInFlight {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(store.hasDownloadsInFlight)
    }

    @MainActor
    func testFirstReportedIconIsKeptForTheSession() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = WebBrowserFaviconStore(directory: directory)
        let page = URL(string: "https://www.example.com/a")

        store.noteIconURL(try pngDataURL(color: .red), forPage: page)
        XCTAssertTrue(store.hasDownloadsInFlight)
        try await waitForDownloads(store)
        let first = try XCTUnwrap(store.icon(for: page))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("example.com.png").path))

        // Badges / animated icons on the same host do not trigger new downloads.
        store.noteIconURL(try pngDataURL(color: .blue), forPage: URL(string: "https://example.com/b"))
        XCTAssertFalse(store.hasDownloadsInFlight)
        XCTAssertTrue(store.icon(for: page) === first)
    }

    @MainActor
    func testListedSitesAreNotContactedForTheirIcons() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = WebBrowserFaviconStore(directory: directory)

        // A cached icon is shown, and only views of its site hear of it.
        let png = try XCTUnwrap(WebBrowserFaviconStore.normalizedPNG(
            from: try XCTUnwrap(NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
                NSColor.red.setFill(); rect.fill(); return true
            }.tiffRepresentation), side: 16
        ))
        try png.write(to: directory.appendingPathComponent("cached.example.com.png"))
        var changed: [String] = []
        let subscription = store.iconChanges.sink { changed.append($0) }
        store.loadIcon(for: URL(string: "https://cached.example.com/a"), allowsDownload: false)
        try await waitForDownloads(store)
        XCTAssertNotNil(store.icon(for: URL(string: "https://cached.example.com/b")))
        XCTAssertEqual(changed, ["cached.example.com"])
        subscription.cancel()

        // No cached icon: no `/favicon.ico` request (this address would not answer for seconds).
        let unreachable = URL(string: "https://10.255.255.1/page")
        store.loadIcon(for: unreachable, allowsDownload: false)
        try await waitForDownloads(store)
        XCTAssertNil(store.icon(for: unreachable))
        // Nor is the disk read again for it.
        store.loadIcon(for: unreachable, allowsDownload: false)
        XCTAssertFalse(store.hasDownloadsInFlight)
    }

    @MainActor
    func testAFailedReportedIconFallsBackToTheCachedOne() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cached = try XCTUnwrap(WebBrowserFaviconStore.normalizedPNG(
            from: try XCTUnwrap(NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
                NSColor.red.setFill(); rect.fill(); return true
            }.tiffRepresentation), side: 16
        ))
        try cached.write(to: directory.appendingPathComponent("example.com.png"))
        let store = WebBrowserFaviconStore(directory: directory)
        let page = URL(string: "https://example.com/a")

        // A page reports a new address before anything read the cache, and it is not an image.
        store.noteIconURL(try XCTUnwrap(URL(string: "data:text/plain;base64,AAAA")), forPage: page)
        try await waitForDownloads(store)
        XCTAssertNotNil(store.icon(for: page))
    }

    @MainActor
    func testOversizedIconIsRejected() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = WebBrowserFaviconStore(directory: directory)
        let page = URL(string: "https://big.example.com")

        store.noteIconURL(try pngDataURL(color: .green, padding: 1_200_000), forPage: page)
        try await waitForDownloads(store)
        XCTAssertNil(store.icon(for: page))
    }
}
