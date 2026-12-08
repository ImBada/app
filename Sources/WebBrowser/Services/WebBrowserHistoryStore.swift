import Combine
import Foundation
import os

/// Web Browser visit history, kept in `BrowserHistory.sqlite` in Application Support.
///
/// Every database call runs in call order on a private serial queue. Recording calls return at
/// once: the store hands out visit ids itself, continuing from the largest id in the file. The
/// only wait on the calling thread is the first `recordVisit`, which waits for the file to open
/// if it has not yet (opening starts when the store is created).
@MainActor
final class WebBrowserHistoryStore: ObservableObject, WebBrowserHistoryRecording {
    static let shared = WebBrowserHistoryStore(fileURL: defaultFileURL)

    nonisolated static let fileName = "BrowserHistory.sqlite"
    private static let logger = Logger(subsystem: "VJDeck", category: "WebBrowserHistory")
    nonisolated static let defaultRetentionDays = 90
    /// Expired visits are pruned when the store opens and then at most this often.
    nonisolated static let pruneInterval: TimeInterval = 24 * 60 * 60

    nonisolated static let defaultFileURL: URL? = {
        #if VJDECK_TESTING
        return FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "VJDeck-WebBrowserHistory-Tests-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)",
                isDirectory: true
            )
            .appendingPathComponent(fileName)
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("VJDeck", isDirectory: true)
            .appendingPathComponent(fileName)
        #endif
    }()

    /// Bumped whenever history changes, so an open history list can reload.
    @Published private(set) var changeCount = 0

    /// When false, `recordVisit` records nothing and returns nil. Visits already recorded can
    /// still be updated or removed.
    var isRecordingEnabled = true
    /// Visits older than this many days are pruned.
    var retentionDays: Int

    private let database: WebBrowserHistoryDatabase
    private let queue = DispatchQueue(label: "com.bada.VJDeck.web-browser-history", qos: .utility)
    /// Left once the file is open and the visit id seed is known.
    private let openGroup = DispatchGroup()
    private var nextVisitID: Int64?
    private var lastPruneTime: Date

    /// Opens the history at `fileURL`, or keeps it in memory when `fileURL` is nil. Opening and
    /// the first prune run on the store's queue.
    init(fileURL: URL?, retentionDays: Int = WebBrowserHistoryStore.defaultRetentionDays, now: Date = Date()) {
        database = WebBrowserHistoryDatabase(fileURL: fileURL)
        self.retentionDays = retentionDays
        lastPruneTime = now
        let cutoff = Self.cutoff(now: now, retentionDays: retentionDays)
        openGroup.enter()
        // The first `recordVisit` may wait for this on the main thread, so it runs at the main
        // thread's priority. Pruning after it does not.
        queue.async(qos: .userInteractive, flags: .enforceQoS) { [database, openGroup] in
            database.open()
            openGroup.leave()
        }
        queue.async { [database, weak self] in
            if database.pruneVisits(before: cutoff) > 0 {
                Task { @MainActor in self?.noteChange() }
            }
        }
    }

    // MARK: - Recording

    @discardableResult
    func recordVisit(_ visit: WebBrowserHistoryVisit) -> Int64? {
        guard isRecordingEnabled, WebBrowserHistory.isRecordable(visit.url),
              let id = allocateVisitID() else { return nil }
        let url = WebBrowserHistory.urlWithoutFragment(visit.url)
        queue.async { [database] in
            database.recordVisit(
                id: id, url: url, title: visit.title, time: visit.time,
                transition: visit.transition, fromVisitID: visit.fromVisitID
            )
        }
        noteChange()
        pruneIfDue()
        return id
    }

    func updateTitle(_ title: String, forVisit visitID: Int64) {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        queue.async { [database] in database.updateTitle(title, forVisit: visitID) }
        noteChange()
    }

    func updateTransition(_ transition: WebBrowserHistoryTransition, forVisit visitID: Int64) {
        queue.async { [database] in database.updateTransition(transition, forVisit: visitID) }
        noteChange()
    }

    func removeVisit(_ visitID: Int64) {
        queue.async { [database] in database.removeVisit(visitID) }
        noteChange()
    }

    /// Nil while the database is still opening after a short wait (a locked file or WAL recovery);
    /// that visit is not recorded rather than holding the main thread for SQLite's busy timeout.
    private func allocateVisitID() -> Int64? {
        if nextVisitID == nil {
            guard openGroup.wait(timeout: .now() + .milliseconds(300)) == .success else {
                Self.logger.error("History database is still opening; a visit was not recorded")
                return nil
            }
            nextVisitID = database.nextVisitID
        }
        let id = nextVisitID ?? 1
        nextVisitID = id + 1
        return id
    }

    // MARK: - Reading

    /// Visits in `[start, end)` grouped into one entry per page per local day, days and entries
    /// most recent first. A non-empty `query` keeps pages whose title or URL contains it
    /// (case-insensitive for ASCII letters).
    func historyDays(
        from start: Date = .distantPast,
        to end: Date = .distantFuture,
        matching query: String = "",
        calendar: Calendar = .current
    ) async -> [WebBrowserHistoryDay] {
        pruneIfDue()
        return await onQueue { $0.historyDays(from: start, to: end, matching: query, calendar: calendar) }
    }

    // MARK: - Deleting

    /// Deletes a page's visits in `[start, end)` (all of them by default), and the page when none
    /// are left. Returns the number of visits deleted.
    @discardableResult
    func deleteVisits(ofPage pageID: Int64, from start: Date = .distantPast, to end: Date = .distantFuture) async -> Int {
        await changing { $0.deleteVisits(ofPage: pageID, from: start, to: end) }
    }

    /// Deletes the visits one history row stands for: its page on its day.
    @discardableResult
    func deleteEntry(_ entry: WebBrowserHistoryEntry, calendar: Calendar = .current) async -> Int {
        let end = calendar.date(byAdding: .day, value: 1, to: entry.day) ?? entry.day.addingTimeInterval(24 * 60 * 60)
        return await deleteVisits(ofPage: entry.pageID, from: entry.day, to: end)
    }

    /// Deletes every page on `host` and its visits. `www.` is ignored on both sides, so
    /// `youtube.com` and `www.youtube.com` are the same site; other subdomains are not.
    @discardableResult
    func deleteSite(_ host: String) async -> Int {
        await changing { $0.deleteSite(host) }
    }

    /// Deletes visits in `[start, end)` and the pages left without visits.
    @discardableResult
    func deleteVisits(from start: Date, to end: Date) async -> Int {
        await changing { $0.deleteVisits(from: start, to: end) }
    }

    /// Clears the last hour, today, or everything.
    @discardableResult
    func clear(_ range: WebBrowserHistoryClearRange, now: Date = Date(), calendar: Calendar = .current) async -> Int {
        if range == .all { return await deleteAll() }
        let interval = range.interval(now: now, calendar: calendar)
        return await deleteVisits(from: interval.start, to: interval.end)
    }

    @discardableResult
    func deleteAll() async -> Int {
        await changing { $0.deleteAll() }
    }

    // MARK: - Retention

    /// Deletes visits older than `retentionDays` before `now` and the pages left without visits.
    @discardableResult
    func pruneExpired(now: Date = Date()) async -> Int {
        lastPruneTime = max(lastPruneTime, now)
        let cutoff = Self.cutoff(now: now, retentionDays: retentionDays)
        return await changing { $0.pruneVisits(before: cutoff) }
    }

    private func pruneIfDue() {
        let now = Date()
        guard now.timeIntervalSince(lastPruneTime) >= Self.pruneInterval else { return }
        lastPruneTime = now
        Task { await pruneExpired(now: now) }
    }

    private static func cutoff(now: Date, retentionDays: Int) -> Date {
        now.addingTimeInterval(-Double(max(1, retentionDays)) * 24 * 60 * 60)
    }

    // MARK: - Queue

    /// Waits until every call made before it has reached the database.
    func flush() async {
        await onQueue { _ in }
    }

    /// Whether history is kept in the file (false when it could not be opened and lives in
    /// memory), and where an unusable file was moved when the store opened.
    func storageStatus() async -> (isPersistent: Bool, unreadableBackupURL: URL?) {
        await onQueue { ($0.isPersistent, $0.unreadableBackupURL) }
    }

    private func noteChange() {
        changeCount &+= 1
    }

    private func changing(_ work: @escaping @Sendable (WebBrowserHistoryDatabase) -> Int) async -> Int {
        let removed = await onQueue(work)
        if removed > 0 { noteChange() }
        return removed
    }

    private func onQueue<Result>(_ work: @escaping @Sendable (WebBrowserHistoryDatabase) -> Result) async -> Result {
        let database = database
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work(database))
            }
        }
    }
}
