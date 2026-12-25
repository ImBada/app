import IOSurface
import Metal
import XCTest

/// Which web pages are open for the effects, and what each is told.
@MainActor
final class FXPageModelTests: XCTestCase {
    /// Stands in for a hidden Chromium browser.
    final class Browser: FXPageBrowser {
        var page: FXWebPage
        var calls: [String] = []
        var inputs: [FXPageInput] = []
        let send: @MainActor (FXPageEvent) -> Void

        init(_ page: FXWebPage, send: @escaping @MainActor (FXPageEvent) -> Void) {
            self.page = page
            self.send = send
        }

        /// What it was told since this was last asked, without what has to do with drawing.
        func taken(drawing: Bool = false) -> [String] {
            defer { calls = [] }
            return drawing ? calls : calls.filter { !["show", "hide", "draw"].contains($0) }
        }

        func load(_ address: String) { calls.append("load \(address)") }
        func reload() { calls.append("reload") }
        func resize(width: Int, height: Int) { calls.append("resize \(width) \(height)") }
        func setDensity(_ density: Float) { calls.append("density \(density)") }
        func setScript(_ script: String) { calls.append("script") }
        func setMuted(_ isMuted: Bool) { calls.append(isMuted ? "mute" : "unmute") }
        func setHidden(_ isHidden: Bool) { calls.append(isHidden ? "hide" : "show") }
        func draw() { calls.append("draw") }
        func close() { calls.append("close") }
        func goBack() { calls.append("back") }
        func goForward() { calls.append("forward") }
        func stopLoading() { calls.append("stop") }
        func setFocused(_ isFocused: Bool) { calls.append(isFocused ? "focus" : "blur") }
        func send(_ input: FXPageInput) { inputs.append(input) }
    }

    private var browsers: [Browser] = []
    private var starts = true
    private let store = FXPageStore()
    private var model: FXPageModel!
    private var changes = 0

    override func setUp() async throws {
        try await super.setUp()
        browsers = []
        starts = true
        changes = 0
        model = FXPageModel(store: store) { [unowned self] page, _, isMuted, send in
            guard starts else { return nil }
            let browser = Browser(page, send: send)
            browser.calls.append(isMuted ? "open muted" : "open")
            browsers.append(browser)
            return browser
        }
    }

    override func tearDown() async throws {
        model = nil
        browsers = []
        try await super.tearDown()
    }

    /// Its page keeps running, unless the parameters say something else.
    private func effect(_ address: String = "https://example.com/", _ parameters: [String: FXValue] = [:],
                        id: UUID = UUID(), enabled: Bool = true) -> FXInstance {
        FXInstance(.browserSource, id: id, enabled: enabled, parameters: [
            "page": .text(address), "turningOn": .dropdown("Keep running")
        ].merging(parameters) { $1 })
    }

    /// Its page starts anew whenever it turns on.
    private func reloading(_ address: String = "https://example.com/", id: UUID = UUID(), enabled: Bool = true) -> FXInstance {
        effect(address, ["turningOn": .dropdown("Reload page")], id: id, enabled: enabled)
    }

    private func set(_ effects: [FXInstance], next: [FXInstance] = [], in scope: FXScope = .deck(1)) {
        model.set(FXChain(effects).pages, next: FXChain(next).pages, in: scope)
    }

    /// The picture that a deck with the effect draws with.
    private func shown(_ effect: FXInstance, at time: Double = CACurrentMediaTime()) throws -> FXPagePicture? {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        var on = effect
        on.enabled = true
        return store.pictures(for: FXChain([on]), width: 1920, height: 1080, device: device, now: time)[effect.id]
    }

    private func draw(_ browser: Browser) throws { browser.send(.drew(try FXPagePicturesTests.surface())) }

    // MARK: Opening

    func testAPageIsOpenWhileAnEffectShowsIt() throws {
        let one = effect()
        set([one])
        XCTAssertTrue(browsers.isEmpty, "not in the middle of the edit")
        model.endTurn()
        XCTAssertEqual(browsers.map(\.page), [FXWebPage(address: "https://example.com/", width: 1920, height: 1080)])
        var off = one
        off.enabled = false
        set([off])
        model.endTurn()
        XCTAssertEqual(browsers[0].taken(), ["open muted"], "it stays while the effect is off")
        set([])
        model.endTurn()
        XCTAssertEqual(browsers[0].taken(), ["close"])
        XCTAssertEqual(browsers.count, 1)
    }

    func testAnEffectThatComesAndGoesInOneTurnOpensNothing() {
        set([effect()])
        set([])
        model.endTurn()
        XCTAssertTrue(browsers.isEmpty)
    }

    func testEffectsWithTheSamePageShareIt() throws {
        let one = effect(), two = effect(), other = effect("https://example.com/2")
        set([one, other])
        set([two], in: .master)
        model.endTurn()
        XCTAssertEqual(browsers.map(\.page.address), ["https://example.com/", "https://example.com/2"])
        try draw(browsers[0])
        XCTAssertNotNil(try shown(one))
        XCTAssertEqual(try shown(one)?.revision, try shown(two)?.revision)
        XCTAssertNil(try shown(other))
        set([other])
        model.endTurn()
        XCTAssertEqual(browsers[0].taken(), ["open muted"], "Master still shows it")
    }

    /// A preset brings effects of its own. A page that both chains show goes on without a gap.
    func testAnotherChainGoesOnWithTheSamePage() throws {
        let old = effect()
        set([old])
        model.endTurn()
        try draw(browsers[0])
        let new = effect()
        set([new])
        let picture = try XCTUnwrap(shown(new))
        XCTAssertEqual(try shown(old)?.revision, picture.revision, "the old chain may be drawn once more")
        model.endTurn()
        XCTAssertNil(try shown(old))
        XCTAssertNotNil(try shown(new))
        XCTAssertEqual(browsers.count, 1)
        XCTAssertEqual(browsers[0].taken(), ["open muted"])
    }

    // MARK: Opening late

    /// So an effect that is off does not start Chromium when the app launches.
    func testAPageThatReloadsOpensWhenItsEffectFirstTurnsOn() throws {
        let off = reloading(enabled: false), on = reloading(id: off.id)
        set([off])
        model.endTurn()
        XCTAssertTrue(browsers.isEmpty)
        XCTAssertNil(model.failure(of: off.id))
        set([on])
        model.endTurn()
        XCTAssertEqual(browsers.count, 1)
        XCTAssertEqual(browsers[0].taken(), ["open muted"], "loaded once")
        try draw(browsers[0])
        XCTAssertNotNil(try shown(on))
        // From then on it is there, and turning on again takes no longer than a reload.
        set([off])
        model.endTurn()
        XCTAssertEqual(browsers[0].taken(), [])
        set([on])
        model.endTurn()
        XCTAssertEqual(browsers[0].taken(), ["reload"])
        XCTAssertEqual(browsers.count, 1)
    }

    func testAPageThatHasNotOpenedYetOpensAsItWasLastSet() throws {
        let off = reloading(enabled: false)
        let set = { (isOn: Bool) in
            self.set([self.effect("https://example.com/2", [
                "turningOn": .dropdown("Reload page"), "pageSize": .point(SIMD2(800, 600)), "css": .text("p {}"),
                "sound": .toggle(true)
            ], id: off.id, enabled: isOn)])
        }
        self.set([off])
        model.endTurn()
        set(false)
        model.endTurn()
        XCTAssertTrue(browsers.isEmpty)
        let page = try XCTUnwrap(model.livePage(of: off.id))
        XCTAssertEqual(page.state.address, "https://example.com/2")
        XCTAssertEqual([page.state.width, page.state.height], [800, 600])
        set(true)
        model.endTurn()
        XCTAssertEqual(browsers.map(\.page), [
            FXWebPage(address: "https://example.com/2", width: 800, height: 600, css: "p {}", owner: off.id)
        ])
        XCTAssertEqual(browsers[0].taken(), ["open"], "and is heard at once")
    }

    func testAPageThatReloadsOpensForAChainThatWaitsToTurnItOn() throws {
        let off = reloading(enabled: false)
        set([off], next: [off])
        model.endTurn()
        XCTAssertTrue(browsers.isEmpty)
        let on = reloading(id: off.id)
        set([off], next: [on])
        model.endTurn()
        XCTAssertEqual(browsers.count, 1)
        let browser = browsers[0]
        browser.send(.started)
        try draw(browser)
        XCTAssertEqual(browser.taken(), ["open muted"])
        set([on])
        model.endTurn()
        XCTAssertEqual(browser.taken(), ["reload"])
        XCTAssertNil(try shown(on), "it starts anew")
        browser.send(.started)
        try draw(browser)
        XCTAssertNotNil(try shown(on))
        XCTAssertEqual(browsers.count, 1)
    }

    func testAPageThatReloadsOpensForItsUserWhileItsEffectIsOff() throws {
        let off = reloading(enabled: false)
        set([off])
        model.endTurn()
        let page = try XCTUnwrap(model.livePage(of: off.id))
        page.setFocused(true)
        page.use(density: 1)
        page.stopUsing()
        model.endTurn()
        XCTAssertTrue(browsers.isEmpty, "gone again before it opened")
        page.setFocused(true)
        page.use(density: 1)
        model.endTurn()
        XCTAssertEqual(browsers.count, 1)
        XCTAssertEqual(browsers[0].taken(), ["open muted", "focus"])
        page.stopUsing()
        model.endTurn()
        XCTAssertEqual(browsers[0].taken(), ["blur"], "it stays")
    }

    func testAPageThatReloadsOpensWhenAskedToLoad() {
        let off = reloading(enabled: false)
        set([off])
        model.endTurn()
        model.reload(off.id)
        model.endTurn()
        XCTAssertEqual(browsers.count, 1)
    }

    func testAPageOpensOnceItIsToKeepRunning() {
        let off = reloading(enabled: false)
        set([off])
        model.endTurn()
        set([effect(id: off.id, enabled: false)])
        model.endTurn()
        XCTAssertEqual(browsers.map(\.page), [FXWebPage(address: "https://example.com/", width: 1920, height: 1080)])
    }

    // MARK: Changing

    func testAnEffectsOwnPageChangesInPlace() throws {
        let one = effect()
        set([one])
        model.endTurn()
        let browser = browsers[0]
        try draw(browser)
        _ = browser.taken()
        set([effect("https://example.com/", ["scrollBars": .toggle(true)], id: one.id)])
        XCTAssertEqual(browser.taken(), ["script"], "without loading again")
        set([effect("https://example.com/", ["css": .text("p {}")], id: one.id)])
        XCTAssertEqual(browser.taken(), ["script"])
        set([effect("https://example.com/", ["css": .text("p {}"), "pageSize": .point(SIMD2(800, 600))], id: one.id)])
        XCTAssertEqual(browser.taken(), ["resize 800 600"])
        set([effect("https://example.com/2", ["css": .text("p {}"), "pageSize": .point(SIMD2(800, 600))], id: one.id)])
        XCTAssertEqual(browser.taken(), ["load https://example.com/2"])
        XCTAssertNotNil(try shown(one), "the page before stays until the next has started")
        model.endTurn()
        XCTAssertEqual(browsers.count, 1)
    }

    func testAChangeLeavesAPageAloneThatAnotherEffectShows() {
        let one = effect(), two = effect()
        set([one, two])
        model.endTurn()
        set([effect("https://example.com/", ["css": .text("p")], id: one.id), two])
        model.endTurn()
        XCTAssertEqual(browsers.count, 2)
        XCTAssertEqual(browsers[0].taken(), ["open muted"])
        // The next letters change the page it now has.
        set([effect("https://example.com/", ["css": .text("p {")], id: one.id), two])
        model.endTurn()
        XCTAssertEqual(browsers.count, 2)
        XCTAssertEqual(browsers[1].taken(), ["open muted", "script"])
        // The same as the other's again.
        set([effect(id: one.id), two])
        model.endTurn()
        XCTAssertEqual(browsers[1].taken(), ["close"])
    }

    // MARK: Turning on

    func testAPageThatReloadsStartsAnewWhenItsEffectTurnsOn() throws {
        let set = { (isOn: Bool, id: UUID) in self.set([self.reloading(id: id, enabled: isOn), self.effect()]) }
        let id = UUID(), one = effect(id: id)
        set(true, id)
        model.endTurn()
        set(false, id)
        XCTAssertEqual(browsers.count, 2, "another effect with this page must not see it start again")
        let browser = browsers[0]
        browser.send(.started)
        try draw(browser)
        XCTAssertNil(try shown(one), "off, it has nothing to show")
        _ = browser.taken()
        set(true, id)
        XCTAssertEqual(browser.taken(), ["reload"])
        try draw(browser)
        XCTAssertNil(try shown(one), "still the page as it was")
        browser.send(.started)
        XCTAssertNil(try shown(one))
        try draw(browser)
        XCTAssertNotNil(try shown(one))
        set(false, id)
        XCTAssertNil(try shown(one))
        XCTAssertEqual(browser.taken(), [])
    }

    func testAPageKeepsRunningWhenItsEffectTurnsOn() throws {
        let one = effect(enabled: false)
        set([one])
        model.endTurn()
        browsers[0].send(.started)
        try draw(browsers[0])
        _ = browsers[0].taken()
        set([effect(id: one.id)])
        XCTAssertEqual(browsers[0].taken(), [])
        XCTAssertNotNil(try shown(one))
    }

    // MARK: Failing

    func testAFailedPageShowsNothingAndSaysWhy() throws {
        let one = effect()
        set([one])
        model.endTurn()
        let subscription = model.changes.sink { self.changes += 1 }
        defer { subscription.cancel() }
        let browser = browsers[0]
        try draw(browser)
        XCTAssertNil(model.failure(of: one.id))
        browser.send(.failed("ERR_NAME_NOT_RESOLVED"))
        XCTAssertEqual(model.failure(of: one.id), "ERR_NAME_NOT_RESOLVED")
        XCTAssertEqual(changes, 1)
        // Chromium's own page about it.
        try draw(browser)
        XCTAssertNil(try shown(one))
        _ = browser.taken()

        model.reload(one.id)
        XCTAssertEqual(browser.taken(), ["load https://example.com/"], "the address, not that page")
        XCTAssertNil(model.failure(of: one.id))
        XCTAssertEqual(changes, 2)
        try draw(browser)
        XCTAssertNil(try shown(one))
        browser.send(.started)
        try draw(browser)
        XCTAssertNotNil(try shown(one))
        _ = browser.taken()
        model.reload(one.id)
        XCTAssertEqual(browser.taken(), ["reload"])
        XCTAssertNotNil(try shown(one), "it stays until the page has started again")

        browser.send(.failed("The page stopped."))
        set([effect("https://example.com/2", id: one.id)])
        XCTAssertNil(model.failure(of: one.id))
        XCTAssertEqual(browser.taken(), ["load https://example.com/2"])
    }

    func testABrowserThatCannotStartIsTriedAgain() {
        starts = false
        let one = effect()
        set([one])
        model.endTurn()
        XCTAssertNotNil(model.failure(of: one.id))
        set([one, effect("https://example.com/2")])
        model.endTurn()
        XCTAssertTrue(browsers.isEmpty)
        starts = true
        model.reload(one.id)
        XCTAssertNil(model.failure(of: one.id))
        model.endTurn()
        XCTAssertEqual(browsers.map(\.page.address), ["https://example.com/"])
    }

    // MARK: Sound

    func testAPageIsHeardWhileAnEffectWithSoundIsOn() {
        let id = UUID(), loud: [String: FXValue] = ["sound": .toggle(true)]
        set([effect("https://example.com/", loud, id: id, enabled: false), effect()])
        model.endTurn()
        XCTAssertEqual(browsers.count, 1, "whether it is heard makes no other page")
        XCTAssertEqual(browsers[0].taken(), ["open muted"])
        set([effect("https://example.com/", loud, id: id), effect()])
        XCTAssertEqual(browsers[0].taken(), ["unmute"])
        set([effect("https://example.com/", loud, id: id, enabled: false), effect()])
        XCTAssertEqual(browsers[0].taken(), ["mute"])
    }

    /// The page as it was goes on playing until the new one has started.
    func testAPageThatStartsAnewIsNotHeardBeforeItHas() {
        let id = UUID()
        let set = { (isOn: Bool) in
            self.set([self.effect("https://example.com/", ["turningOn": .dropdown("Reload page"), "sound": .toggle(true)],
                                  id: id, enabled: isOn)])
        }
        set(true)
        model.endTurn()
        let browser = browsers[0]
        browser.send(.started)
        XCTAssertEqual(browser.taken(), ["open"])
        set(false)
        XCTAssertEqual(browser.taken(), ["mute"])
        set(true)
        XCTAssertEqual(browser.taken(), ["reload"])
        browser.send(.started)
        XCTAssertEqual(browser.taken(), ["unmute"])
        // Off again before it has started.
        set(false)
        set(true)
        set(false)
        XCTAssertEqual(browser.taken(), ["mute", "reload"])
        browser.send(.started)
        XCTAssertEqual(browser.taken(), [])
    }

    // MARK: Drawing

    func testAPageDrawsWhileItIsAskedFor() throws {
        let one = effect()
        set([one])
        model.endTurn()
        let browser = browsers[0]
        _ = browser.taken(drawing: true)
        let start = CACurrentMediaTime() + 100
        model.drawPages(now: start)
        XCTAssertEqual(browser.taken(drawing: true), [], "nobody shows it")
        _ = try shown(one, at: start)
        model.drawPages(now: start)
        XCTAssertEqual(browser.taken(drawing: true), ["show", "draw"])
        try draw(browser)
        model.drawPages(now: start + 0.4)
        XCTAssertEqual(browser.taken(drawing: true), ["draw"])
        model.drawPages(now: start + 0.6)
        XCTAssertEqual(browser.taken(drawing: true), ["hide"])
        XCTAssertNil(try shown(one, at: start + 10), "not with a picture from before")
        model.drawPages(now: start + 10)
        XCTAssertEqual(browser.taken(drawing: true), ["show", "draw"])
    }

    func testAPageShownLargerIsDrawnFiner() throws {
        let one = effect("https://example.com/", ["pageSize": .point(SIMD2(960, 540))])
        set([one])
        model.endTurn()
        let start = CACurrentMediaTime() + 100
        for tick in 0..<20 {
            // 960 × 540 fits twice in the picture.
            _ = try shown(one, at: start + Double(tick) / 60)
            model.drawPages(now: start + Double(tick) / 60)
        }
        XCTAssertEqual(browsers[0].taken().filter { $0.hasPrefix("density") }, ["density 2.0"])
    }

    /// Not for a moment is it drawn with the density of the small page.
    func testAPageMadeLargerIsDrawnCoarserAtOnce() throws {
        let one = effect("https://example.com/", ["pageSize": .point(SIMD2(640, 360))])
        set([one])
        model.endTurn()
        let start = CACurrentMediaTime() + 100
        for tick in 0..<20 {
            _ = try shown(one, at: start + Double(tick) / 60)
            model.drawPages(now: start + Double(tick) / 60)
        }
        XCTAssertEqual(browsers[0].taken().filter { $0.hasPrefix("density") }, ["density 3.0"])
        set([effect("https://example.com/", ["pageSize": .point(SIMD2(1920, 1080))], id: one.id)])
        XCTAssertEqual(browsers[0].taken(), ["density 2.0", "resize 1920 1080"])
    }

    // MARK: Chains that wait

    /// Its page loads while it waits, but it is not heard, nor does it take what the running chain has.
    func testAWaitingChainsPagesAreThereWhenItTakesOver() throws {
        let now = effect(), waiting = effect("https://example.com/2", ["sound": .toggle(true)])
        set([now], next: [waiting])
        model.endTurn()
        XCTAssertEqual(browsers.map(\.page.address), ["https://example.com/", "https://example.com/2"])
        XCTAssertEqual(browsers[1].taken(), ["open muted"])
        set([waiting])
        model.endTurn()
        XCTAssertEqual(browsers[1].taken(), ["unmute"])
        XCTAssertEqual(browsers[0].taken(), ["open muted", "close"])

        // The same effect with another page only gets it once the chain takes over.
        set([waiting], next: [effect("https://example.com/3", id: waiting.id)])
        model.endTurn()
        XCTAssertEqual(browsers[1].taken(), [])
        set([waiting])
        model.endTurn()
        XCTAssertEqual(browsers.count, 2)
    }

    /// Its effect turns on with the beat, and not a few frames after it.
    func testAPageThatAWaitingChainTurnsOnHasAPictureWhenItTakesOver() throws {
        let off = effect(enabled: false), on = effect(id: off.id)
        set([off], next: [off])
        model.endTurn()
        let browser = browsers[0], start = CACurrentMediaTime()
        model.drawPages(now: start)
        XCTAssertEqual(browser.taken(drawing: true), ["open muted"], "it stays off")
        set([off], next: [on])
        model.endTurn()
        XCTAssertEqual(browser.taken(drawing: true), ["show", "draw"])
        try draw(browser)
        set([on])
        // This frame of the pages comes before the deck's first.
        model.endTurn()
        XCTAssertEqual(browser.taken(drawing: true), ["draw"])
        XCTAssertNotNil(try shown(on))

        // The wait was called off.
        set([off], next: [on])
        model.endTurn()
        set([off])
        model.drawPages(now: CACurrentMediaTime() + 1)
        XCTAssertEqual(browser.taken(drawing: true).last, "hide")
    }

    // MARK: Decks and Master

    func testPagesFollowTheOpenDecksAndMaster() throws {
        let master = MasterOutputViewModel()
        let engine = FXMappingEngine(master: master, liveInputsEnabled: false, pages: model)
        let players = [PlayerViewModel(), PlayerViewModel()]
        defer { players.forEach { $0.cleanup() } }
        engine.updateDecks([1: players[0], 2: players[1]])
        engine.set(FXChain([effect("https://example.com/1")]), for: .deck(1))
        engine.set(FXChain([effect("https://example.com/2")]), for: .master)
        model.endTurn()
        XCTAssertEqual(browsers.map(\.page.address), ["https://example.com/1"], "Master's window is closed")

        master.isActive = true
        model.endTurn()
        XCTAssertEqual(browsers.map(\.page.address), ["https://example.com/1", "https://example.com/2"])
        master.isActive = false
        model.endTurn()
        XCTAssertEqual(browsers[1].taken().last, "close")

        engine.updateDecks([2: players[1]])
        model.endTurn()
        XCTAssertEqual(browsers[0].taken().last, "close", "the deck closed")
        engine.updateDecks([1: players[0], 2: players[1]])
        model.endTurn()
        XCTAssertEqual(browsers.last?.page.address, "https://example.com/1", "and came back with its chain")
        XCTAssertEqual(browsers.count, 3)
    }
}
