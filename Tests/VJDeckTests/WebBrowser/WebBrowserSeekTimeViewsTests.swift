import AppKit
import XCTest

@MainActor
final class WebBrowserSeekTimeViewsTests: XCTestCase {
    func testTrackRedrawsOnlyWhenTimeMovesThePlayheadAPixel() {
        let time = WebBrowserMediaTime()
        let track = WebBrowserSeekTrackView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        let window = host(track)
        let scale = window.backingScaleFactor
        track.observe(time)
        track.content = .init(isSeekable: true, duration: 100)
        time.update(10)
        draw(track)
        XCTAssertEqual(track.drawnPlayheadPixel, Int(20 * scale), "200 pt × 0.1")

        let redraws = track.timeRedraws
        time.update(10.1)
        XCTAssertEqual(track.timeRedraws, redraws, "the playhead stays on its pixel")
        time.update(11)
        XCTAssertEqual(track.timeRedraws, redraws + 1)
        draw(track)
        XCTAssertEqual(track.drawnPlayheadPixel, Int(22 * scale))
    }

    func testTrackShowsTheDragInsteadOfTime() {
        let time = WebBrowserMediaTime()
        let track = WebBrowserSeekTrackView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        track.observe(time)
        track.content = .init(isSeekable: true, duration: 100, dragFraction: 0.5)
        draw(track)
        time.update(80)
        XCTAssertEqual(track.timeRedraws, 0)
        XCTAssertEqual(track.progressFraction, 0.5)

        track.content.dragFraction = nil
        XCTAssertEqual(track.progressFraction, 0.8)
        track.content.isSeekable = false
        XCTAssertEqual(track.progressFraction, 0)
    }

    func testTrackFollowsANewTabsTime() {
        let first = WebBrowserMediaTime()
        let second = WebBrowserMediaTime()
        second.update(50)
        let track = WebBrowserSeekTrackView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        track.content = .init(isSeekable: true, duration: 100)
        track.observe(first)
        track.observe(second)
        XCTAssertEqual(track.progressFraction, 0.5)
        first.update(90)
        XCTAssertEqual(track.progressFraction, 0.5, "the old tab's time is no longer observed")
    }

    func testTimeTextFollowsTimeOnlyWhenItShowsTime() {
        let time = WebBrowserMediaTime()
        time.update(65.4)
        let view = WebBrowserTimeTextView(frame: NSRect(x: 0, y: 0, width: 40, height: 13))
        view.observe(time)
        view.text = .elapsed
        XCTAssertEqual(view.label.stringValue, "01:05")
        time.update(66.2)
        XCTAssertEqual(view.label.stringValue, "01:06")

        view.text = .remaining(duration: 120)
        XCTAssertEqual(view.label.stringValue, "-00:53")
        time.update(130)
        XCTAssertEqual(view.label.stringValue, "-00:00")

        view.text = .fixed("02:00")
        time.update(10)
        XCTAssertEqual(view.label.stringValue, "02:00")
    }

    func testTimeTextKeepsItsTextAtTheChosenEdge() {
        let view = WebBrowserTimeTextView(frame: NSRect(x: 0, y: 0, width: 60, height: 13))
        view.setStyle(weight: .semibold, color: .white)
        view.text = .fixed("01:05")
        view.alignsTrailing = true
        view.layoutSubtreeIfNeeded()
        let trailing = view.label.alignmentRect(forFrame: view.label.frame)
        XCTAssertEqual(trailing.maxX, 60, accuracy: 0.5)

        view.alignsTrailing = false
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.label.alignmentRect(forFrame: view.label.frame).minX, 0, accuracy: 0.5)
    }

    /// A window gives the view its pixel scale.
    private func host(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        return window
    }

    private func draw(_ view: NSView) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return XCTFail("no bitmap")
        }
        view.cacheDisplay(in: view.bounds, to: rep)
    }
}
