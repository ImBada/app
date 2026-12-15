import AppKit
import XCTest

/// The Effects window's preset pull-down: its title, its commands, and
/// learning a preset button in mapping mode.
@MainActor
final class FXPresetWindowTests: XCTestCase {
    private var directory: URL!
    private var library: FXPresetLibrary!
    private var previousDecks: [Int: PlayerViewModel] = [:]
    private var player: PlayerViewModel!
    private var engine: FXMappingEngine!
    private var controller: EffectsWindowController!
    private var window: NSWindow!
    private var view: EffectsWindowView!
    private var model: EffectsViewModel { controller.model }

    override func setUp() async throws {
        try await super.setUp()
        resetStores()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-FXPresetWindowTests-\(UUID().uuidString)", isDirectory: true)
        library = FXPresetLibrary(directory: directory.appendingPathComponent("Effect Presets", isDirectory: true))
        previousDecks = PlaylistViewModel.shared.activeDecks
        player = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks = [1: player]
        engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false, presets: library,
                                 autosave: FXChainAutosave(url: directory.appendingPathComponent("effect-chains.json"), delay: 60))
        controller = EffectsWindowController(engine: engine)
        window = try XCTUnwrap(controller.window)
        controller.show(for: 1)
        view = try XCTUnwrap(window.contentView as? EffectsWindowView)
    }

    override func tearDown() async throws {
        window.close()
        // XCTest keeps every test case alive until the suite ends. A window
        // left alive here would follow the next test's decks and restore its
        // own saved chains into them.
        controller = nil
        view = nil
        window = nil
        engine = nil
        PlaylistViewModel.shared.activeDecks = previousDecks
        player.cleanup()
        player = nil
        resetStores()
        UserDefaults.standard.removeObject(forKey: MIDIMappingStore.effectStorageKey)
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func resetStores() {
        for store in MIDIMappingStore.shared.values {
            store.clearPendingTargets()
            store.isMappingMode = false
            store.mappings = [:]
            store.effectMappings = [:]
            store.presetMappings = [:]
        }
        MIDIViewModel.activeMappingDeck = nil
    }

    private var title: String { view.presets.itemTitle(at: 0) }

    /// The menu as it opens.
    private func menu() throws -> [NSMenuItem] {
        let menu = try XCTUnwrap(view.presets.menu)
        view.menuNeedsUpdate(menu)
        return Array(menu.items.dropFirst())
    }

    private func item(_ title: String) throws -> NSMenuItem {
        try XCTUnwrap(try menu().first { $0.title == title }, "no item \(title)")
    }

    private func savePreset(_ name: String) throws {
        try model.savePreset(named: name, from: model.selection)
        view.refreshPresetTitle()
    }

    // MARK: - Title

    func testTitleShowsTheCurrentPresetAndWhenItWasEdited() throws {
        XCTAssertTrue(view.presets.isEnabled)
        XCTAssertTrue(view.presets.pullsDown)
        XCTAssertEqual(title, "Presets")
        let blur = model.add(.blur)
        try savePreset("Wash")
        XCTAssertEqual(title, "Wash")

        model.update(blur) { $0.mix = 0.5 }
        XCTAssertEqual(title, "Wash (edited)", "a continuous edit updates the title")
        model.update(blur) { $0.mix = 1 }
        XCTAssertEqual(title, "Wash")
        model.add(.invert)
        XCTAssertEqual(title, "Wash (edited)")

        model.select(.master)
        XCTAssertEqual(title, "Presets", "each tab has its own preset")
        view.choosePreset(try item("Wash"))
        XCTAssertEqual(title, "Wash")
        XCTAssertEqual(view.rows.map(\.titleText), ["Blur"])
        model.select(.deck(1))
        XCTAssertEqual(title, "Wash (edited)")

        // A mapped value changes the chain behind the window.
        model.select(.master)
        engine.apply(.value(0), to: FXMappingTarget(scope: .master, kindID: "blur", number: 1, control: .mix))
        engine.flush()
        view.showChainValues()
        XCTAssertEqual(title, "Wash (edited)")
    }

    // MARK: - Menu

    func testMenuItemsAndWhenTheyAreEnabled() throws {
        let futureID = UUID()
        let presets = directory.appendingPathComponent("Effect Presets", isDirectory: true)
        try FileManager.default.createDirectory(at: presets, withIntermediateDirectories: true)
        try Data("""
            {"formatVersion": 2, "id": "\(futureID.uuidString)", "name": "Future"}
            """.utf8).write(to: presets.appendingPathComponent("\(futureID.uuidString).json"))
        library.reload()

        var items = try menu()
        XCTAssertEqual(items.map(\.title), ["Future (newer version)", "", "Save as New Preset…",
                                            "Overwrite Preset", "Rename Preset…", "Delete Preset…",
                                            "", "Import Presets…", "Export"])
        XCTAssertEqual(items.map(\.isEnabled), [false, false, true, false, false, false, false, true, false])
        XCTAssertTrue(items[1].isSeparatorItem)
        XCTAssertNil(items.last?.submenu, "nothing to export")

        model.add(.blur)
        try savePreset("Wash")
        try library.save(named: "Dark", chain: FXChain())
        items = try menu()
        XCTAssertEqual(items.map(\.title), ["Dark", "Wash", "Future (newer version)", "", "Save as New Preset…",
                                            "Overwrite “Wash”", "Rename “Wash”…", "Delete “Wash”…",
                                            "", "Import Presets…", "Export"])
        XCTAssertEqual(items.map(\.isEnabled), [true, true, false, false, true, true, true, true, false, true, true])
        XCTAssertEqual(items.map(\.state), [.off, .on, .off, .off, .off, .off, .off, .off, .off, .off, .off])
        let export = try XCTUnwrap(items.last?.submenu)
        XCTAssertEqual(export.items.map(\.title), ["Dark…", "Wash…", "", "All Presets…"],
                       "a preset from a later build is not exported")
        XCTAssertEqual(export.items.map(\.isEnabled), [true, true, false, true])

        model.select(.master)
        XCTAssertEqual(try menu().dropLast(3).suffix(3).map(\.isEnabled), [false, false, false],
                       "Master has no current preset")
    }

    func testChoosingAPresetReplacesTheChain() throws {
        model.add(.glitch)
        model.add(.vhs)
        try savePreset("Dark")
        model.update(model.chain.effects[0].id) { $0.mix = 0.3 }
        let dark = try XCTUnwrap(library.preset(named: "Dark"))
        let sets = player.fxChainSetCount

        view.choosePreset(try item("Dark"))
        XCTAssertEqual(player.fxChainSetCount, sets + 1)
        XCTAssertTrue(player.fxChain.hasSameContent(as: dark.chain))
        XCTAssertEqual(view.rows.map(\.titleText), ["Glitch", "VHS"])
        XCTAssertEqual(title, "Dark")
    }

    func testChoosingAPresetInMappingModeWaitsForItsInput() throws {
        model.add(.blur)
        try savePreset("Wash")
        model.add(.invert)
        let wash = try XCTUnwrap(library.preset(named: "Wash"))
        let chain = player.fxChain
        engine.midi.toggleMappingMode()

        // A preset picked after an effect control takes the input instead of it.
        engine.midi.selectEffectForMapping(FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .mix))
        view.choosePreset(try item("Wash"))
        XCTAssertNil(engine.midi.pendingEffect)
        XCTAssertEqual(engine.midi.pendingPreset, FXPresetTarget(scope: .deck(1), id: wash.id))
        XCTAssertEqual(player.fxChain.effects.map(\.id), chain.effects.map(\.id), "choosing it applies nothing")
        XCTAssertEqual(title, "Waiting: Wash")

        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
        XCTAssertTrue(engine.midi.processKeyboardEventForTesting(key))
        XCTAssertNil(engine.midi.pendingPreset)
        view.refreshMapping()
        XCTAssertEqual(title, "Wash (edited)")
        XCTAssertEqual(try item("Wash").subtitle, "Key W", "mapping mode shows the input on its preset")
        engine.midi.toggleMappingMode()
        XCTAssertEqual(player.fxChain.effects.map(\.id), chain.effects.map(\.id))
        XCTAssertNil(try item("Wash").subtitle)
    }

    /// A name sheet or the picker's search takes typing, so a control or
    /// preset waiting for its input in mapping mode stops waiting first.
    func testTextEntryEndsTheWaitForAnInput() throws {
        model.add(.blur)
        try savePreset("Wash")
        engine.midi.toggleMappingMode()
        let blur = FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .mix)
        for command in ["Save as New Preset…", "Rename “Wash”…"] {
            engine.midi.selectEffectForMapping(blur)
            XCTAssertEqual(engine.midi.pendingEffect, blur)
            let item = try item(command)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
            let sheet = try XCTUnwrap(window.attachedSheet, "\(command) opens a sheet")
            XCTAssertNil(engine.midi.pendingEffect, command)
            window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        }
        view.choosePreset(try item("Wash"))
        XCTAssertNotNil(engine.midi.pendingPreset)
        view.add.performClick(nil)
        XCTAssertEqual(view.picker?.isShown, true)
        XCTAssertNil(engine.midi.pendingPreset, "the picker's search")
        XCTAssertEqual(title, "Wash")
        view.picker?.close()
    }

    func testRenameAndDeleteKeepTheTitleInStep() throws {
        model.add(.blur)
        try savePreset("Wash")
        try model.renameCurrentPreset(to: "Ocean")
        view.refreshPresetTitle()
        XCTAssertEqual(title, "Ocean")
        XCTAssertEqual(model.deleteCurrentPreset(), 0)
        view.refreshPresetTitle()
        XCTAssertEqual(title, "Presets")
        XCTAssertEqual(try menu().map(\.title), ["Save as New Preset…", "Overwrite Preset", "Rename Preset…",
                                                 "Delete Preset…", "", "Import Presets…", "Export"])
    }

    /// Opens the command's sheet and confirms it after `meanwhile`, typing
    /// `name` into a name sheet.
    private func confirm(_ command: String, name: String? = nil, meanwhile: () throws -> Void) throws {
        let item = try item(command)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        let sheet = try XCTUnwrap(window.attachedSheet, "\(command) opens a sheet")
        if let name { try XCTUnwrap(field(in: sheet.contentView)).stringValue = name }
        try meanwhile()
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
    }

    private func field(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { self.field(in: $0) }.first
    }

    /// A deck's FX button can select another tab while a sheet is up. The
    /// sheet still saves or overwrites the tab it opened on.
    func testSheetsKeepTheTabTheyOpenedOn() throws {
        model.add(.blur)
        try confirm("Save as New Preset…", name: "Wash") { model.select(.master) }
        let wash = try XCTUnwrap(engine.currentPreset(for: .deck(1)))
        XCTAssertEqual(wash.name, "Wash")
        XCTAssertEqual(wash.chain.effects.map(\.kindID), ["blur"])
        XCTAssertNil(engine.currentPreset(for: .master))

        model.select(.deck(1))
        model.add(.invert)
        try confirm("Overwrite “Wash”") { model.select(.master) }
        XCTAssertEqual(library.preset(id: wash.id)?.chain.effects.map(\.kindID), ["blur", "invert"])

        // A mapped input loads another preset while the alert is up.
        let ocean = try XCTUnwrap(try engine.savePreset(named: "Ocean", from: .master))
        XCTAssertTrue(engine.loadPreset(ocean.id, into: .deck(1)))
        XCTAssertFalse(model.overwritePreset(wash.id, from: .deck(1)))
        XCTAssertEqual(library.preset(id: wash.id)?.chain.effects.count, 2)
        XCTAssertFalse(try model.savePreset(named: "Gone", from: .deck(2)), "a closed deck saves nothing")
        XCTAssertNil(library.preset(named: "Gone"))
    }

    // MARK: - Preset files

    /// Import from the menu, a drop or Finder: the presets join the menu and
    /// a sheet says what came in.
    func testImportedPresetsJoinTheMenuAndASheetSaysWhatCameIn() throws {
        model.add(.blur)
        try savePreset("Wash")
        let files = directory.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let wash = files.appendingPathComponent("Wash.vjdeckfx")
        try Data("""
            {"formatVersion": 1, "name": "Wash", "chain": {"formatVersion": 1, "effects": [{"kindID": "invert"}]}}
            """.utf8).write(to: wash)
        let broken = files.appendingPathComponent("Broken.json")
        try Data("nope".utf8).write(to: broken)

        // A drop or a Finder double-click can come while an input is awaited:
        // Return closing the report must not map it.
        engine.midi.toggleMappingMode()
        let blur = FXMappingTarget(scope: .deck(1), kindID: "blur", number: 1, control: .mix)
        engine.midi.selectEffectForMapping(blur)
        XCTAssertEqual(engine.midi.pendingEffect, blur)

        let shown = expectation(for: NSPredicate { _, _ in self.window.attachedSheet != nil }, evaluatedWith: nil)
        view.importPresets([wash, broken])
        XCTAssertNil(engine.midi.pendingEffect)
        // Nor may one picked while the files are read.
        engine.midi.selectEffectForMapping(blur)
        wait(for: [shown], timeout: 5)
        XCTAssertNil(engine.midi.pendingEffect)
        engine.midi.toggleMappingMode()
        let alert = try XCTUnwrap(view.importAlert)
        XCTAssertEqual(alert.messageText, "Imported 1 of 2 Presets")
        XCTAssertEqual(alert.informativeText, """
            “Wash” was imported as “Wash 2”: a preset with that name already exists.
            “Broken.json” could not be read.
            """)
        window.endSheet(try XCTUnwrap(window.attachedSheet))

        XCTAssertEqual(try menu().prefix(2).map(\.title), ["Wash", "Wash 2"])
        XCTAssertEqual(title, "Wash", "the tab keeps its preset")
        view.choosePreset(try item("Wash 2"))
        XCTAssertEqual(view.rows.map(\.titleText), ["Invert"])
    }

    // MARK: - Name sheet

    func testNameSheetRefusesEmptyAndTakenNames() throws {
        model.add(.blur)
        try savePreset("Wash")
        let sheet = FXPresetNameSheet(title: "Save", confirm: "Save", name: "", problem: { self.library.problem(with: $0) })
        XCTAssertFalse(sheet.confirmButton.isEnabled)
        XCTAssertEqual(sheet.problemLabel.stringValue, "")
        sheet.field.stringValue = "  wash "
        sheet.validate()
        XCTAssertFalse(sheet.confirmButton.isEnabled)
        XCTAssertEqual(sheet.problemLabel.stringValue, "A preset named “Wash” already exists.")
        sheet.field.stringValue = "Ocean"
        sheet.validate()
        XCTAssertTrue(sheet.confirmButton.isEnabled)
        XCTAssertEqual(sheet.problemLabel.stringValue, "")

        let wash = try XCTUnwrap(library.preset(named: "Wash"))
        let rename = FXPresetNameSheet(title: "Rename", confirm: "Rename", name: "Wash",
                                       problem: { self.library.problem(with: $0, renaming: wash.id) })
        XCTAssertTrue(rename.confirmButton.isEnabled, "a preset keeps its own name")
        rename.field.stringValue = " "
        rename.validate()
        XCTAssertFalse(rename.confirmButton.isEnabled)
    }
}
