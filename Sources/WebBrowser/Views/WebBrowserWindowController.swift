import AppKit
import SwiftUI

/// Manages the dedicated Web Browser window, direct GPU IOSurface extraction
/// lifecycle, and window frame persistence across app launches.
@MainActor
final class WebBrowserWindowController: NSObject, NSWindowDelegate, RestorableWindowController {
    static let shared = WebBrowserWindowController()

    nonisolated static let windowTitle = "Web Browser"
    nonisolated static let stateKey = "webBrowserWindowState"

    private var window: NSWindow? {
        // Its controls are there, or no longer.
        didSet { midiController.midi.valueChanges.send() }
    }
    private lazy var stateRecorder = WindowStateRecorder(
        matching: { [weak self] in $0 === self?.window },
        save: { [weak self] in self?.saveWindowState() }
    )
    let viewModel: WebBrowserViewModel
    /// The playback bar's MIDI, OSC and keyboard mappings (`MIDIMappingStore.browser`).
    let midiController: WebBrowserMIDIController
    private let captureService = WebBrowserCaptureService.shared

    override init() {
        let viewModel = WebBrowserViewModel(restoresSession: true, historyRecorder: WebBrowserSharedHistoryRecording())
        self.viewModel = viewModel
        midiController = WebBrowserMIDIController(
            viewModel: viewModel,
            midi: MIDIViewModel(deck: MIDIMappingStore.browserDeck)
        )
        super.init()
        // A closed window's tabs have no page to control (a minimized one still plays).
        // An effect's page has no player to control either.
        midiController.isEnabled = { [weak self] in self.map { $0.window != nil && $0.viewModel.selectedTab.livePage == nil } ?? false }
        viewModel.onLastTabClosed = { [weak self] in self?.window?.close() }
        // Keys typed into a page's text field reach the page, not Deck or Browser mappings.
        MIDIViewModel.isTextEntryInWebPage = { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return false }
            let tab = self.viewModel.selectedTab
            return tab.livePage?.isTyping ?? tab.isEditingText
        }
        installMouseNavigationMonitor()
        installDeferredPageLoadMonitor()
    }

    /// Where a left click that may load a deferred page went down (window coordinates).
    private var deferredLoadClickStart: NSPoint?

    /// A window restored at launch loads its page on the first use: a left click (released without
    /// dragging, so moving the window does not count), a right or middle click, or a key press. The
    /// close, minimize and zoom buttons do not count, so dismissing the window never starts Chromium.
    /// Events still reach their targets.
    private func installDeferredPageLoadMonitor() {
        NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self, self.viewModel.isPageLoadDeferred,
                  let window = self.window, event.window === window else { return event }
            switch event.type {
            case .leftMouseDown:
                self.deferredLoadClickStart = Self.hitsWindowButton(event, in: window) ? nil : event.locationInWindow
            case .leftMouseUp:
                guard let start = self.deferredLoadClickStart else { break }
                self.deferredLoadClickStart = nil
                let end = event.locationInWindow
                if hypot(end.x - start.x, end.y - start.y) <= 4 {
                    self.viewModel.startDeferredPageLoad()
                }
            default:
                if !Self.hitsWindowButton(event, in: window) {
                    self.viewModel.startDeferredPageLoad()
                }
            }
            return event
        }
    }

    private static func hitsWindowButton(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.type != .keyDown else { return false }
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(type), !button.isHidden,
                  let superview = button.superview else { continue }
            if button.frame.contains(superview.convert(event.locationInWindow, from: nil)) {
                return true
            }
        }
        return false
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
                // This monitor consumes the event, so the deferred-load monitor never sees it.
                self.viewModel.startDeferredPageLoad()
                self.viewModel.commands.send(command)
                return nil
            }
        }
    }

    var isWindowVisible: Bool {
        window?.isVisible == true
    }

    /// Restored at launch, the window opens with its page unloaded (`deferringPageLoad`).
    func restoreWindow(at frame: NSRect?) {
        // A frame saved before the minimum size grew must not come back narrower than it.
        let minimum = WebBrowserView.minimumSize
        showWindow(deferringPageLoad: true, frame: frame.map {
            NSRect(origin: $0.origin,
                   size: NSSize(width: max($0.width, minimum.width), height: max($0.height, minimum.height)))
        })
    }

    var openWindow: NSWindow? { window.flatMap { $0.isVisible || $0.isMiniaturized ? $0 : nil } }

    func saveState() {
        // An Intel build never opens the window: keep the tabs an Apple silicon build saved.
        guard WebBrowserFeature.isEnabled else { return }
        // Tabs come back only with the window: closing it resets the browser to one tab.
        if isWindowShown {
            viewModel.saveSession()
        } else {
            WebBrowserViewModel.clearSavedSession()
        }
        saveWindowState()
    }

    /// Whether the window is open, and where: saved at quit and whenever it changes (`stateRecorder`).
    /// Its tabs are saved at quit only.
    private func saveWindowState() {
        guard isWindowShown, let w = window else {
            UserDefaults.standard.removeObject(forKey: Self.stateKey)
            return
        }
        SavedWindowFrame.store(w.frame, forKey: Self.stateKey)
    }

    private var isWindowShown: Bool { window.map { $0.isVisible || $0.isMiniaturized } ?? false }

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

    /// The open tabs' titles and addresses, none while the window is closed.
    var openTabs: [(title: String, address: String)] {
        guard isWindowOpen else { return [] }
        return viewModel.tabs.compactMap { tab in
            guard tab.livePage == nil, let url = tab.currentURL, ["http", "https", "file"].contains(url.scheme?.lowercased()) else { return nil }
            return (tab.title, url.absoluteString)
        }
    }

    /// `deferringPageLoad` (launch restore only) opens the window behind the key window with its page
    /// unloaded until the window is first used. Every other call is a request to use the browser and
    /// loads the page. `frame` (launch restore only) places the window; otherwise a new one is centered.
    func showWindow(deferringPageLoad: Bool = false, frame: NSRect? = nil) {
        guard WebBrowserFeature.isEnabled else { return }
        // Any live window is reused (a minimized one reports !isVisible); building a second one would
        // create a second Chromium browser for every tab.
        if let window {
            viewModel.startDeferredPageLoad()
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            return
        }

        if deferringPageLoad {
            viewModel.deferPageLoad()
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
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(newWindow)
        // An empty unified compact toolbar makes the titlebar 40 pt and centers the traffic lights in
        // it, which gives the toolbar row the same 8 pt inset as the tab strip.
        newWindow.toolbar = NSToolbar(identifier: "WebBrowserToolbar")
        newWindow.toolbarStyle = .unifiedCompact
        WindowChrome.hideZoomButton(newWindow)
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
        if let frame {
            newWindow.setFrame(frame, display: false)
        } else {
            newWindow.center()
        }
        if deferringPageLoad {
            // Keys keep going to the Deck window that launch made key.
            newWindow.orderFront(nil)
        } else {
            newWindow.makeKeyAndOrderFront(nil)
        }

        self.window = newWindow
        stateRecorder.setNeedsSave()
    }

    /// Opens an effect's page in a tab, to be used.
    func show(_ page: FXLivePage) {
        guard WebBrowserFeature.isEnabled else { return }
        viewModel.openLivePage(page)
        showWindow()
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
        // Closed now, so a crash before the next clean quit must not bring these tabs back.
        UserDefaults.standard.removeObject(forKey: Self.stateKey)
        WebBrowserViewModel.clearSavedSession()
        captureService.deactivate()
        closingWindow.contentView = nil
        window = nil
    }
}
