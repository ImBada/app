import AppKit

/// What the app's titled windows share around the traffic lights. No window uses the zoom
/// button, so only close and minimize show; header content starts after them.
enum WindowChrome {
    /// How far one traffic light sits from the next.
    static let trafficLightPitch: CGFloat = 23
    /// Leading room for close and minimize in a standard title bar, with the gap after them:
    /// where header content beside the traffic lights starts.
    static let trafficLightInset: CGFloat = 78 - trafficLightPitch
    /// The header row across the top of the Playlist, Layers, Master Output, BPM Clock and Effects
    /// windows, from the window's top edge down to the 1 pt divider under it. One height in all
    /// of them, whatever the title bar's, so their headers look the same.
    static let headerHeight: CGFloat = 34
    /// Height of the buttons and pickers in those headers, centered in them.
    static let headerControlHeight: CGFloat = 22

    /// The window's name in its header.
    @MainActor static func nameLabel(_ name: String) -> NSTextField {
        let label = NSTextField(labelWithString: name)
        setLook(of: label, isWindowName: true)
        return label
    }

    /// The name of the list or tab shown, beside the window's name and quieter than it.
    @MainActor static func shownNameLabel(_ name: String = "") -> NSTextField {
        let label = NSTextField(labelWithString: name)
        setLook(of: label, isWindowName: false)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        return label
    }

    @MainActor static func setLook(of label: NSTextField, isWindowName: Bool) {
        label.font = .systemFont(ofSize: 12, weight: isWindowName ? .semibold : .medium)
        label.textColor = .white.withAlphaComponent(isWindowName ? 0.88 : 0.6)
    }

    /// A tool window without content: Master Output, Layers, Effects, BPM Clock, Timecode, Cue List or Dashboard.
    @MainActor static func makeToolWindow(title: String, contentSize: NSSize, isResizable: Bool = true) -> NSWindow {
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if isResizable { style.insert(.resizable) }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: contentSize), styleMask: style,
                              backing: .buffered, defer: false)
        // The name shows in the header; the title stays set, hidden, for the Window menu.
        window.title = title
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // Its header moves it, not the title bar.
        WindowHeaderDrag.takeOverMoving(window)
        hideZoomButton(window)
        window.appearance = NSAppearance(named: .darkAqua)
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        return window
    }

    /// Hides the zoom (green) button and turns native full screen off with it: with no button,
    /// full screen could be entered only by shortcut and not left by the title bar, and
    /// headers already lay out for the visible traffic lights. A header double-click still
    /// zooms, as the system's title-bar setting asks. Call it after any toolbar is set, which
    /// rebuilds the title bar's buttons.
    @MainActor static func hideZoomButton(_ window: NSWindow) {
        window.collectionBehavior.insert(.fullScreenNone)
        window.standardWindowButton(.zoomButton)?.isHidden = true
    }
}
