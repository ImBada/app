// A web page that effects show over the picture: a browser without a window, drawn off screen on a
// transparent background. Main thread only: CEF's UI thread is the main thread.
// The Web Browser is Apple silicon only (WebBrowserFeature): an Intel build leaves CEF out.
#if defined(__arm64__)

#import "VJDeckCEFInternal.h"

#include "include/cef_jsdialog_handler.h"
#include "include/cef_parser.h"

namespace vjdeck::cef {

class VJDeckSourceClient : public CefClient,
                           public CefRenderHandler,
                           public CefLifeSpanHandler,
                           public CefLoadHandler,
                           public CefRequestHandler,
                           public CefJSDialogHandler {
public:
    VJDeckSourceClient(VJDeckCEFSource *source, std::string url, std::string script, int width, int height, float density,
                       bool muted)
        : source_(source), url_(std::move(url)), script_(std::move(script)), width_(width), height_(height),
          density_(density), muted_(muted) {}

    CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }

    void Create() {
        if (closed_) return;
        CefWindowInfo windowInfo;
        windowInfo.SetAsWindowless(nullptr);
        windowInfo.shared_texture_enabled = true;
        // The page draws when it is told to, in step with the outputs. On a timer of its own it would
        // drift against them, and they would show some of its frames twice and skip others.
        windowInfo.external_begin_frame_enabled = true;
        windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
        CefBrowserSettings settings;
        settings.windowless_frame_rate = 60;
        settings.background_color = CefColorSetARGB(0, 0, 0, 0);
        created_url_ = url_;
        CefBrowserHost::CreateBrowser(windowInfo, this, url_, settings, nullptr, nullptr);
    }

    void Close() {
        closed_ = true;
        source_ = nil;
        CefRefPtr<CefBrowser> browser = browser_;
        browser_ = nullptr;
        if (browser) browser->GetHost()->CloseBrowser(true);
    }

    void Load(std::string url) {
        url_ = std::move(url);
        if (browser_) browser_->GetMainFrame()->LoadURL(url_);
    }

    /// Starts the page again at the address that was set, wherever it or its user has gone since.
    void Reload() {
        if (!browser_) return;
        CefRefPtr<CefFrame> frame = browser_->GetMainFrame();
        const auto [set, setFragment] = Split(url_);
        const auto [shown, shownFragment] = Split(frame->GetURL());
        if (set != shown) {
            frame->LoadURL(url_);
        } else if (setFragment == shownFragment) {
            browser_->Reload();
        } else {
            // Loading an address that differs only after the # would just scroll the page there.
            const std::string address = CefWriteJSON(StringValue(set + setFragment), JSON_WRITER_DEFAULT).ToString();
            frame->ExecuteJavaScript("History.prototype.replaceState.call(history, null, '', " + address + "); location.reload();",
                                     frame->GetURL(), 0);
        }
    }

    void Resize(int width, int height) {
        width_ = width;
        height_ = height;
        if (browser_) browser_->GetHost()->WasResized();
    }

    void SetDensity(float density) {
        density_ = density;
        if (!browser_) return;
        browser_->GetHost()->NotifyScreenInfoChanged();
        browser_->GetHost()->WasResized();
    }

    void SetScript(std::string script) {
        script_ = std::move(script);
        if (browser_) RunScript(browser_->GetMainFrame());
    }

    void SetMuted(bool muted) {
        muted_ = muted;
        if (browser_) browser_->GetHost()->SetAudioMuted(muted);
    }

    void SetHidden(bool hidden) {
        hidden_ = hidden;
        if (browser_) browser_->GetHost()->WasHidden(hidden);
    }

    void SendBeginFrame() {
        if (browser_) browser_->GetHost()->SendExternalBeginFrame();
    }

    // CefLifeSpanHandler

    bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int, const CefString &, const CefString &,
                       CefLifeSpanHandler::WindowOpenDisposition, bool, const CefPopupFeatures &, CefWindowInfo &,
                       CefRefPtr<CefClient> &, CefBrowserSettings &, CefRefPtr<CefDictionaryValue> &,
                       bool *) override {
        return true;
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        g_liveBrowserCount.fetch_add(1);
        WakeMessagePumpHeartbeat();
        if (closed_) {
            browser->GetHost()->CloseBrowser(true);
            return;
        }
        // Everything set since CreateBrowser, which only posts the creation.
        browser_ = browser;
        browser->GetHost()->SetAudioMuted(muted_);
        browser->GetHost()->WasHidden(hidden_);
        if (url_ != created_url_) browser->GetMainFrame()->LoadURL(url_);
    }

    void OnBeforeClose(CefRefPtr<CefBrowser>) override {
        g_liveBrowserCount.fetch_sub(1);
        browser_ = nullptr;
    }

    // CefLoadHandler

    void OnLoadStart(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, TransitionType) override {
        if (!frame->IsMain()) return;
        RunScript(frame);
        // At once: a page that stands still may draw only one picture, and it must count.
        if (source_.onStart) source_.onStart();
    }

    void OnLoadEnd(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, int) override {
        // Again, for a page that has written itself anew while it loaded.
        if (frame->IsMain()) RunScript(frame);
    }

    void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, ErrorCode errorCode, const CefString &errorText,
                     const CefString &) override {
        // Aborted: another page took its place, or it was a download.
        if (!frame->IsMain() || errorCode == ERR_ABORTED) return;
        Fail([NSString stringWithUTF8String:errorText.ToString().c_str()]);
    }

    // CefRequestHandler

    void OnRenderProcessTerminated(CefRefPtr<CefBrowser>, TerminationStatus, int, const CefString &) override {
        Fail(@"The page stopped.");
    }

    // CefJSDialogHandler. Nobody could answer one, and the page would wait for it.

    bool OnJSDialog(CefRefPtr<CefBrowser>, const CefString &, JSDialogType, const CefString &, const CefString &,
                    CefRefPtr<CefJSDialogCallback>, bool &suppress_message) override {
        suppress_message = true;
        return false;
    }

    bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser>, const CefString &, bool,
                              CefRefPtr<CefJSDialogCallback> callback) override {
        callback->Continue(true, CefString());
        return true;
    }

    // CefRenderHandler

    void GetViewRect(CefRefPtr<CefBrowser>, CefRect &rect) override { rect = CefRect(0, 0, width_, height_); }

    bool GetScreenInfo(CefRefPtr<CefBrowser>, CefScreenInfo &info) override {
        info.device_scale_factor = density_;
        info.rect = CefRect(0, 0, width_, height_);
        info.available_rect = info.rect;
        return true;
    }

    void OnPaint(CefRefPtr<CefBrowser>, PaintElementType, const RectList &, const void *, int, int) override {}

    void OnAcceleratedPaint(CefRefPtr<CefBrowser>, PaintElementType type, const RectList &,
                            const CefAcceleratedPaintInfo &info) override {
        IOSurfaceRef surface = reinterpret_cast<IOSurfaceRef>(info.shared_texture_io_surface);
        // Handed on without a copy, as the tabs' mirror does (VJDeckMirrorClient::OnAcceleratedPaint).
        if (type == PET_VIEW && surface && source_.onDraw) source_.onDraw(surface);
    }

private:
    /// The address as Chromium writes it, up to its # and from there on.
    static std::pair<std::string, std::string> Split(const CefString &url) {
        CefURLParts parts;
        const std::string whole = CefParseURL(url, parts) ? CefString(&parts.spec).ToString() : url.ToString();
        const size_t fragment = std::min(whole.find('#'), whole.size());
        return {whole.substr(0, fragment), whole.substr(fragment)};
    }

    static CefRefPtr<CefValue> StringValue(const std::string &string) {
        CefRefPtr<CefValue> value = CefValue::Create();
        value->SetString(string);
        return value;
    }

    void RunScript(CefRefPtr<CefFrame> frame) {
        if (frame && !script_.empty()) frame->ExecuteJavaScript(script_, frame->GetURL(), 0);
    }

    void Fail(NSString *reason) {
        if (source_.onFail) source_.onFail(reason ?: @"");
    }

    __weak VJDeckCEFSource *source_;
    std::string url_;
    std::string created_url_;
    std::string script_;
    CefRefPtr<CefBrowser> browser_;
    int width_;
    int height_;
    float density_;
    bool muted_;
    bool hidden_ = true;
    bool closed_ = false;

    IMPLEMENT_REFCOUNTING(VJDeckSourceClient);
};

namespace {
std::set<CefRefPtr<VJDeckSourceClient>> g_sourceClients;
} // namespace

void CloseAllSourceClients() {
    auto clients = std::move(g_sourceClients);
    g_sourceClients.clear();
    for (auto &client : clients) client->Close();
}

} // namespace vjdeck::cef

using namespace vjdeck::cef;

static std::string StdString(NSString *string) { return string.UTF8String ?: ""; }

@implementation VJDeckCEFSource {
    CefRefPtr<VJDeckSourceClient> _client;
}

- (nullable instancetype)initWithURLString:(NSString *)urlString
                                    script:(NSString *)script
                                     width:(NSInteger)width
                                    height:(NSInteger)height
                                   density:(float)density
                                     muted:(BOOL)muted {
    self = [super init];
    if (!self || ![VJDeckCEFRuntime ensureInitialized]) return nil;
    _client = new VJDeckSourceClient(self, StdString(urlString), StdString(script), (int)width, (int)height, density, muted);
    g_sourceClients.insert(_client);
    CefRefPtr<VJDeckSourceClient> client = _client;
    PerformWhenContextReady(^{
        if (!g_cefShuttingDown.load()) client->Create();
    });
    return self;
}

- (void)loadURLString:(NSString *)urlString { _client->Load(StdString(urlString)); }
- (void)reload { _client->Reload(); }
- (void)resizeToWidth:(NSInteger)width height:(NSInteger)height { _client->Resize((int)width, (int)height); }
- (void)setDensity:(float)density { _client->SetDensity(density); }
- (void)setScript:(NSString *)script { _client->SetScript(StdString(script)); }
- (void)setAudioMuted:(BOOL)muted { _client->SetMuted(muted); }
- (void)setHidden:(BOOL)hidden { _client->SetHidden(hidden); }
- (void)draw { _client->SendBeginFrame(); }

- (void)close {
    g_sourceClients.erase(_client);
    _client->Close();
}

@end

#else

#import "VJDeckCEFBridge.h"

// Intel build: only the class for the linker. No effect shows a page there.
@implementation VJDeckCEFSource
- (nullable instancetype)initWithURLString:(NSString *)urlString script:(NSString *)script width:(NSInteger)width
                                    height:(NSInteger)height density:(float)density muted:(BOOL)muted { return nil; }
- (void)loadURLString:(NSString *)urlString {}
- (void)reload {}
- (void)resizeToWidth:(NSInteger)width height:(NSInteger)height {}
- (void)setDensity:(float)density {}
- (void)setScript:(NSString *)script {}
- (void)setAudioMuted:(BOOL)muted {}
- (void)setHidden:(BOOL)hidden {}
- (void)draw {}
- (void)close {}
@end

#endif
