import AppKit
import SwiftUI
import Combine

@MainActor
final class MasterOutputWindowController: NSObject, NSWindowDelegate, RestorableWindowController {
    static let shared = MasterOutputWindowController()

    private var window: NSWindow?
    let viewModel = MasterOutputViewModel()
    let midiViewModel = MIDIViewModel(deck: 5)
    private var midiFeedbackCancellable: AnyCancellable?
    private var valueCancellable: AnyCancellable?
    /// Shared by the preview and the fullscreen output, which take turns
    /// rendering so Master runs once per refresh. An output on a slower
    /// display renders its own frames too.
    private var renderer: MasterMixerRenderer?
    private var syphonService: SyphonOutputService?

    nonisolated static let stateKey = "masterOutputWindowState"
    private static let lastFrameKey = "masterOutputLastWindowFrame"
    private static let reopenLayersKey = "masterOutputReopenLayers"
    nonisolated static let windowTitle = "Master Output"

    private var lastClosedFrame: NSRect?
    private var reopenLayersWithMaster = UserDefaults.standard.bool(forKey: MasterOutputWindowController.reopenLayersKey)
    private var fullscreenWindow: NSWindow?
    private lazy var stateRecorder = WindowStateRecorder(
        matching: { [weak self] in $0 === self?.window },
        save: { [weak self] in self?.saveWindowState() }
    )
    private var screenObserver: Any?
    private var activeSpaceObserver: Any?

    override init() {
        super.init()
        setupMIDI()
        // Watch for monitor connect/disconnect
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.viewModel.refreshScreens()
                self?.restoreFullscreenOutputPlacement()
            }
        }
        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.restoreFullscreenOutputPlacement() }
        }
    }

    func restoreWindow(at frame: NSRect?) {
        showWindow(frame: frame)
    }

    func saveState() {
        viewModel.savePersistentState()
        saveWindowState()
    }

    /// Whether the window is open, and where: saved at quit and whenever it changes (`stateRecorder`).
    private func saveWindowState() {
        guard let w = openWindow, let frameToSave = layoutFrame else {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
            return
        }
        if !w.styleMask.contains(.fullScreen) {
            SavedWindowFrame.store(w.frame, forKey: Self.lastFrameKey)
        }
        SavedWindowFrame.store(frameToSave, forKey: Self.stateKey)
        UserDefaults.standard.removeObject(forKey: Self.reopenLayersKey)
    }

    var openWindow: NSWindow? { window.flatMap { $0.isVisible || $0.isMiniaturized ? $0 : nil } }

    /// In full screen, the frame it had before.
    var layoutFrame: NSRect? {
        guard let w = openWindow else { return nil }
        guard w.styleMask.contains(.fullScreen) else { return w.frame }
        return lastClosedFrame ?? SavedWindowFrame.load(forKey: Self.lastFrameKey) ?? w.frame
    }

    /// The screen Master is watched on: the fullscreen output's, else the window's.
    var outputScreen: NSScreen? { fullscreenWindow?.screen ?? openWindow?.screen }

    var isWindowOpen: Bool { window.map { $0.isVisible || $0.isMiniaturized } ?? false }

    /// Opening the window next does not bring Layers back with it: a layout preset decides
    /// whether Layers opens, and where.
    func forgetLayersReopen() {
        reopenLayersWithMaster = false
        UserDefaults.standard.removeObject(forKey: Self.reopenLayersKey)
    }

    /// Shows the window. Opening, it goes to `frame` (launch restore), else where it last closed.
    func showWindow(frame: NSRect? = nil) {
        if let window = window, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }

        if renderer == nil {
            renderer = MasterMixerRenderer(audio: viewModel.fxAudio)
            renderer.map(viewModel.attachFXRenderer)
        }
        guard let renderer else { return }

        if syphonService == nil {
            let service = SyphonOutputService(device: renderer.device)
            service.start(name: "Master")
            syphonService = service
        }

        let contentView = MasterOutputView(
            viewModel: viewModel,
            renderer: renderer,
            syphonService: syphonService!,
            midi: midiViewModel
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 580),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // The title row fills the title bar beside the traffic lights, as in the Layers window.
        // The title stays set (hidden) for the Window menu.
        window.title = Self.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(window)
        WindowChrome.hideZoomButton(window)
        // The fade length takes its width from the crossfader, which stays as long as without it.
        // The content asks for that width: once the window shows, the hosting view sets the
        // window's `minSize` from it.
        let minWidth: CGFloat? = Ver2Features.isEnabled ? 620 : nil
        window.contentView = NSHostingView(rootView: contentView.frame(minWidth: minWidth).preferredColorScheme(.dark))
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: minWidth ?? 480, height: 310)
        window.delegate = self
        if let frame {
            window.setFrame(frame, display: false)
        } else if let frame = lastClosedFrame ?? SavedWindowFrame.load(forKey: Self.lastFrameKey),
           SavedWindowFrame.isOnScreen(frame) {
            window.setFrame(frame, display: false)
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)

        self.window = window
        viewModel.activate()

        if reopenLayersWithMaster {
            reopenLayersWithMaster = false
            UserDefaults.standard.removeObject(forKey: Self.reopenLayersKey)
            LayersWindowController.shared.showWindow()
            window.makeKeyAndOrderFront(nil)
        }
        stateRecorder.setNeedsSave()
    }

    // MARK: - Fullscreen Output

    func goFullscreen(on screen: NSScreen) {
        exitFullscreen()

        guard let renderer, let syphonService else { return }

        let fsWindow = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        fsWindow.isOpaque = true
        fsWindow.backgroundColor = .black
        fsWindow.hasShadow = false
        applyFullscreenOutputWindowPolicy(to: fsWindow)
        let hostingView = NSHostingView(rootView:
            MasterPreviewView(
                viewModel: viewModel,
                renderer: renderer,
                syphonService: syphonService,
                kind: .output
            )
            .ignoresSafeArea()
            .background(Color.black)
        )
        let container = FullscreenContainerView(exitAction: { [weak self] in
            self?.exitFullscreen()
        })
        container.addSubview(hostingView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: container.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        fsWindow.contentView = container
        fsWindow.isReleasedWhenClosed = false
        fsWindow.setFrame(screen.frame, display: true)
        fsWindow.makeKeyAndOrderFront(nil)
        fsWindow.orderFrontRegardless()

        fullscreenWindow = fsWindow
        viewModel.fullscreenDisplayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    func exitFullscreen() {
        guard let fsWin = fullscreenWindow else { return }
        fullscreenWindow = nil
        viewModel.fullscreenDisplayID = nil
        // Order out, then drop the content so dismantleNSView ends the output's
        // render session now: until it ends, the output stays the renderer's
        // leader and the preview and Syphon get no new frames. Close after a
        // short delay so a display link callback in flight finishes.
        fsWin.orderOut(nil)
        fsWin.contentView = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            fsWin.close()
        }
    }

    private func restoreFullscreenOutputPlacement() {
        guard let fsWindow = fullscreenWindow,
              let displayID = viewModel.fullscreenDisplayID,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
              }) else { return }

        applyFullscreenOutputWindowPolicy(to: fsWindow)
        fsWindow.setFrame(screen.frame, display: true)
        fsWindow.orderFrontRegardless()
    }

    private func applyFullscreenOutputWindowPolicy(to window: NSWindow) {
        window.level = .screenSaver
        window.hidesOnDeactivate = false
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary,
        ]
    }

    // MARK: - NSWindowDelegate

    func windowWillEnterFullScreen(_ notification: Notification) {
        if let w = (notification.object as? NSWindow) ?? window, !w.styleMask.contains(.fullScreen) {
            lastClosedFrame = w.frame
            SavedWindowFrame.store(w.frame, forKey: Self.lastFrameKey)
        }
    }

    func windowWillClose(_ notification: Notification) {
        midiViewModel.cancelMapping()
        if let w = (notification.object as? NSWindow) ?? window, !w.styleMask.contains(.fullScreen) {
            lastClosedFrame = w.frame
            SavedWindowFrame.store(w.frame, forKey: Self.lastFrameKey)
        }
        // Layers controls Master Output only: remember if it was open so reopening Master brings it back,
        // then close it now (committing any pending rename before saving). Not when quitting: AppKit
        // closes every window after the save at quit, and Master and Layers reopen at launch.
        if !AppTermination.hasBegun {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
            reopenLayersWithMaster = LayersWindowController.shared.isWindowOpen
            UserDefaults.standard.set(reopenLayersWithMaster, forKey: Self.reopenLayersKey)
        }
        LayersWindowController.shared.closeWindow()
        viewModel.savePersistentState()
        exitFullscreen()
        viewModel.deactivate()
        syphonService?.stop()
        syphonService = nil
        // Drop the content, as a deck window does, so dismantleNSView ends the
        // preview's render session. The closed window is kept, and its display
        // link would otherwise keep rendering into it, holding Master's effect
        // textures. `showWindow` makes a new window and view.
        (notification.object as? NSWindow)?.contentView = nil
    }

    // MARK: - MIDI

    private func setupMIDI() {
        midiViewModel.onFeedbackSyncRequested = { [weak self] in
            self?.syncMIDIStateFeedback()
        }

        midiViewModel.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .masterCrossfadeA:
                if !self.midiViewModel.isLocallyEditing(.masterCrossfade) {
                    self.viewModel.pressCrossfade(to: 0)
                }
            case .masterCrossfadeB:
                if !self.midiViewModel.isLocallyEditing(.masterCrossfade) {
                    self.viewModel.pressCrossfade(to: 1)
                }
            case .masterToggle:
                if !self.midiViewModel.isLocallyEditing(.masterOpacity) {
                    self.viewModel.pressMasterToggle()
                }
            default:
                break
            }
        }

        midiViewModel.onCCValue = { [weak self] action, value in
            guard let self else { return }
            switch action {
            case .masterCrossfade:
                self.viewModel.crossfade = value
            case .masterOpacity:
                self.viewModel.masterOpacity = value
            default:
                break
            }
        }

        midiFeedbackCancellable = viewModel.$masterOpacity
            .map { $0 > 0 }
            .removeDuplicates()
            .sink { [weak self] isOn in
                self?.midiViewModel.updateFeedback(action: .masterToggle, isOn: isOn)
            }

        midiViewModel.onValueRequested = { [weak viewModel] in viewModel?.value(of: $0, afterWait: $1) }
        valueCancellable = viewModel.valueChanges.sink { [weak midiViewModel] in midiViewModel?.valueChanges.send() }
        AppControls.shared.add(midiViewModel)
    }

    private func syncMIDIStateFeedback() {
        midiViewModel.updateFeedback(
            action: .masterToggle,
            isOn: viewModel.masterOpacity > 0
        )
    }
}

/// NSView that shows a right-click context menu with "Exit Fullscreen".
private class FullscreenContainerView: NSView {
    let exitAction: () -> Void

    init(exitAction: @escaping () -> Void) {
        self.exitAction = exitAction
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Exit Fullscreen", action: #selector(exitFullscreen), keyEquivalent: "")
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func exitFullscreen() {
        exitAction()
    }
}
