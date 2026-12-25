import AppKit
import XCTest

/// An effect's page while somebody uses it: `FXLivePage`, and the view that shows it.
@MainActor
final class FXLivePageTests: XCTestCase {
    private typealias Browser = FXPageModelTests.Browser

    private var browsers: [Browser] = []
    private let store = FXPageStore()
    private var model: FXPageModel!
    private var window: NSWindow!

    override func setUp() async throws {
        try await super.setUp()
        browsers = []
        model = FXPageModel(store: store) { [unowned self] page, _, _, send in
            let browser = Browser(page, send: send)
            browsers.append(browser)
            return browser
        }
    }

    override func tearDown() async throws {
        window?.close()
        window = nil
        model = nil
        browsers = []
        try await super.tearDown()
    }

    private func effect(_ address: String = "https://example.com/", _ parameters: [String: FXValue] = [:],
                        id: UUID = UUID(), enabled: Bool = true) -> FXInstance {
        FXInstance(.browserSource, id: id, enabled: enabled, parameters: [
            "page": .text(address), "turningOn": .dropdown("Keep running")
        ].merging(parameters) { $1 })
    }

    private func set(_ effects: [FXInstance], in scope: FXScope = .deck(1)) {
        model.set(FXChain(effects).pages, in: scope)
        model.endTurn()
    }

    /// A page of 400 × 200 on Deck 1.
    private func open(_ parameters: [String: FXValue] = [:]) throws -> (page: FXLivePage, browser: Browser) {
        let one = effect("https://example.com/", ["pageSize": .point(SIMD2(400, 200))].merging(parameters) { $1 })
        set([one])
        let browser = try XCTUnwrap(browsers.last)
        browser.calls = []
        return (try XCTUnwrap(model.livePage(of: one.id)), browser)
    }

    // MARK: The page

    func testItSaysWhatThePageIsAndWhose() throws {
        let one = effect("https://example.com/", ["pageSize": .point(SIMD2(800, 600))])
        XCTAssertNil(model.livePage(of: one.id))
        set([one], in: .master)
        let other = effect("https://example.com/", ["pageSize": .point(SIMD2(800, 600))], enabled: false)
        set([other], in: .deck(2))
        let page = try XCTUnwrap(model.livePage(of: one.id))
        XCTAssertTrue(page === model.livePage(of: other.id), "both show one page")
        XCTAssertEqual(page.state.scopes, [FXScope.deck(2), .master].sorted { $0.order < $1.order })
        XCTAssertTrue(page.state.isOn)
        XCTAssertEqual([page.state.width, page.state.height], [800, 600])
        XCTAssertEqual(page.state.address, "https://example.com/")

        let send = browsers[0].send
        send(.moved("https://example.com/next"))
        send(.titled("Next"))
        send(.loading(false, canGoBack: true, canGoForward: false))
        XCTAssertEqual(page.state.address, "https://example.com/next")
        XCTAssertEqual(page.state.title, "Next")
        XCTAssertTrue(page.state.canGoBack)
        send(.failed("No network"))
        XCTAssertEqual(page.state.failure, "No network")

        set([], in: .master)
        XCTAssertEqual(page.state.scopes, [FXScope.deck(2)])
        XCTAssertFalse(page.state.isOn)
        XCTAssertFalse(page.state.isClosed)
        set([], in: .deck(2))
        XCTAssertTrue(page.state.isClosed)
    }

    func testChangesAreSentWhenAPageOpensOrCloses() {
        var changes = 0
        let observer = model.changes.sink { changes += 1 }
        let one = effect()
        set([one])
        XCTAssertEqual(changes, 1)
        set([])
        XCTAssertEqual(changes, 2)
        _ = observer
    }

    func testItDrawsWhileItIsUsed() throws {
        let (page, browser) = try open(), now = CACurrentMediaTime()
        model.drawPages(now: now)
        XCTAssertEqual(browser.taken(drawing: true), [], "no output asks for it")
        page.use(density: 1.5)
        XCTAssertEqual(browser.taken(drawing: true), ["show", "draw"])
        model.drawPages(now: now + 1)
        XCTAssertEqual(browser.taken(drawing: true), ["density 1.5", "draw"])
        browser.send(.drew(try FXPagePicturesTests.surface()))
        XCTAssertNotNil(page.picture)
        page.stopUsing()
        model.drawPages(now: now + 2)
        XCTAssertEqual(browser.taken(drawing: true), ["hide"])
        XCTAssertNil(page.picture, "it would be an old one the next time")
    }

    /// An output that shows the page small must not have to thin out a picture many times as fine.
    func testAnOutputLimitsHowSharpItIsForItsUser() throws {
        // Half a pixel of the output for each of the page's.
        let one = effect("https://example.com/", ["pageSize": .point(SIMD2(400, 200)), "size": .slider(0.1)])
        set([one])
        let page = try XCTUnwrap(model.livePage(of: one.id)), browser = browsers[0], start = CACurrentMediaTime()
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        page.use(density: 2)
        model.drawPages(now: start + 0.3)
        XCTAssertEqual(browser.taken().last, "density 2.0")
        browser.send(.drew(try FXPagePicturesTests.surface()))
        for tick in 0..<30 {
            _ = store.pictures(for: FXChain([one]), width: 1920, height: 1080, device: device, now: start + 1 + Double(tick) * 0.1)
            model.drawPages(now: start + 1 + Double(tick) * 0.1)
        }
        XCTAssertEqual(browser.taken(), ["density 1.0"])
        page.stopUsing()
        for tick in 0..<30 {
            _ = store.pictures(for: FXChain([one]), width: 1920, height: 1080, device: device, now: start + 5 + Double(tick) * 0.1)
            model.drawPages(now: start + 5 + Double(tick) * 0.1)
        }
        XCTAssertEqual(browser.taken(), ["density 0.5"])
    }

    func testTheKeyboardComesAndGoes() throws {
        let (page, browser) = try open()
        browser.send(.editing(true))
        XCTAssertFalse(page.isTyping, "it does not have the keyboard")
        page.setFocused(true)
        page.setFocused(true)
        XCTAssertTrue(page.isTyping)
        browser.send(.editing(false))
        XCTAssertFalse(page.isTyping)
        browser.send(.editing(true))
        browser.send(.started)
        XCTAssertFalse(page.isTyping, "another page has no field yet")
        page.stopUsing()
        XCTAssertEqual(browser.taken(), ["focus", "blur"])
    }

    func testThePageAlwaysGetsAnAnswer() throws {
        let (_, browser) = try open()
        var chosen: [FXPageCommand?] = [], answers: [Bool] = []
        browser.send(.commands([FXPageCommand(number: 1, title: "Copy", isEnabled: true)], choose: { chosen.append($0) }))
        browser.send(.asks(FXPageQuestion(question: "Sure?", text: nil, canCancel: true) { isOK, _ in answers.append(isOK) }))
        XCTAssertEqual(chosen, [nil])
        XCTAssertEqual(answers, [false])
    }

    func testReloadGoesBackToTheEffectsAddressAfterAFailure() throws {
        let (page, browser) = try open()
        page.reload()
        XCTAssertEqual(browser.taken(), ["reload"])
        browser.send(.failed("No network"))
        page.reload()
        XCTAssertEqual(browser.taken(), ["load https://example.com/"])
        XCTAssertNil(page.state.failure)
        page.goBack()
        page.goForward()
        page.stopLoading()
        XCTAssertEqual(browser.taken(), ["back", "forward", "stop"])
    }

    // MARK: The view

    private func show(_ page: FXLivePage, size: NSSize = NSSize(width: 600, height: 400)) -> FXLivePageView {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = FXLivePageView(page: page)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return view
    }

    /// A mouse event at a point of the view, from its top left.
    private func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, in view: NSView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(NSPoint(x: x, y: y), to: nil), modifierFlags: [], timestamp: 0,
                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func taken(_ browser: Browser) -> [String] {
        defer { browser.inputs = [] }
        return browser.inputs.map(FXPageTypingTests.said)
    }

    func testThePageFitsInTheView() throws {
        let (page, _) = try open()
        let view = show(page)
        XCTAssertEqual(view.pageRect, NSRect(x: 0, y: 50, width: 600, height: 300))
        window.setContentSize(NSSize(width: 1000, height: 300))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.pageRect, NSRect(x: 200, y: 0, width: 600, height: 300))
        window.setContentSize(NSSize(width: 1600, height: 1000))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.pageRect, NSRect(x: 400, y: 300, width: 800, height: 400), "at most twice its size")
    }

    func testAClickIsOneClickWhereItIs() throws {
        let (page, browser) = try open()
        let view = show(page)
        view.mouseMoved(with: try mouse(.mouseMoved, 300, 200, in: view))
        XCTAssertEqual(taken(browser), ["mouse 5 200 100"])
        view.mouseDown(with: try mouse(.leftMouseDown, 150, 80, in: view))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 300, 390, in: view))
        view.mouseUp(with: try mouse(.leftMouseUp, 300, 200, in: view))
        XCTAssertEqual(taken(browser), ["mouse 1 100 20", "mouse 6 200 226", "mouse 2 200 100"], "a drag may leave the page")
        view.mouseMoved(with: try mouse(.mouseMoved, 300, 20, in: view))
        XCTAssertEqual(taken(browser), ["mouse 9 -1 -1"])
        view.mouseMoved(with: try mouse(.mouseMoved, 300, 10, in: view))
        view.mouseDown(with: try mouse(.leftMouseDown, 300, 10, in: view))
        view.mouseUp(with: try mouse(.leftMouseUp, 300, 200, in: view))
        XCTAssertEqual(taken(browser), [], "beside the page")
    }

    func testADragThatEndsOutsideLeavesThePage() throws {
        let (page, browser) = try open()
        let view = show(page)
        view.mouseDown(with: try mouse(.leftMouseDown, 150, 80, in: view))
        view.mouseUp(with: try mouse(.leftMouseUp, 300, 20, in: view))
        XCTAssertEqual(taken(browser), ["mouse 1 100 20", "mouse 2 200 -20", "mouse 9 -1 -1"])
    }

    func testAClickTakesTheKeyboardAndEndsASyllable() throws {
        let (page, browser) = try open()
        let view = show(page)
        view.setMarkedText("하", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        view.mouseDown(with: try mouse(.leftMouseDown, 300, 200, in: view))
        XCTAssertEqual(taken(browser), ["compose 하 1", "finish", "mouse 1 200 100"])
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertTrue(window.firstResponder === view)
    }

    /// As with a Korean input source, where nothing on the page takes a text.
    func testKeysReachAPageWithoutATextAsTheyAre() throws {
        let (page, browser) = try open()
        let view = show(page)
        for (type, characters) in [(NSEvent.EventType.keyDown, "ㅎ"), (.keyUp, "ㅎ"), (.keyDown, "\u{F703}")] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                       context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                                       isARepeat: false, keyCode: 4))
            if type == .keyDown { view.keyDown(with: event) } else { view.keyUp(with: event) }
        }
        XCTAssertEqual(taken(browser), ["down", "character", "up", "down"])
        XCTAssertFalse(view.hasMarkedText())
    }

    func testTheEditMenuReachesThePage() throws {
        let (page, browser) = try open()
        let view = show(page)
        window.makeFirstResponder(view)
        for action in ["undo:", "redo:", "cut:", "copy:", "paste:", "delete:", "selectAll:"] {
            XCTAssertTrue(view.tryToPerform(Selector(action), with: nil), action)
        }
        XCTAssertEqual(taken(browser), ["undo", "redo", "cut", "copy", "paste", "delete", "selectAll"])
    }

    private func compose(_ text: String, in view: FXLivePageView) {
        view.setMarkedText(text, selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    func testTheEditMenuEndsASyllable() throws {
        let (page, browser) = try open()
        let view = show(page)
        compose("녕", in: view)
        view.selectAll(nil)
        XCTAssertEqual(taken(browser), ["compose 녕 1", "finish", "selectAll"])
        XCTAssertFalse(view.hasMarkedText())
    }

    /// The page keeps the syllable, so the input method must not type it once more later.
    func testAWindowThatLosesTheKeyboardEndsASyllable() throws {
        let (page, browser) = try open()
        let view = show(page)
        compose("녕", in: view)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertEqual(taken(browser), ["compose 녕 1", "finish"])
        XCTAssertFalse(view.hasMarkedText())
    }

    /// Its sheet would lock the Web Browser for a page that is gone.
    func testAQuestionGoesWithItsPage() throws {
        let (page, browser) = try open()
        let view = show(page)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        var answers: [Bool] = []
        func ask() {
            browser.send(.asks(FXPageQuestion(question: "Sure?", text: nil, canCancel: true) { isOK, _ in answers.append(isOK) }))
        }
        ask()
        XCTAssertNotNil(window.attachedSheet)
        browser.send(.takesBackQuestion)
        XCTAssertEqual(answers, [false], "another page has taken its place")
        ask()
        page.reload()
        XCTAssertEqual(answers, [false, false], "it would wait for the answer")
        ask()
        set([])
        XCTAssertEqual(answers, [false, false, false], "the effect is gone")
        XCTAssertTrue(page.state.isClosed)
        _ = view
    }

    func testTheInputMethodsWindowIsAtTheLetters() throws {
        let (page, browser) = try open()
        let view = show(page)
        browser.send(.composing(at: CGRect(x: 100, y: 20, width: 10, height: 20)))
        let rect = window.convertFromScreen(view.firstRect(forCharacterRange: NSRange(), actualRange: nil))
        XCTAssertEqual(view.convert(rect, from: nil), NSRect(x: 150, y: 80, width: 15, height: 30))
    }

    /// The page goes on without the tab, and nothing of the tab is left on it.
    func testTheViewLetsGoOfThePage() throws {
        let (page, browser) = try open()
        let view = show(page)
        view.mouseMoved(with: try mouse(.mouseMoved, 300, 200, in: view))
        view.setMarkedText("하", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        page.use(density: 1)
        _ = taken(browser)
        window.contentView = NSView()
        XCTAssertEqual(taken(browser), ["finish", "mouse 9 -1 -1"])
        XCTAssertFalse(page.isUsed)
        XCTAssertNil(page.onEvent)
    }
}
