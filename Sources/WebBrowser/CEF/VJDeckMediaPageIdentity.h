#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Whether an address change still shows the same video. Shared by CEF's navigation generation
/// (which drops manifest responses from an earlier page) and the Swift tab state (CUE point,
/// observed manifests, waveform), so both make the same call. Pure Foundation for unit tests.
@interface VJDeckMediaPageIdentity : NSObject

/// YES when `newURL` is `oldURL` at most without its fragment or without some tracking query
/// items (same scheme, host, port and path; every other query item unchanged). Niconico's
/// related-video links push `?rf=…&rp=…&ra=…` and strip it with `history.replaceState` after the
/// player already fetched the new video's manifests. Removing any other item (e.g. Bilibili's
/// `?p=2` going back to the default part) can select another video, so it is a new page.
+ (BOOL)isSameMediaPage:(NSString *)oldURL newURL:(NSString *)newURL;

/// YES for query names that only record where a visit came from (`utm_*`, `fbclid`, `rf`, …).
+ (BOOL)isTrackingQueryName:(NSString *)name;

@end

NS_ASSUME_NONNULL_END
