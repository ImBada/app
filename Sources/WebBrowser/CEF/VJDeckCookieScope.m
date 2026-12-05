#import "VJDeckCookieScope.h"

#import <arpa/inet.h>

/// Rules parsed from the bundled `effective_tld_names.dat` (Chromium's copy of the Public Suffix
/// List at the bundled CEF's version), IDNA-encoded like the hosts we look up.
@interface VJDeckPublicSuffixRules : NSObject
@property (nonatomic, readonly) NSSet<NSString *> *rules;      // "co.jp", "s3.amazonaws.com"
@property (nonatomic, readonly) NSSet<NSString *> *wildcards;  // "*.ck" stored as "ck"
@property (nonatomic, readonly) NSSet<NSString *> *exceptions; // "!www.ck" stored as "www.ck"
@end

@implementation VJDeckPublicSuffixRules

- (instancetype)initWithText:(NSString *)text {
    if ((self = [super init])) {
        NSMutableSet *rules = [NSMutableSet set];
        NSMutableSet *wildcards = [NSMutableSet set];
        NSMutableSet *exceptions = [NSMutableSet set];
        [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
            // A rule is the first whitespace-delimited token; comments start with "//".
            NSString *trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (trimmed.length == 0 || [trimmed hasPrefix:@"//"]) return;
            NSString *rule = [trimmed componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet].firstObject;
            NSMutableSet *target = rules;
            if ([rule hasPrefix:@"!"]) {
                target = exceptions;
                rule = [rule substringFromIndex:1];
            } else if ([rule hasPrefix:@"*."]) {
                target = wildcards;
                rule = [rule substringFromIndex:2];
            }
            NSString *encoded = [VJDeckPublicSuffixRules encodedDomain:rule];
            if (encoded.length > 0) [target addObject:encoded];
        }];
        _rules = [rules copy];
        _wildcards = [wildcards copy];
        _exceptions = [exceptions copy];
    }
    return self;
}

/// Lowercase ASCII as-is; anything else through Foundation's IDNA encoder ("公司.cn" → "xn--55qx5d.cn").
+ (nullable NSString *)encodedDomain:(NSString *)domain {
    if (domain.length == 0) return nil;
    if ([domain canBeConvertedToEncoding:NSASCIIStringEncoding]) return domain.lowercaseString;
    NSURLComponents *components = [NSURLComponents new];
    components.host = domain;
    return components.encodedHost.lowercaseString;
}

+ (nullable instancetype)shared {
    static VJDeckPublicSuffixRules *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *bundle = [NSBundle bundleForClass:VJDeckPublicSuffixRules.class];
        NSURL *url = [bundle URLForResource:@"effective_tld_names" withExtension:@"dat"];
        NSString *text = url ? [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil] : nil;
        if (text.length > 0) shared = [[VJDeckPublicSuffixRules alloc] initWithText:text];
    });
    return shared;
}

/// Number of trailing labels of `labels` that form the registry, matching Chromium's
/// `registry_controlled_domains` with private registries included: an exception rule wins,
/// otherwise the longest matching rule. Like Chromium, a wildcard rule's own domain is a registry
/// too ("compute.amazonaws.com" for `*.compute.amazonaws.com`), and a host no rule covers (an
/// unknown TLD such as ".local") has no registry: 0 is returned and the host is its own site.
- (NSUInteger)registryLabelCountForLabels:(NSArray<NSString *> *)labels {
    const NSUInteger count = labels.count;
    for (NSUInteger start = 0; start < count; start++) {
        NSString *candidate = [[labels subarrayWithRange:NSMakeRange(start, count - start)] componentsJoinedByString:@"."];
        if ([_exceptions containsObject:candidate]) return count - start - 1;
        if ([_rules containsObject:candidate] || [_wildcards containsObject:candidate]) return count - start;
        if (start + 1 < count) {
            NSString *parent = [[labels subarrayWithRange:NSMakeRange(start + 1, count - start - 1)] componentsJoinedByString:@"."];
            if ([_wildcards containsObject:parent]) return count - start;
        }
    }
    return 0;
}

@end

static BOOL VJDeckIsIPAddress(NSString *host) {
    const char *raw = host.UTF8String;
    if (!raw) return NO;
    struct in_addr v4;
    struct in6_addr v6;
    return inet_pton(AF_INET, raw, &v4) == 1 || inet_pton(AF_INET6, raw, &v6) == 1;
}

@implementation VJDeckCookieScope

+ (void)preloadInBackground {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        (void)[VJDeckPublicSuffixRules shared];
    });
}

+ (NSString *)siteForHost:(NSString *)host {
    NSString *encoded = [VJDeckPublicSuffixRules encodedDomain:host];
    if (encoded.length == 0) return nil;
    if (VJDeckIsIPAddress(encoded)) return encoded;

    NSString *body = encoded;
    NSString *trailingDot = @"";
    if ([body hasSuffix:@"."]) {
        body = [body substringToIndex:body.length - 1];
        trailingDot = @".";
    }
    NSArray<NSString *> *labels = [body componentsSeparatedByString:@"."];
    if (body.length == 0 || [labels containsObject:@""]) return encoded;

    VJDeckPublicSuffixRules *psl = [VJDeckPublicSuffixRules shared];
    if (!psl) return encoded; // No list: every host is its own site, so only exact hosts match.
    const NSUInteger suffixCount = [psl registryLabelCountForLabels:labels];
    // Unknown TLD, or the host itself is a registry: it has no registrable domain.
    if (suffixCount == 0 || suffixCount >= labels.count) return encoded;
    NSRange registrable = NSMakeRange(labels.count - suffixCount - 1, suffixCount + 1);
    return [[[labels subarrayWithRange:registrable] componentsJoinedByString:@"."]
        stringByAppendingString:trailingDot];
}

+ (BOOL)shouldReplayCookiesForTargetURL:(NSString *)targetURL pageOriginURL:(NSString *)pageOriginURL {
    if (targetURL.length == 0 || pageOriginURL.length == 0) return NO;
    NSURL *target = [NSURL URLWithString:targetURL];
    NSURL *page = [NSURL URLWithString:pageOriginURL];
    if (!target || !page) return NO;

    NSString *scheme = target.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) ||
        ![scheme isEqualToString:page.scheme.lowercaseString]) {
        return NO;
    }
    NSString *targetSite = [self siteForHost:target.host ?: @""];
    NSString *pageSite = [self siteForHost:page.host ?: @""];
    return targetSite.length > 0 && [targetSite isEqualToString:pageSite];
}

@end
