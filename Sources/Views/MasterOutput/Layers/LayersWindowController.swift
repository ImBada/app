import AppKit

/// Manages the Master Layers floating tool window lifecycle and frame persistence.
@MainActor
final class LayersWindowController: NSObject, NSWindowDelegate {
    nonisolated static let windowTitle = "Layers"
    nonisolated static let stateKey = "masterLayersWindowState"
    nonisolated static let lastFrameKey = "masterLayersLastWindowFrame"
    static let minimumContentSize = NSSize(width: 310, height: 180)

    let viewModel: MasterOutputViewModel
    let maxDecks: Int
    let onNewDeck: () -> Void
    let onNewMiniDeck: () -> Void
    private var window: NSWindow?

    init(viewModel: MasterOutputViewModel, maxDecks: Int = 4, onNewDeck: @escaping () -> Void = {},
         onNewMiniDeck: @escaping () -> Void = {}) {
        self.viewModel = viewModel
        self.maxDecks = maxDecks
        self.onNewDeck = onNewDeck
        self.onNewMiniDeck = onNewMiniDeck
        super.init()
    }

    private static func savedFrame(forKey key: String) -> NSRect? {
        guard let saved = UserDefaults.standard.array(forKey: key) as? [Double],
              saved.count == 4 else { return nil }
        return NSRect(x: saved[0], y: saved[1], width: saved[2], height: saved[3])
    }

    private static func storeFrame(_ frame: NSRect, forKey key: String) {
        UserDefaults.standard.set([frame.origin.x, frame.origin.y, frame.size.width, frame.size.height], forKey: key)
    }

    func restoreIfNeeded() {
        guard let rect = Self.savedFrame(forKey: Self.stateKey) else { return }
        showWindow()
        if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) }) {
            window?.setFrame(rect, display: true)
        }
    }

    func saveState() {
        guard let w = window, w.isVisible || w.isMiniaturized else {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
            return
        }
        Self.storeFrame(w.frame, forKey: Self.stateKey)
        Self.storeFrame(w.frame, forKey: Self.lastFrameKey)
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
        if let frame = lastClosedFrame ?? Self.savedFrame(forKey: Self.lastFrameKey),
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            target.setFrame(frame, display: false)
        } else if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(target.frame) }) {
            target.center()
        }
        target.makeKeyAndOrderFront(nil)
    }

    /// Closes the Layers window if open (e.g. when Master Output closes).
    func closeWindow() {
        guard let window, window.isVisible || window.isMiniaturized else { return }
        window.close()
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
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(newWindow)
        WindowChrome.hideZoomButton(newWindow)
        newWindow.appearance = NSAppearance(named: .darkAqua)
        newWindow.tabbingMode = .disallowed
        newWindow.isReleasedWhenClosed = false
        newWindow.isRestorable = false
        newWindow.contentMinSize = Self.minimumContentSize
        newWindow.contentView = LayersWindowView(viewModel: viewModel, maxDecks: maxDecks, onNewDeck: onNewDeck,
                                                  onNewMiniDeck: onNewMiniDeck)
        newWindow.delegate = self
        newWindow.center()
        return newWindow
    }

    func windowWillClose(_ notification: Notification) {
        if let frame = (notification.object as? NSWindow)?.frame ?? window?.frame {
            lastClosedFrame = frame
            Self.storeFrame(frame, forKey: Self.lastFrameKey)
        }
        // The window is still visible inside `windowWillClose`, so clear its persisted
        // open-window entry directly instead of calling `saveState()`.
        UserDefaults.standard.removeObject(forKey: Self.stateKey)
        // A closed window must not keep reconciling the table on every view-model change.
        layersView?.setUpdatesActive(false)
        viewModel.savePersistentState()
    }
}
