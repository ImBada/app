import Foundation
import os
import SQLite3

/// The Web Browser history database. `WebBrowserHistoryStore` owns one and calls it only on its
/// serial queue, so nothing here is locked.
///
/// Times are stored as INTEGER milliseconds since 1970-01-01 UTC
/// (`datetime(visit_time / 1000, 'unixepoch')` reads one in the sqlite3 shell).
/// `pages.visit_count` is always the number of that page's stored visits whose transition
/// `countsTowardVisitCount`; it is recounted whenever visits of the page change.
final class WebBrowserHistoryDatabase: @unchecked Sendable {
    private static let logger = Logger(subsystem: "VJDeck", category: "WebBrowserHistory")

    /// Migration `n` moves `PRAGMA user_version` from `n` to `n + 1`. Released migrations never
    /// change; add a new one instead.
    static let migrations: [(SQLiteDatabase) throws -> Void] = [
        { database in
            try database.execute("""
                CREATE TABLE pages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    url TEXT NOT NULL,
                    match_key TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL DEFAULT '',
                    visit_count INTEGER NOT NULL DEFAULT 0,
                    last_visit_time INTEGER NOT NULL
                );
                CREATE TABLE visits (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    page_id INTEGER NOT NULL,
                    visit_time INTEGER NOT NULL,
                    transition INTEGER NOT NULL,
                    from_visit_id INTEGER,
                    -- The address and title this visit saw. The page shows its latest visit's
                    -- address and title, rebuilt from the visits left whenever some are deleted.
                    url TEXT NOT NULL,
                    title TEXT NOT NULL DEFAULT ''
                );
                CREATE INDEX visits_visit_time ON visits (visit_time);
                CREATE INDEX visits_page_id ON visits (page_id, visit_time);
                CREATE INDEX pages_last_visit_time ON pages (last_visit_time);
                """)
        },
    ]

    /// Transition values that add to a page's visit count, as an SQL list.
    private static let countedTransitions: String = WebBrowserHistoryTransition.allCases
        .filter(\.countsTowardVisitCount)
        .map { String($0.rawValue) }
        .joined(separator: ", ")

    let fileURL: URL?
    private var connection: SQLiteDatabase?
    /// False when the file could not be used and history lives in memory for this session.
    private(set) var isPersistent = false
    /// Where an unusable file was moved when this database opened.
    private(set) var unreadableBackupURL: URL?

    init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    // MARK: - Opening

    /// Opens the file, creating or migrating its schema. A file that is not a database, is
    /// damaged, or is an SQLite file that is not ours is renamed aside and replaced with a new one.
    /// Other failures leave the file alone and keep history in memory for this session: busy, no
    /// space, no permission, a file from a newer build (an older build after a downgrade must not
    /// hide history the newer one still reads), and a migration of our own file that failed.
    func open() {
        if let fileURL {
            openFile(fileURL)
        }
        if connection == nil {
            openInMemory()
        }
    }

    /// How long opening may wait on other connections in all: for the open lock, and for SQLite.
    private static let openBudget: TimeInterval = 2

    private func openFile(_ url: URL) {
        let deadline = Date().addingTimeInterval(Self.openBudget)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            Self.logger.error("History folder could not be created: \(error.localizedDescription, privacy: .public)")
            return
        }
        // Two VJDeck processes (a Debug and a release build share the file) must not both set an
        // unusable file aside: the second would move the first one's new, open database. Checking,
        // setting aside and replacing therefore run under one lock, and the second process checks
        // again once it has the lock.
        guard let lock = Self.lockOpening(url, until: deadline) else {
            Self.logger.error("History database is being opened by another process")
            return
        }
        defer {
            flock(lock, LOCK_UN)
            close(lock)
        }
        if Self.hasForeignHeader(url) {
            // SQLite resets a `-wal` file it cannot read as soon as it opens the database, so a
            // file that is plainly not one is moved before SQLite touches it.
            Self.logger.error("History file is not an SQLite database; keeping it aside")
        } else {
            do {
                connection = try Self.openPreparedWaitingIfBusy(url, until: deadline)
                isPersistent = true
                return
            } catch let error as SQLiteError where Self.shouldSetAside(error) {
                connection = nil
                Self.logger.error("History database is unusable (\(error.description, privacy: .public)); keeping it aside")
            } catch {
                Self.logger.error("History database could not be opened: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        guard let backup = Self.moveAside(url) else { return }
        unreadableBackupURL = backup
        Self.logger.error("Unusable history database kept at \(backup.path, privacy: .public)")
        do {
            connection = try Self.openPreparedWaitingIfBusy(url, until: deadline)
            isPersistent = true
        } catch {
            Self.logger.error("New history database could not be created: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func openInMemory() {
        do {
            let database = try SQLiteDatabase(path: ":memory:")
            try database.migrate(Self.migrations)
            connection = database
            isPersistent = false
        } catch {
            Self.logger.error("In-memory history database failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// An exclusive `flock` on `<file>.lock`, or nil when another process holds it past `deadline`.
    private static func lockOpening(_ url: URL, until deadline: Date) -> Int32? {
        let descriptor = Darwin.open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            logger.error("History open lock could not be created (errno \(errno, privacy: .public))")
            return nil
        }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline else {
                close(descriptor)
                return nil
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return descriptor
    }

    /// SQLite does not wait on every lock: a connection switching a new file to WAL while another
    /// creates the schema gets `SQLITE_BUSY` at once. Such an open is tried again until `deadline`
    /// before history falls back to memory. Runs on the database queue, never the main thread.
    private static func openPreparedWaitingIfBusy(_ url: URL, until deadline: Date) throws -> SQLiteDatabase {
        while true {
            do {
                return try openPrepared(url)
            } catch let error as SQLiteError where error.code == SQLITE_BUSY && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    private static func openPrepared(_ url: URL) throws -> SQLiteDatabase {
        let database = try SQLiteDatabase(path: url.path)
        try database.execute("PRAGMA busy_timeout = 2000")
        if !(try database.enableWriteAheadLog()) {
            logger.error("History database is not in WAL mode")
        }
        try database.execute("PRAGMA synchronous = NORMAL")
        let version = try database.userVersion()
        do {
            try database.migrate(migrations)
        } catch let error as SQLiteError where version > 0 && !error.isCorruption && error.code != SQLITE_BUSY {
            // Our own file: from a newer build, or a migration that failed. Never set it aside.
            // Busy goes to the caller, which tries again.
            throw KeptFileError(underlying: error)
        }
        // Read every column the store uses, so a damaged file, or tables of the same name with
        // other columns, fails here (and is set aside) rather than on the first write.
        _ = try database.scalarInt64("SELECT id, page_id, visit_time, transition, from_visit_id, url, title FROM visits LIMIT 1")
        _ = try database.scalarInt64("SELECT id, url, match_key, title, visit_count, last_visit_time FROM pages LIMIT 1")
        // A damaged page deep inside a table passes those reads and would leave history empty
        // later; quick_check reads every page once (about 20 ms for 100,000 visits, off the main
        // thread). The slower integrity_check, which also compares indexes with tables, is not run.
        let check = try database.query("PRAGMA quick_check(1)") { $0.text(0) }.first ?? nil
        guard check == "ok" else {
            throw SQLiteError.sqlite(code: SQLITE_CORRUPT, message: "quick_check: \(check ?? "no result")")
        }
        return database
    }

    /// Whether `url` holds data that does not start with SQLite's file header. A missing or empty
    /// file is a new database, not a foreign one.
    private static func hasForeignHeader(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 16), !header.isEmpty else { return false }
        return header != Data("SQLite format 3\0".utf8)
    }

    /// A file this build cannot use as history, as opposed to one it cannot reach right now.
    /// `SQLITE_ERROR` here means the schema is not ours (a missing or clashing table), and so does
    /// a negative `user_version`, which no build of ours writes; errors from migrating our own
    /// versioned file arrive as `KeptFileError` instead.
    private static func shouldSetAside(_ error: SQLiteError) -> Bool {
        if case .invalidSchemaVersion = error { return true }
        return error.isCorruption || error.code == SQLITE_ERROR
    }

    /// Our own history file that this build cannot use; it stays where it is.
    private struct KeptFileError: LocalizedError {
        let underlying: SQLiteError
        var errorDescription: String? { "History database kept as it is: \(underlying.description)" }
    }

    /// Renames the database and its `-wal`/`-shm` files to `<name>.unreadable-<time>.<ext>`.
    /// Returns the new main file URL, or nil when the file could not be moved (all moves undone).
    static func moveAside(_ url: URL) -> URL? {
        let fileManager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let pathExtension = url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())

        var backup = directory.appendingPathComponent("\(base).unreadable-\(stamp)\(pathExtension)")
        var attempt = 2
        while fileManager.fileExists(atPath: backup.path) {
            backup = directory.appendingPathComponent("\(base).unreadable-\(stamp)-\(attempt)\(pathExtension)")
            attempt += 1
        }

        var moved: [(from: String, to: String)] = []
        for suffix in ["", "-wal", "-shm"] {
            let source = url.path + suffix
            guard fileManager.fileExists(atPath: source) else { continue }
            let destination = backup.path + suffix
            do {
                try fileManager.moveItem(atPath: source, toPath: destination)
                moved.append((source, destination))
            } catch {
                logger.error("Could not move \(source, privacy: .public) aside: \(error.localizedDescription, privacy: .public)")
                for item in moved.reversed() {
                    try? fileManager.moveItem(atPath: item.to, toPath: item.from)
                }
                return nil
            }
        }
        return moved.isEmpty ? nil : backup
    }

    // MARK: - Recording

    /// Records a visit and returns the `visits.id` SQLite gave it, or nil when it was not written.
    /// The id comes from AUTOINCREMENT, so it is never one a deleted visit or another instance
    /// writing the same file has used.
    @discardableResult
    func recordVisit(url: URL, title: String?, time: Date, transition: WebBrowserHistoryTransition, fromVisitID: Int64?) -> Int64? {
        let matchKey = WebBrowserBookmark.matchKey(for: url)
        let usableTitle = title.flatMap { Self.isBlank($0) ? nil : $0 } ?? ""
        let milliseconds = Self.milliseconds(time)
        return write("record a visit", default: nil) { database -> Int64? in
            // The page takes the visit's address and title only when the visit is its newest, so a
            // visit recorded with an earlier time (the clock set back) never renames it. RETURNING
            // gives the page's id and newest time without another lookup.
            let page = try database.query("""
                INSERT INTO pages (url, match_key, title, visit_count, last_visit_time)
                VALUES (?1, ?2, ?3, ?4, ?5)
                ON CONFLICT (match_key) DO UPDATE SET
                    url = CASE WHEN excluded.last_visit_time >= pages.last_visit_time
                        THEN excluded.url ELSE pages.url END,
                    title = CASE WHEN excluded.title <> ''
                        AND (excluded.last_visit_time >= pages.last_visit_time OR pages.title = '')
                        THEN excluded.title ELSE pages.title END,
                    visit_count = pages.visit_count + excluded.visit_count,
                    last_visit_time = MAX(pages.last_visit_time, excluded.last_visit_time)
                RETURNING id, last_visit_time
                """, [
                    .text(url.absoluteString), .text(matchKey), .text(usableTitle),
                    .int(transition.countsTowardVisitCount ? 1 : 0), .integer(milliseconds),
                ]) { (id: $0.int64(0), lastVisitTime: $0.int64(1)) }.first
            guard let pageID = page?.id else { return nil }
            // A previous visit deleted since (history cleared, pruned) leaves the link empty.
            try database.run("""
                INSERT INTO visits (page_id, visit_time, transition, from_visit_id, url, title)
                VALUES (?1, ?2, ?3, (SELECT id FROM visits WHERE id = ?4), ?5, ?6)
                """, [
                    .integer(pageID), .integer(milliseconds),
                    .int(transition.rawValue), .optionalInteger(fromVisitID),
                    .text(url.absoluteString), .text(usableTitle),
                ])
            let visitID = database.lastInsertRowID
            // Only with the clock set back: a titled visit older than the page's newest may still
            // be the newest one with a title.
            if let page, page.lastVisitTime > milliseconds, !usableTitle.isEmpty {
                try Self.refreshPageDetails(pageID, in: database)
            }
            return visitID
        }
    }

    enum TitleUpdate {
        case changed
        /// The visit has this title already, or the write failed.
        case unchanged
        /// The visit was deleted since (history cleared, pruned).
        case visitGone
    }

    @discardableResult
    func updateTitle(_ title: String, forVisit visitID: Int64) -> TitleUpdate {
        guard !Self.isBlank(title) else { return .unchanged }
        return write("update a title", default: .unchanged) { database in
            guard let pageID = try database.scalarInt64("SELECT page_id FROM visits WHERE id = ?1", [.integer(visitID)]) else {
                return .visitGone
            }
            try database.run(
                "UPDATE visits SET title = ?1 WHERE id = ?2 AND title IS NOT ?1", [.text(title), .integer(visitID)]
            )
            guard database.changes > 0 else { return .unchanged }
            try Self.refreshPageDetails(pageID, in: database)
            return .changed
        }
    }

    /// Returns whether the visit was there to remove.
    @discardableResult
    func removeVisit(_ visitID: Int64) -> Bool {
        write("remove a visit", default: false) { database in
            guard let pageID = try database.scalarInt64("SELECT page_id FROM visits WHERE id = ?1", [.integer(visitID)]) else {
                return false
            }
            try database.run("DELETE FROM visits WHERE id = ?1", [.integer(visitID)])
            try Self.refreshPages([pageID], in: database)
            return true
        }
    }

    // MARK: - Reading

    /// Visits in `[start, end)`, one entry per page per local day, days and entries most recent
    /// first, keeping those whose title or address contains `query`. An entry shows what its own
    /// visits saw: the latest one's address and the latest title among them, or, when none had a
    /// title, the latest title of an earlier visit of the page made at or after `retainedSince`.
    /// It never shows an address or title from a later day.
    ///
    /// `shouldStop` is checked as the rows are read and grouped; when it returns true the read
    /// ends early with an incomplete result, which the caller drops.
    func historyDays(
        from start: Date,
        to end: Date,
        matching query: String,
        retainedSince: Date = .distantPast,
        calendar: Calendar,
        shouldStop: () -> Bool = { false }
    ) -> [WebBrowserHistoryDay] {
        guard let connection else { return [] }
        /// Checked once per this many rows: often enough to stop a long read soon, rarely enough
        /// to cost nothing.
        let stopCheckInterval = 256
        var rowsRead = 0
        struct Row {
            let pageID: Int64
            let time: Date
            let url: String
            let title: String
        }
        struct Entry {
            let pageID: Int64
            let url: URL
            var title: String
            let day: Date
            let lastVisitTime: Date
            var visitCount: Int
        }
        let rows: [Row]
        do {
            rows = try connection.query("""
                SELECT page_id, visit_time, url, title FROM visits
                WHERE visit_time >= ?1 AND visit_time < ?2
                ORDER BY visit_time DESC, id DESC
                """, [.integer(Self.milliseconds(start)), .integer(Self.milliseconds(end))]
            ) { statement in
                rowsRead += 1
                if rowsRead % stopCheckInterval == 0, shouldStop() { throw CancellationError() }
                return Row(
                    pageID: statement.int64(0),
                    time: Self.date(milliseconds: statement.int64(1)),
                    url: statement.text(2) ?? "",
                    title: statement.text(3) ?? ""
                )
            }
        } catch is CancellationError {
            return []
        } catch {
            Self.logger.error("Could not read history: \(error.localizedDescription, privacy: .public)")
            return []
        }

        // Rows come newest first, so an entry's first row gives its address and last visit time,
        // and one day's rows come together: its interval is looked up once, not per row.
        var groups: [(day: Date, entries: [Entry])] = []
        var positions: [Int64: Int] = [:]
        var currentDay: DateInterval?
        for (index, row) in rows.enumerated() {
            if index % stopCheckInterval == stopCheckInterval - 1, shouldStop() { return [] }
            if currentDay.map({ row.time >= $0.start && row.time < $0.end }) != true {
                let start = calendar.startOfDay(for: row.time)
                currentDay = calendar.dateInterval(of: .day, for: row.time)
                    ?? DateInterval(start: start, duration: 24 * 60 * 60)
                groups.append((start, []))
                positions = [:]
            }
            let day = groups[groups.count - 1].day
            let dayIndex = groups.count - 1
            if let position = positions[row.pageID] {
                groups[dayIndex].entries[position].visitCount += 1
                if groups[dayIndex].entries[position].title.isEmpty {
                    groups[dayIndex].entries[position].title = row.title
                }
            } else if let url = URL(string: row.url) {
                positions[row.pageID] = groups[dayIndex].entries.count
                groups[dayIndex].entries.append(Entry(
                    pageID: row.pageID, url: url, title: row.title, day: day,
                    lastVisitTime: row.time, visitCount: 1
                ))
            }
        }

        let earlierTitle = try? connection.prepare("""
            SELECT title FROM visits
            WHERE page_id = ?1 AND title <> '' AND visit_time >= ?2 AND visit_time <= ?3
            ORDER BY visit_time DESC, id DESC LIMIT 1
            """)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var days: [WebBrowserHistoryDay] = []
        var entriesChecked = 0
        for group in groups {
            if shouldStop() { return [] }
            var entries: [WebBrowserHistoryEntry] = []
            for var entry in group.entries {
                entriesChecked += 1
                if entriesChecked % stopCheckInterval == 0, shouldStop() { return [] }
                if entry.title.isEmpty, let earlierTitle {
                    try? earlierTitle.bind([
                        .integer(entry.pageID), .integer(Self.milliseconds(retainedSince)),
                        .integer(Self.milliseconds(entry.lastVisitTime)),
                    ])
                    if (try? earlierTitle.step()) == true { entry.title = earlierTitle.text(0) ?? "" }
                }
                if !needle.isEmpty,
                   !entry.title.localizedCaseInsensitiveContains(needle),
                   !entry.url.absoluteString.localizedCaseInsensitiveContains(needle) {
                    continue
                }
                entries.append(WebBrowserHistoryEntry(
                    pageID: entry.pageID, url: entry.url, title: entry.title, day: entry.day,
                    lastVisitTime: entry.lastVisitTime, visitCount: entry.visitCount
                ))
            }
            if !entries.isEmpty { days.append(WebBrowserHistoryDay(day: group.day, entries: entries)) }
        }
        return days
    }

    // MARK: - Deleting

    /// Deletes a page's visits in `[start, end)`, and the page when none are left.
    @discardableResult
    func deleteVisits(ofPage pageID: Int64, from start: Date, to end: Date) -> Int {
        deleteVisits(
            where: "page_id = ?1 AND visit_time >= ?2 AND visit_time < ?3",
            [.integer(pageID), .integer(Self.milliseconds(start)), .integer(Self.milliseconds(end))],
            action: "delete a page's visits"
        )
    }

    /// Deletes visits in `[start, end)`, and the pages left without visits.
    @discardableResult
    func deleteVisits(from start: Date, to end: Date) -> Int {
        deleteVisits(
            where: "visit_time >= ?1 AND visit_time < ?2",
            [.integer(Self.milliseconds(start)), .integer(Self.milliseconds(end))],
            action: "delete visits in a period"
        )
    }

    /// Deletes every page on the site of `url` (its host with or without `www.`, any scheme or
    /// port) and their visits. The host is read as `matchKey` reads it, so the keys it is compared
    /// with start the same way, an IPv6 address or an international name included.
    @discardableResult
    func deleteSite(of url: URL) -> Int {
        guard var bare = WebBrowserBookmark.matchKeyHost(for: url) else { return 0 }
        if bare.hasPrefix("www.") { bare.removeFirst(4) }
        guard !bare.isEmpty else { return 0 }
        // Only hosts that are `bare` once their own `www.` is dropped: for `www.www.example.com`
        // that is `www.www.example.com` alone, never `www.example.com` (the site `example.com`).
        // match_key starts with the lowercased host, then ":port", "/path", "?query", or nothing.
        var conditions: [String] = []
        var values: [SQLiteValue] = []
        for candidate in bare.hasPrefix("www.") ? ["www.\(bare)"] : [bare, "www.\(bare)"] {
            let base = values.count
            conditions.append(
                "match_key = ?\(base + 1) OR substr(match_key, 1, ?\(base + 2)) IN (?\(base + 3), ?\(base + 4), ?\(base + 5))"
            )
            values += [
                .text(candidate), .int(candidate.unicodeScalars.count + 1),
                .text(candidate + ":"), .text(candidate + "/"), .text(candidate + "?"),
            ]
        }
        let pageCondition = conditions.map { "(\($0))" }.joined(separator: " OR ")
        return write("delete a site", default: 0) { database in
            let removed = try database.run(
                "DELETE FROM visits WHERE page_id IN (SELECT id FROM pages WHERE \(pageCondition))", values
            )
            try database.run("DELETE FROM pages WHERE \(pageCondition)", values)
            return removed
        }
    }

    /// The time of the oldest visit at or after `cutoff`, or nil when there is none.
    func oldestVisitTime(since cutoff: Date) -> Date? {
        guard let milliseconds = try? connection?.scalarInt64(
            "SELECT MIN(visit_time) FROM visits WHERE visit_time >= ?1", [.integer(Self.milliseconds(cutoff))]
        ) else { return nil }
        return Self.date(milliseconds: milliseconds)
    }

    @discardableResult
    func deleteAll() -> Int {
        write("delete all history", default: 0) { database in
            let removed = try database.run("DELETE FROM visits")
            try database.run("DELETE FROM pages")
            return removed
        }
    }

    /// Deletes visits older than `cutoff` and the pages left without visits. With nothing expired
    /// it is one index probe.
    @discardableResult
    func pruneVisits(before cutoff: Date) -> Int {
        deleteVisits(where: "visit_time < ?1", [.integer(Self.milliseconds(cutoff))], action: "prune expired visits")
    }

    /// One pass over the visits to delete: a time range searches `visits_visit_time` (a separate
    /// `SELECT DISTINCT page_id` would scan all of `visits_page_id` instead, even with nothing to
    /// delete).
    private func deleteVisits(where condition: String, _ values: [SQLiteValue], action: String) -> Int {
        write(action, default: 0) { database in
            let pageIDs = try database.query("DELETE FROM visits WHERE \(condition) RETURNING page_id", values) { $0.int64(0) }
            guard !pageIDs.isEmpty else { return 0 }
            try Self.refreshPages(Array(Set(pageIDs)), in: database)
            return pageIDs.count
        }
    }

    // MARK: - Helpers

    /// Deletes each page left without visits, and rebuilds the others from their visits. One
    /// prepared statement of each kind serves every page.
    private static func refreshPages(_ pageIDs: [Int64], in database: SQLiteDatabase) throws {
        let deleteOrphan = try database.prepare(
            "DELETE FROM pages WHERE id = ?1 AND NOT EXISTS (SELECT 1 FROM visits WHERE page_id = ?1)"
        )
        let update = try database.prepare(pageRefreshSQL)
        for pageID in pageIDs {
            try deleteOrphan.bind([.integer(pageID)])
            while try deleteOrphan.step() {}
            if database.changes > 0 { continue }
            try update.bind([.integer(pageID)])
            while try update.step() {}
        }
    }

    /// Sets the page's address and title from its visits after one was recorded or retitled: two
    /// probes of the newest end of `visits_page_id`, never a count of the page's visits.
    private static func refreshPageDetails(_ pageID: Int64, in database: SQLiteDatabase) throws {
        try database.run("UPDATE pages SET \(pageDetailsSQL) WHERE id = ?1", [.integer(pageID)])
    }

    /// The latest visit's address, and the latest title one of the page's visits saw, so deleting
    /// visits takes their address and title away too.
    private static let pageDetailsSQL = """
        url = COALESCE(
            (SELECT url FROM visits WHERE page_id = ?1 ORDER BY visit_time DESC, id DESC LIMIT 1), url),
        title = COALESCE(
            (SELECT title FROM visits WHERE page_id = ?1 AND title <> ''
             ORDER BY visit_time DESC, id DESC LIMIT 1), '')
        """

    /// Rebuilds page `?1` from its visits after some were deleted.
    private static let pageRefreshSQL = """
        UPDATE pages SET
            visit_count = (SELECT COUNT(*) FROM visits WHERE page_id = ?1 AND transition IN (\(countedTransitions))),
            last_visit_time = COALESCE((SELECT MAX(visit_time) FROM visits WHERE page_id = ?1), last_visit_time),
            \(pageDetailsSQL)
        WHERE id = ?1
        """

    private func write<Result>(_ action: String, default fallback: Result, _ body: (SQLiteDatabase) throws -> Result) -> Result {
        guard let connection else { return fallback }
        do {
            return try connection.transaction { try body(connection) }
        } catch {
            Self.logger.error("Could not \(action, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return fallback
        }
    }

    /// Reads one value, for tests and diagnostics.
    func scalar(_ sql: String, _ values: [SQLiteValue] = []) -> Int64? {
        try? connection?.scalarInt64(sql, values)
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    static func date(milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

}
