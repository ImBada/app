import AppKit

/// Moves a window from a custom header as its title bar would, and runs the system's
/// title-bar double-click action. The header moves the window itself and snaps it to the
/// app's other windows and the screens' edges (`snapped(_:to:screens:)`), the same in every
/// window and all over its header. It doesn't hand the move to the system: below the title
/// bar `performDrag(with:)` ends without moving the window ("Window move completed without
/// beginning"), and inside it the system's snap is weaker than this one, so one header would
/// snap two ways. So the window doesn't move by its title bar at all (`takeOverMoving(_:)`), and
/// its header views take the first click, as the title bar did.
@MainActor
struct WindowHeaderDrag {
    /// How close an edge has to come to another edge to snap to it, in points.
    nonisolated static let snapDistance: CGFloat = 6

    /// A header-moved drag: where it started (the mouse and the window's origin, in screen
    /// points), and what the window snaps to, read once when it starts.
    private var start: (mouse: NSPoint, origin: NSPoint, windows: [NSRect], screens: [NSRect])?

    /// Starts a move or runs the double-click action for a press in the header.
    mutating func mouseDown(with event: NSEvent, in window: NSWindow) {
        start = nil
        // A full-screen window has no title bar to stand in for.
        guard !window.styleMask.contains(.fullScreen) else { return }
        // Command-dragging moves a window behind others without bringing it forward, as the
        // title bar does; the header views delay the ordering for it (`delaysOrdering`).
        if event.modifierFlags.contains(.command) { NSApp.preventWindowOrdering() }
        if event.clickCount == 2 {
            Self.performDoubleClickAction(in: window)
            return
        }
        // The app's other windows with a title bar in this Space: decks, Playlist, Effects,
        // Master Output, Layers, Web Browser, Settings. Not the full-screen output, menus or
        // popovers, nor windows on other Spaces.
        let windows = NSApp.windows
            .filter { $0 !== window && $0.isVisible && $0.isOnActiveSpace && !$0.isMiniaturized
                && $0.styleMask.contains(.titled) && !$0.styleMask.contains(.fullScreen) }
            .map(\.frame)
        start = (window.convertPoint(toScreen: event.locationInWindow), window.frame.origin,
                 windows, NSScreen.screens.map(\.visibleFrame))
    }

    /// Moves the window for a header-moved drag; false if this drag isn't one.
    mutating func mouseDragged(with event: NSEvent, in window: NSWindow) -> Bool {
        guard let start else { return false }
        let mouse = window.convertPoint(toScreen: event.locationInWindow)
        let origin = NSPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y)
        // Snaps from where the mouse puts the window, so dragging on past the snap distance
        // pulls it free again.
        let frame = Self.snapped(NSRect(origin: origin, size: window.frame.size), to: start.windows, screens: start.screens)
        // Keeps the top below the menu bar of the screen under the mouse, as a title-bar drag
        // does; the window's own screen would stop it at a display arranged above.
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? window.screen
        window.setFrameOrigin(window.constrainFrameRect(frame, to: screen).origin)
        return true
    }

    /// Drops a drag whose release never came, for a press outside the header.
    mutating func cancel() {
        start = nil
    }

    /// Ends a header-moved drag; false if there was none.
    mutating func mouseUp() -> Bool {
        defer { start = nil }
        return start != nil
    }

    /// `frame` moved by the smallest shift, on each axis, that puts one of its edges on a
    /// nearby edge within `snapDistance`:
    /// - another window's facing edge, so the two sit flush side by side or one above the other;
    /// - the same edge of a window it sits flush against, so the two line up;
    /// - the inside edge of a screen's visible frame it is on.
    nonisolated static func snapped(_ frame: NSRect, to windows: [NSRect], screens: [NSRect]) -> NSRect {
        let d = snapDistance
        var dx: CGFloat?
        var dy: CGFloat?
        func offer(_ delta: CGFloat, _ best: inout CGFloat?) {
            guard abs(delta) <= d, abs(delta) < abs(best ?? .infinity) else { return }
            best = delta
        }
        for other in windows {
            let besideX = frame.minY < other.maxY && frame.maxY > other.minY
            let besideY = frame.minX < other.maxX && frame.maxX > other.minX
            if besideX {
                offer(other.maxX - frame.minX, &dx)
                offer(other.minX - frame.maxX, &dx)
            }
            if besideY {
                offer(other.maxY - frame.minY, &dy)
                offer(other.minY - frame.maxY, &dy)
            }
            // Lining up: lefts or rights when stacked, tops or bottoms when side by side.
            if besideY, abs(other.maxY - frame.minY) <= d || abs(other.minY - frame.maxY) <= d {
                offer(other.minX - frame.minX, &dx)
                offer(other.maxX - frame.maxX, &dx)
            }
            if besideX, abs(other.maxX - frame.minX) <= d || abs(other.minX - frame.maxX) <= d {
                offer(other.minY - frame.minY, &dy)
                offer(other.maxY - frame.maxY, &dy)
            }
        }
        for screen in screens where screen.intersects(frame) {
            offer(screen.minX - frame.minX, &dx)
            offer(screen.maxX - frame.maxX, &dx)
            offer(screen.minY - frame.minY, &dy)
            offer(screen.maxY - frame.maxY, &dy)
        }
        return frame.offsetBy(dx: dx ?? 0, dy: dy ?? 0)
    }
}

// MARK: - Title-Bar Behavior

extension WindowHeaderDrag {
    /// For a header view's `shouldDelayWindowOrdering(for:)`: a Command-press it takes (as a
    /// first click) leaves the window where it is in the stack, so `mouseDown` can keep it there.
    static func delaysOrdering(for event: NSEvent, in view: NSView) -> Bool {
        event.modifierFlags.contains(.command) && view.acceptsFirstMouse(for: event)
    }

    /// Frames windows had before Fill, to go back to on the next Fill.
    private static let framesBeforeFill = NSMapTable<NSWindow, NSValue>.weakToStrongObjects()

    /// The title-bar double-click action set in System Settings > Desktop & Dock: Fill
    /// (macOS 15), Zoom ("Maximize"), Minimize or nothing. Before macOS 15 only the older
    /// minimize setting may be set.
    static func performDoubleClickAction(in window: NSWindow) {
        let defaults = UserDefaults.standard
        let action = defaults.string(forKey: "AppleActionOnDoubleClick")
            ?? (defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick") ? "Minimize" : "Maximize")
        switch action {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        // A window of a fixed size (Timecode) keeps it, as with a title bar.
        case _ where !window.styleMask.contains(.resizable): break
        case "Fill": toggleFill(window)
        // `zoom`, not `performZoom`: the zoom button is hidden.
        default: window.zoom(nil)
        }
    }

    /// Fills the screen's visible frame, or puts back the frame from before when it fills it
    /// already, as the system's Fill does.
    private static func toggleFill(_ window: NSWindow) {
        guard let screen = window.screen else { return }
        let fill = window.constrainFrameRect(screen.visibleFrame, to: screen)
        if window.frame.integral == fill.integral, let previous = framesBeforeFill.object(forKey: window)?.rectValue {
            framesBeforeFill.removeObject(forKey: window)
            window.setFrame(previous, display: true, animate: true)
        } else {
            framesBeforeFill.setObject(NSValue(rect: window.frame), forKey: window)
            window.setFrame(fill, display: true, animate: true)
        }
    }
}

// MARK: - Windows Moved by Their Header

extension WindowHeaderDrag {
    /// Windows whose header moves them, for the sheet observers.
    private static let headerMovedWindows = NSHashTable<NSWindow>.weakObjects()
    private static var sheetObservers: [NSObjectProtocol] = []

    /// Stops `window` moving by its title bar, which would move it alongside the header with
    /// the system's weaker snap. While a sheet is attached the header gets no clicks, so the
    /// title bar moves the window again until the sheet ends.
    static func takeOverMoving(_ window: NSWindow) {
        window.isMovable = false
        headerMovedWindows.add(window)
        guard sheetObservers.isEmpty else { return }
        let center = NotificationCenter.default
        sheetObservers = [
            center.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { setMovable(true, for: note.object) }
            },
            center.addObserver(forName: NSWindow.didEndSheetNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { setMovable(false, for: note.object) }
            },
        ]
    }

    private static func setMovable(_ movable: Bool, for object: Any?) {
        guard let window = object as? NSWindow, headerMovedWindows.contains(window) else { return }
        window.isMovable = movable
    }
}
