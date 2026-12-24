import Combine
import Foundation

/// Engine-agnostic interface bridging a browser tab to its live renderer (CEF Chromium).
@MainActor
protocol WebBrowserPageController: AnyObject {
    func loadURLString(_ urlString: String)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func evaluateJavaScript(_ script: String)
    func setAudioMuted(_ muted: Bool)
    func updateMirrorSize(width: Int, height: Int)
    func updatePreviewAtlasSize(width: Int, height: Int)
    func setPreviewAtlasAllowed(_ allowed: Bool)
    func fetchInMemory(
        url: URL,
        pageOriginURL: URL?,
        headers: [String: String],
        maxBytes: Int
    ) async -> WebBrowserInMemoryFetchResponse?
    func close()
}

extension WebBrowserPageController {
    func updatePreviewAtlasSize(width: Int, height: Int) {}
    func setPreviewAtlasAllowed(_ allowed: Bool) {}
    func fetchInMemory(
        url: URL,
        pageOriginURL: URL?,
        headers: [String: String],
        maxBytes: Int
    ) async -> WebBrowserInMemoryFetchResponse? {
        nil
    }
}

/// Manages multiple tabs in the Web Browser window, per-tab Chromium navigation,
/// and independent per-tab Deck 1~4 GPU routing (switching tabs never breaks or
/// reassigns any Deck until the user manually clicks that Deck from another tab).
@MainActor
final class WebBrowserViewModel: ObservableObject {
    private static let lastURLKey = "webBrowserLastURL"
    /// The open tabs, saved when VJDeck quits with the browser window open.
    private static let sessionKey = "webBrowserSession"

    struct SavedSession: Codable, Equatable {
        struct Tab: Codable, Equatable {
            var url: String
            var title: String
        }
        var tabs: [Tab]
        var selectedIndex: Int
    }
    private static let showBookmarksKey = "webBrowserShowBookmarks"

    @Published private(set) var tabs: [WebBrowserTab]
    @Published var selectedTabID: UUID

    /// Right sidebar with the bookmark list. It takes the place of the history sidebar.
    @Published var showBookmarksSidebar = UserDefaults.standard.bool(forKey: showBookmarksKey) {
        didSet {
            UserDefaults.standard.set(showBookmarksSidebar, forKey: Self.showBookmarksKey)
            if showBookmarksSidebar { showHistorySidebar = false }
        }
    }
    /// Right sidebar with the history list, in place of the bookmark list. Not restored at launch,
    /// so a session that never opens it never reads history.
    @Published var showHistorySidebar = false {
        didSet {
            if showHistorySidebar { showBookmarksSidebar = false }
        }
    }
    /// Debug-only GPU texture preview sidebar (Debug builds; right-click the GPU status chip).
    @Published var showMiniPreview = false
    @Published var addressBarFocusTrigger: Int = 0
    /// Set with each focus request and cleared by the view that applies it, so a
    /// request made before the browser window first renders is not lost.
    private var isAddressBarFocusPending = false
    /// Shortcuts a focused web page left unhandled, for the window to perform.
    let commands = PassthroughSubject<WebBrowserCommand, Never>()
    @Published private(set) var availableDeckNumbers: [Int] = []
    /// Maps each routed Deck number (1...4) to the specific Browser tab ID it is bound to.
    @Published private(set) var deckTabAssignments: [Int: UUID] = [:] {
        didSet {
            let routed = routedTabIDs
            for tab in tabs {
                tab.setRoutedToDeck(routed.contains(tab.id))
            }
        }
    }
    /// True while a window restored at launch has not been used yet: the page area shows a
    /// placeholder and no tab creates its Chromium browser, so launching VJDeck never starts
    /// Chromium (about 1 GB and its helper processes) on its own.
    @Published private(set) var isPageLoadDeferred = false
    /// The page waits until somebody asks for it (`askForPage`), whatever else is done in the window: a key
    /// may be meant for a deck, and a click for another tab.
    private(set) var isPageLoadDeferredUntilAsked = false
    /// Tabs restored from the previous session that have not loaded yet. Such a tab creates no
    /// Chromium browser until it is selected, routed to a Deck or reloaded from its menu
    /// (WebBrowserTabHostView), like a restored background tab in Chrome.
    @Published private(set) var dormantTabIDs: Set<UUID> = []

    var isEditingAddressBar = false
    /// The last tab is an effect's page that has closed: the window goes with it.
    var onLastTabClosed: () -> Void = {}
    let captureService: WebBrowserCaptureService
    let waveformService: WebBrowserWaveformService
    /// Where each tab's visits go (`WebBrowserTab.visitRecorder`); nil records nothing.
    private let historyRecorder: (any WebBrowserHistoryRecording)?

    private var cancellables = Set<AnyCancellable>()
    private var deckBrowserObservers: [Int: AnyCancellable] = [:]
    private var selectedTabObserver: AnyCancellable?

    var selectedTab: WebBrowserTab {
        tabs.first(where: { $0.id == selectedTabID }) ?? tabs[0]
    }

    /// All tab IDs currently routed to at least one Deck (1...4).
    var routedTabIDs: Set<UUID> {
        Set(deckTabAssignments.values)
    }

    /// All deck numbers currently bound to any tab.
    var routedDeckNumbers: Set<Int> {
        Set(deckTabAssignments.keys)
    }

    /// Sorted deck numbers currently bound to a specific tab.
    func deckNumbers(for tabID: UUID) -> [Int] {
        deckTabAssignments.compactMap { $0.value == tabID ? $0.key : nil }.sorted()
    }

    /// Title of the tab currently assigned to `deckNumber`, if any.
    func assignedTabTitle(for deckNumber: Int) -> String? {
        guard let tabID = deckTabAssignments[deckNumber] else { return nil }
        return tabs.first(where: { $0.id == tabID })?.title
    }

    /// All tab IDs that must remain compositing (`isHidden = false`) so their GPU
    /// `IOSurface`s keep pumping 60fps frames even when covered by another tab.
    var liveCompositingTabIDs: Set<UUID> {
        var ids = routedTabIDs
        ids.insert(selectedTabID)
        return ids
    }

    // Convenience accessors forwarding the selected tab for top-bar UI bindings
    var urlText: String {
        get { selectedTab.urlText }
        set {
            selectedTab.urlText = newValue
            objectWillChange.send()
        }
    }
    var pageTitle: String { selectedTab.title }
    var canGoBack: Bool { selectedTab.canGoBack }
    var canGoForward: Bool { selectedTab.canGoForward }
    var isLoading: Bool { selectedTab.isLoading }
    var estimatedProgress: Double { selectedTab.estimatedProgress }
    var navigationError: String? { selectedTab.navigationError }
    var detectedMedia: WebBrowserDetectedMedia? { selectedTab.detectedMedia }
    var isPageMuted: Bool { selectedTab.isPageMuted }

    init(
        captureService: WebBrowserCaptureService? = nil,
        waveformService: WebBrowserWaveformService = .shared,
        restoresSession: Bool = false,
        historyRecorder: (any WebBrowserHistoryRecording)? = nil
    ) {
        self.captureService = captureService ?? .shared
        self.waveformService = waveformService
        self.historyRecorder = historyRecorder
        var firstOpening = WebBrowserHistoryTabRecorder.Opening.restore
        if restoresSession, let session = Self.loadSavedSession() {
            let restored = session.tabs.map {
                WebBrowserTab(initialURLString: Self.restorableAddress($0.url), title: $0.title)
            }
            let selectedIndex = restored.indices.contains(session.selectedIndex) ? session.selectedIndex : 0
            self.tabs = restored
            self.dormantTabIDs = Set(restored.enumerated().filter { $0.offset != selectedIndex }.map(\.element.id))
            self.selectedTabID = restored[selectedIndex].id
        } else {
            let saved = UserDefaults.standard.string(forKey: Self.lastURLKey)
            let initialURL = (saved?.isEmpty == false) ? saved! : WebBrowserURLResolver.homeURL.absoluteString
            firstOpening = Self.firstTabOpening(savedLastURL: saved)
            let initialTab = WebBrowserTab(initialURLString: initialURL, title: "Web Browser")
            self.tabs = [initialTab]
            self.selectedTabID = initialTab.id
        }

        for tab in tabs {
            self.captureService.registerTab(tab.id, title: tab.title)
            attachVisitRecorder(to: tab, opening: firstOpening)
        }

        observeSelectedTab()
        observeDecks()
        observeWaveformCacheClear()
    }

    /// How the window's first tab opens when no session was restored: reopening the remembered
    /// last address is not a visit, while the homepage of a window with nothing remembered is one,
    /// as in a new tab.
    nonisolated static func firstTabOpening(savedLastURL: String?) -> WebBrowserHistoryTabRecorder.Opening {
        savedLastURL?.isEmpty == false ? .restore : .user
    }

    // MARK: - Tab Management

    @discardableResult
    func openNewTab(
        url: URL? = nil,
        select: Bool = true,
        focusAddressBar: Bool = false,
        fromDeck: Bool = false,
        openedByPage: Bool = false
    ) -> WebBrowserTab {
        let initialURLString = url?.absoluteString ?? WebBrowserURLResolver.homeURL.absoluteString
        let title = url?.host ?? "New Tab"
        let tab = WebBrowserTab(initialURLString: initialURLString, title: title)
        attachVisitRecorder(to: tab, opening: openedByPage ? .page : .user)
        tabs.append(tab)
        captureService.registerTab(tab.id, title: tab.title)
        if select {
            selectTab(tab.id, fromDeck: fromDeck)
        }
        if focusAddressBar {
            requestAddressBarFocus()
        }
        return tab
    }

    func requestAddressBarFocus() {
        isAddressBarFocusPending = true
        addressBarFocusTrigger &+= 1
    }

    /// Returns whether a focus request is waiting, and clears it.
    func takeAddressBarFocusRequest() -> Bool {
        defer { isAddressBarFocusPending = false }
        return isAddressBarFocusPending
    }

    /// `fromDeck` marks a selection made by a Deck control (its globe button)
    /// rather than in the browser. It then keeps a CUE or speed nudge held on a
    /// Deck-routed tab running, since that hold belongs to the Deck.
    func selectTab(_ id: UUID, fromDeck: Bool = false) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        askForPage()
        if selectedTabID != id {
            let previousTab = selectedTab
            // Not loaded yet: it waits until it is selected again, and does not start to play behind this one.
            if previousTab.pageController == nil { dormantTabIDs.insert(previousTab.id) }
            if !fromDeck || deckNumbers(for: previousTab.id).isEmpty {
                previousTab.endSpeedNudge()
                previousTab.cueRelease()
            }
            isEditingAddressBar = false
            dormantTabIDs.remove(id)
            selectedTabID = id
            observeSelectedTab()
            selectedTab.requestMirrorRefresh()
            // Switching tabs never changes any Deck's bound tab.
        }
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        selectTab(tabs[index].id)
    }

    func selectNextTab() {
        guard tabs.count > 1,
              let idx = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectTab(tabs[(idx + 1) % tabs.count].id)
    }

    func selectPreviousTab() {
        guard tabs.count > 1,
              let idx = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectTab(tabs[(idx - 1 + tabs.count) % tabs.count].id)
    }

    /// Adds a tab that shows an effect's page.
    func append(_ tab: WebBrowserTab) {
        tabs.append(tab)
    }

    /// The tabs that have no browser yet get one only once they are selected.
    func deferUnloadedTabs() {
        dormantTabIDs.formUnion(tabs.filter { $0.pageController == nil }.map(\.id))
    }

    @discardableResult
    func duplicateTab(_ id: UUID) -> WebBrowserTab? {
        guard let source = tabs.first(where: { $0.id == id }), source.livePage == nil else { return nil }
        let url = source.currentURL ?? WebBrowserURLResolver.resolve(source.urlText)
        let copy = WebBrowserTab(
            initialURLString: url?.absoluteString ?? WebBrowserURLResolver.homeURL.absoluteString,
            title: source.title
        )
        copy.sourceMode = source.sourceMode
        copy.isLooping = source.isLooping
        // Like Chrome, a duplicate reopens a page the tab already shows, not a new visit.
        attachVisitRecorder(to: copy, opening: .restore)
        if let idx = tabs.firstIndex(where: { $0.id == id }) {
            tabs.insert(copy, at: idx + 1)
        } else {
            tabs.append(copy)
        }
        captureService.registerTab(copy.id, title: copy.title)
        selectTab(copy.id)
        return copy
    }

    /// Moves a tab to `index` in the tab order, as dragging it along the tab strip does.
    func moveTab(_ id: UUID, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(0, index), tabs.count - 1)
        guard target != from else { return }
        // One assignment, so subscribers never see the tab missing.
        var reordered = tabs
        reordered.insert(reordered.remove(at: from), at: target)
        tabs = reordered
    }

    /// Closes the specified tab. Returns `false` if it was the last tab (caller may close the window).
    @discardableResult
    func closeTab(_ id: UUID) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return true }
        guard tabs.count > 1 else { return false }

        let closing = tabs[idx]
        if selectedTabID == id, closing.livePage != nil { leaveLivePage(at: idx) }
        closing.analysis.resetWaveformState()
        closing.pauseAllMedia()
        disconnectDecks(boundTo: id)
        captureService.removeTab(id)
        dormantTabIDs.remove(id)
        tabs.remove(at: idx)

        if selectedTabID == id {
            let nextIdx = min(idx, tabs.count - 1)
            dormantTabIDs.remove(tabs[nextIdx].id)
            selectedTabID = tabs[nextIdx].id
            observeSelectedTab()
        }
        return true
    }

    func closeOtherTabs(keeping id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        for tab in tabs where tab.id != id {
            tab.analysis.resetWaveformState()
            tab.pauseAllMedia()
            disconnectDecks(boundTo: tab.id)
            captureService.removeTab(tab.id)
        }
        tabs.removeAll { $0.id != id }
        dormantTabIDs = []
        if selectedTabID != id {
            selectedTabID = id
            observeSelectedTab()
        }
    }

    // MARK: - Selected Tab Navigation & Media Actions

    func loadInputURL() {
        guard let url = WebBrowserURLResolver.resolve(selectedTab.urlText) else { return }
        load(url: url)
    }

    func load(url: URL) {
        // An effect's page is where the effect says.
        guard selectedTab.livePage == nil else {
            openNewTab(url: url)
            return
        }
        askForPage()
        UserDefaults.standard.set(url.absoluteString, forKey: Self.lastURLKey)
        selectedTab.visitRecorder?.userStartedNavigation()
        selectedTab.load(url: url)
    }

    /// The tab menu's Reload. A restored tab that has not loaded yet loads now, in the background.
    func reloadTab(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        // The selected tab, which waits, would load along with it. Selecting this one leaves it waiting.
        if isPageLoadDeferredUntilAsked, id != selectedTabID { return selectTab(id) }
        askForPage()
        if dormantTabIDs.contains(id), tab.pageController == nil {
            dormantTabIDs.remove(id)
        } else {
            tab.reloadOrStop()
        }
    }

    func goBack() { selectedTab.goBack() }
    func goForward() { selectedTab.goForward() }
    func reloadOrStop() {
        guard !isPageLoadDeferred else { return askForPage() }
        selectedTab.reloadOrStop()
    }
    func togglePlayPause() { selectedTab.togglePlayPause() }
    func toggleMute() { selectedTab.toggleMute() }
    func setVolume(_ value: Double) { selectedTab.setVolume(value) }
    func toggleLoop() { selectedTab.toggleLoop() }
    func seek(toNormalized normalized: Double) { selectedTab.seek(toNormalized: normalized) }
    func seekBy(_ deltaSeconds: Double) { selectedTab.seekBy(deltaSeconds) }
    func cuePress() { selectedTab.cuePress() }
    func cueRelease() { selectedTab.cueRelease() }
    func setCuePointHere() { selectedTab.setCuePointHere() }
    func setPlaybackRate(_ rate: Double) { selectedTab.setPlaybackRate(rate) }
    func resetPlaybackRate() { selectedTab.resetPlaybackRate() }
    func beginSpeedNudge(_ rate: Double) { selectedTab.beginSpeedNudge(rate) }
    func endSpeedNudge() { selectedTab.endSpeedNudge() }
    func cycleDetectedSource() { selectedTab.cycleDetectedSource() }
    func requestDetectedSourceSnapshots() { selectedTab.requestDetectedSourceSnapshots() }
    func selectDetectedSource(id: Int) {
        selectedTab.selectDetectedSource(id: id)
    }

    func setSelectedTabSourceMode(_ mode: WebBrowserSourceMode) {
        let tab = selectedTab
        if tab.sourceMode != mode {
            tab.sourceMode = mode
            tab.stopDetectedSourcePreview(captureService: captureService)
            tab.applySourceMode()
        }
    }

    func pauseAllMedia() {
        for tab in tabs {
            tab.pauseAllMedia()
        }
    }

    // MARK: - Session Restore

    /// The tabs in order, each at the address it last committed: a submitted address that is still
    /// loading, or the saved one of a tab that never loaded.
    var savedSession: SavedSession {
        let tabs = tabs.filter { $0.livePage == nil }
        return SavedSession(
            tabs: tabs.map { tab in
                let address = tab.committedAddress.isEmpty
                    ? (tab.currentURL?.absoluteString ?? "")
                    : tab.committedAddress
                return SavedSession.Tab(url: Self.restorableAddress(address), title: tab.title)
            },
            selectedIndex: tabs.firstIndex(where: { $0.id == selectedTabID }) ?? 0
        )
    }

    /// A web address as it is, anything else (about:blank, blob:, a stray search term) as the home
    /// page: a restored tab loads its address through the address bar's resolver, which would turn
    /// those into a web search.
    nonisolated static func restorableAddress(_ address: String) -> String {
        (WebBrowserURLResolver.resolveWebAddress(address) ?? WebBrowserURLResolver.homeURL).absoluteString
    }

    func saveSession() {
        guard let data = try? JSONEncoder().encode(savedSession) else { return }
        UserDefaults.standard.set(data, forKey: Self.sessionKey)
    }

    static func clearSavedSession() {
        UserDefaults.standard.removeObject(forKey: sessionKey)
    }

    private static func loadSavedSession() -> SavedSession? {
        guard let data = UserDefaults.standard.data(forKey: sessionKey),
              let session = try? JSONDecoder().decode(SavedSession.self, from: data),
              !session.tabs.isEmpty else { return nil }
        return session
    }

    func deferPageLoad(untilAsked: Bool = false) {
        isPageLoadDeferred = true
        isPageLoadDeferredUntilAsked = untilAsked
    }

    /// Lets the tabs create their browsers; the first use of a restored window calls this.
    func startDeferredPageLoad() {
        guard isPageLoadDeferred, !isPageLoadDeferredUntilAsked else { return }
        isPageLoadDeferred = false
    }

    /// Somebody wants to see the selected tab's page, or another in its place.
    func askForPage() {
        isPageLoadDeferredUntilAsked = false
        startDeferredPageLoad()
    }

    func resetSessionState() {
        askForPage()
        dormantTabIDs = []
        for tab in tabs {
            tab.analysis.resetWaveformState()
        }
        let last = selectedTab.livePage == nil ? selectedTab : tabs.last { $0.livePage == nil }
        let remembered = last?.currentURL?.absoluteString
            ?? UserDefaults.standard.string(forKey: Self.lastURLKey)
        let lastURL = remembered?.isEmpty == false ? remembered! : WebBrowserURLResolver.homeURL.absoluteString
        let cleanTab = WebBrowserTab(initialURLString: lastURL, title: "Web Browser")
        attachVisitRecorder(to: cleanTab, opening: Self.firstTabOpening(savedLastURL: remembered))
        tabs = [cleanTab]
        selectedTabID = cleanTab.id
        isEditingAddressBar = false
        observeSelectedTab()
    }

    func registerAllTabsWithCaptureService() {
        for tab in tabs where tab.livePage == nil {
            captureService.registerTab(tab.id, title: tab.title)
        }
    }

    // MARK: - Per-Tab Browser Engine Event Sync

    private func attachVisitRecorder(to tab: WebBrowserTab, opening: WebBrowserHistoryTabRecorder.Opening) {
        guard let historyRecorder else { return }
        tab.visitRecorder = WebBrowserHistoryTabRecorder(recording: historyRecorder, opening: opening)
    }

    func attachPageController(_ controller: any WebBrowserPageController, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        // Runs inside SwiftUI's makeNSView/updateNSView, so it must not publish capture state; tabs are
        // already registered when created and when the window opens (registerAllTabsWithCaptureService).
        tab.pageController = controller
        tab.applyMuteOverrideIfNeeded()
    }

    func detachPageController(_ controller: any WebBrowserPageController, for tabID: UUID) {
        if let tab = tabs.first(where: { $0.id == tabID }), tab.pageController === controller {
            tab.pageController = nil
        }
    }

    func handleLoadingStateChange(
        isLoading: Bool,
        canGoBack: Bool,
        canGoForward: Bool,
        for tabID: UUID
    ) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.isLoading = isLoading
        tab.canGoBack = canGoBack
        tab.canGoForward = canGoForward
        tab.visitRecorder?.loadingStateChanged(isLoading: isLoading)
    }

    /// `documentLoad` is the transition of the document load that committed the address, or nil when
    /// the page changed its own address (fragment, pushState, replaceState).
    func handleAddressChange(
        _ urlString: String,
        documentLoad: WebBrowserHistoryTransition? = nil,
        historyMove: Bool = false,
        for tabID: UUID
    ) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              !urlString.isEmpty,
              let url = URL(string: urlString) else { return }
        tab.visitRecorder?.addressChanged(to: url, documentLoad: documentLoad, historyMove: historyMove)
        // SPA navigations (e.g. YouTube video → video) change the address without a
        // main-frame load start, so drop the previous video's CUE point here too. A page that only
        // strips tracking parameters from its address (Niconico drops `?rf=…&ra=…` after its player
        // already fetched the new video's manifests) is still the same video: keep its manifests.
        if let previous = tab.currentURL, !Self.isSameMediaPage(previous, url) {
            tab.resetCueState()
            tab.holdCueIdentity(whileReporting: tab.detectedMedia)
            tab.analysis.clearObservedManifests()
            tab.analysis.resetWaveformState()
        }
        tab.currentURL = url
        tab.committedAddress = urlString
        if !(tabID == selectedTabID && isEditingAddressBar) {
            tab.urlText = urlString
        }
        if tabID == selectedTabID {
            UserDefaults.standard.set(urlString, forKey: Self.lastURLKey)
        }
        refreshWaveformAnalysis(for: tab)
    }

    /// `true` when two URLs differ at most by fragment (in-page anchor jumps).
    nonisolated static func isSameDocument(_ lhs: URL, _ rhs: URL) -> Bool {
        func stripped(_ url: URL) -> String {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return url.absoluteString
            }
            components.fragment = nil
            return components.string ?? url.absoluteString
        }
        return stripped(lhs) == stripped(rhs)
    }

    /// Same video despite the address change; shared with CEF's navigation generation so a
    /// manifest response in flight across the change is kept too (`VJDeckMediaPageIdentity`).
    nonisolated static func isSameMediaPage(_ lhs: URL, _ rhs: URL) -> Bool {
        VJDeckMediaPageIdentity.isSameMediaPage(lhs.absoluteString, newURL: rhs.absoluteString)
    }

    func handleTitleChange(_ title: String, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.visitRecorder?.titleChanged(title)
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? (tab.currentURL?.host ?? "Web Browser") : trimmed
        if tab.title != resolved {
            tab.title = resolved
            captureService.updateTitle(resolved, for: tabID)
        }
    }

    func handleProgressChange(_ progress: Double, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.estimatedProgress = max(0, min(1, progress))
    }

    func handleNavigationStart(for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.navigationError = nil
        tab.detectedMedia = nil
        tab.stopDetectedSourcePreview(captureService: captureService)
        tab.clearAudioIndicator()
        tab.isEditingText = false
        tab.resetCueState()
        tab.analysis.clearObservedManifests()
        tab.analysis.clearObservedPlayInfos()
        tab.analysis.resetWaveformState()
        tab.clearActiveSpeedNudge()
        tab.resetCaptureGeometryCache()
        captureService.clearSource(for: tabID)
    }

    func handleNavigationFinish(for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.applyMuteOverrideIfNeeded()
        tab.applyLoopOverrideIfNeeded()
        tab.requestMirrorRefresh()
    }

    func handleNavigationFailureMessage(_ message: String, failedURL: String? = nil, afterCommit: Bool = false, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.navigationError = message
        tab.visitRecorder?.loadFailed(url: failedURL.flatMap(URL.init(string:)), afterCommit: afterCommit)
    }

    func handleTrackerMessage(_ body: Any, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              let dict = body as? [String: Any] else { return }
        if (dict["type"] as? String) == "sourceSnapshots" {
            handleSourceSnapshotsMessage(dict, for: tab)
            return
        }
        if (dict["type"] as? String) == "bilibiliPlayInfo" {
            handleBilibiliPlayInfoMessage(dict, for: tab)
            return
        }
        let found = (dict["found"] as? Bool) ?? false
        let corsBlocked = (dict["corsBlocked"] as? Bool) ?? false
        let modeStr = (dict["mode"] as? String) ?? "video"
        let mode = WebBrowserSourceMode(rawValue: modeStr) ?? .video
        tab.isAudibleIfUnmuted = (dict["audibleIfUnmuted"] as? Bool) ?? false
        tab.isAudible = (dict["audible"] as? Bool) ?? false
        tab.isEditingText = (dict["editingText"] as? Bool) ?? false

        guard found else {
            if tab.detectedMedia != nil {
                tab.detectedMedia = nil
            }
            tab.clearPlaybackClockSample()
            tab.analysis.resetWaveformState()
            if tab.isPreviewAtlasActive || !tab.detectedSources.isEmpty {
                tab.stopDetectedSourcePreview(captureService: captureService)
            }
            if tab.shouldNotifyCaptureService(width: 0, height: 0, hasSource: false, corsBlocked: false, mode: mode) {
                captureService.updateExpectedSource(
                    for: tabID, width: 0, height: 0, hasSource: false, corsBlocked: false, mode: mode
                )
            }
            return
        }

        let width = (dict["sourceWidth"] as? NSNumber)?.intValue ?? 0
        let height = (dict["sourceHeight"] as? NSNumber)?.intValue ?? 0
        let volume = (dict["volume"] as? NSNumber)?.doubleValue ?? 1.0
        let playbackRate = (dict["playbackRate"] as? NSNumber)?.doubleValue ?? 1.0
        let isLooping = (dict["isLooping"] as? Bool) ?? tab.isLooping
        let rawCurrentTime = max(0, (dict["currentTime"] as? NSNumber)?.doubleValue ?? 0)
        let duration = max(0, (dict["duration"] as? NSNumber)?.doubleValue ?? 0)
        let isLive = (dict["isLive"] as? Bool) ?? (duration <= 0)
        let isAdPlaying = (dict["isAdPlaying"] as? Bool) ?? false
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let resolvedTime = mode == .video ? tab.resolvedTelemetryCurrentTime(rawCurrentTime, nowNs: nowNs) : 0
        let isPlaying = (dict["isPlaying"] as? Bool) ?? false
        let previousMedia = tab.detectedMedia
        let mediaSrc = (dict["mediaSrc"] as? String) ?? ""
        if mode != .video {
            tab.clearPlaybackClockSample()
        } else if let sample = Self.playbackClockSample(from: dict, rate: playbackRate) {
            tab.recordPlaybackClockSample(
                sample,
                seekSerial: (dict["seekSerial"] as? NSNumber)?.intValue,
                mediaSrc: mediaSrc,
                nowNs: nowNs
            )
        } else {
            // Otherwise the last exact time stays (it stops running on after a moment) rather
            // than the smoothed clock, unless this report says it is out of date.
            tab.noteReportWithoutExactTime(mediaSrc: mediaSrc, isPlaying: isPlaying, nowNs: nowNs)
        }

        let info = WebBrowserDetectedMedia(
            sourceMode: mode,
            sourceWidth: width,
            sourceHeight: height,
            isPlaying: isPlaying,
            isMuted: (dict["isMuted"] as? Bool) ?? false,
            volume: max(0, min(1, volume)),
            isLooping: isLooping,
            playbackRate: playbackRate,
            currentTime: resolvedTime,
            duration: duration,
            isLiveStream: isLive,
            isAdPlaying: mode == .video && isAdPlaying,
            sourceCount: max(1, (dict["count"] as? NSNumber)?.intValue ?? 1),
            activeIndex: max(0, (dict["activeIndex"] as? NSNumber)?.intValue ?? 0),
            isCORSBlocked: corsBlocked,
            activeSourceID: max(0, (dict["activeSourceId"] as? NSNumber)?.intValue ?? 0),
            mediaSrc: mediaSrc
        )

        if tab.detectedMedia != info {
            tab.detectedMedia = info
        }
        tab.identifyVideoForCues(
            pageURL: tab.currentURL ?? WebBrowserURLResolver.resolve(tab.committedAddress),
            store: waveformService.diskStore
        )
        refreshWaveformAnalysis(for: tab)
        if info.sourceCount <= 1 && (tab.isPreviewAtlasActive || !tab.detectedSources.isEmpty) {
            tab.stopDetectedSourcePreview(captureService: captureService)
        }
        if mode == .video {
            if tab.shouldAcceptTelemetryVolume(nowNs: nowNs) {
                tab.syncVolumeFromTelemetry(info.volume)
            }
            if tab.shouldAcceptTelemetryRate(nowNs: nowNs), abs(tab.playbackRate - info.playbackRate) > 0.01 {
                tab.playbackRate = info.playbackRate
            }
            // Swift `tab.isLooping` is authoritative per tab; push it to newly detected videos
            // or if the injected script booted with a different default after navigation.
            if previousMedia?.sourceMode != .video || info.isLooping != tab.isLooping {
                tab.applyLoopOverrideIfNeeded()
            }
            // An ad's length says nothing about the video's CUE point.
            if !info.isAdPlaying && info.duration > 0 && tab.cuePointSeconds > info.duration {
                tab.cuePointSeconds = 0
            }
        }

        let hasSource = width > 0 && height > 0
        if tab.shouldNotifyCaptureService(
            width: width, height: height, hasSource: hasSource, corsBlocked: corsBlocked, mode: mode
        ) {
            // The mirror carries a canvas only; a video comes through the engine export.
            if hasSource && mode == .canvas {
                tab.pageController?.updateMirrorSize(width: width, height: height)
            }
            captureService.updateExpectedSource(
                for: tabID,
                width: width,
                height: height,
                hasSource: hasSource,
                corsBlocked: corsBlocked,
                mode: mode
            )
        }
    }

    /// The exact time a video report carries (see `WebBrowserPlaybackClockSample`).
    static func playbackClockSample(from dict: [String: Any], rate: Double) -> WebBrowserPlaybackClockSample? {
        guard let time = (dict["preciseTime"] as? NSNumber)?.doubleValue,
              let wallMs = (dict["clockWallMs"] as? NSNumber)?.doubleValue,
              time.isFinite, time >= 0, wallMs.isFinite, wallMs > 0 else {
            return nil
        }
        let duration = (dict["preciseDuration"] as? NSNumber)?.doubleValue ?? 0
        return WebBrowserPlaybackClockSample(
            mediaTime: time,
            wallTime: wallMs / 1000,
            rate: rate,
            isAdvancing: (dict["clockAdvancing"] as? Bool) ?? false,
            duration: duration.isFinite && duration > 0 ? duration : 0,
            isSeeking: (dict["clockSeeking"] as? Bool) ?? false
        )
    }

    private func handleSourceSnapshotsMessage(_ dict: [String: Any], for tab: WebBrowserTab) {
        guard tab.isPreviewAtlasActive else { return }

        let modeStr = (dict["mode"] as? String) ?? tab.sourceMode.rawValue
        let mode = WebBrowserSourceMode(rawValue: modeStr) ?? tab.sourceMode
        guard mode == tab.sourceMode else { return }

        guard let rawCols = (dict["atlasCols"] as? NSNumber)?.intValue,
              let rawRows = (dict["atlasRows"] as? NSNumber)?.intValue,
              (1...WebBrowserDetectedSourceItem.maxAtlasCols).contains(rawCols),
              (1...WebBrowserDetectedSourceItem.maxAtlasRows).contains(rawRows),
              let rawItems = dict["items"] as? [[String: Any]] else {
            return
        }

        let maxSlots = min(WebBrowserDetectedSourceItem.maxSources, rawCols * rawRows)
        guard rawItems.count <= maxSlots else { return }

        var seenIDs = Set<Int>()
        var seenTiles = Set<Int>()
        var parsed: [WebBrowserDetectedSourceItem] = []
        parsed.reserveCapacity(rawItems.count)

        for item in rawItems {
            guard let id = (item["id"] as? NSNumber)?.intValue, id > 0,
                  seenIDs.insert(id).inserted,
                  let index = (item["index"] as? NSNumber)?.intValue, index >= 0,
                  let tileIndex = (item["tileIndex"] as? NSNumber)?.intValue,
                  (0..<maxSlots).contains(tileIndex),
                  seenTiles.insert(tileIndex).inserted else {
                return
            }
            let width = max(0, (item["width"] as? NSNumber)?.intValue ?? 0)
            let height = max(0, (item["height"] as? NSNumber)?.intValue ?? 0)
            let isActive = (item["isActive"] as? Bool) ?? false
            let isPlaying = (item["isPlaying"] as? Bool) ?? false
            let isMuted = (item["isMuted"] as? Bool) ?? false
            let isAudible = (item["isAudible"] as? Bool) ?? false
            let isPiP = (item["isPiP"] as? Bool) ?? false
            let currentTime = max(0, (item["currentTime"] as? NSNumber)?.doubleValue ?? 0)
            let duration = max(0, (item["duration"] as? NSNumber)?.doubleValue ?? 0)
            let isLive = (item["isLive"] as? Bool) ?? (duration <= 0)
            let corsBlocked = (item["corsBlocked"] as? Bool) ?? false
            let hasFrame = (item["hasFrame"] as? Bool) ?? false

            parsed.append(WebBrowserDetectedSourceItem(
                id: id,
                index: index,
                tileIndex: tileIndex,
                atlasCols: rawCols,
                atlasRows: rawRows,
                sourceMode: mode,
                width: width,
                height: height,
                isActive: isActive,
                isPlaying: isPlaying,
                isMuted: isMuted,
                isAudible: isAudible,
                isPiP: isPiP,
                currentTime: currentTime,
                duration: duration,
                isLiveStream: isLive,
                isCORSBlocked: corsBlocked,
                hasFrame: hasFrame
            ))
        }

        // Derive atlas pixel dimensions natively from validated grid bounds (never trust page sizes).
        let derivedWidth = rawCols * WebBrowserDetectedSourceItem.tilePixelWidth
        let derivedHeight = rawRows * WebBrowserDetectedSourceItem.tilePixelHeight
        let nextSize = CGSize(width: derivedWidth, height: derivedHeight)
        if tab.expectedPreviewAtlasPixelSize != nextSize {
            tab.updateExpectedPreviewAtlasPixelSize(nextSize)
            tab.pageController?.updatePreviewAtlasSize(width: derivedWidth, height: derivedHeight)
        }

        if tab.detectedSources != parsed {
            tab.detectedSources = parsed
        }
    }

    // MARK: - Deck Routing (Per-Tab Persistent Binding)

    /// Routes the currently selected tab to `deckNumber`.
    /// - If `deckNumber` is already bound to the selected tab: disconnects `deckNumber`.
    /// - If `deckNumber` is unbound OR bound to another tab: binds `deckNumber` to the selected tab.
    func toggleDeckRouting(_ deckNumber: Int) {
        guard selectedTab.livePage == nil, let deck = PlaylistViewModel.shared.activeDecks[deckNumber] else { return }
        let targetTab = selectedTab
        askForPage()

        if deck.browserInputActive && deck.browserInputTabID == targetTab.id {
            deck.disconnectBrowserInput()
        } else {
            captureService.registerTab(targetTab.id, title: targetTab.title)
            if deck.connectBrowserInput(tab: targetTab) {
                targetTab.requestMirrorRefresh()
            }
        }
    }

    func disconnectDecks(boundTo tabID: UUID) {
        for deck in PlaylistViewModel.shared.activeDecks.values
        where deck.browserInputActive && deck.browserInputTabID == tabID {
            deck.disconnectBrowserInput()
        }
    }

    func disconnectAllDecks() {
        for deck in PlaylistViewModel.shared.activeDecks.values where deck.browserInputActive {
            deck.disconnectBrowserInput()
        }
    }

    // MARK: - Observers

    private func observeSelectedTab() {
        selectedTabObserver = selectedTab.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    private func observeDecks() {
        PlaylistViewModel.shared.$activeDecks
            .sink { [weak self] decks in
                self?.syncDeckObservers(decks: decks)
            }
            .store(in: &cancellables)
        syncDeckObservers(decks: PlaylistViewModel.shared.activeDecks)
    }

    private func observeWaveformCacheClear() {
        NotificationCenter.default.publisher(
            for: WebBrowserWaveformService.cacheDidClearNotification,
            object: waveformService
        )
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.resetAllTabWaveforms()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.resetAllTabWaveforms()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func resetAllTabWaveforms() {
        for tab in tabs {
            tab.analysis.resetWaveformState()
            tab.discardSavedCueState()
        }
    }

    private func syncDeckObservers(decks: [Int: PlayerViewModel]) {
        availableDeckNumbers = decks.keys.sorted()

        for number in deckBrowserObservers.keys where decks[number] == nil {
            deckBrowserObservers.removeValue(forKey: number)
        }

        for (number, deck) in decks where deckBrowserObservers[number] == nil {
            deckBrowserObservers[number] = Publishers.CombineLatest(
                deck.$browserInputActive,
                deck.$browserInputTabID
            )
            .sink { [weak self] isActive, tabID in
                guard let self else { return }
                var updated = self.deckTabAssignments
                if isActive, let tabID {
                    updated[number] = tabID
                } else {
                    updated.removeValue(forKey: number)
                }
                if self.deckTabAssignments != updated {
                    self.deckTabAssignments = updated
                    self.refreshAllTabWaveformAnalyses()
                }
            }
        }
        refreshDeckAssignments(from: decks)
    }

    private func refreshDeckAssignments(from decks: [Int: PlayerViewModel]? = nil) {
        let active = decks ?? PlaylistViewModel.shared.activeDecks
        var assignments: [Int: UUID] = [:]
        for (number, deck) in active where deck.browserInputActive {
            if let tabID = deck.browserInputTabID {
                assignments[number] = tabID
            }
        }
        if deckTabAssignments != assignments {
            deckTabAssignments = assignments
            refreshAllTabWaveformAnalyses()
        }
    }

    func handleObservedManifest(
        body: Data,
        urlString: String,
        mimeType: String,
        headers: [String: String],
        for tabID: UUID
    ) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              let url = URL(string: urlString),
              !body.isEmpty else {
            return
        }
        let manifest = WebBrowserObservedManifest(
            url: url,
            mimeType: mimeType,
            body: body,
            headers: headers,
            observedAt: Date()
        )
        guard manifest.kind != nil else { return }
        tab.analysis.recordObservedManifest(manifest)
        refreshWaveformAnalysis(for: tab)
    }

    /// A Bilibili `playurl` API response CEF captured in this tab (SPA navigation, bangumi, and the
    /// player's preload of the next video, which is kept for when the tab gets there).
    func handleObservedBilibiliPlayInfo(body: Data, urlString: String, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              let url = URL(string: urlString),
              BilibiliPlayInfoParser.isPlayURLAPI(url) else {
            return
        }
        recordBilibiliPlayInfo(body: body, sourceURL: url, for: tab)
    }

    /// The tracker posts the page's server-rendered `window.__playinfo__` while the address is still
    /// the URL the document loaded with (SPA navigation leaves it describing the previous video).
    private func handleBilibiliPlayInfoMessage(_ dict: [String: Any], for tab: WebBrowserTab) {
        guard let pageURLString = dict["pageURL"] as? String,
              let pageURL = URL(string: pageURLString),
              let json = dict["json"] as? String else {
            return
        }
        recordBilibiliPlayInfo(body: Data(json.utf8), sourceURL: pageURL, for: tab)
    }

    private func recordBilibiliPlayInfo(body: Data, sourceURL: URL, for tab: WebBrowserTab) {
        guard let pageURL = tab.currentURL,
              BilibiliPlayInfoParser.isBilibiliHost(pageURL.host) else {
            return
        }
        let playInfo = WebBrowserObservedPlayInfo(
            sourceURL: sourceURL,
            pageURL: pageURL,
            body: body,
            observedAt: Date()
        )
        // Page state describes only the page it was read on; an API response may be a preload.
        if !BilibiliPlayInfoParser.isPlayURLAPI(sourceURL), playInfo.match(for: pageURL) == nil { return }
        guard BilibiliPlayInfoParser.parse(data: body) != nil else { return }
        tab.analysis.recordObservedPlayInfo(playInfo)
        refreshWaveformAnalysis(for: tab)
    }

    private func refreshWaveformAnalysis(for tab: WebBrowserTab) {
        tab.analysis.updateWaveformAnalysis(
            isRoutedToDeck: routedTabIDs.contains(tab.id),
            service: waveformService
        )
    }

    private func refreshAllTabWaveformAnalyses() {
        let routed = routedTabIDs
        for tab in tabs {
            tab.analysis.updateWaveformAnalysis(
                isRoutedToDeck: routed.contains(tab.id),
                service: waveformService
            )
        }
    }
}
