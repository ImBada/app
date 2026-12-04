#import "VJDeckCEFBridge.h"
#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <objc/runtime.h>

#include <algorithm>
#include <atomic>
#include <cfloat>
#include <mutex>
#include <set>
#include <string>
#include <vector>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcomma"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_client.h"
#include "include/cef_display_handler.h"
#include "include/cef_keyboard_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_render_handler.h"
#include "include/wrapper/cef_library_loader.h"
#pragma clang diagnostic pop

// MARK: - CefAppProtocol conformance for SwiftUI's NSApplication

// VJDeck uses the SwiftUI `App` lifecycle, so `NSApp` is SwiftUI's private `AppKitApplication`
// and Info.plist's `NSPrincipalClass` is ignored. Chromium messages `NSApp` directly with
// `-isHandlingSendEvent` / `-setHandlingSendEvent:` (e.g. inside CefShutdown), so add
// CefAppProtocol to NSApp's runtime class before CefInitialize.

namespace {

static BOOL g_nsAppHandlingSendEvent = NO; // main thread only
static IMP g_originalSendEventIMP = nullptr;

static BOOL VJDeckIsHandlingSendEvent(id, SEL) {
    return g_nsAppHandlingSendEvent;
}

static void VJDeckSetHandlingSendEvent(id, SEL, BOOL handling) {
    g_nsAppHandlingSendEvent = handling;
}

static void VJDeckSendEvent(id self, SEL cmd, NSEvent *event) {
    CefScopedSendingEvent sendingEventScoper;
    reinterpret_cast<void (*)(id, SEL, NSEvent *)>(g_originalSendEventIMP)(self, cmd, event);
}

static const char *ProtocolMethodTypes(Protocol *protocol, SEL selector) {
    return protocol_getMethodDescription(protocol, selector, YES, YES).types;
}

static void InstallCefAppProtocolOnNSApp() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSApplication *app = [NSApplication sharedApplication];
        if ([app conformsToProtocol:@protocol(CefAppProtocol)]) return;
        Class cls = object_getClass(app);

        class_addMethod(cls, @selector(isHandlingSendEvent), (IMP)VJDeckIsHandlingSendEvent,
                        ProtocolMethodTypes(@protocol(CrAppProtocol), @selector(isHandlingSendEvent)));
        class_addMethod(cls, @selector(setHandlingSendEvent:), (IMP)VJDeckSetHandlingSendEvent,
                        ProtocolMethodTypes(@protocol(CrAppControlProtocol), @selector(setHandlingSendEvent:)));

        Method sendEvent = class_getInstanceMethod(cls, @selector(sendEvent:));
        g_originalSendEventIMP = method_getImplementation(sendEvent);
        if (!class_addMethod(cls, @selector(sendEvent:), (IMP)VJDeckSendEvent, method_getTypeEncoding(sendEvent))) {
            // `cls` defines its own -sendEvent:; wrap that implementation in place.
            g_originalSendEventIMP = method_setImplementation(sendEvent, (IMP)VJDeckSendEvent);
        }

        class_addProtocol(cls, @protocol(CrAppProtocol));
        class_addProtocol(cls, @protocol(CrAppControlProtocol));
        class_addProtocol(cls, @protocol(CefAppProtocol));
    });
}

} // namespace

// MARK: - External Message Pump (integrates CEF into SwiftUI/Cocoa NSApplicationMain)

namespace {

static std::atomic<bool> g_cefInitialized{false};
static std::atomic<bool> g_cefShuttingDown{false};
static std::atomic<bool> g_inDoWork{false};
static std::atomic<bool> g_reentrancyDetected{false};
static std::atomic<bool> g_cefInitFailed{false};
// CEF documents OnContextInitialized as the point after which browsers may be created; with an
// external pump that arrives on a later pump pass than CefInitialize() returning. Browser creations
// requested earlier wait here (main thread only).
static bool g_contextReady = false;
static NSMutableArray<dispatch_block_t> *g_pendingContextBlocks = nil;

static void PerformWhenContextReady(dispatch_block_t block) {
    if (g_contextReady) {
        block();
        return;
    }
    if (!g_pendingContextBlocks) g_pendingContextBlocks = [NSMutableArray array];
    [g_pendingContextBlocks addObject:[block copy]];
}
static std::atomic<int> g_liveBrowserCount{0};
static CefScopedLibraryLoader *g_libraryLoader = nullptr;

// The pump lives on CFRunLoop primitives in kCFRunLoopCommonModes (not GCD). Chromium's
// CATransactionCoordinator spins a nested run loop in its own common mode during live window
// resize while it waits for a frame at the new size; GCD's main queue is not drained there
// when the nested loop runs inside a main-queue block, which stalled resizing until timeout.
static CFRunLoopSourceRef g_workSource = nullptr;     // immediate work (thread-safe signal)
static CFRunLoopTimerRef g_delayedWorkTimer = nullptr; // delayed work, re-armed per request
static CFRunLoopTimerRef g_heartbeatTimer = nullptr;   // ~30 Hz safety net

class VJDeckTabClient;
static std::mutex g_clientsMutex;
static std::set<CefRefPtr<VJDeckTabClient>> g_activeTabClients;

static void SignalImmediateWork() {
    CFRunLoopSourceRef source = g_workSource;
    if (!source) return;
    CFRunLoopSourceSignal(source);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

static void PerformCEFMessageLoopWork() {
    if (!g_cefInitialized.load() || g_cefShuttingDown.load()) return;
    if (g_inDoWork.exchange(true)) {
        // Re-entered from a nested run loop inside CefDoMessageLoopWork(); CEF must not be pumped
        // re-entrantly, so run again as soon as the outer call returns.
        g_reentrancyDetected.store(true);
        return;
    }
    CefDoMessageLoopWork();
    g_inDoWork.store(false);
    if (g_reentrancyDetected.exchange(false)) {
        SignalImmediateWork();
    }
}

static void ArmDelayedWorkTimer(int64_t delay_ms) {
    if (!g_delayedWorkTimer) return;
    CFRunLoopTimerSetNextFireDate(g_delayedWorkTimer, CFAbsoluteTimeGetCurrent() + delay_ms / 1000.0);
}

/// Called by CEF from any thread.
static void ScheduleCEFMessageLoopWork(int64_t delay_ms) {
    if (g_cefShuttingDown.load()) return;
    if (delay_ms <= 0) {
        SignalImmediateWork();
        return;
    }
    const int64_t clampedMs = std::min<int64_t>(delay_ms, 50);
    if (pthread_main_np()) {
        ArmDelayedWorkTimer(clampedMs);
        return;
    }
    CFRunLoopRef mainLoop = CFRunLoopGetMain();
    CFRunLoopPerformBlock(mainLoop, kCFRunLoopCommonModes, ^{
        ArmDelayedWorkTimer(clampedMs);
    });
    CFRunLoopWakeUp(mainLoop);
}

static void InstallMessagePumpRunLoopSources() {
    if (g_workSource) return;
    CFRunLoopRef mainLoop = CFRunLoopGetMain();

    CFRunLoopSourceContext context = {};
    context.perform = [](void *) { PerformCEFMessageLoopWork(); };
    g_workSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
    CFRunLoopAddSource(mainLoop, g_workSource, kCFRunLoopCommonModes);

    // Repeating with an effectively infinite interval so it stays valid and is re-armed with
    // CFRunLoopTimerSetNextFireDate (a one-shot timer would invalidate itself after firing).
    g_delayedWorkTimer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, DBL_MAX, 1.0e10, 0, 0, ^(CFRunLoopTimerRef) {
            PerformCEFMessageLoopWork();
        });
    CFRunLoopAddTimer(mainLoop, g_delayedWorkTimer, kCFRunLoopCommonModes);

    g_heartbeatTimer = CFRunLoopTimerCreateWithHandler(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.016, 1.0 / 30.0, 0, 0, ^(CFRunLoopTimerRef) {
            PerformCEFMessageLoopWork();
        });
    CFRunLoopTimerSetTolerance(g_heartbeatTimer, 0.005);
    CFRunLoopAddTimer(mainLoop, g_heartbeatTimer, kCFRunLoopCommonModes);
}

static void RemoveMessagePumpRunLoopSources() {
    // Invalidate but never release: CEF threads may still race a final Signal during shutdown.
    if (g_heartbeatTimer) CFRunLoopTimerInvalidate(g_heartbeatTimer);
    if (g_delayedWorkTimer) CFRunLoopTimerInvalidate(g_delayedWorkTimer);
    if (g_workSource) CFRunLoopSourceInvalidate(g_workSource);
}

class VJDeckCEFApp : public CefApp, public CefBrowserProcessHandler {
public:
    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
        return this;
    }

    void OnBeforeCommandLineProcessing(const CefString &process_type,
                                       CefRefPtr<CefCommandLine> command_line) override {
        command_line->AppendSwitchWithValue("autoplay-policy", "no-user-gesture-required");
        command_line->AppendSwitch("disable-popup-blocking");
        command_line->AppendSwitch("disable-background-timer-throttling");
        command_line->AppendSwitch("disable-renderer-backgrounding");
        command_line->AppendSwitch("disable-backgrounding-occluded-windows");
        // Trade-off: cookies in ChromiumProfile are encrypted with Chromium's fixed mock key instead of a
        // Keychain secret. A real "Safe Storage" Keychain item makes macOS prompt for access (every
        // re-signed build, and when another Chromium-based app already owns the item), which must never
        // interrupt a live set. The profile is protected only by the user account's file permissions.
        command_line->AppendSwitch("use-mock-keychain");
    }

    void OnScheduleMessagePumpWork(int64_t delay_ms) override {
        ScheduleCEFMessageLoopWork(delay_ms);
    }

    void OnContextInitialized() override {
        g_contextReady = true;
        NSArray<dispatch_block_t> *pending = [g_pendingContextBlocks copy];
        [g_pendingContextBlocks removeAllObjects];
        for (dispatch_block_t block in pending) {
            block();
        }
    }

    IMPLEMENT_REFCOUNTING(VJDeckCEFApp);
};

// MARK: - Hidden OSR Shared-Texture Mirror Client (exact raw <video>/<canvas> IOSurface)

class VJDeckMirrorClient : public CefClient,
                           public CefRenderHandler,
                           public CefLifeSpanHandler {
public:
    VJDeckMirrorClient(NSUUID *tabID, __weak id<VJDeckCEFTabDelegate> delegate)
        : tab_id_(tabID), delegate_(delegate) {}

    void UpdateSize(int width, int height) {
        int clampedW = std::max(2, std::min(3840, width));
        int clampedH = std::max(2, std::min(2160, height));
        CefRefPtr<CefBrowser> browser;
        bool changed = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (width_ != clampedW || height_ != clampedH) {
                width_ = clampedW;
                height_ = clampedH;
                changed = true;
            }
            browser = browser_;
        }
        if (changed && browser && browser->GetHost()) {
            browser->GetHost()->WasResized();
        }
    }

    /// Permanent close (tab closing): unlike CloseMirror() on navigation, a mirror that finishes
    /// creating afterwards is closed immediately.
    void Shutdown() {
        closed_.store(true);
        CloseMirror();
    }

    void CloseMirror() {
        CefRefPtr<CefBrowser> browser;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            browser = browser_;
            browser_ = nullptr;
        }
        if (browser && browser->GetHost()) {
            browser->GetHost()->CloseBrowser(true);
        }
    }

    CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

    /// The mirror only draws the tracker's canvas; it never opens windows.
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
        return true;
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_add(1);
        if (closed_.load()) {
            if (browser->GetHost()) browser->GetHost()->CloseBrowser(true);
            return;
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (browser_ && browser_.get() != browser.get() && browser_->GetHost()) {
                browser_->GetHost()->CloseBrowser(true);
            }
            browser_ = browser;
        }
        if (browser && browser->GetHost()) {
            browser->GetHost()->WasResized();
        }
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_sub(1);
        std::lock_guard<std::mutex> lock(mutex_);
        if (browser_.get() == browser.get()) {
            browser_ = nullptr;
        }
    }

    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect &rect) override {
        std::lock_guard<std::mutex> lock(mutex_);
        rect = CefRect(0, 0, width_, height_);
    }

    bool GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo &screen_info) override {
        // Force 1.0x pixel density so 1920x1080 video renders an exact 1920x1080 IOSurface (no 2x Retina bloat).
        screen_info.device_scale_factor = 1.0f;
        CefRect rect;
        GetViewRect(browser, rect);
        screen_info.rect = rect;
        screen_info.available_rect = rect;
        return true;
    }

    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList &dirtyRects,
                 const void *buffer,
                 int width,
                 int height) override {
        // Zero-copy path uses OnAcceleratedPaint exclusively.
    }

    void OnAcceleratedPaint(CefRefPtr<CefBrowser> browser,
                            PaintElementType type,
                            const RectList &dirtyRects,
                            const CefAcceleratedPaintInfo &info) override {
        if (type != PET_VIEW) return;
        IOSurfaceRef surface = reinterpret_cast<IOSurfaceRef>(info.shared_texture_io_surface);
        if (!surface) return;
        // Intentionally zero-copy. CEF documents this pooled surface as valid only during this callback
        // and asks clients to copy it into a texture they own; VJDeck instead hands the surface itself
        // to Decks and Master Output, which read it after the callback returns. That skips a
        // GPU copy per frame (measured at 0.4-0.7 ms of main thread per frame, ~3 ms if the copy is
        // waited for). Accepted cost: if Chromium reuses the buffer while a consumer is still reading
        // it, an output frame can tear or briefly show another frame's pixels.
        id<VJDeckCEFTabDelegate> del = delegate_;
        if (del) {
            [del cefTab:tab_id_ didReceiveZeroCopyIOSurface:surface];
        }
    }

private:
    NSUUID *tab_id_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    std::mutex mutex_;
    CefRefPtr<CefBrowser> browser_;
    int width_ = 1280;
    int height_ = 720;
    std::atomic<bool> closed_{false};

    IMPLEMENT_REFCOUNTING(VJDeckMirrorClient);
};

// MARK: - Main Visible Tab Client (Native Alloy NSView)

class VJDeckTabClient : public CefClient,
                        public CefLifeSpanHandler,
                        public CefLoadHandler,
                        public CefDisplayHandler,
                        public CefKeyboardHandler {
public:
    VJDeckTabClient(NSUUID *tabID,
                    NSString *trackerScript,
                    __weak id<VJDeckCEFTabDelegate> delegate,
                    CefRefPtr<VJDeckMirrorClient> mirrorClient,
                    __weak NSView *containerView)
        : tab_id_(tabID),
          tracker_script_(trackerScript ? [trackerScript UTF8String] : ""),
          delegate_(delegate),
          mirror_client_(mirrorClient),
          container_view_(containerView) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }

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

    void CloseAll() {
        is_closing_.store(true);
        if (mirror_client_) {
            mirror_client_->Shutdown();
        }
        CefRefPtr<CefBrowser> b;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            b = browser_;
            browser_ = nullptr;
        }
        if (b && b->GetHost()) {
            b->GetHost()->CloseBrowser(true);
        }
    }

    // CefLifeSpanHandler
    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_add(1);
        if (is_closing_.load()) {
            // The tab was closed while Chromium was still creating this browser, so CloseAll() had
            // nothing to close yet. OnBeforeClose still balances the live count.
            if (browser->GetHost()) browser->GetHost()->CloseBrowser(true);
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

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_sub(1);
        if (mirror_client_) {
            mirror_client_->CloseMirror();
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
        const bool isTrackerMirror = target_frame_name.ToString() == "__vjdeck_mirror"
            && frame && frame->IsMain()
            && (popupURL.empty() || popupURL == "about:blank");
        if (isTrackerMirror && !is_closing_.load()) {
            windowInfo.SetAsWindowless(nullptr);
            windowInfo.shared_texture_enabled = true;
            settings.windowless_frame_rate = 60;
            client = mirror_client_;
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
        if (mirror_client_) {
            mirror_client_->CloseMirror();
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
        std::string errStr = errorText.ToString();
        NSString *nsErr = [NSString stringWithUTF8String:errStr.c_str()];
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didFailNavigationWithError:nsErr];
        });
    }

    // CefDisplayHandler
    void OnAddressChange(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefFrame> frame,
                         const CefString &url) override {
        if (!frame->IsMain()) return;
        std::string u = url.ToString();
        NSString *nsURL = [NSString stringWithUTF8String:u.c_str()];
        __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
        NSUUID *tid = tab_id_;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakDel cefTab:tid didUpdateURL:nsURL];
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
        std::string raw = message.ToString();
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

private:
    NSUUID *tab_id_;
    std::string tracker_script_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    CefRefPtr<VJDeckMirrorClient> mirror_client_;
    __weak NSView *container_view_;
    std::mutex mutex_;
    CefRefPtr<CefBrowser> browser_;
    bool pending_muted_ = false;
    std::string pending_load_url_;
    std::atomic<bool> is_closing_{false};
    __weak NSEvent *last_key_equivalent_ = nil; // main thread only (OnKeyEvent)

    IMPLEMENT_REFCOUNTING(VJDeckTabClient);
};

} // namespace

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

// MARK: - VJDeckCEFRuntime

@implementation VJDeckCEFRuntime

+ (BOOL)isInitialized {
    return g_cefInitialized.load();
}

+ (BOOL)isRunningMessageLoopWork {
    return g_inDoWork.load();
}

+ (BOOL)ensureInitialized {
    if (g_cefInitialized.load()) return YES;
    if (g_cefShuttingDown.load() || g_cefInitFailed.load()) return NO;

    InstallCefAppProtocolOnNSApp();

    if (!g_libraryLoader) {
        g_libraryLoader = new CefScopedLibraryLoader();
        if (!g_libraryLoader->LoadInMain()) {
            NSLog(@"[VJDeckCEF] Failed to load Chromium Embedded Framework.framework");
            delete g_libraryLoader;
            g_libraryLoader = nullptr;
            return NO;
        }
    }

    NSArray<NSString *> *args = [[NSProcessInfo processInfo] arguments];
    int argc = (int)args.count;
    std::vector<std::string> argStorage;
    std::vector<char *> argv;
    argStorage.reserve(argc);
    argv.reserve(argc);
    for (NSString *a in args) {
        argStorage.emplace_back([a UTF8String]);
        argv.push_back(const_cast<char *>(argStorage.back().c_str()));
    }

    CefMainArgs main_args(argc, argv.data());
    CefRefPtr<VJDeckCEFApp> app(new VJDeckCEFApp());

    CefSettings settings;
    settings.windowless_rendering_enabled = true;
    settings.external_message_pump = true;
    settings.no_sandbox = true;
    settings.log_severity = LOGSEVERITY_ERROR;

    NSArray<NSURL *> *appSupportURLs =
        [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                               inDomains:NSUserDomainMask];
    if (appSupportURLs.count > 0) {
        NSURL *profileDir = [appSupportURLs[0] URLByAppendingPathComponent:@"VJDeck/ChromiumProfile"
                                                               isDirectory:YES];
        [[NSFileManager defaultManager] createDirectoryAtURL:profileDir
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:nil];
        NSString *path = profileDir.path;
        CefString(&settings.root_cache_path).FromString([path UTF8String]);
        CefString(&settings.cache_path).FromString([path UTF8String]);
    }

    InstallMessagePumpRunLoopSources();
    if (!CefInitialize(main_args, settings, app.get(), nullptr)) {
        NSLog(@"[VJDeckCEF] CefInitialize failed");
        // CEF can only be initialized once per process; a second attempt crashes.
        g_cefInitFailed.store(true);
        RemoveMessagePumpRunLoopSources();
        return NO;
    }

    g_cefInitialized.store(true);
    SignalImmediateWork();
    return YES;
}

+ (void)shutdown {
    if (!g_cefInitialized.load() || g_cefShuttingDown.exchange(true)) return;

    RemoveMessagePumpRunLoopSources();
    [g_pendingContextBlocks removeAllObjects];

    // Close any still-open tabs & OSR mirrors before CefShutdown().
    std::vector<CefRefPtr<VJDeckTabClient>> clients;
    {
        std::lock_guard<std::mutex> lock(g_clientsMutex);
        clients.assign(g_activeTabClients.begin(), g_activeTabClients.end());
    }
    for (auto &client : clients) {
        client->CloseAll();
    }
    clients.clear();

    if (g_inDoWork.load()) {
        // Reached from inside a CEF task (AppDelegate defers such quits, so this is a fallback):
        // pumping or CefShutdown() here would tear CEF down under its own stack. The helper processes
        // exit together with the browser process.
        NSLog(@"[VJDeckCEF] shutdown requested inside CEF work; skipping CefShutdown");
        return;
    }

    // Pump CEF work until all browsers complete OnBeforeClose (bounded to ~600ms).
    for (int i = 0; i < 60 && g_liveBrowserCount.load() > 0; i++) {
        CefDoMessageLoopWork();
        usleep(10000);
    }
    for (int i = 0; i < 4; i++) {
        CefDoMessageLoopWork();
        usleep(5000);
    }

    {
        std::lock_guard<std::mutex> lock(g_clientsMutex);
        g_activeTabClients.clear();
    }

    CefShutdown();
    g_cefInitialized.store(false);
    // Intentionally keep the framework mapped (g_libraryLoader is not deleted): this runs during app
    // termination, and late CefRefPtr releases from deallocating tab controllers must never call into
    // an unloaded libcef.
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
    CefRefPtr<VJDeckTabClient> _tabClient;
    BOOL _browserCreationPending;
    std::string _pendingURL;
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

    _mirrorClient = new VJDeckMirrorClient(tabID, delegate);
    _tabClient = new VJDeckTabClient(tabID, trackerScript, delegate, _mirrorClient, _containerView);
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

    CefWindowInfo windowInfo;
    NSRect bounds = _containerView.bounds;
    windowInfo.SetAsChild((__bridge CefWindowHandle)_containerView,
                          CefRect(0, 0, std::max(1, (int)bounds.size.width), std::max(1, (int)bounds.size.height)));
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

    CefBrowserSettings browserSettings;
    CefBrowserHost::CreateBrowser(windowInfo, _tabClient.get(), _pendingURL, browserSettings, nullptr, nullptr);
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

- (void)close {
    _browserCreationPending = NO;
    if (_tabClient) {
        _tabClient->CloseAll();
        _tabClient = nullptr;
    }
    if (_mirrorClient) {
        _mirrorClient->Shutdown();
        _mirrorClient = nullptr;
    }
}

@end
