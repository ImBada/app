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
    /// True from a keystroke until a read of the typed text returns, so an empty list does not
    /// claim "no matches" for text not read yet.
    @Published private(set) var isAwaitingResults = false
    /// Whether history older than the last read without a search is kept. Set when such a read
    /// returns, so the loader at the end stays until the last step back has returned.
    @Published private(set) var hasOlderDays = true
    /// Not published, like `dayCount`: the list redraws for what a read returns, not for each
    /// read. A visit recorded while the list is open, or a step back to days without visits, is
    /// read and usually changes nothing shown.
    private(set) var isLoading = false
    /// Days read without a search, counting back from today.
    private(set) var dayCount = WebBrowserHistoryListModel.initialDayCount
    /// The search field's text. Not published: the search field shows it, and the list redraws
    /// for what a search does (waiting, results), not for each keystroke.
    var query: String {
        get { querySubject.value }
        set { querySubject.send(newValue) }
    }
    private let querySubject = CurrentValueSubject<String, Never>("")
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
    /// The first day of `days` when they were read without a search; nil after a search.
    /// Reading further back then reads only the days before it.
    private var shownStart: Date?
    /// The pages a search shows, and the latest day each is shown on, gathered on the store's
    /// queue. A deletion may leave pages here that are gone, which only makes their title
    /// changes read.
    private var shownPageDays: [Int64: Date] = [:]
    /// Set while the panel is closed or closing: nothing is read then.
    private var isClosed = false
    /// A change arrived while a read was running. That read is not discarded for it (a slow read
    /// would never finish under steady changes); the list reads again once it returns.
    private var isRereadPending = false
    private var subscriptions: [AnyCancellable] = []

    init(
        store: WebBrowserHistoryStore,
        // Follows a time zone change, so "today" (to show, or to clear) is the current one.
        calendar: Calendar = .autoupdatingCurrent,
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
                    if self.isLoading {
                        self.isRereadPending = true
                    } else {
                        self.reload()
                    }
                }
            }
            .store(in: &subscriptions)
        // A title can change every second (a countdown, an unread count). While searching, one
        // that neither is shown nor matches the search changes nothing shown: it counts as read.
        store.titleChanges
            .sink { [weak self] change in
                MainActor.assumeIsolated { self?.noteTitleChange(change) }
            }
            .store(in: &subscriptions)
        // "Today" and "Yesterday" move at midnight; the headers are drawn again, nothing is read.
        NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.objectWillChange.send() }
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.timeZoneDidChange() }
            }
            .store(in: &subscriptions)
        // Trimmed first: a space typed before the next word reads nothing.
        querySubject.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.removeDuplicates().dropFirst()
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

    /// A read the store has not started when the panel closes is skipped.
    deinit {
        loadTask?.cancel()
    }

    var searchText: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isSearching: Bool { !searchText.isEmpty }

    /// Whether older days than those read are still kept, so scrolling further reads more.
    var canLoadOlder: Bool {
        !isSearching && windowStart(now: now()) > retentionCutoff(now: now())
    }

    /// Whether the list ends with the loader that reads further back. Not while typed text is
    /// awaited: the list does not redraw for each keystroke, so the text it would show for may
    /// already be another search.
    var showsOlderDaysLoader: Bool { !isSearching && hasOlderDays && !isAwaitingResults }

    /// Reads the list again. An earlier read still running is discarded when it returns.
    func reload() {
        guard !isClosed else { return }
        isRereadPending = false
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
            let read = await store.historyRead(
                from: start, matching: searchText, calendar: calendar, unlessEqualTo: shown
            )
            guard let self, generation == self.loadGeneration else { return }
            if let changed = read?.days { self.days = changed }
            self.shownPageDays = read?.latestDayByPage ?? [:]
            self.finishRead(from: searchText.isEmpty ? start : nil)
        }
    }

    /// Without a search, every title change is in the days shown (it is a visit of this session),
    /// so the list reads again.
    private func noteTitleChange(_ change: WebBrowserHistoryTitleChange) {
        let searchText = searchText
        guard !searchText.isEmpty, !isQueryReloadPending,
              !change.title.localizedCaseInsensitiveContains(searchText),
              !isShownOnOrAfter(change)
        else { return }
        // Its address did not match either, or that day's row would be shown.
        readChangeCount &+= 1
    }

    /// The shown days were grouped in the previous time zone: they are read again whole (not
    /// added to), and dated in the new one.
    private func timeZoneDidChange() {
        dayFormatters = nil
        shownStart = nil
        objectWillChange.send()
        // Also a first read still running: it began at the previous zone's day.
        reload()
    }

    /// A visit's title shows on its own day's row of the page, and on later days' rows that have
    /// no title of their own.
    private func isShownOnOrAfter(_ change: WebBrowserHistoryTitleChange) -> Bool {
        guard let latestDay = shownPageDays[change.pageID] else { return false }
        return latestDay >= calendar.startOfDay(for: change.visitTime)
    }

    /// Reads further back, when the list has been scrolled to its end. When history has not
    /// changed since the shown days were read, only the added days are read; the shown ones are
    /// not scanned again.
    func loadOlder() {
        guard !isClosed, canLoadOlder, !isLoading else { return }
        let shownStart = shownStart
        dayCount += Self.olderDayCount
        let start = windowStart(now: now())
        // Days have passed since the shown ones were read, more than are added: read them all.
        guard let shownStart, start < shownStart,
              store.changeCount == readChangeCount, !isQueryReloadPending else {
            reload()
            return
        }
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        isRereadPending = false
        loadTask?.cancel()
        loadTask = Task { [weak self, store, calendar] in
            // Nil when those days have no visits.
            let older = await store.historyDays(
                from: start, to: shownStart, calendar: calendar, unlessEqualTo: []
            )
            guard let self, generation == self.loadGeneration else { return }
            if let older { self.days += older }
            self.finishRead(from: start)
        }
    }

    /// `start` is the first day read without a search, nil for a search.
    private func finishRead(from start: Date?) {
        if !hasLoaded { hasLoaded = true }
        // A keystroke discards reads started before it, so this read is the one awaited.
        if isAwaitingResults { isAwaitingResults = false }
        shownStart = start
        if let start {
            let hasOlderDays = start > retentionCutoff(now: now())
            if hasOlderDays != self.hasOlderDays { self.hasOlderDays = hasOlderDays }
        }
        isLoading = false
        if isRereadPending, store.changeCount != readChangeCount {
            isRereadPending = false
            // After SwiftUI has laid out what this read returned: the reread also reaches further
            // back if the end is still in view, so steady changes cannot hold the list at its
            // first days.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    // A read started since covers the change.
                    guard let self, !self.isLoading else { return }
                    if self.isEndVisible, self.canLoadOlder { self.dayCount += Self.olderDayCount }
                    self.reload()
                }
            }
            return
        }
        isRereadPending = false
        // After SwiftUI has laid out the new rows, which may have pushed the end out of view.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                if self?.isEndVisible == true { self?.loadOlder() }
            }
        }
    }

    /// False from the moment the panel starts to close; true again if it is shown before its
    /// closing animation ended and this model was kept.
    var isPanelShown = true {
        didSet { updateReading() }
    }
    /// False while the window is minimized or fully covered: a page whose title keeps changing
    /// then reads nothing for a list no one sees. It is read once when the window shows again.
    var isWindowVisible = true {
        didSet { updateReading() }
    }

    private func updateReading() {
        if isPanelShown && isWindowVisible { reopen() } else { close() }
    }

    /// A read the store has not started is skipped, and nothing more is read.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        isRereadPending = false
        discardRunningLoad()
    }

    func reopen() {
        guard isClosed else { return }
        isClosed = false
        reload()
    }

    /// Waits for the read in progress. For tests.
    func waitForLoad() async {
        await loadTask?.value
    }

    /// A read still running returns what was there before; it is not shown, and if the store has
    /// not started it yet, it is skipped. The next read clears `isLoading`.
    private func discardRunningLoad() {
        loadGeneration &+= 1
        loadTask?.cancel()
    }

    // MARK: - Deleting

    /// The row leaves at once; only its own day is rebuilt.
    func delete(_ entry: WebBrowserHistoryEntry) {
        if let index = days.firstIndex(where: { $0.day == entry.day }) {
            let entries = days[index].entries.filter { $0.id != entry.id }
            if entries.isEmpty {
                days.remove(at: index)
            } else {
                days[index] = WebBrowserHistoryDay(day: entry.day, entries: entries)
            }
        }
        delete { [calendar] in await $0.deleteEntry(entry, calendar: calendar) }
    }

    /// The site's rows can be on any day; finding them all would scan the whole list on the main
    /// thread, so they leave with the reread that follows the deletion.
    func deleteSite(of entry: WebBrowserHistoryEntry) {
        delete { await $0.deleteSite(of: entry.url) }
    }

    func clear(_ range: WebBrowserHistoryClearRange) {
        // One "now" for the list and the store, so both mean the same day even at midnight.
        let now = now()
        switch range {
        case .all: days = []
        case .today:
            let today = calendar.startOfDay(for: now)
            days.removeAll { $0.day >= today }
        case .lastHour:
            // A row may keep visits from earlier that day; the reread list shows what is left.
            break
        }
        delete { [calendar] in await $0.clear(range, now: now, calendar: calendar) }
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

    // MARK: - Days

    private func windowStart(now: Date) -> Date {
        let today = calendar.startOfDay(for: now)
        guard let day = calendar.date(byAdding: .day, value: -(dayCount - 1), to: today) else { return .distantPast }
        // Again: when today begins later than midnight (a clock change), so would that day, and
        // its first hour would be read with the days before it.
        return calendar.startOfDay(for: day)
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
        let formatters = dayFormatters ?? (makeDayFormatter(template: "EEEEMMMMd"), makeDayFormatter(template: "EEEEMMMMdy"))
        dayFormatters = formatters
        return (sameYear ? formatters.thisYear : formatters.withYear).string(from: day)
    }

    /// Made in the time zone of the day being named; made again when it changes.
    private var dayFormatters: (thisYear: DateFormatter, withYear: DateFormatter)?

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
