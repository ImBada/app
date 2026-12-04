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
- (void)cefTab:(NSUUID *)tabID didUpdateProgress:(double)progress;
- (void)cefTabDidStartNavigation:(NSUUID *)tabID;
- (void)cefTabDidFinishNavigation:(NSUUID *)tabID;
- (void)cefTab:(NSUUID *)tabID didFailNavigationWithError:(NSString *)errorDescription;
- (void)cefTab:(NSUUID *)tabID didReceiveTrackerPayload:(NSDictionary<NSString *, id> *)payload;
- (void)cefTab:(NSUUID *)tabID didRequestOpenPopupURL:(NSString *)urlString;
/// Delivered synchronously from CEF `OnAcceleratedPaint` on the CEF UI thread (the main thread under
/// `external_message_pump`) for zero-copy Metal/CVPixelBuffer handoff. Implementations must tolerate
/// being called off the main thread.
- (void)cefTab:(NSUUID *)tabID didReceiveZeroCopyIOSurface:(IOSurfaceRef)surface;
@end

@interface VJDeckCEFRuntime : NSObject
+ (BOOL)ensureInitialized;
+ (BOOL)isInitialized;
+ (void)shutdown;
@end

@interface VJDeckCEFTabController : NSObject
@property (nonatomic, readonly) NSUUID *tabID;
@property (nonatomic, readonly) NSView *containerView;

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
- (void)close;
@end

NS_ASSUME_NONNULL_END
