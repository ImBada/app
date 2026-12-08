import Foundation

extension WebBrowserViewModel {
    // MARK: - Bookmarks

    /// The page in the selected tab that can be bookmarked (http/https only).
    var bookmarkablePage: WebBrowserBookmarkablePage? {
        guard let url = selectedTab.currentURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        let title = selectedTab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = Self.isPlaceholderTitle(title, for: url)
            ? (WebBrowserBookmark.displayHost(for: url) ?? url.absoluteString)
            : title
        return WebBrowserBookmarkablePage(title: name, url: url)
    }

    /// Titles a tab shows before its page reports one: the window or new-tab name, or the
    /// address itself (new tabs and popups start with the host; Chromium uses the URL for pages
    /// without a <title>).
    nonisolated static func isPlaceholderTitle(_ title: String, for url: URL) -> Bool {
        if title.isEmpty || title == "Web Browser" || title == "New Tab" { return true }
        let lowered = title.lowercased()
        if let host = url.host?.lowercased(), lowered == host { return true }
        let absolute = url.absoluteString.lowercased()
        let withoutScheme = absolute.components(separatedBy: "://").dropFirst().joined(separator: "://")
        return lowered == absolute || lowered == withoutScheme
            || lowered + "/" == withoutScheme || lowered + "/" == absolute
    }

    /// Bookmarks the selected tab's page (or returns its existing bookmark).
    @discardableResult
    func bookmarkCurrentPage(in store: WebBrowserBookmarkStore) -> WebBrowserBookmark? {
        guard let page = bookmarkablePage else { return nil }
        return store.addBookmark(title: page.title, url: page.url)
    }

    func openBookmark(_ bookmark: WebBrowserBookmark, inNewTab: Bool) {
        guard let url = bookmark.url else { return }
        openPage(url, inNewTab: inNewTab)
    }

    /// Opens a history row's page as a bookmark opens: in the selected tab, or in a new tab.
    func openHistoryEntry(_ entry: WebBrowserHistoryEntry, inNewTab: Bool) {
        openPage(entry.url, inNewTab: inNewTab)
    }

    private func openPage(_ url: URL, inNewTab: Bool) {
        if inNewTab {
            openNewTab(url: url, select: true)
        } else {
            load(url: url)
        }
    }

    // MARK: - Favicons

    func handleFaviconChange(_ urls: [String], for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              let iconURL = urls.lazy.compactMap({ URL(string: $0) }).first else { return }
        WebBrowserFaviconStore.shared.noteIconURL(iconURL, forPage: tab.currentURL)
    }
}
