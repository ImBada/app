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
    @Published private(set) var isLoading = false
    /// Days read without a search, counting back from today.
    @Published private(set) var dayCount = WebBrowserHistoryListModel.initialDayCount
    @Published var query = ""

    let store: WebBrowserHistoryStore
    private let calendar: Calendar
    private let now: () -> Date
    private var loadGeneration = 0
    private var loadTask: Task<Void, Never>?
    private var subscription: AnyCancellable?

    init(
        store: WebBrowserHistoryStore,
        calendar: Calendar = .current,
        now: @escaping () -> Date = Date.init,
        reloadDelay: DispatchQueue.SchedulerTimeType.Stride = WebBrowserHistoryListModel.reloadDelay
    ) {
        self.store = store
        self.calendar = calendar
        self.now = now
        subscription = Publishers.Merge(
            store.$changeCount.dropFirst().map { _ in () },
            $query.removeDuplicates().dropFirst().map { _ in () }
        )
        .debounce(for: reloadDelay, scheduler: DispatchQueue.main)
        .sink { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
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
        isLoading = true
        loadTask?.cancel()
        loadTask = Task { [weak self, store, calendar] in
            let days = await store.historyDays(from: start, matching: searchText, calendar: calendar)
            guard let self, generation == self.loadGeneration else { return }
            // A reread often returns what is shown already, e.g. after a row was removed here.
            if days != self.days { self.days = days }
            self.hasLoaded = true
            self.isLoading = false
        }
    }

    /// Reads further back, when the list has been scrolled to its end.
    func loadOlder() {
        guard canLoadOlder, !isLoading else { return }
        dayCount += Self.olderDayCount
        reload()
    }

    /// Waits for the read in progress. For tests.
    func waitForLoad() async {
        await loadTask?.value
    }

    // MARK: - Deleting

    func delete(_ entry: WebBrowserHistoryEntry) {
        removeLocally { $0.id == entry.id }
        Task { [store, calendar] in await store.deleteEntry(entry, calendar: calendar) }
    }

    func deleteSite(of entry: WebBrowserHistoryEntry) {
        let host = entry.displayHost
        removeLocally { $0.displayHost == host }
        Task { [store] in await store.deleteSite(of: entry.url) }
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
        Task { [store, calendar] in await store.clear(range, calendar: calendar) }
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
