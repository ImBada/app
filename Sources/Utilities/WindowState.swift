import AppKit

/// Window frames saved in UserDefaults as [x, y, width, height].
enum SavedWindowFrame {
    static func encode(_ frame: NSRect) -> [Double] {
        [frame.origin.x, frame.origin.y, frame.size.width, frame.size.height]
    }

    static func decode<C: Collection>(_ values: C) -> NSRect? where C.Element == Double {
        guard values.count >= 4 else { return nil }
        let v = Array(values.prefix(4))
        return NSRect(x: v[0], y: v[1], width: v[2], height: v[3])
    }

    static func load(forKey key: String) -> NSRect? {
        (UserDefaults.standard.array(forKey: key) as? [Double]).flatMap { decode($0) }
    }

    static func store(_ frame: NSRect, forKey key: String) {
        UserDefaults.standard.set(encode(frame), forKey: key)
    }

    /// Whether some screen shows part of `frame`: a frame saved on a display that is gone is not.
    static func isOnScreen(_ frame: NSRect) -> Bool {
        NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
    }

    /// `frame` grown to `minimum` from its top left. One saved before a window's minimum grew can
    /// be smaller, and `NSWindow.setFrame` does not keep to the window's minimum.
    static func grown(_ frame: NSRect, toAtLeast minimum: NSSize) -> NSRect {
        let size = NSSize(width: max(frame.width, minimum.width), height: max(frame.height, minimum.height))
        return NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)
    }

    /// `frame` moved down and right until its top left corner is none of `others`'. Not the origin: a
    /// window that grew to its minimum has it lower than the frame it was given.
    static func cascaded(_ frame: NSRect, past others: [NSRect]) -> NSRect {
        var frame = frame
        while others.contains(where: { abs($0.minX - frame.minX) < 1 && abs($0.maxY - frame.maxY) < 1 }) {
            frame = frame.offsetBy(dx: 30, dy: -30)
        }
        return frame
    }
}

/// A window that a layout preset opens, closes and places.
///
/// The window is created at its saved frame before it is first shown, so it never appears at its
/// default place and then jumps.
@MainActor
protocol LayoutWindowController: AnyObject {
    /// Opens the window at `frame`, or at its usual place when `frame` is nil (it was saved on a
    /// display that is gone).
    func restoreWindow(at frame: NSRect?)
    /// The window while it is open, shown or minimized.
    var openWindow: NSWindow? { get }
    /// The frame a layout preset keeps for the open window, as saved for launch; nil when closed.
    var layoutFrame: NSRect? { get }
}

/// A single window (Playlist, Master Output, Layers, Effects, Web Browser) that reopens at launch
/// if it was open at the last quit. Decks, mini decks and the Dashboard's windows restore themselves:
/// there can be several of each.
@MainActor
protocol RestorableWindowController: LayoutWindowController {
    /// Where the window's frame is saved while it is open; no entry means it was closed.
    static var stateKey: String { get }
}

extension RestorableWindowController {
    /// Reopens the window if it was open at the last quit.
    func restoreIfNeeded() { restoreWindow(savedForKey: Self.stateKey) }
}

extension LayoutWindowController {
    /// Reopens the window if its frame is saved under `key`.
    func restoreWindow(savedForKey key: String) {
        guard let frame = SavedWindowFrame.load(forKey: key) else { return }
        restoreWindow(at: SavedWindowFrame.isOnScreen(frame) ? frame : nil)
    }

    var layoutFrame: NSRect? { openWindow?.frame }

    /// Puts the window where a layout preset has it: closed when `frame` is nil, else open at
    /// `frame`. When `frame` is on a display that is gone, a closed window opens at its usual place
    /// as at launch, and an open one moves to the middle of the main screen. A window in full
    /// screen stays in it.
    func applyLayout(frame: NSRect?) {
        guard let frame else {
            openWindow?.close()
            return
        }
        guard let window = openWindow else {
            restoreWindow(at: SavedWindowFrame.isOnScreen(frame) ? frame : nil)
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !window.styleMask.contains(.fullScreen) {
            if SavedWindowFrame.isOnScreen(frame) {
                window.setFrame(SavedWindowFrame.grown(frame, toAtLeast: window.minSize), display: true)
            } else {
                window.center()
            }
        }
        window.orderFront(nil)
    }
}

/// Whether the app is quitting. After `applicationWillTerminate` returns, AppKit closes every
/// window (`-[NSApplication terminate:]` → `-[NSWindow _closeForTermination]`), so each one's
/// `windowWillClose` runs. Those closes are not the user's: a window that forgets its saved
/// state on close must keep it then, or it never comes back at the next launch.
@MainActor
enum AppTermination {
    /// Set first in `applicationWillTerminate` (`begin()`); tests set it back.
    static var hasBegun = false

    static func begin() { hasBegun = true }
}

/// Saves the restorable windows' state as soon as it changes, not only at quit.
///
/// Every restorable window (decks, mini decks, Playlist, Master Output, Layers, Effects, Web
/// Browser) saves what it needs to come back at quit, in `applicationWillTerminate`. A crash or a
/// forced quit skips that, so the windows also save through a recorder: when one opens (its
/// controller calls `setNeedsSave()`), closes, minimizes or comes back, enters or leaves full
/// screen, and once a move or resize settles. The next launch then brings back what was on
/// screen, whichever way the app ended. The save at quit still runs last, so a clean quit decides
/// as before.
///
/// Saves run on a later main-queue turn: a closing window still reports `isVisible` while it
/// closes, and a burst of changes (windows restored together, a header drag) saves once. While
/// the app is hidden every window reports `!isVisible`, so a save then waits until it unhides.
@MainActor
final class WindowStateRecorder {
    /// How long moves and resizes settle before they are saved: a header drag moves the window on
    /// every mouse event, and a live resize resizes it on every one.
    static let settleDelay: TimeInterval = 0.3

    private let matches: @MainActor (NSWindow) -> Bool
    private let save: @MainActor () -> Void
    private var observers: [NSObjectProtocol] = []
    private var pendingSave: DispatchWorkItem?
    private var savesWhenUnhidden = false

    /// `matches` picks the windows this recorder saves for; `save` writes their state.
    init(matching matches: @escaping @MainActor (NSWindow) -> Bool, save: @escaping @MainActor () -> Void) {
        self.matches = matches
        self.save = save
        let settling: [NSNotification.Name] = [NSWindow.didMoveNotification, NSWindow.didResizeNotification]
        let immediate: [NSNotification.Name] = [
            NSWindow.willCloseNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
        ]
        for name in settling + immediate {
            let delay = settling.contains(name) ? Self.settleDelay : 0
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, let window = notification.object as? NSWindow, self.matches(window) else { return }
                    self.setNeedsSave(after: delay)
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didUnhideNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.savesWhenUnhidden else { return }
                self.savesWhenUnhidden = false
                self.setNeedsSave()
            }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        pendingSave?.cancel()
    }

    /// Saves on a later main-queue turn, after `delay`; a newer request replaces a pending one.
    /// Window controllers call it when a window opens, which posts no notification.
    func setNeedsSave(after delay: TimeInterval = 0) {
        pendingSave?.cancel()
        // The save at quit has run; the windows AppKit closes after it must not undo it.
        guard !AppTermination.hasBegun else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingSave = nil
                if NSApp?.isHidden == true {
                    self.savesWhenUnhidden = true
                } else {
                    self.save()
                }
            }
        }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}
