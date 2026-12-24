import AppKit
import XCTest

/// Browser Source's controls in the Effects window.
@MainActor
final class FXPageControlsTests: XCTestCase {
    private final class Browser: FXPageBrowser {
        var loads: [String] = []
        func load(_ address: String) { loads.append(address) }
        func reload() { loads.append("reload") }
        func resize(width: Int, height: Int) {}
        func setDensity(_ density: Float) {}
        func setScript(_ script: String) {}
        func setMuted(_ isMuted: Bool) {}
        func setHidden(_ isHidden: Bool) {}
        func draw() {}
        func close() {}
        func goBack() {}
        func goForward() {}
        func stopLoading() {}
        func setFocused(_ isFocused: Bool) {}
        func send(_ input: FXPageInput) {}
    }

    private var pages: FXPageModel!
    private var browser = Browser()
    private var send: (@MainActor (FXPageEvent) -> Void)?
    private var model: EffectsViewModel!
    private var view: EffectsWindowView!
    private var window: NSWindow!
    private var id: UUID!

    override func setUp() async throws {
        try await super.setUp()
        browser = Browser()
        pages = FXPageModel(store: FXPageStore()) { [unowned self] _, _, _, send in
            self.send = send
            return browser
        }
        let master = MasterOutputViewModel()
        master.isActive = true
        model = EffectsViewModel(engine: FXMappingEngine(master: master, liveInputsEnabled: false, pages: pages))
        view = EffectsWindowView(model: model)
        window = NSWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: 440, height: 700)), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        id = model.add(.browserSource)
        view.layoutSubtreeIfNeeded()
    }

    override func tearDown() async throws {
        window.close()
        window = nil
        view = nil
        model = nil
        pages = nil
        send = nil
        try await super.tearDown()
    }

    private func value(_ parameter: String) -> FXValue? { model.chain.effects.first?.parameters[parameter] }

    private func parameter(_ parameter: String) throws -> FXParameterView {
        try XCTUnwrap(view.rows[0].parameters.first { $0.parameter.id == parameter })
    }

    private func control<Control: NSView>(_ id: String, as type: Control.Type = Control.self) throws -> Control {
        try XCTUnwrap(parameter(id).control as? Control)
    }

    private func type(_ text: String, in field: FXTextField) throws {
        field.beginEditing()
        let editor = try XCTUnwrap(field.textField.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    }

    func testEveryControlFitsAtTheMinimumWidth() throws {
        window.setContentSize(EffectsWindowController.minimumContentSize)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.rows[0].parameters.map(\.parameter.id),
                       ["page", "pageSize", "place", "size", "transparent", "scrollBars", "css", "sound", "turningOn"])
        for parameter in view.rows[0].parameters {
            XCTAssertGreaterThanOrEqual(parameter.control.frame.minX, FXLook.labelWidth, parameter.parameter.id)
            for part in parameter.control.subviews + [parameter.control] where part.superview === parameter {
                XCTAssertLessThanOrEqual(part.frame.maxX, parameter.bounds.maxX, parameter.parameter.id)
                XCTAssertLessThanOrEqual(part.frame.maxY, parameter.bounds.maxY, parameter.parameter.id)
            }
        }
        let page: FXPageControl = try control("page")
        XCTAssertGreaterThan(page.field.frame.width, 200)
        XCTAssertFalse(page.field.frame.intersects(page.use.frame))
        XCTAssertFalse(page.use.frame.intersects(page.reload.frame))
        XCTAssertLessThanOrEqual(page.more.frame.maxX, page.bounds.maxX)
    }

    // MARK: Page

    func testThePageOpensToBeUsed() throws {
        let page: FXPageControl = try control("page")
        var opened: [FXLivePage] = []
        pages.openLivePage = { opened.append($0) }
        XCTAssertFalse(page.use.isEnabled, "there is no page yet")
        try type("example.com/chat", in: page.field)
        XCTAssertTrue(page.use.isEnabled)
        page.use.onPress()
        XCTAssertEqual(opened.map(\.state.address), ["https://example.com/chat"])
        try type("", in: page.field)
        XCTAssertFalse(page.use.isEnabled)
    }

    func testAnAddressGoesOutOnceItIsTyped() throws {
        let page: FXPageControl = try control("page")
        XCTAssertFalse(page.reload.isEnabled)
        page.field.beginEditing()
        let editor = try XCTUnwrap(page.field.textField.currentEditor() as? NSTextView)
        editor.insertText("example.co", replacementRange: NSRange(location: 0, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(value("page"), "every letter would load a page")
        editor.insertText("m/chat", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(value("page"), .text("https://example.com/chat"))
        XCTAssertEqual(page.field.textField.stringValue, "example.com/chat")
        XCTAssertTrue(page.reload.isEnabled)

        try type("no page", in: page.field)
        XCTAssertEqual(value("page"), .text("https://example.com/chat"))
        XCTAssertEqual(page.field.textField.stringValue, "example.com/chat")

        let long = "https://example.com/widget?token=" + String(repeating: "a", count: 300)
        try type(long, in: page.field)
        XCTAssertEqual(value("page"), .text(long), "longer than an effect's text")

        try type("", in: page.field)
        XCTAssertEqual(value("page"), .text(""))
        XCTAssertFalse(page.reload.isEnabled)
    }

    func testTheMenuOffersTheOpenTabsAndAFile() throws {
        let page: FXPageControl = try control("page")
        XCTAssertEqual(page.makeMenu().items.map(\.title), ["Choose HTML File…"])
        pages.openTabs = { [("Live chat", "https://chat.example/overlay"), ("", "https://example.com/")] }
        let menu = page.makeMenu()
        XCTAssertEqual(menu.items.map(\.title), ["Open Tabs", "Live chat", "example.com/", "", "Choose HTML File…"])
        XCTAssertEqual(menu.items[1].subtitle, "chat.example/overlay")
        menu.performActionForItem(at: 1)
        XCTAssertEqual(value("page"), .text("https://chat.example/overlay"))
        XCTAssertEqual(page.field.textField.stringValue, "chat.example/overlay")
    }

    func testAPageThatFailedSaysSoOnItsReloadButton() throws {
        let page: FXPageControl = try control("page")
        try type("example.com", in: page.field)
        pages.endTurn()
        XCTAssertNotEqual(page.reload.restingTint, .systemOrange)
        send?(.failed("ERR_NAME_NOT_RESOLVED"))
        XCTAssertEqual(page.reload.restingTint, .systemOrange)
        XCTAssertTrue(page.reload.toolTip?.contains("ERR_NAME_NOT_RESOLVED") == true)
        page.reload.performClick(nil)
        XCTAssertEqual(browser.loads, ["https://example.com"])
        XCTAssertNotEqual(page.reload.restingTint, .systemOrange)
        page.reload.performClick(nil)
        XCTAssertEqual(browser.loads, ["https://example.com", "reload"])
    }

    // MARK: Page size

    func testPageSizeTakesAUsualSizeOrAnyOther() throws {
        let size: FXPageSizeControl = try control("pageSize")
        func fields() -> [String] { size.fields.map(\.textField.stringValue) }
        XCTAssertEqual(size.popup.titleOfSelectedItem, "1920 × 1080")
        size.popup.selectItem(withTitle: "480 × 720")
        size.popup.sendAction(size.popup.action, to: size.popup.target)
        XCTAssertEqual(value("pageSize"), .point(SIMD2(480, 720)))
        XCTAssertEqual(fields(), ["480", "720"])
        try type("500", in: size.fields[0])
        XCTAssertEqual(value("pageSize"), .point(SIMD2(500, 720)))
        XCTAssertEqual(size.popup.titleOfSelectedItem, "Custom")
        try type("99999", in: size.fields[1])
        XCTAssertEqual(value("pageSize"), .point(SIMD2(500, 3840)))
        XCTAssertEqual(fields(), ["500", "3840"])
        try type("wide", in: size.fields[0])
        XCTAssertEqual(fields(), ["500", "3840"])
        try type("1920", in: size.fields[0])
        try type("1080", in: size.fields[1])
        XCTAssertEqual(size.popup.titleOfSelectedItem, "1920 × 1080")

        size.popup.selectItem(withTitle: "Custom")
        size.popup.sendAction(size.popup.action, to: size.popup.target)
        XCTAssertTrue(size.fields[0].isEditing)
        size.fields[0].endEditing()
        XCTAssertEqual(value("pageSize"), .point(SIMD2(1920, 1080)))
    }

    /// Digits typed after a Tab that let go of the keyboard would reach the mapped keys.
    func testTabGoesFromThePagesWidthToItsHeight() throws {
        let size: FXPageSizeControl = try control("pageSize")
        func type(_ text: String, then command: Selector) throws {
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            editor.insertText(text, replacementRange: editor.selectedRange())
            editor.doCommand(by: command)
        }
        size.fields[0].beginEditing()
        try type("1000", then: #selector(NSResponder.insertTab(_:)))
        XCTAssertFalse(size.fields[0].isEditing)
        XCTAssertTrue(size.fields[1].isEditing)
        try type("500", then: #selector(NSResponder.insertBacktab(_:)))
        XCTAssertEqual(value("pageSize"), .point(SIMD2(1000, 500)))
        XCTAssertTrue(size.fields[0].isEditing)
        try type("900", then: #selector(NSResponder.insertTab(_:)))
        try type("600", then: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(value("pageSize"), .point(SIMD2(900, 600)))
        XCTAssertFalse(size.fields[1].isEditing)
        XCTAssertFalse(window.firstResponder is NSText)
    }

    // MARK: Place

    /// Drags in the pad, in parts of the picture.
    private func drag(_ pad: FXPlacePad, from: SIMD2<Float>, to: SIMD2<Float>) throws {
        func event(_ type: NSEvent.EventType, _ place: SIMD2<Float>) throws -> NSEvent {
            let rect = pad.padRect
            let point = NSPoint(x: rect.minX + CGFloat(place.x) * rect.width, y: rect.minY + CGFloat(place.y) * rect.height)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: pad.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                    pressure: 1))
        }
        pad.mouseDown(with: try event(.leftMouseDown, from))
        pad.mouseDragged(with: try event(.leftMouseDragged, to))
        pad.mouseUp(with: try event(.leftMouseUp, to))
    }

    private func place() throws -> SIMD2<Float> {
        guard case .point(let point)? = value("place") else { throw XCTSkip("not a point") }
        return point
    }

    func testTheBoxMovesAndStopsAtTheMiddleAndTheEdges() throws {
        let pad: FXPlacePad = try control("place")
        XCTAssertEqual(pad.box, SIMD2(1, 1))
        model.update(id) { $0.parameters["size"] = .slider(0.5) }
        view.rows[0].show(model.chain.effects[0])
        XCTAssertEqual(pad.box, SIMD2(0.5, 0.5))

        // By as much as the pointer moves, not to where it is.
        try drag(pad, from: SIMD2(0.4, 0.4), to: SIMD2(0.5, 0.5))
        XCTAssertEqual(try place().x, 0.6, accuracy: 0.001)
        XCTAssertEqual(try place().y, 0.6, accuracy: 0.001)
        XCTAssertEqual(try parameter("place").readoutText, "X  0.60\nY  0.60")
        try drag(pad, from: SIMD2(0.6, 0.6), to: SIMD2(0.51, 0.76))
        XCTAssertEqual(try place(), SIMD2(0.5, 0.75), "the middle, and the page's edge at the picture's")
        try drag(pad, from: SIMD2(0.5, 0.75), to: SIMD2(3, -3))
        XCTAssertEqual(try place(), SIMD2(1, 0))
    }

    func testACornerChangesTheSize() throws {
        let pad: FXPlacePad = try control("place")
        let slider: FXSlider = try control("size")
        try drag(pad, from: SIMD2(1, 1), to: SIMD2(0.75, 0.75))
        XCTAssertEqual(slider.slider.floatValue, 0.5, accuracy: 0.001)
        XCTAssertEqual(value("size"), .slider(slider.slider.floatValue), "the slider shows it")
        XCTAssertNil(value("place"))
        // The box follows the slider, and the page's shape.
        slider.slider.floatValue = 0.8
        slider.slider.sendAction(slider.slider.action, to: slider.slider.target)
        XCTAssertEqual(pad.box.x, 0.8, accuracy: 0.001)
        let size: FXPageSizeControl = try control("pageSize")
        size.popup.selectItem(withTitle: "480 × 720")
        size.popup.sendAction(size.popup.action, to: size.popup.target)
        XCTAssertEqual(pad.box.y, 0.8, accuracy: 0.001)
        XCTAssertEqual(pad.box.x, 0.8 * (480.0 / 720) / (16.0 / 9), accuracy: 0.001)
        try drag(pad, from: SIMD2(0.5 + pad.box.x / 2, 0.9), to: SIMD2(0.69, 0.995))
        XCTAssertEqual(value("size"), .slider(1), "it stops where the page just fits")
        try drag(pad, from: SIMD2(0.5 + pad.box.x / 2, 1), to: SIMD2(0.5, 0.5))
        XCTAssertEqual(value("size"), .slider(0.05))
        // All of a box this small would be corners.
        try drag(pad, from: SIMD2(0.5, 0.5), to: SIMD2(0.3, 0.5))
        XCTAssertEqual(value("size"), .slider(0.05))
        XCTAssertEqual(try place().x, 0.3, accuracy: 0.001)
    }

    /// The size goes on from what it was, however the pointer grabs the corner.
    func testACornerGrabbedOffItsCenterDoesNotChangeTheSize() throws {
        let pad: FXPlacePad = try control("place")
        for page in [SIMD2<Float>(1920, 1080), SIMD2(480, 720), SIMD2(400, 1080)] {
            for offset in [SIMD2<Float>(5, 0), SIMD2(-5, 6), SIMD2(0, -6.5)] {
                show(["pageSize": .point(page), "size": .slider(0.9)])
                let part = offset / SIMD2(Float(pad.padRect.width), Float(pad.padRect.height))
                let from = SIMD2(0.5 + pad.box.x / 2, 0.5 + pad.box.y / 2) + part
                try drag(pad, from: from, to: from)
                XCTAssertEqual(pad.scale, 0.9, accuracy: 0.001, "\(page) \(offset)")
                XCTAssertNil(value("place"))
                try drag(pad, from: from, to: from - pad.box / 9)
                XCTAssertEqual(pad.scale, 0.7, accuracy: 0.001, "\(page) \(offset)")
            }
        }
    }

    /// A strip's short side hardly moves: a drag along the long one counts.
    func testAStripsCornerFollowsADragAlongTheStrip() throws {
        let pad: FXPlacePad = try control("place")
        for height in [Float(200), 100] {
            for drop in [Float(-3), 0, 3] {
                show(["pageSize": .point(SIMD2(1920, height))])
                let from = SIMD2(1, 0.5 + pad.box.y / 2)
                try drag(pad, from: from, to: from + SIMD2(-50, drop) / SIMD2(Float(pad.padRect.width), Float(pad.padRect.height)))
                XCTAssertEqual(pad.scale, 0.56, accuracy: 0.03, "\(height) \(drop)")
            }
        }
    }

    /// A page larger than the picture has its corners at the picture's edges.
    func testALargePageCanBeMadeSmallerByItsCorners() throws {
        let pad: FXPlacePad = try control("place")
        for (page, scale) in [(SIMD2<Float>(1920, 1080), Float(1.13)), (SIMD2(1920, 1080), 2), (SIMD2(480, 720), 2)] {
            for corner in [SIMD2<Float>(-1, -1), SIMD2(1, -1), SIMD2(-1, 1), SIMD2(1, 1)] {
                show(["pageSize": .point(page), "size": .slider(scale)])
                let from = 0.5 + corner * SIMD2(min(pad.box.x, 1), min(pad.box.y, 1)) / 2
                try drag(pad, from: from, to: from - corner * pad.box / scale * 0.2)
                XCTAssertEqual(pad.scale, scale - 0.4, accuracy: 0.001, "\(page) \(scale) \(corner)")
                XCTAssertNil(value("place"))
                show(["pageSize": .point(page), "size": .slider(scale)])
                try drag(pad, from: from, to: from - corner * 2)
                XCTAssertEqual(pad.scale, 0.05, accuracy: 0.001, "all the way in one drag")
            }
        }
        // Where the middle is next to a corner of the picture, that corner is not a hair trigger.
        show(["size": .slider(2), "place": .point(SIMD2(0.02, 0.02))])
        try drag(pad, from: SIMD2(0, 0), to: SIMD2(0.05, 0.05))
        XCTAssertEqual(pad.scale, 1.9, accuracy: 0.001)
    }

    private func show(_ parameters: [String: FXValue]) {
        model.update(id) { $0.parameters = parameters }
        view.rows[0].show(model.chain.effects[0])
    }

    /// AppKit throws for a cursor's area that is nowhere in the view, as a corner of a large page is.
    func testAPageOfAnySizeAndPlaceShowsInThePad() throws {
        let pad: FXPlacePad = try control("place")
        let bitmap = try XCTUnwrap(pad.bitmapImageRepForCachingDisplay(in: pad.bounds))
        for page in [SIMD2<Float>(1920, 1080), SIMD2(64, 3840), SIMD2(3840, 64)] {
            for scale in [Float(0.05), 0.5, 1, 1.1, 1.5, 2] {
                for place in [SIMD2<Float>(0.5, 0.5), SIMD2(0, 0), SIMD2(1, 1), SIMD2(0, 1), SIMD2(1, 0.3)] {
                    show(["pageSize": .point(page), "size": .slider(scale), "place": .point(place)])
                    XCTAssertEqual(pad.scale, scale)
                    pad.resetCursorRects()
                    pad.cacheDisplay(in: pad.bounds, to: bitmap)
                }
            }
        }
    }

    func testPlaceAndSizeCanBeMappedAndThePagesSettingsCannot() throws {
        let midi = model.engine.midi
        midi.toggleMappingMode()
        defer { midi.cancelMapping() }
        view.refreshMapping()
        view.layoutSubtreeIfNeeded()
        let marked = view.rows[0].parameters.filter { !$0.markers.isEmpty }.map(\.parameter.id)
        XCTAssertEqual(marked, ["place", "size", "transparent", "scrollBars", "sound", "turningOn"])
        let pad: FXPlacePad = try control("place")
        let halves = try parameter("place").markers.map(\.frame)
        XCTAssertEqual(halves.count, 2)
        XCTAssertEqual(halves[0].union(halves[1]), pad.convert(pad.padRect, to: try parameter("place")))
    }

    // MARK: Custom CSS

    func testCSSUnfoldsIsSentAsItIsTypedAndGivesTheKeyboardBack() throws {
        let row = view.rows[0]
        let css: FXCSSControl = try control("css")
        let folded = row.frame.height
        css.button.performClick(nil)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.rows[0] === row)
        XCTAssertEqual(row.frame.height, folded + FXCSSControl.gap + FXCSSControl.editorHeight)
        XCTAssertTrue(window.firstResponder === css.editor)
        css.editor.insertText("p { color: \"red\" }", replacementRange: css.editor.selectedRange())
        XCTAssertEqual(value("css"), .text("p { color: \"red\" }"))
        css.editor.insertText("\n", replacementRange: css.editor.selectedRange())
        XCTAssertEqual(value("css"), .text("p { color: \"red\" }\n"), "Return starts a line")
        css.editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(window.firstResponder is NSText)
        XCTAssertFalse(css.editor.acceptsFirstResponder)

        // A row made anew is as it was.
        model.add(.invert)
        view.layoutSubtreeIfNeeded()
        let next: FXCSSControl = try control("css")
        XCTAssertFalse(next === css)
        XCTAssertTrue(next.isOpen)
        XCTAssertEqual(next.editor.string, "p { color: \"red\" }\n")
        XCTAssertFalse(window.firstResponder is NSText)
        next.editor.beginEditing()
        next.button.performClick(nil)
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.firstResponder is NSText)
        XCTAssertEqual(view.rows[0].frame.height, folded)
    }

    /// A control that waits for its input would learn the first key typed.
    func testTypingEndsAWaitForInput() throws {
        let store = model.engine.midi.store
        let css: FXCSSControl = try control("css"), size: FXPageSizeControl = try control("pageSize")
        let page: FXPageControl = try control("page")
        for begin in [{ page.field.beginEditing() }, { size.fields[1].beginEditing() }, { css.button.performClick(nil) }] {
            store.pendingEffect = FXMappingTarget(scope: .master, kindID: "browser-source", number: 1, control: .on)
            begin()
            XCTAssertNil(store.pendingEffect)
        }
        window.makeFirstResponder(nil)
    }

    /// Values set elsewhere show, and are not sent back.
    func testAPresetsSettingsShow() throws {
        let effect = FXInstance(.browserSource, id: id, parameters: [
            "page": .text("https://example.com/2"), "pageSize": .point(SIMD2(800, 600)), "place": .point(SIMD2(0.2, 0.3)),
            "size": .slider(0.4), "css": .text("a {}"),
        ])
        view.rows[0].show(effect)
        let page: FXPageControl = try control("page"), size: FXPageSizeControl = try control("pageSize")
        let pad: FXPlacePad = try control("place"), css: FXCSSControl = try control("css")
        XCTAssertEqual(page.field.textField.stringValue, "example.com/2")
        XCTAssertEqual(size.popup.titleOfSelectedItem, "800 × 600")
        XCTAssertEqual(pad.point, SIMD2(0.2, 0.3))
        XCTAssertEqual(pad.box.y, 0.4, accuracy: 0.001)
        XCTAssertEqual(css.editor.string, "a {}")
        XCTAssertNil(value("page"))
        XCTAssertNil(value("css"))
    }
}
