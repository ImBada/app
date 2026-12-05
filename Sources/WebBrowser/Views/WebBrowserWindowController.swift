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
    let viewModel: WebBrowserViewModel
    /// The playback bar's MIDI, OSC and keyboard mappings (`MIDIMappingStore.browser`).
    let midiController: WebBrowserMIDIController
    private let captureService = WebBrowserCaptureService.shared

    override init() {
        let viewModel = WebBrowserViewModel()
        self.viewModel = viewModel
        midiController = WebBrowserMIDIController(
            viewModel: viewModel,
            midi: MIDIViewModel(deck: MIDIMappingStore.browserDeck)
        )
        super.init()
        // A closed window's tabs have no page to control (a minimized one still plays).
        midiController.isEnabled = { [weak self] in self?.window != nil }
        // Keys typed into a page's text field reach the page, not Deck or Browser mappings.
        MIDIViewModel.isTextEntryInWebPage = { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return false }
            return self.viewModel.selectedTab.isEditingText
        }
        installMouseNavigationMonitor()
    }

    /// Mouse side buttons and back/forward swipe events (sent by some mice and their drivers) go
    /// back/forward anywhere in the browser window, page included. They are consumed so the page
    /// never sees them; a button navigates on release.
    private func installMouseNavigationMonitor() {
        NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp, .swipe]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            // `buttonNumber` is only valid for mouse events, and `deltaX` only matters for swipes.
            let isButton = event.type != .swipe
            switch WebBrowserShortcut.mouseNavigationAction(
                type: event.type,
                buttonNumber: isButton ? event.buttonNumber : 0,
                deltaX: isButton ? 0 : event.deltaX
            ) {
            case .pass:
                return event
            case .consume:
                return nil
            case .navigate(let command):
                self.viewModel.commands.send(command)
                return nil
            }
        }
    }

    var isWindowVisible: Bool {
        window?.isVisible == true
    }

    func restoreIfNeeded() {
        guard let saved = UserDefaults.standard.array(forKey: Self.stateKey) as? [Double],
              saved.count == 4 else { return }
        showWindow()
        // A frame saved before the minimum size grew must not come back narrower than it.
        let minimum = WebBrowserView.minimumSize
        let rect = NSRect(
            x: saved[0], y: saved[1],
            width: max(saved[2], minimum.width), height: max(saved[3], minimum.height)
        )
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
        midiController.midi.cancelMapping()
        midiController.releaseHeldInputs()
        viewModel.pauseAllMedia()
        viewModel.disconnectAllDecks()
        captureService.deactivate()
        w.contentView = nil
        w.orderOut(nil)
        window = nil
    }

    var isWindowOpen: Bool { window != nil }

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
            midi: midiController.midi,
            onCloseWindow: { [weak self] in
                self?.window?.performClose(nil)
            }
        )

        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // The toolbar row fills the titlebar beside the traffic lights. The title stays set (hidden)
        // because the deck-window filter and the Window menu identify the window by it.
        newWindow.title = Self.windowTitle
        newWindow.titleVisibility = .hidden
        newWindow.titlebarAppearsTransparent = true
        newWindow.titlebarSeparatorStyle = .none
        // An empty unified compact toolbar makes the titlebar 40 pt and centers the traffic lights in
        // it, which gives the toolbar row the same 8 pt inset as the tab strip.
        newWindow.toolbar = NSToolbar(identifier: "WebBrowserToolbar")
        newWindow.toolbarStyle = .unifiedCompact
        newWindow.backgroundColor = WebBrowserChromePalette.backgroundNSColor
        let hostingView = NSHostingView(rootView: contentView)
        // Only the minimum size: an intrinsic size would pull the window to the content's ideal size.
        hostingView.sizingOptions = [.minSize]
        newWindow.contentView = hostingView
        newWindow.isReleasedWhenClosed = false
        newWindow.minSize = WebBrowserView.minimumSize
        newWindow.tabbingMode = .disallowed
        newWindow.isRestorable = false
        newWindow.delegate = self
        newWindow.center()
        newWindow.makeKeyAndOrderFront(nil)

        self.window = newWindow
    }

    // MARK: - NSWindowDelegate

    /// Hide the (empty) toolbar with the menu bar in full screen, so the content starts at the top.
    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        proposedOptions.union([.autoHideMenuBar, .autoHideToolbar])
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow, closingWindow === self.window else { return }
        midiController.midi.cancelMapping()
        midiController.releaseHeldInputs()
        viewModel.pauseAllMedia()
        viewModel.disconnectAllDecks()
        viewModel.resetSessionState()
        captureService.deactivate()
        closingWindow.contentView = nil
        window = nil
    }
}
