import AppKit
import XCTest

final class WindowHeaderDragTests: XCTestCase {
    private let screen = NSRect(x: 0, y: 0, width: 2000, height: 1200)
    private let other = NSRect(x: 500, y: 400, width: 400, height: 300)

    private func snap(_ frame: NSRect, windows: [NSRect]? = nil) -> NSRect {
        WindowHeaderDrag.snapped(frame, to: windows ?? [other], screens: [screen])
    }

    func testSitsFlushBesideAWindowWithinTheSnapDistance() {
        // Left edge 6 pt right of the other's right edge: pulled flush.
        XCTAssertEqual(snap(NSRect(x: 906, y: 450, width: 200, height: 100)).minX, 900)
        // Right edge 5 pt short of the other's left edge.
        XCTAssertEqual(snap(NSRect(x: 295, y: 450, width: 200, height: 100)).maxX, 500)
        // Beyond the distance it stays where the mouse put it.
        XCTAssertEqual(snap(NSRect(x: 907, y: 450, width: 200, height: 100)).minX, 907)
    }

    func testSitsFlushAboveOrBelowAWindow() {
        XCTAssertEqual(snap(NSRect(x: 550, y: 703, width: 200, height: 100)).minY, 700)
        XCTAssertEqual(snap(NSRect(x: 550, y: 295, width: 200, height: 100)).maxY, 400)
    }

    func testDoesNotSnapToAWindowItIsNotBeside() {
        // Far above the other window: its left/right edges are not facing this one.
        let frame = NSRect(x: 904, y: 900, width: 200, height: 100)
        XCTAssertEqual(snap(frame), frame)
    }

    func testLinesUpEdgesOfAWindowItSitsFlushAgainst() {
        // Stacked on top (flush), left edge 4 pt off the other's: lefts line up.
        let stacked = snap(NSRect(x: 504, y: 700, width: 200, height: 100))
        XCTAssertEqual(stacked.origin, NSPoint(x: 500, y: 700))
        // Side by side (flush), top 3 pt below the other's: tops line up.
        let beside = snap(NSRect(x: 900, y: 497, width: 200, height: 200))
        XCTAssertEqual(beside.maxY, 700)
        XCTAssertEqual(beside.minX, 900)
    }

    func testSnapsToTheScreensVisibleEdges() {
        XCTAssertEqual(snap(NSRect(x: 5, y: 1000, width: 200, height: 100), windows: []).minX, 0)
        XCTAssertEqual(snap(NSRect(x: 1795, y: 1000, width: 200, height: 100), windows: []).maxX, 2000)
        XCTAssertEqual(snap(NSRect(x: 1000, y: 6, width: 200, height: 100), windows: []).minY, 0)
    }

    func testTakesTheNearestEdgeOnEachAxis() {
        // Left edge 6 pt from one window's right edge, right edge 2 pt from another's left
        // edge: both are in reach, and the nearer wins.
        let near = NSRect(x: 1200, y: 400, width: 100, height: 300)
        let frame = NSRect(x: 906, y: 450, width: 292, height: 100)
        let snapped = snap(frame, windows: [other, near])
        XCTAssertEqual(snapped.maxX, 1200)
        XCTAssertEqual(snapped.minX, 908)
    }
}
