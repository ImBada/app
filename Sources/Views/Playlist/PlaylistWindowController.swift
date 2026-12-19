import AppKit

/// Manages the singleton playlist window.
@MainActor
final class PlaylistWindowController: NSObject, NSWindowDelegate, RestorableWindowController {
    static let shared = PlaylistWindowController()
    nonisolated static let windowTitle = "Playlist"
    nonisolated static let stateKey = "playlistWindowState"
    nonisolated static let trafficLightInset = PlaylistWindowLayout.trafficLightInset
    nonisolated static let minSidebarWidth = PlaylistWindowLayout.minSidebarWidth

    private var window: NSWindow?
    private lazy var stateRecorder = WindowStateRecorder(
        matching: { [weak self] in $0 === self?.window },
        save: { [weak self] in self?.saveState() }
    )

    func restoreWindow(at frame: NSRect?) {
        showWindow(frame: frame)
    }

    var openWindow: NSWindow? { window.flatMap { $0.isVisible || $0.isMiniaturized ? $0 : nil } }

    func saveState() {
        guard let w = window, w.isVisible || w.isMiniaturized else {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
            return
        }
        SavedWindowFrame.store(w.frame, forKey: Self.stateKey)
    }

    /// Shows the window. Opening, it goes to `frame` (launch restore), else centered.
    func showWindow(frame: NSRect? = nil) {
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
        newWindow.appearance = NSAppearance(named: .darkAqua)
        newWindow.contentView = PlaylistWindowView(vm: .shared)
        newWindow.isReleasedWhenClosed = false
        // The smallest size the SwiftUI window allowed.
        newWindow.contentMinSize = NSSize(width: 500, height: 333)
        newWindow.delegate = self
        if let frame {
            newWindow.setFrame(frame, display: false)
        } else {
            newWindow.center()
        }
        newWindow.makeKeyAndOrderFront(nil)

        self.window = newWindow
        stateRecorder.setNeedsSave()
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
