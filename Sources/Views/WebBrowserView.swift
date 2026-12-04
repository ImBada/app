import AppKit
import Metal
import ObjectiveC
import QuartzCore
import SwiftUI
import WebKit

struct WebBrowserView: View {
    @ObservedObject var viewModel: WebBrowserViewModel
    @ObservedObject var captureService: WebBrowserCaptureService
    @FocusState private var isAddressBarFocused: Bool

    private static let playbackRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            Divider().overlay(Color.white.opacity(0.08))
            captureRoutingBar
            Divider().overlay(Color.white.opacity(0.08))

            HStack(spacing: 0) {
                ZStack(alignment: .top) {
                    WebBrowserRepresentable(
                        viewModel: viewModel,
                        captureService: captureService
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
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.16), value: viewModel.showMiniPreview)
    }

    // MARK: - Row 1: Navigation & Media Controls

    private var navigationBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                toolbarIconButton(
                    icon: "chevron.left",
                    disabled: !viewModel.canGoBack,
                    help: "Back"
                ) {
                    viewModel.goBack()
                }

                toolbarIconButton(
                    icon: "chevron.right",
                    disabled: !viewModel.canGoForward,
                    help: "Forward"
                ) {
                    viewModel.goForward()
                }

                toolbarIconButton(
                    icon: viewModel.isLoading ? "xmark" : "arrow.clockwise",
                    help: viewModel.isLoading ? "Stop Loading" : "Reload"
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

                    TextField("Enter URL or search…", text: $viewModel.urlText)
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
                help: viewModel.isPageMuted ? "Unmute Browser Audio" : "Mute Browser Audio"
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

            // Source mode toggle: Video (<video>) vs Canvas (<canvas> / WebGL)
            HStack(spacing: 2) {
                ForEach(WebBrowserSourceMode.allCases) { mode in
                    let selected = captureService.sourceMode == mode
                    Button {
                        captureService.sourceMode = mode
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

            if let media = viewModel.detectedMedia, media.sourceCount > 1 {
                Button {
                    viewModel.cycleDetectedSource()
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
                .help("Switch between detected media elements on this page")
            }

            Divider()
                .frame(height: 16)
                .overlay(Color.white.opacity(0.12))

            // One-click Deck Routing Pills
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
                        let isRouted = viewModel.routedDeckNumbers.contains(deckNum)
                        Button {
                            viewModel.toggleDeckRouting(deckNum)
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(isRouted ? Color.cyan : Color.white.opacity(0.25))
                                    .frame(width: 5, height: 5)
                                Text("\(deckNum)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                            }
                            .foregroundColor(isRouted ? .cyan : .white.opacity(0.72))
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(isRouted ? Color.cyan.opacity(0.18) : Color.white.opacity(0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .stroke(isRouted ? Color.cyan.opacity(0.55) : Color.white.opacity(0.08), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(isRouted ? "Disconnect Browser from Deck \(deckNum)" : "Send Browser GPU Video to Deck \(deckNum)")
                    }
                }
            }

            Spacer(minLength: 4)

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
                    ? "Publishing raw GPU video to Syphon server '\(captureService.syphonServerName)'. Click to stop."
                    : "Click to publish Browser GPU video over Syphon."
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(red: 0.07, green: 0.07, blue: 0.09))
    }

    @ViewBuilder
    private var captureStatusPill: some View {
        switch captureService.state {
        case .idle:
            statusChip(color: .gray, text: "Idle")
        case .waitingForSource:
            let label = captureService.sourceMode == .video ? "Waiting for <video>" : "Waiting for <canvas>"
            statusChip(color: .orange, text: label)
                .help("Play a video on the page, or switch to Canvas mode for WebGL visualizers")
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

            WebBrowserMiniPreviewView()
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.cyan.opacity(0.4), lineWidth: 1)
                )

            if let media = viewModel.detectedMedia {
                VStack(alignment: .leading, spacing: 4) {
                    previewInfoRow(label: "Source", value: media.sourceMode.label)
                    if let res = media.resolutionLabel {
                        previewInfoRow(label: "Native", value: res)
                    }
                    if media.sourceMode == .video {
                        previewInfoRow(label: "Status", value: media.isPlaying ? "Playing" : "Paused")
                    }
                    previewInfoRow(label: "Path", value: "IOSurface (Zero-Copy)")
                }
            } else {
                Text(captureService.sourceMode == .video
                     ? "Play a video in the browser to stream its native GPU texture."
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

// MARK: - WKWebView Wrapper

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

private struct WebBrowserRepresentable: NSViewRepresentable {
    let viewModel: WebBrowserViewModel
    let captureService: WebBrowserCaptureService

    func makeNSView(context: Context) -> WKWebView {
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
            WeakScriptMessageProxy(target: context.coordinator),
            name: WebBrowserVideoTrackerScript.messageHandlerName
        )

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = WebBrowserViewModel.safariUserAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.setValue(false, forKey: "drawsBackground")

        // Keep WebKit pumping video frames even when the browser window is
        // occluded behind other VJ windows during a live set.
        let occlusionSel = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        if webView.responds(to: occlusionSel),
           let imp = class_getMethodImplementation(type(of: webView), occlusionSel) {
            typealias SetBoolFn = @convention(c) (AnyObject, Selector, Bool) -> Void
            let fn = unsafeBitCast(imp, to: SetBoolFn.self)
            fn(webView, occlusionSel, false)
        }

        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        context.coordinator.attach(to: webView)
        viewModel.webView = webView
        captureService.attach(to: webView)
        viewModel.loadInitialPageIfNeeded()

        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.detach(from: nsView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel, captureService: captureService)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        private let viewModel: WebBrowserViewModel
        private let captureService: WebBrowserCaptureService
        private var observations: [NSKeyValueObservation] = []

        init(viewModel: WebBrowserViewModel, captureService: WebBrowserCaptureService) {
            self.viewModel = viewModel
            self.captureService = captureService
        }

        func attach(to webView: WKWebView) {
            observations = [
                webView.observe(\.url, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView)
                    }
                },
                webView.observe(\.title, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView)
                    }
                },
                webView.observe(\.isLoading, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView)
                    }
                },
                webView.observe(\.canGoBack, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView)
                    }
                },
                webView.observe(\.canGoForward, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView)
                    }
                },
                webView.observe(\.estimatedProgress, options: [.new]) { [weak self, weak webView] _, _ in
                    Task { @MainActor in
                        guard let self, let webView else { return }
                        self.viewModel.syncNavigationState(from: webView)
                    }
                },
            ]
        }

        func detach(from webView: WKWebView) {
            observations.removeAll()
            webView.configuration.userContentController.removeScriptMessageHandler(
                forName: WebBrowserVideoTrackerScript.messageHandlerName
            )
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            captureService.detach(from: webView)
            if viewModel.webView === webView {
                viewModel.webView = nil
            }
        }

        // MARK: - WKScriptMessageHandler

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard message.name == WebBrowserVideoTrackerScript.messageHandlerName else { return }
            viewModel.handleTrackerMessage(message.body)
        }

        // MARK: - WKNavigationDelegate

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            viewModel.handleNavigationStart()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            viewModel.syncNavigationState(from: webView)
            viewModel.applyMuteOverrideIfNeeded()
            viewModel.requestMirrorRefresh()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            viewModel.handleNavigationFailure(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            viewModel.handleNavigationFailure(error)
        }

        // MARK: - WKUIDelegate

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                viewModel.load(url: url)
            }
            return nil
        }
    }
}

// MARK: - Compact Live GPU Output Preview

private struct WebBrowserMiniPreviewView: NSViewRepresentable {
    func makeNSView(context: Context) -> MetalLayerView {
        let view = MetalLayerView(frame: .zero)
        view.metalLayer.device = context.coordinator.renderer?.device
        view.metalLayer.pixelFormat = .bgra8Unorm
        view.metalLayer.framebufferOnly = false
        context.coordinator.start(view: view)
        return view
    }

    func updateNSView(_ nsView: MetalLayerView, context: Context) {}

    static func dismantleNSView(_ nsView: MetalLayerView, coordinator: Coordinator) {
        coordinator.stop()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        let renderer: MetalRenderer?
        private var displayLink: AppDisplayLinkDriver?
        private weak var metalLayer: CAMetalLayer?
        private var invalidated = false
        private let lock = NSLock()
        private var throttle = DisplayLinkFrameThrottle()
        private var presentedEmptyFrame = false

        init() {
            self.renderer = MetalRenderer()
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
                let isStopped = lock.withLock { invalidated }
                guard !isStopped,
                      let layer = metalLayer,
                      let renderer = renderer else { return }

                let now = CFAbsoluteTimeGetCurrent()
                guard throttle.shouldRender(at: now, interval: 1.0 / 60.0) else { return }

                let pixelBuffer = WebBrowserSharedFrameStore.shared.copyLatestPixelBuffer()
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
