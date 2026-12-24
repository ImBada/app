import AppKit

/// A tool window (BPM Clock, Timecode, Cue List, Layers, each of the Dashboard's): open, closed and
/// where, saved for launch and layouts. The window is made when it first opens and kept, with its
/// content, when it closes. Each window's controller makes it (`makeWindow`), opens it (`present`),
/// and adds what its closing ends.
@MainActor
class ToolWindowController: NSObject, NSWindowDelegate {
    private let stateKey: String
    private let lastFrameKey: String
    private(set) var window: NSWindow?
    private(set) lazy var stateRecorder = WindowStateRecorder(
        matching: { [weak self] in $0 === self?.window },
        save: { [weak self] in self?.saveState() }
    )
    /// Where the window was when it last closed, to open there again.
    private(set) var lastClosedFrame: NSRect?

    /// The frame is saved under `stateKey` while the window is open, and under `lastFrameKey` for
    /// good, to open there again after a relaunch.
    init(stateKey: String, lastFrameKey: String) {
        self.stateKey = stateKey
        self.lastFrameKey = lastFrameKey
        super.init()
    }

    /// Where the closed window opens, in this session or the next.
    var lastFrame: NSRect? { lastClosedFrame ?? SavedWindowFrame.load(forKey: lastFrameKey) }

    var openWindow: NSWindow? { window.flatMap { $0.isVisible || $0.isMiniaturized ? $0 : nil } }

    /// Opens the window, or brings it forward.
    func showWindow() {
        present(at: nil, makeKey: true)
    }

    /// Reopened at launch in front without becoming key: keys keep going to the window launch made key.
    func restoreWindow(at frame: NSRect?) {
        present(at: frame, makeKey: false)
    }

    // MARK: What each window does its own way

    /// The window with its content, from `WindowChrome.makeToolWindow`.
    func makeWindow() -> NSWindow { fatalError("makeWindow() has not been implemented") }

    /// Opens the window at `frame`, or where it last was when `frame` is nil, or brings it forward.
    func present(at frame: NSRect?, makeKey: Bool) { fatalError("present(at:makeKey:) has not been implemented") }

    /// The frame to open the window at again, which is where it is.
    func savedFrame(of window: NSWindow) -> NSRect { window.frame }

    /// Puts the window at `frame` before it opens.
    func move(_ window: NSWindow, to frame: NSRect) {
        window.setFrame(frame, display: false)
    }

    // MARK: Opening

    /// The window, made on first use. Reopening reuses the closed one.
    func loadWindow() -> NSWindow {
        if let window { return window }
        let window = makeWindow()
        window.delegate = self
        window.center()
        self.window = window
        return window
    }

    /// Puts the closed window at `frame`, else where it last closed, in this session or before.
    func place(_ window: NSWindow, at frame: NSRect?) {
        if let frame = frame ?? lastFrame, SavedWindowFrame.isOnScreen(frame) {
            move(window, to: frame)
        } else if !SavedWindowFrame.isOnScreen(window.frame) {
            window.center()
        }
    }

    func bringForward(_ window: NSWindow, makeKey: Bool) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        if makeKey { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
    }

    // MARK: Closing and saving

    func windowWillClose(_ notification: Notification) {
        if let frame = window.map(savedFrame) {
            lastClosedFrame = frame
            SavedWindowFrame.store(frame, forKey: lastFrameKey)
        }
        // Still visible inside `windowWillClose`: clear the open-window entry directly. Not when
        // quitting: AppKit closes every window after the save at quit (`AppTermination`).
        if !AppTermination.hasBegun {
            UserDefaults.standard.removeObject(forKey: stateKey)
        }
    }

    /// Whether the window is open and where: saved at quit and whenever it changes (`stateRecorder`).
    func saveState() {
        guard let window = openWindow else {
            UserDefaults.standard.removeObject(forKey: stateKey)
            return
        }
        let frame = savedFrame(of: window)
        SavedWindowFrame.store(frame, forKey: stateKey)
        SavedWindowFrame.store(frame, forKey: lastFrameKey)
    }

    /// What the window shows is gone for good: nothing is kept of the closed window.
    func forgetFrames() {
        lastClosedFrame = nil
        for key in [stateKey, lastFrameKey] { UserDefaults.standard.removeObject(forKey: key) }
    }
}
