#import "VJDeckMediaPageIdentity.h"

@implementation VJDeckMediaPageIdentity

+ (BOOL)isTrackingQueryName:(NSString *)name {
    static NSSet<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = [NSSet setWithArray:@[
            // Niconico (related / recommendation links)
            @"rf", @"rp", @"ra", @"ref",
            // Generic campaign and click IDs
            @"ref_src", @"ref_url", @"fbclid", @"gclid", @"dclid", @"gbraid", @"wbraid",
            @"msclkid", @"yclid", @"igshid", @"mc_cid", @"mc_eid",
            // YouTube share / player context
            @"si", @"feature", @"pp",
            // Bilibili share / source context
            @"spm_id_from", @"vd_source", @"from_spmid", @"share_source", @"share_medium",
            @"share_plat", @"share_session_id", @"share_tag", @"share_from", @"unique_k",
        ]];
    });
    NSString *lower = name.lowercaseString;
    return [lower hasPrefix:@"utm_"] || [names containsObject:lower];
}

+ (BOOL)isSameMediaPage:(NSString *)oldURL newURL:(NSString *)newURL {
    NSURLComponents *previous = [NSURLComponents componentsWithString:oldURL];
    NSURLComponents *next = [NSURLComponents componentsWithString:newURL];
    if (!previous || !next) return [oldURL isEqualToString:newURL];
    previous.fragment = nil;
    next.fragment = nil;
    if ([previous.string isEqualToString:next.string]) return YES;

    NSString *previousScheme = previous.scheme.lowercaseString ?: @"";
    NSString *previousHost = previous.host.lowercaseString ?: @"";
    if (![previousScheme isEqualToString:(next.scheme.lowercaseString ?: @"")] ||
        ![previousHost isEqualToString:(next.host.lowercaseString ?: @"")] ||
        !((previous.port == nil && next.port == nil) || [previous.port isEqual:next.port]) ||
        ![previous.percentEncodedPath isEqualToString:next.percentEncodedPath]) {
        return NO;
    }

    // Remove the next URL's items from the previous one; what is left must be tracking items only.
    NSMutableArray<NSURLQueryItem *> *remaining = [(previous.queryItems ?: @[]) mutableCopy];
    for (NSURLQueryItem *item in next.queryItems ?: @[]) {
        const NSUInteger index = [remaining indexOfObject:item];
        if (index == NSNotFound) return NO;
        [remaining removeObjectAtIndex:index];
    }
    if (remaining.count == 0) return NO; // Reordered or re-encoded items: a new page, as before.
    for (NSURLQueryItem *item in remaining) {
        if (![self isTrackingQueryName:item.name]) return NO;
    }
    return YES;
}

@end
