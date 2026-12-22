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
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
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
        MIDIMappingStore.cueList.isMappingMode = false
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

        timecode.select(TimecodeSource.timeOfDay)
        lay()
        XCTAssertEqual(view.nextLabel.stringValue, "List runs on Generated")
        XCTAssertFalse(view.addButton.isEnabled)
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
        choose(editor.targetPopup, "Effects")
        choose(editor.actionPopup, "Deck 2 preset")
        XCTAssertEqual(cue(id)?.target, .effects(.deck(2)))
        XCTAssertEqual(editor.valuePopup.titleOfSelectedItem, "None")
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

    /// None of these takes the focus from the field.
    func testAPressElsewhereTakesWhatIsTyped() throws {
        let mapping = try XCTUnwrap(view.subviews.compactMap { $0 as? InputMappingButton }.first)
        let presses: [(name: String, press: () -> Void)] = [
            ("Armed", { self.view.armedButton.perform() }),
            ("Go", { self.view.goButton.perform() }),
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

    func testMappedInputsArmAndGo() {
        add("one", at: 1)
        add("two", at: 2)
        XCTAssertTrue(model.isArmed)
        midi.onAction?(.cueArmed)
        XCTAssertFalse(model.isArmed)
        midi.onAction?(.cueGo)
        midi.onAction?(.cueGo)
        midi.onAction?(.cueGo)
        XCTAssertEqual(stage.names, [["one"], ["two"]])
    }

    func testTheCueListHasItsOwnMappingStoreAndAPlaceInLayouts() throws {
        XCTAssertEqual(MIDIMappingStore.forDeck(MIDIMappingStore.cueListDeck).deck, 10)
        XCTAssertEqual(MIDIAction.Category.cueList.actions, [.cueArmed, .cueGo])
        let layout = WindowLayout(cueList: NSRect(x: 1, y: 2, width: 460, height: 330))
        XCTAssertFalse(layout.isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(WindowLayout.self, from: JSONEncoder().encode(layout)), layout)
    }
}
