import AppKit
import XCTest

@MainActor
final class WindowStateTests: XCTestCase {
    func testSavedFrameRoundTripsAndRejectsShortArrays() {
        let frame = NSRect(x: 12, y: 34, width: 560, height: 480)
        XCTAssertEqual(SavedWindowFrame.decode(SavedWindowFrame.encode(frame)), frame)
        XCTAssertNil(SavedWindowFrame.decode([1, 2, 3]))
        // A mini deck entry is [number, x, y, width, height].
        XCTAssertEqual(SavedWindowFrame.decode([105, 12, 34, 560, 480].dropFirst()), frame)
    }

    func testSavedFrameLoadsWhatWasStored() {
        let key = "windowStateTests.frame"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let frame = NSRect(x: 5, y: 6, width: 700, height: 300)
        SavedWindowFrame.store(frame, forKey: key)
        XCTAssertEqual(SavedWindowFrame.load(forKey: key), frame)
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertNil(SavedWindowFrame.load(forKey: key))
    }

    func testAFrameSmallerThanTheMinimumGrowsFromItsTopLeft() {
        let small = NSRect(x: 40, y: 300, width: 480, height: 100)
        let minimum = NSSize(width: 620, height: 160)
        XCTAssertEqual(SavedWindowFrame.grown(small, toAtLeast: minimum), NSRect(x: 40, y: 240, width: 620, height: 160))
        let large = NSRect(x: 40, y: 300, width: 700, height: 200)
        XCTAssertEqual(SavedWindowFrame.grown(large, toAtLeast: minimum), large)
    }

    /// Master Output could be 480 pt wide up to 1.10, and a layout saved then still says so.
    func testALayoutDoesNotShrinkAnOpenWindowBelowItsMinimum() throws {
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first, "No screen to place the window on").visibleFrame
        let controller = OpenWindowController(window: makeWindow())
        defer { controller.window.close() }
        controller.window.minSize = NSSize(width: 620, height: 160)
        controller.window.orderFront(nil)
        let narrow = NSRect(x: screen.minX + 20, y: screen.minY + 40, width: 480, height: 310)
        controller.applyLayout(frame: narrow)
        XCTAssertEqual(controller.window.frame, NSRect(origin: narrow.origin, size: NSSize(width: 620, height: 310)))
    }

    func testRequestsBeforeTheNextTurnSaveOnce() {
        var saves = 0
        let recorder = WindowStateRecorder(matching: { _ in false }, save: { saves += 1 })
        recorder.setNeedsSave()
        recorder.setNeedsSave()
        XCTAssertEqual(saves, 0, "Saves wait for a later main-queue turn")
        spinMainQueue()
        XCTAssertEqual(saves, 1)
    }

    /// A closing window still reports `isVisible` inside `windowWillClose`; the save comes after.
    func testClosingAMatchingWindowSavesAfterItClosed() {
        let window = makeWindow()
        var visibleAtSave: [Bool] = []
        let recorder = WindowStateRecorder(matching: { $0 === window }, save: { visibleAtSave.append(window.isVisible) })
        window.orderFront(nil)
        window.close()
        // A late move notice from the window server can put the save off by `settleDelay`.
        let deadline = Date().addingTimeInterval(2)
        while visibleAtSave.isEmpty, Date() < deadline { spinMainQueue() }
        XCTAssertEqual(visibleAtSave, [false])
        withExtendedLifetime(recorder) {}
    }

    /// Without a move after it, a close does not wait for `settleDelay`.
    func testACloseSavesAtOnce() {
        let window = makeWindow()
        var saves = 0
        let recorder = WindowStateRecorder(matching: { $0 === window }, save: { saves += 1 })
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        spinMainQueue()
        XCTAssertEqual(saves, 1)
        withExtendedLifetime(recorder) {}
    }

    func testOtherWindowsDoNotSave() {
        let mine = makeWindow()
        let other = makeWindow()
        var saves = 0
        let recorder = WindowStateRecorder(matching: { $0 === mine }, save: { saves += 1 })
        other.orderFront(nil)
        other.setFrameOrigin(NSPoint(x: 40, y: 40))
        other.close()
        spinMainQueue(for: WindowStateRecorder.settleDelay + 0.2)
        XCTAssertEqual(saves, 0)
        withExtendedLifetime((recorder, mine)) {}
    }

    /// A drag moves the window on every mouse event: it saves once, after the moves settle.
    func testMovesSaveOnceTheySettle() {
        let window = makeWindow()
        defer { window.close() }
        window.orderFront(nil)
        var saved: [NSPoint] = []
        let recorder = WindowStateRecorder(matching: { $0 === window }, save: { saved.append(window.frame.origin) })
        for x in stride(from: 100, through: 160, by: 20) {
            window.setFrameOrigin(NSPoint(x: CGFloat(x), y: 100))
            spinMainQueue(for: 0.02)
        }
        XCTAssertEqual(saved, [], "Moves wait to settle")
        spinMainQueue(for: WindowStateRecorder.settleDelay + 0.2)
        XCTAssertEqual(saved, [NSPoint(x: 160, y: 100)])
        withExtendedLifetime(recorder) {}
    }

    /// After the save at quit, the windows AppKit closes must not save over it.
    func testNoSavesOnceTerminationBegan() {
        defer { AppTermination.hasBegun = false }
        var saves = 0
        let recorder = WindowStateRecorder(matching: { _ in true }, save: { saves += 1 })
        recorder.setNeedsSave()
        AppTermination.begin()
        recorder.setNeedsSave()
        spinMainQueue()
        XCTAssertEqual(saves, 0)
    }

    func testReleasedRecorderNoLongerSaves() {
        var saves = 0
        var recorder: WindowStateRecorder? = WindowStateRecorder(matching: { _ in true }, save: { saves += 1 })
        recorder?.setNeedsSave()
        recorder = nil
        spinMainQueue()
        XCTAssertEqual(saves, 0)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 200, height: 120),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func spinMainQueue(for interval: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(interval))
    }
}

@MainActor
private final class OpenWindowController: LayoutWindowController {
    let window: NSWindow
    var openWindow: NSWindow? { window }

    init(window: NSWindow) { self.window = window }

    func restoreWindow(at frame: NSRect?) {}
}
