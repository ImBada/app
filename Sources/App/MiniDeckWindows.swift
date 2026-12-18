import AppKit

/// Mini deck windows: making one, opening another beside the front one, and saving and
/// restoring the open ones across launches. They share the deck windows' look
/// (`AppDelegate.makeDeckStyleWindow`) and their own numbers from `MiniDeckRegistry`.
@MainActor
enum MiniDeckWindows {
    static let tag = NSUserInterfaceItemIdentifier("VJDeck.miniDeck")
    /// Each open mini deck as [number, x, y, width, height].
    private static let savedKey = "savedMiniDeckWindows"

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

    static func all() -> [NSWindow] {
        NSApplication.shared.windows.filter { $0.identifier == tag }
    }

    static func save() {
        let saved = all().compactMap { window -> [Double]? in
            guard let number = (window.contentView as? MiniDeckWindowRootView)?.deck.number else { return nil }
            let f = window.frame
            return [Double(number), f.origin.x, f.origin.y, f.size.width, f.size.height]
        }.sorted { $0[0] < $1[0] }
        UserDefaults.standard.set(saved, forKey: savedKey)
    }

    static func restore() {
        let saved = UserDefaults.standard.array(forKey: savedKey) as? [[Double]] ?? []
        for (i, entry) in saved.prefix(MiniDeckNumbers.count).enumerated() where entry.count >= 5 {
            var rect = NSRect(x: entry[1], y: entry[2], width: entry[3], height: entry[4])
            if !AppDelegate.isOnScreen(rect) {
                rect.origin = NSPoint(x: 140 + CGFloat(i) * 30, y: 140)
            }
            open(frame: rect, number: Int(entry[0]), makeKey: false)
        }
    }
}
