import Cocoa
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let savedFramesKey = "savedDeckWindowFrames"
    /// Each open mini deck as [number, x, y, width, height].
    private static let savedMiniDecksKey = "savedMiniDeckWindows"
    static let deckWindowTag = NSUserInterfaceItemIdentifier("VJDeck.deck")
    static let miniDeckWindowTag = NSUserInterfaceItemIdentifier("VJDeck.miniDeck")
    static let deckMinWidth: CGFloat = 578
    static let deckMinHeight: CGFloat = 132
    static let deckDefaultWidth: CGFloat = 578
    static let deckDefaultHeight: CGFloat = 132

    override init() {
        super.init()
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")

        // Clear macOS saved window state — must use libraryDirectory, not applicationSupportDirectory
        if let bundleID = Bundle.main.bundleIdentifier {
            let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            if let savedState = library?.appendingPathComponent("Saved Application State/\(bundleID).savedState") {
                try? FileManager.default.removeItem(at: savedState)
            }
        }
        // Clear NSWindow Frame autosave data used by macOS/SwiftUI for position restoration
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("NSWindow Frame ") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppUpdater.shared.checkOnLaunch()

        Task(priority: .utility) {
            _ = try? await WebVideoCache.shared.enforceLimit(
                maximumBytes: WebVideoCachePolicy.currentMaximumBytes()
            )
        }

        OSCService.shared.bind(to: AppSettings.shared)
        // Effect mappings work whether or not the Effects window is open.
        _ = FXMappingEngine.shared

        NSWindow.allowsAutomaticWindowTabbing = false
        let mainMenu = makeMainMenu()
        NSApplication.shared.mainMenu = mainMenu
        // AppKit adds Writing Tools, AutoFill, Dictation and Emoji items (and their shortcuts) to the
        // Edit menu that exists when the main menu is assigned, so the hidden Edit menu goes in afterwards.
        StandardEditMenu.install(in: mainMenu)

        // Decks register one by one while they reopen; Master Layers keeps the saved places of
        // the ones still to come, then drops the layers of decks that did not come back.
        let master = MasterOutputWindowController.shared.viewModel
        master.beginInitialDeckRestore()
        restoreDecks()
        restoreMiniDecks()
        master.finishInitialDeckRestore()
        DispatchQueue.main.async {
            PlaylistWindowController.shared.restoreIfNeeded()
            MasterOutputWindowController.shared.restoreIfNeeded()
            if MasterOutputWindowController.shared.isWindowOpen {
                LayersWindowController.shared.restoreIfNeeded()
            }
            WebBrowserWindowController.shared.restoreIfNeeded()
            self.hasRestoredWindows = true
            self.importPresetFiles([])
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let presets = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == FXPresetFile.pathExtension }
        for url in urls where !presets.contains(url) {
            PlaylistViewModel.shared.handleDeepLink(url)
        }
        importPresetFiles(presets)
    }

    /// Files opened at launch arrive before `applicationDidFinishLaunching(_:)`,
    /// so they wait for the windows to be restored.
    private var hasRestoredWindows = false
    private var pendingPresetFiles: [URL] = []

    /// Preset files opened from Finder go into the Effects window's library.
    private func importPresetFiles(_ urls: [URL]) {
        pendingPresetFiles += urls
        guard hasRestoredWindows, !pendingPresetFiles.isEmpty else { return }
        let files = pendingPresetFiles
        pendingPresetFiles = []
        EffectsWindowController.shared.importPresets(files)
    }

    /// Clicking the Dock icon after every deck window was closed opens a new deck.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard (Self.deckWindows() + Self.miniDeckWindows()).allSatisfy({ !$0.isVisible && !$0.isMiniaturized }) else {
            return true
        }
        Self.openDeckWindow(frame: Self.defaultDeckFrame())
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        #if !VJDECK_TESTING
        // Cmd+Q typed into a focused web page reaches the menu from inside a CEF task (Chromium
        // forwards unhandled key events while CefDoMessageLoopWork() runs). Shutting CEF down there
        // would tear it down under its own stack, so ask again once that work has returned.
        if VJDeckCEFRuntime.isRunningMessageLoopWork() {
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return .terminateCancel
        }
        #endif
        let updater = AppUpdater.shared
        let restarting = updater.isRestartingToUpdate
        let alert = NSAlert()
        alert.messageText = restarting ? "Restart VJDeck to Update?" : "Quit VJDeck?"
        if let version = updater.readyVersion {
            alert.informativeText = restarting
                ? "Playback and live output will stop while VJDeck \(version) is installed."
                : "VJDeck \(version) will be installed after quitting."
        }
        alert.addButton(withTitle: restarting ? "Restart to Update" : "Quit")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        if !updater.installPendingUpdateOnTermination(), restarting {
            let failure = NSAlert()
            failure.messageText = "Update could not start"
            failure.informativeText = "VJDeck will stay open. You can download the update from Settings."
            failure.runModal()
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        saveDecks()
        saveMiniDecks()
        PlaylistWindowController.shared.saveState()
        MasterOutputWindowController.shared.saveState()
        LayersWindowController.shared.saveState()
        WebBrowserWindowController.shared.saveState()
        if !WaveformCache.flushPendingHotCueWrites() {
            print("[Waveform] Some hot cue edits could not be saved before termination")
        }
        PlaylistStore.flushPendingWrites()
        // Mapped values not yet published belong in the saved chains.
        FXMappingEngine.shared.flush()
        FXChainAutosave.shared.flush()
        WebBrowserWaveformService.shared.diskStore?.flushPendingCues()
        FFmpegDecoder.cleanupTempFiles()
        OSCService.shared.stop()
        #if !VJDECK_TESTING
        WebBrowserWindowController.shared.closeForTermination()
        #endif
        // After the browser window closes, so visits its tabs queued while closing are written.
        WebBrowserHistoryStore.flushSharedPendingWrites()
        #if !VJDECK_TESTING
        VJDeckCEFRuntime.shutdown()
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        visibleDeckWindows().isEmpty
    }

    // MARK: - Deck Windows

    static let maxDeckWindows = 4

    /// Every deck window is created here: launch restore, Open > New Deck, the deck toolbar and Dock reopen.
    @discardableResult
    static func openDeckWindow(frame: NSRect) -> NSWindow {
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = AppUpdater.appName
        window.identifier = deckWindowTag
        window.isReleasedWhenClosed = false
        window.delegate = WindowCloseDelegate.shared
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(window)
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = DeckWindowRootView(deck: DeckController())
        let minimum = deckMinimumSize(for: window)
        window.minSize = minimum
        // A frame from before the minimum, or the default one, grows down to it.
        var frame = frame
        frame.size.width = max(frame.width, minimum.width)
        frame.origin.y -= max(0, minimum.height - frame.height)
        frame.size.height = max(frame.height, minimum.height)
        window.setFrame(frame, display: false)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// The smallest a deck window gets: the deck's minimum under the title bar, which the deck
    /// reaches under, and taller by the hot cue row while it is unfolded.
    static func deckMinimumSize(for window: NSWindow, hotCueHeight: CGFloat = 0) -> NSSize {
        let titleBarHeight = max(0, window.frame.height - window.contentLayoutRect.height)
        return NSSize(width: deckMinWidth, height: deckMinHeight + titleBarHeight + hotCueHeight)
    }

    /// Opens another deck offset from the key (or frontmost) deck, up to `maxDeckWindows`.
    static func openNewDeck() {
        guard deckWindows().count < maxDeckWindows else { return }
        let keyDeck = NSApplication.shared.keyWindow.flatMap { $0.identifier == deckWindowTag ? $0 : nil }
        let anchor = keyDeck ?? NSApplication.shared.orderedWindows.first {
            $0.identifier == deckWindowTag && $0.isVisible
        }
        guard let anchor else {
            openDeckWindow(frame: defaultDeckFrame())
            return
        }
        let current = DeckWindowGeometry.frameForPersistence(of: anchor, minimumHeight: deckMinHeight)
        openDeckWindow(frame: current.offsetBy(dx: 30, dy: -30))
    }

    static func deckWindows() -> [NSWindow] {
        NSApplication.shared.windows.filter { $0.identifier == deckWindowTag }
    }

    /// Default deck size, centered on the main screen.
    static func defaultDeckFrame() -> NSRect {
        let size = NSSize(width: deckDefaultWidth, height: deckDefaultHeight)
        guard let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else {
            return NSRect(origin: .zero, size: size)
        }
        return NSRect(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    // MARK: - Mini Deck Windows

    /// Every mini deck window is made here: launch restore, Open > New Mini Deck, a deck's More
    /// menu and Master Layers. `number` asks for a mini deck number, as on restore. Nil when
    /// every mini deck is open.
    /// `makeKey` is off when restoring at launch, so the deck restored before stays key.
    @discardableResult
    static func openMiniDeckWindow(frame: NSRect, number: Int? = nil, makeKey: Bool = true) -> NSWindow? {
        guard let number = MiniDeckRegistry.shared.reserveNumber(preferred: number) else { return nil }
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "\(AppUpdater.appName) \(MiniDeckNumbers.title(for: number))"
        window.identifier = miniDeckWindowTag
        window.isReleasedWhenClosed = false
        window.delegate = WindowCloseDelegate.shared
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        WindowHeaderDrag.takeOverMoving(window)
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = MiniDeckWindowRootView(deck: MiniDeckController(number: number),
                                                    master: MasterOutputWindowController.shared.viewModel)
        let minimum = MiniDeckWindowRootView.minimumSize
        window.minSize = minimum
        var frame = frame
        frame.size.width = max(frame.width, minimum.width)
        frame.origin.y -= max(0, minimum.height - frame.height)
        frame.size.height = max(frame.height, minimum.height)
        window.setFrame(frame, display: false)
        // No full screen either, so it never saves a full-screen frame (#178).
        WindowChrome.hideZoomButton(window)
        if makeKey {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        return window
    }

    /// Opens another mini deck offset from the key (or frontmost) mini deck, or centered.
    static func openNewMiniDeck() {
        guard MiniDeckRegistry.shared.canOpenMore else { return }
        let keyMini = NSApplication.shared.keyWindow.flatMap { $0.identifier == miniDeckWindowTag ? $0 : nil }
        let anchor = keyMini ?? NSApplication.shared.orderedWindows.first {
            $0.identifier == miniDeckWindowTag && $0.isVisible
        }
        guard let anchor else {
            openMiniDeckWindow(frame: centeredFrame(size: MiniDeckWindowRootView.defaultSize))
            return
        }
        openMiniDeckWindow(frame: anchor.frame.offsetBy(dx: 30, dy: -30))
    }

    static func miniDeckWindows() -> [NSWindow] {
        NSApplication.shared.windows.filter { $0.identifier == miniDeckWindowTag }
    }

    private func saveMiniDecks() {
        let saved = Self.miniDeckWindows().compactMap { window -> [Double]? in
            guard let number = (window.contentView as? MiniDeckWindowRootView)?.deck.number else { return nil }
            let f = window.frame
            return [Double(number), f.origin.x, f.origin.y, f.size.width, f.size.height]
        }.sorted { $0[0] < $1[0] }
        UserDefaults.standard.set(saved, forKey: Self.savedMiniDecksKey)
    }

    private func restoreMiniDecks() {
        let saved = UserDefaults.standard.array(forKey: Self.savedMiniDecksKey) as? [[Double]] ?? []
        for (i, entry) in saved.prefix(MiniDeckNumbers.count).enumerated() where entry.count >= 5 {
            var rect = NSRect(x: entry[1], y: entry[2], width: entry[3], height: entry[4])
            if !isOnScreen(rect) {
                rect.origin = NSPoint(x: 140 + CGFloat(i) * 30, y: 140)
            }
            Self.openMiniDeckWindow(frame: rect, number: Int(entry[0]), makeKey: false)
        }
    }

    /// A frame of `size` centered on the main screen.
    static func centeredFrame(size: NSSize) -> NSRect {
        guard let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else {
            return NSRect(origin: .zero, size: size)
        }
        return NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    // MARK: - Deck State Save/Restore

    private func saveDecks() {
        // Don't filter by isVisible — windows may already be hiding during termination
        let frames = Self.deckWindows().map { w -> [Double] in
            let f = DeckWindowGeometry.frameForPersistence(of: w, minimumHeight: Self.deckMinHeight)
            return [f.origin.x, f.origin.y, f.size.width, f.size.height]
        }
        UserDefaults.standard.set(frames, forKey: Self.savedFramesKey)
    }

    private func restoreDecks() {
        var saved = UserDefaults.standard.array(forKey: Self.savedFramesKey) as? [[Double]] ?? []

        // The playlist window frame is persisted separately; strip it from the
        // deck list so it can't resurrect as a phantom deck.
        if let playlistFrame = UserDefaults.standard.array(forKey: PlaylistWindowController.stateKey) as? [Double],
           playlistFrame.count == 4 {
            saved.removeAll { f in
                f.count == 4
                    && abs(f[0] - playlistFrame[0]) < 1
                    && abs(f[1] - playlistFrame[1]) < 1
                    && abs(f[2] - playlistFrame[2]) < 1
                    && abs(f[3] - playlistFrame[3]) < 1
            }
        }

        let frames = saved.compactMap(rectFrom).prefix(Self.maxDeckWindows)
        guard !frames.isEmpty else {
            Self.openDeckWindow(frame: Self.defaultDeckFrame())
            return
        }
        for (i, frame) in frames.enumerated() {
            var rect = frame
            if !isOnScreen(rect) {
                rect.origin = NSPoint(x: 100 + CGFloat(i) * 30, y: 100)
            }
            Self.openDeckWindow(frame: rect)
        }
    }

    // MARK: - Helpers

    private func visibleDeckWindows() -> [NSWindow] {
        Self.deckWindows().filter(\.isVisible)
    }

    private func rectFrom(_ f: [Double]) -> NSRect? {
        guard f.count >= 4 else { return nil }
        return NSRect(x: f[0], y: f[1], width: f[2], height: f[3])
    }

    private func isOnScreen(_ frame: NSRect) -> Bool {
        NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
    }

    // MARK: - Main Menu

    private func makeMainMenu() -> NSMenu {
        let appName = AppUpdater.appName
        let mainMenu = NSMenu(title: "Main")

        let appMenu = NSMenu(title: appName)
        appMenu.addItem(
            withTitle: "About \(appName)",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem("Settings…", action: #selector(openSettings), key: ","))
        appMenu.addItem(.separator())
        let servicesMenu = NSMenu(title: "Services")
        NSApplication.shared.servicesMenu = servicesMenu
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Hide \(appName)",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        appMenu.addItem(
            withTitle: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        ).keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: "Show All",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit \(appName)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        let appItem = NSMenuItem(title: appName, action: nil, keyEquivalent: "")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let openMenu = NSMenu(title: "Open")
        openMenu.addItem(menuItem("New Deck", action: #selector(openNewDeck), key: "n"))
        openMenu.addItem(menuItem("New Mini Deck", action: #selector(openNewMiniDeck), key: "N"))
        openMenu.addItem(menuItem("Playlist", action: #selector(openPlaylist), key: "p"))
        openMenu.addItem(menuItem("Effects", action: #selector(openEffects), key: "e"))
        openMenu.addItem(menuItem("Master Output", action: #selector(openMasterOutput), key: "m"))
        openMenu.addItem(menuItem("Master Layers", action: #selector(openMasterLayers), key: "l"))
        openMenu.addItem(menuItem("Web Browser", action: #selector(openWebBrowser), key: "b"))
        let openItem = NSMenuItem(title: "Open", action: nil, keyEquivalent: "")
        openItem.submenu = openMenu
        mainMenu.addItem(openItem)

        let supportMenu = NSMenu(title: "Support")
        supportMenu.addItem(menuItem("Bug Report...", action: #selector(openBugReport), key: ""))
        let supportItem = NSMenuItem(title: "Support", action: nil, keyEquivalent: "")
        supportItem.submenu = supportMenu
        mainMenu.addItem(supportItem)

        return mainMenu
    }

    private func menuItem(_ title: String, action: Selector, key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.showWindow()
    }

    @objc private func openPlaylist() {
        PlaylistWindowController.shared.showWindow()
    }

    @objc private func openEffects() {
        let deck = (NSApp.keyWindow?.contentView as? DeckWindowRootView)?.deck
        EffectsWindowController.shared.show(for: deck?.player.syphonInstanceNumber)
    }

    @objc private func openMasterOutput() {
        MasterOutputWindowController.shared.showWindow()
    }

    @objc private func openMasterLayers() {
        MasterOutputWindowController.shared.showWindow()
        LayersWindowController.shared.showWindow()
    }

    @objc private func openWebBrowser() {
        WebBrowserWindowController.shared.showWindow()
    }

    @objc private func openNewDeck() {
        Self.openNewDeck()
    }

    @objc private func openNewMiniDeck() {
        Self.openNewMiniDeck()
    }

    @objc private func openBugReport() {
        if let url = URL(string: "https://github.com/vjdeck/app/issues") {
            NSWorkspace.shared.open(url)
        }
    }
}

@MainActor
extension EffectsWindowController {
    static let shared = EffectsWindowController(engine: .shared)
}

@MainActor
extension LayersWindowController {
    static let shared = LayersWindowController(
        viewModel: MasterOutputWindowController.shared.viewModel,
        maxDecks: AppDelegate.maxDeckWindows,
        onNewDeck: { AppDelegate.openNewDeck() },
        onNewMiniDeck: { AppDelegate.openNewMiniDeck() }
    )
}

@MainActor
extension FXMappingEngine {
    /// Follows the app's decks from launch, so effect mappings work before the
    /// Effects window first opens. Restores Master's saved chain before its
    /// first frame, and each deck's when its player registers.
    static let shared: FXMappingEngine = {
        let engine = FXMappingEngine(
            master: MasterOutputWindowController.shared.viewModel,
            presets: .shared,
            autosave: .shared
        )
        engine.deckSubscription = PlaylistViewModel.shared.$activeDecks.sink { [weak engine] decks in
            engine?.updateDecks(decks)
        }
        return engine
    }()
}
