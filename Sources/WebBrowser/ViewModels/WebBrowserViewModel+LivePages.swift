import Combine
import Foundation

/// Tabs that show an effect's page (`FXLivePage`) for somebody to use it. Such a tab has no browser of
/// its own, feeds no Deck and is not saved: it goes with its page.
extension WebBrowserViewModel {
    /// Shows the page in a tab, the one it already has or a new one.
    func openLivePage(_ page: FXLivePage) {
        if let tab = tabs.first(where: { $0.livePage === page }) { return selectTab(tab.id) }
        guard !page.state.isClosed else { return }
        page.openAddress = { [weak self] address in
            guard let url = URL(string: address) else { return }
            // Runs after the page's call returns.
            DispatchQueue.main.async { self?.openNewTab(url: url, openedByPage: true) }
        }
        let tab = WebBrowserTab(page: page)
        tab.livePageObserver = page.$state.sink { [weak self, weak tab] state in
            guard let tab else { return }
            tab.show(state)
            if state.isClosed {
                // Not in the middle of the edit that took the effect away.
                DispatchQueue.main.async { self?.closeLivePage(tab.id) }
            }
        }
        // The window may have opened just for this page: the others load once they are selected.
        deferUnloadedTabs()
        append(tab)
        selectTab(tab.id)
    }

    private func closeLivePage(_ tab: UUID) {
        guard tabs.contains(where: { $0.id == tab }) else { return }
        if !closeTab(tab) { onLastTabClosed() }
    }

    /// Before the selected tab closes, whose page is an effect's. Nobody has asked for the tab that comes in
    /// its place, so it may not load because of this: its video could start to play in the middle of a show.
    func leaveLivePage(at index: Int) {
        let loaded = tabs.indices.filter { $0 != index && tabs[$0].pageController != nil }
        if let nearest = loaded.min(by: { abs($0 - index) < abs($1 - index) }) {
            selectTab(tabs[nearest].id)
        } else {
            deferPageLoad(untilAsked: true)
        }
    }
}

extension WebBrowserTab {
    convenience init(page: FXLivePage) {
        self.init(initialURLString: page.state.address, title: "", livePage: page)
        pageController = page
        show(page.state)
    }

    fileprivate func show(_ state: FXLivePage.State) {
        let name = state.title.isEmpty ? FXWebPage.shown(state.address) : state.title
        if title != name { title = name }
        if committedAddress != state.address { committedAddress = state.address }
        if urlText != state.address { urlText = state.address }
        let url = URL(string: state.address)
        if currentURL != url { currentURL = url }
        if isLoading != state.isLoading { isLoading = state.isLoading }
        if canGoBack != state.canGoBack { canGoBack = state.canGoBack }
        if canGoForward != state.canGoForward { canGoForward = state.canGoForward }
        if navigationError != state.failure { navigationError = state.failure }
    }
}

extension FXLivePage: WebBrowserPageController {
    // The effect sets the address, the sound and everything else about its page.
    func loadURLString(_ urlString: String) {}
    func evaluateJavaScript(_ script: String) {}
    func setAudioMuted(_ muted: Bool) {}
    func updateMirrorSize(width: Int, height: Int) {}
    func close() {}
}
