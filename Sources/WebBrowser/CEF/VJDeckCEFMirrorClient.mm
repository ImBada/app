// The Web Browser is Apple silicon only (WebBrowserFeature): an Intel build leaves CEF out.
#if defined(__arm64__)

#import "VJDeckCEFMirrorClient.h"

namespace vjdeck::cef {

void VJDeckMirrorClient::UpdateSize(int width, int height) {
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

void VJDeckMirrorClient::Shutdown() {
    closed_.store(true);
    CloseMirror();
}

void VJDeckMirrorClient::CloseMirror() {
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

bool VJDeckMirrorClient::OnBeforePopup(CefRefPtr<CefBrowser> browser,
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
                                       bool *no_javascript_access) {
    return true;
}

void VJDeckMirrorClient::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
    g_liveBrowserCount.fetch_add(1);
    WakeMessagePumpHeartbeat();
    if (closed_.load()) {
        if (browser->GetHost()) browser->GetHost()->CloseBrowser(true);
        return;
    }
    // A force close can run OnBeforeClose synchronously, which takes `mutex_`: close a replaced
    // mirror only after releasing the lock (it deadlocked the main thread when held).
    CefRefPtr<CefBrowser> replaced;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (browser_ && browser_.get() != browser.get()) {
            replaced = browser_;
        }
        browser_ = browser;
    }
    if (replaced && replaced->GetHost()) {
        replaced->GetHost()->CloseBrowser(true);
    }
    if (browser && browser->GetHost()) {
        browser->GetHost()->WasResized();
    }
}

void VJDeckMirrorClient::OnBeforeClose(CefRefPtr<CefBrowser> browser) {
    g_liveBrowserCount.fetch_sub(1);
    std::lock_guard<std::mutex> lock(mutex_);
    if (browser_.get() == browser.get()) {
        browser_ = nullptr;
    }
}

void VJDeckMirrorClient::GetViewRect(CefRefPtr<CefBrowser> browser, CefRect &rect) {
    std::lock_guard<std::mutex> lock(mutex_);
    rect = CefRect(0, 0, width_, height_);
}

bool VJDeckMirrorClient::GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo &screen_info) {
    // Force 1.0x pixel density so 1920x1080 video renders an exact 1920x1080 IOSurface (no 2x Retina bloat).
    screen_info.device_scale_factor = 1.0f;
    CefRect rect;
    GetViewRect(browser, rect);
    screen_info.rect = rect;
    screen_info.available_rect = rect;
    return true;
}

void VJDeckMirrorClient::OnPaint(CefRefPtr<CefBrowser> browser,
                                 PaintElementType type,
                                 const RectList &dirtyRects,
                                 const void *buffer,
                                 int width,
                                 int height) {
    // Zero-copy path uses OnAcceleratedPaint exclusively.
}

void VJDeckMirrorClient::OnAcceleratedPaint(CefRefPtr<CefBrowser> browser,
                                            PaintElementType type,
                                            const RectList &dirtyRects,
                                            const CefAcceleratedPaintInfo &info) {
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
        if (is_preview_atlas_) {
            [del cefTab:tab_id_ didReceivePreviewAtlasIOSurface:surface];
        } else {
            [del cefTab:tab_id_ didReceiveZeroCopyIOSurface:surface];
        }
    }
}

} // namespace vjdeck::cef

#endif
