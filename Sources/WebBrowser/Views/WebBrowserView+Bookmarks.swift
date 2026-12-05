import AppKit
import SwiftUI

extension WebBrowserView {
    struct BookmarkEditorTarget: Identifiable, Equatable {
        let id: UUID
        let isNew: Bool
    }

    /// Gives keyboard focus back to the web page when the bookmark popover closes. Otherwise SwiftUI
    /// moves focus to the address bar, and the next key press (e.g. Space to pause) edits the URL.
    @MainActor
    final class PopoverFocusReturn {
        private weak var page: VJDeckCEFTabController?
        private var shouldRestore: Bool?
        private var didClose = false
        /// Set when a mouse-down lands outside the popover while it is open; that click decides
        /// focus, so it is not overridden.
        private var clickedElsewhere = false
        private var mouseMonitor: Any?

        /// Remembers the page if it has focus as the popover opens.
        func capture(page: VJDeckCEFTabController?) {
            stopMonitoring()
            shouldRestore = nil
            didClose = false
            clickedElsewhere = false
            guard let page, page.pageHasKeyboardFocus else {
                self.page = nil
                return
            }
            self.page = page
            mouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                let isInPopover = event.window.map { NSStringFromClass(type(of: $0)).contains("Popover") } ?? false
                if !isInPopover {
                    MainActor.assumeIsolated { self?.clickedElsewhere = true }
                }
                return event
            }
        }

        func popoverWillClose() {
            shouldRestore = page != nil && !clickedElsewhere
            restoreIfReady()
        }

        func popoverDidClose() {
            didClose = true
            restoreIfReady()
        }

        private func restoreIfReady() {
            guard didClose, let shouldRestore else { return }
            self.shouldRestore = nil
            stopMonitoring()
            guard shouldRestore, let page else { return }
            self.page = nil
            // After SwiftUI has moved focus for the closed popover.
            DispatchQueue.main.async {
                page.focusPage()
            }
        }

        private func stopMonitoring() {
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
        }

        deinit {
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
            }
        }
    }

    // MARK: - Bookmark Star

    func bookmarkStarButton(isSaved: Bool) -> some View {
        Button {
            if bookmarkEditorTarget != nil {
                bookmarkEditorTarget = nil
            } else {
                presentBookmarkEditorForCurrentPage()
            }
        } label: {
            Image(systemName: isSaved ? "star.fill" : "star")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isSaved ? Color(red: 1.0, green: 0.8, blue: 0.25) : .white.opacity(0.45))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isSaved ? "Edit Bookmark (⌘D)" : "Bookmark This Page (⌘D)")
        .popover(item: $bookmarkEditorTarget, arrowEdge: .bottom) { target in
            WebBrowserBookmarkEditorPopover(
                store: bookmarkStore,
                favicons: favicons,
                bookmarkID: target.id,
                isNew: target.isNew,
                onDismiss: { bookmarkEditorTarget = nil }
            )
            .onDisappear { popoverFocusReturn.popoverDidClose() }
        }
        .onChange(of: bookmarkEditorTarget) { oldValue, newValue in
            if oldValue != nil && newValue == nil {
                popoverFocusReturn.popoverWillClose()
            }
        }
    }

    /// Bookmarks the page in the selected tab if needed, then opens the star popover to name it
    /// or remove it again.
    func presentBookmarkEditorForCurrentPage() {
        guard let page = viewModel.bookmarkablePage else { return }
        let existing = bookmarkStore.bookmark(matching: page.url)
        guard let bookmark = existing ?? viewModel.bookmarkCurrentPage(in: bookmarkStore) else { return }
        popoverFocusReturn.capture(page: viewModel.selectedTab.pageController as? VJDeckCEFTabController)
        bookmarkEditorTarget = BookmarkEditorTarget(id: bookmark.id, isNew: existing == nil)
    }
}
