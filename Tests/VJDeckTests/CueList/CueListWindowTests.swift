import AppKit
import XCTest

/// The Cue List window: what it shows of the list, and what its controls do to it.
@MainActor
final class CueListWindowTests: XCTestCase {
    private static let suite = "CueListWindowTests"
    private var defaults: UserDefaults!
    private var url: URL!
    private var time: CFTimeInterval = 1000
    private var timecode: TimecodeModel!
    private var stage: FakeCueStage!
    private var midi: MIDIViewModel!
    private var model: CueListModel!
    private var view: CueListWindowView!
    private var window: NSWindow!

    override func setUp() async throws {
        try await super.setUp()
        defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/cue-lists.json")
        time = 1000
        stage = FakeCueStage()
        midi = MIDIViewModel(deck: MIDIMappingStore.cueListDeck, liveInputsEnabled: false)
        timecode = TimecodeModel(clock: TimecodeClock { $0 }, midi: nil, defaults: defaults, now: { [unowned self] in self.time })
        model = CueListModel(library: CueListLibrary(url: url), timecode: timecode, stage: stage, midi: midi,
                             defaults: defaults, now: { [unowned self] in self.time })
        view = CueListWindowView(model: model, presets: nil)
        // Not deferred: a deferred window never shown does not know its sheets, and leaves them on screen.
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        lay()
    }

    override func tearDown() async throws {
        window.close()
        window = nil
        view = nil
        model = nil
        timecode = nil
        stage = nil
        midi = nil
        MIDIMappingStore.forDeck(MIDIMappingStore.cueListDeck).isMappingMode = false
        MIDIViewModel.activeMappingDeck = nil
        FXStorage.flush()
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        defaults.removePersistentDomain(forName: Self.suite)
        try await super.tearDown()
    }

    private func lay(width: CGFloat? = nil, height: CGFloat? = nil) {
        if width != nil || height != nil {
            window.setContentSize(NSSize(width: width ?? view.bounds.width, height: height ?? view.bounds.height))
        }
        model.refreshForTesting()
        view.reconcile()
        view.layoutSubtreeIfNeeded()
    }

    @discardableResult
    private func add(_ name: String, at seconds: Double, _ change: (inout Cue) -> Void = { _ in }) -> UUID {
        let id = model.addCue()
        model.editCue(id) { cue in
            cue.name = name
            cue.time = seconds
            change(&cue)
        }
        lay()
        return id
    }

    private func pass(_ seconds: Double) {
        time += seconds
        model.updateForTesting()
        lay()
    }

    private func cue(_ id: UUID) -> Cue? { model.cues.first { $0.cue.id == id }?.cue }
    private func row(_ name: String) -> CueListTableView.Row { view.table.rows.first { $0.cue.name == name }! }

    private func click(_ name: String, _ column: KeyPath<CueListTableView.Columns, ClosedRange<CGFloat>>) {
        let columns = CueListTableView.Columns(width: view.table.bounds.width)[keyPath: column]
        let index = view.table.rows.firstIndex { $0.cue.name == name }!
        view.table.click(at: NSPoint(x: (columns.lowerBound + columns.upperBound) / 2, y: view.table.rowRect(index).midY))
        lay()
    }

    // MARK: Layout

    func testTheControlsFitTheWindowAtAnyWidth() throws {
        try model.addList(named: "A list with a name much longer than the header")
        add("A cue with a name much longer than the row it is in has room for", at: 5)
        stage.failing = ["A cue with a name much longer than the row it is in has room for"]
        for width in [CueListWindowView.minimumSize.width, CueListWindowView.defaultSize.width, 900] {
            for source in TimecodeSource.allCases {
                timecode.select(source)
                lay(width: width)
                let frames = view.layoutFrames
                for part in [frames.header, frames.main, frames.footer] {
                    for (left, right) in zip(part, part.dropFirst()) {
                        XCTAssertGreaterThan(left.width, 0)
                        XCTAssertLessThanOrEqual(left.maxX, right.minX, "\(width)")
                    }
                    XCTAssertLessThanOrEqual(part.last?.maxX ?? .infinity, width - 6)
                }
                let problems = view.problemsLabel
                XCTAssertGreaterThanOrEqual(problems.frame.width, problems.intrinsicContentSize.width)
            }
        }
    }

    func testANarrowWindowHasNoNameColumn() {
        XCTAssertNil(CueListTableView.Columns(width: CueListWindowView.minimumSize.width).name)
        let columns = CueListTableView.Columns(width: CueListWindowView.defaultSize.width)
        let order = [columns.checkbox, columns.time, columns.target, columns.action, columns.name!, columns.status]
        for (left, right) in zip(order, order.dropFirst()) { XCTAssertLessThan(left.upperBound, right.lowerBound) }
        XCTAssertGreaterThan(columns.name!.upperBound - columns.name!.lowerBound, 60)
        // The widest time there is.
        let time = ("00:00:00:00" as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)])
        XCTAssertLessThanOrEqual(time.width, columns.time.upperBound - columns.time.lowerBound)
    }

    // MARK: What it shows

    func testRowsShowWhereTheTimeIs() {
        add("one", at: 1)
        add("also one", at: 1)
        add("two", at: 2)
        XCTAssertTrue(row("one").isNext && row("also one").isNext && !row("two").isNext)
        XCTAssertTrue(row("one").isFirstToCome)
        XCTAssertTrue(!row("one").repeatsTime && row("also one").repeatsTime)
        XCTAssertEqual(view.nextLabel.stringValue, "Paused · Next: one +1")
        timecode.togglePlayPause()
        lay()
        XCTAssertEqual(view.nextLabel.stringValue, "Next: one +1")
        pass(1.5)
        XCTAssertTrue(row("one").isPast && !row("one").isNext)
        XCTAssertEqual(row("one").status, .ran)
        XCTAssertTrue(row("two").isNext && row("two").isFirstToCome && !row("two").isPast)
        XCTAssertEqual(view.nextLabel.stringValue, "Next: two")

        model.toggleArmed()
        lay()
        XCTAssertEqual(view.nextLabel.stringValue, "Not armed: two")
        pass(1)
        XCTAssertEqual(view.nextLabel.stringValue, "No more cues")
        XCTAssertFalse(view.table.rows.contains(where: \.isFirstToCome))
        XCTAssertFalse(view.goButton.isEnabled)
        XCTAssertTrue(view.restartButton.isEnabled)

        timecode.select(TimecodeSource.timeOfDay)
        lay()
        XCTAssertEqual(view.nextLabel.stringValue, "List runs on Generated")
        XCTAssertFalse(view.addButton.isEnabled)
        XCTAssertFalse(view.restartButton.isEnabled)
        XCTAssertFalse(view.table.rows.contains { $0.isPast || $0.isNext || $0.isFirstToCome })
    }

    func testProblemsAreSaidWhereTheyShow() {
        stage.failing = ["bad"]
        add("good", at: 1)
        add("bad", at: 2)
        XCTAssertEqual(row("bad").problem, "problem")
        XCTAssertNil(row("good").problem)
        XCTAssertEqual(view.problemsLabel.stringValue, "1 problem")
        XCTAssertEqual(view.nextLabel.stringValue, "Paused · Next: good")
        timecode.togglePlayPause()
        pass(1.5)
        XCTAssertEqual(view.nextLabel.stringValue, "Next: bad · problem")
        pass(1)
        XCTAssertEqual(row("bad").status, .failed)
    }

    func testTheCountdownRunsToTheNextCue() {
        add("one", at: 1)
        add("later", at: 11)
        let drawing = CueCountdownDrawing(clock: timecode.clock)
        XCTAssertEqual(drawing.content(at: time, lead: 0).seconds, 0)
        timecode.togglePlayPause()
        pass(3)
        XCTAssertEqual(drawing.content(at: time, lead: 0).seconds, 3, accuracy: 0.02)
        let countdown = view.subviews.compactMap { $0 as? CueCountdownView }.first!
        XCTAssertEqual(countdown.parts.next, 11)
        XCTAssertEqual(countdown.parts.barStart, 1, "from the cue before")
        model.setSource(.timeOfDay)
        timecode.select(TimecodeSource.timeOfDay)
        lay()
        XCTAssertEqual(countdown.parts.startOfDay, 6 * 3600)
    }

    func testTheListFollowsTheTimeUnlessScrolledAway() {
        for second in 1...40 { add("\(second)", at: Double(second)) }
        lay(height: 300)
        view.table.scroll(.zero)
        timecode.togglePlayPause()
        for _ in 0..<20 { pass(1) }
        XCTAssertTrue(view.table.isShown(model.next[0].cue.id))
        view.table.scroll(NSPoint(x: 0, y: view.table.bounds.height))
        XCTAssertFalse(view.table.isShown(model.next[0].cue.id))
        let y = view.table.visibleRect.minY
        for _ in 0..<3 { pass(1) }
        XCTAssertEqual(view.table.visibleRect.minY, y)
    }

    // MARK: Editing

    func testAddOpensTheNewCueAtTheTimeNow() {
        timecode.locate(to: Timecode(seconds: 7, rate: .fps60))
        lay()
        view.addButton.onPress()
        lay()
        XCTAssertEqual(model.cues.map(\.cue.time), [7])
        XCTAssertEqual(view.editedID, model.cues[0].cue.id)
        XCTAssertFalse(view.editor.isHidden)
        XCTAssertEqual(view.editor.timeField.text, "00:00:07:00")
        // Its row again closes it.
        click("", \.action)
        XCTAssertNil(view.editedID)
        XCTAssertTrue(view.editor.isHidden)
    }

    func testTheEditorChangesTheCue() {
        let id = add("fade", at: 1)
        click("fade", \.time)
        let editor = view.editor
        func choose(_ popup: NSPopUpButton, _ title: String) {
            XCTAssertNotNil(popup.item(withTitle: title), title)
            popup.selectItem(withTitle: title)
            popup.sendAction(popup.action, to: popup.target)
            lay()
        }
        XCTAssertEqual(editor.valuePopup.titleOfSelectedItem, "Current file")
        choose(editor.targetPopup, "Master")
        choose(editor.actionPopup, "→ B")
        choose(editor.valuePopup, "4 beats")
        XCTAssertEqual(cue(id)?.target, .master)
        XCTAssertEqual(cue(id)?.kind, .fadeToB)
        XCTAssertEqual(cue(id)?.length, .beats(4))
        choose(editor.actionPopup, "On")
        XCTAssertTrue(editor.valuePopup.isHidden)
        choose(editor.targetPopup, "M3")
        choose(editor.actionPopup, "Opacity")
        choose(editor.valuePopup, "45%")
        XCTAssertEqual(cue(id)?.target, .layer(103))
        XCTAssertEqual(cue(id)?.opacity ?? 0, 0.45, accuracy: 1e-6)
        chooseScope("Deck 2")
        XCTAssertEqual(cue(id)?.target, .effects(.deck(2)))
        XCTAssertEqual(editor.targetPopup.effectsCell?.shownTitle, "Deck 2 FX")
        XCTAssertEqual(editor.valuePopup.titleOfSelectedItem, "None")
        choose(editor.targetPopup, "Deck 1")
        XCTAssertEqual(editor.targetPopup.effectsCell?.shownTitle, "Deck 1")
    }

    /// From the menu in the target menu.
    private func chooseScope(_ title: String) {
        let menu = view.editor.targetPopup.item(withTitle: "Effects")!.submenu!
        menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
        lay()
    }

    func testAnEffectIsChosenFromItsChain() {
        let blur = CueEffect(kindID: "blur", number: 1), blur2 = CueEffect(kindID: "blur", number: 2)
        stage.chain = [blur, blur2]
        let id = add("effect", at: 1)
        click("effect", \.action)
        let editor = view.editor
        func choose(_ popup: NSPopUpButton, _ title: String) {
            popup.selectItem(withTitle: title)
            popup.sendAction(popup.action, to: popup.target)
            lay()
        }
        chooseScope("Master")
        XCTAssertEqual(editor.actionPopup.itemTitles, ["Preset", "On", "Off"])
        choose(editor.actionPopup, "On")
        XCTAssertEqual(editor.valuePopup.itemTitles, ["No effect", "Blur", "Blur 2"])
        choose(editor.valuePopup, "Blur 2")
        XCTAssertEqual(cue(id)?.effect, blur2)
        XCTAssertEqual(editor.valuePopup.itemTitles, ["Blur", "Blur 2"])
        choose(editor.actionPopup, "Off")
        XCTAssertEqual(cue(id)?.effect, blur2)
        XCTAssertEqual(editor.valuePopup.itemTitles, ["All effects", "", "Blur", "Blur 2"])
        // Taken out of the chain while the editor shows it.
        stage.chain = [blur]
        stage.restructured.send()
        lay()
        XCTAssertEqual(editor.valuePopup.itemTitles, ["All effects", "", "Blur", "Blur 2"])
        XCTAssertEqual(editor.valuePopup.titleOfSelectedItem, "Blur 2")
        choose(editor.valuePopup, "All effects")
        XCTAssertNil(cue(id)?.effect)
        XCTAssertEqual(editor.valuePopup.itemTitles, ["All effects", "", "Blur"])
        // The popups do not meet in the narrowest window.
        lay(width: CueListWindowView.minimumSize.width)
        XCTAssertLessThan(editor.targetPopup.frame.maxX, editor.actionPopup.frame.minX)
        XCTAssertLessThan(editor.actionPopup.frame.maxX, editor.valuePopup.frame.minX)
        XCTAssertGreaterThan(editor.valuePopup.frame.width, 60)
        XCTAssertLessThanOrEqual(editor.valuePopup.frame.maxX, editor.bounds.width)
    }

    func testEffectCuesKnowTheOthersOfTheirTime() {
        let blur = CueEffect(kindID: "blur", number: 1)
        func effect(_ name: String, at seconds: Double, _ kind: Cue.Kind, _ effect: CueEffect? = nil) {
            add(name, at: seconds) { cue in
                cue.setTarget(.effects(.master))
                cue.setKind(kind)
                cue.effect = effect
            }
        }
        effect("first", at: 1, .preset)
        effect("on", at: 5, .on, blur)
        effect("off", at: 5, .off, blur)
        effect("all", at: 5, .off)
        effect("same time", at: 5, .preset)
        effect("later", at: 6, .preset)
        effect("later on", at: 7, .on, blur)
        XCTAssertEqual(stage.presetsBefore["on"], ["first", "same time"], "a preset of its time comes first")
        XCTAssertEqual(row("on").problem, "Overridden by a later cue")
        for name in ["off", "all", "later on"] { XCTAssertNil(row(name).problem, name) }
        XCTAssertEqual(row("on").cue.actionTitle, "On")
        XCTAssertEqual(row("all").cue.valueTitle, "All effects")
    }

    func testAFileIsChosenOrKept() throws {
        let file = url.deletingLastPathComponent().appendingPathComponent("Clip.mp4")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: file)
        let id = add("play", at: 1)
        click("play", \.action)
        let popup = view.editor.valuePopup
        func pick(_ url: URL?) {
            view.editor.chooseFile = { url }
            popup.selectItem(withTitle: "Choose File…")
            popup.sendAction(popup.action, to: popup.target)
            lay()
        }
        pick(nil)
        XCTAssertEqual(popup.titleOfSelectedItem, "Current file")
        pick(file)
        XCTAssertEqual(cue(id)?.file?.name, "Clip.mp4")
        XCTAssertEqual(popup.titleOfSelectedItem, "Clip.mp4")
        pick(nil)
        XCTAssertEqual(popup.titleOfSelectedItem, "Clip.mp4")
        // Another cue can have it without the panel.
        add("again", at: 2)
        click("again", \.action)
        XCTAssertEqual(popup.itemTitles, ["Current file", "Clip.mp4", "", "Choose File…"])
    }

    func testATypedTimeAndNameCount() throws {
        let id = add("cue", at: 1)
        click("cue", \.action)
        let editor = view.editor
        func type(_ text: String, in field: CueTextField, then selector: Selector) throws {
            window.makeFirstResponder(field.textField)
            XCTAssertTrue(field.isEditing)
            let text_ = try XCTUnwrap(field.textField.currentEditor() as? NSTextView)
            text_.string = text
            text_.doCommand(by: selector)
            lay()
        }
        try type("1:30:00", in: editor.timeField, then: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(cue(id)?.time, 90)
        XCTAssertFalse(editor.timeField.isEditing)
        XCTAssertFalse(window.firstResponder is NSTextView, "mapped keys work again")

        try type("99:99", in: editor.timeField, then: #selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(editor.timeField.isEditing && editor.timeField.isInvalid, "Return waits for a time")
        try type("5:00", in: editor.timeField, then: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(cue(id)?.time, 90)
        XCTAssertEqual(editor.timeField.text, "00:01:30:00")

        // Tab goes between the two.
        try type("2:00", in: editor.timeField, then: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(cue(id)?.time, 2)
        XCTAssertTrue(editor.nameField.isEditing && !editor.timeField.isEditing)
        try type("intro", in: editor.nameField, then: #selector(NSResponder.insertBacktab(_:)))
        XCTAssertEqual(cue(id)?.name, "intro")
        XCTAssertTrue(editor.timeField.isEditing)
        window.makeFirstResponder(nil)
        XCTAssertFalse(editor.timeField.isEditing)
    }

    func testNowTakesThePlaceOfATimeBeingTyped() {
        let id = add("cue", at: 1)
        click("cue", \.action)
        for typed in [nil, "9:00"] {
            timecode.locate(to: Timecode(seconds: typed == nil ? 5 : 6, rate: .fps60))
            window.makeFirstResponder(view.editor.timeField.textField)
            if let typed { view.editor.timeField.textField.currentEditor()?.string = typed }
            view.editor.nowButton.onPress()
            XCTAssertFalse(view.editor.timeField.isEditing)
            view.editor.commitAndEndEditing()
            lay()
            XCTAssertEqual(cue(id)?.time, typed == nil ? 5 : 6)
        }
        XCTAssertEqual(view.editor.timeField.text, "00:00:06:00")
    }

    private func mouse(_ type: NSEvent.EventType, on button: NSView, off: CGFloat = 0) {
        let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY + off), to: nil)
        let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        switch type {
        case .leftMouseDown: button.mouseDown(with: event)
        case .leftMouseDragged: button.mouseDragged(with: event)
        default: button.mouseUp(with: event)
        }
    }

    private func press(_ button: NSView) {
        mouse(.leftMouseDown, on: button)
        mouse(.leftMouseUp, on: button)
    }

    func testAHeldLaterButtonGoesOnAndTheCueGetsTheTimeOnRelease() {
        let id = add("cue", at: 0)
        click("cue", \.action)
        let editor = view.editor
        let button = editor.laterButtons[1]
        var shown: Double { Timecode(text: editor.timeField.text, rate: .fps60)!.seconds }
        func hold(until time: Double) {
            let end = Date(timeIntervalSinceNow: 10)
            while shown < time, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        }
        mouse(.leftMouseDown, on: button)
        XCTAssertEqual(shown, 60, "at once")
        hold(until: 240)
        XCTAssertGreaterThanOrEqual(shown, 240)
        XCTAssertEqual(cue(id)?.time, 0)
        // What else changes in the list leaves it as it is.
        let before = shown
        view.reconcile()
        XCTAssertEqual(shown, before)
        // Off the button it stands still, and goes on back on it.
        mouse(.leftMouseDragged, on: button, off: 100)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(shown, before)
        mouse(.leftMouseDragged, on: button)
        hold(until: before + 60)
        XCTAssertGreaterThan(shown, before)
        let last = shown
        mouse(.leftMouseUp, on: button)
        XCTAssertEqual(cue(id)?.time, last)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(shown, last)
        XCTAssertEqual(cue(id)?.time, last)

        // The window closes: what shows counts. The lock: the cue stays as it was.
        mouse(.leftMouseDown, on: button)
        view.stop()
        XCTAssertEqual(cue(id)?.time, last + 60)
        lay()
        click("cue", \.action)
        mouse(.leftMouseDown, on: button)
        model.toggleLocked()
        lay()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
        mouse(.leftMouseUp, on: button)
        XCTAssertEqual(cue(id)?.time, last + 60)
    }

    func testTheLaterButtonsAddToTheTime() {
        let id = add("cue", at: 1.5)
        click("cue", \.action)
        let editor = view.editor
        let (second, minute, hour) = (editor.laterButtons[0], editor.laterButtons[1], editor.laterButtons[2])
        press(second)
        press(minute)
        press(minute)
        press(hour)
        XCTAssertEqual(editor.timeField.text, "01:02:02:30")
        XCTAssertEqual(cue(id)?.time, Timecode(text: "01:02:02:30", rate: .fps60)?.seconds, "as if typed")

        // From a time being typed, or from the cue's when that is none.
        for (typed, time) in [("9:00", 69.0), ("99:99", 129)] {
            window.makeFirstResponder(editor.timeField.textField)
            editor.timeField.textField.currentEditor()?.string = typed
            press(minute)
            XCTAssertFalse(editor.timeField.isEditing)
            XCTAssertEqual(cue(id)?.time, time)
        }

        model.editCue(id) { $0.time = 23 * 3600 + 5 }
        lay()
        press(hour)
        XCTAssertEqual(cue(id)?.time, 5, "past midnight")
    }

    func testTheEditorStaysWhereItIsWhenItsCueMoves() {
        for minute in 1...4 { add("\(minute)", at: Double(minute) * 60 - 30) }
        let id = add("cue", at: 0)
        for count in [5, 40] {
            // Few cues leave nothing to scroll by; many do.
            for minute in model.cues.count..<count { add("\(minute)", at: Double(minute) * 60 - 30) }
            model.editCue(id) { $0.time = 0 }
            view.table.scroll(.zero)
            lay()
            click("cue", \.action)
            XCTAssertEqual(view.editedID, id)
            let button = view.editor.laterButtons[1]
            let place = button.convert(button.bounds, to: nil)
            for moved in 1...4 {
                press(button)
                lay()
                XCTAssertEqual(view.table.rows.firstIndex { $0.cue.id == id }, moved)
                XCTAssertEqual(button.convert(button.bounds, to: nil), place)
            }
            // Closed, a list that fits is back at its top.
            click("cue", \.action)
            XCTAssertNil(view.editedID)
            if count == 5 { XCTAssertEqual(view.table.visibleRect.minY, 0) }
        }
    }

    /// The Time line shows, but not all of the row and its editor: that is no reason to scroll either.
    func testALaterButtonStaysUnderThePointerWithTheEditorPartlyOutOfView() {
        for minute in 1...40 { add("\(minute)", at: Double(minute) * 60 - 30) }
        let id = add("cue", at: 0)
        for isTopCut in [true, false] {
            model.editCue(id) { $0.time = 10 * 60 }
            lay()
            if view.editedID == nil { click("cue", \.action) }
            let row = view.table.rowRect(10)
            let shown = view.table.visibleRect.height
            view.table.scroll(NSPoint(x: 0, y: isTopCut ? row.maxY + 4 : row.maxY + 40 - shown))
            let button = view.editor.laterButtons[1]
            let place = button.convert(button.bounds, to: nil)
            for name in ["cue", "typed", "again"] {
                // A name still being typed counts, and moves nothing.
                window.makeFirstResponder(view.editor.nameField.textField)
                view.table.scroll(NSPoint(x: 0, y: view.table.visibleRect.minY + button.convert(button.bounds, to: nil).minY - place.minY))
                XCTAssertEqual(button.convert(button.bounds, to: nil), place)
                view.editor.nameField.textField.currentEditor()?.string = name
                press(button)
                lay()
                XCTAssertEqual(cue(id)?.name, name)
                XCTAssertEqual(button.convert(button.bounds, to: nil), place, isTopCut ? "top" : "bottom")
            }
            model.editCue(id) { $0.name = "cue" }
        }
    }

    func testTheEditorStaysWhereItIsWhenItsProblemGoesAway() {
        for minute in 1...4 { add("\(minute)", at: Double(minute) * 60 - 30) }
        stage.failing = ["cue"]
        add("cue", at: 0)
        click("cue", \.action)
        let button = view.editor.laterButtons[1]
        let place = button.convert(button.bounds, to: nil)
        press(button)
        press(button)
        lay()
        XCTAssertNotNil(row("cue").problem)
        XCTAssertGreaterThan(view.table.visibleRect.minY, 0)
        stage.failing = []
        lay()
        XCTAssertNil(row("cue").problem)
        XCTAssertEqual(button.convert(button.bounds, to: nil), place)
    }

    func testTheEditorStaysWhereItIsWhenItsCueGoesRoundToTheTop() {
        for hour in 1...4 { add("\(hour)", at: Double(hour) * 3600) }
        let id = add("cue", at: 22.5 * 3600)
        click("cue", \.action)
        let button = view.editor.laterButtons[2]
        let place = button.convert(button.bounds, to: nil)
        for index in [4, 0, 1, 2, 3, 4] {
            press(button)
            lay()
            XCTAssertEqual(view.table.rows.firstIndex { $0.cue.id == id }, index)
            XCTAssertEqual(button.convert(button.bounds, to: nil), place)
            // Every row is where it is clicked.
            for row in view.table.rows.indices.dropLast() {
                XCTAssertLessThanOrEqual(view.table.rowRect(row).maxY, view.table.rowRect(row + 1).minY)
            }
        }
        // A typed time brings the list back to its top.
        model.editCue(id) { $0.time = 23.5 * 3600 }
        lay()
        press(button)
        lay()
        XCTAssertGreaterThan(view.table.rowRect(0).minY, 0)
        window.makeFirstResponder(view.editor.timeField.textField)
        view.editor.timeField.textField.currentEditor()?.string = "10:00"
        view.editor.commitAndEndEditing()
        lay()
        XCTAssertEqual(view.table.rowRect(0).minY, 0)
        XCTAssertEqual(view.table.visibleRect.minY, 0)
    }

    func testClosingTheEditorLeavesItsRowWhereItIs() {
        for hour in 1...12 { add("\(hour)", at: Double(hour) * 3600) }
        add("cue", at: 23.5 * 3600)
        click("cue", \.action)
        press(view.editor.laterButtons[2])
        lay()
        let table = view.table
        XCTAssertGreaterThan(table.rowRect(0).minY, 60, "room above")
        table.scroll(NSPoint(x: 0, y: table.visibleRect.minY + 30))
        let place = table.rowRect(0).minY - table.visibleRect.minY
        XCTAssertGreaterThan(place, 0)
        click("cue", \.action)
        XCTAssertNil(view.editedID)
        XCTAssertEqual(table.rowRect(0).minY, 0)
        XCTAssertTrue(table.visibleRect.contains(table.rowRect(0)))
    }

    func testTheEditorsTimeLineFitsTheNarrowestWindow() {
        add("cue", at: 1)
        click("cue", \.action)
        lay(width: CueListWindowView.minimumSize.width)
        let editor = view.editor
        editor.layoutSubtreeIfNeeded()
        let line = [editor.timeField, editor.nowButton] + editor.laterButtons as [NSView]
        for (left, right) in zip(line, line.dropFirst()) { XCTAssertLessThan(left.frame.maxX, right.frame.minX) }
        XCTAssertLessThanOrEqual(line.last!.frame.maxX, editor.bounds.width - 8)
    }

    /// None of these takes the focus from the field.
    func testAPressElsewhereTakesWhatIsTyped() throws {
        let mapping = try XCTUnwrap(view.subviews.compactMap { $0 as? InputMappingButton }.first)
        let presses: [(name: String, press: () -> Void)] = [
            ("Armed", { self.view.armedButton.perform() }),
            ("Go", { self.view.goButton.perform() }),
            ("Restart", { self.view.restartButton.perform() }),
            ("another row", { self.click("other", \.action) }),
            ("▶", { self.click("other", \.status) }),
            ("the lock", { self.view.lockButton.onPress() }),
            ("another window", { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: self.window) }),
            ("the close button", { self.view.stop() }),
            ("mapping", { mapping.onPress() }),
        ]
        add("other", at: 100)
        for (name, press) in presses {
            let id = add("cue", at: 1)
            click("cue", \.time)
            window.makeFirstResponder(view.editor.timeField.textField)
            view.editor.timeField.textField.currentEditor()?.string = "3:00"
            press()
            lay()
            XCTAssertEqual(cue(id)?.time, 3, name)
            XCTAssertFalse(window.firstResponder is NSTextView, name)
            if midi.isMappingMode { midi.cancelMapping() }
            if model.isLocked { model.toggleLocked() }
            model.deleteCue(id)
            lay()
            XCTAssertNil(view.editedID == id ? id : nil)
        }
    }

    func testTheLockKeepsTheListAsItIs() {
        let id = add("cue", at: 5)
        click("cue", \.checkbox)
        XCTAssertEqual(cue(id)?.isOn, false)
        click("cue", \.checkbox)
        click("cue", \.action)
        XCTAssertNotNil(view.editedID)
        view.lockButton.onPress()
        lay()
        XCTAssertNil(view.editedID)
        click("cue", \.checkbox)
        click("cue", \.action)
        XCTAssertEqual(cue(id)?.isOn, true)
        XCTAssertNil(view.editedID)
        XCTAssertFalse(view.addButton.isEnabled)
        XCTAssertEqual(view.listPopup.item(withTitle: "Rename…")?.isEnabled, false)
        XCTAssertEqual(view.listPopup.item(withTitle: "Delete…")?.isEnabled, false)
        // Running still goes.
        XCTAssertTrue(view.goButton.isEnabled)
        click("cue", \.status)
        XCTAssertEqual(stage.names, [["cue"]])
    }

    func testACueAddedWhereTheTimeStandsIsStillToCome() {
        timecode.togglePlayPause()
        // Between two frames: the cue is put at the start of the one that shows.
        pass(7.005)
        timecode.togglePlayPause()
        lay()
        view.addButton.onPress()
        lay()
        XCTAssertEqual(view.table.rows.count, 1)
        XCTAssertLessThan(view.table.rows[0].cue.time, 7.005)
        XCTAssertTrue(view.table.rows[0].isNext && !view.table.rows[0].isPast)
    }

    func testATakenListNameIsSaidToBeAList() {
        try? model.renameList(to: "Night")
        let sheet = FXPresetNameSheet(title: "", confirm: "Create", name: "night", kind: "list",
                                      problem: { [model] in model!.library.problem(with: $0) })
        XCTAssertEqual(sheet.problemLabel.stringValue, "A list named “Night” already exists.")
    }

    func testAnotherListIsChosenFromTheHeader() throws {
        add("cue", at: 5)
        try model.addList(named: "Second")
        lay()
        XCTAssertEqual(view.listPopup.titleOfSelectedItem, "Second")
        XCTAssertTrue(view.table.rows.isEmpty)
        view.listPopup.selectItem(at: 0)
        view.listPopup.sendAction(view.listPopup.action, to: view.listPopup.target)
        lay()
        XCTAssertEqual(view.table.rows.map(\.cue.name), ["cue"])
    }

    func testTheMenuEndsWithTheCSVCommands() {
        XCTAssertEqual(view.listPopup.itemTitles, ["List 1", "", "New List…", "Rename…", "Delete…", "", "Import CSV…", "Export CSV…"])
        view.lockButton.onPress()
        lay()
        // The lock is for the list there is: neither changes it.
        XCTAssertEqual(view.listPopup.itemArray.filter { !$0.isSeparatorItem && !$0.isEnabled }.map(\.title), ["Rename…", "Delete…"])
    }

    func testAnImportIsANewListAndSaysWhatIsLeftOut() throws {
        model.setSource(.timeOfDay)
        model.setLoadAhead(20)
        add("cue", at: 5)
        let file = url.deletingLastPathComponent().appendingPathComponent("List 1.csv")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        func importFile(_ text: String, until isDone: () -> Bool) throws {
            try Data(text.utf8).write(to: file)
            view.importCSV(from: file)
            let deadline = Date(timeIntervalSinceNow: 10)
            while !isDone(), Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
            XCTAssertTrue(isDone())
            lay()
        }
        try importFile("Time,Target,Action,Name\n00:00:02:00,Master,On,two\n00:00:01:00,Master,On,one\nx,Master,On,none") { view.csvAlert != nil }
        XCTAssertEqual(view.csvAlert?.messageText, "Imported 2 of 3 Cues")
        XCTAssertEqual(view.listPopup.titleOfSelectedItem, "List 1 2")
        XCTAssertEqual(view.table.rows.map(\.cue.name), ["one", "two"])
        XCTAssertEqual(model.list.source, .timeOfDay)
        XCTAssertEqual(model.list.loadAhead, 20)
        XCTAssertEqual(model.library.lists[0].cues.map(\.name), ["cue"])
        view.csvAlert = nil

        // Nothing to say: no sheet. Only the first row: an empty list.
        try importFile("Time,Target,Action") { model.library.lists.count == 3 }
        XCTAssertNil(view.csvAlert)
        // No cue at all: no list.
        try importFile("Time,Target,Action\nx,Master,On") { view.csvAlert != nil }
        XCTAssertEqual(model.library.lists.count, 3)
    }

    func testTheSettingsChangeTheList() {
        let settings = CueListSettingsController(model: model)
        _ = settings.view
        XCTAssertEqual(settings.loadAheadPopup.titleOfSelectedItem, "10 s")
        func choose(_ popup: NSPopUpButton, _ title: String) {
            popup.selectItem(withTitle: title)
            popup.sendAction(popup.action, to: popup.target)
        }
        choose(settings.sourcePopup, "Time of Day")
        choose(settings.dayStartPopup, "00:00")
        choose(settings.loadAheadPopup, "30 s")
        XCTAssertEqual(model.list.source, .timeOfDay)
        XCTAssertEqual(model.list.dayStart, 0)
        XCTAssertEqual(model.list.loadAhead, 30)
    }

    // MARK: Mapping, layouts

    func testMappedInputsArmGoAndRestart() {
        add("one", at: 1)
        add("two", at: 2)
        XCTAssertTrue(model.isArmed)
        midi.onAction?(.cueArmed)
        XCTAssertFalse(model.isArmed)
        midi.onAction?(.cueGo)
        midi.onAction?(.cueGo)
        midi.onAction?(.cueGo)
        XCTAssertEqual(stage.names, [["one"], ["two"]])
        midi.onAction?(.restart)
        XCTAssertEqual(model.next.map(\.cue.name), ["one"])
    }

    func testTheCueListHasItsOwnMappingStoreAndAPlaceInLayouts() throws {
        XCTAssertEqual(MIDIMappingStore.forDeck(MIDIMappingStore.cueListDeck).deck, 10)
        XCTAssertEqual(MIDIAction.Category.cueList.actions, [.cueArmed, .cueGo, .restart])
        let layout = WindowLayout(cueList: NSRect(x: 1, y: 2, width: 460, height: 330))
        XCTAssertFalse(layout.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(WindowLayout.self, from: JSONEncoder().encode(layout)), layout)
    }
}
