import AppKit
import XCTest

@MainActor
final class FXPickerTests: XCTestCase {
    private var chosen: [String] = []
    private var dismissed = 0

    private func makePicker(chain: FXChain = FXChain()) -> FXPicker {
        let picker = FXPicker(chain: chain, choose: { [weak self] definition in
            self?.chosen.append(definition.id)
        }, dismiss: { [weak self] in self?.dismissed += 1 })
        _ = picker.view
        return picker
    }

    private func type(_ text: String, in picker: FXPicker) {
        picker.searchField.stringValue = text
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.searchField))
    }

    @discardableResult
    private func press(_ command: Selector, in picker: FXPicker) -> Bool {
        picker.control(picker.searchField, textView: NSTextView(), doCommandBy: command)
    }

    private func counts(_ picker: FXPicker) -> [Int] { picker.chips.map(\.chip.count) }

    func testEveryEffectShowsByCategoryAndChipsFilter() {
        let picker = makePicker()
        XCTAssertEqual(picker.visible.map(\.id), FXDefinition.all.map(\.id))
        XCTAssertEqual(counts(picker), [FXDefinition.all.count, 6, 7, 3, 3, 7, 5])
        XCTAssertEqual(picker.chips.map(\.chip.isOn), [true, false, false, false, false, false, false])
        XCTAssertEqual(picker.selected?.id, "color-adjust")
        XCTAssertLessThanOrEqual(picker.chips.last?.chip.frame.maxX ?? .infinity, FXPicker.width - 12,
                                 "every chip fits on one line")

        picker.chips[2].chip.performClick(nil)
        XCTAssertEqual(picker.filter, .category(.geometry))
        XCTAssertEqual(picker.visible.map(\.id), ["transform", "crop", "mirror", "kaleidoscope", "tile", "wave-warp", "displace"])
        XCTAssertEqual(picker.selected?.id, "transform")
        XCTAssertEqual(picker.chips.map(\.chip.isOn), [false, false, true, false, false, false, false])
        XCTAssertTrue(picker.tiles["invert"]?.isHidden == true)
        XCTAssertTrue(picker.tiles["tile"]?.isHidden == false)

        // ⌘1–⌘7 pick the chips in order, before the menu bar sees them.
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                     windowNumber: 0, context: nil, characters: "4", charactersIgnoringModifiers: "4",
                                     isARepeat: false, keyCode: 21)
        XCTAssertTrue(picker.view.performKeyEquivalent(with: event!))
        XCTAssertEqual(picker.filter, .category(.stylize))
        XCTAssertEqual(picker.visible.map(\.id), ["pixelate", "ascii-art", "halftone"])
        let eight = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                     windowNumber: 0, context: nil, characters: "8", charactersIgnoringModifiers: "8",
                                     isARepeat: false, keyCode: 28)
        XCTAssertFalse(picker.view.performKeyEquivalent(with: eight!), "no eighth chip")
        let capsLock = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .capsLock],
                                        timestamp: 0, windowNumber: 0, context: nil, characters: "1",
                                        charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18)
        XCTAssertTrue(picker.view.performKeyEquivalent(with: capsLock!), "Caps Lock leaves the shortcut alone")
        XCTAssertEqual(picker.filter, .all)
        // AZERTY types "é" on the 2 key without Shift.
        let azerty = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: "é", charactersIgnoringModifiers: "é",
                                      isARepeat: false, keyCode: 19)
        XCTAssertTrue(picker.view.performKeyEquivalent(with: azerty!), "the key, not its character")
        XCTAssertEqual(picker.filter, .category(.color))
    }

    /// A hidden tile keeps its old place under the shown ones, so the pointer
    /// can enter it.
    func testHiddenTilesIgnoreThePointer() throws {
        let picker = makePicker()
        type("inv", in: picker)
        XCTAssertEqual(picker.selected?.id, "invert")
        let hidden = try XCTUnwrap(picker.tiles["color-adjust"])
        XCTAssertTrue(hidden.isHidden)
        let entered = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
                                                           timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                                           trackingNumber: 0, userData: nil))
        hidden.mouseEntered(with: entered)
        XCTAssertEqual(picker.selected?.id, "invert")
        type("", in: picker)
        hidden.mouseEntered(with: entered)
        XCTAssertEqual(picker.selected?.id, "color-adjust", "shown again")
    }

    private func isInView(_ id: String, _ picker: FXPicker) throws -> Bool {
        let tile = try XCTUnwrap(picker.tiles[id])
        return try XCTUnwrap(tile.enclosingScrollView).contentView.bounds.contains(tile.frame)
    }

    /// However many effects there are, the popover keeps a height that fits
    /// beside a window, and the list scrolls to the selection.
    func testTheListScrollsToTheSelection() throws {
        let picker = makePicker()
        let scroll = try XCTUnwrap(picker.tiles["invert"]?.enclosingScrollView)
        XCTAssertEqual(scroll.frame.height, FXPicker.maxListHeight)
        XCTAssertEqual(picker.preferredContentSize.height, picker.view.frame.height)
        XCTAssertLessThanOrEqual(picker.view.frame.height, 580)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).frame.height, scroll.frame.height)
        let last = try XCTUnwrap(FXDefinition.all.last?.id)
        XCTAssertFalse(try isInView(last, picker))

        for _ in picker.visible { press(#selector(NSResponder.moveRight(_:)), in: picker) }
        XCTAssertEqual(picker.selected?.id, last)
        XCTAssertTrue(try isInView(last, picker))
        XCTAssertFalse(try isInView("color-adjust", picker))

        // A shorter list never stays scrolled past its end.
        type("inv", in: picker)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0)
        XCTAssertTrue(try isInView("invert", picker))
        type("strobe", in: picker)
        XCTAssertEqual(picker.selected?.id, "strobe")
        press(#selector(NSResponder.cancelOperation(_:)), in: picker)
        XCTAssertEqual(picker.selected?.id, "strobe")
        XCTAssertTrue(try isInView("strobe", picker), "clearing the search keeps the selection in view")

        for _ in picker.visible { press(#selector(NSResponder.moveRight(_:)), in: picker) }
        for _ in picker.visible { press(#selector(NSResponder.moveLeft(_:)), in: picker) }
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, "back at the top, with the first header")
    }

    /// A tile cut off at the end of the list goes on under the footer, where
    /// letting go of a press cancels it.
    func testReleasingOnTheHiddenPartOfATileCancels() throws {
        let picker = makePicker()
        let window = NSWindow(contentRect: picker.view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = picker.view
        let tile = try XCTUnwrap(picker.tiles["blur"])
        XCTAssertFalse(try isInView("blur", picker))
        func release(atY y: CGFloat) throws {
            let point = tile.convert(NSPoint(x: tile.bounds.midX, y: y), to: nil)
            tile.mouseUp(with: try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)))
        }
        try release(atY: FXPickerTile.height - 4)
        XCTAssertEqual(chosen, [])
        try release(atY: 4)
        XCTAssertEqual(chosen, ["blur"])
    }

    /// The arrows scroll tiles under a resting pointer, which must not take
    /// the selection until it moves or scrolls the list itself.
    func testScrollingWithTheArrowsIgnoresARestingPointer() throws {
        let picker = makePicker()
        let tile = try XCTUnwrap(picker.tiles["blur"])
        let entered = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
                                                           timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                                           trackingNumber: 0, userData: nil))
        let moved = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [],
                                                     timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                                     clickCount: 0, pressure: 0))
        press(#selector(NSResponder.moveRight(_:)), in: picker)
        tile.mouseEntered(with: entered)
        XCTAssertEqual(picker.selected?.id, "duotone")
        tile.mouseMoved(with: moved)
        XCTAssertEqual(picker.selected?.id, "blur")

        press(#selector(NSResponder.moveRight(_:)), in: picker)
        XCTAssertEqual(picker.selected?.id, "glow")
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: tile.enclosingScrollView)
        tile.mouseEntered(with: entered)
        XCTAssertEqual(picker.selected?.id, "blur")
    }

    func testSearchKeepsCategoriesAndTheSize() {
        let picker = makePicker()
        let size = picker.view.frame.size
        type("gl", in: picker)
        XCTAssertEqual(picker.visible.map(\.id), ["glow", "glitch", "time-glitch"])
        XCTAssertEqual(counts(picker), [3, 0, 0, 0, 1, 2, 0])
        XCTAssertEqual(picker.selected?.id, "glow")
        XCTAssertEqual(picker.view.frame.size, size, "typing never resizes the popover")
        let glow = picker.tiles["glow"]?.frame ?? .zero
        let glitch = picker.tiles["glitch"]?.frame ?? .zero
        XCTAssertGreaterThan(glitch.minY, glow.maxY, "each category keeps its own section")

        // A chip narrows the search further; a category without matches shows none.
        picker.setFilter(.category(.color))
        XCTAssertTrue(picker.visible.isEmpty)
        XCTAssertNil(picker.selected)
        press(#selector(NSResponder.insertNewline(_:)), in: picker)
        XCTAssertEqual(chosen, [])
        picker.setFilter(.all)
        press(#selector(NSResponder.insertNewline(_:)), in: picker)
        XCTAssertEqual(chosen, ["glow"])
    }

    func testArrowsMoveThroughTheGrid() {
        let picker = makePicker()
        func move(_ command: Selector, expect id: String, line: UInt = #line) {
            XCTAssertTrue(press(command, in: picker), line: line)
            XCTAssertEqual(picker.selected?.id, id, line: line)
            XCTAssertTrue(picker.tiles[id]?.isSelected == true, line: line)
        }
        move(#selector(NSResponder.moveRight(_:)), expect: "duotone")
        move(#selector(NSResponder.moveDown(_:)), expect: "crop")
        move(#selector(NSResponder.moveDown(_:)), expect: "displace")
        move(#selector(NSResponder.moveDown(_:)), expect: "pixelate")
        move(#selector(NSResponder.moveDown(_:)), expect: "blur")
        move(#selector(NSResponder.moveRight(_:)), expect: "glow")
        move(#selector(NSResponder.moveRight(_:)), expect: "edge-detect")
        // Right walks on into the next category.
        move(#selector(NSResponder.moveRight(_:)), expect: "rgb-shift")
        move(#selector(NSResponder.moveUp(_:)), expect: "blur")
        move(#selector(NSResponder.moveUp(_:)), expect: "pixelate")
        move(#selector(NSResponder.moveLeft(_:)), expect: "displace")
        move(#selector(NSResponder.moveLeft(_:)), expect: "wave-warp")
        move(#selector(NSResponder.moveUp(_:)), expect: "chroma-key")
        move(#selector(NSResponder.moveLeft(_:)), expect: "luma-key")
        move(#selector(NSResponder.moveRight(_:)), expect: "chroma-key")
        move(#selector(NSResponder.moveUp(_:)), expect: "chroma-key")
        move(#selector(NSResponder.moveDown(_:)), expect: "wave-warp")
        // From the end of a full row, a shorter row takes the tile closest in x.
        move(#selector(NSResponder.moveDown(_:)), expect: "displace")
        move(#selector(NSResponder.moveRight(_:)), expect: "pixelate")
        move(#selector(NSResponder.moveRight(_:)), expect: "ascii-art")
        move(#selector(NSResponder.moveRight(_:)), expect: "halftone")
        move(#selector(NSResponder.moveDown(_:)), expect: "edge-detect")
        for id in ["rgb-shift", "glitch", "time-glitch", "vhs", "feedback", "echo"] {
            move(#selector(NSResponder.moveRight(_:)), expect: id)
        }
        move(#selector(NSResponder.moveUp(_:)), expect: "edge-detect")
        press(#selector(NSResponder.insertNewline(_:)), in: picker)
        XCTAssertEqual(chosen, ["edge-detect"])
    }

    func testEscapeClearsTheSearchThenCloses() {
        let picker = makePicker()
        type("blur", in: picker)
        XCTAssertEqual(picker.visible.map(\.id), ["blur"])
        press(#selector(NSResponder.cancelOperation(_:)), in: picker)
        XCTAssertEqual(picker.searchField.stringValue, "")
        XCTAssertEqual(picker.visible.count, FXDefinition.all.count)
        XCTAssertEqual(dismissed, 0)
        press(#selector(NSResponder.cancelOperation(_:)), in: picker)
        XCTAssertEqual(dismissed, 1)
        XCTAssertFalse(press(#selector(NSResponder.deleteBackward(_:)), in: picker), "editing stays with the field")
    }

    /// The search field's clear button shows every effect again.
    func testClearingTheSearchWithItsButtonShowsEveryEffect() throws {
        let picker = makePicker()
        let window = NSWindow(contentRect: picker.view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = picker.view
        XCTAssertTrue(window.makeFirstResponder(picker.searchField))
        let editor = try XCTUnwrap(picker.searchField.currentEditor() as? NSTextView)
        editor.insertText("blur", replacementRange: editor.selectedRange())
        XCTAssertLessThan(picker.visible.count, FXDefinition.all.count)
        let clear = try XCTUnwrap((picker.searchField.cell as? NSSearchFieldCell)?.cancelButtonCell)
        NSApp.sendAction(try XCTUnwrap(clear.action), to: clear.target, from: clear)
        XCTAssertEqual(picker.searchField.stringValue, "")
        XCTAssertEqual(picker.visible.count, FXDefinition.all.count)
        XCTAssertEqual(picker.chips.first?.chip.count, FXDefinition.all.count)
    }

    private func frames(_ count: Int) throws -> [CGImage] {
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        return Array(repeating: image, count: count)
    }

    /// Lets the asset loader answer, with nothing in the test bundle.
    private func settle() {
        let settled = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
    }

    /// Every moving effect loops, selected or not, and the others stay still.
    func testMovingEffectsLoop() throws {
        let picker = makePicker()
        settle()
        XCTAssertFalse(picker.tiles.values.contains { $0.isPlayingMotion })
        picker.show(motions: ["strobe": try frames(2), "glitch": try frames(24)])
        XCTAssertEqual(picker.tiles.filter { $0.value.isPlayingMotion }.keys.sorted(), ["glitch", "strobe"])
        XCTAssertNotEqual(picker.selected?.id, "strobe")
    }

    func testBadgesCountTheChain() {
        let picker = makePicker(chain: FXChain([FXInstance(.blur), FXInstance(.glow), FXInstance(.blur, enabled: false)]))
        XCTAssertEqual(picker.tiles["blur"]?.badgeText, "×2")
        XCTAssertEqual(picker.tiles["glow"]?.badgeText, "×1")
        XCTAssertNil(picker.tiles["invert"]?.badgeText)
    }
}
