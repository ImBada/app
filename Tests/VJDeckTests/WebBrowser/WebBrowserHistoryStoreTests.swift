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
        let id = try XCTUnwrap(store.recordVisit(visit("https://vimeo.com/123", .typed, at: time, title: "Clip")))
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
        XCTAssertEqual(try scalar(fileURL, "SELECT transition FROM visits WHERE id = ?1", [.integer(id)]),
                       Int64(WebBrowserHistoryTransition.typed.rawValue))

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
    func testVisitCountFollowsTransitionsUpdatesAndRemovals() async throws {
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
        XCTAssertEqual(try scalar(fileURL, "SELECT from_visit_id FROM visits WHERE id = ?1", [.integer(typed)]), back)

        store.updateTransition(.spa, forVisit: reload)
        await store.flush()
        XCTAssertEqual(try pages(fileURL).map(\.visitCount), [3])

        store.updateTransition(.redirect, forVisit: link)
        await store.flush()
        XCTAssertEqual(try pages(fileURL).map(\.visitCount), [2])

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
        XCTAssertEqual(row.visitCount, 1)
        XCTAssertEqual(row.lastVisitTime, milliseconds(time.addingTimeInterval(1)))

        store.removeVisit(reload)
        store.removeVisit(9999) // unknown ids are ignored
        await store.flush()
        XCTAssertTrue(try pages(fileURL).isEmpty)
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
    func testVisitIDsContinueAfterReopenWithoutReusingDeletedIDs() async throws {
        let fileURL = try makeFileURL()
        let store = WebBrowserHistoryStore(fileURL: fileURL)
        let time = now
        let ids = (0..<3).compactMap { store.recordVisit(visit("https://example.com/\($0)", at: time.addingTimeInterval(Double($0)))) }
        XCTAssertEqual(ids, [1, 2, 3])
        store.removeVisit(3)
        await store.flush()

        let reopened = WebBrowserHistoryStore(fileURL: fileURL)
        XCTAssertEqual(reopened.recordVisit(visit("https://example.com/next", at: time)), 4)
        await reopened.flush()
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 3)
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
        let removed = await store.deleteSite("www.YouTube.com")
        XCTAssertEqual(removed, 4)
        XCTAssertEqual(try pages(fileURL).map(\.url), [
            "https://music.youtube.com/watch?v=BBB", "https://notyoutube.com/", "https://youtube.community/",
        ])
        XCTAssertEqual(try scalar(fileURL, "SELECT COUNT(*) FROM visits"), 3)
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
