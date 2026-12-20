// The Web Browser is Apple silicon only (WebBrowserFeature): an Intel build leaves CEF out.
#if defined(__arm64__)

#import "VJDeckCEFInternal.h"

// MARK: - Browsing Data Removal (Settings › Browser)

namespace vjdeck::cef {

/// The Chromium profile directory (`root_cache_path` and `cache_path`).
NSURL *VJDeckProfileDirectoryURL() {
    NSURL *appSupport = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                               inDomains:NSUserDomainMask].firstObject;
    return [appSupport URLByAppendingPathComponent:@"VJDeck/ChromiumProfile" isDirectory:YES];
}

static NSURL *VJDeckDefaultProfileURL() {
    return [VJDeckProfileDirectoryURL() URLByAppendingPathComponent:@"Default" isDirectory:YES];
}

/// Chromium on macOS keeps the disk cache (HTTP and code caches) out of Application Support, in the
/// matching ~/Library/Caches path.
NSURL *VJDeckDiskCacheDirectoryURL() {
    NSURL *caches = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory
                                                           inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:@"VJDeck/ChromiumProfile" isDirectory:YES];
}

static NSString *const kDiskCacheTrashPrefix = @"ChromiumProfile-deleting-";

static BOOL VJDeckRemoveItemIfPresent(NSURL *url) {
    NSError *error = nil;
    if ([[NSFileManager defaultManager] removeItemAtURL:url error:&error]) return YES;
    return [error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError;
}

/// Chromium is not running: delete the cookie database directly.
BOOL VJDeckDeleteCookieFilesOnDisk() {
    NSURL *profile = VJDeckDefaultProfileURL();
    BOOL ok = YES;
    for (NSString *directory in @[@"", @"Network"]) {
        NSURL *base = directory.length ? [profile URLByAppendingPathComponent:directory isDirectory:YES] : profile;
        for (NSString *name in @[@"Cookies", @"Cookies-journal"]) {
            ok = VJDeckRemoveItemIfPresent([base URLByAppendingPathComponent:name]) && ok;
        }
    }
    return ok;
}

/// Chromium is not running: move the disk cache aside at once, so a browser window opened meanwhile
/// starts with an empty cache, and delete it in the background (with any leftovers from an earlier
/// clear that was interrupted).
BOOL VJDeckDeleteDiskCacheOnDisk() {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *cache = VJDeckDiskCacheDirectoryURL();
    NSURL *parent = cache.URLByDeletingLastPathComponent;
    NSString *trashName = [kDiskCacheTrashPrefix stringByAppendingString:[NSUUID UUID].UUIDString];
    NSError *error = nil;
    if (![fm moveItemAtURL:cache toURL:[parent URLByAppendingPathComponent:trashName] error:&error]) {
        BOOL missing = [error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError;
        if (!missing) return NO;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *bgFM = [NSFileManager defaultManager];
        for (NSURL *item in [bgFM contentsOfDirectoryAtURL:parent includingPropertiesForKeys:nil options:0 error:nil]) {
            if ([item.lastPathComponent hasPrefix:kDiskCacheTrashPrefix]) {
                [bgFM removeItemAtURL:item error:nil];
            }
        }
    });
    return YES;
}

namespace {

class VJDeckDeleteCookiesCallback : public CefDeleteCookiesCallback {
public:
    explicit VJDeckDeleteCookiesCallback(std::function<void()> fn) : fn_(std::move(fn)) {}
    void OnComplete(int) override {
        if (fn_) fn_();
    }

private:
    std::function<void()> fn_;
    IMPLEMENT_REFCOUNTING(VJDeckDeleteCookiesCallback);
};

class VJDeckCompletionCallback : public CefCompletionCallback {
public:
    explicit VJDeckCompletionCallback(std::function<void()> fn) : fn_(std::move(fn)) {}
    void OnComplete() override {
        if (fn_) fn_();
    }

private:
    std::function<void()> fn_;
    IMPLEMENT_REFCOUNTING(VJDeckCompletionCallback);
};

} // namespace

/// Deletes every cookie in the global request context (the one all tabs use) and flushes the store.
/// `done` runs on the CEF UI thread (the main thread).
void VJDeckDeleteAllCookies(std::function<void(bool)> done) {
    CefRefPtr<CefCookieManager> manager = CefCookieManager::GetGlobalManager(nullptr);
    if (!manager) {
        done(false);
        return;
    }
    auto finished = std::make_shared<std::function<void(bool)>>(std::move(done));
    CefRefPtr<VJDeckDeleteCookiesCallback> callback = new VJDeckDeleteCookiesCallback([manager, finished] {
        // The cookies are already gone from the live store; a failed flush only delays writing it.
        if (!manager->FlushStore(new VJDeckCompletionCallback([finished] { (*finished)(true); }))) {
            (*finished)(true);
        }
    });
    if (!manager->DeleteCookies(CefString(), CefString(), callback)) {
        (*finished)(false);
    }
}

namespace {

class VJDeckDevToolsMethodRunner;
static std::set<CefRefPtr<VJDeckDevToolsMethodRunner>> g_devToolsRunners; // main thread only

/// A hidden windowless about:blank browser that runs one DevTools method and then closes itself.
/// `Network.clearBrowserCache` clears the whole profile's cache but needs a browser to target, and
/// the Web Browser window may have no live tab.
class VJDeckDevToolsMethodRunner : public CefClient,
                                   public CefRenderHandler,
                                   public CefLifeSpanHandler,
                                   public CefDevToolsMessageObserver {
public:
    VJDeckDevToolsMethodRunner(std::string method, std::function<void(bool)> completion)
        : method_(std::move(method)), completion_(std::move(completion)) {}

    /// Main thread only, after the request context is ready.
    static void Run(const std::string &method, std::function<void(bool)> completion) {
        CefRefPtr<VJDeckDevToolsMethodRunner> runner = new VJDeckDevToolsMethodRunner(method, std::move(completion));
        g_devToolsRunners.insert(runner);

        CefWindowInfo windowInfo;
        windowInfo.SetAsWindowless(nullptr);
        CefBrowserSettings settings;
        settings.windowless_frame_rate = 1;
        if (!CefBrowserHost::CreateBrowser(windowInfo, runner.get(), "about:blank", settings, nullptr, nullptr)) {
            runner->Finish(false);
            g_devToolsRunners.erase(runner);
            return;
        }
        // Clearing a large cache can take a while, but never leave the caller waiting forever.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            runner->Finish(false);
        });
    }

    /// Runs the completion once and closes the browser. Main thread only.
    void Finish(bool success) {
        CefRefPtr<VJDeckDevToolsMethodRunner> keepAlive(this);
        if (!finished_) {
            finished_ = true;
            auto completion = std::move(completion_);
            completion_ = nullptr;
            if (completion) completion(success);
        }
        registration_ = nullptr;
        CefRefPtr<CefBrowser> browser = browser_;
        browser_ = nullptr;
        // A browser still being created is closed in OnAfterCreated.
        if (browser && browser->GetHost()) {
            browser->GetHost()->CloseBrowser(true);
        }
    }

    CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

    void GetViewRect(CefRefPtr<CefBrowser>, CefRect &rect) override { rect = CefRect(0, 0, 16, 16); }
    void OnPaint(CefRefPtr<CefBrowser>, PaintElementType, const RectList &, const void *, int, int) override {}

    bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int, const CefString &, const CefString &,
                       CefLifeSpanHandler::WindowOpenDisposition, bool, const CefPopupFeatures &,
                       CefWindowInfo &, CefRefPtr<CefClient> &, CefBrowserSettings &,
                       CefRefPtr<CefDictionaryValue> &, bool *) override {
        return true;
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_add(1);
        WakeMessagePumpHeartbeat();
        CefRefPtr<CefBrowserHost> host = browser->GetHost();
        if (finished_ || !host) {
            if (host) host->CloseBrowser(true);
            return;
        }
        browser_ = browser;
        registration_ = host->AddDevToolsMessageObserver(this);
        message_id_ = host->ExecuteDevToolsMethod(0, method_, nullptr);
        if (message_id_ == 0) Finish(false);
    }

    void OnDevToolsMethodResult(CefRefPtr<CefBrowser>, int message_id, bool success, const void *, size_t) override {
        if (message_id == message_id_) Finish(success);
    }

    void OnBeforeClose(CefRefPtr<CefBrowser>) override {
        g_liveBrowserCount.fetch_sub(1);
        CefRefPtr<VJDeckDevToolsMethodRunner> keepAlive(this);
        browser_ = nullptr;
        Finish(false); // No-op when the method already finished.
        g_devToolsRunners.erase(this);
    }

private:
    std::string method_;
    std::function<void(bool)> completion_;
    CefRefPtr<CefBrowser> browser_;
    CefRefPtr<CefRegistration> registration_;
    int message_id_ = 0;
    bool finished_ = false;

    IMPLEMENT_REFCOUNTING(VJDeckDevToolsMethodRunner);
};

} // namespace

void RunDevToolsMethod(const std::string &method, std::function<void(bool)> completion) {
    VJDeckDevToolsMethodRunner::Run(method, std::move(completion));
}

void FinishAllDevToolsRunners() {
    std::vector<CefRefPtr<VJDeckDevToolsMethodRunner>> runners(g_devToolsRunners.begin(), g_devToolsRunners.end());
    for (auto &runner : runners) {
        runner->Finish(false);
    }
    runners.clear();
}

bool HasDevToolsRunners() {
    return !g_devToolsRunners.empty();
}

void ForgetDevToolsRunners() {
    g_devToolsRunners.clear();
}

} // namespace vjdeck::cef

#endif
