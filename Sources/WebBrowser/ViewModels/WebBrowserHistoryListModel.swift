import Combine
import Foundation

/// What the history sidebar shows. It exists only while the sidebar is open, so history is read
/// only then. Reads run on the store's queue; a burst of visits or keystrokes becomes one read.
///
/// Without a search, only the most recent days are read, and scrolling to the end reads further
/// back. A search covers all of the history kept.
@MainActor
final class WebBrowserHistoryListModel: ObservableObject {
    /// Days read when the list opens, today included.
    nonisolated static let initialDayCount = 7
    /// Days added each time the list is scrolled to its end.
    nonisolated static let olderDayCount = 30
    /// How long a change or a keystroke waits for the next before the list reads history again.
    nonisolated static let reloadDelay: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(250)

    @Published private(set) var days: [WebBrowserHistoryDay] = []
    /// False until the first read returns, so the list does not flash "No History" as it opens.
    @Published private(set) var hasLoaded = false
    /// True from a keystroke, or from reading further back, until that read returns, so an empty
    /// list does not claim "no matches" or "no history" before it knows.
    @Published private(set) var isAwaitingResults = false
    /// Not published: the list redraws for what a read returns, not for each read. A visit
    /// recorded while the list is open is read again, and usually changes nothing shown.
    private(set) var isLoading = false
    /// Days read without a search, counting back from today.
    @Published private(set) var dayCount = WebBrowserHistoryListModel.initialDayCount
    @Published var query = ""
    /// Set by the list while its end is in view: each read that ends then reads further back,
    /// until the kept history has been read.
    var isEndVisible = false {
        didSet { if isEndVisible { loadOlder() } }
    }

    let store: WebBrowserHistoryStore
    private let calendar: Calendar
    private let now: () -> Date
    private var loadGeneration = 0
    private var loadTask: Task<Void, Never>?
    /// The store's `changeCount` when the latest read was queued; that read sees every change
    /// up to it.
    private var readChangeCount = -1
    /// Set from a keystroke until a read of the current text starts; the debounced keystroke
    /// read and store changes until then are covered by it.
    private var isQueryReloadPending = false
    private var subscriptions: [AnyCancellable] = []

    init(
        store: WebBrowserHistoryStore,
        calendar: Calendar = .current,
        now: @escaping () -> Date = Date.init,
        reloadDelay: DispatchQueue.SchedulerTimeType.Stride = WebBrowserHistoryListModel.reloadDelay
    ) {
        self.store = store
        self.calendar = calendar
        self.now = now
        // Separate, so visits arriving steadily (a title that keeps changing) cannot hold a
        // search back.
        store.$changeCount.dropFirst()
            .debounce(for: reloadDelay, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isQueryReloadPending,
                          self.store.changeCount != self.readChangeCount else { return }
                    self.reload()
                }
            }
            .store(in: &subscriptions)
        $query.removeDuplicates().dropFirst()
            .handleEvents(receiveOutput: { [weak self] _ in
                // Results for the previous text no longer count, and the list waits for the
                // new ones before reading further back.
                MainActor.assumeIsolated {
                    self?.discardRunningLoad()
                    self?.isLoading = true
                    if self?.isAwaitingResults == false { self?.isAwaitingResults = true }
                    self?.isQueryReloadPending = true
                }
            })
            .debounce(for: reloadDelay, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    // A deletion may have read the current text already.
                    if self?.isQueryReloadPending == true { self?.reload() }
                }
            }
            .store(in: &subscriptions)
    }

    var searchText: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isSearching: Bool { !searchText.isEmpty }

    /// Whether older days than those read are still kept, so scrolling further reads more.
    var canLoadOlder: Bool {
        !isSearching && windowStart(now: now()) > retentionCutoff(now: now())
    }

    /// Reads the list again. An earlier read still running is discarded when it returns.
    func reload() {
        loadGeneration &+= 1
        let generation = loadGeneration
        let searchText = searchText
        let start = searchText.isEmpty ? windowStart(now: now()) : .distantPast
        readChangeCount = store.changeCount
        isQueryReloadPending = false
        isLoading = true
        loadTask?.cancel()
        // While this read is current, `days` stays as it is now: changing it here (a deletion)
        // discards the read.
        let shown = days
        loadTask = Task { [weak self, store, calendar] in
            // A reread often returns what is shown already; that is found on the store's queue.
            let changed = await store.historyDays(
                from: start, matching: searchText, calendar: calendar, unlessEqualTo: shown
            )
            guard let self, generation == self.loadGeneration else { return }
            if let changed { self.days = changed }
            if !self.hasLoaded { self.hasLoaded = true }
            // A keystroke or a step back discards reads started before it, so this read is the
            // one awaited.
            if self.isAwaitingResults { self.isAwaitingResults = false }
            self.isLoading = false
            // After SwiftUI has laid out the new rows, which may have pushed the end out of view.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    if self?.isEndVisible == true { self?.loadOlder() }
                }
            }
        }
    }

    /// Reads further back, when the list has been scrolled to its end.
    func loadOlder() {
        guard canLoadOlder, !isLoading else { return }
        dayCount += Self.olderDayCount
        isAwaitingResults = true
        reload()
    }

    /// Waits for the read in progress. For tests.
    func waitForLoad() async {
        await loadTask?.value
    }

    /// A read still running returns what was there before; it is not shown. The next read clears
    /// `isLoading`.
    private func discardRunningLoad() {
        loadGeneration &+= 1
    }

    // MARK: - Deleting

    func delete(_ entry: WebBrowserHistoryEntry) {
        removeLocally { $0.id == entry.id }
        delete { [calendar] in await $0.deleteEntry(entry, calendar: calendar) }
    }

    func deleteSite(of entry: WebBrowserHistoryEntry) {
        let host = entry.displayHost
        removeLocally { $0.displayHost == host }
        delete { await $0.deleteSite(of: entry.url) }
    }

    func clear(_ range: WebBrowserHistoryClearRange) {
        switch range {
        case .all: days = []
        case .today:
            let today = calendar.startOfDay(for: now())
            removeLocally { $0.day >= today }
        case .lastHour:
            // A row may keep visits from earlier that day; the reread list shows what is left.
            break
        }
        delete { [calendar] in await $0.clear(range, calendar: calendar) }
    }

    /// Runs a deletion, then reads the list again. That read covers the deletion's change notice,
    /// which then reads nothing more; waiting for the notice instead could wait long behind a
    /// title that keeps changing.
    private func delete(_ work: @escaping (WebBrowserHistoryStore) async -> Int) {
        discardRunningLoad()
        Task { [weak self, store] in
            _ = await work(store)
            self?.reload()
        }
    }

    /// Drops rows at once, before the store's change brings the reread list.
    private func removeLocally(where shouldRemove: (WebBrowserHistoryEntry) -> Bool) {
        days = days.compactMap { day in
            let entries = day.entries.filter { !shouldRemove($0) }
            return entries.isEmpty ? nil : WebBrowserHistoryDay(day: day.day, entries: entries)
        }
    }

    // MARK: - Days

    private func windowStart(now: Date) -> Date {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(dayCount - 1), to: today) ?? .distantPast
    }

    private func retentionCutoff(now: Date) -> Date {
        now.addingTimeInterval(-Double(max(1, store.retentionDays)) * 24 * 60 * 60)
    }

    /// "Today", "Yesterday", or the date, with the year only when it is not this year's.
    func title(for day: Date) -> String {
        let now = now()
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        return (sameYear ? dayFormatter : dayWithYearFormatter).string(from: day)
    }

    private lazy var dayFormatter = makeDayFormatter(template: "EEEEMMMMd")
    private lazy var dayWithYearFormatter = makeDayFormatter(template: "EEEEMMMMdy")

    private func makeDayFormatter(template: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        // The language the app's text is in (English), not the system's: a date reads like the
        // "Today" and "Yesterday" headers.
        formatter.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }
}
