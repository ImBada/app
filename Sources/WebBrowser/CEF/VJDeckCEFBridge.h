#import <AppKit/AppKit.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>

NS_ASSUME_NONNULL_BEGIN

@protocol VJDeckCEFTabDelegate <NSObject>
- (void)cefTab:(NSUUID *)tabID
didUpdateLoading:(BOOL)isLoading
     canGoBack:(BOOL)canGoBack
  canGoForward:(BOOL)canGoForward;
/// The main frame's address changed. `documentLoad` is YES when a new document committed (CEF's
/// `OnLoadStart` ran for it just before) and `transitionType` is then that load's
/// `cef_transition_type_t` (see VJDeckCEFTransitionType.h). NO means the page changed its address
/// itself: a fragment, `pushState` or `replaceState`.
- (void)cefTab:(NSUUID *)tabID
  didUpdateURL:(NSString *)urlString
  documentLoad:(BOOL)documentLoad
transitionType:(uint32_t)transitionType;  // the load's, or for a same-document change the committed entry's
- (void)cefTab:(NSUUID *)tabID didUpdateTitle:(NSString *)title;
- (void)cefTab:(NSUUID *)tabID didUpdateFaviconURLs:(NSArray<NSString *> *)urls;
- (void)cefTab:(NSUUID *)tabID didUpdateProgress:(double)progress;
- (void)cefTabDidStartNavigation:(NSUUID *)tabID;
- (void)cefTabDidFinishNavigation:(NSUUID *)tabID;
/// A main-frame load failed (other than `ERR_ABORTED`). `failedURL` is the address that failed.
- (void)cefTab:(NSUUID *)tabID
didFailNavigationWithError:(NSString *)errorDescription
     failedURL:(NSString *)failedURL
   afterCommit:(BOOL)afterCommit;  // the committed document's own load failed (not a new navigation)
- (void)cefTab:(NSUUID *)tabID didReceiveTrackerPayload:(NSDictionary<NSString *, id> *)payload;
- (void)cefTab:(NSUUID *)tabID didRequestOpenPopupURL:(NSString *)urlString;
/// Called synchronously on the main thread for a ⌘ key event the page did not handle. Return YES
/// when the event is a window shortcut so it does not reach the main menu. Perform the command only
/// when `perform` is YES (once per key press), and after this call returns.
- (BOOL)cefTab:(NSUUID *)tabID handleKeyEquivalent:(NSEvent *)event perform:(BOOL)perform;
/// Delivered synchronously from CEF `OnAcceleratedPaint` on the CEF UI thread (the main thread under
/// `external_message_pump`) for zero-copy Metal/CVPixelBuffer handoff. The surface is CEF's pooled
/// shared texture, used past the callback on purpose (see OnAcceleratedPaint in the bridge).
/// Implementations must tolerate being called off the main thread.
- (void)cefTab:(NSUUID *)tabID didReceiveZeroCopyIOSurface:(IOSurfaceRef)surface;
/// A frame of the tab's active <video> from the engine export (VJDeck's CEF build), delivered on
/// CEF's capture thread, never the main thread. The pixel buffer (IOSurface-backed) is BGRA or
/// the decoder's own NV12 picture, and may change from frame to frame. It carries the frame lease:
/// Chromium reuses the buffer only after the last reference is released, so keep only the latest frames. `captureTimestamp` (microseconds since the export's first frame) follows the
/// display grid of the compositor that drew the frame. Must return quickly.
- (void)cefTab:(NSUUID *)tabID
    didReceiveExportedVideoFrame:(CVPixelBufferRef)pixelBuffer
                captureTimestamp:(int64_t)captureTimestamp;
/// Delivered synchronously from CEF `OnAcceleratedPaint` for the on-demand multi-source preview
/// atlas popup (`__vjdeck_preview_atlas`).
- (void)cefTab:(NSUUID *)tabID didReceivePreviewAtlasIOSurface:(IOSurfaceRef)surface;
/// Delivered on the main thread when CEF observes a completed HLS (`.m3u8`) or DASH (`.mpd`)
/// manifest response in this tab, along with safe replay headers (Referer, Origin, etc.).
- (void)cefTab:(NSUUID *)tabID
didObserveMediaManifest:(NSData *)body
           url:(NSString *)urlString
      mimeType:(NSString *)mimeType
       headers:(NSDictionary<NSString *, NSString *> *)headers;
/// Delivered on the main thread when CEF observes a completed Bilibili play-info JSON response
/// (HTTP 200 from `https://api.bilibili.com/.../playurl`) in this tab, under the manifests' size
/// cap. A navigation drops it like a manifest, but counted from the response rather than the
/// request (Bilibili requests it right as its SPA address changes).
- (void)cefTab:(NSUUID *)tabID didObserveBilibiliPlayInfo:(NSData *)body url:(NSString *)urlString;
@end

typedef NS_OPTIONS(NSUInteger, VJDeckCEFBrowsingData) {
    VJDeckCEFBrowsingDataCookies = 1 << 0,
    /// Chromium's HTTP and code caches.
    VJDeckCEFBrowsingDataCache = 1 << 1,
};

@interface VJDeckCEFRuntime : NSObject
+ (BOOL)ensureInitialized;
+ (BOOL)isInitialized;
/// True while a CEF task runs on the main thread (inside CefDoMessageLoopWork). Quitting from there,
/// e.g. Cmd+Q forwarded from a focused web page, must be deferred until the work returns.
+ (BOOL)isRunningMessageLoopWork;
+ (void)shutdown;
/// Where Chromium keeps its disk cache: the ~/Library/Caches counterpart of the profile directory.
+ (nullable NSURL *)diskCacheDirectoryURL;
/// Deletes the Web Browser's cookies and/or disk cache. While Chromium is running this goes through
/// Chromium; otherwise the files are removed directly. `completion` runs on the main thread with NO
/// when any requested part failed. Call on the main thread.
+ (void)clearBrowsingData:(VJDeckCEFBrowsingData)dataTypes
               completion:(void (^)(BOOL success))completion
    NS_SWIFT_NAME(clearBrowsingData(_:completion:));
@end

@interface VJDeckCEFTabController : NSObject
@property (nonatomic, readonly) NSUUID *tabID;
@property (nonatomic, readonly) NSView *containerView;
/// YES when the window's first responder is this tab's web page.
@property (nonatomic, readonly) BOOL pageHasKeyboardFocus;

- (instancetype)initWithTabID:(NSUUID *)tabID
                   initialURL:(NSString *)initialURL
                trackerScript:(NSString *)trackerScript
                     delegate:(id<VJDeckCEFTabDelegate>)delegate;

- (void)loadURLString:(NSString *)urlString;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)stopLoading;
- (void)evaluateJavaScript:(NSString *)script;
- (void)setAudioMuted:(BOOL)muted;
- (void)updateMirrorWidth:(NSInteger)width height:(NSInteger)height;
- (void)updatePreviewAtlasWidth:(NSInteger)width height:(NSInteger)height;
- (void)setPreviewAtlasAllowed:(BOOL)allowed;
/// Whether a Deck, the selected tab or a source preview shows this tab. The engine video export
/// runs only while it does (hidden tabs then hold no capture buffers). Default NO.
- (void)setVideoExportDemanded:(BOOL)demanded;
/// Gives keyboard focus to the web page (no-op until the browser view exists).
- (void)focusPage;
/// Fetches an http(s) URL purely into RAM using this tab's Chromium request context.
/// Passes `UR_FLAG_DISABLE_CACHE | UR_FLAG_STOP_ON_REDIRECT | UR_FLAG_NO_RETRY_ON_5XX`
/// without `UR_FLAG_ALLOW_STORED_CREDENTIALS` so zero bytes are written to disk and `Set-Cookie`
/// responses are never persisted. Requests that are same-site with `pageOriginURL` (schemeful, per
/// the bundled Public Suffix List; see `VJDeckCookieScope`) receive a read-only snapshot of live
/// cookies from Chromium's cookie store; cross-site requests receive none. Cross-origin hops strip
/// `Authorization` / `Origin`. Cancels immediately if Content-Length or received bytes exceed `maxBytes`, or
/// after `timeoutSeconds` if > 0. Returns a token that can be passed to `-cancelInMemoryFetch:`.
/// Completion always runs once.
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
                                              int64_t expectedTotalBytes))completion;
- (void)cancelInMemoryFetch:(NSUUID *)token;
- (void)close;
@end

/// A web page that effects show over the picture (`FXPageModel`): a browser without a window, drawn on
/// a transparent background. It starts hidden. Main thread only, as are its blocks.
@interface VJDeckCEFSource : NSObject
/// The page has drawn a picture, premultiplied BGRA. The browser draws into this surface again two or
/// three pictures on, even while it is held.
@property (nonatomic, copy, nullable) void (^onDraw)(IOSurfaceRef surface);
/// Another page has taken the place of the one before.
@property (nonatomic, copy, nullable) void (^onStart)(void);
/// The page could not be loaded, or its process ended, with the reason.
@property (nonatomic, copy, nullable) void (^onFail)(NSString *reason);

/// `script` runs in each page as it starts and once it has loaded. `density` is the number of device
/// pixels for a CSS pixel. Nil when Chromium cannot start.
- (nullable instancetype)initWithURLString:(NSString *)urlString
                                    script:(NSString *)script
                                     width:(NSInteger)width
                                    height:(NSInteger)height
                                   density:(float)density
                                     muted:(BOOL)muted;
- (void)loadURLString:(NSString *)urlString;
- (void)reload;
- (void)resizeToWidth:(NSInteger)width height:(NSInteger)height;
- (void)setDensity:(float)density;
/// Also runs it in the page that is there.
- (void)setScript:(NSString *)script;
- (void)setAudioMuted:(BOOL)muted;
/// A hidden page goes on running and draws nothing.
- (void)setHidden:(BOOL)hidden;
/// Has the page draw its next frame. One on which nothing has changed draws none.
- (void)draw;
- (void)close;
@end

NS_ASSUME_NONNULL_END
