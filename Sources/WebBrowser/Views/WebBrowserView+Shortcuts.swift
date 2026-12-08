import SwiftUI

extension WebBrowserView {
    // MARK: - Keyboard Shortcuts (Window-Scoped)

    /// Handles shortcuts while an app control has focus. While the web page has focus, Chromium
    /// takes the keys and forwards the ones the page ignores through `viewModel.commands`.
    var keyboardShortcutsLayer: some View {
        Group {
            ForEach(Array(WebBrowserShortcut.all.enumerated()), id: \.offset) { _, shortcut in
                Button("") { perform(shortcut.command) }
                    .keyboardShortcut(KeyEquivalent(shortcut.key), modifiers: shortcut.modifiers)
            }
        }
        .labelsHidden()
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
    }

    func perform(_ command: WebBrowserCommand) {
        switch command {
        case .newTab:
            viewModel.openNewTab(focusAddressBar: true)
        case .closeTab:
            if !viewModel.closeTab(viewModel.selectedTabID) {
                onCloseWindow()
            }
        case .focusAddressBar:
            isAddressBarFocused = true
        case .reload:
            viewModel.reloadOrStop()
        case .back:
            viewModel.goBack()
        case .forward:
            viewModel.goForward()
        case .previousTab:
            viewModel.selectPreviousTab()
        case .nextTab:
            viewModel.selectNextTab()
        case .selectTab(let index):
            if index == 8 {
                if let last = viewModel.tabs.last {
                    viewModel.selectTab(last.id)
                }
            } else {
                viewModel.selectTab(at: index)
            }
        case .bookmarkPage:
            presentBookmarkEditorForCurrentPage()
        case .toggleBookmarks:
            viewModel.showBookmarksSidebar.toggle()
        case .toggleHistory:
            viewModel.showHistorySidebar.toggle()
        case .openSettings:
            SettingsWindowController.shared.showWindow(section: .browser)
        }
    }
}
