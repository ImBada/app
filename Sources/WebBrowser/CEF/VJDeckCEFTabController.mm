#import "VJDeckCEFInMemoryFetch.h"
#import "VJDeckCEFMirrorClient.h"
#import "VJDeckCEFTransitionType.h"
#import "VJDeckMediaPageIdentity.h"

using namespace vjdeck::cef;

static_assert(VJDeckCEFTransitionSourceMask == TT_SOURCE_MASK);
static_assert(VJDeckCEFTransitionLink == TT_LINK);
static_assert(VJDeckCEFTransitionExplicit == TT_EXPLICIT);
static_assert(VJDeckCEFTransitionAutoBookmark == TT_AUTO_BOOKMARK);
static_assert(VJDeckCEFTransitionGenerated == TT_GENERATED);
static_assert(VJDeckCEFTransitionAutoToplevel == TT_AUTO_TOPLEVEL);
static_assert(VJDeckCEFTransitionFormSubmit == TT_FORM_SUBMIT);
static_assert(VJDeckCEFTransitionReload == TT_RELOAD);
static_assert(VJDeckCEFTransitionKeyword == TT_KEYWORD);
static_assert(VJDeckCEFTransitionKeywordGenerated == TT_KEYWORD_GENERATED);
static_assert(VJDeckCEFTransitionForwardBackFlag == TT_FORWARD_BACK_FLAG);
static_assert(VJDeckCEFTransitionDirectLoadFlag == TT_DIRECT_LOAD_FLAG);
static_assert(VJDeckCEFTransitionClientRedirectFlag == TT_CLIENT_REDIRECT_FLAG);
static_assert(VJDeckCEFTransitionServerRedirectFlag == static_cast<uint32_t>(TT_SERVER_REDIRECT_FLAG));

namespace {

/// Reads the current navigation entry's index and transition (CefBrowserHost::GetNavigationEntries
/// with `current_only`, which visits synchronously on the UI thread).
class CurrentEntryVisitor : public CefNavigationEntryVisitor {
public:
    bool Visit(CefRefPtr<CefNavigationEntry> entry, bool current, int entryIndex, int total) override {
        if (!current) return true;
        index = entryIndex;
        transition = static_cast<uint32_t>(entry->GetTransitionType());
        url = entry->GetURL().ToString();
        return false;
    }
    int index = -1;
    uint32_t transition = 0;
    std::string url;

private:
    IMPLEMENT_REFCOUNTING(CurrentEntryVisitor);
};

class VJDeckTabClient;
static std::mutex g_clientsMutex;
static std::set<CefRefPtr<VJDeckTabClient>> g_activeTabClients;

// MARK: - Main Visible Tab Client (Native Alloy NSView)

class VJDeckTabClient : public CefClient,
                        public CefLifeSpanHandler,
                        public CefLoadHandler,
                        public CefDisplayHandler,
                        public CefKeyboardHandler,
                        public CefRequestHandler {
public:
    VJDeckTabClient(NSUUID *tabID,
                    NSString *trackerScript,
                    __weak id<VJDeckCEFTabDelegate> delegate,
                    CefRefPtr<VJDeckMirrorClient> mirrorClient,
                    CefRefPtr<VJDeckMirrorClient> previewAtlasClient,
                    __weak NSView *containerView)
        : tab_id_(tabID),
          tracker_script_(trackerScript ? [trackerScript UTF8String] : ""),
          delegate_(delegate),
          mirror_client_(mirrorClient),
          preview_atlas_client_(previewAtlasClient),
          container_view_(containerView) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

    /// CefBrowserHost::CreateBrowser only posts the creation, and CEF keeps the parent NSView as a
    /// raw pointer. Holding it here (CEF holds this client until creation runs) keeps a tab closed in
    /// that gap from freeing the view CEF is about to add the browser to. Main thread only.
    void HoldParentUntilCreated(NSView *parentView) {
        creation_parent_ = parentView;
    }

    CefRefPtr<CefBrowser> GetBrowser() {
        std::lock_guard<std::mutex> lock(mutex_);
        return browser_;
    }

    /// Loads `url` now, or right after Chromium finishes creating the browser: between
    /// CreateBrowser and OnAfterCreated there is no browser to navigate yet.
    void LoadURLWhenReady(const std::string &url) {
        CefRefPtr<CefBrowser> b;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            b = browser_;
            if (!b) pending_load_url_ = url;
        }
        if (b && b->GetMainFrame()) {
            b->GetMainFrame()->LoadURL(url);
        }
    }

    void SetPendingMuted(bool muted) {
        CefRefPtr<CefBrowser> b;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            pending_muted_ = muted;
            b = browser_;
        }
        if (b && b->GetHost()) {
            b->GetHost()->SetAudioMuted(muted);
        }
    }

    void SetPreviewAtlasAllowed(bool allowed) {
        preview_atlas_allowed_.store(allowed);
        if (!allowed && preview_atlas_client_) {
            preview_atlas_client_->CloseMirror();
        }
    }

    void CloseAll() {
        is_closing_.store(true);
        preview_atlas_allowed_.store(false);
        if (mirror_client_) {
            mirror_client_->Shutdown();
        }
        if (preview_atlas_client_) {
            preview_atlas_client_->Shutdown();
        }
        CefRefPtr<CefBrowser> b;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            b = browser_;
            browser_ = nullptr;
        }
        if (b) {
            CloseWindowedBrowser(b);
        }
    }

    // CefLifeSpanHandler
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_add(1);
        WakeMessagePumpHeartbeat();
        NSView *parentView = creation_parent_;
        creation_parent_ = nil;
        if (is_closing_.load()) {
            // The tab was closed while Chromium was still creating this browser, so CloseAll() had
            // nothing to close yet. OnBeforeClose still balances the live count. CEF is mid-creation
            // here and keeps using the browser after this returns, while tearing down its view
            // destroys it synchronously, so close from a later task. The task also carries the last
            // reference to the parent view: freeing it here would tear the browser view down now.
            std::function<void()> closeLater = [browser, parentView]() {
                CloseWindowedBrowser(browser);
                (void)parentView;
            };
            if (!CefPostTask(TID_UI, new VJDeckClosureTask(closeLater))) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    closeLater();
                });
            }
            return;
        }
        {
            std::lock_guard<std::mutex> lock(g_clientsMutex);
            g_activeTabClients.insert(this);
        }
        bool muted = false;
        std::string pendingURL;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            browser_ = browser;
            muted = pending_muted_;
            pendingURL.swap(pending_load_url_);
        }
        if (muted && browser->GetHost()) {
            browser->GetHost()->SetAudioMuted(true);
        }
        if (!pendingURL.empty() && browser->GetMainFrame()) {
            browser->GetMainFrame()->LoadURL(pendingURL);
        }
        __weak NSView *weakContainer = container_view_;
        CefWindowHandle handle = browser->GetHost() ? browser->GetHost()->GetWindowHandle() : nullptr;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSView *container = weakContainer;
            if (!container) return;
            NSView *browserView = (__bridge NSView *)handle;
            if (browserView && browserView.superview == container) {
                browserView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
                browserView.frame = container.bounds;
            }
            for (NSView *sub in container.subviews) {
                sub.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
                sub.frame = container.bounds;
            }
        });
    }

    /// This browser is windowed: CEF hosts it in its own NSView inside the tab's container. Returning
    /// false (the default) makes CEF send -performClose: to that view's NSWindow, which is the whole
    /// Web Browser window. When the page has no beforeunload/unload handlers (the tracker script adds
    /// one, so this means a page it has not reached yet: a tab still loading, an error page) CEF
    /// calls DoClose synchronously inside CloseBrowser(), while the tab is still in the window, and
    /// the window closed with the tab. A page calling window.close() reaches here too. Returning true
    /// keeps the window open; tearing down the browser's NSView (CloseWindowedBrowser) is what
    /// completes the close.
    bool DoClose(CefRefPtr<CefBrowser> browser) override {
        return true;
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_sub(1);
        if (mirror_client_) {
            mirror_client_->CloseMirror();
        }
        if (preview_atlas_client_) {
            preview_atlas_client_->CloseMirror();
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (browser_.get() == browser.get()) {
                browser_ = nullptr;
            }
        }
        {
            std::lock_guard<std::mutex> lock(g_clientsMutex);
            g_activeTabClients.erase(this);
        }
    }

    bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       int popup_id,
                       const CefString &target_url,
                       const CefString &target_frame_name,
                       CefLifeSpanHandler::WindowOpenDisposition target_disposition,
                       bool user_gesture,
                       const CefPopupFeatures &popupFeatures,
                       CefWindowInfo &windowInfo,
                       CefRefPtr<CefClient> &client,
                       CefBrowserSettings &settings,
                       CefRefPtr<CefDictionaryValue> &extra_info,
                       bool *no_javascript_access) override {
        // The tracker runs in the main frame and opens the mirror on about:blank. Any other frame
        // (an ad iframe, say) using the name gets ordinary popup handling, so it cannot take over
        // the shared-texture mirror that feeds the Decks.
        const std::string popupURL = target_url.ToString();
        const std::string targetName = target_frame_name.ToString();
        const bool isMainBlank = frame && frame->IsMain()
            && (popupURL.empty() || popupURL == "about:blank");
        if (targetName == "__vjdeck_mirror" && isMainBlank && !is_closing_.load()) {
            windowInfo.SetAsWindowless(nullptr);
            windowInfo.shared_texture_enabled = true;
            // Above the 60 fps a page video plays at: Chromium's capture sampler rounds a
            // 60 fps animation up to every other frame when the cap equals its rate. Canvas
            // sources are still copied at most 60 times a second (tracker Output.js).
            settings.windowless_frame_rate = 120;
            client = mirror_client_;
            *no_javascript_access = false;
            return false;
        }
        if (targetName == "__vjdeck_preview_atlas" && isMainBlank && preview_atlas_allowed_.load() && !is_closing_.load()) {
            windowInfo.SetAsWindowless(nullptr);
            windowInfo.shared_texture_enabled = true;
            settings.windowless_frame_rate = 30;
            client = preview_atlas_client_;
            *no_javascript_access = false;
            return false;
        }

        // Popup blocking is disabled globally so the tracker's script-opened mirror works; page popups are
        // filtered here instead, and only user-initiated ones (link clicks, buttons) become tabs.
        if (!user_gesture) return true;

        std::string urlStr = target_url.ToString();
        if (!urlStr.empty() && urlStr != "about:blank") {
            NSString *nsURL = [NSString stringWithUTF8String:urlStr.c_str()];
            __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
            NSUUID *tid = tab_id_;
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakDel cefTab:tid didRequestOpenPopupURL:nsURL];
            });
        }
        return true;
    }

    // CefLoadHandler
    void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                              bool isLoading,
                              bool canGoBack,
                              bool canGoForward) override {
        // A load start always reaches OnAddressChange first (both run in one DidFinishNavigation),
        // so one left over here never belongs to a later address change.
        if (!isLoading) has_pending_load_start_ = false;
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid
           didUpdateLoading:isLoading
                  canGoBack:canGoBack
               canGoForward:canGoForward];
        });
    }

    void OnLoadStart(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     TransitionType transition_type) override {
        if (!frame->IsMain()) return;
        // Handed to Swift with the address change that follows (see OnAddressChange).
        has_pending_load_start_ = true;
        failed_load_after_commit_.reset();
        pending_load_transition_ = static_cast<uint32_t>(transition_type);
        nav_generation_->fetch_add(1, std::memory_order_acq_rel);
        preview_atlas_allowed_.store(false);
        if (mirror_client_) {
            mirror_client_->CloseMirror();
        }
        if (preview_atlas_client_) {
            preview_atlas_client_->CloseMirror();
        }
        {
            std::lock_guard<std::mutex> lock(cors_mutex_);
            cors_media_urls_.clear();
            cors_generation_++;
        }
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTabDidStartNavigation:tid];
        });
    }

    void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   int httpStatusCode) override {
        if (!frame->IsMain()) return;
        // DidFailLoad, the committed document's own load failing, calls OnLoadError and then this
        // in one go, passing the error code as the status; a navigation that fails before commit
        // calls OnLoadError alone (browser_contents_delegate.cc). The error's message is still
        // queued, so it learns which one it was before Swift reads it. The error page's own
        // OnLoadEnd carries an HTTP status (0 or above), never the error code.
        if (auto afterCommit = failed_load_after_commit_.lock()) {
            if (httpStatusCode < 0 && httpStatusCode == failed_load_error_code_) *afterCommit = true;
        }
        failed_load_after_commit_.reset();
        if (!tracker_script_.empty()) {
            frame->ExecuteJavaScript(tracker_script_, frame->GetURL(), 0);
        }
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTabDidFinishNavigation:tid];
        });
    }

    void OnLoadError(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     ErrorCode errorCode,
                     const CefString &errorText,
                     const CefString &failedUrl) override {
        if (!frame->IsMain()) return;
        if (errorCode == ERR_ABORTED) return;
        // Only a committed document's failure takes back its visit; OnLoadEnd marks that case
        // (see there) before this message is read.
        auto afterCommit = std::make_shared<bool>(false);
        failed_load_after_commit_ = afterCommit;
        failed_load_error_code_ = static_cast<int>(errorCode);
        std::string errStr = errorText.ToString();
        NSString *nsErr = [NSString stringWithUTF8String:errStr.c_str()];
        NSString *nsFailedURL = [NSString stringWithUTF8String:failedUrl.ToString().c_str()] ?: @"";
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didFailNavigationWithError:nsErr failedURL:nsFailedURL afterCommit:*afterCommit ? YES : NO];
        });
    }

    // CefDisplayHandler
    void OnAddressChange(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefFrame> frame,
                         const CefString &url) override {
        if (!frame->IsMain()) return;
        std::string u = url.ToString();
        const std::string nonFragment = StripURLFragment(u);
        // Tracking-parameter cleanup (Niconico's replaceState after its player fetched the new
        // video's manifests) keeps the generation, so a manifest response in flight survives it.
        if (!last_non_fragment_url_.empty() && nonFragment != last_non_fragment_url_ &&
            ![VJDeckMediaPageIdentity isSameMediaPage:[NSString stringWithUTF8String:last_non_fragment_url_.c_str()] ?: @""
                                                newURL:[NSString stringWithUTF8String:nonFragment.c_str()] ?: @""]) {
            nav_generation_->fetch_add(1, std::memory_order_acq_rel);
        }
        last_non_fragment_url_ = nonFragment;
        // CEF calls OnLoadStart and then OnAddressChange from the same DidFinishNavigation for a
        // committed main-frame document, and only OnAddressChange for a same-document change
        // (fragment, pushState, replaceState). Sending the load's transition with the address here
        // keeps the pair together across the asynchronous hop to Swift.
        // A same-document change has no load transition; the committed entry's tells a Back or
        // Forward between pushState entries (Chromium ORs TT_FORWARD_BACK_FLAG onto an entry it
        // returns to) apart from a new pushState.
        const BOOL documentLoad = has_pending_load_start_;
        uint32_t transition = pending_load_transition_;
        has_pending_load_start_ = false;
        CefRefPtr<CurrentEntryVisitor> current = new CurrentEntryVisitor();
        browser->GetHost()->GetNavigationEntries(current, true);  // runs the visitor now (UI thread)
        // CEF's "current" entry is Chromium's pending one while a Back or Forward is still loading,
        // and a replaceState then keeps that pending entry (navigation_controller_impl.cc). Only an
        // entry holding this very address describes this change.
        const bool entryIsThisAddress = current->url == u;
        if (!documentLoad) {
            transition = entryIsThisAddress
                ? VJDeckCEFSameDocumentTransition(current->transition, current->index, last_entry_index_)
                : VJDeckCEFTransitionLink;
        }
        if (documentLoad || entryIsThisAddress) last_entry_index_ = current->index;
        NSString *nsURL = [NSString stringWithUTF8String:u.c_str()];
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didUpdateURL:nsURL documentLoad:documentLoad transitionType:transition];
        });
    }

    void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) override {
        std::string t = title.ToString();
        NSString *nsTitle = [NSString stringWithUTF8String:t.c_str()];
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didUpdateTitle:nsTitle];
        });
    }

    void OnFaviconURLChange(CefRefPtr<CefBrowser> browser, const std::vector<CefString> &icon_urls) override {
        NSMutableArray<NSString *> *urls = [NSMutableArray arrayWithCapacity:icon_urls.size()];
        for (const auto &iconURL : icon_urls) {
            std::string value = iconURL.ToString();
            NSString *string = value.empty() ? nil : [NSString stringWithUTF8String:value.c_str()];
            if (string) [urls addObject:string];
        }
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didUpdateFaviconURLs:urls];
        });
    }

    // CefKeyboardHandler
    // A focused Chromium view claims every key equivalent, so SwiftUI `.keyboardShortcut` buttons
    // never see ⌘T/⌘W/⌘D…. Keys the page leaves unhandled come back here before CEF offers them to
    // the main menu; window shortcuts are handed to the delegate and kept from the menu (⌘W would
    // otherwise close the whole window).
    bool OnKeyEvent(CefRefPtr<CefBrowser> browser,
                    const CefKeyEvent &event,
                    CefEventHandle os_event) override {
        NSEvent *nsEvent = (__bridge NSEvent *)os_event;
        if (!nsEvent || nsEvent.type != NSEventTypeKeyDown ||
            !(nsEvent.modifierFlags & NSEventModifierFlagCommand)) {
            return false;
        }
        id<VJDeckCEFTabDelegate> del = delegate_;
        if (!del) return false;
        // One key press can arrive as RAWKEYDOWN plus CHAR with the same NSEvent; perform it once.
        bool isPress = event.type == KEYEVENT_RAWKEYDOWN || event.type == KEYEVENT_KEYDOWN;
        bool perform = isPress && nsEvent != last_key_equivalent_;
        if (perform) last_key_equivalent_ = nsEvent;
        return [del cefTab:tab_id_ handleKeyEquivalent:nsEvent perform:perform];
    }

    void OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) override {
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didUpdateProgress:progress];
        });
    }

    bool OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                          cef_log_severity_t level,
                          const CefString &message,
                          const CefString &source,
                          int line) override {
        static const std::string kPrefix = "__VJDECK_MSG__:";
        static const std::string kCORSPrefix = "__VJDECK_CORS__:";
        static const std::string kCORSRevokePrefix = "__VJDECK_CORS_REVOKE__:";
        std::string raw = message.ToString();
        if (raw.rfind(kCORSPrefix, 0) == 0) {
            AllowCORSMediaURL(browser, raw.substr(kCORSPrefix.size()));
            return true;
        }
        if (raw.rfind(kCORSRevokePrefix, 0) == 0) {
            RevokeCORSMediaURL(browser, raw.substr(kCORSRevokePrefix.size()));
            return true;
        }
        if (raw.rfind(kPrefix, 0) != 0) {
            return false;
        }
        std::string jsonStr = raw.substr(kPrefix.size());
        NSData *data = [NSData dataWithBytes:jsonStr.data() length:jsonStr.size()];
        if (!data) return true;
        NSError *err = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = (NSDictionary *)obj;
            __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
            NSUUID *tid = tab_id_;
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakDel cefTab:tid didReceiveTrackerPayload:dict];
            });
        }
        return true;
    }

    // CefRequestHandler (IO thread)
    CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(CefRefPtr<CefBrowser> browser,
                                                                   CefRefPtr<CefFrame> frame,
                                                                   CefRefPtr<CefRequest> request,
                                                                   bool is_navigation,
                                                                   bool is_download,
                                                                   const CefString &request_initiator,
                                                                   bool &disable_default_handling) override {
        if (is_navigation || is_download) return nullptr;
        const CefRequest::ResourceType resourceType = request->GetResourceType();
        if (resourceType == RT_MEDIA) {
            const std::string url = StripURLFragment(request->GetURL().ToString());
            std::lock_guard<std::mutex> lock(cors_mutex_);
            if (std::find(cors_media_urls_.begin(), cors_media_urls_.end(), url) != cors_media_urls_.end()) {
                return CreateCORSMediaRequestHandler();
            }
        }
        if (resourceType == RT_XHR || resourceType == RT_MEDIA ||
            resourceType == RT_SUB_RESOURCE || resourceType == RT_PREFETCH) {
            const uint64_t capturedGen = nav_generation_->load(std::memory_order_acquire);
            return CreateMediaObserverRequestHandler(tab_id_, delegate_, nav_generation_, capturedGen);
        }
        return nullptr;
    }

private:
    /// Closes a windowed tab browser. On macOS the browser's lifetime is tied to its CEF host NSView
    /// (the view CEF adds to the tab's container; only that superview owns it): removing the view
    /// deallocates it, and its dealloc calls WindowDestroyed, which force-closes the browser without
    /// consulting DoClose (runs unload handlers if the page has any, then OnBeforeClose). Calling
    /// CloseBrowser() afterwards would dispatch those handlers a second time, and before the removal
    /// it would only reach DoClose, which never destroys this browser. Runs on the main (CEF UI)
    /// thread, never from inside a CEF callback for the same browser.
    static void CloseWindowedBrowser(CefRefPtr<CefBrowser> browser) {
        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (!host) return;
        @autoreleasepool {
            NSView *browserView = (__bridge NSView *)host->GetWindowHandle();
            [browserView removeFromSuperview];
        }
    }

    // Entries are never evicted: an element already reloaded in CORS mode depends on its URL staying
    // proxied for every later Range request. Past the cap new upgrades are simply not offered.
    static constexpr size_t kMaxCORSMediaURLs = 256;

    /// The tracker found its <video> tainted: proxy that media URL with CORS headers (see
    /// VJDeckCORSMediaHandler), then tell the page it may reload the element in CORS mode. The reply
    /// goes out only after the URL is registered, so the reload's request is always matched. The
    /// host check resolves DNS, so it runs off the main thread.
    void AllowCORSMediaURL(CefRefPtr<CefBrowser> browser, const std::string &rawURL) {
        const std::string url = StripURLFragment(rawURL);
        NSString *nsURL = [NSString stringWithUTF8String:url.c_str()];
        if (!nsURL || !browser) return;
        uint64_t generation;
        {
            std::lock_guard<std::mutex> lock(cors_mutex_);
            generation = cors_generation_;
        }
        CefRefPtr<VJDeckTabClient> self(this);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (!IsProxyableMediaURL(nsURL)) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                {
                    std::lock_guard<std::mutex> lock(self->cors_mutex_);
                    // The page navigated meanwhile: the URL belongs to a document that is gone.
                    if (self->cors_generation_ != generation) return;
                    auto &urls = self->cors_media_urls_;
                    if (std::find(urls.begin(), urls.end(), url) == urls.end()) {
                        if (urls.size() >= kMaxCORSMediaURLs) return;
                        urls.push_back(url);
                    }
                }
                self->ReplyToTracker(browser, "__vjdeckCorsUpgradeReady", nsURL);
            });
        });
    }

    /// The CORS reload failed (e.g. the media needs cookies). Stop proxying the URL before the
    /// tracker puts the element back in no-cors mode, so that reload reaches the network as the page
    /// first made it, with cookies.
    void RevokeCORSMediaURL(CefRefPtr<CefBrowser> browser, const std::string &rawURL) {
        const std::string url = StripURLFragment(rawURL);
        NSString *nsURL = [NSString stringWithUTF8String:url.c_str()];
        if (!nsURL) return;
        {
            std::lock_guard<std::mutex> lock(cors_mutex_);
            cors_media_urls_.erase(std::remove(cors_media_urls_.begin(), cors_media_urls_.end(), url),
                                   cors_media_urls_.end());
        }
        ReplyToTracker(browser, "__vjdeckCorsRevoked", nsURL);
    }

    void ReplyToTracker(CefRefPtr<CefBrowser> browser, const char *function, NSString *url) {
        NSData *json = [NSJSONSerialization dataWithJSONObject:@[url] options:0 error:nil];
        if (!json) return;
        NSString *array = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
        NSString *script = [NSString stringWithFormat:@"window.%s && window.%s.apply(null, %@);",
                                                      function, function, array];
        CefRefPtr<CefFrame> frame = browser ? browser->GetMainFrame() : nullptr;
        if (frame) frame->ExecuteJavaScript([script UTF8String], frame->GetURL(), 0);
    }

    NSUUID *tab_id_;
    std::string tracker_script_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    CefRefPtr<VJDeckMirrorClient> mirror_client_;
    CefRefPtr<VJDeckMirrorClient> preview_atlas_client_;
    __weak NSView *container_view_;
    NSView *creation_parent_ = nil; // main thread only; see HoldParentUntilCreated
    std::mutex mutex_;
    CefRefPtr<CefBrowser> browser_;
    bool pending_muted_ = false;
    std::string pending_load_url_;
    std::atomic<bool> preview_atlas_allowed_{false};
    std::atomic<bool> is_closing_{false};
    __weak NSEvent *last_key_equivalent_ = nil; // main thread only (OnKeyEvent)
    std::mutex cors_mutex_;
    std::vector<std::string> cors_media_urls_; // fragment-free media URLs proxied with CORS headers
    uint64_t cors_generation_ = 0;             // bumped on each main-frame load
    std::shared_ptr<std::atomic<uint64_t>> nav_generation_{std::make_shared<std::atomic<uint64_t>>(0)};
    std::string last_non_fragment_url_;        // main thread only (OnAddressChange)
    bool has_pending_load_start_ = false;      // main thread only (OnLoadStart → OnAddressChange)
    uint32_t pending_load_transition_ = 0;     // main thread only (OnLoadStart → OnAddressChange)
    std::weak_ptr<bool> failed_load_after_commit_; // main thread only (OnLoadError → OnLoadEnd)
    int failed_load_error_code_ = 0;               // main thread only (OnLoadError → OnLoadEnd)
    int last_entry_index_ = -1;                // main thread only (OnAddressChange)

    IMPLEMENT_REFCOUNTING(VJDeckTabClient);
};

} // namespace

namespace vjdeck::cef {

void CloseAllTabClients() {
    std::vector<CefRefPtr<VJDeckTabClient>> clients;
    {
        std::lock_guard<std::mutex> lock(g_clientsMutex);
        clients.assign(g_activeTabClients.begin(), g_activeTabClients.end());
    }
    for (auto &client : clients) {
        client->CloseAll();
    }
    clients.clear();
}

void ForgetTabClients() {
    std::lock_guard<std::mutex> lock(g_clientsMutex);
    g_activeTabClients.clear();
}

} // namespace vjdeck::cef

// MARK: - Resizing NSView Container for Child Chromium NSView

@interface VJDeckCEFContainerView : NSView
@end

@implementation VJDeckCEFContainerView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.clipsToBounds = YES;
        self.autoresizesSubviews = YES;
        self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        self.wantsLayer = YES;
        self.layer.backgroundColor = NSColor.blackColor.CGColor;
    }
    return self;
}

- (BOOL)isOpaque {
    return YES;
}

- (void)didAddSubview:(NSView *)subview {
    [super didAddSubview:subview];
    subview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    subview.frame = self.bounds;
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    for (NSView *subview in self.subviews) {
        subview.frame = self.bounds;
    }
}

- (void)resizeSubviewsWithOldSize:(NSSize)oldSize {
    [super resizeSubviewsWithOldSize:oldSize];
    for (NSView *subview in self.subviews) {
        subview.frame = self.bounds;
    }
}

- (void)layout {
    [super layout];
    for (NSView *subview in self.subviews) {
        if (!NSEqualRects(subview.frame, self.bounds)) {
            subview.frame = self.bounds;
        }
    }
}

@end

// MARK: - VJDeckCEFTabController

/// Chromium's keyboard-focusable page view (RenderWidgetHostViewCocoa) inside a tab container.
static NSView *VJDeckFindWebContentView(NSView *root) {
    for (NSView *subview in root.subviews) {
        if ([NSStringFromClass([subview class]) containsString:@"RenderWidgetHostView"]) return subview;
        NSView *found = VJDeckFindWebContentView(subview);
        if (found) return found;
    }
    return nil;
}

@implementation VJDeckCEFTabController {
    NSUUID *_tabID;
    VJDeckCEFContainerView *_containerView;
    CefRefPtr<VJDeckMirrorClient> _mirrorClient;
    CefRefPtr<VJDeckMirrorClient> _previewAtlasClient;
    CefRefPtr<VJDeckTabClient> _tabClient;
    BOOL _browserCreationPending;
    std::string _pendingURL;
    std::mutex _fetchesMutex;
    std::unordered_map<std::string, CefRefPtr<VJDeckInMemoryFetchClient>> _activeFetches;
}

- (NSUUID *)tabID {
    return _tabID;
}

- (NSView *)containerView {
    return _containerView;
}

- (instancetype)initWithTabID:(NSUUID *)tabID
                   initialURL:(NSString *)initialURL
                trackerScript:(NSString *)trackerScript
                     delegate:(id<VJDeckCEFTabDelegate>)delegate {
    self = [super init];
    if (!self) return nil;

    _tabID = tabID;
    _containerView = [[VJDeckCEFContainerView alloc] initWithFrame:NSMakeRect(0, 0, 640, 360)];

    if (![VJDeckCEFRuntime ensureInitialized]) {
        return self;
    }

    _mirrorClient = new VJDeckMirrorClient(tabID, delegate, false);
    _previewAtlasClient = new VJDeckMirrorClient(tabID, delegate, true);
    _tabClient = new VJDeckTabClient(tabID, trackerScript, delegate, _mirrorClient, _previewAtlasClient, _containerView);
    _pendingURL = initialURL.length > 0 ? [initialURL UTF8String] : "https://www.youtube.com";
    _browserCreationPending = YES;

    __weak VJDeckCEFTabController *weakSelf = self;
    PerformWhenContextReady(^{
        [weakSelf createBrowserIfPending];
    });
    return self;
}

- (void)createBrowserIfPending {
    if (!_browserCreationPending || !_tabClient || g_cefShuttingDown.load()) return;
    _browserCreationPending = NO;
    WakeMessagePumpHeartbeat();

    CefWindowInfo windowInfo;
    NSRect bounds = _containerView.bounds;
    windowInfo.SetAsChild((__bridge CefWindowHandle)_containerView,
                          CefRect(0, 0, std::max(1, (int)bounds.size.width), std::max(1, (int)bounds.size.height)));
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

    CefBrowserSettings browserSettings;
    _tabClient->HoldParentUntilCreated(_containerView);
    if (!CefBrowserHost::CreateBrowser(windowInfo, _tabClient.get(), _pendingURL, browserSettings, nullptr, nullptr)) {
        _tabClient->HoldParentUntilCreated(nil);
    }
}

- (void)dealloc {
    [self close];
}

- (void)loadURLString:(NSString *)urlString {
    if (!_tabClient || urlString.length == 0) return;
    if (_browserCreationPending) {
        _pendingURL = [urlString UTF8String];
        return;
    }
    _tabClient->LoadURLWhenReady([urlString UTF8String]);
}

- (void)goBack {
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser && browser->CanGoBack()) browser->GoBack();
}

- (void)goForward {
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser && browser->CanGoForward()) browser->GoForward();
}

- (void)reload {
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser) browser->Reload();
}

- (void)stopLoading {
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser) browser->StopLoad();
}

- (void)evaluateJavaScript:(NSString *)script {
    if (!_tabClient || script.length == 0) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser && browser->GetMainFrame()) {
        CefRefPtr<CefFrame> frame = browser->GetMainFrame();
        frame->ExecuteJavaScript([script UTF8String], frame->GetURL(), 0);
    }
}

- (void)setAudioMuted:(BOOL)muted {
    if (!_tabClient) return;
    _tabClient->SetPendingMuted(muted ? true : false);
}

- (void)updateMirrorWidth:(NSInteger)width height:(NSInteger)height {
    if (!_mirrorClient) return;
    _mirrorClient->UpdateSize((int)width, (int)height);
}

- (void)updatePreviewAtlasWidth:(NSInteger)width height:(NSInteger)height {
    if (!_previewAtlasClient) return;
    _previewAtlasClient->UpdateSize((int)width, (int)height);
}

- (void)setPreviewAtlasAllowed:(BOOL)allowed {
    if (!_tabClient) return;
    _tabClient->SetPreviewAtlasAllowed(allowed ? true : false);
}

- (BOOL)pageHasKeyboardFocus {
    NSResponder *responder = _containerView.window.firstResponder;
    return [responder isKindOfClass:[NSView class]] && [(NSView *)responder isDescendantOf:_containerView];
}

- (void)focusPage {
    NSWindow *window = _containerView.window;
    if (!window) return;
    NSView *webView = VJDeckFindWebContentView(_containerView);
    if (webView && !webView.hiddenOrHasHiddenAncestor) {
        [window makeFirstResponder:webView];
        return;
    }
    if (!_tabClient) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser) browser->GetHost()->SetFocus(true);
}

- (nullable NSUUID *)fetchInMemoryURL:(NSString *)urlString
                        pageOriginURL:(nullable NSString *)pageOriginURL
                              headers:(nullable NSDictionary<NSString *, NSString *> *)headers
                             maxBytes:(NSUInteger)maxBytes
                       timeoutSeconds:(NSTimeInterval)timeoutSeconds
                           completion:(void (^)(NSData * _Nullable data,
                                              NSInteger statusCode,
                                              NSString * _Nullable mimeType,
                                              NSString * _Nullable finalURL,
                                              NSString * _Nullable contentRange,
                                              int64_t expectedTotalBytes))completion {
    if (!completion) return nil;
    NSURL *parsedURL = urlString.length > 0 ? [NSURL URLWithString:urlString] : nil;
    NSString *scheme = parsedURL.scheme.lowercaseString;
    if (!parsedURL || !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"]) ||
        maxBytes == 0 || !_tabClient || g_cefShuttingDown.load()) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completion(nil, 0, nil, nil, nil, -1);
        });
        return nil;
    }

    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    CefRefPtr<CefRequestContext> requestContext =
        (browser && browser->GetHost()) ? browser->GetHost()->GetRequestContext() : nullptr;

    NSUUID *token = [NSUUID UUID];
    std::string tokenKey = [token.UUIDString UTF8String];

    __weak VJDeckCEFTabController *weakSelf = self;
    CefRefPtr<VJDeckInMemoryFetchClient> client = new VJDeckInMemoryFetchClient(
        urlString,
        pageOriginURL,
        headers,
        static_cast<size_t>(maxBytes),
        timeoutSeconds,
        completion,
        [weakSelf, tokenKey]() {
            VJDeckCEFTabController *strongSelf = weakSelf;
            if (!strongSelf) return;
            std::lock_guard<std::mutex> lock(strongSelf->_fetchesMutex);
            strongSelf->_activeFetches.erase(tokenKey);
        }
    );

    {
        std::lock_guard<std::mutex> lock(_fetchesMutex);
        _activeFetches[tokenKey] = client;
    }

    if (!PostToCEFIOThread([client, requestContext]() {
            client->StartOnIO(requestContext);
        })) {
        client->Cancel();
        return nil;
    }
    return token;
}

- (void)cancelInMemoryFetch:(NSUUID *)token {
    if (!token) return;
    std::string tokenKey = [token.UUIDString UTF8String];
    CefRefPtr<VJDeckInMemoryFetchClient> client;
    {
        std::lock_guard<std::mutex> lock(_fetchesMutex);
        auto it = _activeFetches.find(tokenKey);
        if (it != _activeFetches.end()) {
            client = it->second;
            _activeFetches.erase(it);
        }
    }
    if (client) {
        client->Cancel();
    }
}

- (void)close {
    _browserCreationPending = NO;
    {
        std::vector<CefRefPtr<VJDeckInMemoryFetchClient>> pending;
        {
            std::lock_guard<std::mutex> lock(_fetchesMutex);
            pending.reserve(_activeFetches.size());
            for (auto &kv : _activeFetches) {
                pending.push_back(kv.second);
            }
            _activeFetches.clear();
        }
        for (auto &client : pending) {
            client->Cancel();
        }
    }
    if (_tabClient) {
        _tabClient->CloseAll();
        _tabClient = nullptr;
    }
    if (_mirrorClient) {
        _mirrorClient->Shutdown();
        _mirrorClient = nullptr;
    }
    if (_previewAtlasClient) {
        _previewAtlasClient->Shutdown();
        _previewAtlasClient = nullptr;
    }
}

@end
