import Foundation

/// One page in the history list: every visit to it on one day, shown as a single row.
struct WebBrowserHistoryEntry: Identifiable, Equatable, Hashable, Sendable {
    struct ID: Hashable, Sendable {
        let pageID: Int64
        let day: Date
    }

    let pageID: Int64
    /// The latest address seen for the page, without a fragment.
    let url: URL
    /// The page's title, or empty when none has arrived.
    let title: String
    /// Start of the local day the visits belong to.
    let day: Date
    /// The most recent visit to the page on that day.
    let lastVisitTime: Date
    /// Visits to the page on that day, reloads and back/forward moves included.
    let visitCount: Int

    var id: ID { ID(pageID: pageID, day: day) }

    /// Host without a leading `www.`, as in the bookmark list.
    var displayHost: String {
        WebBrowserBookmark.displayHost(for: url) ?? url.absoluteString
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? displayHost : trimmed
    }
}

/// The history entries of one local day, most recent first.
struct WebBrowserHistoryDay: Identifiable, Equatable, Sendable {
    let day: Date
    let entries: [WebBrowserHistoryEntry]

    var id: Date { day }
}

/// The periods the history list can clear at once.
enum WebBrowserHistoryClearRange: CaseIterable, Sendable {
    case lastHour
    case today
    case all

    /// The visit times the range removes, as `[start, end)`.
    func interval(now: Date, calendar: Calendar) -> (start: Date, end: Date) {
        switch self {
        case .lastHour: return (now.addingTimeInterval(-3600), .distantFuture)
        case .today: return (calendar.startOfDay(for: now), .distantFuture)
        case .all: return (.distantPast, .distantFuture)
        }
    }
}
