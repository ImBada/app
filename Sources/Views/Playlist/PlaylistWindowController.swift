import AppKit
import SwiftUI

/// Manages the singleton playlist window.
@MainActor
final class PlaylistWindowController: NSObject, NSWindowDelegate {
    static let shared = PlaylistWindowController()
    nonisolated static let windowTitle = "Playlist"
    nonisolated static let stateKey = "playlistWindowState"
    /// Leading space the title-bar traffic lights take. Toolbars that start
    /// at the window's left edge (sidebar hidden) begin after it.
    nonisolated static let trafficLightInset: CGFloat = 78
    /// Narrowest sidebar that still fits the traffic lights beside its header buttons.
    nonisolated static let minSidebarWidth: CGFloat = 150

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
        // The green button zooms instead of entering full screen, which would hide the
        // traffic lights while the toolbar still leaves room for them.
        newWindow.collectionBehavior.insert(.fullScreenNone)
        newWindow.contentView = NSHostingView(
            rootView: PlaylistView()
                .preferredColorScheme(.dark)
                .padding(.top, 1)
                .background(Color(red: 0.09, green: 0.09, blue: 0.11))
                .ignoresSafeArea()
        )
        newWindow.isReleasedWhenClosed = false
        newWindow.minSize = NSSize(width: 320, height: 250)
        newWindow.delegate = self
        newWindow.center()
        newWindow.makeKeyAndOrderFront(nil)

        self.window = newWindow
    }

    func windowWillClose(_ notification: Notification) {
        PlaylistViewModel.shared.midiViewModel.cancelMapping()
    }

    /// Input learning stays armed app-wide, so a minimized Playlist would keep
    /// capturing keys and MIDI/OSC for a mapping the user can no longer see.
    func windowWillMiniaturize(_ notification: Notification) {
        PlaylistViewModel.shared.midiViewModel.cancelMapping()
    }
}
