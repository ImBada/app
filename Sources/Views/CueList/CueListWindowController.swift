import AppKit

/// The Cue List window. The cues run whether or not the window is open (`CueListModel`).
@MainActor
final class CueListWindowController: ToolWindowController, RestorableWindowController {
    nonisolated static let windowTitle = "Cue List"
    nonisolated static let stateKey = "cueListWindowState"
    nonisolated static let lastFrameKey = "cueListLastWindowFrame"

    let model: CueListModel
    let presets: FXPresetLibrary?

    init(model: CueListModel, presets: FXPresetLibrary?) {
        self.model = model
        self.presets = presets
        super.init(stateKey: Self.stateKey, lastFrameKey: Self.lastFrameKey)
    }

    private var cueListView: CueListWindowView? { window?.contentView as? CueListWindowView }

    override func present(at frame: NSRect?, makeKey: Bool) {
        let window = loadWindow()
        if openWindow == nil {
            place(window, at: frame)
        } else if let frame {
            window.setFrame(frame, display: true)
        }
        bringForward(window, makeKey: makeKey)
        cueListView?.updateRunning()
        stateRecorder.setNeedsSave()
    }

    override func makeWindow() -> NSWindow {
        let window = WindowChrome.makeToolWindow(title: Self.windowTitle, contentSize: CueListWindowView.defaultSize)
        window.contentMinSize = CueListWindowView.minimumSize
        window.contentView = CueListWindowView(model: model, presets: presets)
        return window
    }

    override func windowWillClose(_ notification: Notification) {
        super.windowWillClose(notification)
        // Input mapping belongs to the window: closing it ends mapping mode.
        if let midi = model.midi, midi.isMappingMode { midi.cancelMapping() }
        cueListView?.stop()
    }
}
