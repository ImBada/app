// A web page that effects show over the picture: a browser without a window, drawn off screen on a
// transparent background. Main thread only: CEF's UI thread is the main thread.
// The Web Browser is Apple silicon only (WebBrowserFeature): an Intel build leaves CEF out.
#if defined(__arm64__)

#import "VJDeckCEFInternal.h"

#include "include/cef_context_menu_handler.h"
#include "include/cef_jsdialog_handler.h"
#include "include/cef_parser.h"

namespace vjdeck::cef {

/// Says whether typing goes to a text in the frame that this runs in: "+" or "-" after a name of the
/// frame's own. Chromium itself does not say so of a text that the page gave the keyboard to by itself.
/// Runs again when the frame has loaded, and says it again then.
static const char kTypingScript[] = R"JS((() => {
  if (window.__vjdeckTyping) return window.__vjdeckTyping();
  const log = console.log.bind(console), name = Math.random().toString(36).slice(2);
  const say = isTyping => log('__VJDECK_TYPING__:' + (isTyping ? '+' : '-') + name);
  const buttons = ['button', 'checkbox', 'color', 'file', 'hidden', 'image', 'radio', 'range', 'reset', 'submit'];
  const takesText = element => {
    while (element?.shadowRoot?.activeElement) element = element.shadowRoot.activeElement;
    if (!element || element.disabled || element.readOnly) return false;
    if (element.isContentEditable || ['TEXTAREA', 'SELECT'].includes(element.tagName)) return true;
    if (element.tagName === 'INPUT') return !buttons.includes(element.type);
    return ['textbox', 'searchbox', 'combobox'].includes(element.getAttribute('role'));
  };
  let last = false;
  const report = again => {
    const isTyping = document.hasFocus() && takesText(document.activeElement);
    if (isTyping !== last || again) say(isTyping);
    last = isTyping;
  };
  // The new element has the keyboard only after the event. A key and a click also find what has
  // changed without one, as when the page takes its text away.
  const soon = () => setTimeout(report, 0);
  const leave = () => { last = false; say(false); };
  window.__vjdeckTyping = () => {
    // Each time: a page that writes itself anew loses them. The same one is never there twice.
    for (const type of ['focusin', 'focusout', 'keydown', 'pointerup']) document.addEventListener(type, soon, true);
    for (const type of ['focus', 'blur', 'pageshow']) window.addEventListener(type, soon);
    window.addEventListener('pagehide', leave);
    report(true);
  };
  // Also one that is written anew once it has loaded.
  new MutationObserver(() => window.__vjdeckTyping()).observe(document, { childList: true });
  window.__vjdeckTyping();
})())JS";

class VJDeckSourceClient : public CefClient,
                           public CefRenderHandler,
                           public CefLifeSpanHandler,
                           public CefLoadHandler,
                           public CefDisplayHandler,
                           public CefRequestHandler,
                           public CefContextMenuHandler,
                           public CefJSDialogHandler {
public:
    VJDeckSourceClient(VJDeckCEFSource *source, std::string url, std::string script, int width, int height, float density,
                       bool muted)
        : source_(source), url_(std::move(url)), script_(std::move(script)), width_(width), height_(height),
          density_(density), muted_(muted) {}

    CefRefPtr<CefRenderHandler> GetRenderHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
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
        RunScriptInAllFrames();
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

    void SetFocused(bool focused) {
        focused_ = focused;
        if (browser_) browser_->GetHost()->SetFocus(focused);
    }

    /// Nil until Chromium has made it.
    CefRefPtr<CefBrowser> Browser() { return browser_; }

    // CefLifeSpanHandler

    bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int, const CefString &url, const CefString &,
                       CefLifeSpanHandler::WindowOpenDisposition, bool byUser, const CefPopupFeatures &, CefWindowInfo &,
                       CefRefPtr<CefClient> &, CefBrowserSettings &, CefRefPtr<CefDictionaryValue> &,
                       bool *) override {
        // Only where somebody has just clicked, not from the page's own accord during a show.
        if (byUser && focused_) [Delegate() sourceWantsToOpenURLString:NSStringFrom(url)];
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
        if (focused_) browser->GetHost()->SetFocus(true);
        if (url_ != created_url_) browser->GetMainFrame()->LoadURL(url_);
    }

    void OnBeforeClose(CefRefPtr<CefBrowser>) override {
        g_liveBrowserCount.fetch_sub(1);
        browser_ = nullptr;
    }

    // CefLoadHandler

    void OnLoadStart(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, TransitionType) override {
        frame->ExecuteJavaScript(kTypingScript, frame->GetURL(), 0);
        RunScript(frame);
        if (!frame->IsMain()) return;
        // Chromium applies its own sound setting for the site to each new page, which ends the mute.
        if (muted_) browser->GetHost()->SetAudioMuted(true);
        typing_frames_.clear();
        // At once: a page that stands still may draw only one picture, and it must count.
        [Delegate() sourceDidStart];
    }

    void OnLoadEnd(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, int) override {
        // Again, for a page that has written itself anew while it loaded.
        frame->ExecuteJavaScript(kTypingScript, frame->GetURL(), 0);
        // The frames of a page that one has gone back to do not load again, and have missed what was set since.
        if (frame->IsMain()) RunScriptInAllFrames();
        else RunScript(frame);
    }

    void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, ErrorCode errorCode, const CefString &errorText,
                     const CefString &) override {
        // Aborted: another page took its place, or it was a download.
        if (!frame->IsMain() || errorCode == ERR_ABORTED) return;
        Fail([NSString stringWithUTF8String:errorText.ToString().c_str()]);
    }

    void OnLoadingStateChange(CefRefPtr<CefBrowser>, bool isLoading, bool canGoBack, bool canGoForward) override {
        [Delegate() sourceIsLoading:isLoading canGoBack:canGoBack canGoForward:canGoForward];
    }

    // CefDisplayHandler

    void OnAddressChange(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, const CefString &url) override {
        if (frame->IsMain()) [Delegate() sourceDidMoveToURLString:NSStringFrom(url)];
    }

    void OnTitleChange(CefRefPtr<CefBrowser>, const CefString &title) override {
        [Delegate() sourceDidChangeTitle:NSStringFrom(title)];
    }

    bool OnConsoleMessage(CefRefPtr<CefBrowser>, cef_log_severity_t, const CefString &message, const CefString &, int) override {
        static const std::string kTyping = "__VJDECK_TYPING__:";
        const std::string text = message.ToString();
        if (text.rfind(kTyping, 0) != 0 || text.size() < kTyping.size() + 2) return false;
        // Two frames may say it in either order when the keyboard goes from one to the other.
        const bool was = !typing_frames_.empty();
        const std::string name = text.substr(kTyping.size() + 1);
        if (text[kTyping.size()] == '+') typing_frames_.insert(name);
        else typing_frames_.erase(name);
        if (typing_frames_.empty() == was) [Delegate() sourceIsEditingText:!was];
        return true;
    }

    bool OnTooltip(CefRefPtr<CefBrowser>, CefString &text) override {
        [Delegate() sourceDidChangeToolTip:NSStringFrom(text)];
        return true;
    }

    bool OnCursorChange(CefRefPtr<CefBrowser>, CefCursorHandle cursor, cef_cursor_type_t, const CefCursorInfo &) override {
        [Delegate() sourceDidChangeCursor:(__bridge NSCursor *)cursor ?: NSCursor.arrowCursor];
        return true;
    }

    // CefContextMenuHandler. The rest of Chromium's menu is about a page in a window of its own.

    bool RunContextMenu(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, CefRefPtr<CefContextMenuParams>, CefRefPtr<CefMenuModel> model,
                        CefRefPtr<CefRunContextMenuCallback> callback) override {
        NSMutableArray<NSDictionary<NSString *, id> *> *commands = [NSMutableArray array];
        for (size_t i = 0; i < model->GetCount(); i++) {
            const int command = model->GetCommandIdAt(i);
            const bool isLine = model->GetTypeAt(i) == MENUITEMTYPE_SEPARATOR;
            if (!isLine && (command < MENU_ID_UNDO || command > MENU_ID_SELECT_ALL)) continue;
            if (isLine && (commands.count == 0 || commands.lastObject.count == 0)) continue;
            NSString *title = [NSStringFrom(model->GetLabelAt(i)) stringByReplacingOccurrencesOfString:@"&" withString:@""];
            [commands addObject:isLine ? @{} : @{@"command": @(command), @"title": title, @"enabled": @(model->IsEnabledAt(i))}];
        }
        if (commands.lastObject.count == 0) [commands removeLastObject];
        id<VJDeckCEFSourceDelegate> delegate = Delegate();
        if (commands.count == 0 || !delegate) {
            callback->Cancel();
            return true;
        }
        [delegate sourceOffersCommands:commands choose:^(NSInteger command) {
            if (command < 0) callback->Cancel();
            else callback->Continue((int)command, EVENTFLAG_NONE);
        }];
        return true;
    }

    // CefRequestHandler

    void OnRenderProcessTerminated(CefRefPtr<CefBrowser>, TerminationStatus, int, const CefString &) override {
        Fail(@"The page stopped.");
    }

    // CefJSDialogHandler. Where nobody uses the page none could answer one, and it would wait for that.

    bool OnJSDialog(CefRefPtr<CefBrowser>, const CefString &, JSDialogType type, const CefString &message,
                    const CefString &suggested, CefRefPtr<CefJSDialogCallback> callback, bool &suppress_message) override {
        id<VJDeckCEFSourceDelegate> delegate = focused_ ? Delegate() : nil;
        suppress_message = delegate == nil;
        if (!delegate) return false;
        [delegate sourceAsks:NSStringFrom(message)
                        text:type == JSDIALOGTYPE_PROMPT ? NSStringFrom(suggested) : nil
                   canCancel:type != JSDIALOGTYPE_ALERT
                      answer:^(BOOL isOK, NSString *text) { callback->Continue(isOK, CefString(text.UTF8String ?: "")); }];
        return true;
    }

    void OnResetDialogState(CefRefPtr<CefBrowser>) override { [Delegate() sourceTakesBackItsQuestion]; }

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
        if (!surface) return;
        // Handed on without a copy, as the tabs' mirror does (VJDeckMirrorClient::OnAcceleratedPaint).
        if (type == PET_VIEW) [Delegate() sourceDidDraw:surface];
        else if (is_list_open_) [Delegate() sourceDidDrawList:surface at:list_rect_];
    }

    void OnPopupShow(CefRefPtr<CefBrowser>, bool show) override {
        is_list_open_ = show;
        if (!show) [Delegate() sourceDidDrawList:nil at:NSZeroRect];
    }

    void OnPopupSize(CefRefPtr<CefBrowser>, const CefRect &rect) override { list_rect_ = NSRectFrom(rect); }

    void OnImeCompositionRangeChanged(CefRefPtr<CefBrowser>, const CefRange &, const RectList &bounds) override {
        NSRect all = NSZeroRect;
        for (const CefRect &rect : bounds) all = NSUnionRect(all, NSRectFrom(rect));
        if (!bounds.empty()) [Delegate() sourceDidPlaceComposition:all];
    }

private:
    id<VJDeckCEFSourceDelegate> Delegate() { return source_.delegate; }

    static NSString *NSStringFrom(const CefString &string) {
        return [NSString stringWithUTF8String:string.ToString().c_str()] ?: @"";
    }

    static NSRect NSRectFrom(const CefRect &rect) { return NSMakeRect(rect.x, rect.y, rect.width, rect.height); }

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

    void RunScriptInAllFrames() {
        if (!browser_) return;
        std::vector<CefString> frames;
        browser_->GetFrameIdentifiers(frames);
        for (const CefString &frame : frames) RunScript(browser_->GetFrameByIdentifier(frame));
    }

    void Fail(NSString *reason) {
        [Delegate() sourceDidFail:reason ?: @""];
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
    bool focused_ = false;
    bool closed_ = false;
    bool is_list_open_ = false;
    /// The frames that have a text which typing goes to: one, or two for a moment.
    std::set<std::string> typing_frames_;
    NSRect list_rect_ = NSZeroRect;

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

static uint32_t Modifiers(NSEvent *event) {
    const NSEventModifierFlags flags = event.modifierFlags;
    uint32_t modifiers = 0;
    if (flags & NSEventModifierFlagCapsLock) modifiers |= EVENTFLAG_CAPS_LOCK_ON;
    if (flags & NSEventModifierFlagShift) modifiers |= EVENTFLAG_SHIFT_DOWN;
    if (flags & NSEventModifierFlagControl) modifiers |= EVENTFLAG_CONTROL_DOWN;
    if (flags & NSEventModifierFlagOption) modifiers |= EVENTFLAG_ALT_DOWN;
    if (flags & NSEventModifierFlagCommand) modifiers |= EVENTFLAG_COMMAND_DOWN;
    switch (event.type) {
        case NSEventTypeLeftMouseDown: case NSEventTypeLeftMouseDragged: case NSEventTypeLeftMouseUp:
            modifiers |= EVENTFLAG_LEFT_MOUSE_BUTTON; break;
        case NSEventTypeRightMouseDown: case NSEventTypeRightMouseDragged: case NSEventTypeRightMouseUp:
            modifiers |= EVENTFLAG_RIGHT_MOUSE_BUTTON; break;
        case NSEventTypeOtherMouseDown: case NSEventTypeOtherMouseDragged: case NSEventTypeOtherMouseUp:
            modifiers |= EVENTFLAG_MIDDLE_MOUSE_BUTTON; break;
        case NSEventTypeKeyDown: case NSEventTypeKeyUp:
            if (event.isARepeat) modifiers |= EVENTFLAG_IS_REPEAT;
            if (flags & NSEventModifierFlagNumericPad) modifiers |= EVENTFLAG_IS_KEY_PAD;
            break;
        default: break;
    }
    return modifiers;
}

static CefMouseEvent MouseEvent(NSEvent *event, NSPoint point) {
    CefMouseEvent mouse;
    mouse.x = (int)floor(point.x);
    mouse.y = (int)floor(point.y);
    mouse.modifiers = Modifiers(event);
    return mouse;
}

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
- (void)goBack { if (auto browser = _client->Browser()) browser->GoBack(); }
- (void)goForward { if (auto browser = _client->Browser()) browser->GoForward(); }
- (void)stopLoading { if (auto browser = _client->Browser()) browser->StopLoad(); }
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

// MARK: - Using the page

- (void)setFocused:(BOOL)focused { _client->SetFocused(focused); }

- (void)sendMouse:(NSEvent *)event at:(NSPoint)point {
    CefRefPtr<CefBrowser> browser = _client->Browser();
    if (!browser) return;
    CefRefPtr<CefBrowserHost> host = browser->GetHost();
    const CefMouseEvent mouse = MouseEvent(event, point);
    auto click = [&](cef_mouse_button_type_t button, bool isUp) {
        // More than three count as three, as in Chromium's own view.
        host->SendMouseClickEvent(mouse, button, isUp, (int)MIN(MAX(event.clickCount, 1), 3));
    };
    switch (event.type) {
        case NSEventTypeLeftMouseDown: return click(MBT_LEFT, false);
        case NSEventTypeLeftMouseUp: return click(MBT_LEFT, true);
        case NSEventTypeRightMouseDown: return click(MBT_RIGHT, false);
        case NSEventTypeRightMouseUp: return click(MBT_RIGHT, true);
        case NSEventTypeOtherMouseDown: return click(MBT_MIDDLE, false);
        case NSEventTypeOtherMouseUp: return click(MBT_MIDDLE, true);
        default: return host->SendMouseMoveEvent(mouse, event.type == NSEventTypeMouseExited);
    }
}

- (void)sendScroll:(NSEvent *)event at:(NSPoint)point {
    CefRefPtr<CefBrowser> browser = _client->Browser();
    CGEventRef scroll = event.CGEvent;
    if (!browser || !scroll) return;
    // In points, also for a wheel that turns in lines.
    browser->GetHost()->SendMouseWheelEvent(MouseEvent(event, point),
                                            (int)CGEventGetIntegerValueField(scroll, kCGScrollWheelEventPointDeltaAxis2),
                                            (int)CGEventGetIntegerValueField(scroll, kCGScrollWheelEventPointDeltaAxis1));
}

- (void)sendKey:(NSEvent *)event phase:(VJDeckCEFKeyPhase)phase {
    CefRefPtr<CefBrowser> browser = _client->Browser();
    if (!browser) return;
    CefKeyEvent key;
    switch (phase) {
        case VJDeckCEFKeyPhaseDown: key.type = KEYEVENT_KEYDOWN; break;
        case VJDeckCEFKeyPhaseCharacter: key.type = KEYEVENT_CHAR; break;
        case VJDeckCEFKeyPhaseUp: key.type = KEYEVENT_KEYUP; break;
    }
    if (event.type != NSEventTypeFlagsChanged) {
        if (event.characters.length > 0) key.character = [event.characters characterAtIndex:0];
        NSString *plain = event.charactersIgnoringModifiers;
        if (plain.length > 0) key.unmodified_character = [plain characterAtIndex:0];
    }
    key.native_key_code = event.keyCode;
    key.modifiers = Modifiers(event);
    browser->GetHost()->SendKeyEvent(key);
}

- (void)insertText:(NSString *)text {
    if (auto browser = _client->Browser()) browser->GetHost()->ImeCommitText(StdString(text), CefRange::InvalidRange(), 0);
}

- (void)composeText:(NSString *)text selection:(NSRange)selection {
    CefRefPtr<CefBrowser> browser = _client->Browser();
    if (!browser) return;
    CefCompositionUnderline line;
    line.range = CefRange(0, (uint32_t)text.length);
    line.color = CefColorSetARGB(255, 0, 0, 0);
    line.style = CEF_CUS_SOLID;
    browser->GetHost()->ImeSetComposition(StdString(text), {line}, CefRange::InvalidRange(),
                                          CefRange((uint32_t)selection.location, (uint32_t)NSMaxRange(selection)));
}

- (void)finishComposing { if (auto browser = _client->Browser()) browser->GetHost()->ImeFinishComposingText(false); }
- (void)cancelComposing { if (auto browser = _client->Browser()) browser->GetHost()->ImeCancelComposition(); }

- (void)edit:(VJDeckCEFEdit)edit {
    CefRefPtr<CefBrowser> browser = _client->Browser();
    CefRefPtr<CefFrame> frame = browser ? browser->GetFocusedFrame() : nullptr;
    if (!frame) return;
    switch (edit) {
        case VJDeckCEFEditUndo: return frame->Undo();
        case VJDeckCEFEditRedo: return frame->Redo();
        case VJDeckCEFEditCut: return frame->Cut();
        case VJDeckCEFEditCopy: return frame->Copy();
        case VJDeckCEFEditPaste: return frame->Paste();
        case VJDeckCEFEditDelete: return frame->Delete();
        case VJDeckCEFEditSelectAll: return frame->SelectAll();
    }
}

- (void)runScript:(NSString *)script {
    CefRefPtr<CefBrowser> browser = _client->Browser();
    CefRefPtr<CefFrame> frame = browser ? browser->GetFocusedFrame() : nullptr;
    if (frame) frame->ExecuteJavaScript(StdString(script), frame->GetURL(), 0);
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
- (void)goBack {}
- (void)goForward {}
- (void)stopLoading {}
- (void)resizeToWidth:(NSInteger)width height:(NSInteger)height {}
- (void)setDensity:(float)density {}
- (void)setScript:(NSString *)script {}
- (void)setAudioMuted:(BOOL)muted {}
- (void)setHidden:(BOOL)hidden {}
- (void)draw {}
- (void)close {}
- (void)setFocused:(BOOL)focused {}
- (void)sendMouse:(NSEvent *)event at:(NSPoint)point {}
- (void)sendScroll:(NSEvent *)event at:(NSPoint)point {}
- (void)sendKey:(NSEvent *)event phase:(VJDeckCEFKeyPhase)phase {}
- (void)insertText:(NSString *)text {}
- (void)composeText:(NSString *)text selection:(NSRange)selection {}
- (void)finishComposing {}
- (void)cancelComposing {}
- (void)edit:(VJDeckCEFEdit)edit {}
- (void)runScript:(NSString *)script {}
@end

#endif
