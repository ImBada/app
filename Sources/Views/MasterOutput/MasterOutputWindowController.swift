import AppKit
import ColorSync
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
    /// The pictures in the window and in the fullscreen output, each stopped when its window closes.
    private var preview: MasterPreviewView?
    private var fullscreenPreview: MasterPreviewView?

    nonisolated static let stateKey = "masterOutputWindowState"
    private static let lastFrameKey = "masterOutputLastWindowFrame"
    private static let reopenLayersKey = "masterOutputReopenLayers"
    nonisolated static let windowTitle = "Master Output"

    private var lastClosedFrame: NSRect?
    private var reopenLayersWithMaster = UserDefaults.standard.bool(forKey: MasterOutputWindowController.reopenLayersKey)
    private var fullscreenWindow: NSWindow?
    /// The display chosen for the fullscreen output, kept while it is unplugged so that the output
    /// comes back with it. By UUID: a display can get another ID when it is plugged in again.
    private var fullscreenDisplayUUID: CFUUID?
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
                self?.followFullscreenDisplay()
            }
        }
        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.followFullscreenDisplay() }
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

        let window = WindowChrome.makeToolWindow(title: Self.windowTitle, contentSize: NSSize(width: 960, height: 580))
        let preview = MasterPreviewView(viewModel: viewModel, renderer: renderer, syphonService: syphonService!)
        self.preview = preview
        window.contentView = MasterOutputWindowView(
            viewModel: viewModel, midi: midiViewModel, preview: preview,
            actions: .init(
                openLayers: { LayersWindowController.shared.showWindow() },
                openEffects: { EffectsWindowController.shared.show(for: nil) },
                goFullscreen: { [weak self] in self?.goFullscreen(on: $0) },
                exitFullscreen: { [weak self] in self?.exitFullscreen() }
            )
        )
        let minimum = MasterOutputWindowView.minSize
        window.minSize = minimum
        window.delegate = self
        if let frame {
            window.setFrame(SavedWindowFrame.grown(frame, toAtLeast: minimum), display: false)
        } else if let frame = lastClosedFrame ?? SavedWindowFrame.load(forKey: Self.lastFrameKey),
           SavedWindowFrame.isOnScreen(frame) {
            window.setFrame(SavedWindowFrame.grown(frame, toAtLeast: minimum), display: false)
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
        let preview = MasterPreviewView(viewModel: viewModel, renderer: renderer, syphonService: syphonService, kind: .output)
        fullscreenPreview = preview
        fsWindow.contentView = FullscreenContainerView(preview: preview, exitAction: { [weak self] in
            self?.exitFullscreen()
        })
        fsWindow.isReleasedWhenClosed = false
        fsWindow.setFrame(screen.frame, display: true)
        fsWindow.makeKeyAndOrderFront(nil)
        fsWindow.orderFrontRegardless()

        fullscreenWindow = fsWindow
        viewModel.fullscreenDisplayID = Self.displayID(of: screen)
        fullscreenDisplayUUID = Self.displayUUID(of: screen)
    }

    func exitFullscreen() {
        fullscreenDisplayUUID = nil
        closeFullscreenOutput()
    }

    private func closeFullscreenOutput() {
        guard let fsWin = fullscreenWindow else { return }
        fullscreenWindow = nil
        viewModel.fullscreenDisplayID = nil
        // Order out, then end the output's render session now: until it ends, the
        // output stays the renderer's leader and the preview and Syphon get no new
        // frames. Close after a short delay so a display link callback in flight finishes.
        fsWin.orderOut(nil)
        fullscreenPreview?.stop()
        fullscreenPreview = nil
        fsWin.contentView = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            fsWin.close()
        }
    }

    /// Keeps the fullscreen output on its display. When that display is unplugged, macOS moves the
    /// output's window to another screen, where it covers the app and takes every click: close it
    /// until the display is back.
    private func followFullscreenDisplay() {
        guard let uuid = fullscreenDisplayUUID else { return }
        guard let screen = NSScreen.screens.first(where: { Self.displayUUID(of: $0) == uuid }) else {
            closeFullscreenOutput()
            return
        }
        guard let fsWindow = fullscreenWindow else {
            goFullscreen(on: screen)
            return
        }
        viewModel.fullscreenDisplayID = Self.displayID(of: screen)
        applyFullscreenOutputWindowPolicy(to: fsWindow)
        fsWindow.setFrame(screen.frame, display: true)
        fsWindow.orderFrontRegardless()
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private static func displayUUID(of screen: NSScreen) -> CFUUID? {
        displayID(of: screen).flatMap { CGDisplayCreateUUIDFromDisplayID($0)?.takeRetainedValue() }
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
        // End the preview's render session: the closed window is kept, and its display
        // link would otherwise keep rendering into it, holding Master's effect
        // textures. `showWindow` makes a new window and view.
        preview?.stop()
        preview = nil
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

/// Master's picture over the whole output, with a right-click menu that has "Exit Fullscreen".
private final class FullscreenContainerView: NSView {
    private let preview: NSView
    private let exitAction: () -> Void

    init(preview: NSView, exitAction: @escaping () -> Void) {
        self.preview = preview
        self.exitAction = exitAction
        super.init(frame: .zero)
        addSubview(preview)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        preview.frame = bounds
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Exit Fullscreen", action: #selector(exitFullscreen), keyEquivalent: "")
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func exitFullscreen() {
        exitAction()
    }
}
