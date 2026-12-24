import AppKit
import XCTest

/// Tabs of the Web Browser that show an effect's page.
@MainActor
final class WebBrowserLivePageTests: XCTestCase {
    private var browser: WebBrowserViewModel!
    private var page: FXLivePage!
    private var reloads = 0

    override func setUp() async throws {
        try await super.setUp()
        browser = WebBrowserViewModel(captureService: WebBrowserCaptureService.shared)
        reloads = 0
        page = FXLivePage(reload: { [unowned self] in reloads += 1 })
        page.update { ($0.address, $0.width, $0.height) = ("https://example.com/overlay", 800, 600) }
    }

    override func tearDown() async throws {
        browser.closeOtherTabs(keeping: browser.tabs[0].id)
        browser = nil
        page = nil
        try await super.tearDown()
    }

    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }

    func testAPageHasOneTab() {
        let first = browser.selectedTab
        browser.openLivePage(page)
        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertTrue(browser.selectedTab.livePage === page)
        browser.selectTab(first.id)
        browser.openLivePage(page)
        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertTrue(browser.selectedTab.livePage === page)
    }

    /// Opening the window for an effect must not start the browser of the tab that it opens with.
    func testTheOtherTabsWaitUntilTheyAreSelected() {
        let first = browser.selectedTab
        browser.openLivePage(page)
        XCTAssertEqual(browser.dormantTabIDs, [first.id])
        browser.selectTab(first.id)
        XCTAssertEqual(browser.dormantTabIDs, [])
    }

    func testTheTabFollowsThePage() {
        browser.openLivePage(page)
        let tab = browser.selectedTab
        XCTAssertEqual(tab.title, "example.com/overlay", "until the page says its title")
        XCTAssertEqual(tab.committedAddress, "https://example.com/overlay")
        page.update { ($0.title, $0.address, $0.canGoBack, $0.isLoading) = ("Chat", "https://example.com/chat", true, true) }
        XCTAssertEqual(tab.title, "Chat")
        XCTAssertEqual(tab.currentURL?.absoluteString, "https://example.com/chat")
        XCTAssertTrue(browser.canGoBack)
        XCTAssertTrue(browser.isLoading)
        page.update { ($0.failure, $0.isLoading) = ("No network", false) }
        XCTAssertEqual(browser.navigationError, "No network")
        browser.reloadOrStop()
        XCTAssertEqual(reloads, 1)
    }

    func testTheTabGoesWithThePage() {
        let first = browser.selectedTab
        browser.openLivePage(page)
        page.update { $0.isClosed = true }
        XCTAssertEqual(browser.tabs.count, 2, "not in the middle of the edit")
        settle()
        XCTAssertEqual(browser.tabs.map(\.id), [first.id])
        XCTAssertEqual(browser.selectedTabID, first.id)
        browser.openLivePage(page)
        XCTAssertEqual(browser.tabs.count, 1, "the page is gone")
    }

    /// Nobody asked for the other tab, and its video could start to play in the middle of a show.
    func testNoOtherTabLoadsWhenThePageGoes() {
        let first = browser.selectedTab
        browser.openLivePage(page)
        page.update { $0.isClosed = true }
        settle()
        XCTAssertEqual(browser.selectedTabID, first.id)
        XCTAssertTrue(browser.isPageLoadDeferred)
        browser.startDeferredPageLoad()
        XCTAssertTrue(browser.isPageLoadDeferred, "a key may be meant for a deck, and a click for another tab")
        browser.askForPage()
        XCTAssertFalse(browser.isPageLoadDeferred)
        browser.deferPageLoad()
        browser.startDeferredPageLoad()
        XCTAssertFalse(browser.isPageLoadDeferred, "a window restored at launch loads once it is used")
    }

    /// The natural way to be done with the page must not start a video either.
    func testNoOtherTabLoadsWhenItsTabIsClosed() {
        let first = browser.selectedTab
        browser.openLivePage(page)
        XCTAssertTrue(browser.closeTab(browser.selectedTabID))
        XCTAssertEqual(browser.selectedTabID, first.id)
        browser.startDeferredPageLoad()
        XCTAssertTrue(browser.isPageLoadDeferred)
        browser.reloadOrStop()
        XCTAssertFalse(browser.isPageLoadDeferred, "asked for")
        XCTAssertEqual(browser.dormantTabIDs, [])
    }

    func testAnAddressLoadsWithoutAClick() {
        browser.openLivePage(page)
        browser.closeTab(browser.selectedTabID)
        browser.load(url: URL(string: "https://example.com/typed")!)
        XCTAssertFalse(browser.isPageLoadDeferred)
        XCTAssertEqual(browser.selectedTab.committedAddress, "https://example.com/typed")
        XCTAssertEqual(browser.dormantTabIDs, [])
    }

    func testANewTabLoadsAndTheOneThatWaitedStillWaits() {
        let first = browser.selectedTab
        browser.openLivePage(page)
        browser.closeTab(browser.selectedTabID)
        // The window hears of the click before the button does.
        browser.startDeferredPageLoad()
        let new = browser.openNewTab()
        XCTAssertFalse(browser.isPageLoadDeferred)
        XCTAssertEqual(browser.selectedTabID, new.id)
        XCTAssertEqual(browser.dormantTabIDs, [first.id])
    }

    func testAnotherTabLoadsAndTheOneThatWaitedStillWaits() {
        let first = browser.selectedTab
        let other = browser.openNewTab(url: URL(string: "https://example.com/other")!, select: false)
        browser.openLivePage(page)
        browser.closeTab(browser.selectedTabID)
        XCTAssertEqual(browser.selectedTabID, other.id)
        browser.reloadTab(first.id)
        XCTAssertFalse(browser.isPageLoadDeferred)
        XCTAssertEqual(browser.selectedTabID, first.id, "the selected tab always loads")
        XCTAssertEqual(browser.dormantTabIDs, [other.id], "only the one that was asked for loads")
        browser.selectTab(other.id)
        XCTAssertFalse(browser.dormantTabIDs.contains(other.id))
    }

    /// As with the first click in a window restored at launch, which has ended the wait already.
    func testATabThatWasNeverLoadedDoesNotLoadBehindAnother() {
        let first = browser.selectedTab
        let other = browser.openNewTab(url: URL(string: "https://example.com/other")!, select: false)
        browser.deferPageLoad()
        browser.startDeferredPageLoad()
        browser.selectTab(other.id)
        XCTAssertEqual(browser.dormantTabIDs, [first.id])
    }

    func testATabThatIsLoadedComesInItsPlace() {
        let first = browser.selectedTab, other = FXLivePage()
        browser.openLivePage(other)
        let loaded = browser.selectedTab
        browser.openNewTab(url: URL(string: "https://example.com/waits")!, select: false)
        browser.openLivePage(page)
        page.update { $0.isClosed = true }
        settle()
        XCTAssertEqual(browser.selectedTabID, loaded.id)
        XCTAssertFalse(browser.isPageLoadDeferred)
        XCTAssertTrue(browser.dormantTabIDs.contains(first.id))
        XCTAssertEqual(browser.dormantTabIDs.count, 2)
    }

    func testTheWindowGoesWithItsLastTab() {
        var closes = 0
        browser.onLastTabClosed = { closes += 1 }
        browser.openLivePage(page)
        browser.closeTab(browser.tabs[0].id)
        page.update { $0.isClosed = true }
        settle()
        XCTAssertEqual(closes, 1)
    }

    func testClosingTheTabLeavesThePage() {
        browser.openLivePage(page)
        XCTAssertTrue(browser.closeTab(browser.selectedTabID))
        XCTAssertFalse(page.state.isClosed)
        page.update { $0.title = "Still there" }
        browser.openLivePage(page)
        XCTAssertEqual(browser.selectedTab.title, "Still there")
    }

    func testTheTabIsNotSaved() {
        browser.selectedTab.load(url: URL(string: "https://example.com/mine")!)
        browser.selectedTab.currentURL = URL(string: "https://example.com/mine")
        browser.openLivePage(page)
        XCTAssertEqual(browser.savedSession.tabs.map(\.url), ["https://example.com/mine"])
        XCTAssertEqual(browser.savedSession.selectedIndex, 0)
        browser.resetSessionState()
        XCTAssertEqual(browser.tabs.count, 1)
        XCTAssertEqual(browser.selectedTab.committedAddress, "https://example.com/mine", "the next window opens with it")
    }

    func testAnAddressAndANewWindowOpenInTabsOfTheirOwn() {
        browser.openLivePage(page)
        browser.load(url: URL(string: "https://example.com/bookmark")!)
        XCTAssertEqual(browser.tabs.count, 3)
        XCTAssertNil(browser.selectedTab.livePage)
        XCTAssertEqual(page.state.address, "https://example.com/overlay")
        page.openAddress("https://example.com/sign-in")
        settle()
        XCTAssertEqual(browser.tabs.count, 4)
        XCTAssertEqual(browser.selectedTab.committedAddress, "https://example.com/sign-in")
    }

    func testItIsNeitherADeckSourceNorCopied() {
        browser.openLivePage(page)
        let tab = browser.selectedTab
        XCTAssertNil(browser.duplicateTab(tab.id))
        browser.toggleDeckRouting(1)
        XCTAssertTrue(browser.deckTabAssignments.isEmpty)
    }
}
