import XCTest

final class WebBrowserHistoryStoreTests: XCTestCase {
    private let day: TimeInterval = 24 * 60 * 60

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// A whole-second "now", so stored millisecond times compare equal.
    private var now: Date {
        Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    }

    private func makeFileURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebBrowserHistoryStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("BrowserHistory.sqlite")
    }

    private func visit(
        _ address: String,
        _ transition: WebBrowserHistoryTransition = .link,
        at time: Date,
        title: String? = nil,
        from fromVisitID: Int64? = nil
    ) -> WebBrowserHistoryVisit {
        WebBrowserHistoryVisit(url: URL(string: address)!, title: title, time: time, transition: transition, fromVisitID: fromVisitID)
    }

    /// Reads the file through its own connection, as another process would.
    private func scalar(_ fileURL: URL, _ sql: String, _ values: [SQLiteValue] = []) throws -> Int64? {
        try SQLiteDatabase(path: fileURL.path).scalarInt64(sql, values)
    }

    private func pages(_ fileURL: URL) throws -> [(url: String, title: String, visitCount: Int64, lastVisitTime: Int64)] {
        try SQLiteDatabase(path: fileURL.path).query(
            "SELECT url, title, visit_count, last_visit_time FROM pages ORDER BY id"
        ) { ($0.text(0) ?? "", $0.text(1) ?? "", $0.int64(2), $0.int64(3)) }
    }

    private func milliseconds(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1000)
    }

    // MARK: - Schema

    @MainActor
    func testCreatesSchemaInWALModeAndKeepsVisitsAcrossReopen() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let time = now
        XCTAssertNotNil(store.recordVisit(visit("https://vimeo.com/123", .typed, at: time, title: "Clip")))
        await store.flush()

        let status = await store.storageStatus()
        XCTAssertTrue(status.isPersistent)
        XCTAssertNil(status.unreadableBackupURL)

        let database = try SQLiteDatabase(path: fileURL.path)
        XCTAssertEqual(try database.userVersion(), WebBrowserHistoryDatabase.migrations.count)
        XCTAssertEqual(try database.query("PRAGMA journal_mode") { $0.text(0) }, ["wal"])
        let names = Set(try database.query("SELECT name FROM sqlite_master WHERE type IN ('table', 'index')") { $0.text(0) ?? "" })
        XCTAssertTrue(names.isSuperset(of: [
            "pages", "visits", "visits_visit_time", "visits_page_id", "pages_last_visit_time",
        ]))
        XCTAssertEqual(try scalar(fileURL, "SELECT transition FROM visits"), Int64(WebBrowserHistoryTransition.typed.rawValue))

        let reopened = WebBrowserHistoryStore(fileURL: fileURL)
        let days = await reopened.historyDays(calendar: utc)
        XCTAssertEqual(days.count, 1)
        let entry = try XCTUnwrap(days.first?.entries.first)
        XCTAssertEqual(entry.url.absoluteString, "https://vimeo.com/123")
        XCTAssertEqual(entry.title, "Clip")
        XCTAssertEqual(entry.lastVisitTime, time)
        XCTAssertEqual(entry.day, utc.startOfDay(for: time))
    }

    // MARK: - Recording

    @MainActor
    func testPagesAreMatchedByKeyIgnoringFragmentButKeepingQuery() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let time = now
        store.recordVisit(visit("https://www.youtube.com/watch?v=AAA#t=10", at: time))
        store.recordVisit(visit("http://WWW.YouTube.com/watch?v=AAA", at: time.addingTimeInterval(1)))
        store.recordVisit(visit("https://www.youtube.com/watch?v=BBB", at: time.addingTimeInterval(2)))
        store.recordVisit(visit("https://example.com/a#section", at: time.addingTimeInterval(3)))
        await store.flush()

        let rows = try pages(fileURL)
        XCTAssertEqual(rows.map(\.url), [
            // The latest address seen for the page.
            "http://WWW.YouTube.com/watch?v=AAA",
            "https://www.youtube.com/watch?v=BBB",
            "https://example.com/a",
        ])
        XCTAssertEqual(rows.map(\.visitCount), [2, 1, 1])
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 4)
        XCTAssertEqual(rows[0].lastVisitTime, milliseconds(time.addingTimeInterval(1)))
    }

    @MainActor
    func testVisitCountFollowsTransitionsAndRemovals() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let time = now
        let page = "https://www.twitch.tv/somebody"
        let link = try XCTUnwrap(store.recordVisit(visit(page, .link, at: time)))
        let reload = try XCTUnwrap(store.recordVisit(visit(page, .reload, at: time.addingTimeInterval(1), from: link)))
        let back = try XCTUnwrap(store.recordVisit(visit(page, .backForward, at: time.addingTimeInterval(2), from: reload)))
        let typed = try XCTUnwrap(store.recordVisit(visit(page, .typed, at: time.addingTimeInterval(3), from: back)))
        await store.flush()
        XCTAssertEqual(try pages(fileURL).map(\.visitCount), [2])
        // Each visit links to the row of the one before it, whatever the tokens are.
        let chain = try SQLiteDatabase(path: fileURL.path).query(
            "SELECT id, from_visit_id FROM visits ORDER BY visit_time"
        ) { (id: $0.int64(0), from: $0.optionalInt64(1)) }
        XCTAssertEqual(chain.map(\.from), [nil] + chain.dropLast().map(\.id))

        // Removing the latest visit moves the page's last visit time back.
        store.removeVisit(typed)
        await store.flush()
        var row = try XCTUnwrap(try pages(fileURL).first)
        XCTAssertEqual(row.visitCount, 1)
        XCTAssertEqual(row.lastVisitTime, milliseconds(time.addingTimeInterval(2)))

        store.removeVisit(back)
        store.removeVisit(link)
        await store.flush()
        row = try XCTUnwrap(try pages(fileURL).first)
        XCTAssertEqual(row.visitCount, 0, "a reload is not counted")
        XCTAssertEqual(row.lastVisitTime, milliseconds(time.addingTimeInterval(1)))

        store.removeVisit(reload)
        store.removeVisit(9999) // unknown ids are ignored
        await store.flush()
        XCTAssertTrue(try pages(fileURL).isEmpty)
    }

    @MainActor
    func testOnlyTitleUpdatesThatChangeATitleAreNoted() async throws {
        let store = WebBrowserHistoryStore(fileURL: nil)
        let visitID = try XCTUnwrap(store.recordVisit(visit("https://vimeo.com/1", at: now)))
        await store.flush()
        func settledChangeCount() async -> Int {
            await store.flush()
            // A change found on the queue is noted on the main actor after it.
            for _ in 0..<5 { await Task.yield() }
            try? await Task.sleep(nanoseconds: 20_000_000)
            return store.changeCount
        }
        let start = await settledChangeCount()

        store.updateTitle("Live Set", forVisit: visitID)
        let changed = await settledChangeCount()
        XCTAssertEqual(changed, start + 1)
        store.updateTitle("Live Set", forVisit: visitID)
        let same = await settledChangeCount()
        XCTAssertEqual(same, changed)

        // The visit deleted, the page's title keeps changing.
        await store.deleteAll()
        let afterDeletion = await settledChangeCount()
        store.updateTitle("(1) Live Set", forVisit: visitID)
        store.removeVisit(visitID)
        let ignored = await settledChangeCount()
        XCTAssertEqual(ignored, afterDeletion)
    }

    func testAReadThatShouldStopEndsPartWay() throws {
        let database = WebBrowserHistoryDatabase(fileURL: nil)
        database.open()
        for index in 0..<600 {
            _ = database.recordVisit(
                url: URL(string: "https://vimeo.com/\(index)")!, title: "Clip \(index)",
                time: now.addingTimeInterval(-Double(index) * 60), transition: .typed, fromVisitID: nil
            )
        }
        var checks = 0
        let stopped = database.historyDays(from: .distantPast, to: .distantFuture, matching: "", calendar: utc) {
            checks += 1
            return true
        }
        XCTAssertTrue(stopped.isEmpty)
        // Stopped at the first check, after 256 of the 600 rows.
        XCTAssertEqual(checks, 1)
        let all = database.historyDays(from: .distantPast, to: .distantFuture, matching: "", calendar: utc)
        XCTAssertEqual(all.flatMap(\.entries).count, 600)
    }

    @MainActor
    func testTitleUpdatesIgnoreBlankTitles() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let time = now
        let page = "https://www.shadertoy.com/view/abc"
        let first = try XCTUnwrap(store.recordVisit(visit(page, at: time)))
        store.updateTitle("   ", forVisit: first)
        await store.flush()
        XCTAssertEqual(try pages(fileURL).map(\.title), [""])

        store.updateTitle("Seascape", forVisit: first)
        // A later visit without a title keeps the one the page has; a blank one too.
        store.recordVisit(visit(page, at: time.addingTimeInterval(1)))
        store.recordVisit(visit(page, at: time.addingTimeInterval(2), title: " "))
        await store.flush()
        XCTAssertEqual(try pages(fileURL).map(\.title), ["Seascape"])

        store.recordVisit(visit(page, at: time.addingTimeInterval(3), title: "Seascape 2"))
        store.updateTitle("Lost", forVisit: 9999)
        await store.flush()
        XCTAssertEqual(try pages(fileURL).map(\.title), ["Seascape 2"])
    }

    @MainActor
    func testRecordingReturnsAtOnceWhileTheDatabaseIsStillOpening() async throws {
        let fileURL = try makeFileURL()
        let queue = DispatchQueue(label: "WebBrowserHistoryStoreTests.blocked")
        let release = DispatchSemaphore(value: 0)
        queue.async { release.wait() }
        let store = WebBrowserHistoryStore(fileURL: fileURL, queue: queue)
        let time = now

        let first = try XCTUnwrap(store.recordVisit(visit("https://example.com/a", .typed, at: time)))
        let second = try XCTUnwrap(store.recordVisit(visit("https://example.com/b", at: time.addingTimeInterval(1), from: first)))
        let removed = try XCTUnwrap(store.recordVisit(visit("https://example.com/c", at: time.addingTimeInterval(2), from: second)))
        store.updateTitle("A", forVisit: first)
        store.removeVisit(removed)
        XCTAssertEqual(Set([first, second, removed]).count, 3)
        // Still held up, so nothing above has reached the database.
        XCTAssertFalse(store.flushPendingWrites(timeout: .milliseconds(50)))

        release.signal()
        XCTAssertTrue(store.flushPendingWrites())
        let rows = try pages(fileURL)
        XCTAssertEqual(rows.map(\.url), ["https://example.com/a", "https://example.com/b"])
        XCTAssertEqual(rows.map(\.title), ["A", ""])
        XCTAssertEqual(rows.map(\.visitCount), [1, 1])
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 2)
        XCTAssertEqual(
            try scalar(fileURL, "SELECT COUNT(*) FROM visits b JOIN visits a ON b.from_visit_id = a.id"), 1
        )
    }

    @MainActor
    /// Tokens restart each session; a token from this one never reaches a row an earlier session
    /// wrote with the same number, and deleted row ids are not reused.
    func testVisitTokensBelongToOneSession() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let time = now
        let tokens = (0..<3).compactMap { store.recordVisit(visit("https://example.com/\($0)", at: time.addingTimeInterval(Double($0)))) }
        XCTAssertEqual(tokens.count, 3)
        store.updateTitle("Zero", forVisit: tokens[0])
        store.removeVisit(tokens[2])
        await store.flush()

        let reopened = WebBrowserHistoryStore(fileURL: fileURL)
        let next = try XCTUnwrap(reopened.recordVisit(visit("https://example.com/next", at: time.addingTimeInterval(3))))
        XCTAssertEqual(next, tokens[0])
        reopened.updateTitle("Next", forVisit: next)
        reopened.updateTitle("Stale", forVisit: tokens[1]) // never handed out by this store
        reopened.removeVisit(tokens[1])
        await reopened.flush()

        XCTAssertEqual(try pages(fileURL).map(\.title), ["Zero", "", "Next"])
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 3)
        XCTAssertEqual(try scalar(fileURL, "SELECT MAX(id) FROM visits"), 4)
    }

    @MainActor
    func testAVisitWhoseInsertFailedIsIgnoredByLaterCalls() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let time = now
        let first = try XCTUnwrap(store.recordVisit(visit("https://example.com/first", at: time)))
        await store.flush()
        try SQLiteDatabase(path: fileURL.path).execute("""
            CREATE TRIGGER refuse BEFORE INSERT ON pages WHEN NEW.url LIKE '%/refused' BEGIN
                SELECT RAISE(ABORT, 'refused');
            END
            """)

        let refused = try XCTUnwrap(store.recordVisit(visit("https://example.com/refused", at: time.addingTimeInterval(1), from: first)))
        // Rolled back, so SQLite gives this visit the row id the refused one would have had.
        let after = try XCTUnwrap(store.recordVisit(visit("https://example.com/after", at: time.addingTimeInterval(2), from: refused)))
        store.updateTitle("After", forVisit: after)
        store.updateTitle("Wrong", forVisit: refused)
        store.removeVisit(refused)
        await store.flush()

        let rows = try pages(fileURL)
        XCTAssertEqual(rows.map(\.url), ["https://example.com/first", "https://example.com/after"])
        XCTAssertEqual(rows.map(\.title), ["", "After"])
        XCTAssertEqual(rows.map(\.visitCount), [1, 1])
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 2)
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits WHERE from_visit_id IS NOT NULL"), 0)
    }

    @MainActor
    /// Two app instances writing one file each get their row ids from SQLite, so neither
    /// overwrites nor refuses the other's visits.
    func testTwoStoresOnOneFileKeepEachOthersVisits() async throws {
        let fileURL = try makeFileURL()
        let one = WebBrowserHistoryStore(fileURL: fileURL)
        let two = WebBrowserHistoryStore(fileURL: fileURL)
        await one.flush()
        await two.flush()
        let statuses = [await one.storageStatus(), await two.storageStatus()]
        XCTAssertEqual(statuses.map(\.isPersistent), [true, true])
        let time = now
        var pairs: [(store: WebBrowserHistoryStore, token: Int64)] = []
        for index in 0..<4 {
            let store = index.isMultiple(of: 2) ? one : two
            let token = try XCTUnwrap(store.recordVisit(visit("https://example.com/\(index)", at: time.addingTimeInterval(Double(index)))))
            pairs.append((store, token))
            await store.flush()
        }
        for (index, pair) in pairs.enumerated() {
            pair.store.updateTitle("Page \(index)", forVisit: pair.token)
        }
        await one.flush()
        await two.flush()

        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 4)
        XCTAssertEqual(try pages(fileURL).map(\.title), ["Page 0", "Page 1", "Page 2", "Page 3"])
    }

    @MainActor
    func testUnrecordableURLsAndDisabledRecordingRecordNothing() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let time = now
        for address in ["about:blank", "data:text/html,hi", "blob:https://example.com/1234", "file:///tmp/a.html", "chrome://version"] {
            XCTAssertNil(store.recordVisit(visit(address, at: time)), address)
        }
        store.isRecordingEnabled = false
        XCTAssertNil(store.recordVisit(visit("https://example.com", at: time)))
        XCTAssertEqual(store.changeCount, 0)

        store.isRecordingEnabled = true
        XCTAssertEqual(store.recordVisit(visit("https://example.com", at: time)), 1)
        await store.flush()
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 1)
        XCTAssertEqual(store.changeCount, 1)
    }

    // MARK: - Reading

    @MainActor
    func testHistoryDaysGroupVisitsByPagePerDay() async throws {
        let store = WebBrowserHistoryStore(fileURL: try makeFileURL())
        let today = utc.startOfDay(for: now)
        let yesterday = today.addingTimeInterval(-day)
        let a = "https://www.youtube.com/watch?v=AAA"
        let b = "https://vimeo.com/1"
        store.recordVisit(visit(a, at: yesterday.addingTimeInterval(10 * 3600), title: "A"))
        store.recordVisit(visit(b, at: yesterday.addingTimeInterval(11 * 3600), title: "B"))
        store.recordVisit(visit(a, .reload, at: yesterday.addingTimeInterval(12 * 3600)))
        store.recordVisit(visit(a, at: today.addingTimeInterval(60)))

        let days = await store.historyDays(calendar: utc)
        XCTAssertEqual(days.map(\.day), [today, yesterday])
        XCTAssertEqual(days[0].entries.map(\.title), ["A"])
        XCTAssertEqual(days[0].entries.map(\.visitCount), [1])
        XCTAssertEqual(days[1].entries.map(\.title), ["A", "B"])
        XCTAssertEqual(days[1].entries.map(\.visitCount), [2, 1])
        XCTAssertEqual(days[1].entries.map(\.lastVisitTime), [
            yesterday.addingTimeInterval(12 * 3600), yesterday.addingTimeInterval(11 * 3600),
        ])
        XCTAssertEqual(days[1].entries[1].displayHost, "vimeo.com")
        XCTAssertEqual(Set(days.flatMap(\.entries).map(\.id)).count, 3)

        let onlyYesterday = await store.historyDays(from: yesterday, to: today, calendar: utc)
        XCTAssertEqual(onlyYesterday.map(\.day), [yesterday])
    }

    @MainActor
    func testSearchMatchesTitleAndAddress() async throws {
        let store = WebBrowserHistoryStore(fileURL: try makeFileURL())
        let time = now
        store.recordVisit(visit("https://www.youtube.com/watch?v=AAA", at: time, title: "LoFi Beats 24/7"))
        store.recordVisit(visit("https://vimeo.com/42", at: time.addingTimeInterval(1), title: "Tunnel Loop"))
        store.recordVisit(visit("https://example.com/100_percent", at: time.addingTimeInterval(2), title: "Example"))

        func titles(_ query: String) async -> [String] {
            await store.historyDays(matching: query, calendar: utc).flatMap(\.entries).map(\.title)
        }
        let byTitle = await titles("lofi")
        XCTAssertEqual(byTitle, ["LoFi Beats 24/7"])
        let byAddress = await titles("VIMEO")
        XCTAssertEqual(byAddress, ["Tunnel Loop"])
        let underscore = await titles("0_p")
        XCTAssertEqual(underscore, ["Example"])
        let wildcard = await titles("%")
        XCTAssertEqual(wildcard, [])
        let everything = await titles("  ")
        XCTAssertEqual(everything.count, 3)
    }

    @MainActor
    func testEntriesShowTheirOwnDaysAddressAndTitle() async throws {
        let store = WebBrowserHistoryStore(fileURL: try makeFileURL())
        let today = utc.startOfDay(for: now)
        store.recordVisit(visit("https://example.com/a", at: today.addingTimeInterval(-3600), title: "Public Landing"))
        store.recordVisit(visit("http://example.com/a/", at: today.addingTimeInterval(3600), title: "Private Report"))
        // A later visit without a title of its own takes the latest earlier one.
        store.recordVisit(visit("https://example.com/a", at: today.addingTimeInterval(7200)))

        let yesterday = await store.historyDays(from: today.addingTimeInterval(-day), to: today, calendar: utc)
        XCTAssertEqual(yesterday.flatMap(\.entries).map(\.url.absoluteString), ["https://example.com/a"])
        XCTAssertEqual(yesterday.flatMap(\.entries).map(\.title), ["Public Landing"])
        let found = await store.historyDays(
            from: today.addingTimeInterval(-day), to: today, matching: "public landing", calendar: utc
        )
        XCTAssertEqual(found.flatMap(\.entries).count, 1)

        let todays = await store.historyDays(from: today, to: today.addingTimeInterval(day), calendar: utc)
        XCTAssertEqual(todays.flatMap(\.entries).map(\.url.absoluteString), ["https://example.com/a"])
        XCTAssertEqual(todays.flatMap(\.entries).map(\.title), ["Private Report"])
        XCTAssertEqual(todays.flatMap(\.entries).map(\.visitCount), [2])
    }

    // MARK: - Deleting

    @MainActor
    func testDeletingAnEntryOrAPageRemovesOnlyItsVisits() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let today = utc.startOfDay(for: now)
        let a = "https://www.youtube.com/watch?v=AAA"
        store.recordVisit(visit(a, at: today.addingTimeInterval(-day + 3600)))
        store.recordVisit(visit(a, at: today.addingTimeInterval(3600)))
        store.recordVisit(visit("https://vimeo.com/1", at: today.addingTimeInterval(7200)))

        var days = await store.historyDays(calendar: utc)
        let todayEntry = try XCTUnwrap(days.first?.entries.first { $0.url.absoluteString == a })
        let before = store.changeCount
        let removed = await store.deleteEntry(todayEntry, calendar: utc)
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(store.changeCount, before + 1)

        days = await store.historyDays(calendar: utc)
        XCTAssertEqual(days.map { $0.entries.map(\.url.absoluteString) }, [["https://vimeo.com/1"], [a]])
        XCTAssertEqual(try pages(fileURL).first?.lastVisitTime, milliseconds(today.addingTimeInterval(-day + 3600)))

        let removedPage = await store.deleteVisits(ofPage: todayEntry.pageID)
        XCTAssertEqual(removedPage, 1)
        XCTAssertEqual(try pages(fileURL).map(\.url), ["https://vimeo.com/1"])
    }

    @MainActor
    func testDeletingASiteIgnoresWWWButNotOtherSubdomains() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let time = now
        for (offset, address) in [
            "https://www.youtube.com/watch?v=AAA",
            "https://youtube.com",
            "http://youtube.com:8080/x",
            "https://youtube.com?feature=share",
            "https://music.youtube.com/watch?v=BBB",
            "https://notyoutube.com/",
            "https://youtube.community/",
        ].enumerated() {
            store.recordVisit(visit(address, at: time.addingTimeInterval(Double(offset))))
        }
        let removed = await store.deleteSite(of: URL(string: "https://www.YouTube.com/feed")!)
        XCTAssertEqual(removed, 4)
        XCTAssertEqual(try pages(fileURL).map(\.url), [
            "https://music.youtube.com/watch?v=BBB", "https://notyoutube.com/", "https://youtube.community/",
        ])
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 3)
    }

    @MainActor
    func testDeletingASiteWithAnIPv6OrInternationalHost() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        store.recordVisit(visit("http://[2001:db8::1]:8080/x", at: now))
        store.recordVisit(visit("https://xn--bcher-kva.example/books", at: now))
        store.recordVisit(visit("https://example.com/", at: now))

        let ipv6 = await store.deleteSite(of: URL(string: "http://[2001:DB8::1]/")!)
        let international = await store.deleteSite(of: URL(string: "https://www.xn--bcher-kva.example/other")!)
        XCTAssertEqual([ipv6, international], [1, 1])
        XCTAssertEqual(try pages(fileURL).map(\.url), ["https://example.com/"])
    }

    @MainActor
    func testDeletingAWWWWWWSiteKeepsTheWWWSite() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        store.recordVisit(visit("https://www.www.example.com/a", at: now))
        store.recordVisit(visit("https://www.example.com/b", at: now))
        let removed = await store.deleteSite(of: URL(string: "https://www.www.example.com/")!)
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(try pages(fileURL).map(\.url), ["https://www.example.com/b"])
    }

    @MainActor
    func testClearingLastHourTodayAndEverything() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let today = utc.startOfDay(for: now)
        let clock = today.addingTimeInterval(12 * 3600) // noon, so "today" and "last hour" differ
        store.recordVisit(visit("https://example.com/old", at: today.addingTimeInterval(-3600)))
        store.recordVisit(visit("https://example.com/morning", at: clock.addingTimeInterval(-2 * 3600)))
        store.recordVisit(visit("https://example.com/recent", at: clock.addingTimeInterval(-30 * 60)))
        store.recordVisit(visit("https://example.com/morning", at: clock.addingTimeInterval(-20 * 60), title: "Morning"))

        let lastHour = await store.clear(.lastHour, now: clock, calendar: utc)
        XCTAssertEqual(lastHour, 2)
        // "morning" keeps its earlier visit; "recent" had only the one.
        XCTAssertEqual(try pages(fileURL).map(\.url), ["https://example.com/old", "https://example.com/morning"])
        XCTAssertEqual(try pages(fileURL).last?.lastVisitTime, milliseconds(clock.addingTimeInterval(-2 * 3600)))

        let todayRemoved = await store.clear(.today, now: clock, calendar: utc)
        XCTAssertEqual(todayRemoved, 1)
        XCTAssertEqual(try pages(fileURL).map(\.url), ["https://example.com/old"])

        let all = await store.clear(.all, now: clock, calendar: utc)
        XCTAssertEqual(all, 1)
        XCTAssertTrue(try pages(fileURL).isEmpty)
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 0)
        let afterEmpty = await store.deleteAll()
        XCTAssertEqual(afterEmpty, 0)
    }

    @MainActor
    func testLinkToAVisitDeletedSinceIsLeftEmpty() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let first = store.recordVisit(visit("https://example.com/a", at: now))
        _ = await store.deleteAll()
        store.recordVisit(visit("https://example.com/b", at: now, from: first))
        await store.flush()
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits WHERE from_visit_id IS NULL"), 1)
    }

    @MainActor
    func testDeletingAVisitTakesItsAddressAndTitleOffThePage() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let today = utc.startOfDay(for: now)
        let clock = today.addingTimeInterval(12 * 3600)
        store.recordVisit(visit("https://example.com/account", at: today.addingTimeInterval(-3600), title: "Account"))
        let later = store.recordVisit(visit("http://example.com/account", at: clock.addingTimeInterval(-60)))
        store.updateTitle("Private name", forVisit: try XCTUnwrap(later))
        await store.flush()
        XCTAssertEqual(try pages(fileURL).map(\.url), ["http://example.com/account"])
        XCTAssertEqual(try pages(fileURL).map(\.title), ["Private name"])

        let removed = await store.clear(.today, now: clock, calendar: utc)
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(try pages(fileURL).map(\.url), ["https://example.com/account"])
        XCTAssertEqual(try pages(fileURL).map(\.title), ["Account"])
    }

    @MainActor
    func testAnOlderVisitRecordedLaterDoesNotRenameThePage() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        store.recordVisit(visit("https://example.com/a", at: now, title: "New"))
        store.recordVisit(visit("http://example.com/a", at: now.addingTimeInterval(-day), title: "Old"))
        await store.flush()
        XCTAssertEqual(try pages(fileURL).map(\.url), ["https://example.com/a"])
        XCTAssertEqual(try pages(fileURL).map(\.title), ["New"])
    }

    @MainActor
    func testAnOlderTitledVisitRecordedLaterNamesThePageWhenItIsTheNewestTitle() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        store.recordVisit(visit("https://example.com/a", at: now.addingTimeInterval(-2 * day), title: "Old"))
        store.recordVisit(visit("https://example.com/a", at: now))
        store.recordVisit(visit("https://example.com/a", at: now.addingTimeInterval(-day), title: "Middle"))
        await store.flush()
        XCTAssertEqual(try pages(fileURL).map(\.title), ["Middle"])
    }

    @MainActor
    func testDeletingAnEntryOnADayThatStartsLateKeepsTheNextDay() async throws {
        // Havana moved its clocks from 00:00 to 01:00 on 2026-03-08, so that day began at 01:00.
        var havana = Calendar(identifier: .gregorian)
        havana.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Havana"))
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL, retentionDays: 3650)
        let noon = try XCTUnwrap(havana.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12)))
        let nextDay = try XCTUnwrap(havana.date(from: DateComponents(year: 2026, month: 3, day: 9, minute: 30)))
        store.recordVisit(visit("https://example.com/a", at: noon))
        store.recordVisit(visit("https://example.com/a", at: nextDay))
        await store.flush()
        let pageID = try XCTUnwrap(try scalar(fileURL, "SELECT id FROM pages"))
        let entry = WebBrowserHistoryEntry(
            pageID: pageID, url: URL(string: "https://example.com/a")!, title: "",
            day: havana.startOfDay(for: noon), lastVisitTime: noon, visitCount: 1
        )
        let removed = await store.deleteEntry(entry, calendar: havana)
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(try scalar(fileURL, "SELECT visit_time FROM visits"), milliseconds(nextDay))
    }

    // MARK: - Retention

    @MainActor
    func testPruningRemovesExpiredVisitsAndOrphanPages() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        XCTAssertEqual(store.retentionDays, 90)
        let time = now
        store.recordVisit(visit("https://example.com/gone", at: time.addingTimeInterval(-100 * day)))
        store.recordVisit(visit("https://example.com/kept", at: time.addingTimeInterval(-100 * day)))
        store.recordVisit(visit("https://example.com/kept", at: time.addingTimeInterval(-1 * day)))
        store.recordVisit(visit("https://example.com/new", at: time.addingTimeInterval(-89 * day)))

        let removed = await store.pruneExpired(now: time)
        XCTAssertEqual(removed, 2)
        let rows = try pages(fileURL)
        XCTAssertEqual(rows.map(\.url), ["https://example.com/kept", "https://example.com/new"])
        XCTAssertEqual(rows.map(\.visitCount), [1, 1])
        XCTAssertEqual(rows.first?.lastVisitTime, milliseconds(time.addingTimeInterval(-1 * day)))

        // Opening the store prunes with its retention.
        let reopened = WebBrowserHistoryStore(fileURL: fileURL, retentionDays: 30, now: time)
        await reopened.flush()
        XCTAssertEqual(try pages(fileURL).map(\.url), ["https://example.com/kept"])
    }

    @MainActor
    func testHistoryKeptUntilDeletedIsNotPrunedAndAShorterRetentionPrunes() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL, retentionDays: nil)
        let time = now
        store.recordVisit(visit("https://example.com/ancient", at: time.addingTimeInterval(-2000 * day)))
        store.recordVisit(visit("https://example.com/month", at: time.addingTimeInterval(-20 * day)))
        let removed = await store.pruneExpired(now: time)
        XCTAssertEqual(removed, 0)
        let oldest = await store.oldestVisitTime()
        XCTAssertEqual(oldest.map { milliseconds($0) }, milliseconds(time.addingTimeInterval(-2000 * day)))

        store.retentionDays = 7
        let pruned = await store.pruneExpired(now: time)
        XCTAssertEqual(pruned, 2)
        let none = await store.oldestVisitTime()
        XCTAssertNil(none)
    }

    func testRetentionChoicesAndWhichOnesDeleteHistory() throws {
        XCTAssertEqual(WebBrowserHistoryRetention.default.days, WebBrowserHistoryStore.defaultRetentionDays)
        XCTAssertNil(WebBrowserHistoryRetention.untilDeleted.days)
        XCTAssertTrue(WebBrowserHistoryRetention.oneWeek.keepsLess(than: .threeMonths))
        XCTAssertTrue(WebBrowserHistoryRetention.oneYear.keepsLess(than: .untilDeleted))
        XCTAssertFalse(WebBrowserHistoryRetention.untilDeleted.keepsLess(than: .oneWeek))
        XCTAssertFalse(WebBrowserHistoryRetention.oneYear.keepsLess(than: .oneMonth))

        let suite = "history-retention-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(WebBrowserHistoryRetention.stored(in: defaults), .threeMonths)
        defaults.set(0, forKey: WebBrowserHistoryRetention.defaultsKey)
        XCTAssertEqual(WebBrowserHistoryRetention.stored(in: defaults), .untilDeleted)
        defaults.set(12, forKey: WebBrowserHistoryRetention.defaultsKey)
        XCTAssertEqual(WebBrowserHistoryRetention.stored(in: defaults), .threeMonths)
    }

    @MainActor
    func testExpiredVisitsAreLeftOutBeforeThePruneRuns() async throws {
        let store = WebBrowserHistoryStore(fileURL: try makeFileURL())
        store.recordVisit(visit("https://example.com/old", at: now.addingTimeInterval(-100 * day)))
        store.recordVisit(visit("https://example.com/new", at: now.addingTimeInterval(-1 * day)))
        let days = await store.historyDays(from: now.addingTimeInterval(-365 * day), calendar: utc)
        XCTAssertEqual(days.flatMap(\.entries).map(\.url.absoluteString), ["https://example.com/new"])
    }

    // MARK: - Recovery

    @MainActor
    func testUnreadableFileIsKeptAsideAndReplaced() async throws {
        let fileURL = try makeFileURL()
        let garbage = Data(String(repeating: "not a database ", count: 100).utf8)
        try garbage.write(to: fileURL)
        try Data("stale log".utf8).write(to: URL(fileURLWithPath: fileURL.path + "-wal"))

        let store = WebBrowserHistoryStore(fileURL: fileURL)
        XCTAssertEqual(store.recordVisit(visit("https://example.com", at: now)), 1)
        await store.flush()

        let status = await store.storageStatus()
        XCTAssertTrue(status.isPersistent)
        let backup = try XCTUnwrap(status.unreadableBackupURL)
        XCTAssertTrue(backup.lastPathComponent.hasPrefix("BrowserHistory.unreadable-"))
        XCTAssertEqual(backup.pathExtension, "sqlite")
        XCTAssertEqual(try Data(contentsOf: backup), garbage)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: backup.path + "-wal")), Data("stale log".utf8))
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 1)
    }

    @MainActor
    func testTwoStoresOpeningAnUnreadableFileSetItAsideOnce() async throws {
        let fileURL = try makeFileURL()
        try Data(String(repeating: "not a database ", count: 100).utf8).write(to: fileURL)
        let one = WebBrowserHistoryStore(fileURL: fileURL)
        let two = WebBrowserHistoryStore(fileURL: fileURL)
        one.recordVisit(visit("https://example.com/one", at: now))
        two.recordVisit(visit("https://example.com/two", at: now))
        await one.flush()
        await two.flush()

        let statuses = [await one.storageStatus(), await two.storageStatus()]
        XCTAssertEqual(statuses.map(\.isPersistent), [true, true])
        let backups = try FileManager.default.contentsOfDirectory(atPath: fileURL.deletingLastPathComponent().path)
            .filter { $0.hasPrefix("BrowserHistory.unreadable-") && $0.hasSuffix(".sqlite") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 2)
    }

    @MainActor
    func testTablesWithOtherColumnsAreKeptAsideAndReplaced() async throws {
        let fileURL = try makeFileURL()
        do {
            let foreign = try SQLiteDatabase(path: fileURL.path)
            try foreign.execute("CREATE TABLE pages (id, url); CREATE TABLE visits (id, visit_time); PRAGMA user_version = 1")
        }
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        XCTAssertNotNil(store.recordVisit(visit("https://example.com/", at: now)))
        await store.flush()
        let status = await store.storageStatus()
        XCTAssertTrue(status.isPersistent)
        XCTAssertNotNil(status.unreadableBackupURL)
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 1)
    }

    @MainActor
    func testADamagedPageDeepInATableIsKeptAsideAndReplaced() async throws {
        let fileURL = try makeFileURL()
        do {
            let database = try SQLiteDatabase(path: fileURL.path)
            try database.migrate(WebBrowserHistoryDatabase.migrations)
            try database.execute("INSERT INTO pages (url, match_key, last_visit_time) VALUES ('https://example.com/', 'example.com', 0)")
            try database.execute("""
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000)
                INSERT INTO visits (page_id, visit_time, transition, url, title)
                SELECT 1, i, 0, 'https://example.com/', printf('Title %d with some length', i) FROM n
                """)
        }
        var bytes = try Data(contentsOf: fileURL)
        XCTAssertGreaterThan(bytes.count, 40 * 4096)
        let page = (bytes.count / 4096 / 2) * 4096
        bytes.replaceSubrange(page..<(page + 4096), with: Data(repeating: 0xA5, count: 4096))
        try bytes.write(to: fileURL)

        let store = WebBrowserHistoryStore(fileURL: fileURL)
        await store.flush()
        let status = await store.storageStatus()
        XCTAssertTrue(status.isPersistent)
        XCTAssertNotNil(status.unreadableBackupURL)
    }

    @MainActor
    func testNegativeSchemaVersionIsKeptAsideAndReplaced() async throws {
        let fileURL = try makeFileURL()
        do {
            let foreign = try SQLiteDatabase(path: fileURL.path)
            try foreign.execute("CREATE TABLE other (x); INSERT INTO other VALUES (7); PRAGMA user_version = -1")
        }

        let store = WebBrowserHistoryStore(fileURL: fileURL)
        XCTAssertNotNil(store.recordVisit(visit("https://example.com/", at: now)))
        await store.flush()
        let status = await store.storageStatus()
        XCTAssertTrue(status.isPersistent)
        let backup = try XCTUnwrap(status.unreadableBackupURL)
        XCTAssertEqual(try scalar(backup, "PRAGMA user_version"), -1)
        XCTAssertEqual(try scalar(backup, "SELECT x FROM other"), 7)
        XCTAssertEqual(try scalar(fileURL, "PRAGMA user_version"), Int64(WebBrowserHistoryDatabase.migrations.count))
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 1)
    }

    func testMigratingANegativeSchemaVersionThrows() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        try database.execute("PRAGMA user_version = -3")
        XCTAssertThrowsError(try database.migrate(WebBrowserHistoryDatabase.migrations)) { error in
            guard case SQLiteError.invalidSchemaVersion(-3)? = error as? SQLiteError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try database.userVersion(), -3)
    }

    func testMigrationsApplyTogetherOrNotAtAll() throws {
        let database = try SQLiteDatabase(path: ":memory:")
        struct Failed: Error {}
        XCTAssertThrowsError(try database.migrate([
            { try $0.execute("CREATE TABLE first (x)") },
            { _ in throw Failed() },
        ]))
        XCTAssertEqual(try database.userVersion(), 0)
        XCTAssertNil(try database.scalarInt64("SELECT 1 FROM sqlite_master WHERE name = 'first'"))
    }

    @MainActor
    /// After a downgrade the newer build's file stays where it is, so that build still finds its
    /// history when the user upgrades again; this session keeps history in memory.
    func testDatabaseFromANewerBuildIsLeftAlone() async throws {
        let fileURL = try makeFileURL()
        do {
            let newer = try SQLiteDatabase(path: fileURL.path)
            try newer.execute("CREATE TABLE future (x); INSERT INTO future VALUES (1); PRAGMA user_version = 99")
        }

        let store = WebBrowserHistoryStore(fileURL: fileURL)
        XCTAssertNotNil(store.recordVisit(visit("https://example.com/", .typed, at: Date())))
        await store.flush()
        let status = await store.storageStatus()
        XCTAssertNil(status.unreadableBackupURL)
        XCTAssertFalse(status.isPersistent)
        XCTAssertEqual(try scalar(fileURL, "PRAGMA user_version"), 99)
        XCTAssertEqual(try scalar(fileURL, "SELECT x FROM future"), 1)
        let days = await store.historyDays()
        XCTAssertEqual(days.flatMap(\.entries).map(\.url.absoluteString), ["https://example.com/"])
    }
}
