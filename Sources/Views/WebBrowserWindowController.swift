import AppKit
import SwiftUI

/// Manages the dedicated Web Browser window, direct GPU IOSurface extraction
/// lifecycle, and window frame persistence across app launches.
@MainActor
final class WebBrowserWindowController: NSObject, NSWindowDelegate {
    static let shared = WebBrowserWindowController()

    nonisolated static let windowTitle = "Web Browser"
    nonisolated static let stateKey = "webBrowserWindowState"

    private var window: NSWindow?
    let viewModel = WebBrowserViewModel()
    private let captureService = WebBrowserCaptureService.shared

    var isWindowVisible: Bool {
        window?.isVisible == true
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

    /// Closes the browser window and tears down all live CEF tabs prior to `VJDeckCEFRuntime.shutdown()`.
    func closeForTermination() {
        guard let w = window else { return }
        viewModel.pauseAllMedia()
        viewModel.disconnectAllDecks()
        captureService.deactivate()
        w.contentView = nil
        w.orderOut(nil)
        window = nil
    }

    func showWindow() {
        // Any live window is reused (a minimized one reports !isVisible); building a second one would
        // create a second Chromium browser for every tab.
        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            return
        }

        captureService.activate()
        viewModel.registerAllTabsWithCaptureService()

        let contentView = WebBrowserView(
            viewModel: viewModel,
            captureService: captureService,
            onCloseWindow: { [weak self] in
                self?.window?.performClose(nil)
            }
        )

        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        newWindow.title = Self.windowTitle
        newWindow.titlebarAppearsTransparent = true
        newWindow.backgroundColor = NSColor(red: 0.075, green: 0.075, blue: 0.09, alpha: 1)
        newWindow.contentView = NSHostingView(rootView: contentView)
        newWindow.isReleasedWhenClosed = false
        newWindow.minSize = NSSize(width: 780, height: 440)
        newWindow.tabbingMode = .disallowed
        newWindow.isRestorable = false
        newWindow.delegate = self
        newWindow.center()
        newWindow.makeKeyAndOrderFront(nil)

        self.window = newWindow
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow, closingWindow === self.window else { return }
        viewModel.pauseAllMedia()
        viewModel.disconnectAllDecks()
        viewModel.resetSessionState()
        captureService.deactivate()
        closingWindow.contentView = nil
        window = nil
    }
}
