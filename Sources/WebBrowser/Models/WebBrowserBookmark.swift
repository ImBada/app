import Combine
import Foundation

/// A saved Web Browser page.
struct WebBrowserBookmark: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    var title: String
    var urlString: String
    var dateAdded: Date

    init(id: UUID = UUID(), title: String, urlString: String, dateAdded: Date = Date()) {
        self.id = id
        self.title = title
        self.urlString = urlString
        self.dateAdded = dateAdded
    }

    var url: URL? { URL(string: urlString) }

    /// Host without a leading `www.` (e.g. `youtube.com`), or the raw URL text when there is none.
    var displayHost: String {
        Self.displayHost(for: url) ?? urlString
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? displayHost : trimmed
    }

    static func displayHost(for url: URL?) -> String? {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Identity used to decide whether a page is already bookmarked: scheme-insensitive for
    /// http/https, case-insensitive host, no fragment, and no trailing slash on the path.
    static func matchKey(for url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = matchKeyHost(of: components) else {
            return url.absoluteString
        }
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        var key = host
        if let port = components.port { key += ":\(port)" }
        key += path
        if let query = components.percentEncodedQuery, !query.isEmpty { key += "?\(query)" }
        return key
    }

    /// The host as `matchKey` begins with it, for an http or https URL: lowercased, in the form
    /// `URLComponents` gives (an IPv6 address in brackets, an international name as the system
    /// reports it). Not the same as `displayHost`, which reads `URL.host`.
    static func matchKeyHost(for url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false).flatMap(matchKeyHost(of:))
    }

    private static func matchKeyHost(of components: URLComponents) -> String? {
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return components.host?.lowercased()
    }
}

/// A page that can be bookmarked, with a readable name.
struct WebBrowserBookmarkablePage: Equatable {
    let title: String
    let url: URL
}

/// Persistent, user-ordered Web Browser bookmarks. Starts with a few video/visual sites so
/// the list is useful on first run; the user can edit or remove them like any bookmark.
@MainActor
final class WebBrowserBookmarkStore: ObservableObject {
    static let shared = WebBrowserBookmarkStore()
    static let storageKey = "webBrowserBookmarks"

    static let defaultSites: [(title: String, urlString: String)] = [
        ("YouTube", "https://www.youtube.com"),
        ("Twitch", "https://www.twitch.tv"),
        ("Vimeo", "https://vimeo.com"),
        ("Shadertoy", "https://www.shadertoy.com"),
        ("Bilibili", "https://www.bilibili.com"),
        ("Niconico", "https://www.nicovideo.jp"),
    ]

    /// Prefix for copies of stored bookmark data that could not be read, kept so a decode
    /// failure never loses the user's list.
    static let unreadableBackupKeyPrefix = "webBrowserBookmarks.unreadable."

    enum UpdateResult: Equatable {
        case saved
        case invalidAddress
        /// Another bookmark already points at the same page.
        case duplicate(title: String)
        case missing

        var errorMessage: String? {
            switch self {
            case .saved, .missing: return nil
            case .invalidAddress: return "Enter a valid address"
            case .duplicate(let title): return "Already saved as “\(title)”"
            }
        }
    }

    @Published private(set) var bookmarks: [WebBrowserBookmark] {
        didSet { rebuildMatchIndex() }
    }

    private let defaults: UserDefaults
    /// matchKey → index of the first bookmark with that key, so page lookups stay O(1)
    /// while views re-render.
    private var matchIndex: [String: Int] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey) {
            let loaded = Self.decodeLeniently(data)
            // The unreadable list stays stored as is (a newer build may read it), so back it up
            // only once rather than on every launch.
            if loaded.hadFailures, !Self.hasUnreadableBackup(of: data, in: defaults) {
                let backupKey = Self.unreadableBackupKeyPrefix + String(Int(Date().timeIntervalSince1970))
                defaults.set(data, forKey: backupKey)
                print("[Web Browser] Some bookmarks could not be read; original data kept in \(backupKey)")
            }
            bookmarks = loaded.bookmarks
                ?? Self.defaultSites.map { WebBrowserBookmark(title: $0.title, urlString: $0.urlString) }
        } else {
            bookmarks = Self.defaultSites.map { WebBrowserBookmark(title: $0.title, urlString: $0.urlString) }
        }
        rebuildMatchIndex()
    }

    private static func hasUnreadableBackup(of data: Data, in defaults: UserDefaults) -> Bool {
        defaults.dictionaryRepresentation().contains { key, value in
            key.hasPrefix(unreadableBackupKeyPrefix) && (value as? Data) == data
        }
    }

    /// Decodes each bookmark on its own so one bad entry does not discard the rest. `bookmarks`
    /// is nil when the data is not a list at all.
    private static func decodeLeniently(_ data: Data) -> (bookmarks: [WebBrowserBookmark]?, hadFailures: Bool) {
        struct Entry: Decodable {
            let bookmark: WebBrowserBookmark?
            init(from decoder: Decoder) throws {
                bookmark = try? WebBrowserBookmark(from: decoder)
            }
        }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            return (nil, true)
        }
        let bookmarks = entries.compactMap(\.bookmark)
        return (bookmarks, bookmarks.count != entries.count)
    }

    private func rebuildMatchIndex() {
        var index: [String: Int] = [:]
        for (position, bookmark) in bookmarks.enumerated() {
            guard let url = bookmark.url else { continue }
            let key = WebBrowserBookmark.matchKey(for: url)
            if index[key] == nil { index[key] = position }
        }
        matchIndex = index
    }

    func bookmark(matching url: URL?) -> WebBrowserBookmark? {
        guard let url, let position = matchIndex[WebBrowserBookmark.matchKey(for: url)],
              bookmarks.indices.contains(position) else { return nil }
        return bookmarks[position]
    }

    func isBookmarked(_ url: URL?) -> Bool {
        bookmark(matching: url) != nil
    }

    /// Adds `url` at the end of the list, or returns the existing bookmark for the same page.
    @discardableResult
    func addBookmark(title: String, url: URL) -> WebBrowserBookmark {
        if let existing = bookmark(matching: url) { return existing }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let bookmark = WebBrowserBookmark(
            title: trimmed.isEmpty ? (WebBrowserBookmark.displayHost(for: url) ?? url.absoluteString) : trimmed,
            urlString: url.absoluteString
        )
        bookmarks.append(bookmark)
        save()
        return bookmark
    }

    /// Renames a bookmark and/or points it at a new address. The address must be a web address
    /// (`vimeo.com` → `https://vimeo.com`); search terms are rejected rather than turned into a
    /// search URL, and so is an address another bookmark already uses.
    @discardableResult
    func updateBookmark(_ id: UUID, title: String, address: String) -> UpdateResult {
        guard let index = bookmarks.firstIndex(where: { $0.id == id }) else { return .missing }
        guard let url = WebBrowserURLResolver.resolveWebAddress(address) else { return .invalidAddress }
        if let other = bookmark(matching: url), other.id != id {
            return .duplicate(title: other.displayTitle)
        }
        var updated = bookmarks[index]
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.title = trimmed.isEmpty ? (WebBrowserBookmark.displayHost(for: url) ?? url.absoluteString) : trimmed
        updated.urlString = url.absoluteString
        guard updated != bookmarks[index] else { return .saved }
        bookmarks[index] = updated
        save()
        return .saved
    }

    func removeBookmark(_ id: UUID) {
        guard let index = bookmarks.firstIndex(where: { $0.id == id }) else { return }
        bookmarks.remove(at: index)
        save()
    }

    func moveBookmarks(fromOffsets source: IndexSet, toOffset destination: Int) {
        bookmarks.move(fromOffsets: source, toOffset: destination)
        save()
    }

    /// Re-adds any default site that is no longer in the list.
    func restoreDefaultSites() {
        var changed = false
        for site in Self.defaultSites {
            guard let url = URL(string: site.urlString), bookmark(matching: url) == nil else { continue }
            bookmarks.append(WebBrowserBookmark(title: site.title, urlString: site.urlString))
            changed = true
        }
        if changed { save() }
    }

    var hasAllDefaultSites: Bool {
        Self.defaultSites.allSatisfy { site in
            URL(string: site.urlString).map { isBookmarked($0) } ?? true
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(bookmarks) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
