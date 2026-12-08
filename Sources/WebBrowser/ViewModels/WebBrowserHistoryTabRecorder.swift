import Foundation

extension WebBrowserHistoryTransition {
    /// How a committed document load began, from the `transition_type` CEF passes to `OnLoadStart`
    /// (`cef_transition_type_t`: one source value in the low byte plus qualifier flags).
    ///
    /// Read in this order:
    /// 1. `TT_FORWARD_BACK_FLAG`: CEF ORs it onto the type of the load being returned to, so the
    ///    source alone would call a Back a link or typed visit.
    /// 2. The `TT_RELOAD` source.
    /// 3. `TT_CLIENT_REDIRECT_FLAG` (script or meta refresh): the page that redirected already has its
    ///    own visit. A server redirect alone keeps the source's type: CEF reports only the end of a
    ///    server redirect chain, so that visit is the only one the user's navigation gets (a typed
    ///    `http://` address upgraded to https, a short link), and it should count.
    /// 4. The source: `TT_EXPLICIT`, `TT_AUTO_BOOKMARK`, `TT_GENERATED`, `TT_AUTO_TOPLEVEL` and the
    ///    keyword types are typed; `TT_LINK`, `TT_FORM_SUBMIT` and anything else are links. CEF's
    ///    `CefFrame::LoadURL` and `CreateBrowser` both load with `TT_EXPLICIT | TT_DIRECT_LOAD_FLAG`
    ///    (`CefFrameHostImpl::kPageTransitionExplicit`), so the address bar, bookmarks and new tabs
    ///    arrive as typed without help from the app.
    init(cefTransitionType value: UInt32) {
        if value & VJDeckCEFTransitionForwardBackFlag != 0 {
            self = .backForward
            return
        }
        let source = value & VJDeckCEFTransitionSourceMask
        if source == VJDeckCEFTransitionReload {
            self = .reload
            return
        }
        if value & VJDeckCEFTransitionClientRedirectFlag != 0 {
            self = .redirect
            return
        }
        switch source {
        case VJDeckCEFTransitionExplicit, VJDeckCEFTransitionAutoBookmark, VJDeckCEFTransitionGenerated,
             VJDeckCEFTransitionAutoToplevel, VJDeckCEFTransitionKeyword, VJDeckCEFTransitionKeywordGenerated:
            self = .typed
        default:
            self = .link
        }
    }
}

/// Turns one tab's navigation events into history visits (issue #65).
///
/// **Event order.** For a committed main-frame document CEF calls `OnLoadStart` and then
/// `OnAddressChange` from the same `DidFinishNavigation` (CEF branch 7871,
/// `libcef/browser/browser_contents_delegate.cc`). A same-document change (fragment, `pushState`,
/// `replaceState`) gets only `OnAddressChange`, and a load that fails before commit gets only
/// `OnLoadError` (cef_load_handler.h: `OnLoadStart` "will not be called for same page navigations
/// (fragments, history state, etc.) or for navigations that fail or are canceled before commit").
/// The bridge pairs the two calls on the CEF thread and hands the load's transition over with the
/// address (`cefTab:didUpdateURL:documentLoad:transitionType:`), so a visit is recorded once, with
/// its transition, without relying on the order the main-actor tasks run in. An address change
/// without a load is a `.spa` visit. `OnLoadingStateChange(false)` comes after every
/// `OnLoadError`/`OnLoadEnd` of a load (cef_load_handler.h), which bounds a load below.
///
/// **Failed loads.** A load that fails before commit never reaches `OnAddressChange`, so it is never
/// recorded. One that fails after commit (`DidFailLoad`: `OnLoadError` after the address change)
/// already has a visit; it is removed when the failed address is the page that load recorded and the
/// load has not ended. `ERR_ABORTED` (Stop, or another navigation taking over) never reaches Swift:
/// the page was shown, so its visit stays.
///
/// **Restored tabs.** Reopening a remembered address (session restore, the window's first tab) is
/// not a visit, as in other browsers. The restored document's load, and the address tidying and
/// client redirects that happen while it is still loading, are skipped; the first link, typed
/// address or new page after that is recorded.
@MainActor
final class WebBrowserHistoryTabRecorder {
    enum Opening {
        /// Opened by the user (address bar, bookmark, new or duplicated tab): its first page is a
        /// visit like any other.
        case user
        /// Opened by a page (a link or `window.open` with a user gesture). CEF reports the first load
        /// as typed (`CreateBrowser`), so it is recorded as a link.
        case page
        /// Reopens an address VJDeck remembered, or a duplicated tab's page; its first page is not
        /// a visit.
        case restore
    }

    private enum RestorePhase {
        case none
        /// The restored address has not committed yet. `loadStarted` once its load began.
        case pending(loadStarted: Bool)
        /// The restored document committed at `since` and is still loading.
        case settling(since: Date)
    }

    private struct Visit {
        let id: Int64
        /// `WebBrowserBookmark.matchKey` of the recorded address.
        let key: String
        let fromVisitID: Int64?
    }

    /// How long after the restored document commits its own address changes count as tidying
    /// (a site rewriting the restored address), not as pages the user opened.
    static let restoreTidyingWindow: TimeInterval = 2

    private let recording: any WebBrowserHistoryRecording
    private let now: () -> Date
    private var restorePhase: RestorePhase
    /// Replaces the typed transition of the tab's first document load (`Opening.page`).
    private var firstLoadTransition: WebBrowserHistoryTransition?

    /// The address the tab shows, recorded or not, and its match key.
    private var shownURL: URL?
    private var shownKey: String?
    /// The tab's latest visit, the `fromVisitID` of the next one.
    private var lastVisitID: Int64?
    /// The visit of the page the tab shows, which takes its title. Nil when that page has no visit.
    private var shownVisit: Visit?
    private var lastTitle: String?
    /// The title the tab shows now, whether or not its page has a visit. A `.spa` visit starts
    /// with it, since a single-page site that keeps its title sends no title change.
    private var tabTitle: String?
    /// The visit the current document load recorded, until the load ends.
    private var loadVisit: Visit?

    init(recording: any WebBrowserHistoryRecording, opening: Opening = .user, now: @escaping () -> Date = Date.init) {
        self.recording = recording
        self.now = now
        restorePhase = opening == .restore ? .pending(loadStarted: false) : .none
        firstLoadTransition = opening == .page ? .link : nil
    }

    /// The main frame's address changed. `documentLoad` is the transition of the document load that
    /// committed it, or nil when the page changed its own address. `historyMove` marks a change
    /// without a load that is a Back or Forward between a single-page site's own entries.
    func addressChanged(to url: URL, documentLoad: WebBrowserHistoryTransition?, historyMove: Bool = false) {
        let key = WebBrowserBookmark.matchKey(for: url)
        let previousURL = shownURL
        let previousKey = shownKey
        shownURL = url
        shownKey = key

        var transition: WebBrowserHistoryTransition
        if let documentLoad {
            transition = documentLoad
            if let override = firstLoadTransition {
                firstLoadTransition = nil
                if transition == .typed { transition = override }
            }
        } else {
            // A fragment, a trailing slash or a dropped tracking parameter is the same page.
            if let previousURL, key == previousKey
                || VJDeckMediaPageIdentity.isSameMediaPage(previousURL.absoluteString, newURL: url.absoluteString) {
                return
            }
            transition = historyMove ? .backForward : .spa
        }

        switch restorePhase {
        case .none:
            break
        case .pending:
            if documentLoad != nil { restorePhase = .settling(since: now()) }
            shownVisit = nil
            return
        case .settling(let since):
            // The restored document's client redirects, and the address rewrites a site makes
            // right after the restored page commits, are not visits. A page can stay loading for a
            // long time, so a later address change is a page the user opened (a video clicked
            // before the restored page finished loading) and is recorded.
            let isRedirect = documentLoad != nil && transition == .redirect
            let isTidying = documentLoad == nil && now().timeIntervalSince(since) < Self.restoreTidyingWindow
            if isRedirect || isTidying {
                shownVisit = nil
                return
            }
            restorePhase = .none
        }

        // A redirect back to the page already shown (a meta refresh) is not another visit.
        if transition == .redirect, key == previousKey, shownVisit != nil { return }

        guard WebBrowserHistory.isRecordable(url),
              let id = recording.recordVisit(WebBrowserHistoryVisit(
                url: WebBrowserHistory.urlWithoutFragment(url),
                title: documentLoad == nil ? tabTitle : nil,
                transition: transition,
                fromVisitID: lastVisitID
              )) else {
            shownVisit = nil
            loadVisit = nil
            return
        }
        let visit = Visit(id: id, key: key, fromVisitID: lastVisitID)
        lastVisitID = id
        shownVisit = visit
        lastTitle = nil
        loadVisit = documentLoad != nil ? visit : nil
    }

    /// The page's title changed; it names the page the tab's current visit belongs to.
    func titleChanged(_ title: String) {
        guard let url = shownURL else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Chromium reports the address as the title of a page without one.
        guard !trimmed.isEmpty, !WebBrowserViewModel.isPlaceholderTitle(trimmed, for: url) else { return }
        tabTitle = trimmed
        guard let visit = shownVisit, trimmed != lastTitle else { return }
        lastTitle = trimmed
        recording.updateTitle(trimmed, forVisit: visit.id)
    }

    /// A main-frame load failed (CEF leaves out `ERR_ABORTED`).
    func loadFailed(url: URL?) {
        guard let url, let visit = loadVisit, WebBrowserBookmark.matchKey(for: url) == visit.key else { return }
        recording.removeVisit(visit.id)
        loadVisit = nil
        if lastVisitID == visit.id { lastVisitID = visit.fromVisitID }
        if shownVisit?.id == visit.id { shownVisit = nil }
    }

    func loadingStateChanged(isLoading: Bool) {
        if isLoading {
            if case .pending(loadStarted: false) = restorePhase { restorePhase = .pending(loadStarted: true) }
            return
        }
        loadVisit = nil
        switch restorePhase {
        case .pending(loadStarted: true), .settling: restorePhase = .none
        case .pending(loadStarted: false), .none: break
        }
    }

    /// The app loads an address in this tab (address bar, bookmark), so the next page is the
    /// user's own even when the tab was restored and has not loaded yet.
    func userStartedNavigation() {
        restorePhase = .none
        firstLoadTransition = nil
    }
}
