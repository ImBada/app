#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>

NS_ASSUME_NONNULL_BEGIN

@protocol VJDeckCEFTabDelegate <NSObject>
- (void)cefTab:(NSUUID *)tabID
didUpdateLoading:(BOOL)isLoading
     canGoBack:(BOOL)canGoBack
  canGoForward:(BOOL)canGoForward;
- (void)cefTab:(NSUUID *)tabID didUpdateURL:(NSString *)urlString;
- (void)cefTab:(NSUUID *)tabID didUpdateTitle:(NSString *)title;
- (void)cefTab:(NSUUID *)tabID didUpdateFaviconURLs:(NSArray<NSString *> *)urls;
- (void)cefTab:(NSUUID *)tabID didUpdateProgress:(double)progress;
- (void)cefTabDidStartNavigation:(NSUUID *)tabID;
- (void)cefTabDidFinishNavigation:(NSUUID *)tabID;
- (void)cefTab:(NSUUID *)tabID didFailNavigationWithError:(NSString *)errorDescription;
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
@end

@interface VJDeckCEFRuntime : NSObject
+ (BOOL)ensureInitialized;
+ (BOOL)isInitialized;
/// True while a CEF task runs on the main thread (inside CefDoMessageLoopWork). Quitting from there,
/// e.g. Cmd+Q forwarded from a focused web page, must be deferred until the work returns.
+ (BOOL)isRunningMessageLoopWork;
+ (void)shutdown;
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
/// Gives keyboard focus to the web page (no-op until the browser view exists).
- (void)focusPage;
- (void)close;
@end

NS_ASSUME_NONNULL_END
