import Combine
import XCTest

@MainActor
final class WebBrowserHistoryListModelTests: XCTestCase {
    private let day: TimeInterval = 24 * 60 * 60

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    /// A whole-second "now". The store keeps 90 days back from the real clock, so tests use it.
    private let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

    private func makeModel(
        _ store: WebBrowserHistoryStore,
        reloadDelay: DispatchQueue.SchedulerTimeType.Stride = .seconds(60)
    ) -> WebBrowserHistoryListModel {
        let now = now
        return WebBrowserHistoryListModel(store: store, calendar: utc, now: { now }, reloadDelay: reloadDelay)
    }

    @discardableResult
    private func record(_ store: WebBrowserHistoryStore, _ address: String, daysAgo: Double, title: String? = nil) -> Int64? {
        store.recordVisit(WebBrowserHistoryVisit(
            url: URL(string: address)!, title: title, time: now.addingTimeInterval(-daysAgo * day), transition: .typed
        ))
    }

    private func load(_ model: WebBrowserHistoryListModel) async {
        model.reload()
        await model.waitForLoad()
    }

    private func titles(_ model: WebBrowserHistoryListModel) -> [String] {
        model.days.flatMap(\.entries).map(\.title)
    }

    func testReadsRecentDaysFirstAndOlderDaysOnRequest() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Today")
        record(store, "https://vimeo.com/2", daysAgo: 3, title: "Recent")
        record(store, "https://vimeo.com/3", daysAgo: 20, title: "Older")
        let model = makeModel(store)

        XCTAssertFalse(model.hasLoaded)
        await load(model)
        XCTAssertTrue(model.hasLoaded)
        XCTAssertEqual(titles(model), ["Today", "Recent"])
        XCTAssertTrue(model.canLoadOlder)

        model.loadOlder()
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["Today", "Recent", "Older"])

        // Further back until the kept 90 days are covered.
        while model.canLoadOlder {
            model.loadOlder()
            await model.waitForLoad()
        }
        XCTAssertGreaterThanOrEqual(model.dayCount, WebBrowserHistoryStore.defaultRetentionDays)
        XCTAssertEqual(titles(model), ["Today", "Recent", "Older"])
    }

    func testKeepsReadingFurtherBackWhileTheEndOfTheListIsInView() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Today")
        record(store, "https://vimeo.com/2", daysAgo: 80, title: "Old")
        let model = makeModel(store)
        await load(model)
        XCTAssertEqual(titles(model), ["Today"])

        model.isEndVisible = true
        // Each read that ends asks for the next one on the main queue.
        for _ in 0..<200 where model.canLoadOlder || model.isLoading {
            await model.waitForLoad()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.canLoadOlder)
        XCTAssertEqual(titles(model), ["Today", "Old"])
    }

    func testAnEmptyListWaitsForTheLastStepBackBeforeSayingNoHistory() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 80, title: "Old")
        let model = makeModel(store)
        await load(model)
        XCTAssertTrue(model.days.isEmpty)

        while model.canLoadOlder {
            model.loadOlder()
            // Each step is awaited, also the last one, after which no older days remain.
            XCTAssertTrue(model.isAwaitingResults)
            await model.waitForLoad()
        }
        XCTAssertFalse(model.isAwaitingResults)
        XCTAssertEqual(titles(model), ["Old"])
    }

    func testSearchCoversAllKeptHistory() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Live Set")
        record(store, "https://www.youtube.com/watch?v=rare", daysAgo: 40, title: "Concert")
        let model = makeModel(store)
        await load(model)
        XCTAssertEqual(titles(model), ["Live Set"])

        model.query = "  RARE "
        XCTAssertTrue(model.isSearching)
        XCTAssertFalse(model.canLoadOlder)
        await load(model)
        XCTAssertEqual(titles(model), ["Concert"])

        model.query = ""
        await load(model)
        XCTAssertEqual(titles(model), ["Live Set"])
    }

    func testRereadsAfterStoreChangesAndKeystrokesSettle() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        let model = makeModel(store, reloadDelay: .milliseconds(20))
        await load(model)
        XCTAssertTrue(model.days.isEmpty)

        let arrived = expectation(description: "visits reread")
        let subscription = model.$days
            .first { $0.flatMap(\.entries).count == 2 }
            .sink { _ in arrived.fulfill() }
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "One")
        record(store, "https://vimeo.com/2", daysAgo: 0, title: "Two")
        await fulfillment(of: [arrived], timeout: 5)
        subscription.cancel()

        let filtered = expectation(description: "search reread")
        let searchSubscription = model.$days
            .first { $0.flatMap(\.entries).map(\.title) == ["Two"] }
            .sink { _ in filtered.fulfill() }
        model.query = "T"
        model.query = "Tw"
        model.query = "Two"
        await fulfillment(of: [filtered], timeout: 5)
        searchSubscription.cancel()
    }

    func testARereadThatChangesNothingDoesNotRedrawTheList() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Live Set")
        let model = makeModel(store)
        model.query = "live"
        await load(model)
        XCTAssertEqual(titles(model), ["Live Set"])

        var changes = 0
        let subscription = model.objectWillChange.sink { changes += 1 }
        // A visit outside the search, then the reread it brings.
        record(store, "https://youtube.com/watch?v=x", daysAgo: 0, title: "Other")
        await load(model)
        XCTAssertEqual(titles(model), ["Live Set"])
        XCTAssertEqual(changes, 0)
        subscription.cancel()

        // The store compares on its queue and returns nothing for an unchanged list.
        let unchanged = await store.historyDays(matching: "live", calendar: utc, unlessEqualTo: model.days)
        XCTAssertNil(unchanged)
        let changed = await store.historyDays(matching: "live", calendar: utc, unlessEqualTo: [])
        XCTAssertEqual(changed?.flatMap(\.entries).map(\.title), ["Live Set"])
    }

    func testDeletesEntriesSitesAndRanges() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Vimeo")
        record(store, "https://www.youtube.com/watch?v=a", daysAgo: 0, title: "Tube A")
        record(store, "https://youtube.com/watch?v=b", daysAgo: 2, title: "Tube B")
        record(store, "https://bandcamp.com/x", daysAgo: 2, title: "Band")
        record(store, "https://soundcloud.com/y", daysAgo: 3, title: "Cloud")
        let model = makeModel(store)
        await load(model)
        XCTAssertEqual(titles(model), ["Tube A", "Vimeo", "Band", "Tube B", "Cloud"])

        let vimeo = model.days[0].entries[1]
        model.delete(vimeo)
        // Gone from the list at once, and from history.
        XCTAssertEqual(titles(model), ["Tube A", "Band", "Tube B", "Cloud"])
        await store.flush()
        await load(model)
        XCTAssertEqual(titles(model), ["Tube A", "Band", "Tube B", "Cloud"])

        // `www.` does not make another site.
        model.deleteSite(of: model.days[0].entries[0])
        XCTAssertEqual(titles(model), ["Band", "Cloud"])
        await store.flush()
        await load(model)
        XCTAssertEqual(titles(model), ["Band", "Cloud"])

        record(store, "https://vimeo.com/today", daysAgo: 0, title: "Today")
        await load(model)
        model.clear(.today)
        XCTAssertEqual(titles(model), ["Band", "Cloud"])
        await store.flush()
        await load(model)
        XCTAssertEqual(titles(model), ["Band", "Cloud"])

        model.clear(.all)
        XCTAssertTrue(model.days.isEmpty)
        await store.flush()
        await load(model)
        XCTAssertTrue(model.days.isEmpty)
    }

    func testARowDeletedWhileAReadIsRunningStaysGone() async {
        let queue = DispatchQueue(label: "history-list-test")
        let store = WebBrowserHistoryStore(fileURL: nil, queue: queue)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Keep")
        record(store, "https://vimeo.com/2", daysAgo: 0, title: "Delete")
        let model = makeModel(store)
        await load(model)
        XCTAssertEqual(titles(model), ["Delete", "Keep"])

        // A read queued before the deletion returns the row that is being deleted.
        queue.suspend()
        model.reload()
        model.delete(model.days[0].entries[0])
        XCTAssertEqual(titles(model), ["Keep"])
        queue.resume()
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["Keep"])
        // The deletion reads the list again itself, without waiting for the debounced change
        // notice (a minute here).
        await store.flush()
        for _ in 0..<200 where model.isLoading {
            await model.waitForLoad()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(titles(model), ["Keep"])
    }

    func testResultsForAnEarlierSearchAreNotShown() async {
        let queue = DispatchQueue(label: "history-list-test")
        let store = WebBrowserHistoryStore(fileURL: nil, queue: queue)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Live Set")
        record(store, "https://vimeo.com/2", daysAgo: 0, title: "Concert")
        let model = makeModel(store)
        await load(model)

        queue.suspend()
        model.query = "live"
        model.reload()
        // Typed on while "live" is still being read.
        model.query = "concert"
        XCTAssertTrue(model.isLoading)
        XCTAssertTrue(model.isAwaitingResults)
        queue.resume()
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["Concert", "Live Set"])
        XCTAssertTrue(model.isLoading)
        XCTAssertTrue(model.isAwaitingResults)

        await load(model)
        XCTAssertEqual(titles(model), ["Concert"])
        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.isAwaitingResults)
    }

    func testNamesDaysRelativeToToday() throws {
        var calendar = utc
        calendar.locale = Locale(identifier: "en_US")
        // Tuesday, December 8, 2026, 12:00 UTC.
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12)))
        let model = WebBrowserHistoryListModel(
            store: WebBrowserHistoryStore(fileURL: nil), calendar: calendar, now: { noon }
        )
        func day(_ year: Int, _ month: Int, _ dayOfMonth: Int) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: dayOfMonth)))
        }
        XCTAssertEqual(model.title(for: try day(2026, 12, 8)), "Today")
        XCTAssertEqual(model.title(for: try day(2026, 12, 7)), "Yesterday")
        XCTAssertEqual(model.title(for: try day(2026, 12, 5)), "Saturday, December 5")
        XCTAssertEqual(model.title(for: try day(2025, 12, 31)), "Wednesday, December 31, 2025")
    }

    func testHistoryAndBookmarkSidebarsTakeEachOthersPlace() {
        let key = "webBrowserShowBookmarks"
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: key)
        defer {
            if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        let viewModel = WebBrowserViewModel(captureService: .shared)
        viewModel.showBookmarksSidebar = true
        viewModel.showHistorySidebar = true
        XCTAssertFalse(viewModel.showBookmarksSidebar)
        viewModel.showBookmarksSidebar = true
        XCTAssertFalse(viewModel.showHistorySidebar)
        viewModel.showBookmarksSidebar = false
        XCTAssertFalse(viewModel.showHistorySidebar)
    }
}
