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
                CREATE INDEX visits_from_visit_id ON visits (from_visit_id);
                -- A deleted visit's followers link to its own previous visit, as in Chrome, or to
                -- nothing when that one is gone too. Covers every way visits are deleted.
                CREATE TRIGGER visits_relink_after_delete AFTER DELETE ON visits BEGIN
                    UPDATE visits SET from_visit_id = (SELECT id FROM visits WHERE id = OLD.from_visit_id)
                    WHERE from_visit_id = OLD.id;
                END;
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
        let deadline = ProcessInfo.processInfo.systemUptime + Self.openBudget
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

    /// An exclusive `flock` on `<file>.lock`, or nil when another process holds it past `deadline`
    /// (a `ProcessInfo.systemUptime` value).
    private static func lockOpening(_ url: URL, until deadline: TimeInterval) -> Int32? {
        let descriptor = Darwin.open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            logger.error("History open lock could not be created (errno \(errno, privacy: .public))")
            return nil
        }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            let canWait = errno == EWOULDBLOCK || errno == EINTR
            if canWait, remaining > 0 { Thread.sleep(forTimeInterval: min(0.02, remaining)) }
            // Tried again only while time is left after the sleep.
            guard canWait, ProcessInfo.processInfo.systemUptime < deadline else {
                close(descriptor)
                return nil
            }
        }
        return descriptor
    }

    /// SQLite does not wait on every lock: a connection switching a new file to WAL while another
    /// creates the schema gets `SQLITE_BUSY` at once. Such an open is tried again until `deadline`,
    /// and SQLite's own waits are kept inside it too, before history falls back to memory. Runs on
    /// the database queue, never the main thread.
    private static func openPreparedWaitingIfBusy(_ url: URL, until deadline: TimeInterval) throws -> SQLiteDatabase {
        while true {
            do {
                let database = try openPrepared(url, until: deadline)
                try database.execute("PRAGMA busy_timeout = 2000")
                return database
            } catch let error as SQLiteError where error.code == SQLITE_BUSY {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining > 0 { Thread.sleep(forTimeInterval: min(0.05, remaining)) }
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw error }
            }
        }
    }

    private static func openPrepared(_ url: URL, until deadline: TimeInterval) throws -> SQLiteDatabase {
        let database = try SQLiteDatabase(path: url.path)
        database.waitWhileBusy(until: deadline)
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
        // later, and a damaged index entry silently hides a visit from date queries.
        // integrity_check (unlike quick_check) also compares every index with its table; it takes
        // well under a second for 100,000 visits.
        let check = try database.query("PRAGMA integrity_check(1)") { $0.text(0) }.first ?? nil
        guard check == "ok" else {
            throw SQLiteError.sqlite(code: SQLITE_CORRUPT, message: "integrity_check: \(check ?? "no result")")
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
            try database.run("""
                INSERT INTO pages (url, match_key, title, visit_count, last_visit_time)
                VALUES (?1, ?2, ?3, ?4, ?5)
                ON CONFLICT (match_key) DO UPDATE SET
                    url = excluded.url,
                    title = CASE WHEN excluded.title = '' THEN pages.title ELSE excluded.title END,
                    visit_count = pages.visit_count + excluded.visit_count,
                    last_visit_time = MAX(pages.last_visit_time, excluded.last_visit_time)
                """, [
                    .text(url.absoluteString), .text(matchKey), .text(usableTitle),
                    .int(transition.countsTowardVisitCount ? 1 : 0), .integer(milliseconds),
                ])
            guard let pageID = try database.scalarInt64("SELECT id FROM pages WHERE match_key = ?1", [.text(matchKey)]) else {
                return nil
            }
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
            // A visit recorded with an earlier time than the page's latest does not rename it.
            try Self.refreshPageDetails(pageID, in: database)
            return visitID
        }
    }

    func updateTitle(_ title: String, forVisit visitID: Int64) {
        guard !Self.isBlank(title) else { return }
        write("update a title") { database in
            guard let pageID = try database.scalarInt64("SELECT page_id FROM visits WHERE id = ?1", [.integer(visitID)]) else {
                return
            }
            try database.run("UPDATE visits SET title = ?1 WHERE id = ?2", [.text(title), .integer(visitID)])
            try Self.refreshPageDetails(pageID, in: database)
        }
    }

    func updateTransition(_ transition: WebBrowserHistoryTransition, forVisit visitID: Int64) {
        write("update a transition") { database in
            guard let pageID = try database.scalarInt64("SELECT page_id FROM visits WHERE id = ?1", [.integer(visitID)]) else {
                return
            }
            try database.run("UPDATE visits SET transition = ?1 WHERE id = ?2", [.int(transition.rawValue), .integer(visitID)])
            try Self.refreshPages([pageID], in: database)
        }
    }

    func removeVisit(_ visitID: Int64) {
        write("remove a visit") { database in
            guard let pageID = try database.scalarInt64("SELECT page_id FROM visits WHERE id = ?1", [.integer(visitID)]) else {
                return
            }
            try database.run("DELETE FROM visits WHERE id = ?1", [.integer(visitID)])
            try Self.refreshPages([pageID], in: database)
        }
    }

    // MARK: - Reading

    /// Visits in `[start, end)`, one entry per page per local day, days and entries most recent
    /// first, keeping those whose title or address contains `query`. An entry shows what its own
    /// visits saw: the latest one's address and the latest title among them, or, when none had a
    /// title, the latest title of an earlier visit of the page made at or after `retainedSince`.
    /// It never shows an address or title from a later day.
    func historyDays(
        from start: Date,
        to end: Date,
        matching query: String,
        retainedSince: Date = .distantPast,
        calendar: Calendar
    ) -> [WebBrowserHistoryDay] {
        guard let connection else { return [] }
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
                Row(
                    pageID: statement.int64(0),
                    time: Self.date(milliseconds: statement.int64(1)),
                    url: statement.text(2) ?? "",
                    title: statement.text(3) ?? ""
                )
            }
        } catch {
            Self.logger.error("Could not read history: \(error.localizedDescription, privacy: .public)")
            return []
        }

        // Rows come newest first, so an entry's first row gives its address and last visit time.
        var groups: [(day: Date, entries: [Entry])] = []
        var positions: [Int64: Int] = [:]
        for row in rows {
            let day = calendar.startOfDay(for: row.time)
            if groups.last?.day != day {
                groups.append((day, []))
                positions = [:]
            }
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
        for group in groups {
            var entries: [WebBrowserHistoryEntry] = []
            for var entry in group.entries {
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

    @discardableResult
    func deleteAll() -> Int {
        write("delete all history", default: 0) { database in
            let removed = try database.run("DELETE FROM visits")
            try database.run("DELETE FROM pages")
            return removed
        }
    }

    /// Deletes visits older than `cutoff` and every page left without visits.
    @discardableResult
    func pruneVisits(before cutoff: Date) -> Int {
        let removed = deleteVisits(
            where: "visit_time < ?1", [.integer(Self.milliseconds(cutoff))], action: "prune expired visits"
        )
        write("remove orphan pages") { database in
            try database.run("DELETE FROM pages WHERE NOT EXISTS (SELECT 1 FROM visits WHERE visits.page_id = pages.id)")
        }
        return removed
    }

    private func deleteVisits(where condition: String, _ values: [SQLiteValue], action: String) -> Int {
        write(action, default: 0) { database in
            let pageIDs = try database.query("SELECT DISTINCT page_id FROM visits WHERE \(condition)", values) { $0.int64(0) }
            guard !pageIDs.isEmpty else { return 0 }
            let removed = try database.run("DELETE FROM visits WHERE \(condition)", values)
            try Self.refreshPages(pageIDs, in: database)
            return removed
        }
    }

    // MARK: - Helpers

    /// Recounts each page's visit count and last visit time from its visits, and deletes pages
    /// left with none.
    private static func refreshPages(_ pageIDs: [Int64], in database: SQLiteDatabase) throws {
        let update = try database.prepare("""
            UPDATE pages SET
                visit_count = (SELECT COUNT(*) FROM visits WHERE page_id = ?1 AND transition IN (\(countedTransitions))),
                last_visit_time = COALESCE((SELECT MAX(visit_time) FROM visits WHERE page_id = ?1), last_visit_time)
            WHERE id = ?1
            """)
        let deleteOrphan = try database.prepare(
            "DELETE FROM pages WHERE id = ?1 AND NOT EXISTS (SELECT 1 FROM visits WHERE page_id = ?1)"
        )
        for pageID in pageIDs {
            try update.bind([.integer(pageID)])
            while try update.step() {}
            try deleteOrphan.bind([.integer(pageID)])
            while try deleteOrphan.step() {}
            try refreshPageDetails(pageID, in: database)
        }
    }

    /// Sets the page's address to its latest visit's, and its title to the latest title one of its
    /// visits saw, so deleting visits takes their address and title away too.
    private static func refreshPageDetails(_ pageID: Int64, in database: SQLiteDatabase) throws {
        try database.run("""
            UPDATE pages SET
                url = COALESCE(
                    (SELECT url FROM visits WHERE page_id = ?1 ORDER BY visit_time DESC, id DESC LIMIT 1), url),
                title = COALESCE(
                    (SELECT title FROM visits WHERE page_id = ?1 AND title <> ''
                     ORDER BY visit_time DESC, id DESC LIMIT 1), '')
            WHERE id = ?1
            """, [.integer(pageID)])
    }

    private func write(_ action: String, _ body: (SQLiteDatabase) throws -> Void) {
        write(action, default: ()) { try body($0) }
    }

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
