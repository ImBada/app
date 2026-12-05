#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Decides whether an in-memory fetch may replay the live cookies Chromium holds for its URL,
/// relative to the page that asked for it. Mirrors Chromium's schemeful same-site rule using the
/// bundled copy of Chromium's Public Suffix List (ICANN and private sections, as `SchemefulSite`).
/// Pure Foundation so the rule is unit-testable without CEF.
@interface VJDeckCookieScope : NSObject

/// Reads and parses the suffix list on a background queue, so the first cookie decision does not
/// do it on CEF's IO thread. Safe to call repeatedly.
+ (void)preloadInBackground;

/// YES when both URLs are http(s) with the same scheme and the same site, e.g. a Niconico HLS key
/// on `delivery.domand.nicovideo.jp` for a page on `www.nicovideo.jp`. Cross-site requests get no
/// cookies, and their cookies are never even looked up.
+ (BOOL)shouldReplayCookiesForTargetURL:(NSString *)targetURL
                          pageOriginURL:(nullable NSString *)pageOriginURL;

/// The host's registrable domain (eTLD+1), or the host itself when it has none (an IP address, a
/// public suffix or wildcard-rule domain, a single label, an unknown TLD). Lowercased,
/// IDNA-encoded; a trailing dot is kept, as Chromium treats "example.com." as a different site from
/// "example.com". nil for an empty or malformed host.
+ (nullable NSString *)siteForHost:(NSString *)host;

@end

NS_ASSUME_NONNULL_END
