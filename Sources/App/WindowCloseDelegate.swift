import AppKit

/// Handles safe cleanup for deck windows.
/// With isReleasedWhenClosed = false, we nil out contentView first
/// so the deck stops as it leaves the window, then allow the window to release.
final class WindowCloseDelegate: NSObject, NSWindowDelegate {
    static let shared = WindowCloseDelegate()

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        // Remove contentView first so the deck stops and lets go of its media
        window.contentView = nil
        // Now safe to let the window dealloc on next run loop cycle
        DispatchQueue.main.async {
            window.isReleasedWhenClosed = true
        }
    }
}
