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
        try model.savePreset(named: name)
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
                                            "Overwrite Preset", "Rename Preset…", "Delete Preset…"])
        XCTAssertEqual(items.map(\.isEnabled), [false, false, true, false, false, false])
        XCTAssertTrue(items[1].isSeparatorItem)

        model.add(.blur)
        try savePreset("Wash")
        try library.save(named: "Dark", chain: FXChain())
        items = try menu()
        XCTAssertEqual(items.map(\.title), ["Dark", "Wash", "Future (newer version)", "", "Save as New Preset…",
                                            "Overwrite “Wash”", "Rename “Wash”…", "Delete “Wash”…"])
        XCTAssertEqual(items.map(\.isEnabled), [true, true, false, false, true, true, true, true])
        XCTAssertEqual(items.map(\.state), [.off, .on, .off, .off, .off, .off, .off, .off])

        model.select(.master)
        XCTAssertEqual(try menu().suffix(3).map(\.isEnabled), [false, false, false], "Master has no current preset")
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

    func testRenameAndDeleteKeepTheTitleInStep() throws {
        model.add(.blur)
        try savePreset("Wash")
        try model.renameCurrentPreset(to: "Ocean")
        view.refreshPresetTitle()
        XCTAssertEqual(title, "Ocean")
        XCTAssertEqual(model.deleteCurrentPreset(), 0)
        view.refreshPresetTitle()
        XCTAssertEqual(title, "Presets")
        XCTAssertEqual(try menu().map(\.title), ["Save as New Preset…", "Overwrite Preset", "Rename Preset…", "Delete Preset…"])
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
