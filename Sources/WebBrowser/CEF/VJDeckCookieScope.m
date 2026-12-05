#import "VJDeckCookieScope.h"

static NSInteger VJDeckEffectivePort(NSURL *url) {
    if (url.port != nil) return url.port.integerValue;
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"http"]) return 80;
    if ([scheme isEqualToString:@"https"]) return 443;
    return -1;
}

static NSString *VJDeckCanonicalHost(NSString *host) {
    NSString *lower = host.lowercaseString;
    // A fully qualified name ("www.example.com.") reaches the same host.
    while ([lower hasSuffix:@"."]) {
        lower = [lower substringToIndex:lower.length - 1];
    }
    return lower;
}

@implementation VJDeckCookieScope

+ (VJDeckCookieScopeMode)modeForTargetURL:(NSString *)targetURL
                            pageOriginURL:(NSString *)pageOriginURL {
    if (targetURL.length == 0 || pageOriginURL.length == 0) return VJDeckCookieScopeModeNone;
    NSURL *target = [NSURL URLWithString:targetURL];
    NSURL *page = [NSURL URLWithString:pageOriginURL];
    if (!target || !page) return VJDeckCookieScopeModeNone;

    NSString *targetScheme = target.scheme.lowercaseString;
    NSString *pageScheme = page.scheme.lowercaseString;
    if (!([targetScheme isEqualToString:@"http"] || [targetScheme isEqualToString:@"https"]) ||
        ![targetScheme isEqualToString:pageScheme]) {
        return VJDeckCookieScopeModeNone;
    }
    NSString *targetHost = VJDeckCanonicalHost(target.host ?: @"");
    NSString *pageHost = VJDeckCanonicalHost(page.host ?: @"");
    if (targetHost.length == 0 || pageHost.length == 0) return VJDeckCookieScopeModeNone;

    if ([targetHost isEqualToString:pageHost] &&
        VJDeckEffectivePort(target) == VJDeckEffectivePort(page) &&
        VJDeckEffectivePort(target) >= 0) {
        return VJDeckCookieScopeModeAll;
    }
    return VJDeckCookieScopeModePageDomainCookies;
}

+ (BOOL)cookieDomain:(NSString *)cookieDomain coversPageHost:(NSString *)pageHost {
    if (![cookieDomain hasPrefix:@"."]) return NO;
    NSString *domain = VJDeckCanonicalHost([cookieDomain substringFromIndex:1]);
    NSString *host = VJDeckCanonicalHost(pageHost);
    // A bare label ("localhost", "com") is never a shared registrable domain.
    if (domain.length == 0 || host.length == 0 || ![domain containsString:@"."]) return NO;
    if ([host isEqualToString:domain]) return YES;
    return [host hasSuffix:[@"." stringByAppendingString:domain]];
}

@end
