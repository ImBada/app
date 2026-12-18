import AppKit

/// What the app's titled windows share around the traffic lights. No window uses the zoom
/// button, so only close and minimize show; header content starts after them.
enum WindowChrome {
    /// How far one traffic light sits from the next.
    static let trafficLightPitch: CGFloat = 23
    /// Leading room for close and minimize in a standard title bar, with the gap after them:
    /// where header content beside the traffic lights starts.
    static let trafficLightInset: CGFloat = 78 - trafficLightPitch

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
