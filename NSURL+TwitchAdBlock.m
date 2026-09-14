#include <Foundation/NSJSONSerialization.h>
#include <Foundation/NSURL.h>
#include <Foundation/NSURLResponse.h>
#import <os/log.h>
#import "NSURL+TwitchAdBlock.h"

typedef NS_ENUM(NSInteger, TWABProxyType) {
    TWABProxyTypeOffline = 0,
    TWABProxyTypeV2      = 1,
    TWABProxyTypePrefix  = 2
};

static NSMutableDictionary<NSString *, NSNumber *> *twab_pingCache;
static dispatch_semaphore_t twab_pingLock;
static dispatch_once_t twab_pingLockOnce;

extern BOOL twab_isMasterPlaylistHost(NSString *host);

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
    NSArray *comps = self.path.pathComponents;
    if (!comps.count || comps.count < 2) {
        return self;
    }
    BOOL isVOD = [comps[1] isEqualToString:@"vod"];
    NSString *playlistItem = [self.lastPathComponent stringByDeletingPathExtension];

    dispatch_once(&twab_pingLockOnce, ^{
        twab_pingLock = dispatch_semaphore_create(1);
        twab_pingCache = [NSMutableDictionary dictionary];
    });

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