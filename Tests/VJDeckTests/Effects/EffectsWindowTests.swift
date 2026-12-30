import AppKit
import Combine
import XCTest

@MainActor
final class EffectsWindowTests: XCTestCase {
    func testEffectValueFormatsAndWholeNumberEdits() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        model.add(.posterize)
        let control = try XCTUnwrap(view.rows[0].parameters.first?.control as? FXSlider)
        control.slider.floatValue = 8.6
        control.slider.sendAction(control.slider.action, to: control.slider.target)
        XCTAssertEqual(model.chain.effects[0].parameters["levels"], .slider(9))
        XCTAssertEqual(FXDefinition.posterize.parameters[0].format.text(9), "9")
        let hue = try XCTUnwrap(FXDefinition.colorAdjust.parameters.first { $0.id == "hue" })
        XCTAssertEqual(hue.format.text(-45), "-45°")
        let rotation = try XCTUnwrap(FXDefinition.transform.parameters.first { $0.id == "rotation" })
        XCTAssertEqual(rotation.format.text(90), "90°")
        let segments = try XCTUnwrap(FXDefinition.kaleidoscope.parameters.first { $0.id == "segments" })
        XCTAssertEqual(segments.format.text(8), "8")
    }

    /// A text goes out as it is typed, and its field holds the keyboard only while it is edited.
    func testTextFieldSendsWhatIsTypedAndGivesTheKeyboardBack() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 580), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        let id = model.add(.countdown)
        view.layoutSubtreeIfNeeded()
        func text() -> FXValue? { model.chain.effects.first?.parameters["text"] }
        func field() throws -> FXTextField {
            try XCTUnwrap(view.rows[0].parameters.compactMap { $0.control as? FXTextField }.first)
        }
        var edited = try field()
        XCTAssertEqual(edited.textField.stringValue, "HAPPY NEW YEAR")
        XCTAssertFalse(edited.textField.acceptsFirstResponder)
        XCTAssertGreaterThan(edited.frame.width, 200)

        /// What is typed goes out when its event is over.
        func finishEvent() {
            let finished = expectation(description: "event")
            DispatchQueue.main.async { finished.fulfill() }
            wait(for: [finished], timeout: 5)
        }
        func type(_ string: String) throws -> NSTextView {
            edited.beginEditing()
            let editor = try XCTUnwrap(edited.textField.currentEditor() as? NSTextView)
            XCTAssertTrue(window.firstResponder === editor)
            editor.insertText(string, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            finishEvent()
            return editor
        }
        for command in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:))] {
            let typed = "2027 \(command)"
            let editor = try type(typed)
            XCTAssertEqual(text(), .text(typed), "while typing")
            XCTAssertTrue(try field() === edited, "the row stays")
            editor.doCommand(by: command)
            XCTAssertFalse(window.firstResponder is NSText, "\(command) gives the keyboard back")
            XCTAssertFalse(edited.textField.acceptsFirstResponder)
            XCTAssertEqual(text(), .text(typed))
        }
        let before = text()
        try type("no").doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(text(), before, "Esc")
        XCTAssertFalse(window.firstResponder is NSText)

        _ = try type(String(repeating: "A", count: 100))
        edited.endEditing()
        XCTAssertEqual(text(), .text(String(repeating: "A", count: FXParameter.maxTextLength)))
        XCTAssertEqual(edited.textField.stringValue.count, FXParameter.maxTextLength)

        // Letters an input method is still composing.
        edited.beginEditing()
        let composing = try XCTUnwrap(edited.textField.currentEditor() as? NSTextView)
        for letter in ["ㅎ", "하", "한"] {
            composing.setMarkedText(letter, selectedRange: NSRange(location: 1, length: 0),
                                    replacementRange: composing.hasMarkedText() ? composing.markedRange()
                                        : NSRange(location: 0, length: (composing.string as NSString).length))
            finishEvent()
            XCTAssertEqual(text(), .text(letter))
        }
        XCTAssertTrue(composing.hasMarkedText(), "sending leaves the composition alone")
        XCTAssertEqual(composing.inlinePredictionType, .no, "a suggestion would show on the output")
        model.reset(id, parameter: "text")
        finishEvent()
        XCTAssertNil(text(), "the composed letters do not come back")
        edited = try field()

        // A control waiting for its input would learn the first key.
        let midi = model.engine.midi
        midi.store.pendingEffect = FXMappingTarget(scope: .master, kindID: "countdown", number: 1, control: .on)
        edited.beginEditing()
        XCTAssertNil(midi.store.pendingEffect)
        edited.endEditing()

        // A reset rebuilds the row under the field being edited.
        _ = try type("GONE")
        model.reset(id, parameter: "text")
        XCTAssertNil(text())
        XCTAssertFalse(window.firstResponder is NSText)
        edited = try field()
        XCTAssertEqual(edited.textField.stringValue, "HAPPY NEW YEAR")

        // Set elsewhere.
        model.update(id) { $0.parameters["text"] = .text("BYE") }
        view.showChainValues()
        XCTAssertEqual(edited.textField.stringValue, "BYE")
    }

    /// Title starts a new line at Option-Return. The field stays on one line.
    func testLineBreaksShowAsASignInTheField() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 580), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        let id = model.add(.title)
        view.layoutSubtreeIfNeeded()
        func text() -> FXValue? { model.chain.effects.first?.parameters["text"] }
        func finishEvent() {
            let finished = expectation(description: "event")
            DispatchQueue.main.async { finished.fulfill() }
            wait(for: [finished], timeout: 5)
        }
        let field = try XCTUnwrap(view.rows[0].parameters.compactMap { $0.control as? FXTextField }.first)
        field.beginEditing()
        let editor = try XCTUnwrap(field.textField.currentEditor() as? NSTextView)
        editor.insertText("DJ", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        editor.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        editor.insertText("LIVE", replacementRange: editor.selectedRange())
        finishEvent()
        XCTAssertEqual(text(), .text("DJ\nLIVE"))
        XCTAssertEqual(editor.string, "DJ⏎LIVE")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(field.textField.stringValue, "DJ⏎LIVE")
        XCTAssertEqual(text(), .text("DJ\nLIVE"))
        model.update(id) { $0.parameters["text"] = .text("A\nB") }
        view.showChainValues()
        XCTAssertEqual(field.textField.stringValue, "A⏎B")
        field.beginEditing()
        (field.textField.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(text(), .text("A\nB"), "Esc")
    }

    /// A time of day goes out once it is typed, written out, and only when it is one.
    func testTimeFieldSendsATimeOnceItIsTyped() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 580), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        let id = model.add(.timeLeft)
        view.layoutSubtreeIfNeeded()
        func until() -> FXValue? { model.chain.effects.first?.parameters["until"] }
        func field() throws -> FXTextField {
            try XCTUnwrap(view.rows[0].parameters.compactMap { $0.control as? FXTextField }.first)
        }
        func type(_ string: String) throws -> NSTextView {
            let field = try field()
            field.beginEditing()
            let editor = try XCTUnwrap(field.textField.currentEditor() as? NSTextView)
            editor.insertText(string, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            let finished = expectation(description: "event")
            DispatchQueue.main.async { finished.fulfill() }
            wait(for: [finished], timeout: 5)
            return editor
        }
        XCTAssertEqual(try field().textField.stringValue, "00:00:00")
        let editor = try type("1830")
        XCTAssertNil(until(), "while typing")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(until(), .text("18:30:00"))
        XCTAssertEqual(try field().textField.stringValue, "18:30:00")
        for (typed, command) in [("25:00", #selector(NSResponder.insertNewline(_:))), ("", #selector(NSResponder.insertTab(_:))),
                                 ("19:00", #selector(NSResponder.cancelOperation(_:)))] {
            try type(typed).doCommand(by: command)
            XCTAssertEqual(until(), .text("18:30:00"), typed)
            XCTAssertEqual(try field().textField.stringValue, "18:30:00", typed)
        }
        // Another window was clicked.
        _ = try type("2359")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertEqual(until(), .text("23:59:00"))
        XCTAssertFalse(try field().isEditing)
        // A reset rebuilds the row under the field being edited.
        _ = try type("20:00")
        model.reset(id, parameter: "until")
        XCTAssertNil(until())
        XCTAssertEqual(try field().textField.stringValue, "00:00:00")

        model.update(id) { $0.parameters["until"] = .text("07:15:30") }
        view.showChainValues()
        XCTAssertEqual(try field().textField.stringValue, "07:15:30")
    }

    /// The window saves whether it is open and where. At launch it comes back there on the Master
    /// tab, and a user close forgets it.
    func testWindowStateSavesAndRestores() throws {
        let key = EffectsWindowController.stateKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first, "No screen to place the window on")
        let frame = NSRect(x: screen.visibleFrame.minX + 50, y: screen.visibleFrame.minY + 50, width: 460, height: 520)
        let controller = EffectsWindowController(engine: FXMappingEngine(master: MasterOutputViewModel(),
                                                                         liveInputsEnabled: false))
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }

        UserDefaults.standard.removeObject(forKey: key)
        controller.restoreIfNeeded()
        XCTAssertFalse(window.isVisible, "Closed at the last quit, it stays closed")

        SavedWindowFrame.store(frame, forKey: key)
        controller.restoreIfNeeded()
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(controller.model.selection, .master)

        let moved = frame.offsetBy(dx: 20, dy: 10)
        window.setFrame(moved, display: false)
        controller.saveState()
        XCTAssertEqual(SavedWindowFrame.load(forKey: key), moved)

        // The controller's recorder saves the close, so it must outlive it.
        withExtendedLifetime(controller) {
            window.close()
            waitUntilForgotten(key)
        }
        XCTAssertNil(UserDefaults.standard.object(forKey: key), "Closed by the user, it does not reopen")
    }

    /// A late move notice from the window server can put the save of a close off by `WindowStateRecorder.settleDelay`.
    private func waitUntilForgotten(_ key: String) {
        let deadline = Date().addingTimeInterval(2)
        repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        while UserDefaults.standard.object(forKey: key) != nil && Date() < deadline
    }

    /// The selected tab is saved with the open window and comes back at launch, or Master when its
    /// deck did not come back.
    func testWindowRestoresItsTab() throws {
        let keys = [EffectsWindowController.stateKey, EffectsWindowController.tabKey]
        let saved = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        let previousDecks = PlaylistViewModel.shared.activeDecks
        let player = PlayerViewModel()
        defer {
            for (key, value) in saved {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
            PlaylistViewModel.shared.activeDecks = previousDecks
            player.cleanup()
        }
        PlaylistViewModel.shared.activeDecks = [2: player]
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first, "No screen to place the window on")
        let frame = NSRect(x: screen.visibleFrame.minX + 50, y: screen.visibleFrame.minY + 50, width: 460, height: 520)
        func makeController() -> EffectsWindowController {
            EffectsWindowController(engine: FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false))
        }

        let opened = makeController()
        let openedWindow = try XCTUnwrap(opened.window)
        defer { openedWindow.close() }
        func savedTab() -> String? {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            return UserDefaults.standard.string(forKey: EffectsWindowController.tabKey)
        }
        withExtendedLifetime(opened) {
            opened.show(for: 2)
            XCTAssertEqual(savedTab(), FXScope.deck(2).path)
            // Nothing but the tab changes: the window's open save has already run.
            opened.model.select(.master)
            XCTAssertEqual(savedTab(), FXScope.master.path, "A tab change is saved while the window is open")
            opened.model.select(.deck(2))
            XCTAssertEqual(savedTab(), FXScope.deck(2).path)
            // The deck closes: the window falls back to another tab and saves it.
            PlaylistViewModel.shared.activeDecks = [:]
            XCTAssertEqual(opened.model.selection, .master)
            XCTAssertEqual(savedTab(), FXScope.master.path)
            PlaylistViewModel.shared.activeDecks = [2: player]
        }
        withExtendedLifetime(opened) {
            openedWindow.close()
            waitUntilForgotten(EffectsWindowController.tabKey)
        }
        XCTAssertNil(UserDefaults.standard.object(forKey: EffectsWindowController.tabKey),
                     "Closed by the user, it forgets its tab with its place")

        SavedWindowFrame.store(frame, forKey: EffectsWindowController.stateKey)
        UserDefaults.standard.set(FXScope.deck(2).path, forKey: EffectsWindowController.tabKey)
        let restored = makeController()
        let restoredWindow = try XCTUnwrap(restored.window)
        defer { restoredWindow.close() }
        restored.restoreIfNeeded()
        XCTAssertEqual(restored.model.selection, .deck(2))

        UserDefaults.standard.set(FXScope.deck(3).path, forKey: EffectsWindowController.tabKey)
        let deckGone = makeController()
        let deckGoneWindow = try XCTUnwrap(deckGone.window)
        defer { deckGoneWindow.close() }
        deckGone.restoreIfNeeded()
        XCTAssertEqual(deckGone.model.selection, .master)
    }

    /// A layout preset opens the window on its tab, moves it while it is open, and closes it.
    func testLayoutOpensMovesAndClosesTheWindow() throws {
        let keys = [EffectsWindowController.stateKey, EffectsWindowController.tabKey]
        let saved = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        let previousDecks = PlaylistViewModel.shared.activeDecks
        let player = PlayerViewModel()
        defer {
            for (key, value) in saved {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
            PlaylistViewModel.shared.activeDecks = previousDecks
            player.cleanup()
        }
        PlaylistViewModel.shared.activeDecks = [2: player]
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first, "No screen to place the window on")
        let frame = NSRect(x: screen.visibleFrame.minX + 50, y: screen.visibleFrame.minY + 50, width: 460, height: 520)
        let controller = EffectsWindowController(engine: FXMappingEngine(master: MasterOutputViewModel(),
                                                                         liveInputsEnabled: false))
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }

        withExtendedLifetime(controller) {
            XCTAssertNil(controller.layoutFrame, "A closed window has no frame in a layout")
            controller.applyLayout(frame: frame, tab: FXScope.deck(2).path)
            XCTAssertTrue(window.isVisible)
            XCTAssertEqual(window.frame, frame)
            XCTAssertEqual(controller.model.selection, .deck(2))
            XCTAssertEqual(controller.layoutFrame, frame)

            let moved = frame.offsetBy(dx: 30, dy: 20)
            controller.applyLayout(frame: moved, tab: FXScope.master.path)
            XCTAssertEqual(window.frame, moved)
            XCTAssertEqual(controller.model.selection, .master)

            // A frame on a display that is gone moves the open window to its usual place.
            controller.applyLayout(frame: NSRect(x: -100_000, y: -100_000, width: 460, height: 520), tab: nil)
            XCTAssertNotEqual(window.frame, moved)
            XCTAssertTrue(SavedWindowFrame.isOnScreen(window.frame))

            controller.applyLayout(frame: nil, tab: nil)
            XCTAssertFalse(window.isVisible)
            XCTAssertNil(controller.layoutFrame)

            // Closed in a corner, it reopens at its usual place for a frame on a display that is gone.
            let corner = NSRect(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY, width: 460, height: 520)
            window.setFrame(corner, display: false)
            controller.applyLayout(frame: NSRect(x: -100_000, y: -100_000, width: 460, height: 520), tab: nil)
            XCTAssertTrue(window.isVisible)
            XCTAssertNotEqual(window.frame.origin, corner.origin)
            XCTAssertTrue(SavedWindowFrame.isOnScreen(window.frame))
        }
    }

    /// On/Off toggles the chain's value, which a mapping may have changed since the row showed it.
    func testOnOffTogglesTheLiveValue() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        model.add(.invert)
        let id = try XCTUnwrap(model.chain.effects.first?.id)
        model.update(id) { $0.enabled = false }
        XCTAssertTrue(view.rows[0].isOn, "the row has not shown it yet")
        view.rows[0].enabled.performClick(nil)
        XCTAssertEqual(model.chain.effects.first?.enabled, true)
        XCTAssertTrue(view.rows[0].isOn)
    }

    /// The compact list: at the narrowest window each effect keeps its controls
    /// on its one line, in order, and leaves its name room.
    func testRowControlsStayOnOneLineAtTheMinimumWidth() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        let minimum = EffectsWindowController.minimumContentSize
        view.setFrameSize(NSSize(width: minimum.width, height: 300))
        model.add(.kaleidoscope)
        model.add(.glow)
        model.add(.kaleidoscope)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.rows.map(\.isStriped), [false, true, false], "every other row is shaded")
        XCTAssertTrue(view.rows.contains { $0.titleText == "Kaleidoscope 2" })
        for row in view.rows {
            XCTAssertEqual(row.frame.width, minimum.width)
            let line = [row.disclosure.frame, row.enabled.frame, row.mix.frame, row.blend.frame]
            for (left, right) in zip(line, line.dropFirst()) { XCTAssertLessThanOrEqual(left.maxX, right.minX) }
            XCTAssertTrue(line.allSatisfy { $0.minY >= 0 && $0.maxY <= FXLook.rowHeight })
            XCTAssertLessThanOrEqual(row.blend.frame.maxX, minimum.width - FXLook.padding)
            row.layoutSubtreeIfNeeded()
            row.subviews.forEach { $0.layoutSubtreeIfNeeded() }
            XCTAssertGreaterThanOrEqual(row.titleWidths.room, row.titleWidths.text, "room for “\(row.titleText)”")
        }
    }

    /// Every blend mode's name fits its pop-up, in an effect's row and a layer's.
    func testBlendModeNamesAreNotCutOff() throws {
        let view = EffectsWindowView(model: EffectsViewModel(master: MasterOutputViewModel()))
        view.setFrameSize(NSSize(width: EffectsWindowController.minimumContentSize.width, height: 300))
        view.model.add(.invert)
        view.layoutSubtreeIfNeeded()
        let layer = MasterLayerRowView(frame: NSRect(x: 0, y: 0, width: LayersWindowController.minimumContentSize.width,
                                                     height: MasterLayerRowView.rowHeight))
        layer.layoutSubtreeIfNeeded()
        for popup in [try XCTUnwrap(view.rows.first).blend, layer.blendPopup] {
            let cell = try XCTUnwrap(popup.effectsCell)
            XCTAssertEqual(popup.itemTitles.count, 11)
            for title in popup.itemTitles {
                let needed = (title as NSString).size(withAttributes: [.font: cell.titleFont]).width
                XCTAssertGreaterThanOrEqual(cell.titleTextRect(in: popup.bounds).width, needed, title)
            }
        }
    }

    /// The title sits beside the traffic lights, as in the other windows, with the preset
    /// pull-down and the buttons after it and the tabs in the row below. Free space in both
    /// rows moves the window.
    func testTitleSitsBesideTheTrafficLightsAboveTheTabs() throws {
        let previous = PlaylistViewModel.shared.activeDecks
        let decks = (1...4).map { _ in PlayerViewModel() }
        PlaylistViewModel.shared.activeDecks = Dictionary(uniqueKeysWithValues: zip(1...4, decks))
        let controller = EffectsWindowController(engine: FXMappingEngine(master: MasterOutputViewModel(),
                                                                         liveInputsEnabled: false))
        let window = try XCTUnwrap(controller.window)
        defer {
            window.close()
            PlaylistViewModel.shared.activeDecks = previous
            decks.forEach { $0.cleanup() }
        }
        let view = try XCTUnwrap(window.contentView as? EffectsWindowView)
        let frameView = try XCTUnwrap(view.superview)
        func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
        let tabs = descendants(view).compactMap { $0 as? FXTabButton }
        XCTAssertEqual(tabs.map(\.scope.title), ["Deck 1", "Deck 2", "Deck 3", "Deck 4", "Master"])
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        let minimize = try XCTUnwrap(window.standardWindowButton(.miniaturizeButton))
        XCTAssertTrue(zoom.isHidden, "no window uses the zoom button")
        func inWindow(_ view: NSView) -> NSRect {
            frameView.layoutSubtreeIfNeeded()
            return view.convert(view.bounds, to: nil)
        }
        window.setContentSize(EffectsWindowController.minimumContentSize)
        XCTAssertEqual(view.titleLabel.stringValue, "Effects")
        XCTAssertGreaterThan(inWindow(view.titleLabel).minX, inWindow(minimize).maxX)
        XCTAssertGreaterThan(inWindow(view.presets).minX, inWindow(view.titleLabel).maxX)
        XCTAssertLessThan(inWindow(view.presets).maxX, inWindow(view.add).minX)
        XCTAssertLessThanOrEqual(inWindow(view.mapping).maxX, window.frame.width)
        XCTAssertLessThanOrEqual(inWindow(tabs[4]).maxX, window.frame.width - FXLook.padding)
        XCTAssertFalse(tabs.contains(where: \.isShort), "four decks and Master keep their full titles")

        for width: CGFloat in [400, 443, 900] {
            window.setContentSize(NSSize(width: width, height: 580))
            XCTAssertEqual(inWindow(tabs[0]).minX, FXLook.padding + 2, "the tabs fill the row")
            XCTAssertEqual(inWindow(tabs[4]).maxX, width - FXLook.padding - 2, "the tabs fill the row")
            let widths = tabs.map(\.frame.width)
            XCTAssertLessThanOrEqual(try XCTUnwrap(widths.max()) - XCTUnwrap(widths.min()), 1)
        }

        window.setContentSize(NSSize(width: 440, height: 580))
        let title = inWindow(view.titleLabel)
        let first = inWindow(tabs[0])
        let last = inWindow(tabs[4])
        XCTAssertEqual(title.midY, inWindow(minimize).midY, accuracy: 2)
        XCTAssertLessThan(first.maxY, title.minY, "the tabs are under the title")
        let hit = try XCTUnwrap(frameView.hitTest(NSPoint(x: first.midX, y: first.midY)))
        XCTAssertTrue(hit === tabs[0] || hit.isDescendant(of: tabs[0]), "\(hit)")

        // The title, the free space between the preset pull-down and Add, the gap between the rows
        // and the margin after the tabs reach the view, which moves the window from the header only.
        let presets = inWindow(view.presets)
        let add = inWindow(view.add)
        for point in [NSPoint(x: title.midX, y: title.midY),
                      NSPoint(x: (presets.maxX + add.minX) / 2, y: presets.midY),
                      NSPoint(x: presets.midX, y: (first.maxY + presets.minY) / 2),
                      NSPoint(x: (last.maxX + window.frame.width) / 2, y: last.midY)] {
            XCTAssertTrue(frameView.hitTest(point) === view, "\(String(describing: frameView.hitTest(point)))")
            XCTAssertTrue(view.isInHeader(view.convert(point, from: nil)))
        }
        XCTAssertFalse(view.isInHeader(view.convert(NSPoint(x: presets.midX, y: first.minY - 20), from: nil)))

        // Like the title bar, the header takes the first click on an inactive window, so
        // coming from another app it moves the window at once. The list does not.
        func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let gap = NSPoint(x: (presets.maxX + add.minX) / 2, y: presets.midY)
        let listPoint = NSPoint(x: presets.midX, y: first.minY - 20)
        XCTAssertTrue(view.acceptsFirstMouse(for: try mouse(.leftMouseDown, at: gap)))
        XCTAssertFalse(view.acceptsFirstMouse(for: try mouse(.leftMouseDown, at: listPoint)))

        // A drag from the gap moves the window with the mouse until the button comes up.
        // Each event's location is in the window as it stood when the event came.
        let start = window.frame.origin
        view.mouseDown(with: try mouse(.leftMouseDown, at: gap))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: NSPoint(x: gap.x + 30, y: gap.y - 20)))
        XCTAssertEqual(window.frame.origin, NSPoint(x: start.x + 30, y: start.y - 20))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: NSPoint(x: gap.x + 5, y: gap.y)))
        XCTAssertEqual(window.frame.origin, NSPoint(x: start.x + 35, y: start.y - 20))
        view.mouseUp(with: try mouse(.leftMouseUp, at: gap))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: NSPoint(x: gap.x + 40, y: gap.y)))
        XCTAssertEqual(window.frame.origin, NSPoint(x: start.x + 35, y: start.y - 20))
        // The list does not move it, even after a header press whose release never came.
        view.mouseDown(with: try mouse(.leftMouseDown, at: gap))
        view.mouseDown(with: try mouse(.leftMouseDown, at: listPoint))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: NSPoint(x: listPoint.x + 40, y: listPoint.y)))
        XCTAssertEqual(window.frame.origin, NSPoint(x: start.x + 35, y: start.y - 20))
    }

    func testColorsSampledFromAScreenKeepItsValues() throws {
        // Deck previews show texture values unconverted, so a color sampled in
        // a screen's color space is stored as is. Any other is converted to sRGB.
        let p3Data = try XCTUnwrap(NSColorSpace.displayP3.iccProfileData)
        let screen = try XCTUnwrap(NSColorSpace(iccProfileData: p3Data))
        let sampled = NSColor(colorSpace: screen, components: [0, 0.694, 0.251, 1], count: 4)
        let kept = try XCTUnwrap(FXParameterView.values(of: sampled, screens: [screen]))
        XCTAssertEqual(kept.y, 0.694, accuracy: 1e-6)
        XCTAssertEqual(kept.z, 0.251, accuracy: 1e-6)
        let converted = try XCTUnwrap(FXParameterView.values(of: sampled, screens: [.sRGB]))
        XCTAssertEqual(converted.z, 0.159, accuracy: 0.01)
        let srgb = try XCTUnwrap(FXParameterView.values(of: NSColor(srgbRed: 0.9, green: 0.35, blue: 0.15, alpha: 1),
                                                        screens: [screen]))
        XCTAssertEqual(srgb, SIMD4(0.9, 0.35, 0.15, 1))
        XCTAssertNotNil(FXParameterView.values(of: .controlAccentColor), "a catalog color is converted, not read")
        if let main = NSScreen.main?.colorSpace {
            let onScreen = NSColor(colorSpace: main, components: [0.2, 0.6, 0.3, 1], count: 4)
            XCTAssertEqual(try XCTUnwrap(FXParameterView.values(of: onScreen)).y, 0.6, accuracy: 1e-6)
        }
    }

    func testColorReadoutTellsAClearColorFromBlack() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        for (color, title, duotone) in [(NSColor.clear, "None", "#000000"), (.black, "#000000", "#000000"),
                                        (NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5), "#FF0000 50%", "#FF0000")] {
            for (definition, expected) in [(FXDefinition.title, title), (.duotone, duotone)] {
                let id = model.add(definition)
                view.layoutSubtreeIfNeeded()
                let parameter = try XCTUnwrap(view.rows[0].parameters.first { $0.control is NSColorWell })
                let well = try XCTUnwrap(parameter.control as? NSColorWell)
                well.color = color
                well.sendAction(well.action, to: well.target)
                XCTAssertEqual(parameter.readoutText, expected, definition.id)
                model.remove(id)
            }
        }
    }

    func testControlsEditTheDeckAndClosingKeepsItsChain() throws {
        let previous = PlaylistViewModel.shared.activeDecks
        let first = PlayerViewModel()
        let second = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks = [1: first, 2: second]
        let master = MasterOutputViewModel()
        let controller = EffectsWindowController(engine: FXMappingEngine(master: master, liveInputsEnabled: false))
        let window = try XCTUnwrap(controller.window)
        defer {
            window.close()
            PlaylistViewModel.shared.activeDecks = previous
            first.cleanup()
            second.cleanup()
        }
        controller.show(for: 1)
        let view = try XCTUnwrap(window.contentView as? EffectsWindowView)
        let model = controller.model
        XCTAssertEqual(model.selection, .deck(1))
        view.add.performClick(nil)
        XCTAssertEqual(view.picker?.isShown, true)
        let picker = try XCTUnwrap(view.picker?.contentViewController as? FXPicker)
        let search = picker.searchField
        search.stringValue = "inv"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(picker.visible.map(\.id), ["invert"])
        XCTAssertTrue(picker.control(search, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(view.picker?.isShown, false, "adding closes the picker")
        let firstID = try XCTUnwrap(model.chain.effects.first?.id)
        XCTAssertEqual(model.chain.effects.first?.kindID, "invert")
        let channel = try XCTUnwrap(view.rows[0].parameters.first?.control as? NSPopUpButton)
        XCTAssertEqual(channel.titleOfSelectedItem, "RGB")
        channel.selectItem(withTitle: "Luma only")
        channel.sendAction(channel.action, to: channel.target)
        XCTAssertEqual(model.chain.effects[0].parameters["channel"], .dropdown("Luma only"))
        model.toggleDisclosure(firstID)

        let duotoneID = model.add(.duotone)
        let tileID = model.add(.tile)
        let transformID = model.add(.transform)

        let row = view.rows[0]
        row.mix.slider.floatValue = 0.75
        row.mix.slider.sendAction(row.mix.slider.action, to: row.mix.slider.target)
        XCTAssertEqual(first.fxChain.effects[0].mix, 0.75)
        XCTAssertTrue(view.rows[0] === row)

        // Color well via Duotone
        let well = try XCTUnwrap(view.rows[1].parameters[0].control as? NSColorWell)
        well.color = NSColor(srgbRed: 0.9, green: 0.35, blue: 0.15, alpha: 1)
        well.sendAction(well.action, to: well.target)
        XCTAssertEqual(first.fxChain.effects[1].parameters["shadows"], .color(SIMD4(0.9, 0.35, 0.15, 1)))
        view.rows[1].enabled.performClick(nil)
        XCTAssertFalse(first.fxChain.effects[1].enabled)
        let blend = view.rows[1].blend
        blend.selectItem(withTitle: "Screen")
        blend.sendAction(blend.action, to: blend.target)
        XCTAssertEqual(first.fxChain.effects[1].blendMode, .screen)
        model.toggleDisclosure(duotoneID)

        // Toggle + integer slider via Tile
        let cols = try XCTUnwrap(view.rows[2].parameters[0].control as? FXSlider).slider
        cols.floatValue = 3.6
        cols.sendAction(cols.action, to: cols.target)
        let mirrorToggle = try XCTUnwrap(view.rows[2].parameters[2].control as? NSButton)
        mirrorToggle.performClick(nil)
        XCTAssertEqual(first.fxChain.effects[2].parameters["columns"], .slider(4))
        XCTAssertEqual(first.fxChain.effects[2].parameters["mirror"], .toggle(true))
        model.toggleDisclosure(tileID)

        // Disclosure + XY pad + slider via Transform
        view.rows[3].disclosure.performClick(nil)
        XCTAssertTrue(view.rows[3].parameters.isEmpty)
        view.rows[3].disclosure.performClick(nil)
        let controls = view.rows[3].parameters.map(\.control)
        XCTAssertEqual(controls.count, 3)
        let pad = try XCTUnwrap(controls[0] as? FXPointPad)
        let scaleSlider = try XCTUnwrap(controls[1] as? FXSlider).slider
        scaleSlider.floatValue = 1.5
        scaleSlider.sendAction(scaleSlider.action, to: scaleSlider.target)
        let rotSlider = try XCTUnwrap(controls[2] as? FXSlider).slider
        rotSlider.floatValue = 45
        rotSlider.sendAction(rotSlider.action, to: rotSlider.target)
        window.displayIfNeeded()
        view.layoutSubtreeIfNeeded()
        let location = pad.convert(NSPoint(x: pad.bounds.width * 0.65, y: pad.bounds.height * 0.4), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        pad.mouseDown(with: click)
        let values = first.fxChain.effects[3].parameters
        XCTAssertEqual(values["position"], .point(SIMD2(0.65, 0.4)))
        XCTAssertEqual(values["scale"], .slider(1.5))
        XCTAssertEqual(values["rotation"], .slider(45))
        XCTAssertTrue(master.fxChain.effects.isEmpty)
        XCTAssertTrue(second.fxChain.effects.isEmpty)

        // Contextual reset of one parameter preserves sibling parameters.
        let reset = try XCTUnwrap(view.rows[3].parameters[1].menu?.items.first)
        _ = (reset.target as? NSObject)?.perform(reset.action)
        XCTAssertNil(first.fxChain.effects[3].parameters["scale"])
        XCTAssertEqual(first.fxChain.effects[3].parameters["rotation"], .slider(45))

        view.layoutSubtreeIfNeeded()
        let grip = try XCTUnwrap(view.rows[0].hitTest(NSPoint(x: view.rows[0].frame.minX + 39,
                                                            y: view.rows[0].frame.midY)))
        func event(_ type: NSEvent.EventType, row: Int) throws -> NSEvent {
            let point = view.rows[row].convert(NSPoint(x: 39, y: 34), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        grip.mouseDown(with: try event(.leftMouseDown, row: 0))
        grip.mouseDragged(with: try event(.leftMouseDragged, row: 1))
        grip.mouseUp(with: try event(.leftMouseUp, row: 1))
        window.close()
        XCTAssertEqual(first.fxChain.effects[1].id, firstID)
        XCTAssertEqual(first.fxChain.steps.count, 3)
        controller.show(for: 2)
        XCTAssertTrue(controller.window === window)
        XCTAssertEqual(model.selection, .deck(2))
        XCTAssertTrue(view.rows.isEmpty)
        controller.show(for: 1)
        XCTAssertEqual(view.rows.last?.id, transformID)
    }

    // MARK: - Automation (#130)

    /// ∿ covers Mix and the sliders and point axes that can move, and never shows with input mapping.
    func testAutomationModeMarksControlsThatCanMoveAndLeavesWithInputMapping() throws {
        let engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false)
        defer { engine.midi.cancelMapping() }
        let model = EffectsViewModel(engine: engine)
        let view = EffectsWindowView(model: model)
        model.add(.blur)
        model.add(.transform)
        model.add(.echo)
        XCTAssertTrue(view.rows[0].automationMarkers.isEmpty, "nothing until the mode is on")

        view.automate.onPress()
        XCTAssertTrue(model.isAutomating)
        XCTAssertTrue(view.automate.isActive)
        for row in view.rows {
            let effect = try XCTUnwrap(model.chain.effects.first { $0.id == row.id })
            XCTAssertEqual(row.automationMarkers.map(\.control), [.on, .mix])
            XCTAssertEqual(row.automationMarkers.map(\.isHidden), [false, false])
            for parameter in row.parameters {
                for marker in parameter.automationMarkers {
                    XCTAssertTrue(effect.definition.canAutomate(marker.control)
                                  || effect.definition.patternCount(marker.control) != nil
                                  || effect.definition.beatChoices(marker.control) != nil, "\(marker.control)")
                    XCTAssertFalse(marker.isHidden)
                }
            }
        }
        let transform = view.rows[1].parameters.flatMap(\.automationMarkers).map(\.control)
        XCTAssertTrue(transform.contains(.axis("position", .x)))
        XCTAssertTrue(transform.contains(.axis("position", .y)))
        XCTAssertTrue(view.rows[2].parameters.flatMap(\.automationMarkers).contains { $0.control == .parameter("interval") })

        // A marker opens its control's settings.
        var opened: (UUID, FXControl)?
        model.openAutomation = { id, control, _ in opened = (id, control) }
        view.rows[0].parameters[0].automationMarkers.first?.onPress()
        XCTAssertEqual(opened?.0, model.chain.effects[0].id)
        XCTAssertEqual(opened?.1, .parameter("radius"))

        // Input mapping mode turns it off, and turning it on cancels input mapping.
        engine.midi.toggleMappingMode()
        XCTAssertFalse(model.isAutomating)
        XCTAssertFalse(view.automate.isActive)
        XCTAssertEqual(view.rows[0].automationMarkers.map(\.isHidden), [true, true])
        model.setAutomating(true)
        XCTAssertFalse(engine.midi.isMappingMode)
        XCTAssertTrue(model.isAutomating)
    }

    /// The marker of a control that an LFO moves shows its graph; Random, the sound and Off have none.
    func testAutomationMarkersShowTheGraphOfTheLFO() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        let id = model.add(.blur)
        view.automate.onPress()
        let marker = try XCTUnwrap(view.rows[0].automationMarkers.last)
        XCTAssertNil(marker.graph)
        var drawing = FXDrawnShape(.ramp)
        drawing.movePoint(0, to: 0, 0.4)
        func graph(_ change: @escaping (inout FXAutomation?) -> Void) -> FXDrawnShape? {
            model.setAutomation(id, .mix, change)
            view.showChainValues()
            return marker.graph
        }
        XCTAssertEqual(graph { $0 = FXAutomation(drawing: drawing) }, drawing)
        XCTAssertNil(graph { $0?.shape = .random })
        XCTAssertNil(graph { $0?.shape = .low })
        XCTAssertEqual(graph { $0?.shape = .wave }, FXDrawnShape(.wave))
        XCTAssertNil(graph { $0?.isOn = false })
    }

    /// The settings: a source turns it on, Off keeps what it was, and the row shows it.
    func testAutomationSettingsEditTheChain() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        model.add(.blur)
        let id = model.chain.effects[0].id
        let radius = FXControl.parameter("radius")
        let popover = FXAutomationPopover(model: model, effect: id, control: radius,
                                          target: FXMappingTarget(scope: .master, kindID: "blur", number: 1, control: radius))
        popover.loadViewIfNeeded()
        func pick(_ source: FXAutomationPopover.Source) throws {
            popover.sources.changed(try XCTUnwrap(FXAutomationPopover.Source.allCases.firstIndex(of: source)))
        }
        var source: FXAutomationPopover.Source? { popover.sources.selected.map { FXAutomationPopover.Source.allCases[$0] } }
        let slider = try XCTUnwrap(view.rows[0].parameters[0].control as? FXSlider)
        XCTAssertFalse(slider.isAutomated)
        XCTAssertEqual(source, .off)
        try pick(.off)
        XCTAssertNil(model.automation(id, radius))
        XCTAssertFalse(popover.move.isEnabled)

        try pick(.lfo)
        XCTAssertEqual(model.automation(id, radius), FXAutomation(shape: .pulse))
        popover.presets.picked(.wave)
        XCTAssertEqual(model.automation(id, radius), FXAutomation(shape: .wave))
        XCTAssertTrue(slider.isAutomated)
        XCTAssertTrue(view.rows[0].isAutomated)
        XCTAssertEqual(popover.presets.makeMenu().items.map(\.title), ["Pulse", "Wave", "Ramp", "Gate", "Custom"])
        XCTAssertEqual(popover.presets.makeMenu().items.map(\.state), [.off, .on, .off, .off, .off])
        // Each has its outline beside the name, which takes up room in the menu.
        let menu = popover.presets.makeMenu(), width = menu.size.width
        menu.items.forEach { $0.image = nil }
        XCTAssertGreaterThan(width, menu.size.width + 30)
        model.setAutomation(id, radius) { $0?.every = 4; $0?.depth = 0.2 }
        try pick(.off)
        XCTAssertEqual(model.automation(id, radius), FXAutomation(shape: .wave, every: 4, depth: 0.2, isOn: false))
        XCTAssertFalse(slider.isAutomated, "off shows no band")
        XCTAssertFalse(popover.graph.isHidden, "and still what it would turn on")
        popover.presets.picked(.gate)
        XCTAssertEqual(model.automation(id, radius), FXAutomation(shape: .gate, every: 4, depth: 0.2))
        XCTAssertEqual(model.chain.steps.first?.automations.count, 1, "the live chain moves it")

        // Drawing makes it a shape of its own, which Random and the sound leave alone.
        var drawing = popover.graph.shape
        drawing.moveJump(1, to: 0.25)
        popover.graph.drawn(drawing, true)
        XCTAssertEqual(model.automation(id, radius), FXAutomation(drawing: drawing, every: 4, depth: 0.2))
        XCTAssertEqual(popover.presets.makeMenu().items.map(\.state), [.off, .off, .off, .off, .on])
        XCTAssertNil(popover.presets.makeMenu().items[4].submenu, "drawn nowhere else")
        try pick(.random)
        XCTAssertEqual(model.automation(id, radius)?.shape, .random)
        XCTAssertFalse(popover.steps.isHidden)
        XCTAssertTrue(popover.graph.isHidden)
        try pick(.lfo)
        XCTAssertEqual(model.automation(id, radius)?.drawing, drawing)
        XCTAssertFalse(popover.graph.isHidden)

        // Where it moves from the set value.
        XCTAssertEqual(popover.move.selected, 1)
        popover.move.changed(2)
        XCTAssertEqual(model.automation(id, radius)?.move, .down)

        // A band of the sound (#131) keeps the period for later and has a fall in its place.
        XCTAssertFalse(popover.every.isHidden)
        XCTAssertTrue(popover.fall.isHidden)
        try pick(.sound)
        XCTAssertEqual(source, .sound)
        XCTAssertEqual(model.automation(id, radius)?.shape, .low)
        XCTAssertEqual(model.automation(id, radius)?.move, .down)
        XCTAssertFalse(popover.bands.isHidden)
        XCTAssertTrue(popover.every.isHidden)
        XCTAssertFalse(popover.fall.isHidden)
        XCTAssertEqual(popover.fall.selected, 1)
        popover.fall.changed(0)
        XCTAssertEqual(model.automation(id, radius)?.fall, .fast)
        popover.bands.picked(.high)
        XCTAssertEqual(model.automation(id, radius)?.shape, .high)
        XCTAssertTrue(view.rows[0].isAutomated)
        XCTAssertTrue(model.chain.hearsSound)
        try pick(.off)
        XCTAssertFalse(popover.fall.isHidden, "Off keeps the band's settings in view")
        XCTAssertFalse(model.chain.hearsSound)
        try pick(.lfo)
        XCTAssertEqual(model.automation(id, radius)?.drawing, drawing)
        try pick(.sound)
        XCTAssertEqual(model.automation(id, radius)?.shape, .high, "the band it was on")
        popover.presets.picked(.pulse)
        XCTAssertEqual(model.automation(id, radius), FXAutomation(shape: .pulse, every: 4, fall: .fast, depth: 0.2, move: .down))
        XCTAssertFalse(popover.every.isHidden)

        // A drag that goes on after OSC turned it off leaves it off.
        model.setAutomation(id, radius) { $0?.isOn = false }
        popover.graph.drawn(drawing, false)
        XCTAssertEqual(model.automation(id, radius)?.isOn, false)
        XCTAssertEqual(model.automation(id, radius)?.drawing, drawing)
        popover.graph.drawn(FXDrawnShape(.ramp), true)
        XCTAssertEqual(model.automation(id, radius)?.isOn, true)

        // Controls that cannot move are refused.
        model.setAutomation(id, .on) { $0 = FXAutomation(shape: .pulse) }
        XCTAssertNil(model.automation(id, .on))
    }

    /// Custom in the preset menu lists the shapes drawn for other controls by tab, effect and
    /// control. Picking one shares it until Unlink.
    func testAShapeDrawnElsewhereCanBeShared() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let player = PlayerViewModel()
        defer { player.cleanup() }
        model.updateDecks([1: player])
        var pulse = FXDrawnShape(.pulse), gate = FXDrawnShape(.gate), edited = FXDrawnShape(.ramp)
        pulse.movePoint(1, to: 1, 0.3)
        gate.moveJump(1, to: 0.25)
        edited.movePoint(0, to: 0, 0.4)
        let radius = FXControl.parameter("radius")

        model.select(.deck(1))
        let onDeck = model.add(.blur)
        model.setAutomation(onDeck, radius) { $0 = FXAutomation(drawing: pulse) }
        model.setAutomation(onDeck, .mix) { $0 = FXAutomation(shape: .wave) }
        model.select(.master)
        let first = model.add(.blur), second = model.add(.blur)
        model.setAutomation(first, .mix) { $0 = FXAutomation(drawing: gate, every: 4, move: .down) }
        // Not in use now, but still there.
        model.setAutomation(second, radius) {
            $0 = FXAutomation(drawing: pulse)
            $0?.shape = .random
            $0?.isOn = false
        }
        model.setAutomation(second, .mix) { $0 = FXAutomation(shape: .ramp, every: 2, depth: 0.2) }

        let popover = FXAutomationPopover(model: model, effect: second, control: .mix, target: FXMappingTarget(
            scope: .master, kindID: "blur", number: 2, control: .mix))
        popover.loadViewIfNeeded()
        func tree(_ menu: NSMenu?) -> [String] {
            (menu?.items ?? []).flatMap { item in
                item.submenu == nil ? [item.title + (item.state == .on ? " ✓" : "")]
                    : tree(item.submenu).map { "\(item.title) > \($0)" }
            }
        }
        func custom() throws -> NSMenu { try XCTUnwrap(popover.presets.makeMenu().items[4].submenu) }
        func pick(_ path: Int...) throws {
            var menu = try custom()
            for index in path.dropLast() { menu = try XCTUnwrap(menu.items[index].submenu) }
            menu.performActionForItem(at: try XCTUnwrap(path.last))
        }
        func drawing(_ id: UUID, _ control: FXControl, in scope: FXScope = .master) -> FXDrawnShape? {
            model.chain(for: scope).effects.first { $0.id == id }?.automations[control]?.drawing
        }
        XCTAssertEqual(tree(try custom()), ["Deck 1 > Blur > Radius", "Master > Blur > Mix", "Master > Blur 2 > Radius"])

        // The shape only, as with a preset.
        try pick(1, 0, 0)
        XCTAssertEqual(model.automation(second, .mix)?.unlinked, FXAutomation(drawing: gate, every: 2, depth: 0.2))
        XCTAssertEqual(model.automation(first, .mix)?.unlinked, FXAutomation(drawing: gate, every: 4, move: .down))
        XCTAssertEqual(tree(try custom()), ["Deck 1 > Blur > Radius", "Master > Blur > Mix ✓", "Master > Blur 2 > Radius"])
        XCTAssertEqual(popover.presets.makeMenu().items.map(\.title), ["Pulse", "Wave", "Ramp", "Gate", "Custom", "Unlink"])
        XCTAssertEqual(popover.presets.toolTip, "Shares its shape with:\nMaster · Blur · Mix")

        // An edit of either shows on both, and nowhere else.
        popover.graph.drawn(edited, true)
        XCTAssertEqual(drawing(second, .mix), edited)
        XCTAssertEqual(drawing(first, .mix), edited)
        XCTAssertEqual(drawing(second, radius), pulse)
        model.setAutomation(first, .mix) { $0?.draw(gate) }
        XCTAssertEqual(drawing(second, .mix), gate)

        // On another tab, off and on Random too.
        try pick(0, 0, 0)
        model.setAutomation(second, radius) { $0?.share(self.linkOf(model.automation(second, .mix))) }
        XCTAssertEqual(drawing(second, .mix), pulse)
        popover.graph.drawn(edited, true)
        XCTAssertEqual(drawing(onDeck, radius, in: .deck(1)), edited)
        XCTAssertEqual(drawing(second, radius), edited)
        XCTAssertEqual(model.automation(second, radius)?.shape, .random)
        XCTAssertEqual(model.automation(second, radius)?.isOn, false)
        XCTAssertEqual(drawing(first, .mix), gate, "it left that one")

        // Unlinked, it keeps the shape for itself.
        let unlink = popover.presets.makeMenu()
        unlink.performActionForItem(at: 5)
        XCTAssertEqual(model.automation(second, .mix), FXAutomation(drawing: edited, every: 2, depth: 0.2))
        XCTAssertEqual(popover.presets.makeMenu().items.count, 5)
        popover.graph.drawn(gate, true)
        XCTAssertEqual(drawing(onDeck, radius, in: .deck(1)), edited)
        XCTAssertEqual(drawing(second, radius), edited)

        // So it does when a preset takes the shape's place.
        try pick(0, 0, 0)
        popover.presets.picked(.wave)
        XCTAssertEqual(model.automation(second, .mix), FXAutomation(shape: .wave, every: 2, depth: 0.2))
        XCTAssertEqual(drawing(onDeck, radius, in: .deck(1)), edited)

        // Without an automation it gets one. One that is gone since the menu opened leaves its shape,
        // to this control alone.
        model.setAutomation(second, .mix) { $0 = nil }
        let open = try XCTUnwrap(custom().items[0].submenu?.items[0].submenu)
        model.select(.deck(1))
        model.remove(onDeck)
        model.select(.master)
        open.performActionForItem(at: 0)
        XCTAssertEqual(model.automation(second, .mix), FXAutomation(drawing: edited))

        try pick(0, 0, 0)
        model.setAutomation(second, .mix) { $0?.draw(gate) }
        XCTAssertEqual(drawing(first, .mix), gate)
        let stale = try XCTUnwrap(custom().items[0].submenu?.items[1].submenu)
        model.setAutomation(second, radius) { $0 = nil }
        stale.performActionForItem(at: 0)
        XCTAssertEqual(model.automation(second, .mix), FXAutomation(drawing: edited))
        XCTAssertEqual(drawing(first, .mix), gate, "it left that one first")
    }

    /// The open settings show at once that a control on another tab took another shape.
    func testOpenSettingsFollowTheLinkOnAnotherTab() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let player = PlayerViewModel()
        defer { player.cleanup() }
        model.updateDecks([1: player])
        model.select(.deck(1))
        model.setAutomation(model.add(.blur), .mix) { $0 = FXAutomation(drawing: FXDrawnShape(.ramp)) }
        model.select(.master)
        let id = model.add(.blur)
        model.link(id, .mix, to: try XCTUnwrap(model.drawnControls(except: id, .mix).first))
        let view = EffectsWindowView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 580), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        model.openAutomation(id, .mix, view.rows[0])
        let popover = try XCTUnwrap(NSApp.windows.lazy.compactMap { $0.contentViewController as? FXAutomationPopover }.first)
        XCTAssertEqual(popover.presets.makeMenu().items.last?.title, "Unlink")

        model.engine.set(FXChain([FXInstance(.blur, automations: [.mix: FXAutomation(drawing: FXDrawnShape(.gate))])]), for: .deck(1))
        model.engine.published.send(.deck(1))
        let shown = expectation(description: "shown")
        DispatchQueue.main.async { shown.fulfill() }
        wait(for: [shown], timeout: 5)
        XCTAssertEqual(popover.presets.makeMenu().items.last?.title, "Custom")
        XCTAssertEqual(model.automation(id, .mix)?.drawing, FXDrawnShape(.ramp))
    }

    private func linkOf(_ automation: FXAutomation?) -> UUID { automation?.link ?? UUID() }

    /// A closed deck's chain takes part, and comes back with the shape as it is now.
    func testSharedShapesReachClosedDecks() throws {
        let url = FXStorage.directory.appendingPathComponent("links-\(UUID().uuidString).json")
        let autosave = FXChainAutosave(url: url, delay: 60)
        let engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false, autosave: autosave)
        let model = EffectsViewModel(engine: engine)
        let first = PlayerViewModel(), second = PlayerViewModel()
        defer { first.cleanup(); second.cleanup() }
        model.updateDecks([1: first])
        model.select(.deck(1))
        model.setAutomation(model.add(.blur), .mix) { $0 = FXAutomation(drawing: FXDrawnShape(.ramp)) }
        model.select(.master)
        let id = model.add(.blur)
        model.link(id, .mix, to: try XCTUnwrap(model.drawnControls(except: id, .mix).first))
        model.updateDecks([:])
        XCTAssertTrue(model.drawnControls(except: id, .mix).isEmpty, "the menu has the open tabs")
        XCTAssertEqual(model.linkedControls(id, .mix).map(\.title), ["Deck 1 · Blur · Mix"])

        var edited = FXDrawnShape(.gate)
        edited.moveJump(1, to: 0.3)
        model.setAutomation(id, .mix) { $0?.draw(edited) }
        autosave.flush()
        for chain in [autosave.chains[.deck(1)], FXChainAutosave(url: url).chains[.deck(1)]] {
            XCTAssertEqual(chain?.effects.first?.automations[.mix]?.drawing, edited)
            XCTAssertEqual(chain?.effects.first?.automations[.mix]?.link, model.automation(id, .mix)?.link)
        }
        model.updateDecks([1: second])
        XCTAssertEqual(model.chain(for: .deck(1)).effects.first?.automations[.mix]?.drawing, edited)
    }

    /// A point's Y grows downward on its pad: ↑ makes it smaller, and the graph is upside down.
    func testTheArrowsFollowAPointOnItsPad() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        model.add(.transform)
        let id = model.chain.effects[0].id
        func popover(_ control: FXControl) -> FXAutomationPopover {
            model.setAutomation(id, control) { $0 = FXAutomation(shape: .wave, depth: 0.4) }
            let popover = FXAutomationPopover(model: model, effect: id, control: control, target: FXMappingTarget(
                scope: .master, kindID: "transform", number: 1, control: control))
            popover.loadViewIfNeeded()
            return popover
        }
        let y = FXControl.axis("position", .y), x = FXControl.axis("position", .x), scale = FXControl.parameter("scale")
        let onY = popover(y)
        onY.move.changed(0)
        XCTAssertEqual(model.automation(id, y)?.move, .down)
        XCTAssertEqual(onY.move.selected, 0)
        let curve = try XCTUnwrap(model.chain.effects[0].automationCurve(for: y))
        XCTAssertEqual(curve.band.upperBound, 0.5, accuracy: 0.0001, "up on the pad")
        XCTAssertGreaterThan(onY.graph.place(0, 1).y, onY.graph.place(0, 0).y)
        XCTAssertEqual(onY.graph.height(at: onY.graph.place(0, 0.3).y), 0.3, accuracy: 0.0001)
        let onX = popover(x)
        onX.move.changed(2)
        XCTAssertEqual(model.automation(id, x)?.move, .up, "→")
        let onScale = popover(scale)
        onScale.move.changed(0)
        XCTAssertEqual(model.automation(id, scale)?.move, .up)
        XCTAssertLessThan(onScale.graph.place(0, 1).y, onScale.graph.place(0, 0).y)
    }

    /// The source button shows in automation mode, beside Add, and sets its tab's source (#131).
    func testAudioSourceButtonShowsAndSetsTheTabsSource() throws {
        let engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false)
        defer { engine.midi.cancelMapping() }
        let model = EffectsViewModel(engine: engine)
        let view = EffectsWindowView(model: model)
        let first = PlayerViewModel(), second = PlayerViewModel()
        defer {
            engine.updateDecks([:])
            first.cleanup()
            second.cleanup()
        }
        engine.updateDecks([1: first, 2: second])
        model.updateDecks([1: first, 2: second])
        model.select(.deck(1))
        view.frame.size = EffectsWindowController.minimumContentSize
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.audioSource.isHidden)
        let presets = view.presets.frame
        model.setAutomating(true)
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(view.audioSource.isHidden)
        XCTAssertEqual(engine.audio.meteredScope, .deck(1))
        XCTAssertGreaterThan(view.audioSource.frame.minX, view.presets.frame.maxX)
        XCTAssertLessThan(view.audioSource.frame.maxX, view.add.frame.minX + 0.5)
        XCTAssertGreaterThan(view.presets.frame.width, 100)

        XCTAssertEqual(view.audioSource.makeMenu().items.map(\.title), ["Auto (this deck)", "Deck 1", "Deck 2"])
        let other = try XCTUnwrap(view.audioSource.makeMenu().items.last)
        _ = (other.target as? NSObject)?.perform(other.action)
        XCTAssertEqual(model.audioSource, .deck(2))
        XCTAssertEqual(view.audioSource.makeMenu().items.map(\.state), [.off, .off, .on])
        XCTAssertEqual(view.audioSource.toolTip?.hasSuffix("Hears Deck 2"), true)
        model.select(.master)
        XCTAssertEqual(engine.audio.meteredScope, .master)
        XCTAssertEqual(model.audioSource, .auto, "each tab has its own")
        XCTAssertEqual(view.audioSource.makeMenu().items.first?.title, "Auto (deck on screen)")
        model.select(.deck(1))
        engine.updateDecks([1: first])
        model.updateDecks([1: first])
        XCTAssertEqual(view.audioSource.makeMenu().items.map(\.title), ["Auto (this deck)", "Deck 1", "Deck 2"],
                       "a closed deck that is chosen stays")
        XCTAssertEqual(view.audioSource.toolTip?.hasSuffix("Deck 2 is closed"), true)
        model.setAutomating(false)
        view.layoutSubtreeIfNeeded()
        XCTAssertNil(engine.audio.meteredScope)
        XCTAssertTrue(view.audioSource.isHidden)
        XCTAssertEqual(view.presets.frame, presets)
    }

    /// The microphone is the last source, and says why it cannot be heard.
    func testTheAudioSourceMenuOffersTheMicrophone() async throws {
        let capture = FakeCapture()
        let engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false,
                                     microphone: FXMicrophone(capture: capture, input: Just(.systemDefault).eraseToAnyPublisher(),
                                                              retryDelay: .seconds(60)))
        defer { engine.midi.cancelMapping() }
        let model = EffectsViewModel(engine: engine)
        let view = EffectsWindowView(model: model)
        view.frame.size = EffectsWindowController.minimumContentSize
        model.setAutomating(true)
        XCTAssertFalse(capture.isStarted)
        func menu() -> [NSMenuItem] { view.audioSource.makeMenu().items.filter { !$0.isSeparatorItem } }
        XCTAssertEqual(menu().map(\.title), ["Auto (deck on screen)", "Mic"])
        func chooseMic() throws {
            let item = try XCTUnwrap(menu().first { $0.title == "Mic" })
            _ = (item.target as? NSObject)?.perform(item.action)
        }
        func waitForTooltip(_ text: String, line: UInt = #line) async throws {
            let deadline = Date().addingTimeInterval(3)
            while view.audioSource.toolTip?.contains(text) != true, Date() < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(view.audioSource.toolTip?.contains(text), true, line: line)
        }
        capture.startError = MicCaptureService.CaptureError.permissionDenied
        try chooseMic()
        XCTAssertEqual(model.audioSource, .microphone)
        try await waitForTooltip("Microphone permission denied")
        XCTAssertEqual(menu().map(\.title), ["Auto (deck on screen)", "Mic", "Microphone permission denied"])
        XCTAssertEqual(menu().last?.isEnabled, false)
        capture.startError = nil
        try chooseMic()
        try await waitForTooltip("Hears the microphone")
        XCTAssertEqual(menu().map(\.state), [.off, .on])
        model.setAutomating(false)
        XCTAssertFalse(capture.isStarted, "nothing reacts to it")
    }

    // MARK: - Patterns (#241)

    /// Every switch and dropdown gets a marker, named by its pattern.
    func testSwitchesAndDropdownsHaveAutomationMarkers() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        model.add(.lumaKey)
        model.add(.halftone)
        model.setAutomating(true)
        let key = model.chain.effects[0].id
        func marker(_ row: Int, _ control: FXControl) throws -> FXAutomationMarker {
            let row = view.rows[row]
            return try XCTUnwrap((row.automationMarkers + row.parameters.flatMap(\.automationMarkers)).first { $0.control == control })
        }
        XCTAssertNil(try marker(0, .parameter("invert")).movingTitle)
        XCTAssertNil(try marker(1, .parameter("shape")).movingTitle)
        model.setPattern(key, .parameter("invert")) { $0 = FXPattern(.cells(1), step: 0.5) }
        XCTAssertEqual(try marker(0, .parameter("invert")).movingTitle, "Steps · ½")
        model.setPattern(model.chain.effects[1].id, .parameter("shape")) { $0 = FXPattern(.options(.random), step: 4) }
        XCTAssertEqual(try marker(1, .parameter("shape")).movingTitle, "Random · Bar")
        // A pattern of the wrong kind is refused.
        model.setPattern(key, .on) { $0 = FXPattern(.options(.next)) }
        XCTAssertNil(model.pattern(key, .on))
    }

    /// The row shows where the patterns are, and a click changes the set value under them.
    func testRowsShowPatternsAndClicksChangeTheSetValue() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let clock = BeatClock()
        model.engine.beatClock = clock
        let view = EffectsWindowView(model: model)
        model.add(.lumaKey)
        model.add(.halftone)
        let key = model.chain.effects[0].id, dots = model.chain.effects[1].id
        let invert = FXControl.parameter("invert"), shape = FXControl.parameter("shape")
        let box = try XCTUnwrap(view.rows[0].parameters.first { $0.parameter.id == "invert" }?.control as? NSButton)
        let popup = try XCTUnwrap(view.rows[1].parameters.first { $0.parameter.id == "shape" }?.control as? NSPopUpButton)
        func show(_ beats: Double) { view.rows.forEach { $0.showMoving(atBeats: beats) } }

        model.setPattern(key, invert) { $0 = FXPattern(.cells(FXPattern.alternating)) }
        XCTAssertTrue(view.rows[0].isAutomated)
        show(0.5)
        XCTAssertEqual(box.state, .on)
        show(1.5)
        XCTAssertEqual(box.state, .off)
        // A click turns on the set value: this dark cell shows it, and lit ones the opposite.
        box.performClick(nil)
        XCTAssertEqual(model.chain.effects[0].value(of: invert), 1)
        XCTAssertEqual(box.state, .on)
        show(2.5)
        XCTAssertEqual(box.state, .off)
        model.setPattern(key, invert) { $0 = nil }
        XCTAssertEqual(box.state, .on, "without the pattern it shows the set value")
        XCTAssertFalse(view.rows[0].isAutomated)

        clock.setSource(.free(BeatTimeline(bpm: 0.001, anchorTime: CACurrentMediaTime(), beatAtAnchor: 6.5)))
        model.setPattern(dots, shape) { $0 = FXPattern(.options(.next)) }
        show(7.5)
        XCTAssertEqual(popup.effectsCell?.shownTitle, "Line")
        XCTAssertEqual(popup.titleOfSelectedItem, "Circle", "the menu checks the set option")
        popup.selectItem(withTitle: "Square")
        popup.sendAction(popup.action, to: popup.target)
        show(6.5)
        XCTAssertEqual(popup.effectsCell?.shownTitle, "Square", "a pick shows at once")
        show(7.5)
        XCTAssertEqual(popup.effectsCell?.shownTitle, "Circle", "and the pattern goes on from it")
        model.setPattern(dots, shape) { $0?.isOn = false }
        XCTAssertEqual(popup.effectsCell?.shownTitle, "Square")

        // Reset picks the default option, so that shows at once too.
        model.setPattern(dots, shape) { $0?.isOn = true }
        clock.setSource(.free(BeatTimeline(bpm: 0.001, anchorTime: CACurrentMediaTime(), beatAtAnchor: 7.5)))
        model.reset(dots, parameter: "shape")
        let reset = try XCTUnwrap(view.rows[1].parameters.first { $0.parameter.id == "shape" }?.control as? NSPopUpButton)
        show(7.5)
        XCTAssertEqual(reset.effectsCell?.shownTitle, "Circle")
    }

    /// The display link runs only for rows that move.
    func testPatternsThatMoveNothingDoNotKeepTheRowMoving() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let clock = BeatClock()
        model.engine.beatClock = clock
        clock.setSource(.free(BeatTimeline(bpm: 0.001, anchorTime: CACurrentMediaTime(), beatAtAnchor: 1.5)))
        let view = EffectsWindowView(model: model)
        model.add(.lumaKey)
        let id = model.chain.effects[0].id, row = view.rows[0]
        let invert = FXControl.parameter("invert")
        let box = try XCTUnwrap(row.parameters.first { $0.parameter.id == "invert" }?.control as? NSButton)
        model.setPattern(id, .on) { $0 = FXPattern(.cells(FXPattern.alternating)) }
        XCTAssertTrue(row.isAutomated)
        row.enabled.onPress()
        XCTAssertFalse(row.isAutomated, "off by hand")
        let off = row.enabled.borderColor
        row.enabled.onPress()
        XCTAssertTrue(row.isAutomated)
        XCTAssertEqual(row.enabled.title, "OFF", "on again in a dark cell")
        XCTAssertNotEqual(row.enabled.borderColor, off)
        model.setPattern(id, .on) { $0?.cells = 0 }
        XCTAssertFalse(row.isAutomated)
        XCTAssertEqual(row.enabled.title, "OFF", "every cell is dark")
        model.setPattern(id, .on) { $0 = nil }
        XCTAssertEqual(row.enabled.title, "ON")

        model.setPattern(id, invert) { $0 = FXPattern(.cells(.max)) }
        XCTAssertFalse(row.isAutomated)
        XCTAssertEqual(box.state, .on, "every cell is lit")
        box.performClick(nil)
        XCTAssertEqual(model.chain.effects[0].value(of: invert), 1)
        XCTAssertEqual(box.state, .off)
        model.setPattern(id, invert) { $0?.cells = 0 }
        XCTAssertEqual(box.state, .on, "the set value")
    }

    /// In a dark cell the button says OFF, but a click still turns the effect off, not on.
    func testOnOffShowsItsPatternAndStaysTheMasterSwitch() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        model.add(.blur)
        let id = model.chain.effects[0].id
        let row = view.rows[0]
        let border = row.enabled.borderColor
        model.setPattern(id, .on) { $0 = FXPattern(.cells(1)) }
        row.showMoving(atBeats: 0.5)
        XCTAssertEqual(row.enabled.title, "ON")
        row.showMoving(atBeats: 1.5)
        XCTAssertEqual(row.enabled.title, "OFF")
        XCTAssertEqual(row.enabled.borderColor, border, "the effect is still on")
        row.enabled.onPress()
        XCTAssertFalse(model.chain.effects[0].enabled)
        XCTAssertNotEqual(row.enabled.borderColor, border)
        row.showMoving(atBeats: 16.5)
        XCTAssertEqual(row.enabled.title, "OFF", "the pattern cannot turn it on")
        row.enabled.onPress()
        row.showMoving(atBeats: 16.5)
        XCTAssertEqual(row.enabled.title, "ON")
        row.showMoving(atBeats: 17.5)
        model.setPattern(id, .on) { $0 = nil }
        XCTAssertEqual(row.enabled.title, "ON")
    }

    func testPatternSettingsEditTheCells() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        model.add(.lumaKey)
        let id = model.chain.effects[0].id
        let invert = FXControl.parameter("invert")
        model.setPattern(id, invert) { $0 = FXPattern(.cells(FXPattern.alternating)) }
        let popover = FXPatternPopover(model: model, effect: id, control: invert,
                                       target: FXMappingTarget(scope: .master, kindID: "luma-key", number: 1, control: invert))
        _ = popover.view
        XCTAssertNil(popover.orders)
        let grid = try XCTUnwrap(popover.grid)
        XCTAssertEqual(grid.pattern?.cells, FXPattern.alternating)
        func drag(_ cells: Int...) throws {
            for (index, cell) in cells.enumerated() {
                let point = grid.convert(NSPoint(x: grid.rect(of: cell).midX, y: 10), to: nil)
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: index == 0 ? .leftMouseDown : .leftMouseDragged, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
                if index == 0 { grid.mouseDown(with: event) } else { grid.mouseDragged(with: event) }
            }
        }
        try drag(1)
        XCTAssertEqual(model.pattern(id, invert)?.cells, 0x5557)
        // A drag paints what its first cell became, over cells a fast one skips.
        try drag(0, 3, 4)
        XCTAssertEqual(model.pattern(id, invert)?.cells, 0x5540)
        try drag(15, 12)
        XCTAssertEqual(model.pattern(id, invert)?.cells, 0xF540)
        popover.invert.onPress()
        XCTAssertEqual(model.pattern(id, invert)?.cells, 0x0ABF)
        popover.clear.onPress()
        XCTAssertEqual(model.pattern(id, invert)?.cells, 0)
        popover.steps.changed(0)
        XCTAssertEqual(model.pattern(id, invert), FXPattern(.cells(0), step: 0.25))
        popover.showNow(beats: 1.3, sound: nil)
        XCTAssertEqual(grid.playing, 5)
        // An edit turns on a pattern OSC turned off.
        model.setPattern(id, invert) { $0?.isOn = false }
        popover.refresh()
        try drag(2)
        XCTAssertEqual(model.pattern(id, invert), FXPattern(.cells(0b100), step: 0.25))
        var closed = false
        popover.removed = { closed = true }
        popover.remove.onPress()
        XCTAssertTrue(closed)
        XCTAssertNil(model.pattern(id, invert))
    }

    func testDropdownSettingsPickTheOrder() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        model.add(.halftone)
        let id = model.chain.effects[0].id
        let shape = FXControl.parameter("shape")
        model.setPattern(id, shape) { $0 = FXPattern(.options(.next), step: 4) }
        let popover = FXPatternPopover(model: model, effect: id, control: shape,
                                       target: FXMappingTarget(scope: .master, kindID: "halftone", number: 1, control: shape))
        _ = popover.view
        XCTAssertNil(popover.grid)
        XCTAssertEqual(popover.steps.selected, 3)
        XCTAssertEqual(popover.orders?.selected, 0)
        popover.orders?.changed(1)
        XCTAssertEqual(model.pattern(id, shape), FXPattern(.options(.random), step: 4))
        XCTAssertEqual(popover.orders?.selected, 1)
    }

    /// A mapped change of another deck published by the edit's flush doesn't keep this tab's
    /// controls from showing the edit.
    func testAnAutomationEditShowsWhileAnotherDeckPublishes() throws {
        let engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false)
        let players = [1: PlayerViewModel(), 2: PlayerViewModel()]
        defer { players.values.forEach { $0.cleanup() } }
        let model = EffectsViewModel(engine: engine)
        model.updateDecks(players)
        let view = EffectsWindowView(model: model)
        model.select(.deck(2))
        model.add(.blur)
        model.select(.deck(1))
        model.add(.blur)
        let id = model.chain.effects[0].id
        let slider = try XCTUnwrap(view.rows[0].parameters[0].control as? FXSlider)
        engine.midi.processOSCForTesting(OSCInputMessage(address: "/deck2/fx/blur/radius", arguments: [.float32(0.5)],
                                                         sender: "127.0.0.1:9000"))
        model.setAutomation(id, .parameter("radius")) { $0 = FXAutomation(shape: .gate) }
        XCTAssertTrue(slider.isAutomated)
    }
}
