import AppKit
import XCTest

/// The Effects window's side of effect mappings: numbered titles, mapping
/// mode, and showing values that mappings change.
@MainActor
final class FXMappingWindowTests: XCTestCase {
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
        previousDecks = PlaylistViewModel.shared.activeDecks
        player = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks = [1: player]
        engine = FXMappingEngine(master: MasterOutputViewModel(), liveInputsEnabled: false)
        controller = EffectsWindowController(engine: engine)
        window = try XCTUnwrap(controller.window)
        controller.show(for: 1)
        view = try XCTUnwrap(window.contentView as? EffectsWindowView)
    }

    override func tearDown() async throws {
        window.close()
        PlaylistViewModel.shared.activeDecks = previousDecks
        player.cleanup()
        // XCTest keeps every test case alive until the suite ends: the engine's Master view model
        // would keep following the registered decks and saving its layers over later tests' state.
        view = nil
        window = nil
        controller = nil
        engine = nil
        player = nil
        resetStores()
        UserDefaults.standard.removeObject(forKey: MIDIMappingStore.effectStorageKey)
        try await super.tearDown()
    }

    private func resetStores() {
        for store in MIDIMappingStore.shared.values {
            store.pendingAction = nil
            store.pendingEffect = nil
            store.isMappingMode = false
            store.mappings = [:]
            store.effectMappings = [:]
        }
        MIDIViewModel.activeMappingDeck = nil
    }

    private func target(_ kind: String, _ control: FXControl, number: Int = 1) -> FXMappingTarget {
        FXMappingTarget(scope: .deck(1), kindID: kind, number: number, control: control)
    }

    private func map(_ target: FXMappingTarget, cc number: UInt8) {
        XCTAssertTrue(MIDIMappingStore.effects.setMapping(
            MIDIMap(target: .effect(target), channel: 0, noteOrCC: number, isCC: true, deviceID: 0, deviceName: "All")
        ))
    }

    private func cc(_ number: UInt8, _ value: UInt8) {
        engine.midi.processMIDIForTesting(
            MIDIMessageWithSource(status: 0xB0, data1: number, data2: value, sourceID: 42, sourceName: "Test")
        )
    }

    /// Lets the main queue run what the window scheduled. A nested run loop
    /// does not drain the main queue while a test runs from it.
    private func nextTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    // MARK: - Titles

    func testSecondEffectOfAKindIsTitledWithItsNumber() throws {
        let first = model.add(.blur)
        model.add(.invert)
        model.add(.blur)
        model.add(.glow)
        let third = model.add(.blur)
        XCTAssertEqual(view.rows.map(\.titleText), ["Blur", "Invert", "Blur 2", "Glow", "Blur 3"])

        model.move(third, to: 0)
        XCTAssertEqual(view.rows.map(\.titleText), ["Blur", "Blur 2", "Invert", "Blur 3", "Glow"])
        XCTAssertEqual(view.rows[1].id, first, "the old first Blur is now Blur 2")
        let titleView = try XCTUnwrap(view.rows[1].subviews.first { $0.menu != nil && $0 !== view.rows[1] })
        XCTAssertEqual(titleView.menu?.items.first?.title, "Reset Blur 2")
    }

    // MARK: - Values set by mappings

    /// #127 (a): ON/OFF, Mix, sliders, XY, dropdowns and checkboxes follow
    /// mapped values, and showing them sends nothing back.
    func testWindowShowsMappedValuesWithoutSendingThemBack() async throws {
        XCTAssertTrue(window.isVisible)
        model.add(.blur)
        model.add(.transform)
        model.add(.invert)
        model.add(.tile)
        map(target("blur", .on), cc: 20)
        map(target("blur", .mix), cc: 21)
        map(target("blur", .parameter("radius")), cc: 22)
        map(target("transform", .axis("position", .y)), cc: 23)
        map(target("invert", .parameter("channel")), cc: 24)
        map(target("tile", .parameter("mirror")), cc: 25)

        cc(20, 127)
        cc(21, 0)
        cc(22, 127)
        cc(23, 127)
        cc(24, 127)
        cc(25, 127)
        XCTAssertEqual(view.rows[0].enabled.title, "ON", "nothing shows before the publish")
        engine.flush()
        let version = player.fxChain.version
        let publishes = engine.publishCount
        XCTAssertEqual(view.rows[0].enabled.title, "ON", "the window shows values on the next turn")
        await nextTurn()

        XCTAssertEqual(view.rows[0].enabled.title, "OFF")
        XCTAssertFalse(view.rows[0].isOn)
        XCTAssertEqual(view.rows[0].mix.slider.floatValue, 0)
        XCTAssertEqual((view.rows[0].parameters[0].control as? FXSlider)?.slider.floatValue, 0.1)
        XCTAssertEqual((view.rows[1].parameters[0].control as? FXPointPad)?.point, SIMD2(0.5, 1))
        XCTAssertEqual((view.rows[2].parameters[0].control as? NSPopUpButton)?.titleOfSelectedItem, "Luma only")
        XCTAssertEqual((view.rows[3].parameters[2].control as? NSButton)?.state, .on)

        XCTAssertEqual(player.fxChain.version, version, "showing values edits nothing")
        XCTAssertEqual(engine.publishCount, publishes)
        XCTAssertFalse(player.fxChain.effects[0].enabled)
    }

    func testHiddenWindowCatchesUpWhenShown() async {
        model.add(.blur)
        map(target("blur", .mix), cc: 21)
        window.orderOut(nil)
        cc(21, 0)
        await nextTurn()
        XCTAssertEqual(player.fxChain.effects[0].mix, 0)
        XCTAssertEqual(view.rows[0].mix.slider.floatValue, 1, "a hidden window does no work")
        let row = view.rows[0]
        window.orderFront(nil)
        view.showChainValuesIfPending()
        XCTAssertEqual(view.rows[0].mix.slider.floatValue, 0)
        XCTAssertTrue(view.rows[0] === row, "values, not a rebuilt list")
    }

    // MARK: - Mapping mode

    func testMappingModeMarksControlsAndPicksTargets() async throws {
        model.add(.blur)
        model.add(.blur)
        model.add(.transform)
        model.add(.duotone)
        model.add(.tile)
        map(target("blur", .mix), cc: 21)
        XCTAssertTrue(view.rows.allSatisfy { $0.markers.isEmpty }, "no markers outside mapping mode")

        view.mapping.performClick(nil)
        XCTAssertTrue(engine.midi.isMappingMode)
        await nextTurn()
        XCTAssertTrue(view.mapping.isActive)
        view.layoutSubtreeIfNeeded()

        let second = view.rows[1]
        XCTAssertEqual(second.markers.map(\.mappingTarget), [target("blur", .on, number: 2), target("blur", .mix, number: 2)])
        XCTAssertTrue(second.markers.allSatisfy { !$0.isHidden })
        XCTAssertEqual(second.markers[0].frame, second.enabled.frame)
        XCTAssertEqual(second.parameters[0].markers.map(\.mappingTarget), [target("blur", .parameter("radius"), number: 2)])
        XCTAssertEqual(view.rows[2].parameters[0].markers.map(\.mappingTarget),
                       [target("transform", .axis("position", .x)), target("transform", .axis("position", .y))])
        XCTAssertTrue(view.rows[3].parameters.allSatisfy { $0.markers.isEmpty }, "colors are not mappable")
        // A marker covers all of its control, so a click there only picks it: Tile's sliders and checkbox.
        for parameter in view.rows[4].parameters {
            let marker = try XCTUnwrap(parameter.markers.first)
            XCTAssertTrue(marker.frame.contains(parameter.control.frame), parameter.parameter.id)
        }

        // Mapped controls are green, the rest orange.
        // On macOS 15 (CI) the marker's color comes out resolved in the
        // window's dark appearance, so the expected one is resolved there too.
        func inWindow(_ color: () -> NSColor) -> NSColor {
            var resolved = NSColor.clear
            view.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color() }
            return resolved
        }
        XCTAssertEqual(view.rows[0].markers[1].borderColor, inWindow { .systemGreen.withAlphaComponent(0.6) })
        XCTAssertEqual(second.markers[1].borderColor, inWindow { .systemOrange.withAlphaComponent(0.4) })
        XCTAssertTrue(view.rows[0].markers[1].toolTip?.contains("CC 21") ?? false)

        second.markers[0].performClick(nil)
        XCTAssertEqual(engine.midi.pendingEffect, target("blur", .on, number: 2))
        await nextTurn()
        XCTAssertEqual(second.markers[0].borderWidth, 2)
        engine.midi.processMIDIForTesting(MIDIMessageWithSource(status: 0x90, data1: 60, data2: 100, sourceID: 42, sourceName: "Test"))
        XCTAssertNil(engine.midi.pendingEffect)
        XCTAssertEqual(MIDIMappingStore.effects.mappings(for: target("blur", .on, number: 2)).first?.noteOrCC, 60)
        await nextTurn()
        XCTAssertEqual(second.markers[0].borderColor, .systemGreen.withAlphaComponent(0.6))
        XCTAssertTrue(player.fxChain.effects[1].enabled, "the learning press is not applied")

        view.mapping.performClick(nil)
        await nextTurn()
        XCTAssertFalse(view.mapping.isActive)
        XCTAssertTrue(second.markers.allSatisfy(\.isHidden))
        XCTAssertTrue(view.rows[2].parameters[0].markers.allSatisfy(\.isHidden))

        // Another tab could not show a pick, so switching tabs drops it.
        view.mapping.performClick(nil)
        await nextTurn()
        view.rows[1].markers[1].performClick(nil)
        XCTAssertEqual(engine.midi.pendingEffect, target("blur", .mix, number: 2))
        model.select(.master)
        XCTAssertNil(engine.midi.pendingEffect)
        // So does closing the deck, which moves the window to another tab.
        model.select(.deck(1))
        await nextTurn()
        view.rows[1].markers[1].performClick(nil)
        XCTAssertEqual(engine.midi.pendingEffect, target("blur", .mix, number: 2))
        PlaylistViewModel.shared.activeDecks = [:]
        XCTAssertEqual(model.selection, .master)
        XCTAssertNil(engine.midi.pendingEffect)
        view.mapping.performClick(nil)
    }

    func testClosingTheWindowEndsMappingMode() {
        model.add(.blur)
        view.mapping.performClick(nil)
        engine.midi.selectEffectForMapping(target("blur", .on))
        XCTAssertTrue(MIDIMappingStore.isWaitingForMappingInput(onDeck: MIDIMappingStore.effectsDeck))
        window.close()
        XCTAssertFalse(engine.midi.isMappingMode)
        XCTAssertNil(engine.midi.pendingEffect)
        XCTAssertNil(MIDIViewModel.activeMappingDeck)
    }
}
