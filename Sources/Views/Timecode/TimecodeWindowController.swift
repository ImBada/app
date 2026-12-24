import AppKit

/// The Timecode window. The timecode and its mappings work whether or not the window is open
/// (`TimecodeModel`).
@MainActor
final class TimecodeWindowController: ToolWindowController, RestorableWindowController {
    nonisolated static let windowTitle = "Timecode"
    nonisolated static let stateKey = "timecodeWindowState"
    nonisolated static let lastFrameKey = "timecodeLastWindowFrame"

    let model: TimecodeModel

    init(model: TimecodeModel) {
        self.model = model
        super.init(stateKey: Self.stateKey, lastFrameKey: Self.lastFrameKey)
    }

    private var timecodeView: TimecodeWindowView? { window?.contentView as? TimecodeWindowView }

    /// A window that is already open stays where it is.
    override func present(at frame: NSRect?, makeKey: Bool) {
        let window = loadWindow()
        if openWindow == nil { place(window, at: frame) }
        bringForward(window, makeKey: makeKey)
        timecodeView?.updateRunning()
        stateRecorder.setNeedsSave()
    }

    /// The window has one size: only its place comes from `frame`.
    override func move(_ window: NSWindow, to frame: NSRect) {
        window.setFrameTopLeftPoint(NSPoint(x: frame.minX, y: frame.maxY))
    }

    override func makeWindow() -> NSWindow {
        let window = WindowChrome.makeToolWindow(title: Self.windowTitle, contentSize: TimecodeWindowView.size, isResizable: false)
        window.contentView = TimecodeWindowView(model: model)
        return window
    }

    override func windowWillClose(_ notification: Notification) {
        super.windowWillClose(notification)
        // Input mapping belongs to the window: closing it ends mapping mode.
        if let midi = model.midi, midi.isMappingMode { midi.cancelMapping() }
        timecodeView?.stop()
    }
}
