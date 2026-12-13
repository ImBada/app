import AppKit
import XCTest

#if DEBUG
@MainActor
final class EffectsWindowTests: XCTestCase {
    func testColorEffectValueFormatsAndWholeLevelEdits() throws {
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
    }

    func testControlsEditTheDeckAndClosingKeepsItsChain() throws {
        let previous = PlaylistViewModel.shared.activeDecks
        let first = PlayerViewModel()
        let second = PlayerViewModel()
        PlaylistViewModel.shared.activeDecks = [1: first, 2: second]
        let master = MasterOutputViewModel()
        let controller = EffectsWindowController(master: master)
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
        let picker = try XCTUnwrap(view.picker?.contentViewController)
        let search = try XCTUnwrap(picker.view.subviews.compactMap { $0 as? NSSearchField }.first)
        search.stringValue = "inv"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        let scroll = try XCTUnwrap(picker.view.subviews.compactMap { $0 as? NSScrollView }.first)
        let matches = try XCTUnwrap(scroll.documentView).subviews.compactMap { $0 as? ToolbarControlButton }
        XCTAssertEqual(matches.count, 1)
        try XCTUnwrap(matches.first).performClick(nil)
        let firstID = try XCTUnwrap(model.chain.effects.first?.id)
        XCTAssertEqual(model.chain.effects.first?.kindID, "invert")
        let channel = try XCTUnwrap(view.rows[0].parameters.first?.control as? NSPopUpButton)
        XCTAssertEqual(channel.titleOfSelectedItem, "RGB")
        channel.selectItem(withTitle: "Luma only")
        channel.sendAction(channel.action, to: channel.target)
        XCTAssertEqual(model.chain.effects[0].parameters["channel"], .dropdown("Luma only"))
        model.toggleDisclosure(firstID)
        let secondID = model.add(.invert)
        model.toggleDisclosure(secondID)
        let testID = model.add(.controlTest)
        let row = view.rows[0]
        row.mix.slider.floatValue = 0.75
        row.mix.slider.sendAction(row.mix.slider.action, to: row.mix.slider.target)
        XCTAssertEqual(first.fxChain.effects[0].mix, 0.75)
        XCTAssertTrue(view.rows[0] === row)
        view.rows[1].enabled.performClick(nil)
        XCTAssertFalse(first.fxChain.effects[1].enabled)
        let blend = view.rows[1].blend
        blend.selectItem(withTitle: "Screen")
        blend.sendAction(blend.action, to: blend.target)
        XCTAssertEqual(first.fxChain.effects[1].blendMode, .screen)
        view.rows[2].disclosure.performClick(nil)
        XCTAssertTrue(view.rows[2].parameters.isEmpty)
        view.rows[2].disclosure.performClick(nil)
        let controls = view.rows[2].parameters.map(\.control)
        XCTAssertEqual(controls.count, 5)
        let slider = try XCTUnwrap(controls[0] as? FXSlider).slider
        slider.floatValue = 0.42
        slider.sendAction(slider.action, to: slider.target)
        let toggle = try XCTUnwrap(controls[1] as? NSButton)
        toggle.performClick(nil)
        let popup = try XCTUnwrap(controls[2] as? NSPopUpButton)
        popup.selectItem(at: 2)
        popup.sendAction(popup.action, to: popup.target)
        let well = try XCTUnwrap(controls[3] as? NSColorWell)
        well.color = NSColor(srgbRed: 0.9, green: 0.35, blue: 0.15, alpha: 1)
        well.sendAction(well.action, to: well.target)
        let pad = try XCTUnwrap(controls[4] as? FXPointPad)
        window.displayIfNeeded()
        view.layoutSubtreeIfNeeded()
        let location = pad.convert(NSPoint(x: pad.bounds.width * 0.65, y: pad.bounds.height * 0.4), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        pad.mouseDown(with: click)
        let values = first.fxChain.effects[2].parameters
        XCTAssertEqual(values["radius"], .slider(0.42))
        XCTAssertEqual(values["reverse"], .toggle(true))
        XCTAssertEqual(values["shape"], .dropdown("Diamond"))
        XCTAssertEqual(values["tint"], .color(SIMD4(0.9, 0.35, 0.15, 1)))
        XCTAssertEqual(values["center"], .point(SIMD2(0.65, 0.4)))
        XCTAssertTrue(master.fxChain.effects.isEmpty)
        XCTAssertTrue(second.fxChain.effects.isEmpty)

        window.displayIfNeeded()
        let frame = try XCTUnwrap(view.superview)
        let rep = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: rep)
        let image = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: image, uniformTypeIdentifier: "public.png")
        attachment.name = "Effects window"
        attachment.lifetime = .keepAlways
        add(attachment)

        let reset = try XCTUnwrap(view.rows[2].parameters[0].menu?.items.first)
        _ = (reset.target as? NSObject)?.perform(reset.action)
        XCTAssertNil(first.fxChain.effects[2].parameters["radius"])
        XCTAssertEqual(first.fxChain.effects[2].parameters["shape"], .dropdown("Diamond"))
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
        XCTAssertEqual(first.fxChain.steps.count, 2)
        controller.show(for: 2)
        XCTAssertTrue(controller.window === window)
        XCTAssertEqual(model.selection, .deck(2))
        XCTAssertTrue(view.rows.isEmpty)
        controller.show(for: 1)
        XCTAssertEqual(view.rows.last?.id, testID)
    }
}
#endif
