#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Which of a target URL's live cookies an in-memory fetch may replay, relative to the page that
/// asked for it. Pure Foundation so the rule is unit-testable without CEF.
typedef NS_ENUM(NSInteger, VJDeckCookieScopeMode) {
    /// Different site (or scheme): send no cookies.
    VJDeckCookieScopeModeNone = 0,
    /// Exact same origin as the page: every cookie Chromium would send to the URL.
    VJDeckCookieScopeModeAll = 1,
    /// Same scheme, different host: only domain cookies whose Domain also covers the page host.
    VJDeckCookieScopeModePageDomainCookies = 2,
};

@interface VJDeckCookieScope : NSObject

+ (VJDeckCookieScopeMode)modeForTargetURL:(NSString *)targetURL
                            pageOriginURL:(nullable NSString *)pageOriginURL;

/// YES when `cookieDomain` is a domain cookie (Chromium's canonical leading dot, e.g.
/// ".nicovideo.jp") whose domain also domain-matches `pageHost` (e.g. "www.nicovideo.jp").
/// Chromium never stores a domain cookie on a public suffix, so a match proves the page host and
/// the request host (which `VisitUrlCookies` already matched) share a registrable domain; no
/// public-suffix list is needed. Host-only cookies (no leading dot) never qualify.
+ (BOOL)cookieDomain:(NSString *)cookieDomain coversPageHost:(NSString *)pageHost;

@end

NS_ASSUME_NONNULL_END
