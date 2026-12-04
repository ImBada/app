#import "VJDeckCEFBridge.h"
#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <objc/runtime.h>

#include <atomic>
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
static std::atomic<bool> g_pumpWorkScheduled{false};
static std::atomic<bool> g_inDoWork{false};
static std::atomic<int> g_liveBrowserCount{0};
static CefScopedLibraryLoader *g_libraryLoader = nullptr;
static dispatch_source_t g_pumpTimer = nil;
static dispatch_source_t g_heartbeatTimer = nil;

class VJDeckTabClient;
static std::mutex g_clientsMutex;
static std::set<CefRefPtr<VJDeckTabClient>> g_activeTabClients;

static void PerformCEFMessageLoopWork() {
    if (!g_cefInitialized.load() || g_cefShuttingDown.load()) return;
    if (g_inDoWork.exchange(true)) return;
    CefDoMessageLoopWork();
    g_inDoWork.store(false);
}

static void ScheduleCEFMessageLoopWork(int64_t delay_ms) {
    if (!g_cefInitialized.load() || g_cefShuttingDown.load()) return;
    if (delay_ms <= 0) {
        if (g_pumpWorkScheduled.exchange(true)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            g_pumpWorkScheduled.store(false);
            PerformCEFMessageLoopWork();
        });
    } else {
        int64_t clampedMs = delay_ms > 50 ? 50 : delay_ms;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!g_cefInitialized.load() || g_cefShuttingDown.load()) return;
            if (!g_pumpTimer) {
                g_pumpTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
                dispatch_source_set_event_handler(g_pumpTimer, ^{
                    PerformCEFMessageLoopWork();
                });
                dispatch_resume(g_pumpTimer);
            }
            dispatch_time_t when = dispatch_time(DISPATCH_TIME_NOW, clampedMs * NSEC_PER_MSEC);
            dispatch_source_set_timer(g_pumpTimer, when, DISPATCH_TIME_FOREVER, 2 * NSEC_PER_MSEC);
        });
    }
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
        command_line->AppendSwitch("use-mock-keychain");
    }

    void OnScheduleMessagePumpWork(int64_t delay_ms) override {
        ScheduleCEFMessageLoopWork(delay_ms);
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

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_add(1);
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

    IMPLEMENT_REFCOUNTING(VJDeckMirrorClient);
};

// MARK: - Main Visible Tab Client (Native Alloy NSView)

class VJDeckTabClient : public CefClient,
                        public CefLifeSpanHandler,
                        public CefLoadHandler,
                        public CefDisplayHandler {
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

    CefRefPtr<CefBrowser> GetBrowser() {
        std::lock_guard<std::mutex> lock(mutex_);
        return browser_;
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
            mirror_client_->CloseMirror();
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
        {
            std::lock_guard<std::mutex> lock(g_clientsMutex);
            g_activeTabClients.insert(this);
        }
        bool muted = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            browser_ = browser;
            muted = pending_muted_;
        }
        if (muted && browser->GetHost()) {
            browser->GetHost()->SetAudioMuted(true);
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
        if (target_frame_name.ToString() == "__vjdeck_mirror" && !is_closing_.load()) {
            windowInfo.SetAsWindowless(nullptr);
            windowInfo.shared_texture_enabled = true;
            settings.windowless_frame_rate = 60;
            client = mirror_client_;
            *no_javascript_access = false;
            return false;
        }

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
    std::atomic<bool> is_closing_{false};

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

+ (BOOL)ensureInitialized {
    if (g_cefInitialized.load()) return YES;
    if (g_cefShuttingDown.load()) return NO;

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

    if (!CefInitialize(main_args, settings, app.get(), nullptr)) {
        NSLog(@"[VJDeckCEF] CefInitialize failed");
        return NO;
    }

    g_cefInitialized.store(true);

    // Light 30Hz safety heartbeat so Chromium timers never starve between OnScheduleMessagePumpWork calls.
    g_heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(g_heartbeatTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC),
                              33 * NSEC_PER_MSEC,
                              5 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(g_heartbeatTimer, ^{
        PerformCEFMessageLoopWork();
    });
    dispatch_resume(g_heartbeatTimer);

    return YES;
}

+ (void)shutdown {
    if (!g_cefInitialized.load() || g_cefShuttingDown.exchange(true)) return;

    if (g_heartbeatTimer) {
        dispatch_source_cancel(g_heartbeatTimer);
        g_heartbeatTimer = nil;
    }
    if (g_pumpTimer) {
        dispatch_source_cancel(g_pumpTimer);
        g_pumpTimer = nil;
    }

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

@implementation VJDeckCEFTabController {
    NSUUID *_tabID;
    VJDeckCEFContainerView *_containerView;
    CefRefPtr<VJDeckMirrorClient> _mirrorClient;
    CefRefPtr<VJDeckTabClient> _tabClient;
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

    CefWindowInfo windowInfo;
    windowInfo.SetAsChild((__bridge CefWindowHandle)_containerView, CefRect(0, 0, 640, 360));
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

    CefBrowserSettings browserSettings;
    std::string urlStr = initialURL.length > 0 ? [initialURL UTF8String] : "https://www.youtube.com";
    CefBrowserHost::CreateBrowser(windowInfo, _tabClient.get(), urlStr, browserSettings, nullptr, nullptr);

    return self;
}

- (void)dealloc {
    [self close];
}

- (void)loadURLString:(NSString *)urlString {
    if (!_tabClient || urlString.length == 0) return;
    CefRefPtr<CefBrowser> browser = _tabClient->GetBrowser();
    if (browser && browser->GetMainFrame()) {
        browser->GetMainFrame()->LoadURL([urlString UTF8String]);
    }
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

- (void)close {
    if (_tabClient) {
        _tabClient->CloseAll();
        _tabClient = nullptr;
    }
    if (_mirrorClient) {
        _mirrorClient->CloseMirror();
        _mirrorClient = nullptr;
    }
}

@end
