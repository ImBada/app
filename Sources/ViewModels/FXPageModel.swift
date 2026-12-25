import AppKit
import Combine
import IOSurface

/// The hidden browser of one web page (`WebBrowserEffectPage`). Tests bring their own.
@MainActor
protocol FXPageBrowser: AnyObject {
    func load(_ address: String)
    func reload()
    func resize(width: Int, height: Int)
    /// Device pixels for a CSS pixel.
    func setDensity(_ density: Float)
    /// Runs in the page and in each frame on it now, and in those loaded from then on.
    func setScript(_ script: String)
    func setMuted(_ isMuted: Bool)
    /// A hidden page goes on running and draws nothing.
    func setHidden(_ isHidden: Bool)
    /// Draws the page's next frame, where anything on it has changed.
    func draw()
    func close()

    // For whoever uses the page (`FXLivePage`).
    func goBack()
    func goForward()
    func stopLoading()
    /// Whether the page has the keyboard.
    func setFocused(_ isFocused: Bool)
    func send(_ input: FXPageInput)
}

enum FXPageEvent {
    case drew(IOSurfaceRef)
    /// A new page has taken the place of the one before.
    case started
    /// The page could not be loaded, or its process ended.
    case failed(String)
    case moved(String)
    case titled(String)
    case loading(Bool, canGoBack: Bool, canGoForward: Bool)
    /// It asks for another window, after a click.
    case wantsToOpen(String)

    // For whoever uses the page. Rectangles are in its CSS pixels, from its top left.
    case cursor(NSCursor)
    case toolTip(String)
    /// Whether typing goes to a text on the page.
    case editing(Bool)
    /// Where the letters are that an input method is composing.
    case composing(at: CGRect)
    /// The list of a pop-up menu, which is no part of the page's picture, or nil once it has closed.
    case list(IOSurfaceRef?, at: CGRect)
    /// The commands for a right click, nil for a line. `choose` must be called once, with nil for none.
    case commands([FXPageCommand?], choose: (FXPageCommand?) -> Void)
    case asks(FXPageQuestion)
    /// The page that may have asked, or offered commands, is going.
    case takesBackQuestion
}

/// Runs the web pages that effects show, each in a hidden browser of its own, and gives their
/// pictures to the decks and Master (`FXPageStore`). A page is open as long as an effect that shows
/// it is on an open deck, or on Master while its window is open, also while the effect is off: it is
/// there when the effect turns on. Only a page that starts anew then (`FXWebPage.owner`) is not opened
/// before it is needed, so that an effect that is off does not start Chromium when the app launches.
/// Effects that set the same page share it, so a preset with the page that the chain before it showed
/// goes on with it.
@MainActor
final class FXPageModel {
    /// How long after it was last asked for a page goes on drawing.
    static let idleDelay: CFTimeInterval = 0.5

    typealias MakeBrowser = @MainActor (FXWebPage, _ density: Float, _ isMuted: Bool,
                                        _ handle: @escaping @MainActor (FXPageEvent) -> Void) -> FXPageBrowser?

    /// The web pages open elsewhere in the app, whose address an effect can take.
    var openTabs: @MainActor () -> [(title: String, address: String)] = { [] }
    /// The screen that the pages draw for: the one they are watched on.
    var screen: @MainActor () -> NSScreen? = { NSScreen.main }
    /// Shows a page for somebody to use.
    var openLivePage: @MainActor (FXLivePage) -> Void = { _ in }
    /// Sent when a page fails, or no longer does, and when one opens or closes.
    let changes = PassthroughSubject<Void, Never>()

    private let store: FXPageStore
    private let makeBrowser: MakeBrowser
    private var uses: [FXScope: [FXWebPage.Use]] = [:]
    /// What the chains that wait for a beat or a cue will show.
    private var nextUses: [FXScope: [FXWebPage.Use]] = [:]
    /// Every page that is open, or opens at the end of this turn.
    private var open: [Page] = []
    /// The pages by effect. Several effects may show one.
    private var pages: [UUID: Page] = [:]
    /// Pages of effects that have just gone: the renderer may draw their chain once more.
    private var leaving: [UUID: Page] = [:]
    private var needsTurnEnd = false
    private var link: AppDisplayLinkDriver?
    private var turnsSinceScreenCheck = 0
    private var screenObserver: NSObjectProtocol?

    @MainActor
    private final class Page {
        var page: FXWebPage
        var browser: FXPageBrowser?
        let feed: FXPageFeed
        /// Some effect that shows it is on.
        var isOn = false
        /// It shows once a chain that waits for a beat or a cue takes over, and must have a picture then.
        var isExpected = false
        /// Somebody had it load while its effect was off.
        var isAskedFor = false
        var expectedAt = -CFTimeInterval.infinity
        /// Some effect with sound that shows it is on.
        var isHeard = false
        private(set) var isMuted = true
        var isHidden = true
        var density = FXPageDensity()
        var failure: String?
        /// It loads anew, and what it still draws of the page before does not count.
        var waitsForStart = false
        /// The page for somebody to use.
        private(set) var live = FXLivePage()

        init(_ page: FXWebPage, in model: FXPageModel) {
            self.page = page
            feed = FXPageFeed { [weak model] in DispatchQueue.main.async { model?.startDrawing() } }
            live = FXLivePage(reload: { [weak self, weak model] in if let self { model?.reload(self) } },
                              wake: { [weak model] in model?.wake() })
            live.update { ($0.address, $0.width, $0.height) = (page.address, page.width, page.height) }
        }

        /// Whether it is to have a browser. One that it has stays: the effect then turns on again without
        /// the wait for a new one.
        var isNeeded: Bool { page.owner == nil || isOn || isExpected || isAskedFor || live.isUsed }

        /// A page that starts anew whenever its effect turns on must not show as it was before that.
        func updateBlank() {
            feed.isBlank = failure != nil || waitsForStart || (page.owner != nil && !isOn)
        }

        /// Nor may it be heard: until the new page has started, the one before goes on playing.
        func updateMuted() {
            let mutes = !isHeard || waitsForStart
            guard mutes != isMuted else { return }
            isMuted = mutes
            browser?.setMuted(mutes)
        }
    }

    init(store: FXPageStore = .shared, makeBrowser: @escaping MakeBrowser) {
        self.store = store
        self.makeBrowser = makeBrowser
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // The display link of a screen that is gone does not fire again.
            MainActor.assumeIsolated { self?.followScreen() }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }

    // MARK: - What the chains show

    /// Call before the renderer gets the chains: an effect that goes on with an open page then has it
    /// from its first frame.
    func set(_ current: [FXWebPage.Use], next: [FXWebPage.Use] = [], in scope: FXScope) {
        guard current != uses[scope] ?? [] || next != nextUses[scope] ?? [] else { return }
        uses[scope] = current.isEmpty ? nil : current
        nextUses[scope] = next.isEmpty ? nil : next
        update()
    }

    private func update() {
        func all(_ uses: [FXScope: [FXWebPage.Use]]) -> [FXWebPage.Use] {
            uses.sorted { $0.key.order < $1.key.order }.flatMap(\.value)
        }
        let current = all(uses)
        // Of a chain that waits, only what it brings. Until it takes over that is off.
        let known = Set(current.map(\.effect)), waiting = all(nextUses)
        let wanted = current + waiting.filter { !known.contains($0.effect) }

        // An effect keeps the page it has, or takes any open one, that is what it sets.
        var next: [UUID: Page] = [:]
        for use in wanted {
            next[use.effect] = pages[use.effect].flatMap { $0.page == use.page ? $0 : nil } ?? open.first { $0.page == use.page }
        }
        for use in wanted where next[use.effect] == nil {
            if let page = open.first(where: { $0.page == use.page }) {
                // Made or changed for another effect just now.
                next[use.effect] = page
            } else if let page = pages[use.effect], !next.values.contains(where: { $0 === page }) {
                change(page, to: use.page)
                next[use.effect] = page
            } else {
                let page = Page(use.page, in: self)
                open.append(page)
                next[use.effect] = page
            }
        }
        leaving.merge(pages.filter { next[$0.key] == nil }) { $1 }
        let opensOrCloses = Set(pages.keys) != Set(next.keys)
        pages = next
        if opensOrCloses { changes.send() }

        for page in open {
            let shown = current.filter { next[$0.effect] === page }
            let isOn = shown.contains(where: \.isOn), isHeard = shown.contains { $0.isOn && $0.hasSound }
            if isOn, !page.isOn, page.page.owner != nil, page.browser != nil { load(page, anew: true) }
            page.isOn = isOn
            page.isExpected = waiting.contains { $0.isOn && next[$0.effect] === page }
            page.updateBlank()
            page.live.update {
                $0.isOn = isOn
                $0.scopes = uses.filter { $0.value.contains { next[$0.effect] === page } }.keys.sorted { $0.order < $1.order }
            }
            page.isHeard = isHeard
            page.updateMuted()
        }
        publish()
        setNeedsTurnEnd()
    }

    private func publish() {
        store.setFeeds(leaving.merging(pages) { $1 }.mapValues(\.feed))
    }

    /// Browsers open and close once the chains are set. Starting Chromium takes a moment, which must
    /// not come in the middle of launching.
    private func setNeedsTurnEnd() {
        guard !needsTurnEnd else { return }
        needsTurnEnd = true
        DispatchQueue.main.async { [weak self] in self?.endTurn() }
    }

    func endTurn() {
        guard needsTurnEnd else { return }
        needsTurnEnd = false
        leaving.removeAll()
        publish()
        for page in open where !pages.values.contains(where: { $0 === page }) {
            page.browser?.close()
            page.browser = nil
            page.live.end()
        }
        open.removeAll { page in !pages.values.contains { $0 === page } }
        for page in open where page.browser == nil && page.failure == nil && page.isNeeded {
            page.browser = makeBrowser(page.page, page.density.value, page.isMuted) { [weak self, weak page] event in
                guard let self, let page, page.browser != nil else { return }
                handle(event, of: page)
            }
            page.live.attach(page.browser)
            if page.browser == nil { fail(page, "The web browser could not start.") }
        }
        startDrawing()
    }

    // MARK: - Pages

    private func change(_ page: Page, to next: FXWebPage) {
        let old = page.page
        page.page = next
        page.live.update { ($0.width, $0.height) = (next.width, next.height) }
        guard let browser = page.browser else {
            // No browser says where it is.
            page.live.update { $0.address = next.address }
            page.failure = nil
            return
        }
        if (next.width, next.height) != (old.width, old.height) {
            if page.density.limit(width: next.width, height: next.height) { browser.setDensity(page.density.value) }
            browser.resize(width: next.width, height: next.height)
        }
        if next.script != old.script { browser.setScript(next.script) }
        if next.address != old.address { load(page, anew: false) }
    }

    /// Until another page has started, the one before stays, unless it is to start `anew`, or had failed.
    private func load(_ page: Page, anew: Bool) {
        let hadFailed = page.failure != nil
        page.failure = nil
        page.live.update { $0.failure = nil }
        page.waitsForStart = anew || hadFailed
        page.updateBlank()
        page.updateMuted()
        page.live.takeBackQuestion()
        if anew, !hadFailed { page.browser?.reload() } else { page.browser?.load(page.page.address) }
        if hadFailed { changes.send() }
    }

    private func handle(_ event: FXPageEvent, of page: Page) {
        switch event {
        case .drew(let surface):
            page.feed.add(surface)
        case .started:
            page.waitsForStart = false
            page.updateBlank()
            page.updateMuted()
        case .failed(let reason):
            fail(page, reason)
        default:
            break
        }
        page.live.handle(event)
    }

    /// Nothing shows in place of a page that failed: not what Chromium says about it.
    private func fail(_ page: Page, _ reason: String) {
        page.failure = reason
        page.updateBlank()
        page.live.forgetPicture()
        page.live.update { $0.failure = reason }
        changes.send()
    }

    /// Why the effect's page does not show, nil while nothing is wrong.
    func failure(of effect: UUID) -> String? { pages[effect]?.failure }

    /// Loads the effect's page again, for every effect that shows it.
    func reload(_ effect: UUID) {
        if let page = pages[effect] { reload(page) }
    }

    private func reload(_ page: Page) {
        guard page.browser != nil else {
            // It could not start, or was not needed yet.
            page.isAskedFor = true
            page.failure = nil
            page.live.update { $0.failure = nil }
            page.updateBlank()
            changes.send()
            return setNeedsTurnEnd()
        }
        guard page.failure == nil else { return load(page, anew: true) }
        page.live.takeBackQuestion()
        page.browser?.reload()
    }

    /// The effect's page for somebody to use, nil while it is not open: its deck or Master is closed.
    func livePage(of effect: UUID) -> FXLivePage? { pages[effect]?.live }

    /// Somebody begins to use a page, which may not have been needed before.
    private func wake() {
        if open.contains(where: { $0.browser == nil && $0.live.isUsed }) { setNeedsTurnEnd() }
        startDrawing()
    }

    // MARK: - Drawing

    private func startDrawing() {
        guard open.contains(where: { $0.browser != nil }) else { return }
        if link == nil, let screen = screen() ?? NSScreen.screens.first {
            let gate = FXPageDrawGate()
            let store = self.store
            let link = AppDisplayLinkDriver(label: "com.bada.VJDeck.effect-pages", timedCallback: { [weak self] target, period in
                guard gate.enter(at: target, period: period, store: store) else { return }
                DispatchQueue.main.async {
                    gate.leave()
                    self?.drawPages()
                }
            })
            link.start(for: screen)
            self.link = link
        }
        drawPages()
    }

    /// Once a frame while some page is asked for, or about to be.
    func drawPages(now: CFTimeInterval = CACurrentMediaTime()) {
        var draws = false
        for page in open {
            guard let browser = page.browser else { continue }
            // For a while after the wait too: the outputs ask for it only with their next frame.
            if page.isExpected { page.expectedAt = now }
            let isShown = page.feed.wasAsked(since: now - Self.idleDelay)
            let isAsked = isShown || page.expectedAt >= now - Self.idleDelay || page.live.isUsed
            if isAsked == page.isHidden {
                page.isHidden = !isAsked
                if !isAsked {
                    page.feed.rest()
                    page.live.forgetPicture()
                }
                browser.setHidden(!isAsked)
            }
            guard isAsked else { continue }
            draws = true
            let shown = page.feed.takeDensity(), used = page.live.density
            // An output takes the picture a pixel here and there from one much finer than it shows, so its
            // user may not have it as sharp as alone.
            if page.density.update(shown: isShown ? max(shown, min(used, shown * 2)) : used,
                                   width: page.page.width, height: page.page.height, at: now) {
                browser.setDensity(page.density.value)
            }
            browser.draw()
        }
        guard draws else {
            link?.stop()
            link = nil
            return
        }
        turnsSinceScreenCheck += 1
        if turnsSinceScreenCheck >= 60 { followScreen() }
    }

    private func followScreen() {
        turnsSinceScreenCheck = 0
        if let screen = screen() ?? NSScreen.screens.first { link?.rebind(to: screen) }
    }
}

/// Paces the pages: a frame for each that the outputs draw, at most 60 a second.
private final class FXPageDrawGate: @unchecked Sendable {
    private static let interval: CFTimeInterval = 1 / 60
    private let lock = NSLock()
    private var isWaiting = false
    /// Only the display link's.
    private var throttle = DisplayLinkFrameThrottle()

    /// Whether to draw for this refresh. After a long turn of the main thread only one frame waits
    /// there, not all that it missed.
    func enter(at target: CFTimeInterval, period: CFTimeInterval, store: FXPageStore) -> Bool {
        guard period > 0, throttle.shouldRender(at: target, interval: Self.interval) else { return false }
        store.setFrame(start: target - period, period: period * max(1, (Self.interval / period - 0.1).rounded(.up)))
        return lock.withLock {
            defer { isWaiting = true }
            return !isWaiting
        }
    }

    func leave() { lock.withLock { isWaiting = false } }
}
