import AppKit

/// Manages the Master Layers floating tool window lifecycle and frame persistence.
@MainActor
final class LayersWindowController: NSObject, NSWindowDelegate {
    nonisolated static let windowTitle = "Layers"
    nonisolated static let stateKey = "masterLayersWindowState"
    static let minimumContentSize = NSSize(width: 310, height: 180)

    let viewModel: MasterOutputViewModel
    let maxDecks: Int
    let onNewDeck: () -> Void
    private var window: NSWindow?

    init(viewModel: MasterOutputViewModel, maxDecks: Int = 4, onNewDeck: @escaping () -> Void = {}) {
        self.viewModel = viewModel
        self.maxDecks = maxDecks
        self.onNewDeck = onNewDeck
        super.init()
    }

    func restoreIfNeeded() {
        guard let saved = UserDefaults.standard.array(forKey: Self.stateKey) as? [Double],
              saved.count == 4 else { return }
        showWindow()
        let rect = NSRect(x: saved[0], y: saved[1], width: saved[2], height: saved[3])
        if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) }) {
            window?.setFrame(rect, display: true)
        }
    }

    func saveState() {
        guard let w = window, w.isVisible || w.isMiniaturized else {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
            return
        }
        let f = w.frame
        UserDefaults.standard.set([f.origin.x, f.origin.y, f.size.width, f.size.height], forKey: Self.stateKey)
    }

    /// The content view, kept with the window across close/reopen (suspended while closed).
    var layersView: LayersWindowView? { window?.contentView as? LayersWindowView }
    var isWindowOpen: Bool { window.map { $0.isVisible || $0.isMiniaturized } ?? false }
    /// Frame the window had when it last closed, restored on the next `showWindow()`.
    private(set) var lastClosedFrame: NSRect?

    func showWindow() {
        if let window, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }

        // Reopening reuses the closed window: its view only needs to resume and catch up.
        let target = window ?? makeWindow()
        window = target
        layersView?.setUpdatesActive(true)
        if let frame = lastClosedFrame, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            target.setFrame(frame, display: false)
        }
        target.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 320),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        newWindow.title = Self.windowTitle
        newWindow.titleVisibility = .hidden
        newWindow.titlebarAppearsTransparent = true
        newWindow.titlebarSeparatorStyle = .none
        newWindow.collectionBehavior.insert(.fullScreenNone)
        newWindow.appearance = NSAppearance(named: .darkAqua)
        newWindow.tabbingMode = .disallowed
        newWindow.isReleasedWhenClosed = false
        newWindow.isRestorable = false
        newWindow.contentMinSize = Self.minimumContentSize
        newWindow.contentView = LayersWindowView(viewModel: viewModel, maxDecks: maxDecks, onNewDeck: onNewDeck)
        newWindow.delegate = self
        newWindow.center()
        return newWindow
    }

    func windowWillClose(_ notification: Notification) {
        saveState()
        lastClosedFrame = window?.frame
        // A closed window must not keep reconciling the table on every view-model change.
        layersView?.setUpdatesActive(false)
        viewModel.savePersistentState()
    }
}
