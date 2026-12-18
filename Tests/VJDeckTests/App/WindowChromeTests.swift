import AppKit
import XCTest

@MainActor
final class WindowChromeTests: XCTestCase {
    func testHidingZoomLeavesCloseAndMinimizeAndTurnsFullScreenOff() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.toolbar = NSToolbar(identifier: "WindowChromeTests")
        window.toolbarStyle = .unifiedCompact
        WindowChrome.hideZoomButton(window)

        XCTAssertEqual(window.standardWindowButton(.zoomButton)?.isHidden, true)
        XCTAssertEqual(window.standardWindowButton(.closeButton)?.isHidden, false)
        XCTAssertEqual(window.standardWindowButton(.miniaturizeButton)?.isHidden, false)
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenNone))
    }
}
