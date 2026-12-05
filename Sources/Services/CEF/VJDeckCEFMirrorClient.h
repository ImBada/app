#pragma once

#import "VJDeckCEFInternal.h"

namespace vjdeck::cef {

// MARK: - Hidden OSR Shared-Texture Mirror Client (exact raw <video>/<canvas> IOSurface)

class VJDeckMirrorClient : public CefClient,
                           public CefRenderHandler,
                           public CefLifeSpanHandler {
public:
    VJDeckMirrorClient(NSUUID *tabID,
                       __weak id<VJDeckCEFTabDelegate> delegate,
                       bool isPreviewAtlas = false)
        : tab_id_(tabID),
          delegate_(delegate),
          is_preview_atlas_(isPreviewAtlas),
          width_(isPreviewAtlas ? 528 : 1280),
          height_(isPreviewAtlas ? 148 : 720) {}

    void UpdateSize(int width, int height);

    /// Permanent close (tab closing): unlike CloseMirror() on navigation, a mirror that finishes
    /// creating afterwards is closed immediately.
    void Shutdown();

    void CloseMirror();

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
                       bool *no_javascript_access) override;

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override;

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;

    void GetViewRect(CefRefPtr<CefBrowser> browser, CefRect &rect) override;

    bool GetScreenInfo(CefRefPtr<CefBrowser> browser, CefScreenInfo &screen_info) override;

    void OnPaint(CefRefPtr<CefBrowser> browser,
                 PaintElementType type,
                 const RectList &dirtyRects,
                 const void *buffer,
                 int width,
                 int height) override;

    void OnAcceleratedPaint(CefRefPtr<CefBrowser> browser,
                            PaintElementType type,
                            const RectList &dirtyRects,
                            const CefAcceleratedPaintInfo &info) override;

private:
    NSUUID *tab_id_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    bool is_preview_atlas_ = false;
    std::mutex mutex_;
    CefRefPtr<CefBrowser> browser_;
    int width_ = 1280;
    int height_ = 720;
    std::atomic<bool> closed_{false};

    IMPLEMENT_REFCOUNTING(VJDeckMirrorClient);
};

} // namespace vjdeck::cef
