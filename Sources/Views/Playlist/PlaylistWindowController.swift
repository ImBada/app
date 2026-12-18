import AppKit

/// Manages the singleton playlist window.
@MainActor
final class PlaylistWindowController: NSObject, NSWindowDelegate {
    static let shared = PlaylistWindowController()
    nonisolated static let windowTitle = "Playlist"
    nonisolated static let stateKey = "playlistWindowState"
    nonisolated static let trafficLightInset = PlaylistWindowLayout.trafficLightInset
    nonisolated static let minSidebarWidth = PlaylistWindowLayout.minSidebarWidth

    private var window: NSWindow?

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

    func showWindow() {
        // A minimized window reports !isVisible; reuse it instead of building a second one.
        if let window = window, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            return
        }

        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 500),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        newWindow.title = Self.windowTitle
        newWindow.titlebarAppearsTransparent = true
        newWindow.titleVisibility = .hidden
        newWindow.titlebarSeparatorStyle = .none
        newWindow.isMovableByWindowBackground = false
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(newWindow)
        WindowChrome.hideZoomButton(newWindow)
        // The green button zooms instead of entering full screen, which would hide the
        // traffic lights while the toolbar still leaves room for them.
        newWindow.collectionBehavior.insert(.fullScreenNone)
        newWindow.appearance = NSAppearance(named: .darkAqua)
        newWindow.contentView = PlaylistWindowView(vm: .shared)
        newWindow.isReleasedWhenClosed = false
        // The smallest size the SwiftUI window allowed.
        newWindow.contentMinSize = NSSize(width: 500, height: 333)
        newWindow.delegate = self
        newWindow.center()
        newWindow.makeKeyAndOrderFront(nil)

        self.window = newWindow
    }

    func windowWillClose(_ notification: Notification) {
        (window?.contentView as? PlaylistWindowView)?.windowWillClose()
        PlaylistViewModel.shared.midiViewModel.cancelMapping()
    }

    /// Input learning stays armed app-wide, so a minimized Playlist would keep
    /// capturing keys and MIDI/OSC for a mapping the user can no longer see.
    func windowWillMiniaturize(_ notification: Notification) {
        PlaylistViewModel.shared.midiViewModel.cancelMapping()
    }
}
