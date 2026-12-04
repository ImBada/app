import AppKit
import Metal
import QuartzCore
import SwiftUI

struct WebBrowserView: View {
    @ObservedObject var viewModel: WebBrowserViewModel
    @ObservedObject var captureService: WebBrowserCaptureService
    var onCloseWindow: () -> Void = {}
    @FocusState var isAddressBarFocused: Bool
    @ObservedObject var bookmarkStore = WebBrowserBookmarkStore.shared
    /// Not observed here: only the favicon views redraw when an icon loads.
    let favicons = WebBrowserFaviconStore.shared
    @State var bookmarkEditorTarget: BookmarkEditorTarget?
    @State var popoverFocusReturn = PopoverFocusReturn()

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
