import AppKit

/// What the app's titled windows share around the traffic lights. No window uses the zoom
/// button, so only close and minimize show; header content starts after them.
enum WindowChrome {
    /// How far one traffic light sits from the next.
    static let trafficLightPitch: CGFloat = 23
    /// Leading room for close and minimize in a standard title bar, with the gap after them:
    /// where header content beside the traffic lights starts.
    static let trafficLightInset: CGFloat = 78 - trafficLightPitch

    /// Hides the zoom (green) button. A header double-click still zooms, as the system's
    /// title-bar setting asks.
    @MainActor static func hideZoomButton(_ window: NSWindow) {
        window.standardWindowButton(.zoomButton)?.isHidden = true
    }
}
