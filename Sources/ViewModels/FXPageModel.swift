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
    /// Runs in the page now, and in each page loaded from then on.
    func setScript(_ script: String)
    func setMuted(_ isMuted: Bool)
    /// A hidden page goes on running and draws nothing.
    func setHidden(_ isHidden: Bool)
    /// Draws the page's next frame, where anything on it has changed.
    func draw()
    func close()
}

enum FXPageEvent {
    case drew(IOSurfaceRef)
    /// A new page has taken the place of the one before.
    case started
    /// The page could not be loaded, or its process ended.
    case failed(String)
}

/// Runs the web pages that effects show, each in a hidden browser of its own, and gives their
/// pictures to the decks and Master (`FXPageStore`). A page is open as long as an effect that shows
/// it is on an open deck, or on Master while its window is open, also while the effect is off: it is
/// there when the effect turns on. Effects that set the same page share it, so a preset with the
/// page that the chain before it showed goes on with it.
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
    /// Sent when a page fails, or no longer does.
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

    private final class Page {
        var page: FXWebPage
        var browser: FXPageBrowser?
        let feed: FXPageFeed
        /// Some effect that shows it is on.
        var isOn = false
        /// It shows once a chain that waits for a beat or a cue takes over, and must have a picture then.
        var isExpected = false
        var expectedAt = -CFTimeInterval.infinity
        var isMuted = true
        var isHidden = true
        var density = FXPageDensity()
        var failure: String?
        /// It loads anew, and what it still draws of the page before does not count.
        var waitsForStart = false

        init(_ page: FXWebPage, wake: @escaping @Sendable () -> Void) {
            self.page = page
            feed = FXPageFeed(wake: wake)
        }

        /// A page that starts anew whenever its effect turns on must not show as it was before that.
        func updateBlank() {
            feed.isBlank = failure != nil || waitsForStart || (page.owner != nil && !isOn)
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
                let page = Page(use.page) { [weak self] in DispatchQueue.main.async { self?.startDrawing() } }
                open.append(page)
                next[use.effect] = page
            }
        }
        leaving.merge(pages.filter { next[$0.key] == nil }) { $1 }
        pages = next

        for page in open {
            let shown = current.filter { next[$0.effect] === page }
            let isOn = shown.contains(where: \.isOn), isHeard = shown.contains { $0.isOn && $0.hasSound }
            if isOn, !page.isOn, page.page.owner != nil, page.browser != nil { load(page, anew: true) }
            page.isOn = isOn
            page.isExpected = waiting.contains { $0.isOn && next[$0.effect] === page }
            page.updateBlank()
            if page.isMuted == isHeard {
                page.isMuted = !isHeard
                page.browser?.setMuted(!isHeard)
            }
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
        }
        open.removeAll { page in !pages.values.contains { $0 === page } }
        for page in open where page.browser == nil && page.failure == nil {
            page.browser = makeBrowser(page.page, page.density.value, page.isMuted) { [weak self, weak page] event in
                guard let self, let page, page.browser != nil else { return }
                handle(event, of: page)
            }
            if page.browser == nil { fail(page, "The web browser could not start.") }
        }
        startDrawing()
    }

    // MARK: - Pages

    private func change(_ page: Page, to next: FXWebPage) {
        let old = page.page
        page.page = next
        guard let browser = page.browser else {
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
        page.waitsForStart = anew || hadFailed
        page.updateBlank()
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
        case .failed(let reason):
            fail(page, reason)
        }
    }

    /// Nothing shows in place of a page that failed: not what Chromium says about it.
    private func fail(_ page: Page, _ reason: String) {
        page.failure = reason
        page.updateBlank()
        changes.send()
    }

    /// Why the effect's page does not show, nil while nothing is wrong.
    func failure(of effect: UUID) -> String? { pages[effect]?.failure }

    /// Loads the effect's page again, for every effect that shows it.
    func reload(_ effect: UUID) {
        guard let page = pages[effect] else { return }
        guard page.browser != nil else {
            // It could not start.
            page.failure = nil
            page.updateBlank()
            changes.send()
            return setNeedsTurnEnd()
        }
        if page.failure == nil { page.browser?.reload() } else { load(page, anew: true) }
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
            let isAsked = page.feed.wasAsked(since: now - Self.idleDelay) || page.expectedAt >= now - Self.idleDelay
            if isAsked == page.isHidden {
                page.isHidden = !isAsked
                if !isAsked { page.feed.rest() }
                browser.setHidden(!isAsked)
            }
            guard isAsked else { continue }
            draws = true
            if page.density.update(shown: page.feed.takeDensity(), width: page.page.width, height: page.page.height, at: now) {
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
