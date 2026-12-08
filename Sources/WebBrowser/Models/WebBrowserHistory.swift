import Foundation

/// How a Web Browser visit began. Stored by raw value in the history database, so a case
/// keeps its value once released; add new cases with new values.
enum WebBrowserHistoryTransition: Int, CaseIterable, Sendable {
    /// A link click or a load the page started itself.
    case link = 0
    /// Opened by the user: address bar, bookmark, history entry, or a new tab with a URL.
    case typed = 1
    case reload = 2
    case backForward = 3
    /// The address changed without a document load (pushState or replaceState in a single-page site).
    case spa = 4
    /// A client or server redirect.
    case redirect = 5

    /// Whether the visit adds to its page's visit count. Reloads, back/forward moves, and
    /// redirects are kept as visits but are not counted, as in other browsers.
    var countsTowardVisitCount: Bool {
        switch self {
        case .link, .typed, .spa: return true
        case .reload, .backForward, .redirect: return false
        }
    }
}

/// One visit for the history store to record.
struct WebBrowserHistoryVisit: Equatable, Sendable {
    var url: URL
    var title: String?
    var time: Date
    var transition: WebBrowserHistoryTransition
    /// The previous visit in the same tab, when there is one: an id `recordVisit` returned
    /// this session.
    var fromVisitID: Int64?

    init(url: URL, title: String? = nil, time: Date = Date(), transition: WebBrowserHistoryTransition, fromVisitID: Int64? = nil) {
        self.url = url
        self.title = title
        self.time = time
        self.transition = transition
        self.fromVisitID = fromVisitID
    }
}

/// How long Web Browser history is kept, chosen in Settings. The raw value is the number of days,
/// 0 for "until deleted".
enum WebBrowserHistoryRetention: Int, CaseIterable, Identifiable {
    case oneWeek = 7
    case oneMonth = 30
    case threeMonths = 90
    case oneYear = 365
    case untilDeleted = 0

    static let defaultsKey = "webBrowserHistoryRetentionDays"
    static let `default`: WebBrowserHistoryRetention = .threeMonths

    var id: Int { rawValue }

    /// Nil keeps history until it is deleted.
    var days: Int? { self == .untilDeleted ? nil : rawValue }

    var title: String {
        switch self {
        case .oneWeek: return "One Week"
        case .oneMonth: return "One Month"
        case .threeMonths: return "Three Months"
        case .oneYear: return "One Year"
        case .untilDeleted: return "Until Deleted"
        }
    }

    /// Whether changing from `other` to this deletes history `other` kept.
    func keepsLess(than other: WebBrowserHistoryRetention) -> Bool {
        guard let days else { return false }
        guard let otherDays = other.days else { return true }
        return days < otherDays
    }

    static func stored(in defaults: UserDefaults = .standard) -> WebBrowserHistoryRetention {
        guard defaults.object(forKey: defaultsKey) != nil else { return .default }
        return WebBrowserHistoryRetention(rawValue: defaults.integer(forKey: defaultsKey)) ?? .default
    }
}

enum WebBrowserHistory {
    /// Only http and https pages are recorded; `about:`, `data:`, `blob:`, `file:` and internal
    /// pages are not.
    static func isRecordable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard let host = url.host, !host.isEmpty else { return false }
        return true
    }

    /// The URL without its fragment. Two addresses that differ only here are the same visit.
    static func urlWithoutFragment(_ url: URL) -> URL {
        guard url.fragment != nil, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.fragment = nil
        return components.url ?? url
    }
}

/// Receives visits from the Web Browser. `WebBrowserHistoryStore` implements it; tests use a fake.
///
/// Calls return at once: the store hands out a visit id itself and writes to its database in
/// call order off the main thread, so a caller can use a returned id immediately. The id is a
/// token for this app session, not the visit's row in the database; it means nothing after quit.
@MainActor
protocol WebBrowserHistoryRecording: AnyObject {
    /// Records a visit and returns its id for this session, or nil when nothing was recorded (an
    /// unrecordable URL, or recording is turned off).
    func recordVisit(_ visit: WebBrowserHistoryVisit) -> Int64?
    /// Sets the title of the page that visit belongs to. An empty or whitespace title is ignored.
    func updateTitle(_ title: String, forVisit visitID: Int64)
    /// Removes one visit, e.g. a load that failed. A page left with no visits is removed too.
    func removeVisit(_ visitID: Int64)
}
