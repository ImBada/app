import XCTest

/// Records what the recorder asks of the history store; ids count up from 1.
@MainActor
private final class FakeHistoryRecording: WebBrowserHistoryRecording {
    struct Recorded: Equatable {
        let id: Int64
        let url: String
        let title: String?
        let transition: WebBrowserHistoryTransition
        let fromVisitID: Int64?
    }

    private(set) var visits: [Recorded] = []
    private(set) var titles: [(visitID: Int64, title: String)] = []
    private(set) var removed: [Int64] = []
    private var nextID: Int64 = 1

    var urls: [String] { visits.map(\.url) }
    var transitions: [WebBrowserHistoryTransition] { visits.map(\.transition) }

    func recordVisit(_ visit: WebBrowserHistoryVisit) -> Int64? {
        guard WebBrowserHistory.isRecordable(visit.url) else { return nil }
        let id = nextID
        nextID += 1
        visits.append(Recorded(
            id: id,
            url: visit.url.absoluteString,
            title: visit.title,
            transition: visit.transition,
            fromVisitID: visit.fromVisitID
        ))
        return id
    }

    func updateTitle(_ title: String, forVisit visitID: Int64) {
        titles.append((visitID, title))
    }

    func removeVisit(_ visitID: Int64) {
        removed.append(visitID)
    }
}

@MainActor
final class WebBrowserHistoryRecorderTests: XCTestCase {
    private func url(_ string: String) -> URL { URL(string: string)! }

    private func makeRecorder(
        _ opening: WebBrowserHistoryTabRecorder.Opening = .user
    ) -> (WebBrowserHistoryTabRecorder, FakeHistoryRecording) {
        let store = FakeHistoryRecording()
        return (WebBrowserHistoryTabRecorder(recording: store, opening: opening), store)
    }

    /// One committed document load as CEF reports it: loading starts, the address commits with the
    /// load's transition, loading ends.
    private func load(
        _ recorder: WebBrowserHistoryTabRecorder,
        _ address: String,
        _ transition: WebBrowserHistoryTransition = .link
    ) {
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url(address), documentLoad: transition)
        recorder.loadingStateChanged(isLoading: false)
    }

    // MARK: - CEF transition types

    func testCEFTransitionSources() {
        typealias T = WebBrowserHistoryTransition
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionLink), .link)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionFormSubmit), .link)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionExplicit), .typed)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionAutoBookmark), .typed)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionGenerated), .typed)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionAutoToplevel), .typed)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionKeyword), .typed)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionKeywordGenerated), .typed)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionReload), .reload)
        // Subframe sources never reach main-frame history; anything unknown counts as a link.
        XCTAssertEqual(T(cefTransitionType: 3), .link)
        XCTAssertEqual(T(cefTransitionType: 0x7F), .link)
    }

    func testCEFTransitionQualifiers() {
        typealias T = WebBrowserHistoryTransition
        // CefFrame::LoadURL and CreateBrowser: TT_EXPLICIT | TT_DIRECT_LOAD_FLAG.
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionExplicit | VJDeckCEFTransitionDirectLoadFlag), .typed)
        // Back/forward keeps the original load's source and wins over everything else.
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionLink | VJDeckCEFTransitionForwardBackFlag), .backForward)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionExplicit | VJDeckCEFTransitionForwardBackFlag), .backForward)
        XCTAssertEqual(
            T(cefTransitionType: VJDeckCEFTransitionLink | VJDeckCEFTransitionForwardBackFlag
                | VJDeckCEFTransitionClientRedirectFlag),
            .backForward
        )
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionReload | VJDeckCEFTransitionServerRedirectFlag), .reload)
        // Script and meta-refresh redirects.
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionLink | VJDeckCEFTransitionClientRedirectFlag), .redirect)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionExplicit | VJDeckCEFTransitionClientRedirectFlag), .redirect)
        // A server redirect's end stands for the navigation itself (http → https of a typed address).
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionExplicit | VJDeckCEFTransitionServerRedirectFlag), .typed)
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionLink | VJDeckCEFTransitionServerRedirectFlag), .link)
        // Chain flags (TT_CHAIN_START_FLAG, TT_CHAIN_END_FLAG) do not change the type.
        XCTAssertEqual(T(cefTransitionType: VJDeckCEFTransitionLink | 0x10000000 | 0x20000000), .link)
    }

    // MARK: - Recording

    func testFullLoadGetsItsTransition() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://example.com/a", .typed)
        load(recorder, "https://example.com/b", .link)
        XCTAssertEqual(store.urls, ["https://example.com/a", "https://example.com/b"])
        XCTAssertEqual(store.transitions, [.typed, .link])
    }

    func testPushStateIsSPAVisit() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://www.youtube.com/watch?v=AAA", .typed)
        recorder.addressChanged(to: url("https://www.youtube.com/watch?v=BBB"), documentLoad: nil)
        XCTAssertEqual(store.urls, ["https://www.youtube.com/watch?v=AAA", "https://www.youtube.com/watch?v=BBB"])
        XCTAssertEqual(store.transitions, [.typed, .spa])
    }

    func testBackAndForwardWithinASinglePageSiteAreBackForwardVisits() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://www.youtube.com/watch?v=AAA", .typed)
        recorder.addressChanged(to: url("https://www.youtube.com/watch?v=BBB"), documentLoad: nil)
        recorder.addressChanged(to: url("https://www.youtube.com/watch?v=AAA"), documentLoad: nil, historyMove: true)
        recorder.addressChanged(to: url("https://www.youtube.com/watch?v=BBB"), documentLoad: nil, historyMove: true)
        XCTAssertEqual(store.transitions, [.typed, .spa, .backForward, .backForward])
    }

    func testFragmentOnlyChangeIsNotAVisit() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://example.com/page#top", .link)
        recorder.addressChanged(to: url("https://example.com/page#comments"), documentLoad: nil)
        recorder.addressChanged(to: url("https://example.com/page"), documentLoad: nil)
        XCTAssertEqual(store.urls, ["https://example.com/page"], "recorded without its fragment")
    }

    func testSamePageWithinOneLoadIsOneVisit() {
        let (recorder, store) = makeRecorder()
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(
            to: url("https://www.nicovideo.jp/watch/sm47119286?rf=nvpc&ra=related_content"),
            documentLoad: .link
        )
        // Niconico's replaceState dropping its tracking parameters.
        recorder.addressChanged(to: url("https://www.nicovideo.jp/watch/sm47119286"), documentLoad: nil)
        // A trailing slash keeps the match key.
        recorder.addressChanged(to: url("https://www.nicovideo.jp/watch/sm47119286/"), documentLoad: nil)
        // A meta refresh back to the same page.
        recorder.addressChanged(to: url("https://www.nicovideo.jp/watch/sm47119286"), documentLoad: .redirect)
        recorder.loadingStateChanged(isLoading: false)
        XCTAssertEqual(store.visits.count, 1)
        XCTAssertEqual(store.transitions, [.link])
    }

    func testBackToAnEntryDifferingOnlyInATrackingParameterIsAVisit() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://www.nicovideo.jp/watch/sm47119286", .typed)
        recorder.addressChanged(to: url("https://www.nicovideo.jp/watch/sm47119286?rf=nvpc"), documentLoad: nil)
        recorder.addressChanged(to: url("https://www.nicovideo.jp/watch/sm47119286"), documentLoad: nil, historyMove: true)
        XCTAssertEqual(store.transitions, [.typed, .spa, .backForward])
    }

    func testSPABackDoesNotGiveTheDestinationTheTitleOfThePageLeft() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://www.youtube.com/watch?v=AAA", .typed)
        recorder.titleChanged("Video A")
        recorder.addressChanged(to: url("https://www.youtube.com/watch?v=BBB"), documentLoad: nil)
        recorder.titleChanged("Video B")
        recorder.addressChanged(to: url("https://www.youtube.com/watch?v=AAA"), documentLoad: nil, historyMove: true)
        XCTAssertEqual(store.transitions, [.typed, .spa, .backForward])
        XCTAssertEqual(store.visits.last?.title, nil, "the tab still shows Video B")
    }

    func testRedirectToTheSamePageAddsNoVisitAndKeepsTheEarlierOne() {
        let (recorder, store) = makeRecorder()
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://example.com/page"), documentLoad: .typed)
        recorder.addressChanged(to: url("https://example.com/page/"), documentLoad: .redirect)
        // The redirected document fails after commit: the typed visit was a page that loaded.
        recorder.loadFailed(url: url("https://example.com/page/"), afterCommit: true)
        recorder.loadingStateChanged(isLoading: false)
        XCTAssertEqual(store.transitions, [.typed])
        XCTAssertTrue(store.removed.isEmpty)
    }

    func testRestoredPagesRedirectToItselfIsNotAVisit() {
        let (recorder, store) = makeRecorder(.restore)
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://example.com/page"), documentLoad: .typed)
        recorder.addressChanged(to: url("https://example.com/page/"), documentLoad: .redirect)
        recorder.loadingStateChanged(isLoading: false)
        XCTAssertTrue(store.visits.isEmpty)
    }

    func testClientRedirectToAnotherPageIsARedirectVisit() {
        let (recorder, store) = makeRecorder()
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://short.example/x"), documentLoad: .link)
        recorder.addressChanged(to: url("https://example.com/article"), documentLoad: .redirect)
        recorder.loadingStateChanged(isLoading: false)
        XCTAssertEqual(store.transitions, [.link, .redirect])
        XCTAssertEqual(store.visits[1].fromVisitID, store.visits[0].id)
    }

    func testLateTitleNamesTheCurrentVisit() {
        let (recorder, store) = makeRecorder()
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://www.youtube.com/watch?v=AAA"), documentLoad: .typed)
        // Chromium shows the address until the page has a title.
        recorder.titleChanged("https://www.youtube.com/watch?v=AAA")
        recorder.titleChanged("  First video - YouTube ")
        recorder.loadingStateChanged(isLoading: false)
        recorder.titleChanged("First video - YouTube") // repeated when loading stops
        recorder.addressChanged(to: url("https://www.youtube.com/watch?v=BBB"), documentLoad: nil)
        recorder.titleChanged("Second video - YouTube")

        XCTAssertEqual(store.titles.map(\.visitID), [1, 2])
        XCTAssertEqual(store.titles.map(\.title), ["First video - YouTube", "Second video - YouTube"])
    }

    func testFromVisitIDChainsTheTabsVisits() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://example.com/a", .typed)
        load(recorder, "https://example.com/b", .link)
        recorder.addressChanged(to: url("https://example.com/c"), documentLoad: nil)
        load(recorder, "https://example.com/b", .backForward)
        XCTAssertEqual(store.visits.map(\.fromVisitID), [nil, 1, 2, 3])
    }

    func testLoadFailingAfterCommitRemovesItsVisit() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://example.com/a", .typed)
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://example.com/broken"), documentLoad: .link)
        recorder.titleChanged("Broken")
        recorder.loadFailed(url: url("https://example.com/broken"), afterCommit: true)
        recorder.titleChanged("Error page")
        recorder.loadingStateChanged(isLoading: false)

        XCTAssertEqual(store.removed, [2])
        XCTAssertEqual(store.titles.map(\.title), ["Broken"], "a later title does not name the failed page")
        load(recorder, "https://example.com/next", .link)
        XCTAssertEqual(store.visits.last?.fromVisitID, 1, "the chain skips the removed visit")
    }

    func testRetryFailingBeforeCommitKeepsTheShownPagesVisit() {
        let (recorder, store) = makeRecorder()
        // The main frame finished but a subframe keeps the tab loading.
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://example.com/a"), documentLoad: .typed)
        recorder.loadFailed(url: url("https://example.com/a"), afterCommit: false)
        recorder.loadingStateChanged(isLoading: false)
        XCTAssertTrue(store.removed.isEmpty)
    }

    func testErrorPageTitleDoesNotRenameTheShownPage() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://example.com/a", .typed)
        recorder.titleChanged("Page A")
        recorder.loadFailed(url: url("https://unreachable.example/"), afterCommit: false)
        recorder.titleChanged("unreachable.example")
        XCTAssertEqual(store.titles.map(\.title), ["Page A"])
        // Nor does it start the next single-page visit.
        recorder.addressChanged(to: url("https://example.com/b"), documentLoad: nil)
        XCTAssertNil(store.visits.last?.title)
    }

    func testNewDocumentDoesNotInheritThePreviousTitle() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://example.com/a", .typed)
        recorder.titleChanged("Page A")
        load(recorder, "https://other.example/app", .link)
        recorder.addressChanged(to: url("https://other.example/app/route"), documentLoad: nil)
        XCTAssertEqual(store.visits.map(\.title), [nil, nil, nil])
    }

    func testSameDocumentHistoryMoveNeedsAnEntryChange() {
        let back = VJDeckCEFTransitionLink | VJDeckCEFTransitionForwardBackFlag
        XCTAssertEqual(VJDeckCEFSameDocumentTransition(back, 1, 2), back, "Back moved to another entry")
        XCTAssertEqual(
            VJDeckCEFSameDocumentTransition(back, 1, 1), VJDeckCEFTransitionLink,
            "replaceState on an entry reached by Back is not a history move"
        )
    }

    func testFailureOfAnotherLoadKeepsTheVisit() {
        let (recorder, store) = makeRecorder()
        // A link that fails before commit while the page still loads: no address change for it.
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://example.com/a"), documentLoad: .typed)
        recorder.loadFailed(url: url("https://unreachable.example/"), afterCommit: false)
        recorder.loadingStateChanged(isLoading: false)
        // A reload of a page that loaded earlier, failing before commit (offline).
        recorder.loadingStateChanged(isLoading: true)
        recorder.loadFailed(url: url("https://example.com/a"), afterCommit: false)
        recorder.loadingStateChanged(isLoading: false)
        recorder.loadFailed(url: nil, afterCommit: true)

        XCTAssertEqual(store.visits.count, 1)
        XCTAssertTrue(store.removed.isEmpty)
    }

    func testUnrecordableAddressesAreSkipped() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://example.com/a", .typed)
        load(recorder, "about:blank", .link)
        recorder.titleChanged("Blank")
        recorder.addressChanged(to: url("data:text/html,hello"), documentLoad: .link)
        recorder.addressChanged(to: url("blob:https://example.com/123"), documentLoad: nil)
        load(recorder, "https://example.com/b", .link)

        XCTAssertEqual(store.urls, ["https://example.com/a", "https://example.com/b"])
        XCTAssertTrue(store.titles.isEmpty, "the blank page's title does not rename the previous page")
        XCTAssertEqual(store.visits.last?.fromVisitID, 1)
    }

    func testBackForwardAndReloadAreRecorded() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://example.com/a", .typed)
        load(recorder, "https://example.com/b", .link)
        load(recorder, "https://example.com/a", .backForward)
        load(recorder, "https://example.com/a", .reload)
        XCTAssertEqual(store.transitions, [.typed, .link, .backForward, .reload])
    }

    func testPageOpenedTabRecordsItsFirstLoadAsLink() {
        let (recorder, store) = makeRecorder(.page)
        load(recorder, "https://example.com/popup", .typed)
        load(recorder, "https://example.com/next", .typed)
        XCTAssertEqual(store.transitions, [.link, .typed])
    }

    // MARK: - Restored tabs

    func testRestoredTabsFirstPageIsNotAVisit() {
        let (recorder, store) = makeRecorder(.restore)
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://example.com/a"), documentLoad: .typed)
        recorder.titleChanged("Restored")
        recorder.loadingStateChanged(isLoading: false)
        XCTAssertTrue(store.visits.isEmpty)
        XCTAssertTrue(store.titles.isEmpty)

        recorder.addressChanged(to: url("https://example.com/next"), documentLoad: nil)
        XCTAssertEqual(store.transitions, [.spa])
        XCTAssertEqual(store.visits.first?.title, "Restored", "an SPA visit starts with the tab's title")
        XCTAssertEqual(store.visits.first?.fromVisitID, nil)
    }

    func testWhatFollowsTheRestoredDocumentIsRecordedWhileItLoads() {
        let (recorder, store) = makeRecorder(.restore)
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://search.example/?q=cats"), documentLoad: .typed)
        // A new search on the restored results page changes only the query.
        recorder.addressChanged(to: url("https://search.example/?q=dogs"), documentLoad: nil)
        // The page's own client redirect.
        recorder.addressChanged(to: url("https://search.example/results"), documentLoad: .redirect)
        recorder.loadingStateChanged(isLoading: false)
        XCTAssertEqual(store.urls, ["https://search.example/?q=dogs", "https://search.example/results"])
        XCTAssertEqual(store.transitions, [.spa, .redirect])
        XCTAssertEqual(store.visits.last?.fromVisitID, 1)
    }

    func testSPAVisitStartsWithTheTabsTitle() {
        let (recorder, store) = makeRecorder()
        load(recorder, "https://app.example/one", .typed)
        recorder.titleChanged("Example App")
        recorder.addressChanged(to: url("https://app.example/two"), documentLoad: nil)
        recorder.titleChanged("Example App")
        load(recorder, "https://example.com/doc", .link)
        XCTAssertEqual(store.visits.map(\.title), [nil, "Example App", nil])
        XCTAssertEqual(store.titles.map(\.title), ["Example App"], "the same title again is not another write")
    }

    func testLinkWhileRestoredPageLoadsIsRecorded() {
        let (recorder, store) = makeRecorder(.restore)
        recorder.loadingStateChanged(isLoading: true)
        recorder.addressChanged(to: url("https://example.com/a"), documentLoad: .typed)
        recorder.addressChanged(to: url("https://example.com/b"), documentLoad: .link)
        recorder.loadingStateChanged(isLoading: false)
        XCTAssertEqual(store.urls, ["https://example.com/b"])
    }

    func testRestoredLoadThatFailsDoesNotSwallowTheNextPage() {
        let (recorder, store) = makeRecorder(.restore)
        recorder.loadingStateChanged(isLoading: true)
        recorder.loadFailed(url: url("https://offline.example/"), afterCommit: false)
        recorder.loadingStateChanged(isLoading: false)
        load(recorder, "https://example.com/a", .typed)
        XCTAssertEqual(store.urls, ["https://example.com/a"])
    }

    func testTypingInARestoredTabIsRecorded() {
        let (recorder, store) = makeRecorder(.restore)
        recorder.userStartedNavigation()
        load(recorder, "https://example.com/typed", .typed)
        XCTAssertEqual(store.transitions, [.typed])
    }

    // MARK: - View model wiring

    func testFirstTabOnTheHomepageIsAVisitButARememberedAddressIsNot() {
        XCTAssertEqual(WebBrowserViewModel.firstTabOpening(savedLastURL: nil), .user)
        XCTAssertEqual(WebBrowserViewModel.firstTabOpening(savedLastURL: ""), .user)
        XCTAssertEqual(WebBrowserViewModel.firstTabOpening(savedLastURL: "https://example.com/"), .restore)
    }

    func testViewModelRecordsTabsAndSkipsTheRestoredFirstPage() {
        let store = FakeHistoryRecording()
        let vm = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, historyRecorder: store)
        let first = vm.selectedTab
        let explicitLoad = WebBrowserHistoryTransition(
            cefTransitionType: VJDeckCEFTransitionExplicit | VJDeckCEFTransitionDirectLoadFlag
        )

        // The window's first tab reopens the last address.
        vm.handleLoadingStateChange(isLoading: true, canGoBack: false, canGoForward: false, for: first.id)
        vm.handleAddressChange("https://example.com/last", documentLoad: explicitLoad, for: first.id)
        vm.handleLoadingStateChange(isLoading: false, canGoBack: false, canGoForward: false, for: first.id)
        XCTAssertTrue(store.visits.isEmpty)

        // Typed in the address bar.
        vm.load(url: url("https://example.com/typed"))
        vm.handleLoadingStateChange(isLoading: true, canGoBack: true, canGoForward: false, for: first.id)
        vm.handleAddressChange("https://example.com/typed", documentLoad: explicitLoad, for: first.id)
        vm.handleTitleChange("Typed page", for: first.id)
        vm.handleLoadingStateChange(isLoading: false, canGoBack: true, canGoForward: false, for: first.id)

        // A new tab, and a page's popup.
        let opened = vm.openNewTab(url: url("https://example.com/new"))
        vm.handleAddressChange("https://example.com/new", documentLoad: explicitLoad, for: opened.id)
        let popup = vm.openNewTab(url: url("https://example.com/popup"), openedByPage: true)
        vm.handleAddressChange("https://example.com/popup", documentLoad: explicitLoad, for: popup.id)

        // A load that fails after commit.
        vm.handleLoadingStateChange(isLoading: true, canGoBack: true, canGoForward: false, for: popup.id)
        vm.handleAddressChange("https://example.com/broken", documentLoad: .link, for: popup.id)
        vm.handleNavigationFailureMessage("ERR_CONNECTION_RESET", failedURL: "https://example.com/broken", afterCommit: true, for: popup.id)

        XCTAssertEqual(store.urls, [
            "https://example.com/typed", "https://example.com/new", "https://example.com/popup",
            "https://example.com/broken",
        ])
        XCTAssertEqual(store.transitions, [.typed, .typed, .link, .link])
        XCTAssertEqual(store.visits.map(\.fromVisitID), [nil, nil, nil, 3])
        XCTAssertEqual(store.titles.map(\.title), ["Typed page"])
        XCTAssertEqual(store.removed, [4])
    }

    func testDuplicatedTabIsNotAVisit() throws {
        let store = FakeHistoryRecording()
        let vm = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared, historyRecorder: store)
        let explicitLoad = WebBrowserHistoryTransition(
            cefTransitionType: VJDeckCEFTransitionExplicit | VJDeckCEFTransitionDirectLoadFlag
        )
        let opened = vm.openNewTab(url: url("https://example.com/page"))
        vm.handleAddressChange("https://example.com/page", documentLoad: explicitLoad, for: opened.id)
        let copy = try XCTUnwrap(vm.duplicateTab(opened.id))
        vm.handleLoadingStateChange(isLoading: true, canGoBack: false, canGoForward: false, for: copy.id)
        vm.handleAddressChange("https://example.com/page", documentLoad: explicitLoad, for: copy.id)
        vm.handleLoadingStateChange(isLoading: false, canGoBack: false, canGoForward: false, for: copy.id)
        vm.handleLoadingStateChange(isLoading: true, canGoBack: true, canGoForward: false, for: copy.id)
        vm.handleAddressChange("https://example.com/next", documentLoad: .link, for: copy.id)
        XCTAssertEqual(store.urls, ["https://example.com/page", "https://example.com/next"])
    }

    func testViewModelWithoutRecorderRecordsNothing() {
        let vm = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared)
        XCTAssertNil(vm.selectedTab.visitRecorder)
        XCTAssertNil(vm.openNewTab(url: url("https://example.com")).visitRecorder)
    }
}
