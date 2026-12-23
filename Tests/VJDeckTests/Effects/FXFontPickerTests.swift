import AppKit
import XCTest

@MainActor
final class FXFontPickerTests: XCTestCase {
    private func wait(_ what: String, until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 30)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
        }
    }

    private func window(_ view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return window
    }

    // MARK: Catalog

    func testFamiliesStartWithTheSystemFontAndKeepBothNames() {
        let families = FXFontCatalog.readFamilies()
        XCTAssertEqual(families.first, .system)
        XCTAssertTrue(families.contains { $0.name == "Helvetica" })
        XCTAssertFalse(families.contains { $0.name.hasPrefix(".") })
        XCTAssertEqual(Set(families.map(\.name)).count, families.count)
        let gothic = FXFontFamily(name: "NanumGothic", title: "나눔고딕")
        XCTAssertTrue(gothic.matches("나눔"))
        XCTAssertTrue(gothic.matches("nanum"))
        XCTAssertFalse(gothic.matches("batang"))
    }

    func testStylesAreFontsOfTheFamilyAndTheClosestIsFound() throws {
        let styles = FXFontCatalog.readStyles(of: "Helvetica Neue")
        XCTAssertGreaterThan(styles.count, 5)
        for style in styles { XCTAssertNotNil(FXFont.font(style.name, size: 12), style.name) }
        let heavy = FXFontStyle(name: "", title: "", weight: NSFont.Weight.black.rawValue)
        let closest = try XCTUnwrap(FXFontCatalog.style(in: styles.filter { !$0.name.contains("Condensed") }, closestTo: heavy))
        XCTAssertEqual(closest.name, "HelveticaNeue-Bold")
        XCTAssertEqual(FXFontCatalog.style(in: styles, closestTo: nil)?.name, "HelveticaNeue")
        XCTAssertEqual(FXFontCatalog.readInfo(of: "HelveticaNeue-Bold")?.family.name, "Helvetica Neue")
        XCTAssertEqual(FXFontCatalog.readInfo(of: "System-Bold")?.family, .system)
        XCTAssertNil(FXFontCatalog.readInfo(of: "No Such Font"))
        XCTAssertTrue(FXFontCatalog.readStyles(of: "No Such Family").isEmpty)
    }

    // MARK: Samples

    /// Asking again replaces what was asked for, so rows scrolled past are never drawn.
    func testOnlyTheSamplesAskedForLastAreDrawn() {
        var ready: [String] = []
        let samples = FXFontSamples(text: "GO", style: nil, size: CGSize(width: 200, height: 28), scale: 2) { ready.append($0) }
        let families = FXFontCatalog.readFamilies().map(\.name)
        for start in stride(from: 0, to: families.count, by: 10) { samples.want(Array(families[start..<min(start + 10, families.count)])) }
        samples.want(["Helvetica", "Times"])
        wait("samples") { samples.image(of: "Helvetica") != nil && samples.image(of: "Times") != nil && ready.contains("Times") }
        XCTAssertEqual(samples.image(of: "Helvetica")?.width, 400)
        XCTAssertEqual(samples.image(of: "Helvetica")?.height, 56)
        XCTAssertLessThan(samples.drawn, max(12, families.count / 4))
        // Drawn ones are kept.
        let drawn = samples.drawn
        samples.want(["Helvetica", "Times"])
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(samples.drawn, drawn)
    }

    // MARK: In the window

    private func fontControl(_ view: EffectsWindowView) throws -> FXFontControl {
        try XCTUnwrap(view.rows[0].parameters.compactMap { $0.control as? FXFontControl }.first)
    }

    /// Every effect with letters or numbers has the same control, and its samples show what it draws.
    func testEveryEffectThatWritesHasTheFontControl() throws {
        for (definition, family, style, sample) in [(FXDefinition.countdown, "System", "Expanded Black", "HAPPY NEW YEAR"),
                                                    (.clock, "System", "Expanded Black", "12:34:56"),
                                                    (.timeLeft, "System", "Expanded Black", "12:34:56"),
                                                    (.title, "System", "Black", "TITLE")] {
            let model = EffectsViewModel(master: MasterOutputViewModel())
            let view = EffectsWindowView(model: model)
            let window = window(view)
            defer { window.close() }
            let id = model.add(definition)
            view.layoutSubtreeIfNeeded()
            let control = try fontControl(view)
            wait("the default font") { control.info != nil }
            XCTAssertEqual(control.familyText, family, definition.id)
            XCTAssertEqual(control.stylePopup.titleOfSelectedItem, style, definition.id)
            // What the button draws, the style in full.
            let button = control.stylePopup, needed = button.attributedTitle.size().width
            XCTAssertLessThan(needed, (button.cell as! NSButtonCell).titleRect(forBounds: button.bounds).width, "\(definition.id): cut off")
            XCTAssertEqual(control.sampleText, sample, definition.id)
            control.show("Menlo-Bold")
            wait("its family") { control.familyText == "Menlo" }
            XCTAssertNotNil(model.chain.effects.first { $0.id == id })
        }
    }

    func testControlShowsAndSendsTheFamilyAndStyle() throws {
        let model = EffectsViewModel(master: MasterOutputViewModel())
        let view = EffectsWindowView(model: model)
        let window = window(view)
        defer { window.close() }
        let id = model.add(.title)
        view.layoutSubtreeIfNeeded()
        let control = try fontControl(view)
        XCTAssertGreaterThan(control.frame.width, 200)
        wait("the default font") { control.info != nil }
        XCTAssertEqual(control.familyText, "System")
        XCTAssertEqual(control.stylePopup.titleOfSelectedItem, "Black")
        control.stylePopup.selectItem(withTitle: "Bold")
        control.stylePopup.sendAction(control.stylePopup.action, to: control.stylePopup.target)
        XCTAssertEqual(model.chain.effects[0].parameters["font"], .text("System-Bold"))
        XCTAssertTrue(try fontControl(view) === control, "the row stays")

        // Set elsewhere, also to a font this Mac lacks, which stays as it is.
        model.update(id) { $0.parameters["font"] = .text("HelveticaNeue-Bold") }
        view.showChainValues()
        wait("Helvetica Neue") { control.info?.family.name == "Helvetica Neue" }
        XCTAssertEqual(control.stylePopup.selectedItem?.representedObject as? String, "HelveticaNeue-Bold")
        model.update(id) { $0.parameters["font"] = .text("No Such Font") }
        view.showChainValues()
        wait("a missing font") { control.familyText == "No Such Font (not on this Mac)" }
        XCTAssertFalse(control.stylePopup.isEnabled)
        XCTAssertEqual(model.chain.effects[0].parameters["font"], .text("No Such Font"))
        model.reset(id, parameter: "font")
        XCTAssertNil(model.chain.effects[0].parameters["font"])
    }

    private func picker(families: @escaping (FXFontStyle) -> Void = { _ in }, family: String = "Helvetica",
                        dismiss: @escaping () -> Void = {}) -> (FXFontPicker, NSWindow) {
        let bold = FXFontStyle(name: "Helvetica-Bold", title: "Bold", weight: NSFont.Weight.bold.rawValue)
        let picker = FXFontPicker(catalog: .shared, family: FXFontFamily(name: family, title: family), style: bold, sample: "GO",
                                  scale: 2, choose: families, dismiss: dismiss)
        let window = window(picker.view)
        window.setContentSize(FXFontPicker.size)
        wait("families") { !picker.visible.isEmpty }
        return (picker, window)
    }

    func testSearchAndArrowsChooseAFamilyInTheClosestStyle() throws {
        var chosen: [String] = []
        var dismissed = 0
        let (picker, window) = picker(families: { chosen.append($0.name) }, dismiss: { dismissed += 1 })
        defer { window.close() }
        XCTAssertEqual(picker.selected?.name, "Helvetica")
        func search(_ text: String) {
            picker.searchField.stringValue = text
            picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
        func press(_ selector: Selector) { _ = picker.control(picker.searchField, textView: NSTextView(), doCommandBy: selector) }
        search("times new")
        XCTAssertEqual(picker.visible.map(\.name), ["Times New Roman"])
        press(#selector(NSResponder.moveDown(_:)))
        wait("the font") { !chosen.isEmpty }
        XCTAssertEqual(chosen, ["TimesNewRomanPS-BoldMT"])
        // Escape clears the search first, and keeps the font.
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(dismissed, 0)
        XCTAssertGreaterThan(picker.visible.count, 10)
        XCTAssertEqual(picker.selected?.name, "Times New Roman")
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(dismissed, 1)
        // Return takes the first match.
        search("menlo")
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(dismissed, 2)
        wait("Menlo") { chosen.count == 2 }
        XCTAssertEqual(chosen.last, "Menlo-Bold")
        search("no such font at all")
        XCTAssertTrue(picker.visible.isEmpty)
        press(#selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(chosen.count, 2)
    }

    /// Another family keeps the slant, however steep it is there, and the way back leads to the same style.
    func testStylesKeepTheirSlantAndTheirOwnFamily() throws {
        func style(_ name: String) throws -> FXFontStyle {
            try XCTUnwrap(FXFontCatalog.readInfo(of: name)?.styles.first { $0.name == name }, name)
        }
        let oblique = try style("Avenir-Oblique")
        for (family, name) in [("Times New Roman", "TimesNewRomanPS-ItalicMT"), ("Georgia", "Georgia-Italic"), ("Avenir", "Avenir-Oblique")] {
            XCTAssertEqual(FXFontCatalog.style(in: FXFontCatalog.readStyles(of: family), closestTo: oblique)?.name, name)
        }
        XCTAssertEqual(FXFontCatalog.style(in: FXFontCatalog.readStyles(of: "Avenir"), closestTo: try style("Georgia"))?.slant ?? 1, 0, accuracy: 0.01)
    }

    /// Families that share a name in the system's language show their own.
    func testFamiliesHaveNamesOfTheirOwn() {
        let titles = Dictionary(FXFontCatalog.readFamilies().map { ($0.name, $0.title) }) { first, _ in first }
        for name in ["Arial", "Arial Black", "Arial Narrow"] where titles[name] != nil { XCTAssertEqual(titles[name], name) }
    }

    /// The list follows letters an input method is still composing.
    func testSearchSeesLettersBeingComposed() throws {
        let (picker, window) = picker()
        defer { window.close() }
        window.makeFirstResponder(picker.searchField)
        picker.viewDidAppear()
        let all = picker.visible.count
        let editor = try XCTUnwrap(picker.searchField.currentEditor() as? NSTextView)
        editor.setMarkedText("Menl", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: 0, length: 0))
        wait("the search") { picker.visible.count < all }
        XCTAssertTrue(picker.visible.contains { $0.name == "Menlo" })
        XCTAssertTrue(editor.hasMarkedText(), "searching leaves the composition alone")
    }

    /// Going down the list quickly ends on the last family, however long each takes to read.
    func testTheLastFamilyChosenWins() {
        var chosen: [String] = []
        let (picker, window) = picker(families: { chosen.append($0.name) }, family: "System")
        defer { window.close() }
        for _ in 0..<12 {
            _ = picker.control(picker.searchField, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:)))
        }
        let last = picker.selected!.name
        wait("the last family") { chosen.last.flatMap { FXFontCatalog.readInfo(of: $0)?.family.name } == last }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        XCTAssertEqual(chosen.last.flatMap { FXFontCatalog.readInfo(of: $0)?.family.name }, last)
    }

    /// The list makes views for the rows in sight only, and their samples come later.
    func testTheListMakesOnlyTheRowsInSight() throws {
        let (picker, window) = picker()
        defer { window.close() }
        picker.view.layoutSubtreeIfNeeded()
        picker.table.scrollRowToVisible(0)
        picker.view.layoutSubtreeIfNeeded()
        let cells = { (0..<picker.visible.count).compactMap { picker.table.view(atColumn: 0, row: $0, makeIfNecessary: false) as? FXFontCell } }
        XCTAssertGreaterThan(cells().count, 5)
        XCTAssertLessThan(cells().count, 60)
        wait("the samples") { cells().prefix(5).allSatisfy(\.hasSample) }
        XCTAssertLessThan(picker.samples.drawn, 120)
    }

    /// Opening the list, scrolling all of it and typing in the search, with every font on this
    /// Mac: no step holds up the main thread as reading or drawing the fonts there would.
    func testTheMainThreadIsNeverHeldUp() {
        let (first, firstWindow) = picker()
        defer { firstWindow.close() }
        wait("families") { !first.visible.isEmpty }
        var taken: [String: [Double]] = [:]
        func time(_ name: String, _ work: () -> Void) {
            let start = CACurrentMediaTime()
            work()
            taken[name, default: []].append((CACurrentMediaTime() - start) * 1000)
        }
        var made: (FXFontPicker, NSWindow)?
        for _ in 0..<3 {
            made?.1.close()
            time("open") {
                made = picker()
                made!.0.view.layoutSubtreeIfNeeded()
                made!.1.displayIfNeeded()
            }
        }
        let (picker, window) = made!
        defer { window.close() }
        for row in stride(from: 0, to: picker.visible.count, by: 7) {
            time("scroll") {
                picker.table.scrollRowToVisible(row)
                picker.view.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            time("samples") { RunLoop.main.run(mode: .default, before: Date()) }
        }
        for text in ["h", "he", "hel", "helv", "", "나"] {
            time("search") {
                picker.searchField.stringValue = text
                picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
                picker.view.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
        }
        for (name, times) in taken.sorted(by: { $0.key < $1.key }) {
            let sorted = times.sorted()
            print(String(format: "[fonts] %@: %d times, median %.1f ms, slowest %.1f ms", name, times.count,
                         sorted[times.count / 2], sorted.last!))
            // On this Mac's 1,044 fonts, reading their names takes over 300 ms and drawing them several seconds.
            // The slowest also counts what else the Mac does, such as other tests.
            XCTAssertLessThan(sorted[times.count / 2], 250, name)
        }
    }
}
