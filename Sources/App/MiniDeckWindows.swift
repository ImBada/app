import AppKit

/// Mini deck windows: making one, opening another beside the front one, and saving and
/// restoring the open ones across launches. They share the deck windows' look
/// (`AppDelegate.makeDeckStyleWindow`) and their own numbers from `MiniDeckRegistry`.
@MainActor
enum MiniDeckWindows {
    static let tag = NSUserInterfaceItemIdentifier("VJDeck.miniDeck")
    /// Each open mini deck as [number, x, y, width, height].
    private static let savedKey = "savedMiniDeckWindows"
    /// Saves the open mini decks at quit and whenever one opens, closes or moves (see `WindowStateRecorder`).
    private static let stateRecorder = WindowStateRecorder(matching: { $0.identifier == tag }, save: { save() })

    /// Every mini deck window is made here: launch restore, Open > New Mini Deck, a deck's More
    /// menu and Master Layers. `number` asks for a mini deck number, as on restore. Nil when
    /// every mini deck is open.
    /// `makeKey` is off when restoring at launch, so the deck restored before stays key.
    @discardableResult
    static func open(frame: NSRect, number: Int? = nil, makeKey: Bool = true) -> NSWindow? {
        guard let number = MiniDeckRegistry.shared.reserveNumber(preferred: number) else { return nil }
        let window = AppDelegate.makeDeckStyleWindow(
            frame: frame, identifier: tag, title: "\(AppUpdater.appName) \(MiniDeckNumbers.title(for: number))"
        )
        let root = MiniDeckWindowRootView(deck: MiniDeckController(number: number),
                                          master: MasterOutputWindowController.shared.viewModel)
        root.showEffects = { EffectsWindowController.shared.show(for: $0) }
        window.contentView = root
        AppDelegate.setFrame(frame, of: window, minimum: MiniDeckWindowRootView.minimumSize)
        // No full screen either, so it never saves a full-screen frame (#178).
        WindowChrome.hideZoomButton(window)
        if makeKey {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        stateRecorder.setNeedsSave()
        return window
    }

    /// Opens another mini deck offset from the key (or frontmost) mini deck, or centered.
    static func openNew() {
        guard MiniDeckRegistry.shared.canOpenMore else { return }
        guard let anchor = AppDelegate.frontWindow(tag) else {
            open(frame: AppDelegate.centeredFrame(size: MiniDeckWindowRootView.defaultSize))
            return
        }
        open(frame: anchor.frame.offsetBy(dx: 30, dy: -30))
    }

    /// The content of the open mini deck with `number`.
    static func root(_ number: Int) -> MiniDeckWindowRootView? {
        all().lazy.compactMap { $0.contentView as? MiniDeckWindowRootView }.first { $0.deck.number == number }
    }

    /// Brings that mini deck's window to the front, or opens it.
    static func show(_ number: Int) {
        if let window = root(number)?.window {
            window.makeKeyAndOrderFront(nil)
        } else {
            let frame = AppDelegate.centeredFrame(size: MiniDeckWindowRootView.defaultSize)
            open(frame: SavedWindowFrame.cascaded(frame, past: all().map(\.frame)), number: number)
        }
    }

    static func all() -> [NSWindow] {
        NSApplication.shared.windows.filter { $0.identifier == tag }
    }

    /// The open mini decks by number. A closed mini deck window, listed until it is released, has
    /// no deck (`WindowCloseDelegate`).
    static func openMiniDecks() -> [WindowLayout.Deck] {
        all().compactMap { window -> WindowLayout.Deck? in
            guard let number = (window.contentView as? MiniDeckWindowRootView)?.deck.number else { return nil }
            return WindowLayout.Deck(number: number, frame: window.frame)
        }.sorted { ($0.number ?? 0) < ($1.number ?? 0) }
    }

    static func save() {
        let saved = openMiniDecks().map { [Double($0.number ?? 0)] + SavedWindowFrame.encode($0.frame) }
        UserDefaults.standard.set(saved, forKey: savedKey)
    }

    static func restore() {
        let saved = UserDefaults.standard.array(forKey: savedKey) as? [[Double]] ?? []
        open(saved.compactMap { entry in
            guard entry.count >= 5, let frame = SavedWindowFrame.decode(entry.dropFirst()) else { return nil }
            return WindowLayout.Deck(number: Int(entry[0]), frame: frame)
        }, makeKey: false)
    }

    /// Opens each mini deck under its number; a frame on a display that is gone becomes a
    /// cascade from the bottom left.
    static func open(_ miniDecks: [WindowLayout.Deck], makeKey: Bool) {
        for (i, miniDeck) in miniDecks.prefix(MiniDeckNumbers.count).enumerated() {
            var rect = miniDeck.frame
            if !SavedWindowFrame.isOnScreen(rect) {
                rect.origin = NSPoint(x: 140 + CGFloat(i) * 30, y: 140)
            }
            open(frame: rect, number: miniDeck.number, makeKey: makeKey)
        }
    }

    /// Closes every mini deck window. Each mini deck stops and gives its number back as it closes.
    static func closeAll() {
        for window in all() where window.contentView != nil {
            window.close()
        }
    }
}
