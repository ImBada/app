import Cocoa
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let savedFramesKey = "savedDeckWindowFrames"
    static let deckWindowTag = NSUserInterfaceItemIdentifier("VJDeck.deck")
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
        // The beat clock follows the decks, the cues run, and the mappings of these and the
        // timecode work, with their windows closed too.
        if Ver2Features.isEnabled {
            _ = BeatClockModel.shared
            _ = TimecodeModel.shared
            _ = CueListModel.shared
        }

        NSWindow.allowsAutomaticWindowTabbing = false
        let mainMenu = makeMainMenu()
        NSApplication.shared.mainMenu = mainMenu
        // AppKit adds Writing Tools, AutoFill, Dictation and Emoji items (and their shortcuts) to the
        // Edit menu that exists when the main menu is assigned, so the hidden Edit menu goes in afterwards.
        StandardEditMenu.install(in: mainMenu)

        restoreWindows()
        hasRestoredWindows = true
        importPresetFiles([])
    }

    /// Reopens the windows that were open at the last quit, all in this main-queue turn so they
    /// appear together, each at its saved frame.
    private func restoreWindows() {
        // Decks register one by one while they reopen; Master Layers keeps the saved places of
        // the ones still to come, then drops the layers of decks that did not come back.
        let master = MasterOutputWindowController.shared.viewModel
        master.beginInitialDeckRestore()
        restoreDecks()
        MiniDeckWindows.restore()
        master.finishInitialDeckRestore()
        PlaylistWindowController.shared.restoreIfNeeded()
        MasterOutputWindowController.shared.restoreIfNeeded()
        // Layers controls Master Output only, so it comes back only with it.
        if MasterOutputWindowController.shared.isWindowOpen {
            LayersWindowController.shared.restoreIfNeeded()
        }
        // Built only when it comes back: a launch without it skips building the window.
        if SavedWindowFrame.load(forKey: EffectsWindowController.stateKey) != nil {
            EffectsWindowController.shared.restoreIfNeeded()
        }
        WebBrowserWindowController.shared.restoreIfNeeded()
        if Ver2Features.isEnabled {
            BeatClockWindowController.shared.restoreIfNeeded()
            TimecodeWindowController.shared.restoreIfNeeded()
            CueListWindowController.shared.restoreIfNeeded()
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
        guard (Self.deckWindows() + MiniDeckWindows.all()).allSatisfy({ !$0.isVisible && !$0.isMiniaturized }) else {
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
        AppTermination.begin()
        Self.saveDecks(atQuit: true)
        MiniDeckWindows.save()
        PlaylistWindowController.shared.saveState()
        MasterOutputWindowController.shared.saveState()
        LayersWindowController.shared.saveState()
        WebBrowserWindowController.shared.saveState()
        EffectsWindowController.loaded?.saveState()
        BeatClockWindowController.loaded?.saveState()
        TimecodeWindowController.loaded?.saveState()
        CueListWindowController.loaded?.saveState()
        if !WaveformCache.flushPendingHotCueWrites() {
            print("[Waveform] Some hot cue edits could not be saved before termination")
        }
        PlaylistStore.flushPendingWrites()
        // Hold buttons still down give back the state from before their press, and mapped
        // values not yet published belong in the saved chains.
        FXMappingEngine.shared.midi.cancelMapping()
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
        // Loading a layout closes every deck before it opens the layout's.
        !WindowLayouts.isApplying && visibleDeckWindows().isEmpty
    }

    // MARK: - Deck Windows

    static let maxDeckWindows = 4

    /// Every deck window is created here: launch restore, Open > New Deck, the deck toolbar, Dock
    /// reopen and layout presets. `number` asks for a deck number, as a layout preset does; without
    /// it, or when it is taken, the deck takes the lowest free one.
    @discardableResult
    static func openDeckWindow(frame: NSRect, number: Int? = nil) -> NSWindow {
        let window = makeDeckStyleWindow(frame: frame, identifier: deckWindowTag, title: AppUpdater.appName)
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentView = DeckWindowRootView(deck: DeckController(player: number.map { PlayerViewModel(deckNumber: $0) }))
        setFrame(frame, of: window, minimum: deckMinimumSize(for: window))
        window.makeKeyAndOrderFront(nil)
        deckStateRecorder.setNeedsSave()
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
        guard let anchor = frontWindow(deckWindowTag) else {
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
        centeredFrame(size: NSSize(width: deckDefaultWidth, height: deckDefaultHeight))
    }

    // MARK: - Deck-Style Windows

    /// The window decks and mini decks share: dark, its content reaching under a transparent
    /// title bar whose close and minimize buttons are hidden (the content has its own close),
    /// moved by its header, with no tabs and no system restoration. The caller sets its content
    /// and its frame.
    static func makeDeckStyleWindow(frame: NSRect, identifier: NSUserInterfaceItemIdentifier,
                                    title: String) -> NSWindow {
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.identifier = identifier
        window.isReleasedWhenClosed = false
        window.delegate = WindowCloseDelegate.shared
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(window)
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.appearance = NSAppearance(named: .darkAqua)
        return window
    }

    /// Gives `window` its minimum size and `frame`; a frame smaller than the minimum (saved from
    /// before it, or a default) grows down to it.
    static func setFrame(_ frame: NSRect, of window: NSWindow, minimum: NSSize) {
        window.minSize = minimum
        var frame = frame
        frame.size.width = max(frame.width, minimum.width)
        frame.origin.y -= max(0, minimum.height - frame.height)
        frame.size.height = max(frame.height, minimum.height)
        window.setFrame(frame, display: false)
    }

    /// The key window with `identifier`, else the frontmost visible one: where a new one opens beside.
    static func frontWindow(_ identifier: NSUserInterfaceItemIdentifier) -> NSWindow? {
        if let key = NSApplication.shared.keyWindow, key.identifier == identifier { return key }
        return NSApplication.shared.orderedWindows.first { $0.identifier == identifier && $0.isVisible }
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

    /// Saves the deck windows at quit and whenever one opens, closes or moves (see `WindowStateRecorder`).
    private static let deckStateRecorder = WindowStateRecorder(
        matching: { $0.identifier == deckWindowTag },
        save: { saveDecks(atQuit: false) }
    )

    private static func saveDecks(atQuit: Bool) {
        // At quit, don't filter by isVisible: windows may already be hiding during termination.
        // Otherwise a closed deck window can still be listed until it is released, without its
        // deck (`WindowCloseDelegate`).
        let windows = deckWindows().filter { atQuit || $0.contentView != nil }
        let frames = windows.map { w -> [Double] in
            SavedWindowFrame.encode(DeckWindowGeometry.frameForPersistence(of: w, minimumHeight: Self.deckMinHeight))
        }
        UserDefaults.standard.set(frames, forKey: Self.savedFramesKey)
    }

    private func restoreDecks() {
        // Only windows tagged as decks are saved (`deckWindows()`), so a deck with the same
        // frame as Playlist (both filled on one screen) is a deck.
        let saved = UserDefaults.standard.array(forKey: Self.savedFramesKey) as? [[Double]] ?? []
        let frames = saved.compactMap { SavedWindowFrame.decode($0) }
        guard !frames.isEmpty else {
            Self.openDeckWindow(frame: Self.defaultDeckFrame())
            return
        }
        Self.openDecks(frames.map { WindowLayout.Deck(number: nil, frame: $0) })
    }

    /// Opens a deck at each frame, up to `maxDeckWindows`, under its number when it has one; a
    /// frame on a display that is gone becomes a cascade from the bottom left.
    static func openDecks(_ decks: [WindowLayout.Deck]) {
        for (i, deck) in decks.prefix(maxDeckWindows).enumerated() {
            var rect = deck.frame
            if !SavedWindowFrame.isOnScreen(rect) {
                rect.origin = NSPoint(x: 100 + CGFloat(i) * 30, y: 100)
            }
            openDeckWindow(frame: rect, number: deck.number)
        }
    }

    /// The open decks by number, with their frames as saved for launch.
    static func openDecks() -> [WindowLayout.Deck] {
        deckWindows()
            .compactMap { window -> WindowLayout.Deck? in
                guard let root = window.contentView as? DeckWindowRootView else { return nil }
                return WindowLayout.Deck(
                    number: root.deck.player.syphonInstanceNumber,
                    frame: DeckWindowGeometry.frameForPersistence(of: window, minimumHeight: deckMinHeight)
                )
            }
            .sorted { ($0.number ?? 0) < ($1.number ?? 0) }
    }

    /// Closes every deck window. Each deck stops and gives its number back as it closes.
    static func closeAllDecks() {
        for window in deckWindows() where window.contentView != nil {
            window.close()
        }
    }

    // MARK: - Helpers

    private func visibleDeckWindows() -> [NSWindow] {
        Self.deckWindows().filter(\.isVisible)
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
        if Ver2Features.isEnabled {
            openMenu.addItem(menuItem("New Mini Deck", action: #selector(openNewMiniDeck), key: "N"))
        }
        openMenu.addItem(menuItem("Playlist", action: #selector(openPlaylist), key: "p"))
        if Ver2Features.isEnabled {
            openMenu.addItem(menuItem("Effects", action: #selector(openEffects), key: "e"))
        }
        openMenu.addItem(menuItem("Master Output", action: #selector(openMasterOutput), key: "m"))
        if Ver2Features.isEnabled {
            openMenu.addItem(menuItem("Master Layers", action: #selector(openMasterLayers), key: "l"))
        }
        if WebBrowserFeature.isEnabled {
            openMenu.addItem(menuItem("Web Browser", action: #selector(openWebBrowser), key: "b"))
        }
        if Ver2Features.isEnabled {
            openMenu.addItem(menuItem("BPM Clock", action: #selector(openBPMClock), key: ""))
            openMenu.addItem(menuItem("Timecode", action: #selector(openTimecode), key: ""))
            openMenu.addItem(menuItem("Cue List", action: #selector(openCueList), key: ""))
        }
        let openItem = NSMenuItem(title: "Open", action: nil, keyEquivalent: "")
        openItem.submenu = openMenu
        mainMenu.addItem(openItem)

        let layoutItem = NSMenuItem(title: "Layout", action: nil, keyEquivalent: "")
        layoutItem.submenu = layoutMenu.menu
        mainMenu.addItem(layoutItem)

        let supportMenu = NSMenu(title: "Support")
        supportMenu.addItem(menuItem("Bug Report...", action: #selector(openBugReport), key: ""))
        let supportItem = NSMenuItem(title: "Support", action: nil, keyEquivalent: "")
        supportItem.submenu = supportMenu
        mainMenu.addItem(supportItem)

        return mainMenu
    }

    private lazy var layoutMenu = LayoutMenuController()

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
        let content = NSApp.keyWindow?.contentView
        let deck = (content as? DeckWindowRootView)?.deck.player.syphonInstanceNumber
            ?? (content as? MiniDeckWindowRootView)?.deck.number
        EffectsWindowController.shared.show(for: deck)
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

    @objc private func openBPMClock() {
        BeatClockWindowController.shared.showWindow()
    }

    @objc private func openTimecode() {
        TimecodeWindowController.shared.showWindow()
    }

    @objc private func openCueList() {
        CueListWindowController.shared.showWindow()
    }

    @objc private func openNewDeck() {
        Self.openNewDeck()
    }

    @objc private func openNewMiniDeck() {
        MiniDeckWindows.openNew()
    }

    @objc private func openBugReport() {
        if let url = URL(string: "https://github.com/vjdeck/app/issues") {
            NSWorkspace.shared.open(url)
        }
    }
}

@MainActor
extension EffectsWindowController {
    private static var instance: EffectsWindowController?

    /// Built on first use.
    static var shared: EffectsWindowController {
        if let instance { return instance }
        let controller = EffectsWindowController(engine: .shared)
        instance = controller
        return controller
    }

    /// Nil until first used. Its window was then never open, so there is nothing to save.
    static var loaded: EffectsWindowController? { instance }
}

@MainActor
extension BeatClockModel {
    static let shared = BeatClockModel(
        master: MasterOutputWindowController.shared.viewModel,
        decks: PlaylistViewModel.shared.$activeDecks.eraseToAnyPublisher(),
        midi: MIDIViewModel(deck: MIDIMappingStore.clockDeck)
    )
}

@MainActor
extension BeatClockWindowController {
    private static var instance: BeatClockWindowController?

    /// Built on first use.
    static var shared: BeatClockWindowController {
        if let instance { return instance }
        let controller = BeatClockWindowController(model: .shared, showDisplayTiming: {
            SettingsWindowController.shared.showWindow(section: .output)
        })
        instance = controller
        return controller
    }

    /// Nil until first used. Its window was then never open, so there is nothing to save.
    static var loaded: BeatClockWindowController? { instance }
}

@MainActor
extension TimecodeModel {
    static let shared = TimecodeModel(midi: MIDIViewModel(deck: MIDIMappingStore.timecodeDeck))
}

@MainActor
extension TimecodeWindowController {
    private static var instance: TimecodeWindowController?

    /// Built on first use.
    static var shared: TimecodeWindowController {
        if let instance { return instance }
        let controller = TimecodeWindowController(model: .shared)
        instance = controller
        return controller
    }

    /// Nil until first used. Its window was then never open, so there is nothing to save.
    static var loaded: TimecodeWindowController? { instance }
}

@MainActor
extension CueListModel {
    /// Runs the cues from launch, with the window closed too.
    static let shared = CueListModel(
        library: CueListLibrary(newListSource: TimecodeModel.shared.source),
        timecode: .shared,
        stage: CueStage(master: MasterOutputWindowController.shared.viewModel, effects: .shared),
        midi: MIDIViewModel(deck: MIDIMappingStore.cueListDeck)
    )
}

@MainActor
extension CueListWindowController {
    private static var instance: CueListWindowController?

    /// Built on first use.
    static var shared: CueListWindowController {
        if let instance { return instance }
        let controller = CueListWindowController(model: .shared, presets: .shared)
        instance = controller
        return controller
    }

    /// Nil until first used. Its window was then never open, so there is nothing to save.
    static var loaded: CueListWindowController? { instance }
}

@MainActor
extension LayersWindowController {
    static let shared = LayersWindowController(
        viewModel: MasterOutputWindowController.shared.viewModel,
        maxDecks: AppDelegate.maxDeckWindows,
        onNewDeck: { AppDelegate.openNewDeck() },
        onNewMiniDeck: { MiniDeckWindows.openNew() }
    )
}

@MainActor
extension FXMappingEngine {
    /// Follows the app's decks and mini decks from launch, so effect mappings
    /// work before the Effects window first opens. Restores Master's saved
    /// chain before its first frame, and each deck's when its player registers.
    static let shared: FXMappingEngine = {
        let engine = FXMappingEngine(
            master: MasterOutputWindowController.shared.viewModel,
            presets: .shared,
            autosave: .shared,
            // Without the ver2 buttons nothing says it is on, nor turns it off.
            microphone: Ver2Features.isEnabled ? FXMicrophone() : nil
        )
        engine.deckSubscription = MiniDeckRegistry.decksAndMiniDecks().sink { [weak engine] decks in
            engine?.updateDecks(decks)
        }
        return engine
    }()
}
