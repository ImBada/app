import XCTest
@testable import VJDeck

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

    private func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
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
        wait(0.05)
        XCTAssertNotNil(notice.layer?.animation(forKey: "scale"), "still growing partway through")

        wait(0.3)
        XCTAssertNil(notice.layer?.animation(forKey: "scale"))
        XCTAssertFalse(notice.isHidden)
    }

    func testHidingFadesOutThenTakesTheNoticeAway() {
        let (notice, window) = displayedNotice()
        defer { window.close() }
        notice.setShown(true, animated: true)
        wait(0.3)

        notice.setShown(false, animated: true)
        XCTAssertFalse(notice.isHidden, "fading out")
        XCTAssertNotNil(notice.layer?.animation(forKey: "scale"))
        wait(0.3)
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
