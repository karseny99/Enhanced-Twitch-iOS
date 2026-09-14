#include <Foundation/NSJSONSerialization.h>
#include <Foundation/NSURL.h>
#include <Foundation/NSURLResponse.h>
#import <os/log.h>
#import "NSURL+TwitchAdBlock.h"

// Per-proxy Luminous-V1 verdict cache. Keyed by "scheme://host:port" so
// multi-proxy fallback lists don't thrash a single cache slot — the old
// implementation overwrote the slot on every ping and re-pinged every
// proxy on every master playlist request.
static NSMutableDictionary<NSString *, NSNumber *> *twab_pingCache;
static dispatch_semaphore_t twab_pingLock;
static dispatch_once_t twab_pingLockOnce;

// Build a Basic auth header value from a proxy URL's user:pass. Returns nil
// when the URL has no credentials. NSURLSession (unlike browsers'
// XMLHttpRequest) doesn't auto-apply user:pass from a URL — we have to
// inject it explicitly or the proxy returns 407.
NSString *twab_basicAuthHeader(NSURL *url) {
    if (!url.user.length) return nil;
    NSString *raw = [NSString stringWithFormat:@"%@:%@", url.user, url.password ?: @""];
    NSData *data = [raw dataUsingEncoding:NSUTF8StringEncoding];
    return [NSString stringWithFormat:@"Basic %@", [data base64EncodedStringWithOptions:0]];
}

static NSInteger twab_performPing(NSURL *url, NSString *authHeader) {
    __block NSInteger code = -1;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 3.0;
    if (authHeader) [req setValue:authHeader forHTTPHeaderField:@"Authorization"];

    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if ([response isKindOfClass:NSHTTPURLResponse.class]) {
            code = ((NSHTTPURLResponse *)response).statusCode;
        }
        dispatch_semaphore_signal(sem);
    }] resume];

    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3500 * NSEC_PER_MSEC));
    return code;
}

@implementation NSURL (TwitchAdBlock)

- (NSURL *)twab_URLWithPrefixProxyString:(NSString *)proxyPrefix {
    if (!twab_isMasterPlaylistHost(self.host) || !proxyPrefix.length) {
        return self;
    }

    NSArray *comps = self.path.pathComponents;
    BOOL isVOD = (comps.count >= 2 && [comps[1] isEqualToString:@"vod"]);

    NSURLComponents *targetComps = [NSURLComponents componentsWithURL:self resolvingAgainstBaseURL:NO];
    
    if (!isVOD && targetComps.queryItems.count) {
        NSMutableArray *filtered = [NSMutableArray array];
        for (NSURLQueryItem *item in targetComps.queryItems) {
            if (![item.name isEqualToString:@"token"] && ![item.name isEqualToString:@"sig"]) {
                [filtered addObject:item];
            }
        }
        targetComps.queryItems = filtered.count ? filtered : nil;
    }

    NSString *cleanTargetURL = targetComps.URL.absoluteString;
    if (!cleanTargetURL.length) return self;

    NSString *base = [proxyPrefix hasSuffix:@"/"] ? proxyPrefix : [proxyPrefix stringByAppendingString:@"/"];
    NSString *fullURLString = [base stringByAppendingString:cleanTargetURL];

    return [NSURL URLWithString:fullURLString] ?: self;
}

- (NSURL *)twab_URLWithProxyURL:(NSURL *)proxyURL {
  // Keep log args short — usher URLs carry massive query strings that
  // overflow os_log's message buffer and cause adjacent log lines to be
  // dropped (we lost ping diagnostics this way in earlier builds).
  // os_log(OS_LOG_DEFAULT, "[TWAB-Proxy] enter host=%{public}@ proxyHost=%{public}@:%{public}@", self.host ?: @"?", proxyURL.host ?: @"?", proxyURL.port ?: @0);
    NSArray *comps = self.path.pathComponents;
    if (!comps.count || comps.count < 2) {
    // os_log(OS_LOG_DEFAULT, "[TWAB-Proxy] early-return: path<2 components path=%{public}@", self.path ?: @"(nil)");
        return self;
    }
    BOOL isVOD = [comps[1] isEqualToString:@"vod"];
    NSString *playlistItem = [self.lastPathComponent stringByDeletingPathExtension];

    dispatch_once(&twab_pingLockOnce, ^{
        twab_pingLock = dispatch_semaphore_create(1);
        twab_pingCache = [NSMutableDictionary dictionary];
    });

  // Key the cache on scheme://host:port — credentials and path don't affect
  // whether the proxy speaks Luminous V1.
    NSString *cacheKey = [NSString stringWithFormat:@"%@://%@:%@",
                          proxyURL.scheme ?: @"http",
                          proxyURL.host ?: @"?",
                          proxyURL.port ?: ([proxyURL.scheme isEqualToString:@"https"] ? @443 : @80)];

    dispatch_semaphore_wait(twab_pingLock, DISPATCH_TIME_FOREVER);
    NSNumber *cached = twab_pingCache[cacheKey];
    dispatch_semaphore_signal(twab_pingLock);

    TWABProxyType proxyType = TWABProxyTypeOffline;

    if (cached != nil) {
        proxyType = (TWABProxyType)cached.integerValue;
    } else {
        NSString *auth = twab_basicAuthHeader(proxyURL);
        
        NSURL *v2PingURL = [proxyURL URLByAppendingPathComponent:@"ping"];
        NSInteger v2Status = twab_performPing(v2PingURL, auth);

        if (v2Status == 200) {
            proxyType = TWABProxyTypeV2;
            os_log(OS_LOG_DEFAULT, "[TWAB-Proxy] %{public}@ -> Detected V2 Proxy (status 200)", cacheKey);
        } else {
            NSString *base = [proxyURL.absoluteString hasSuffix:@"/"] ? proxyURL.absoluteString : [proxyURL.absoluteString stringByAppendingString:@"/"];
            NSURL *prefixPingURL = [NSURL URLWithString:[base stringByAppendingString:@"https://www.google.com"]];
            NSInteger prefixStatus = twab_performPing(prefixPingURL, auth);

            if (prefixStatus > 0) {
                proxyType = TWABProxyTypePrefix;
                os_log(OS_LOG_DEFAULT, "[TWAB-Proxy] %{public}@ -> Detected Prefix Proxy (status %ld)", cacheKey, (long)prefixStatus);
            } else {
                proxyType = TWABProxyTypeOffline;
                os_log_error(OS_LOG_DEFAULT, "[TWAB-Proxy] %{public}@ -> Proxy Offline/Unreachable", cacheKey);
            }
        }

        dispatch_semaphore_wait(twab_pingLock, DISPATCH_TIME_FOREVER);
        twab_pingCache[cacheKey] = @(proxyType);
        dispatch_semaphore_signal(twab_pingLock);
    }

    if (proxyType == TWABProxyTypeV2) {
        NSString *playlistType = isVOD ? @"vod" : @"playlist";

    // Build the playlist URL fragment in the ttv-lol-pro V2 format:
    //   <streamId>.m3u8?<query>
    // The full query string is preserved (allow_source, fast_bread, etc.)
    // so the proxy can negotiate the same HLS variants. For live playlists
    // (not VOD), token + sig are stripped first — the proxy fetches a
    // fresh playlist on the user's behalf and doesn't need the user's auth
    // token (this is both a privacy and an ad-evasion measure: the
    // ad-bearing token stays out of the proxy hop).
        NSString *queryString = self.query ?: @"";

        if (!isVOD && queryString.length) {
            NSURLComponents *qcomps = [NSURLComponents new];
            qcomps.percentEncodedQuery = queryString;
            NSMutableArray *items = qcomps.queryItems.mutableCopy ?: [NSMutableArray array];
            [items filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURLQueryItem *item, NSDictionary *bindings) {
                return ![item.name isEqualToString:@"token"] && ![item.name isEqualToString:@"sig"];
            }]];
            qcomps.queryItems = items.count ? items : nil;
            queryString = qcomps.percentEncodedQuery ?: @"";
        }

        NSString *fragment = queryString.length
            ? [NSString stringWithFormat:@"%@.m3u8?%@", playlistItem, queryString]
            : [NSString stringWithFormat:@"%@.m3u8", playlistItem];

    // Mimic JavaScript encodeURIComponent: encode everything except
    // alphanumerics and -_.~ (which are URI unreserved chars).
    // URLPathAllowedCharacterSet would leave / unencoded, breaking the
    // proxy's URL parsing.
        NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
        [allowed addCharactersInString:@"-_.~"];
        NSString *encoded = [fragment stringByAddingPercentEncodingWithAllowedCharacters:allowed];

        NSString *proxyStr = proxyURL.absoluteString;
        if (![proxyStr hasSuffix:@"/"]) proxyStr = [proxyStr stringByAppendingString:@"/"];
        
        NSString *fullURLString = [NSString stringWithFormat:@"%@%@/%@", proxyStr, playlistType, encoded];
        return [NSURL URLWithString:fullURLString] ?: self;
    } 
    else if (proxyType == TWABProxyTypePrefix) {
        return [self twab_URLWithPrefixProxyString:proxyURL.absoluteString];
    }

    return self;
}

@end