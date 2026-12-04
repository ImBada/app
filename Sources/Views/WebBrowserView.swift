import AppKit
import Metal
import QuartzCore
import SwiftUI

struct WebBrowserView: View {
    @ObservedObject var viewModel: WebBrowserViewModel
    @ObservedObject var captureService: WebBrowserCaptureService
    var onCloseWindow: () -> Void = {}
    @FocusState private var isAddressBarFocused: Bool
    @ObservedObject private var bookmarkStore = WebBrowserBookmarkStore.shared
    /// Not observed here: only the favicon views redraw when an icon loads.
    private let favicons = WebBrowserFaviconStore.shared
    @State private var bookmarkEditorTarget: BookmarkEditorTarget?
    @State private var popoverFocusReturn = PopoverFocusReturn()

    private struct BookmarkEditorTarget: Identifiable, Equatable {
        let id: UUID
        let isNew: Bool
    }

    /// Gives keyboard focus back to the web page when the bookmark popover closes. Otherwise SwiftUI
    /// moves focus to the address bar, and the next key press (e.g. Space to pause) edits the URL.
    @MainActor
    private final class PopoverFocusReturn {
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

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            Divider().overlay(Color.white.opacity(0.08))
            tabBar
            Divider().overlay(Color.white.opacity(0.08))
            captureRoutingBar
            Divider().overlay(Color.white.opacity(0.10))

            HStack(spacing: 0) {
                ZStack(alignment: .top) {
                    WebBrowserTabHostView(
                        viewModel: viewModel,
                        tabs: viewModel.tabs,
                        selectedTabID: viewModel.selectedTabID,
                        liveTabIDs: viewModel.liveCompositingTabIDs
                    )

                    if let error = viewModel.navigationError {
                        navigationErrorBanner(error)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

                if viewModel.showBookmarksSidebar {
                    Divider().overlay(Color.white.opacity(0.1))
                    WebBrowserBookmarksSidebar(
                        store: bookmarkStore,
                        favicons: favicons,
                        currentPage: viewModel.bookmarkablePage,
                        onOpen: { bookmark, inNewTab in
                            viewModel.openBookmark(bookmark, inNewTab: inNewTab)
                        },
                        onAddCurrentPage: { viewModel.bookmarkCurrentPage(in: bookmarkStore) },
                        onClose: { viewModel.showBookmarksSidebar = false }
                    )
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                #if DEBUG
                if viewModel.showMiniPreview {
                    Divider().overlay(Color.white.opacity(0.1))
                    miniPreviewSidebar
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)

            Divider().overlay(Color.white.opacity(0.12))
            WebBrowserPlaybackBar(tab: viewModel.selectedTab)
        }
        .background(Color(red: 0.075, green: 0.075, blue: 0.09))
        .background(keyboardShortcutsLayer)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.16), value: viewModel.showMiniPreview)
        .animation(.easeInOut(duration: 0.16), value: viewModel.showBookmarksSidebar)
        .onChange(of: viewModel.selectedTabID) { _, _ in
            isAddressBarFocused = false
        }
        .onChange(of: viewModel.addressBarFocusTrigger) { _, _ in
            Task { @MainActor in
                isAddressBarFocused = true
            }
        }
        .onReceive(viewModel.commands) { command in
            perform(command)
        }
    }

    // MARK: - Keyboard Shortcuts (Window-Scoped)

    /// Handles shortcuts while an app control has focus. While the web page has focus, Chromium
    /// takes the keys and forwards the ones the page ignores through `viewModel.commands`.
    private var keyboardShortcutsLayer: some View {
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

    private func perform(_ command: WebBrowserCommand) {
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
        }
    }

    // MARK: - Row 1: Navigation Bar

    private var navigationBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                toolbarIconButton(
                    icon: "chevron.left",
                    disabled: !viewModel.canGoBack,
                    help: "Back (⌘[)"
                ) {
                    viewModel.goBack()
                }

                toolbarIconButton(
                    icon: "chevron.right",
                    disabled: !viewModel.canGoForward,
                    help: "Forward (⌘])"
                ) {
                    viewModel.goForward()
                }

                toolbarIconButton(
                    icon: viewModel.isLoading ? "xmark" : "arrow.clockwise",
                    help: viewModel.isLoading ? "Stop Loading" : "Reload (⌘R)"
                ) {
                    viewModel.reloadOrStop()
                }
            }

            // Address / Search Field
            ZStack(alignment: .bottom) {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.45))

                    TextField(
                        "Enter URL or search…",
                        text: Binding(
                            get: { viewModel.urlText },
                            set: { viewModel.urlText = $0 }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.92))
                    .focused($isAddressBarFocused)
                    .onChange(of: isAddressBarFocused) { _, focused in
                        viewModel.isEditingAddressBar = focused
                    }
                    .onSubmit {
                        viewModel.isEditingAddressBar = false
                        viewModel.loadInputURL()
                        isAddressBarFocused = false
                    }

                    if !viewModel.urlText.isEmpty && isAddressBarFocused {
                        Button {
                            viewModel.urlText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(.white.opacity(0.35))
                        }
                        .buttonStyle(.plain)
                    }

                    if let page = viewModel.bookmarkablePage {
                        bookmarkStarButton(isSaved: bookmarkStore.isBookmarked(page.url))
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.white.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(
                            isAddressBarFocused ? Color.cyan.opacity(0.55) : Color.white.opacity(0.09),
                            lineWidth: 1
                        )
                )

                if viewModel.isLoading && viewModel.estimatedProgress > 0 && viewModel.estimatedProgress < 1 {
                    GeometryReader { geo in
                        Rectangle()
                            .fill(Color.cyan.opacity(0.85))
                            .frame(width: geo.size.width * CGFloat(viewModel.estimatedProgress), height: 2)
                    }
                    .frame(height: 2)
                    .clipShape(RoundedRectangle(cornerRadius: 1))
                    .padding(.horizontal, 2)
                }
            }

            toolbarIconButton(
                icon: "bookmark",
                isActive: viewModel.showBookmarksSidebar,
                activeColor: .cyan,
                help: viewModel.showBookmarksSidebar ? "Hide Bookmarks (⌥⌘B)" : "Show Bookmarks (⌥⌘B)"
            ) {
                viewModel.showBookmarksSidebar.toggle()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(red: 0.09, green: 0.09, blue: 0.11))
    }

    // MARK: - Row 2: Tab Strip

    private var tabBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(viewModel.tabs) { tab in
                        WebBrowserTabItemView(
                            tab: tab,
                            isSelected: tab.id == viewModel.selectedTabID,
                            routedDecks: viewModel.deckNumbers(for: tab.id),
                            canClose: viewModel.tabs.count > 1,
                            onSelect: { viewModel.selectTab(tab.id) },
                            onClose: { _ = viewModel.closeTab(tab.id) },
                            onDuplicate: { _ = viewModel.duplicateTab(tab.id) },
                            onReload: { tab.reloadOrStop() },
                            onCloseOthers: { viewModel.closeOtherTabs(keeping: tab.id) }
                        )
                        .id(tab.id)
                    }

                    WebBrowserIconButton(
                        icon: "plus",
                        width: 24,
                        height: 24,
                        help: "New Tab (⌘T)"
                    ) {
                        viewModel.openNewTab(focusAddressBar: true)
                    }
                    .padding(.leading, 2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
            .onChange(of: viewModel.selectedTabID) { _, newID in
                withAnimation(.easeInOut(duration: 0.15)) {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
        .frame(height: 34)
        .background(Color(red: 0.056, green: 0.056, blue: 0.072))
    }

    // MARK: - Row 3: Deck Routing, GPU Source Mode & Syphon

    private var captureRoutingBar: some View {
        HStack(spacing: 8) {
            // Per-tab pinned Deck Routing Pills (leading)
            HStack(spacing: 4) {
                Text("DECK")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.4))

                if viewModel.availableDeckNumbers.isEmpty {
                    Text("None")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.35))
                } else {
                    ForEach(viewModel.availableDeckNumbers, id: \.self) { deckNum in
                        deckRoutingButton(for: deckNum)
                    }
                }
            }

            Spacer(minLength: 4)

            // Trailing: GPU status, Video/Canvas source mode, source switcher & Syphon
            captureStatusPill
                #if DEBUG
                .contextMenu {
                    Button(viewModel.showMiniPreview ? "Hide GPU Texture Preview (Debug)" : "Show GPU Texture Preview (Debug)") {
                        viewModel.showMiniPreview.toggle()
                    }
                }
                #endif

            // Source mode toggle: Video (<video>) vs Canvas (<canvas> / WebGL) for the selected tab
            HStack(spacing: 2) {
                ForEach(WebBrowserSourceMode.allCases) { mode in
                    let selected = viewModel.selectedTab.sourceMode == mode
                    Button {
                        viewModel.setSelectedTabSourceMode(mode)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: mode == .video ? "film" : "sparkles.rectangle.stack")
                                .font(.system(size: 10, weight: .medium))
                            Text(mode.label)
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundColor(selected ? .cyan : .white.opacity(0.6))
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(selected ? Color.cyan.opacity(0.18) : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )
            .help("Video mirrors raw <video> GPU frames at native resolution; Canvas mirrors WebGL/2D <canvas> visualizers")

            if let media = viewModel.selectedTab.detectedMedia, media.sourceCount > 1 {
                Button {
                    viewModel.selectedTab.cycleDetectedSource()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 9, weight: .semibold))
                        Text("\(media.activeIndex + 1)/\(media.sourceCount)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                    }
                    .foregroundColor(.white.opacity(0.8))
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color.white.opacity(0.1), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Switch between detected media elements in this tab")
            }

            Divider()
                .frame(height: 16)
                .overlay(Color.white.opacity(0.12))

            // Syphon Output Pill
            Button {
                captureService.isSyphonEnabled.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image("SyphonIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 11, height: 11)
                        .opacity(captureService.isSyphonEnabled ? 0.95 : 0.4)

                    Text(captureService.syphonServerName)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)

                    if captureService.isSyphonEnabled {
                        Circle()
                            .fill(captureService.syphonHasClients ? Color.green : Color.cyan.opacity(0.75))
                            .frame(width: 5, height: 5)
                    }
                }
                .foregroundColor(captureService.isSyphonEnabled ? .white.opacity(0.88) : .white.opacity(0.45))
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(captureService.isSyphonEnabled ? Color.cyan.opacity(0.14) : Color.white.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(
                            captureService.isSyphonEnabled ? Color.cyan.opacity(0.4) : Color.white.opacity(0.08),
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .help(
                captureService.isSyphonEnabled
                    ? "Publishing active tab to Syphon server '\(captureService.syphonServerName)'. Click to stop."
                    : "Click to publish active tab over Syphon."
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
    }

    private func deckRoutingButton(for deckNum: Int) -> some View {
        let assignedTabID = viewModel.deckTabAssignments[deckNum]
        let isBoundHere = assignedTabID == viewModel.selectedTabID
        let isBoundElsewhere = assignedTabID != nil && !isBoundHere
        let helpText: String
        if isBoundHere {
            helpText = "Connected to Deck \(deckNum). Click to disconnect."
        } else if isBoundElsewhere, let otherTitle = viewModel.assignedTabTitle(for: deckNum) {
            helpText = "Deck \(deckNum) is connected to '\(otherTitle)'. Click to switch Deck \(deckNum) to this tab."
        } else {
            helpText = "Connect this tab to Deck \(deckNum)"
        }

        return WebBrowserDeckRoutingButton(
            deckNum: deckNum,
            isBoundHere: isBoundHere,
            isBoundElsewhere: isBoundElsewhere,
            helpText: helpText
        ) {
            viewModel.toggleDeckRouting(deckNum)
        }
    }

    @ViewBuilder
    private var captureStatusPill: some View {
        switch captureService.state(for: viewModel.selectedTabID) {
        case .idle:
            statusChip(color: .gray, text: "Idle")
        case .waitingForSource:
            let label = viewModel.selectedTab.sourceMode == .video ? "Waiting for <video>" : "Waiting for <canvas>"
            statusChip(color: .orange, text: label)
                .help("Play a video in this tab, or switch to Canvas mode for WebGL visualizers")
        case .live(let width, let height):
            statusChip(color: .green, text: "GPU \(width)×\(height)")
                .help("Zero-copy native GPU IOSurface texture (no screen capture)")
        case .corsBlocked:
            statusChip(color: .red, text: "CORS Blocked")
                .help("This cross-origin <video> blocks WebGL texture access without CORS headers")
        case .error(let message):
            statusChip(color: .red, text: message)
                .help(message)
        }
    }

    private func statusChip(color: Color, text: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.85))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(color.opacity(0.35), lineWidth: 1)
        )
    }

    private func navigationErrorBanner(_ error: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundColor(.orange)
            Text(error)
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.9))
                .lineLimit(2)
            Spacer()
            Button("Reload") {
                viewModel.reloadOrStop()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.86))
        .overlay(alignment: .bottom) {
            Divider().overlay(Color.orange.opacity(0.4))
        }
    }

    private var miniPreviewSidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("GPU OUTPUT")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))

                Spacer()

                Button {
                    viewModel.showMiniPreview = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white.opacity(0.65))
                        .frame(width: 20, height: 20)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
            }

            WebBrowserMiniPreviewView(tabID: viewModel.selectedTabID)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.cyan.opacity(0.4), lineWidth: 1)
                )

            if let media = viewModel.selectedTab.detectedMedia {
                VStack(alignment: .leading, spacing: 4) {
                    previewInfoRow(label: "Tab", value: viewModel.selectedTab.title)
                    previewInfoRow(label: "Source", value: media.sourceMode.label)
                    if let res = media.resolutionLabel {
                        previewInfoRow(label: "Native", value: res)
                    }
                    if media.sourceMode == .video {
                        previewInfoRow(label: "Status", value: media.isPlaying ? "Playing" : "Paused")
                    }
                    let decks = viewModel.deckNumbers(for: viewModel.selectedTabID)
                    previewInfoRow(
                        label: "Decks",
                        value: decks.isEmpty ? "Not routed" : decks.map { "Deck \($0)" }.joined(separator: ", ")
                    )
                    previewInfoRow(label: "Path", value: "IOSurface (Zero-Copy)")
                }
            } else {
                Text(viewModel.selectedTab.sourceMode == .video
                     ? "Play a video in this tab to stream its native GPU texture."
                     : "Open a WebGL/Canvas page to mirror its native GPU texture.")
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.5))
            }

            Spacer()
        }
        .padding(10)
        .frame(width: 252)
        .background(Color(red: 0.065, green: 0.065, blue: 0.085))
    }

    // MARK: - Bookmark Star

    private func bookmarkStarButton(isSaved: Bool) -> some View {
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
    private func presentBookmarkEditorForCurrentPage() {
        guard let page = viewModel.bookmarkablePage else { return }
        let existing = bookmarkStore.bookmark(matching: page.url)
        guard let bookmark = existing ?? viewModel.bookmarkCurrentPage(in: bookmarkStore) else { return }
        popoverFocusReturn.capture(page: viewModel.selectedTab.pageController as? VJDeckCEFTabController)
        bookmarkEditorTarget = BookmarkEditorTarget(id: bookmark.id, isNew: existing == nil)
    }

    private func previewInfoRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.45))
            Spacer()
            Text(value)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.85))
                .lineLimit(1)
        }
    }

    private func toolbarIconButton(
        icon: String,
        isActive: Bool = false,
        activeColor: Color = .cyan,
        disabled: Bool = false,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        WebBrowserIconButton(
            icon: icon,
            isActive: isActive,
            activeColor: activeColor,
            disabled: disabled,
            width: 26,
            height: 26,
            help: help,
            action: action
        )
    }
}

private struct WebBrowserDeckRoutingButton: View {
    let deckNum: Int
    let isBoundHere: Bool
    let isBoundElsewhere: Bool
    let helpText: String
    let action: () -> Void

    @State private var isHovering = false

    private var dotColor: Color {
        if isBoundHere { return .cyan }
        if isBoundElsewhere { return .orange.opacity(0.9) }
        return .white.opacity(isHovering ? 0.45 : 0.25)
    }

    private var textColor: Color {
        if isBoundHere { return .cyan }
        if isBoundElsewhere { return .white.opacity(isHovering ? 0.92 : 0.78) }
        return .white.opacity(isHovering ? 0.92 : 0.72)
    }

    private var fillColor: Color {
        if isBoundHere { return Color.cyan.opacity(isHovering ? 0.24 : 0.18) }
        if isHovering { return Color.white.opacity(0.11) }
        return Color.white.opacity(0.055)
    }

    private var strokeColor: Color {
        if isBoundHere { return Color.cyan.opacity(isHovering ? 0.75 : 0.55) }
        if isBoundElsewhere { return Color.orange.opacity(isHovering ? 0.55 : 0.30) }
        return Color.white.opacity(isHovering ? 0.16 : 0.08)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5, height: 5)
                Text("\(deckNum)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
            }
            .foregroundColor(textColor)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5).fill(fillColor))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(strokeColor, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(helpText)
    }
}

// MARK: - Tab Item Pill

private struct WebBrowserTabItemView: View {
    @ObservedObject var tab: WebBrowserTab
    let isSelected: Bool
    let routedDecks: [Int]
    let canClose: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onDuplicate: () -> Void
    let onReload: () -> Void
    let onCloseOthers: () -> Void

    @State private var isHovering = false

    private var hasMedia: Bool {
        tab.detectedMedia != nil
    }

    private var isBoundToDeck: Bool {
        !routedDecks.isEmpty
    }

    private var backgroundFillColor: Color {
        if isSelected { return Color.white.opacity(0.15) }
        if isHovering { return Color.white.opacity(0.075) }
        return Color.white.opacity(0.03)
    }

    private var borderStrokeColor: Color {
        if isSelected && isBoundToDeck { return Color.cyan.opacity(0.65) }
        if isSelected { return Color.white.opacity(0.24) }
        if isBoundToDeck { return Color.cyan.opacity(0.26) }
        return Color.white.opacity(0.06)
    }

    private var idleIconName: String {
        guard hasMedia else { return "globe" }
        return tab.sourceMode == .canvas ? "sparkles" : "play.circle"
    }

    private var idleIconColor: Color {
        if isBoundToDeck { return .cyan }
        if hasMedia { return .green }
        return .white.opacity(0.45)
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        if tab.isLoading {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.6)
                .frame(width: 14, height: 14)
        } else {
            Image(systemName: idleIconName)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(idleIconColor)
                .frame(width: 14, height: 14)
        }
    }

    @ViewBuilder
    private var deckBadges: some View {
        if !routedDecks.isEmpty {
            HStack(spacing: 2) {
                ForEach(routedDecks, id: \.self) { deckNum in
                    Text("D\(deckNum)")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(.cyan)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.cyan.opacity(0.2), in: RoundedRectangle(cornerRadius: 3))
                }
            }
        }
    }

    @ViewBuilder
    private var tabContextMenuItems: some View {
        Button("Reload Tab", action: onReload)
        Button("Duplicate Tab", action: onDuplicate)
        if canClose {
            Divider()
            Button("Close Tab", action: onClose)
            Button("Close Other Tabs", action: onCloseOthers)
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            leadingIndicator

            Text(tab.title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? .white.opacity(0.95) : .white.opacity(0.65))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            deckBadges

            if tab.isPageMuted || tab.volume <= 0.001 {
                Button {
                    tab.toggleMute()
                } label: {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.orange.opacity(0.9))
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
                .help("Tab is muted. Click to unmute.")
            }

            if canClose && (isHovering || isSelected) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.white.opacity(0.6))
                        .frame(width: 16, height: 16)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Close Tab (⌘W)")
            }
        }
        .padding(.horizontal, 8)
        .frame(minWidth: 120, idealWidth: 168, maxWidth: 224, minHeight: 26, maxHeight: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(backgroundFillColor))
        .overlay(alignment: .bottom) {
            if isSelected {
                Capsule()
                    .fill(isBoundToDeck ? Color.cyan : Color.white.opacity(0.65))
                    .frame(height: 1.5)
                    .padding(.horizontal, 10)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(borderStrokeColor, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { isHovering = $0 }
        .contextMenu { tabContextMenuItems }
        .help(tab.currentURL?.absoluteString ?? tab.title)
    }
}

// MARK: - Multi-Tab Chromium (CEF) Host

extension VJDeckCEFTabController: WebBrowserPageController {
    func updateMirrorSize(width: Int, height: Int) {
        updateMirrorWidth(width, height: height)
    }
}

private final class TabContainerView: NSView {
    override func layout() {
        super.layout()
        for subview in subviews where subview.frame != bounds {
            subview.frame = bounds
        }
    }
}

private struct WebBrowserTabHostView: NSViewRepresentable {
    let viewModel: WebBrowserViewModel
    let tabs: [WebBrowserTab]
    let selectedTabID: UUID
    let liveTabIDs: Set<UUID>

    func makeNSView(context: Context) -> NSView {
        let container = TabContainerView(frame: .zero)
        container.clipsToBounds = true
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(red: 0.075, green: 0.075, blue: 0.09, alpha: 1).cgColor
        context.coordinator.syncTabs(
            in: container,
            tabs: tabs,
            selectedTabID: selectedTabID,
            liveTabIDs: liveTabIDs
        )
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.syncTabs(
            in: nsView,
            tabs: tabs,
            selectedTabID: selectedTabID,
            liveTabIDs: liveTabIDs
        )
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.teardownAll()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel)
    }

    @MainActor
    final class Coordinator {
        private final class TabRuntime {
            let tabID: UUID
            let wrapperView: NSView
            let controller: VJDeckCEFTabController
            let delegate: TabCEFDelegate

            init(tabID: UUID, wrapperView: NSView, controller: VJDeckCEFTabController, delegate: TabCEFDelegate) {
                self.tabID = tabID
                self.wrapperView = wrapperView
                self.controller = controller
                self.delegate = delegate
            }
        }

        private let viewModel: WebBrowserViewModel
        private var runtimes: [UUID: TabRuntime] = [:]
        private var lastSelectedTabID: UUID?

        init(viewModel: WebBrowserViewModel) {
            self.viewModel = viewModel
        }

        func syncTabs(
            in container: NSView,
            tabs: [WebBrowserTab],
            selectedTabID: UUID,
            liveTabIDs: Set<UUID>
        ) {
            let validIDs = Set(tabs.map(\.id))
            // Checked before tabs are hidden or closed, which moves AppKit focus elsewhere.
            let pageHadFocus = runtimes.values.contains { $0.controller.pageHasKeyboardFocus }

            // 1. Tear down closed tabs
            for existingID in Array(runtimes.keys) where !validIDs.contains(existingID) {
                if let runtime = runtimes.removeValue(forKey: existingID) {
                    teardown(runtime)
                }
            }

            // 2. Create runtimes for new tabs
            for tab in tabs where runtimes[tab.id] == nil {
                let runtime = createRuntime(for: tab, in: container)
                runtimes[tab.id] = runtime
            }

            // 3. Keep the active tab and all Deck-routed tabs compositing (unhidden);
            //    hide unrelated background tabs.
            for (id, runtime) in runtimes {
                let keepVisible = liveTabIDs.contains(id)
                if runtime.wrapperView.isHidden == keepVisible {
                    runtime.wrapperView.isHidden = !keepVisible
                }
            }

            // 4. Bring the selected tab's opaque wrapper to the top so it receives
            //    all input and never lets a covered live tab bleed through.
            if let selectedRuntime = runtimes[selectedTabID],
               container.subviews.last !== selectedRuntime.wrapperView {
                selectedRuntime.wrapperView.frame = container.bounds
                container.addSubview(selectedRuntime.wrapperView, positioned: .above, relativeTo: nil)
            }

            // 5. Typing follows the selected tab: when a page had keyboard focus, hand it to the new
            //    tab's page. Otherwise keys would reach the previous tab, which may still be live on a
            //    Deck (Space would pause that output).
            if selectedTabID != lastSelectedTabID {
                lastSelectedTabID = selectedTabID
                if pageHadFocus, let selectedRuntime = runtimes[selectedTabID],
                   !selectedRuntime.controller.pageHasKeyboardFocus {
                    selectedRuntime.controller.focusPage()
                }
            }
        }

        func teardownAll() {
            for runtime in runtimes.values {
                teardown(runtime)
            }
            runtimes.removeAll()
        }

        private func createRuntime(for tab: WebBrowserTab, in container: NSView) -> TabRuntime {
            let delegate = TabCEFDelegate(viewModel: viewModel)
            let initialURL = WebBrowserURLResolver.resolve(tab.urlText)?.absoluteString
                ?? WebBrowserURLResolver.defaultHomeURL.absoluteString

            let controller = VJDeckCEFTabController(
                tabID: tab.id,
                initialURL: initialURL,
                trackerScript: WebBrowserVideoTrackerScript.source,
                delegate: delegate
            )

            let wrapper = NSView(frame: container.bounds)
            wrapper.clipsToBounds = true
            wrapper.autoresizingMask = [.width, .height]
            wrapper.wantsLayer = true
            wrapper.layer?.backgroundColor = NSColor(red: 0.075, green: 0.075, blue: 0.09, alpha: 1).cgColor
            wrapper.addSubview(controller.containerView)
            pin(controller.containerView, to: wrapper)

            container.addSubview(wrapper)

            let runtime = TabRuntime(
                tabID: tab.id,
                wrapperView: wrapper,
                controller: controller,
                delegate: delegate
            )
            viewModel.attachPageController(controller, for: tab.id)
            return runtime
        }

        private func teardown(_ runtime: TabRuntime) {
            viewModel.detachPageController(runtime.controller, for: runtime.tabID)
            runtime.controller.close()
            runtime.wrapperView.removeFromSuperview()
        }

        private func pin(_ child: NSView, to parent: NSView) {
            child.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                child.topAnchor.constraint(equalTo: parent.topAnchor),
                child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
                child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            ])
        }
    }

    private final class TabCEFDelegate: NSObject, VJDeckCEFTabDelegate {
        private weak var viewModel: WebBrowserViewModel?

        init(viewModel: WebBrowserViewModel) {
            self.viewModel = viewModel
        }

        func cefTab(
            _ tabID: UUID,
            didUpdateLoading isLoading: Bool,
            canGoBack: Bool,
            canGoForward: Bool
        ) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleLoadingStateChange(
                    isLoading: isLoading,
                    canGoBack: canGoBack,
                    canGoForward: canGoForward,
                    for: tabID
                )
            }
        }

        func cefTab(_ tabID: UUID, didUpdateURL urlString: String) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleAddressChange(urlString, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didUpdateTitle title: String) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleTitleChange(title, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didUpdateFaviconURLs urls: [String]) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleFaviconChange(urls, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didUpdateProgress progress: Double) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleProgressChange(progress, for: tabID)
            }
        }

        func cefTabDidStartNavigation(_ tabID: UUID) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleNavigationStart(for: tabID)
            }
        }

        func cefTabDidFinishNavigation(_ tabID: UUID) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleNavigationFinish(for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didFailNavigationWithError errorDescription: String) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleNavigationFailureMessage(errorDescription, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didReceiveTrackerPayload payload: [String: Any]) {
            Task { @MainActor [weak viewModel] in
                viewModel?.handleTrackerMessage(payload, for: tabID)
            }
        }

        func cefTab(_ tabID: UUID, didRequestOpenPopupURL urlString: String) {
            guard let url = URL(string: urlString) else { return }
            Task { @MainActor [weak viewModel] in
                viewModel?.openNewTab(url: url, select: true)
            }
        }

        func cefTab(_ tabID: UUID, handleKeyEquivalent event: NSEvent, perform: Bool) -> Bool {
            guard let command = WebBrowserShortcut.command(for: event) else { return false }
            if perform {
                // Runs after the CEF callback returns; Close Tab tears down a browser.
                Task { @MainActor [weak viewModel] in
                    viewModel?.commands.send(command)
                }
            }
            return true
        }

        func cefTab(_ tabID: UUID, didReceiveZeroCopy surface: IOSurfaceRef) {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    WebBrowserCaptureService.shared.deliverExternalIOSurface(surface, for: tabID)
                }
            } else {
                Task { @MainActor in
                    WebBrowserCaptureService.shared.deliverExternalIOSurface(surface, for: tabID)
                }
            }
        }
    }
}

// MARK: - Compact Live GPU Output Preview

private struct WebBrowserMiniPreviewView: NSViewRepresentable {
    let tabID: UUID

    func makeNSView(context: Context) -> MetalLayerView {
        let view = MetalLayerView(frame: .zero)
        view.metalLayer.device = context.coordinator.renderer?.device
        view.metalLayer.pixelFormat = .bgra8Unorm
        view.metalLayer.framebufferOnly = false
        context.coordinator.setTargetTabID(tabID)
        context.coordinator.start(view: view)
        return view
    }

    func updateNSView(_ nsView: MetalLayerView, context: Context) {
        context.coordinator.setTargetTabID(tabID)
    }

    static func dismantleNSView(_ nsView: MetalLayerView, coordinator: Coordinator) {
        coordinator.stop()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(tabID: tabID)
    }

    final class Coordinator {
        let renderer: MetalRenderer?
        private var displayLink: AppDisplayLinkDriver?
        private weak var metalLayer: CAMetalLayer?
        private var invalidated = false
        private var targetTabID: UUID
        private let lock = NSLock()
        private var throttle = DisplayLinkFrameThrottle()
        private var presentedEmptyFrame = false

        init(tabID: UUID) {
            self.targetTabID = tabID
            self.renderer = MetalRenderer()
        }

        func setTargetTabID(_ id: UUID) {
            lock.withLock {
                if targetTabID != id {
                    targetTabID = id
                    presentedEmptyFrame = false
                }
            }
        }

        @MainActor
        func start(view: MetalLayerView) {
            metalLayer = view.metalLayer
            lock.withLock { invalidated = false }
            let driver = AppDisplayLinkDriver(label: "com.bada.VJDeck.web-browser-mini-preview") { [weak self] in
                self?.render()
            }
            displayLink = driver
            driver.start(for: view)
        }

        @MainActor
        func stop() {
            lock.withLock { invalidated = true }
            let driver = displayLink
            displayLink = nil
            driver?.stop()
        }

        private func render() {
            autoreleasepool {
                let (isStopped, tabID) = lock.withLock { (invalidated, targetTabID) }
                guard !isStopped,
                      let layer = metalLayer,
                      let renderer = renderer else { return }

                let now = CFAbsoluteTimeGetCurrent()
                guard throttle.shouldRender(at: now, interval: 1.0 / 60.0) else { return }

                let pixelBuffer = WebBrowserSharedFrameStore.shared.copyLatestPixelBuffer(for: tabID)
                if pixelBuffer == nil && presentedEmptyFrame {
                    return
                }

                let size = layer.drawableSize
                guard size.width > 0, size.height > 0 else { return }
                guard let drawable = layer.nextDrawable() else { return }

                guard let pixelBuffer,
                      let texture = renderer.texture(from: pixelBuffer) else {
                    renderer.clearDrawable(drawable)
                    presentedEmptyFrame = true
                    return
                }
                renderer.render(texture: texture, toDrawable: drawable, viewSize: size)
                presentedEmptyFrame = false
            }
        }
    }
}
