import AppKit

/// Brings the Web Browser forward: to the deck's routed tab when it has one, otherwise to a
/// fresh tab. It never routes a tab, so a stray click can't change what is on screen; routing
/// happens in the browser.
@MainActor
enum DeckWebBrowser {
    static func show(for player: PlayerViewModel) {
        let controller = WebBrowserWindowController.shared
        let browser = controller.viewModel
        let wasOpen = controller.isWindowOpen
        controller.showWindow()
        if let tabID = player.browserInputTabID,
           browser.tabs.contains(where: { $0.id == tabID }) {
            browser.selectTab(tabID, fromDeck: true)
            return
        }
        // A window opened just now with only its untouched home-page tab already shows what a
        // new tab would; reuse it instead of loading the same page twice.
        if !wasOpen,
           browser.tabs.count == 1,
           let restoredURL = URL(string: browser.selectedTab.urlText),
           WebBrowserURLResolver.isSamePage(restoredURL, WebBrowserURLResolver.homeURL),
           browser.deckNumbers(for: browser.selectedTab.id).isEmpty {
            browser.requestAddressBarFocus()
            return
        }
        browser.openNewTab(focusAddressBar: true, fromDeck: true)
    }
}
