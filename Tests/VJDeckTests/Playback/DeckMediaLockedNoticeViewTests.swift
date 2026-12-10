import XCTest
import AppKit
import QuartzCore

@MainActor
final class DeckMediaLockedNoticeViewTests: XCTestCase {
    private func displayedNotice() -> (DeckMediaLockedNoticeView, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 90), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let notice = DeckMediaLockedNoticeView(frame: window.contentLayoutRect)
        window.contentView = notice
        notice.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return (notice, window)
    }

    /// Runs the main run loop until `condition` holds. A busy runner can stall the main thread past
    /// a fixed wait, so the animation's end is waited for, not assumed after a set time.
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testFirstShowingFadesAndGrowsInForTheWholeDuration() {
        let (notice, window) = displayedNotice()
        defer { window.close() }
        XCTAssertTrue(notice.isHidden)
        XCTAssertEqual(notice.alphaValue, 0)

        notice.setShown(true, animated: true)
        XCTAssertFalse(notice.isHidden)
        XCTAssertEqual(notice.alphaValue, 1)
        XCTAssertNotNil(notice.layer?.animation(forKey: "opacity"), "fades in")
        let growing = notice.layer?.animation(forKey: "scale")
        XCTAssertNotNil(growing, "grows in")

        // The growing starts when this transaction commits, so no earlier than `committed`. A stall
        // only takes it away later; an empty fade would end the group, and the growing, at once.
        notice.displayIfNeeded()
        let committed = CACurrentMediaTime()
        CATransaction.flush()
        waitUntil { notice.layer?.animation(forKey: "scale") == nil }
        XCTAssertNil(notice.layer?.animation(forKey: "scale"))
        XCTAssertGreaterThanOrEqual(CACurrentMediaTime() - committed, (growing?.duration ?? 1) - 0.01,
                                    "grows for the whole duration")
        XCTAssertFalse(notice.isHidden)
    }

    func testHidingFadesOutThenTakesTheNoticeAway() {
        let (notice, window) = displayedNotice()
        defer { window.close() }
        notice.setShown(true, animated: true)
        waitUntil { notice.layer?.animation(forKey: "scale") == nil }

        notice.setShown(false, animated: true)
        XCTAssertFalse(notice.isHidden, "fading out")
        XCTAssertNotNil(notice.layer?.animation(forKey: "scale"))
        waitUntil { notice.isHidden }
        XCTAssertTrue(notice.isHidden)
        XCTAssertEqual(notice.alphaValue, 0)
        XCTAssertNil(notice.layer?.animation(forKey: "scale"))
    }

    func testWithoutAnimationItShowsAndHidesAtOnce() {
        let (notice, window) = displayedNotice()
        defer { window.close() }
        notice.setShown(true, animated: false)
        XCTAssertFalse(notice.isHidden)
        XCTAssertEqual(notice.alphaValue, 1)
        notice.setShown(false, animated: false)
        XCTAssertTrue(notice.isHidden)
        XCTAssertEqual(notice.alphaValue, 0)
        XCTAssertNil(notice.hitTest(NSPoint(x: 180, y: 45)), "clicks go to the scene under it")
    }
}
