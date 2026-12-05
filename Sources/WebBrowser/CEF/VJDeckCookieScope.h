#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Decides whether an in-memory fetch may replay the live cookies Chromium holds for its URL,
/// relative to the page that asked for it. Mirrors Chromium's schemeful same-site rule using the
/// bundled Public Suffix List (ICANN and private sections, as Chromium's `SchemefulSite` uses).
/// Pure Foundation so the rule is unit-testable without CEF.
@interface VJDeckCookieScope : NSObject

/// YES when both URLs are http(s) with the same scheme and the same site, e.g. a Niconico HLS key
/// on `delivery.domand.nicovideo.jp` for a page on `www.nicovideo.jp`. Cross-site requests get no
/// cookies, and their cookies are never even looked up.
+ (BOOL)shouldReplayCookiesForTargetURL:(NSString *)targetURL
                          pageOriginURL:(nullable NSString *)pageOriginURL;

/// The host's registrable domain (eTLD+1), or the host itself when it has none (an IP address, a
/// public suffix, a single label). Lowercased, IDNA-encoded; a trailing dot is kept, as Chromium
/// treats "example.com." as a different site from "example.com". nil for an empty or malformed host.
+ (nullable NSString *)siteForHost:(NSString *)host;

@end

NS_ASSUME_NONNULL_END
