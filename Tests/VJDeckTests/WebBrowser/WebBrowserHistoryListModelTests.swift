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

    /// Waits for reads the model starts by itself, such as the one after a deletion.
    private func waitForTitles(_ model: WebBrowserHistoryListModel, _ expected: [String]) async {
        for _ in 0..<200 where titles(model) != expected || model.isLoading {
            await model.waitForLoad()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(titles(model), expected)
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
        XCTAssertTrue(model.showsOlderDaysLoader)

        // A step back to days without visits does not redraw the list.
        var changes = 0
        let subscription = model.objectWillChange.sink { changes += 1 }
        model.loadOlder()
        await model.waitForLoad()
        XCTAssertTrue(model.days.isEmpty)
        XCTAssertEqual(changes, 0)
        subscription.cancel()

        while model.canLoadOlder {
            model.loadOlder()
            // The loader stays until the last step back has returned, so the list does not say
            // "No History" before then.
            XCTAssertTrue(model.showsOlderDaysLoader)
            await model.waitForLoad()
        }
        XCTAssertFalse(model.showsOlderDaysLoader)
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

        // `www.` does not make another site. Its rows leave with the reread after the deletion.
        model.deleteSite(of: model.days[0].entries[0])
        await waitForTitles(model, ["Band", "Cloud"])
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

    func testReadingFurtherBackAfterAChangeReadsEverythingAgain() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Today")
        record(store, "https://vimeo.com/2", daysAgo: 20, title: "Older")
        let model = makeModel(store)
        await load(model)
        XCTAssertEqual(titles(model), ["Today"])

        // Recorded, not reread yet (the change notice waits a minute here): reading only the
        // added days would leave it out.
        record(store, "https://vimeo.com/3", daysAgo: 0, title: "New")
        model.loadOlder()
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["New", "Today", "Older"])

        // Unchanged since: only the added days are read, after the shown ones.
        record(store, "https://vimeo.com/4", daysAgo: 50, title: "Oldest")
        await load(model)
        model.loadOlder()
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["New", "Today", "Older", "Oldest"])
    }

    func testAClosedPanelReadsNothingMore() async {
        let queue = DispatchQueue(label: "history-list-test")
        let store = WebBrowserHistoryStore(fileURL: nil, queue: queue)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "One")
        let model = makeModel(store, reloadDelay: .milliseconds(10))

        queue.suspend()
        model.reload()
        model.close()
        queue.resume()
        await model.waitForLoad()
        XCTAssertFalse(model.hasLoaded)

        record(store, "https://vimeo.com/2", daysAgo: 0, title: "Two")
        model.query = "two"
        model.reload()
        model.isEndVisible = true
        try? await Task.sleep(nanoseconds: 100_000_000)
        await model.waitForLoad()
        XCTAssertFalse(model.hasLoaded)
        XCTAssertTrue(model.days.isEmpty)
    }

    func testAPanelShownAgainWhileClosingReadsAgain() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Live Set")
        let model = makeModel(store, reloadDelay: .milliseconds(10))
        await load(model)
        model.close()
        record(store, "https://vimeo.com/2", daysAgo: 0, title: "Concert")
        model.reopen()
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["Concert", "Live Set"])

        // It reads for keystrokes again.
        let filtered = expectation(description: "search reread")
        let subscription = model.$days
            .first { $0.flatMap(\.entries).map(\.title) == ["Live Set"] }
            .sink { _ in filtered.fulfill() }
        model.query = "live"
        await fulfillment(of: [filtered], timeout: 5)
        subscription.cancel()
    }

    func testAChangeDuringAReadIsReadAfterIt() async throws {
        let queue = DispatchQueue(label: "history-list-test")
        let store = WebBrowserHistoryStore(fileURL: nil, queue: queue)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "One")
        let model = makeModel(store, reloadDelay: .milliseconds(10))
        await load(model)

        queue.suspend()
        model.reload()
        try await Task.sleep(nanoseconds: 20_000_000)
        // Recorded behind the running read; its change notice comes while the read still runs.
        record(store, "https://vimeo.com/2", daysAgo: 0, title: "Two")
        try await Task.sleep(nanoseconds: 60_000_000)
        queue.resume()
        await model.waitForLoad()
        // The running read was not discarded for it: what it read is shown,
        XCTAssertEqual(titles(model), ["One"])
        // and the list reads again after it.
        await waitForTitles(model, ["Two", "One"])
    }

    func testPagingAfterManyDaysOpenReadsEverythingAgain() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Today")
        record(store, "https://vimeo.com/2", daysAgo: 40, title: "Old")
        var clock = now.addingTimeInterval(-35 * day)
        let model = WebBrowserHistoryListModel(store: store, calendar: utc, now: { clock }, reloadDelay: .seconds(60))
        // Opened 35 days ago (its window then began 41 days back), and left open.
        await load(model)
        XCTAssertEqual(titles(model), ["Today", "Old"])
        // The added days now end later than the shown ones began: all 37 are read again.
        clock = now
        model.loadOlder()
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["Today"])
        model.loadOlder()
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["Today", "Old"])
        XCTAssertEqual(Set(model.days.map(\.day)).count, model.days.count)
    }

    func testASearchIgnoresTitleChangesOutsideIt() async throws {
        let queue = DispatchQueue(label: "history-list-test")
        let store = WebBrowserHistoryStore(fileURL: nil, queue: queue)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Live Set")
        let other = try XCTUnwrap(record(store, "https://example.com/timer", daysAgo: 0, title: "0:10"))
        let model = makeModel(store, reloadDelay: .milliseconds(10))
        model.query = "live"
        await load(model)
        XCTAssertEqual(titles(model), ["Live Set"])

        /// Changes the title, waits for its notice and the debounce, and returns whether that
        /// started a read (held by the queue until resumed).
        func readsAfterRetitling(_ title: String) async throws -> Bool {
            let before = store.changeCount
            store.updateTitle(title, forVisit: other)
            for _ in 0..<200 where store.changeCount == before {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            XCTAssertEqual(store.changeCount, before + 1)
            queue.suspend()
            try await Task.sleep(nanoseconds: 60_000_000)
            let reads = model.isLoading
            queue.resume()
            await model.waitForLoad()
            return reads
        }
        // A countdown outside the search reads nothing,
        let countdown = try await readsAfterRetitling("0:09")
        XCTAssertFalse(countdown)
        // and a title that now matches it is read.
        let matching = try await readsAfterRetitling("Live in 0:08")
        XCTAssertTrue(matching)
        XCTAssertEqual(titles(model), ["Live in 0:08", "Live Set"])

        // Cleared, then typed again before the cleared list was read: no loader for older days
        // meanwhile, as the list may not redraw before the new results.
        model.query = ""
        XCTAssertFalse(model.showsOlderDaysLoader)
        model.query = "live"
        XCTAssertFalse(model.showsOlderDaysLoader)
        await load(model)

        // A trailing space reads nothing either.
        model.query = "live "
        XCTAssertFalse(model.isAwaitingResults)
        XCTAssertFalse(model.isLoading)
    }

    func testASearchThatShowsTheSameRowsStillReadsTheirTitleChanges() async throws {
        let store = WebBrowserHistoryStore(fileURL: nil)
        let visit = try XCTUnwrap(record(store, "https://vimeo.com/1", daysAgo: 0, title: "Live Set"))
        let model = makeModel(store, reloadDelay: .milliseconds(10))
        await load(model)
        // The search finds what is shown already: the rows stay, and their pages are known.
        model.query = "live"
        await load(model)
        XCTAssertEqual(titles(model), ["Live Set"])

        store.updateTitle("Concert", forVisit: visit)
        await waitForTitles(model, [])
    }

    func testATimeZoneChangeReadsTheListAgain() async throws {
        let queue = DispatchQueue(label: "history-list-test")
        let store = WebBrowserHistoryStore(fileURL: nil, queue: queue)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Live Set")
        let model = makeModel(store)
        await load(model)

        queue.suspend()
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(model.isLoading)
        queue.resume()
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["Live Set"])
    }

    func testAHiddenWindowReadsNothingUntilItShows() async {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "One")
        let model = makeModel(store, reloadDelay: .milliseconds(10))
        await load(model)

        model.isWindowVisible = false
        record(store, "https://vimeo.com/2", daysAgo: 0, title: "Two")
        try? await Task.sleep(nanoseconds: 60_000_000)
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["One"])

        model.isWindowVisible = true
        await model.waitForLoad()
        XCTAssertEqual(titles(model), ["Two", "One"])
        // Closing the panel while the window is hidden keeps it closed when the window shows.
        model.isWindowVisible = false
        model.isPanelShown = false
        model.isWindowVisible = true
        model.reload()
        XCTAssertFalse(model.isLoading)
    }

    func testASearchSkipsTitleChangesOfItsPagesOnLaterDays() async throws {
        let store = WebBrowserHistoryStore(fileURL: nil)
        record(store, "https://twitch.tv/somedj", daysAgo: 1, title: "Sunset Concert")
        let today = try XCTUnwrap(record(store, "https://twitch.tv/somedj", daysAgo: 0, title: "Starting in 0:10"))
        let model = makeModel(store, reloadDelay: .milliseconds(10))
        model.query = "concert"
        await load(model)
        XCTAssertEqual(titles(model), ["Sunset Concert"])

        // Today's visit of the same page counts down; yesterday's row cannot change.
        let before = store.changeCount
        store.updateTitle("Starting in 0:09", forVisit: today)
        for _ in 0..<200 where store.changeCount == before {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(titles(model), ["Sunset Concert"])
    }

    func testASupersededReadSkipsItsScan() async throws {
        let queue = DispatchQueue(label: "history-list-test")
        let store = WebBrowserHistoryStore(fileURL: nil, queue: queue)
        record(store, "https://vimeo.com/1", daysAgo: 0, title: "Live Set")
        await store.flush()

        queue.suspend()
        let read = Task { [utc] in await store.historyDays(calendar: utc, unlessEqualTo: []) }
        try await Task.sleep(nanoseconds: 20_000_000)
        read.cancel()
        queue.resume()
        // Read, it would differ from the empty list given.
        let skipped = await read.value
        XCTAssertNil(skipped)
        let read2 = await store.historyDays(calendar: utc, unlessEqualTo: [])
        XCTAssertEqual(read2?.flatMap(\.entries).map(\.title), ["Live Set"])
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
