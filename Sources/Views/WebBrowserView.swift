import AppKit
import Metal
import ObjectiveC
import QuartzCore
import SwiftUI
import WebKit

struct WebBrowserView: View {
    @ObservedObject var viewModel: WebBrowserViewModel
    @ObservedObject var captureService: WebBrowserCaptureService
    var onCloseWindow: () -> Void = {}
    @FocusState private var isAddressBarFocused: Bool

    private static let playbackRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider().overlay(Color.white.opacity(0.08))
            navigationBar
            Divider().overlay(Color.white.opacity(0.08))
            captureRoutingBar
            Divider().overlay(Color.white.opacity(0.08))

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

                if viewModel.showMiniPreview {
                    Divider().overlay(Color.white.opacity(0.1))
                    miniPreviewSidebar
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
        }
        .background(Color(red: 0.075, green: 0.075, blue: 0.09))
        .background(keyboardShortcutsLayer)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.16), value: viewModel.showMiniPreview)
        .onChange(of: viewModel.selectedTabID) { _, _ in
            isAddressBarFocused = false
        }
        .onChange(of: viewModel.addressBarFocusTrigger) { _, _ in
            Task { @MainActor in
                isAddressBarFocused = true
            }
        }
    }

    // MARK: - Keyboard Shortcuts (Window-Scoped)

    private var keyboardShortcutsLayer: some View {
        Group {
            Button("") { viewModel.openNewTab(focusAddressBar: true) }
                .keyboardShortcut("t", modifiers: .command)
            Button("") {
                if !viewModel.closeTab(viewModel.selectedTabID) {
                    onCloseWindow()
                }
            }
            .keyboardShortcut("w", modifiers: .command)
            Button("") { isAddressBarFocused = true }
                .keyboardShortcut("l", modifiers: .command)
            Button("") { viewModel.reloadOrStop() }
                .keyboardShortcut("r", modifiers: .command)
            Button("") { viewModel.goBack() }
                .keyboardShortcut("[", modifiers: .command)
            Button("") { viewModel.goForward() }
                .keyboardShortcut("]", modifiers: .command)
            Button("") { viewModel.selectPreviousTab() }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button("") { viewModel.selectNextTab() }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            ForEach(0..<9, id: \.self) { index in
                Button("") {
                    if index == 8 {
                        if let last = viewModel.tabs.last {
                            viewModel.selectTab(last.id)
                        }
                    } else {
                        viewModel.selectTab(at: index)
                    }
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
        }
        .labelsHidden()
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
    }

    // MARK: - Row 0: Tab Strip

    private var tabBar: some View {
        HStack(spacing: 4) {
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
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: viewModel.selectedTabID) { _, newID in
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }

            Button {
                viewModel.openNewTab(focusAddressBar: true)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("New Tab (⌘T)")
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(Color(red: 0.06, green: 0.06, blue: 0.075))
    }

    // MARK: - Row 1: Navigation & Media Controls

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

            // Quick Site Presets
            Menu {
                ForEach(WebBrowserPreset.defaults) { preset in
                    Button {
                        if let url = URL(string: preset.urlString) {
                            viewModel.load(url: url)
                        }
                    } label: {
                        Label(preset.title, systemImage: preset.systemImage)
                    }
                }
            } label: {
                Image(systemName: "bookmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Quick Video Sites")

            if let media = viewModel.detectedMedia, media.sourceMode == .video {
                Divider()
                    .frame(height: 16)
                    .overlay(Color.white.opacity(0.12))

                toolbarIconButton(
                    icon: media.isPlaying ? "pause.fill" : "play.fill",
                    isActive: media.isPlaying,
                    help: media.isPlaying ? "Pause Video" : "Play Video"
                ) {
                    viewModel.togglePlayPause()
                }

                Menu {
                    ForEach(Self.playbackRates, id: \.self) { rate in
                        Button {
                            viewModel.setPlaybackRate(rate)
                        } label: {
                            let label = String(format: "%.2g×", rate)
                            if abs(media.playbackRate - rate) < 0.01 {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    Text(String(format: "%.2g×", media.playbackRate))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(abs(media.playbackRate - 1.0) > 0.01 ? .orange : .white.opacity(0.75))
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Browser Video Playback Rate")
            }

            toolbarIconButton(
                icon: viewModel.isPageMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                isActive: viewModel.isPageMuted,
                activeColor: .orange,
                help: viewModel.isPageMuted ? "Unmute Tab Audio" : "Mute Tab Audio"
            ) {
                viewModel.toggleMute()
            }

            toolbarIconButton(
                icon: "sidebar.right",
                isActive: viewModel.showMiniPreview,
                activeColor: .cyan,
                help: viewModel.showMiniPreview ? "Hide Native GPU Texture Preview" : "Show Native GPU Texture Preview"
            ) {
                viewModel.showMiniPreview.toggle()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(red: 0.09, green: 0.09, blue: 0.11))
    }

    // MARK: - Row 2: GPU Source Mode, Deck Routing & Syphon

    private var captureRoutingBar: some View {
        HStack(spacing: 8) {
            captureStatusPill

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

            // Per-tab pinned Deck Routing Pills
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

            // Syphon Output Pill (always pinned to outputTab)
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
        let dotColor: Color = isBoundHere ? .cyan : (isBoundElsewhere ? .orange : .white.opacity(0.25))
        let textColor: Color = isBoundHere ? .cyan : (isBoundElsewhere ? .orange.opacity(0.9) : .white.opacity(0.72))
        let fillColor: Color = isBoundHere
            ? Color.cyan.opacity(0.18)
            : (isBoundElsewhere ? Color.orange.opacity(0.10) : Color.white.opacity(0.06))
        let strokeColor: Color = isBoundHere
            ? Color.cyan.opacity(0.55)
            : (isBoundElsewhere ? Color.orange.opacity(0.4) : Color.white.opacity(0.08))
        let helpText: String
        if isBoundHere {
            helpText = "Connected to Deck \(deckNum). Click to disconnect."
        } else if isBoundElsewhere, let otherTitle = viewModel.assignedTabTitle(for: deckNum) {
            helpText = "Deck \(deckNum) is connected to '\(otherTitle)'. Click to switch Deck \(deckNum) to this tab."
        } else {
            helpText = "Connect this tab to Deck \(deckNum)"
        }

        return Button {
            viewModel.toggleDeckRouting(deckNum)
        } label: {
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
        .help(helpText)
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
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(
                    disabled ? .white.opacity(0.25)
                        : isActive ? activeColor : .white.opacity(0.8)
                )
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isActive ? activeColor.opacity(0.16) : Color.white.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(isActive ? activeColor.opacity(0.45) : Color.white.opacity(0.08), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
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
        if isSelected { return Color.white.opacity(0.12) }
        if isHovering { return Color.white.opacity(0.07) }
        return Color.white.opacity(0.035)
    }

    private var borderStrokeColor: Color {
        if isBoundToDeck { return Color.cyan.opacity(0.55) }
        if isSelected { return Color.white.opacity(0.16) }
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

            if tab.isPageMuted {
                Button {
                    tab.setMuted(false)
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
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(borderStrokeColor, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { isHovering = $0 }
        .contextMenu { tabContextMenuItems }
        .help(tab.currentURL?.absoluteString ?? tab.title)
    }
}

// MARK: - Multi-Tab WKWebView Host

private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        target?.userContentController(userContentController, didReceive: message)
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
            let webView: WKWebView
            let delegate: TabWebViewDelegate
            var observations: [NSKeyValueObservation] = []

            init(tabID: UUID, wrapperView: NSView, webView: WKWebView, delegate: TabWebViewDelegate) {
                self.tabID = tabID
                self.wrapperView = wrapperView
                self.webView = webView
                self.delegate = delegate
            }
        }

        private let viewModel: WebBrowserViewModel
        private var runtimes: [UUID: TabRuntime] = [:]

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

            // 3. Keep the active tab, pinned Syphon/Master tab, and all Deck-routed
            //    tabs compositing (unhidden); hide unrelated background tabs.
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
        }

        func teardownAll() {
            for runtime in runtimes.values {
                teardown(runtime)
            }
            runtimes.removeAll()
        }

        private func createRuntime(for tab: WebBrowserTab, in container: NSView) -> TabRuntime {
            let delegate = TabWebViewDelegate(tabID: tab.id, viewModel: viewModel)

            let config = WKWebViewConfiguration()
            config.websiteDataStore = .default()
            config.mediaTypesRequiringUserActionForPlayback = []
            config.allowsAirPlayForMediaPlayback = false
            config.preferences.isElementFullscreenEnabled = false

            let userScript = WKUserScript(
                source: WebBrowserVideoTrackerScript.source,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
            config.userContentController.addUserScript(userScript)
            config.userContentController.add(
                WeakScriptMessageProxy(target: delegate),
                name: WebBrowserVideoTrackerScript.messageHandlerName
            )

            let webView = WKWebView(frame: container.bounds, configuration: config)
            webView.customUserAgent = WebBrowserViewModel.safariUserAgent
            webView.allowsBackForwardNavigationGestures = true
            webView.setValue(false, forKey: "drawsBackground")

            // Keep WebKit pumping video frames even when covered by another tab
            // or occluded behind other VJ windows during a live set.
            let occlusionSel = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
            if webView.responds(to: occlusionSel),
               let imp = class_getMethodImplementation(type(of: webView), occlusionSel) {
                typealias SetBoolFn = @convention(c) (AnyObject, Selector, Bool) -> Void
                unsafeBitCast(imp, to: SetBoolFn.self)(webView, occlusionSel, false)
            }

            webView.navigationDelegate = delegate
            webView.uiDelegate = delegate

            // Opaque dark wrapper prevents covered pinned tabs from bleeding through
            // while the front tab loads or renders transparent regions.
            let wrapper = NSView(frame: container.bounds)
            wrapper.autoresizingMask = [.width, .height]
            wrapper.wantsLayer = true
            wrapper.layer?.backgroundColor = NSColor(red: 0.075, green: 0.075, blue: 0.09, alpha: 1).cgColor
            wrapper.addSubview(webView)
            pin(webView, to: wrapper)

            container.addSubview(wrapper)

            let runtime = TabRuntime(
                tabID: tab.id,
                wrapperView: wrapper,
                webView: webView,
                delegate: delegate
            )
            runtime.observations = observe(webView: webView, tabID: tab.id)

            viewModel.attachWebView(webView, for: tab.id)
            tab.loadInitialPageIfNeeded()
            return runtime
        }

        private func observe(webView: WKWebView, tabID: UUID) -> [NSKeyValueObservation] {
            [
                webView.observe(\.url, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView, for: tabID)
                    }
                },
                webView.observe(\.title, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView, for: tabID)
                    }
                },
                webView.observe(\.isLoading, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView, for: tabID)
                    }
                },
                webView.observe(\.canGoBack, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView, for: tabID)
                    }
                },
                webView.observe(\.canGoForward, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView, for: tabID)
                    }
                },
                webView.observe(\.estimatedProgress, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView, for: tabID)
                    }
                },
            ]
        }

        private func teardown(_ runtime: TabRuntime) {
            runtime.observations.removeAll()
            runtime.webView.configuration.userContentController.removeScriptMessageHandler(
                forName: WebBrowserVideoTrackerScript.messageHandlerName
            )
            runtime.webView.navigationDelegate = nil
            runtime.webView.uiDelegate = nil
            viewModel.detachWebView(runtime.webView, for: runtime.tabID)
            runtime.webView.stopLoading()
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

    @MainActor
    private final class TabWebViewDelegate: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        private let tabID: UUID
        private weak var viewModel: WebBrowserViewModel?

        init(tabID: UUID, viewModel: WebBrowserViewModel) {
            self.tabID = tabID
            self.viewModel = viewModel
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard message.name == WebBrowserVideoTrackerScript.messageHandlerName else { return }
            viewModel?.handleTrackerMessage(message.body, for: tabID)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            viewModel?.handleNavigationStart(for: tabID)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            viewModel?.handleNavigationFinish(from: webView, for: tabID)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            viewModel?.handleNavigationFailure(error, for: tabID)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            viewModel?.handleNavigationFailure(error, for: tabID)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                viewModel?.openNewTab(url: url, select: true)
            }
            return nil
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
