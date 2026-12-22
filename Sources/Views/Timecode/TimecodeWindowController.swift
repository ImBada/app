import AppKit

/// The Timecode window: open, closed and where, saved for launch and layouts. The timecode and its
/// mappings work whether or not the window is open (`TimecodeModel`).
@MainActor
final class TimecodeWindowController: NSObject, NSWindowDelegate, RestorableWindowController {
    nonisolated static let windowTitle = "Timecode"
    nonisolated static let stateKey = "timecodeWindowState"
    nonisolated static let lastFrameKey = "timecodeLastWindowFrame"

    let model: TimecodeModel
    private var window: NSWindow?
    private lazy var stateRecorder = WindowStateRecorder(
        matching: { [weak self] in $0 === self?.window },
        save: { [weak self] in self?.saveState() }
    )
    /// Where the window was when it last closed, to open there again.
    private var lastClosedFrame: NSRect?

    init(model: TimecodeModel) {
        self.model = model
        super.init()
    }

    var openWindow: NSWindow? { window.flatMap { $0.isVisible || $0.isMiniaturized ? $0 : nil } }
    private var timecodeView: TimecodeWindowView? { window?.contentView as? TimecodeWindowView }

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
        if window.isMiniaturized {
            window.deminiaturize(nil)
        } else if !window.isVisible {
            if let frame = frame ?? lastClosedFrame ?? SavedWindowFrame.load(forKey: Self.lastFrameKey),
               SavedWindowFrame.isOnScreen(frame) {
                window.setFrameTopLeftPoint(NSPoint(x: frame.minX, y: frame.maxY))
            } else if !SavedWindowFrame.isOnScreen(window.frame) {
                window.center()
            }
        }
        if makeKey { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
        timecodeView?.updateRunning()
        stateRecorder.setNeedsSave()
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: TimecodeWindowView.size),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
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
        window.contentView = TimecodeWindowView(model: model)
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
        timecodeView?.stop()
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
