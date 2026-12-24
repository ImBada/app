// The Web Browser is Apple silicon only (WebBrowserFeature): an Intel build leaves CEF out.
#if defined(__arm64__)

#import "VJDeckCEFInternal.h"
#import "VJDeckCEFVideoExport.h"
#import "VJDeckCookieScope.h"
#import "VJDeckSystemZoneStandIn.h"
#import <objc/runtime.h>

using namespace vjdeck::cef;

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
static std::atomic<bool> g_inDoWork{false};
static std::atomic<bool> g_reentrancyDetected{false};
static std::atomic<bool> g_cefInitFailed{false};
// CEF documents OnContextInitialized as the point after which browsers may be created; with an
// external pump that arrives on a later pump pass than CefInitialize() returning. Browser creations
// requested earlier wait here (main thread only).
static bool g_contextReady = false;
static NSMutableArray<dispatch_block_t> *g_pendingContextBlocks = nil;
} // namespace

namespace vjdeck::cef {

void PerformWhenContextReady(dispatch_block_t block) {
    if (g_contextReady) {
        block();
        return;
    }
    if (!g_pendingContextBlocks) g_pendingContextBlocks = [NSMutableArray array];
    [g_pendingContextBlocks addObject:[block copy]];
}

} // namespace vjdeck::cef

namespace {

static CefScopedLibraryLoader *g_libraryLoader = nullptr;

// The pump lives on CFRunLoop primitives in kCFRunLoopCommonModes (not GCD). Chromium's
// CATransactionCoordinator spins a nested run loop in its own common mode during live window
// resize while it waits for a frame at the new size; GCD's main queue is not drained there
// when the nested loop runs inside a main-queue block, which stalled resizing until timeout.
static CFRunLoopSourceRef g_workSource = nullptr;     // immediate work (thread-safe signal)
static CFRunLoopTimerRef g_delayedWorkTimer = nullptr; // delayed work, re-armed per request
static CFRunLoopTimerRef g_heartbeatTimer = nullptr;   // ~30 Hz safety net

// The heartbeat backs up CEF's own scheduling (OnScheduleMessagePumpWork). It cannot stop: delayed
// work is pumped after at most 50 ms (ScheduleCEFMessageLoopWork), and CEF does not ask again for work
// that was not due yet, so only the heartbeat reaches it later. Once Chromium has had no browser for a
// few seconds (every Web Browser tab closed) it slows to 2 Hz instead of 30 Hz; a new browser
// (OnAfterCreated) or a browsing-data clear speeds it up again. Main thread only.
static constexpr double kHeartbeatInterval = 1.0 / 30.0;
static constexpr double kIdleHeartbeatInterval = 0.5;
static constexpr int kHeartbeatIdleTicksBeforeSlowing = 90; // ~3 s
static int g_heartbeatIdleTicks = 0;
static bool g_heartbeatSlowed = false;
// Browsing-data clears in progress. Cookie deletion runs without a browser, so it would otherwise
// count as idle and finish at the slow rate.
static int g_pendingBrowsingDataClears = 0;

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

static void HeartbeatTick() {
    PerformCEFMessageLoopWork();
    const bool idle = g_contextReady && g_pendingContextBlocks.count == 0 &&
                      g_pendingBrowsingDataClears == 0 && g_liveBrowserCount.load() == 0 &&
                      !HasDevToolsRunners();
    if (!idle) {
        g_heartbeatIdleTicks = 0;
        if (g_heartbeatSlowed) {
            g_heartbeatSlowed = false;
            CFRunLoopTimerSetNextFireDate(g_heartbeatTimer, CFAbsoluteTimeGetCurrent() + kHeartbeatInterval);
        }
        return;
    }
    if (!g_heartbeatSlowed && ++g_heartbeatIdleTicks < kHeartbeatIdleTicksBeforeSlowing) return;
    // The timer repeats every kHeartbeatInterval; each slow tick pushes its next fire date out.
    g_heartbeatSlowed = true;
    CFRunLoopTimerSetNextFireDate(g_heartbeatTimer, CFAbsoluteTimeGetCurrent() + kIdleHeartbeatInterval);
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
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.016, kHeartbeatInterval, 0, 0, ^(CFRunLoopTimerRef) {
            HeartbeatTick();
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
} // namespace

namespace vjdeck::cef {

void WakeMessagePumpHeartbeat() {
    if (!pthread_main_np()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            WakeMessagePumpHeartbeat();
        });
        return;
    }
    g_heartbeatIdleTicks = 0;
    if (!g_heartbeatSlowed || !g_heartbeatTimer || !CFRunLoopTimerIsValid(g_heartbeatTimer)) return;
    g_heartbeatSlowed = false;
    CFRunLoopTimerSetNextFireDate(g_heartbeatTimer, CFAbsoluteTimeGetCurrent() + kHeartbeatInterval);
}

} // namespace vjdeck::cef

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

    // Waveform fetches decide cookie replay on the IO thread; parse the suffix list before then.
    [VJDeckCookieScope preloadInBackground];
    InstallCefAppProtocolOnNSApp();

    if (!g_libraryLoader) {
        g_libraryLoader = new CefScopedLibraryLoader();
        __block bool isLoaded = false;
        VJDeckWithSystemZoneStandIn(^{ isLoaded = g_libraryLoader->LoadInMain(); });
        if (!isLoaded) {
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
    settings.no_sandbox = false;
    settings.log_severity = LOGSEVERITY_ERROR;

    NSURL *profileDir = VJDeckProfileDirectoryURL();
    if (profileDir) {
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
    // Blocks still waiting for the context check g_cefShuttingDown and only report failure (a pending
    // browsing-data clear must still call its completion).
    NSArray<dispatch_block_t> *pendingBlocks = [g_pendingContextBlocks copy];
    [g_pendingContextBlocks removeAllObjects];
    for (dispatch_block_t block in pendingBlocks) {
        block();
    }

    // Close any still-open tabs & OSR mirrors before CefShutdown().
    CloseAllTabClients();
    CloseAllSourceClients();
    FinishAllDevToolsRunners();

    if (g_inDoWork.load()) {
        // Reached from inside a CEF task (AppDelegate defers such quits, so this is a fallback):
        // pumping or CefShutdown() here would tear CEF down under its own stack. The helper processes
        // exit together with the browser process.
        NSLog(@"[VJDeckCEF] shutdown requested inside CEF work; skipping CefShutdown");
        return;
    }

    // Pump CEF work until all browsers complete OnBeforeClose and every video export reported its
    // final status (bounded to ~600ms). A browsing-data runner counts as live from CreateBrowser on:
    // its browser may still be in creation.
    for (int i = 0; i < 60 && (g_liveBrowserCount.load() > 0 || HasDevToolsRunners() || LiveVideoExportCount() > 0); i++) {
        CefDoMessageLoopWork();
        usleep(10000);
    }
    for (int i = 0; i < 4; i++) {
        CefDoMessageLoopWork();
        usleep(5000);
    }

    ForgetTabClients();
    ForgetDevToolsRunners();
    if (LiveVideoExportCount() > 0) {
        // CefShutdown() requires every export to have reported its final status (cef_video_export.h).
        // As above, the helper processes exit together with the browser process.
        NSLog(@"[VJDeckCEF] %d video export(s) did not report their final status; skipping CefShutdown",
              LiveVideoExportCount());
        return;
    }
    // Pixel buffers in the frame store or a renderer may outlive CefShutdown; their leases must not.
    if (!ReleaseAllVideoFrameLeases()) {
        // A render thread is stuck inside a lease release (calls into libcef): tearing CEF down under
        // it could crash. As above, the helper processes exit together with the browser process.
        NSLog(@"[VJDeckCEF] video frame leases still being released; skipping CefShutdown");
        return;
    }

    CefShutdown();
    g_cefInitialized.store(false);
    // Intentionally keep the framework mapped (g_libraryLoader is not deleted): this runs during app
    // termination, and late CefRefPtr releases from deallocating tab controllers must never call into
    // an unloaded libcef.
}

// MARK: Browsing Data

+ (NSURL *)diskCacheDirectoryURL {
    return VJDeckDiskCacheDirectoryURL();
}

+ (void)clearBrowsingData:(VJDeckCEFBrowsingData)dataTypes completion:(void (^)(BOOL success))completion {
    void (^finish)(BOOL) = ^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success);
        });
    };
    const bool cookies = (dataTypes & VJDeckCEFBrowsingDataCookies) != 0;
    const bool cache = (dataTypes & VJDeckCEFBrowsingDataCache) != 0;

    if (g_cefShuttingDown.load()) {
        finish(NO);
        return;
    }
    if (!g_cefInitialized.load()) {
        // Nothing holds the files open, and Chromium can only start on this (the main) thread.
        BOOL ok = YES;
        if (cookies) ok = VJDeckDeleteCookieFilesOnDisk() && ok;
        if (cache) ok = VJDeckDeleteDiskCacheOnDisk() && ok;
        finish(ok);
        return;
    }

    // Chromium owns the files: clear through it once the request context is ready. Both parts run on
    // the CEF UI thread (the main thread), so the shared state needs no lock.
    __block NSInteger remaining = (cookies ? 1 : 0) + (cache ? 1 : 0);
    __block BOOL allSucceeded = YES;
    if (remaining == 0) {
        finish(YES);
        return;
    }
    // Keeps the heartbeat at full rate until the clear completes.
    g_pendingBrowsingDataClears++;
    WakeMessagePumpHeartbeat();
    void (^partDone)(BOOL) = ^(BOOL success) {
        allSucceeded = allSucceeded && success;
        if (--remaining == 0) {
            g_pendingBrowsingDataClears--;
            finish(allSucceeded);
        }
    };
    PerformWhenContextReady(^{
        if (g_cefShuttingDown.load()) {
            g_pendingBrowsingDataClears--;
            finish(NO);
            return;
        }
        if (cookies) {
            VJDeckDeleteAllCookies([partDone](bool success) { partDone(success); });
        }
        if (cache) {
            RunDevToolsMethod("Network.clearBrowserCache", [partDone](bool success) { partDone(success); });
        }
    });
}

@end

#else

#import "VJDeckCEFBridge.h"

// Intel build: no Chromium. Quitting and Settings may still ask the runtime, which has never started.
@implementation VJDeckCEFRuntime
+ (BOOL)ensureInitialized { return NO; }
+ (BOOL)isInitialized { return NO; }
+ (BOOL)isRunningMessageLoopWork { return NO; }
+ (void)shutdown {}
+ (nullable NSURL *)diskCacheDirectoryURL { return nil; }
+ (void)clearBrowsingData:(VJDeckCEFBrowsingData)dataTypes completion:(void (^)(BOOL success))completion {
    completion(YES);
}
@end

#endif
