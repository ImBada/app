import AppKit

/// The Cue List window: open, closed and where, saved for launch and layouts. The cues run whether
/// or not the window is open (`CueListModel`).
@MainActor
final class CueListWindowController: NSObject, NSWindowDelegate, RestorableWindowController {
    nonisolated static let windowTitle = "Cue List"
    nonisolated static let stateKey = "cueListWindowState"
    nonisolated static let lastFrameKey = "cueListLastWindowFrame"

    let model: CueListModel
    let presets: FXPresetLibrary?
    private var window: NSWindow?
    private lazy var stateRecorder = WindowStateRecorder(
        matching: { [weak self] in $0 === self?.window },
        save: { [weak self] in self?.saveState() }
    )
    /// Where the window was when it last closed, to open there again.
    private var lastClosedFrame: NSRect?

    init(model: CueListModel, presets: FXPresetLibrary?) {
        self.model = model
        self.presets = presets
        super.init()
    }

    var openWindow: NSWindow? { window.flatMap { $0.isVisible || $0.isMiniaturized ? $0 : nil } }
    private var cueListView: CueListWindowView? { window?.contentView as? CueListWindowView }

    /// Opens the window, or brings it forward.
    func showWindow() {
        present(at: nil, makeKey: true)
    }

    /// Reopened at launch in front without becoming key: keys keep going to the window launch made key.
    func restoreWindow(at frame: NSRect?) {
        present(at: frame, makeKey: false)
    }

    private func present(at frame: NSRect?, makeKey: Bool) {
        let window = window ?? makeWindow()
        self.window = window
        if window.isVisible || window.isMiniaturized {
            if let frame { window.setFrame(frame, display: true) }
            if window.isMiniaturized { window.deminiaturize(nil) }
        } else if let frame = frame ?? lastClosedFrame ?? SavedWindowFrame.load(forKey: Self.lastFrameKey),
                  SavedWindowFrame.isOnScreen(frame) {
            window.setFrame(frame, display: false)
        } else if !SavedWindowFrame.isOnScreen(window.frame) {
            window.center()
        }
        if makeKey { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
        cueListView?.updateRunning()
        stateRecorder.setNeedsSave()
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: CueListWindowView.defaultSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        // The name shows in the header; the title stays set, hidden, for the Window menu.
        window.title = Self.windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(window)
        WindowChrome.hideZoomButton(window)
        window.appearance = NSAppearance(named: .darkAqua)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentMinSize = CueListWindowView.minimumSize
        window.contentView = CueListWindowView(model: model, presets: presets)
        window.delegate = self
        window.center()
        return window
    }

    func windowWillClose(_ notification: Notification) {
        if let frame = window?.frame {
            lastClosedFrame = frame
            SavedWindowFrame.store(frame, forKey: Self.lastFrameKey)
        }
        // Still visible inside `windowWillClose`: clear the open-window entry directly. Not when
        // quitting: AppKit closes every window after the save at quit (`AppTermination`).
        if !AppTermination.hasBegun {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
        }
        // Input mapping belongs to the window: closing it ends mapping mode.
        if let midi = model.midi, midi.isMappingMode { midi.cancelMapping() }
        cueListView?.stop()
    }

    /// Whether the window is open and where: saved at quit and whenever it changes (`stateRecorder`).
    func saveState() {
        guard let window, window.isVisible || window.isMiniaturized else {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
            return
        }
        SavedWindowFrame.store(window.frame, forKey: Self.stateKey)
        SavedWindowFrame.store(window.frame, forKey: Self.lastFrameKey)
    }
}
