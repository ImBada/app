import AppKit
import XCTest

final class TimecodeTests: XCTestCase {
    // MARK: Timecode

    func testTextCountsHoursMinutesSecondsAndFrames() {
        XCTAssertEqual(Timecode(seconds: 0, rate: .fps60).text, "00:00:00:00")
        XCTAssertEqual(Timecode(seconds: 190 + 31.0 / 60, rate: .fps60).text, "00:03:10:31")
        XCTAssertEqual(Timecode(seconds: 190.5, rate: .fps24).text, "00:03:10:12")
        XCTAssertEqual(Timecode(seconds: 86_400 - 0.001, rate: .fps25).text, "23:59:59:24")
        // A day on, it starts again.
        XCTAssertEqual(Timecode(seconds: 86_400 + 61, rate: .fps30).text, "00:01:01:00")
        XCTAssertEqual(Timecode(seconds: .nan, rate: .fps30).text, "00:00:00:00")
    }

    func testAFramesOwnStartIsInThatFrame() {
        for rate in TimecodeRate.allCases {
            let perDay = 86_400 * rate.rawValue
            for first in [0, 3_600 * rate.rawValue, perDay - 2_000] {
                for frame in first..<(first + 2_000) {
                    let seconds = Double(frame) / Double(rate.rawValue)
                    XCTAssertEqual(Timecode(seconds: seconds, rate: rate).frame, frame, "\(rate)")
                }
            }
        }
    }

    func testTypedTimesAreReadFromTheRight() {
        func typed(_ text: String, _ rate: TimecodeRate = .fps60) -> String? { Timecode(text: text, rate: rate)?.text }
        XCTAssertEqual(typed("01:02:03:04"), "01:02:03:04")
        XCTAssertEqual(typed(" 1:2:3:4 "), "01:02:03:04")
        XCTAssertEqual(typed("10:00"), "00:00:10:00")
        XCTAssertEqual(typed("1000"), "00:00:10:00")
        XCTAssertEqual(typed("5"), "00:00:00:05")
        XCTAssertEqual(typed("01020304"), "01:02:03:04")
        XCTAssertEqual(typed("1.30.00"), "00:01:30:00")
        XCTAssertEqual(typed("23:59:59:59"), "23:59:59:59")
        for wrong in ["", " ", "abc", "1:60:00", "24:00:00:00", "00:00:00:60", "123456789", "1:2:3:4:5", "10::00",
                      "100:00", "-1", "１"] {
            XCTAssertNil(typed(wrong), wrong)
        }
        XCTAssertNil(typed("00:00:00:24", .fps24))
        XCTAssertEqual(typed("00:00:00:23", .fps24), "00:00:00:23")
    }

    // MARK: Clock

    func testGeneratedRunsHoldsAndGoesToATime() {
        let clock = TimecodeClock()
        XCTAssertEqual(clock.timecode(at: 500).text, "00:00:00:00", "paused at first")
        clock.start(at: 100)
        XCTAssertEqual(clock.timecode(at: 99).text, "00:00:00:00")
        XCTAssertEqual(clock.timecode(at: 110.5).text, "00:00:10:30")
        clock.pause(at: 111)
        XCTAssertEqual(clock.timecode(at: 500).text, "00:00:11:00")
        clock.locate(to: 60, at: 500)
        XCTAssertEqual(clock.timecode(at: 510).text, "00:01:00:00", "still paused")
        clock.start(at: 600)
        XCTAssertEqual(clock.timecode(at: 601).text, "00:01:01:00")
        clock.locate(to: 0, at: 602)
        XCTAssertEqual(clock.timecode(at: 603).text, "00:00:01:00", "runs on")
        // Another rate counts the same time's frames.
        clock.setRate(.fps24)
        XCTAssertEqual(clock.timecode(at: 603.5).text, "00:00:01:12")
    }

    func testAPauseHoldsTheLastFrameDrawn() {
        let clock = TimecodeClock()
        clock.start(at: 100)
        // Drawn for when it reaches the screen, two frames after the pause.
        XCTAssertEqual(clock.timecodeToDraw(at: 101 + 2.0 / 60).text, "00:00:01:02")
        clock.pause(at: 101)
        XCTAssertEqual(clock.timecodeToDraw(at: 101 + 3.0 / 60).text, "00:00:01:02")
        // Frames drawn while paused, or before it went elsewhere, don't count.
        clock.start(at: 200)
        clock.pause(at: 201)
        XCTAssertEqual(clock.timecode(at: 201).text, "00:00:02:02")
        clock.start(at: 300)
        _ = clock.timecodeToDraw(at: 310)
        clock.locate(to: 0, at: 301)
        clock.pause(at: 302)
        XCTAssertEqual(clock.timecode(at: 302).text, "00:00:01:00")
    }

    func testTimeOfDayFollowsTheClockWhileGeneratedRunsOn() {
        let clock = TimecodeClock(timeOfDay: { 3_600 + $0 })
        clock.start(at: 100)
        clock.setSource(.timeOfDay)
        XCTAssertEqual(clock.timecode(at: 130).text, "01:02:10:00")
        clock.setSource(.generated)
        XCTAssertEqual(clock.timecode(at: 140).text, "00:00:40:00")
    }

    func testTimeOfDayIsWhatAClockThereShows() throws {
        let seoul = try XCTUnwrap(TimeZone(identifier: "Asia/Seoul"))
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-22T14:00:25Z"))
        XCTAssertEqual(TimecodeClock.secondsAfterMidnight(date, in: seoul), 23 * 3_600 + 25, accuracy: 1e-6)
        XCTAssertEqual(TimecodeClock.secondsAfterMidnight(date, in: newYork), 9 * 3_600 + 25, accuracy: 1e-6)
        // 03:30 on the day the clocks went forward at 02:00: two and a half hours after midnight.
        let forward = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-03-08T07:30:00Z"))
        XCTAssertEqual(TimecodeClock.secondsAfterMidnight(forward, in: newYork), 3.5 * 3_600, accuracy: 1e-6)

        let parts = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: Date())
        let now = Double(parts.hour! * 3_600 + parts.minute! * 60 + parts.second!) + Double(parts.nanosecond!) / 1e9
        XCTAssertEqual(TimecodeClock.localTimeOfDay(at: CACurrentMediaTime()), now, accuracy: 0.5)
    }
}

@MainActor
final class TimecodeWindowTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "TimecodeWindowTests"
    private var time: CFTimeInterval = 1_000

    override func setUp() async throws {
        try await super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        MIDIMappingStore.forDeck(MIDIMappingStore.timecodeDeck).isMappingMode = false
        MIDIViewModel.activeMappingDeck = nil
        try await super.tearDown()
    }

    private func makeModel(midi: MIDIViewModel? = nil) -> TimecodeModel {
        TimecodeModel(clock: TimecodeClock(timeOfDay: { $0 }), midi: midi, defaults: defaults,
                      now: { [unowned self] in self.time })
    }

    private func text(_ model: TimecodeModel) -> String { model.clock.timecode(at: time).text }

    func testStartsAsGeneratedAt60FPSAndRemembersTheChoices() {
        let model = makeModel()
        XCTAssertEqual(model.source, .generated)
        XCTAssertEqual(model.rate, .fps60)
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(TimecodeRate.allCases.map(\.rawValue), [24, 25, 30, 48, 50, 60])
        model.select(.timeOfDay)
        model.select(.fps25)

        let relaunched = makeModel()
        XCTAssertEqual(relaunched.source, .timeOfDay)
        XCTAssertEqual(relaunched.rate, .fps25)
        XCTAssertEqual(relaunched.clock.timecode(at: 61).text, "00:01:01:00")
    }

    func testMappedInputsPlayPauseAndRestartOnlyGenerated() {
        let midi = MIDIViewModel(deck: MIDIMappingStore.timecodeDeck, liveInputsEnabled: false)
        let model = makeModel(midi: midi)
        midi.onAction?(.playPause)
        XCTAssertTrue(model.isRunning)
        time += 5
        XCTAssertEqual(text(model), "00:00:05:00")
        midi.onAction?(.restart)
        time += 1
        XCTAssertEqual(text(model), "00:00:01:00")

        model.select(.timeOfDay)
        midi.onAction?(.playPause)
        midi.onAction?(.restart)
        model.locate(to: Timecode(seconds: 60, rate: .fps60))
        model.select(.generated)
        XCTAssertTrue(model.isRunning)
        XCTAssertEqual(text(model), "00:00:01:00")
        midi.onAction?(.playPause)
        time += 5
        XCTAssertEqual(text(model), "00:00:01:00")
    }

    func testTimecodeHasItsOwnMappingStoreAndAPlaceInLayouts() throws {
        XCTAssertEqual(MIDIMappingStore.forDeck(MIDIMappingStore.timecodeDeck).deck, 9)
        XCTAssertEqual(MIDIAction.Category.timecode.actions, [.restart, .playPause])
        let layout = WindowLayout(timecode: NSRect(x: 1, y: 2, width: 312, height: 79))
        XCTAssertFalse(layout.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(WindowLayout.self, from: JSONEncoder().encode(layout)), layout)
    }

    private func makeWindow(_ model: TimecodeModel) -> (NSWindow, TimecodeWindowView) {
        let view = TimecodeWindowView(model: model)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return (window, view)
    }

    func testTheControlsFitTheWindow() {
        let (window, view) = makeWindow(makeModel())
        defer { window.close() }
        let frames = view.layoutFrames
        for row in [frames.header, frames.row] {
            for (left, right) in zip(row, row.dropFirst()) { XCTAssertLessThan(left.maxX, right.minX) }
            XCTAssertLessThanOrEqual(row.last?.maxX ?? .infinity, view.bounds.width - 6)
        }
        // The widest time, digits all being as wide as each other.
        let width = ("00:00:00:00" as NSString).size(withAttributes: [.font: view.field.textField.font!]).width
        XCTAssertLessThan(width + 8, view.field.frame.width)
    }

    func testATypedTimeIsGoneToOnceTypingEnds() {
        let model = makeModel()
        let (window, view) = makeWindow(model)
        defer { window.close() }
        let field = view.field
        func type(_ text: String) {
            field.beginEditing(at: time)
            field.textField.currentEditor()?.string = text
        }
        func command(_ selector: Selector) {
            guard let editor = field.textField.currentEditor() as? NSTextView else { return XCTFail("not editing") }
            XCTAssertTrue(field.control(field.textField, textView: editor, doCommandBy: selector))
        }

        type("1:30:00")
        command(#selector(NSResponder.insertNewline(_:)))
        XCTAssertFalse(field.isEditing)
        XCTAssertEqual(text(model), "00:01:30:00")

        type("5:00")
        command(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(field.isEditing)
        XCTAssertEqual(text(model), "00:01:30:00")

        // Focus going elsewhere.
        type("7:00")
        window.makeFirstResponder(nil)
        XCTAssertFalse(field.isEditing)
        XCTAssertEqual(text(model), "00:00:07:00")

        // No time: Return waits for one, anything else drops it.
        type("99:99")
        command(#selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(field.isEditing)
        field.commitEditing()
        XCTAssertEqual(text(model), "00:00:07:00")

        // Clicked while it runs, and left as it was: it has run on.
        model.togglePlayPause()
        field.beginEditing(at: time)
        time += 3
        field.commitEditing()
        XCTAssertEqual(text(model), "00:00:10:00")

        // The Mac's clock can't be set here.
        field.beginEditing(at: time)
        model.select(.timeOfDay)
        view.reconcile()
        XCTAssertFalse(field.isEditing)
        XCTAssertFalse(field.isEditable)
    }

    /// The text field is the window's only one, so AppKit's Tab would come back to it: hidden, it
    /// would hold the keyboard, and mapped keys do nothing while text has the focus.
    func testTabGoesToTheTypedTimeAndLeavesTheKeyboard() throws {
        let model = makeModel()
        let (window, view) = makeWindow(model)
        defer { window.close() }
        for selector in [#selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:))] {
            for typed in [nil, "99:99", "3:00"] {
                view.field.beginEditing(at: time)
                let editor = try XCTUnwrap(view.field.textField.currentEditor() as? NSTextView)
                if let typed { editor.string = typed }
                editor.doCommand(by: selector)
                XCTAssertFalse(view.field.isEditing)
                XCTAssertFalse(window.firstResponder is NSTextView, "\(selector) \(typed ?? "unchanged")")
                window.makeFirstResponder(nil)
            }
            XCTAssertEqual(text(model), "00:00:03:00")
            model.restart()
        }
    }

    /// None of these takes the focus from the timecode.
    func testAPressElsewhereGoesToTheTypedTime() throws {
        let midi = MIDIViewModel(deck: MIDIMappingStore.timecodeDeck, liveInputsEnabled: false)
        let model = makeModel(midi: midi)
        let (window, view) = makeWindow(model)
        defer { window.close() }
        func control<T: NSView>(_ type: T.Type) throws -> T {
            try XCTUnwrap(view.subviews.compactMap { $0 as? T }.first)
        }
        let picker = try control(SegmentedPicker<TimecodeSource>.self)
        let popup = try control(NSPopUpButton.self)
        let mapping = try control(InputMappingButton.self)
        let presses: [(name: String, press: () -> Void)] = [
            ("rate", { NotificationCenter.default.post(name: NSPopUpButton.willPopUpNotification, object: popup) }),
            ("the source it has", { picker.onSelect(.generated) }),
            ("another window", { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window) }),
            ("the close button", { view.stop() }),
            ("mapping", { mapping.onPress() }),
            ("Time of Day", { picker.onSelect(.timeOfDay) }),
        ]
        for (index, (name, press)) in presses.enumerated() {
            view.field.beginEditing(at: time)
            view.field.textField.currentEditor()?.string = "\(index + 1):00"
            press()
            view.reconcile()
            XCTAssertFalse(view.field.isEditing, name)
            if midi.isMappingMode { midi.cancelMapping() }
            let source = model.source
            model.select(.generated)
            XCTAssertEqual(text(model), "00:00:0\(index + 1):00", name)
            model.select(source)
            view.reconcile()
        }
        XCTAssertEqual(model.source, .timeOfDay)
    }

    func testTheTimecodeDrawsOnUnderTheEditorAndShowsOnceItHasTheTypedTime() {
        let (window, view) = makeWindow(makeModel())
        defer { window.close() }
        let field = view.field
        field.beginEditing(at: time)
        XCTAssertFalse(field.editor.isHidden)
        XCTAssertFalse(field.display.isHidden)
        field.cancelEditing()
        XCTAssertTrue(field.editor.isHidden, "nothing to wait for")

        field.beginEditing(at: time)
        field.textField.currentEditor()?.string = "1000"
        field.commitEditing()
        XCTAssertFalse(field.editor.isHidden)
        XCTAssertEqual(field.textField.stringValue, "00:00:10:00")
        // Clicked again meanwhile: it stays.
        field.beginEditing(at: time)
        RunLoop.main.run(until: Date().addingTimeInterval(TimecodeField.uncoverDelay * 2))
        XCTAssertFalse(field.editor.isHidden)
        field.textField.currentEditor()?.string = "2000"
        field.commitEditing()
        XCTAssertFalse(field.editor.isHidden)
        let deadline = Date().addingTimeInterval(5)
        while !field.editor.isHidden, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(field.editor.isHidden)
    }
}
