import AppKit

/// Manages the Master Layers floating tool window.
@MainActor
final class LayersWindowController: ToolWindowController, RestorableWindowController {
    nonisolated static let windowTitle = "Layers"
    nonisolated static let stateKey = "masterLayersWindowState"
    nonisolated static let lastFrameKey = "masterLayersLastWindowFrame"
    static let minimumContentSize = NSSize(width: 324, height: 180)

    let viewModel: MasterOutputViewModel
    let maxDecks: Int
    let onNewDeck: () -> Void
    let onNewMiniDeck: () -> Void

    init(viewModel: MasterOutputViewModel, maxDecks: Int = 4, onNewDeck: @escaping () -> Void = {},
         onNewMiniDeck: @escaping () -> Void = {}) {
        self.viewModel = viewModel
        self.maxDecks = maxDecks
        self.onNewDeck = onNewDeck
        self.onNewMiniDeck = onNewMiniDeck
        super.init(stateKey: Self.stateKey, lastFrameKey: Self.lastFrameKey)
    }

    /// The content view, kept with the window across close/reopen (suspended while closed).
    var layersView: LayersWindowView? { window?.contentView as? LayersWindowView }
    var isWindowOpen: Bool { openWindow != nil }

    /// Unlike the other tool windows it becomes key at launch too.
    override func restoreWindow(at frame: NSRect?) {
        present(at: frame, makeKey: true)
    }

    /// A window that is already open stays where it is.
    override func present(at frame: NSRect?, makeKey: Bool) {
        if let window = openWindow {
            bringForward(window, makeKey: makeKey)
            return
        }
        // Reopening reuses the closed window: its view only needs to resume and catch up.
        let window = loadWindow()
        layersView?.setUpdatesActive(true)
        place(window, at: frame)
        bringForward(window, makeKey: makeKey)
        stateRecorder.setNeedsSave()
    }

    /// Closes the Layers window if open (e.g. when Master Output closes).
    func closeWindow() {
        openWindow?.close()
    }

    override func makeWindow() -> NSWindow {
        let window = WindowChrome.makeToolWindow(title: Self.windowTitle, contentSize: NSSize(width: 380, height: 320))
        window.contentMinSize = Self.minimumContentSize
        window.contentView = LayersWindowView(viewModel: viewModel, maxDecks: maxDecks, onNewDeck: onNewDeck,
                                              onNewMiniDeck: onNewMiniDeck)
        return window
    }

    override func windowWillClose(_ notification: Notification) {
        super.windowWillClose(notification)
        // A closed window must not keep reconciling the table on every view-model change.
        layersView?.setUpdatesActive(false)
        viewModel.savePersistentState()
    }
}
