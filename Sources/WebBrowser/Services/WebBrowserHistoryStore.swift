import Combine
import Foundation
import os

/// Web Browser visit history, kept in `BrowserHistory.sqlite` in Application Support.
///
/// Every database call runs in call order on a private serial queue, and nothing waits for it on
/// the calling thread: the file may be slow to open (locked by another instance, WAL recovery),
/// and a browser must not stall or drop visits for that. So `recordVisit` hands back a visit token
/// at once, counted per app session, and SQLite picks the row's `visits.id` when the insert runs.
/// Calls that name a visit translate its token on the queue.
@MainActor
final class WebBrowserHistoryStore: ObservableObject, WebBrowserHistoryRecording {
    static let shared: WebBrowserHistoryStore = {
        isSharedCreated = true
        return WebBrowserHistoryStore(fileURL: defaultFileURL)
    }()
    /// Lets quitting skip the drain when the browser never touched history this session, rather
    /// than open the file only to wait for nothing.
    private static var isSharedCreated = false

    nonisolated static let fileName = "BrowserHistory.sqlite"
    private static let logger = Logger(subsystem: "VJDeck", category: "WebBrowserHistory")
    nonisolated static let defaultRetentionDays = 90
    /// Expired visits are pruned when the store opens and then at most this often.
    nonisolated static let pruneInterval: TimeInterval = 24 * 60 * 60
    /// How long quitting waits for queued writes. A file stuck behind another process's lock
    /// must not hang quit; what has not reached it by then is lost.
    nonisolated static let terminationFlushTimeout: DispatchTimeInterval = .seconds(2)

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
    private let queue: DispatchQueue
    private let visitRows = VisitRows()
    private var nextVisitToken: Int64 = 1
    private var lastPruneTime: Date

    /// Opens the history at `fileURL`, or keeps it in memory when `fileURL` is nil. Opening and
    /// the first prune run on `queue`, which must be serial; tests pass one they can hold up.
    init(
        fileURL: URL?,
        retentionDays: Int = WebBrowserHistoryStore.defaultRetentionDays,
        now: Date = Date(),
        queue: DispatchQueue = DispatchQueue(label: "com.bada.VJDeck.web-browser-history", qos: .utility)
    ) {
        database = WebBrowserHistoryDatabase(fileURL: fileURL)
        self.queue = queue
        self.retentionDays = retentionDays
        lastPruneTime = now
        let cutoff = Self.cutoff(now: now, retentionDays: retentionDays)
        queue.async { [database, weak self] in
            database.open()
            if database.pruneVisits(before: cutoff) > 0 {
                Task { @MainActor in self?.noteChange() }
            }
        }
    }

    // MARK: - Recording

    /// Returns the visit's token for this session, not its row id; the row may not exist yet.
    @discardableResult
    func recordVisit(_ visit: WebBrowserHistoryVisit) -> Int64? {
        guard isRecordingEnabled, WebBrowserHistory.isRecordable(visit.url) else { return nil }
        let token = nextVisitToken
        nextVisitToken += 1
        let url = WebBrowserHistory.urlWithoutFragment(visit.url)
        queue.async { [database, visitRows] in
            // A previous visit whose insert failed leaves the link empty rather than wrong.
            let fromRowID = visit.fromVisitID.flatMap { visitRows.rowIDs[$0] }
            if let rowID = database.recordVisit(
                url: url, title: visit.title, time: visit.time,
                transition: visit.transition, fromVisitID: fromRowID
            ) {
                visitRows.rowIDs[token] = rowID
            }
        }
        noteChange()
        pruneIfDue()
        return token
    }

    /// Notes a change only when the title changed: a page whose title keeps changing after its
    /// visit was deleted, or repeats the same title, does not make an open list read again.
    func updateTitle(_ title: String, forVisit visitID: Int64) {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        queue.async { [database, visitRows, weak self] in
            guard let rowID = visitRows.rowIDs[visitID] else { return }
            switch database.updateTitle(title, forVisit: rowID) {
            case let .changed(pageID, visitTime):
                let change = WebBrowserHistoryTitleChange(pageID: pageID, visitTime: visitTime, title: title)
                Task { @MainActor in self?.noteTitleChange(change) }
            case .unchanged: break
            // A page that keeps changing its title after history was cleared does not write
            // (or lock the file) for each change.
            case .visitGone: visitRows.rowIDs.removeValue(forKey: visitID)
            }
        }
    }

    func removeVisit(_ visitID: Int64) {
        queue.async { [database, visitRows, weak self] in
            guard let rowID = visitRows.rowIDs.removeValue(forKey: visitID),
                  database.removeVisit(rowID) else { return }
            Task { @MainActor in self?.noteChange() }
        }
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
        await readDays(from: start, to: end, matching: query, calendar: calendar, unlessEqualTo: nil)?.days ?? []
    }

    /// `historyDays`, or nil when it equals `shown`. The comparison runs on the queue too, so an
    /// open list whose rows did not change does no work on the main thread.
    ///
    /// Also nil when the calling task is cancelled before the queue reaches the read: a list that
    /// has moved on (another keystroke) skips the scan instead of waiting behind it.
    func historyDays(
        from start: Date = .distantPast,
        to end: Date = .distantFuture,
        matching query: String = "",
        calendar: Calendar = .current,
        unlessEqualTo shown: [WebBrowserHistoryDay]
    ) async -> [WebBrowserHistoryDay]? {
        await historyRead(from: start, to: end, matching: query, calendar: calendar, unlessEqualTo: shown)
            .flatMap(\.days)
    }

    /// `historyDays(…unlessEqualTo:)` (as `days`), with the pages a search found and their latest
    /// days, gathered on the queue also when the days are unchanged. Nil when cancelled.
    func historyRead(
        from start: Date = .distantPast,
        to end: Date = .distantFuture,
        matching query: String = "",
        calendar: Calendar = .current,
        unlessEqualTo shown: [WebBrowserHistoryDay]
    ) async -> WebBrowserHistoryRead? {
        let isCancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await readDays(
                from: start, to: end, matching: query, calendar: calendar,
                unlessEqualTo: shown, skipIf: { isCancelled.withLock { $0 } }
            )
        } onCancel: {
            isCancelled.withLock { $0 = true }
        }
    }

    private func readDays(
        from start: Date,
        to end: Date,
        matching query: String,
        calendar: Calendar,
        unlessEqualTo shown: [WebBrowserHistoryDay]?,
        skipIf isSkipped: @escaping @Sendable () -> Bool = { false }
    ) async -> WebBrowserHistoryRead? {
        pruneIfDue()
        // Expired visits are left out even before the prune that removes them has run, and so
        // are their titles.
        let cutoff = Self.cutoff(now: Date(), retentionDays: retentionDays)
        let from = max(start, cutoff)
        return await onQueue {
            if isSkipped() { return nil }
            let days = $0.historyDays(
                from: from, to: end, matching: query, retainedSince: cutoff, calendar: calendar, shouldStop: isSkipped
            )
            // Stopped part way, `days` is incomplete.
            if isSkipped() { return nil }
            var latestDayByPage: [Int64: Date] = [:]
            if !query.isEmpty {
                // Days come newest first, so a page's first entry is on its latest day.
                for entry in days.lazy.flatMap(\.entries) where latestDayByPage[entry.pageID] == nil {
                    latestDayByPage[entry.pageID] = entry.day
                }
            }
            return WebBrowserHistoryRead(days: days == shown ? nil : days, latestDayByPage: latestDayByPage)
        }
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
        // The day's own end: a day that starts late (DST at midnight) is shorter than "next day,
        // same time" would make it.
        let day = calendar.dateInterval(of: .day, for: entry.lastVisitTime)
            ?? DateInterval(start: entry.day, duration: 24 * 60 * 60)
        return await deleteVisits(ofPage: entry.pageID, from: day.start, to: day.end)
    }

    /// Deletes every page on the site of `url` (an entry's address) and its visits. `www.` is
    /// ignored on both sides, so `youtube.com` and `www.youtube.com` are the same site; other
    /// subdomains are not.
    @discardableResult
    func deleteSite(of url: URL) async -> Int {
        await changing { $0.deleteSite(of: url) }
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

    /// Blocks until every call made before it has reached the database, or `timeout` passes.
    /// Returns false on timeout. For quitting, when nothing async will run again.
    @discardableResult
    func flushPendingWrites(timeout: DispatchTimeInterval = WebBrowserHistoryStore.terminationFlushTimeout) -> Bool {
        let drained = DispatchSemaphore(value: 0)
        // A semaphore lends the waiting main thread's priority to nothing, so the marker block
        // raises the queue's work ahead of it instead.
        queue.async(qos: .userInitiated, flags: .enforceQoS) { drained.signal() }
        guard drained.wait(timeout: .now() + timeout) == .success else {
            Self.logger.error("History writes were still queued at quit; the latest may be lost")
            return false
        }
        return true
    }

    /// Drains the shared store's queue at quit, if this session created it.
    static func flushSharedPendingWrites() {
        guard isSharedCreated else { return }
        shared.flushPendingWrites()
    }

    /// Whether history is kept in the file (false when it could not be opened and lives in
    /// memory), and where an unusable file was moved when the store opened.
    func storageStatus() async -> (isPersistent: Bool, unreadableBackupURL: URL?) {
        await onQueue { ($0.isPersistent, $0.unreadableBackupURL) }
    }

    private func noteChange() {
        changeCount &+= 1
    }

    /// One of the changes counted by `changeCount`, sent right after it is counted.
    let titleChanges = PassthroughSubject<WebBrowserHistoryTitleChange, Never>()

    private func noteTitleChange(_ change: WebBrowserHistoryTitleChange) {
        noteChange()
        titleChanges.send(change)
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

/// Days read (nil when they equal those shown), and for a search, the latest day each page
/// found is shown on.
struct WebBrowserHistoryRead: Sendable {
    let days: [WebBrowserHistoryDay]?
    let latestDayByPage: [Int64: Date]
}

/// A visit's new title, with its page and time.
struct WebBrowserHistoryTitleChange {
    let pageID: Int64
    let visitTime: Date
    let title: String
}

/// Passes visits to `WebBrowserHistoryStore.shared`, creating it only when a page first records
/// one. The browser controller exists from launch, but a session that never loads a page then
/// opens no history file and has nothing to drain at quit.
@MainActor
final class WebBrowserSharedHistoryRecording: WebBrowserHistoryRecording {
    func recordVisit(_ visit: WebBrowserHistoryVisit) -> Int64? {
        guard WebBrowserHistory.isRecordable(visit.url) else { return nil }
        return WebBrowserHistoryStore.shared.recordVisit(visit)
    }

    // A visit id comes from `recordVisit`, so the store already exists for these.
    func updateTitle(_ title: String, forVisit visitID: Int64) {
        WebBrowserHistoryStore.shared.updateTitle(title, forVisit: visitID)
    }

    func removeVisit(_ visitID: Int64) {
        WebBrowserHistoryStore.shared.removeVisit(visitID)
    }
}

/// Each session token's `visits.id`. Read and written only on the store's queue, so it is not
/// locked. A token is missing until its insert has run, and for good when the insert failed.
private final class VisitRows: @unchecked Sendable {
    var rowIDs: [Int64: Int64] = [:]
}
