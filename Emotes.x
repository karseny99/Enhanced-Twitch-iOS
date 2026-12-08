// TwitchAdBlock — third-party emote injection (7TV / BTTV / FFZ).
//
// Architecture:
//   1. Hook NSURLSessionWebSocketTask.receiveMessageWithCompletionHandler:
//      For each incoming IRC frame, parse the message body for words in our
//      emote map and inject synthetic emote IDs into the `emotes=`
//      tag. Twitch's KMP parser sees these as native emote ranges and
//      produces EmoteTokens.
//
//   2. Hook __NSURLSessionLocal.dataTaskWithRequest:
//      When Twitch fetches https://static-cdn.jtvnw.net/emoticons/v(1|2)/{N}/...
//      where {N} is one of our synthetic IDs, rewrite the URL to the real
//      7TV/BTTV/FFZ CDN.
//
//   3. Per-channel emote loading: when we first see a ROOMSTATE or PRIVMSG
//      with a new `room-id=`, kick off async fetches against the 7TV, BTTV,
//      and FFZ public APIs. Globals are loaded once at startup. Per-channel
//      sets are tracked in an LRU (capped at TWAB_MAX_ROOMS); when a room
//      is evicted, its first-write-wins emote entries are removed too.
//      Globals (TWAB_GLOBAL_ROOM) are never evicted.
//

// In order to show custom emotes in outgoing messages we can
// add them into native sets. Implemented logic will inject emotes in 
// gql "ChannelEmotes" response, specifically in channel follower list 
// (you have to be the channel follower to use them)     
// 
// Since "ChannelEmotes" gql response does not contain
// room-id we don't know which emote set needs to be injected
// So for now there is two implemented ways to solve that using NSURLSession hook:
// - store room-id in global var for each "ChannelEmotes" query
// - ask gql to include room-id in response 
// 
// First approach works well but actually it's a race condition
// Second approach requires replacing native persisted query
// with raw one. It won't work if Twitch changes the response schema
// Second approach is used by default

#define TWAB_USE_RAW_GQL_QUERY 1

#import <Foundation/Foundation.h>
#import <stdatomic.h>

#import <ImageIO/CGImageSource.h>
#import <ImageIO/CGImageProperties.h>
#import <MobileCoreServices/MobileCoreServices.h>

#import "Emotes.h"
#import "SettingsKeys.h"
#import "NSURL+TwitchAdBlock.h"
#import "NSData+TwitchAdBlock.h"
#import "NSURLSession+TwitchAdBlock.h"

// Forward declarations for host matchers defined in Tweak.x — needed by
// the consolidated __NSURLSessionLocal hook below.
extern BOOL twab_isAdHost(NSString *host);
extern BOOL twab_isPlaylistHost(NSString *host);
extern BOOL twab_isMasterPlaylistHost(NSString *host);
extern BOOL twab_isExternalPlayback(void);  // Cast/AirPlay — skip proxy rewrite

extern NSUserDefaults *tweakDefaults;

@class TWABAutocompleteContext;
extern TWABAutocompleteContext *activeContext;

// ─── Emote registry ─────────────────────────────────────────────────────────

NSString *const kTwitchBypassSuffix = @" \U000E0000";
NSString *LastSentMessage = nil;

static void twab_fetchNetworkEmotesForRoom(NSString *room, void (^completion)(void));

NSString *const TWAB_GLOBAL_ROOM = @"__global__";
static const NSUInteger kMaxCachedRooms = 10;

static NSString *twab_lastRequestedEmoteID = nil;
static NSLock *twab_emoteLock = nil;

static NSString *currentActiveRoomId = nil;

static __attribute__((constructor)) void twab_emoteCardInit() {
    twab_emoteLock = [[NSLock alloc] init];
}

static NSDictionary *GQLCachedHeaders = nil;

dispatch_queue_t twab_emoteQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.level3tjg.twitchadblock.emotes",
                                  DISPATCH_QUEUE_CONCURRENT);
    });
    return q;
}

NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSDictionary *> *> *twab_roomEmotesStorage(void) {
    static NSMutableDictionary *storage = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        storage = [NSMutableDictionary dictionary];
    });
    return storage;
}

static NSMutableDictionary<NSString *, NSDictionary *> *twab_byFakeId(void) {
    static NSMutableDictionary *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [NSMutableDictionary dictionary]; });
    return m;
}

static NSMutableArray<NSString *> *twab_lruRooms(void) {
    static NSMutableArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = [NSMutableArray array]; });
    return a;
}

void twab_touchRoomInLRU(NSString *roomId) {
    if (!roomId.length || [roomId isEqualToString:TWAB_GLOBAL_ROOM]) return;
    
    NSMutableArray *lru = twab_lruRooms();
    [lru removeObject:roomId];
    [lru addObject:roomId];
    
    NSMutableDictionary *storage = twab_roomEmotesStorage();
    NSMutableDictionary *byFake = twab_byFakeId();
    
    while (lru.count > kMaxCachedRooms) {
        NSString *evicted = lru.firstObject;
        [lru removeObjectAtIndex:0];
        
        NSDictionary *evictedWords = storage[evicted];
        if (evictedWords) {
            for (NSDictionary *entry in evictedWords.allValues) {
                NSString *fakeId = entry[@"fake"];
                if (fakeId) [byFake removeObjectForKey:fakeId];
            }
        }
        
        [storage removeObjectForKey:evicted];
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] Evicted room=%{public}@", evicted);
    }
}


// - Integer used for fakeId is quite difficult to sync with caching
// and injecting to ChannelEmote sets so they are replaced with
// deterministic format - emotesv2_{provider}_{realId}_{roomId}
// 
// - Tried to use shorter format of fakeId - {provider}_{realId}_{roomId} 
// but client shows emotes in a worse way than it was 
// when integer was used, so I tried to use emotesv2 prefix 
// as new native emotes does and it worked fine
static NSString *twab_makeFakeId(NSString *provider, NSString *realId, NSString* roomId) {
    if (!provider.length || !realId.length || !roomId.length) return nil;
    return [NSString stringWithFormat:@"emotesv2_%@_%@_%@", provider, realId, roomId];
}

static BOOL twab_parseFakeEmoteID(NSString *fullId,
                                  NSString **outProvider,
                                  NSString **outEmoteId,
                                  NSString **outChannelId) {
    if (![fullId hasPrefix:@"emotesv2_"]) return NO;

    NSArray<NSString *> *parts = [fullId componentsSeparatedByString:@"_"];
    if (parts.count < 4) return NO;

    if (outProvider)  *outProvider = parts[1];
    if (outEmoteId)   *outEmoteId = parts[2];

    if (outChannelId) {
        *outChannelId = [[parts subarrayWithRange:NSMakeRange(3, parts.count - 3)]
                         componentsJoinedByString:@"_"];
    }

    return YES;
}

// Register an emote word -> (provider, realId, animated, room). Allocates a
// synthetic id and updates all indexes atomically.
// `room` of nil means "global" — never evicted. 
// The `animated` flag drives format selection in twab_rewriteEmoteURL —
// animated emotes need .gif on 7TV (only GIF carries animation in the
// renderer); static emotes need .webp (some 7TV emotes lack a GIF
// variant entirely and .gif would 404).
static void twab_registerEmote(NSString *word, NSString *provider,
                               NSString *realId, NSString *room,
                               BOOL animated) {
    if (!word.length || !provider.length || !realId.length) return;
    NSString *roomId = room.length ? room : TWAB_GLOBAL_ROOM;
    
    dispatch_barrier_async(twab_emoteQueue(), ^{
        NSMutableDictionary *storage = twab_roomEmotesStorage();
        
        NSMutableDictionary *roomWords = storage[roomId];
        if (!roomWords) {
            roomWords = [NSMutableDictionary dictionary];
            storage[roomId] = roomWords;
        }
        
        twab_touchRoomInLRU(roomId);
        
        NSString *fakeId = twab_makeFakeId(provider, realId, roomId);

        NSDictionary *entry = @{
            @"provider": provider,
            @"id": realId,
            @"fake": fakeId,
            @"word": word,
            @"room": roomId,
            @"animated": @(animated)
        };
        
        roomWords[word] = entry;
        twab_byFakeId()[fakeId] = entry; 
    });
}

static NSString *twab_fakeIdForWord(NSString *word, NSString *roomId) {
    if (!word) return nil;
    
    __block NSString *fakeId = nil;
    dispatch_sync(twab_emoteQueue(), ^{
        NSMutableDictionary *storage = twab_roomEmotesStorage();
        
        if (roomId) {
            NSDictionary *roomWords = storage[roomId];
            if (roomWords && roomWords[word]) {
                fakeId = roomWords[word][@"fake"];
                return;
            }
        }
        
        NSDictionary *globalWords = storage[TWAB_GLOBAL_ROOM];
        if (globalWords && globalWords[word]) {
            fakeId = globalWords[word][@"fake"];
        }
    });
    
    return fakeId;
}

static NSDictionary *twab_entryForFakeId(NSString *fakeId) {
    __block NSDictionary *result = nil;
    dispatch_sync(twab_emoteQueue(), ^{
        result = twab_byFakeId()[fakeId];
    });
    return result;
}

// ─── ChannelName registry ───────────────────────────────────────────────────

static NSMutableDictionary<NSString *, NSString *> *twab_channelNames = nil;

static void twab_cacheChannelName(NSString *channelId, NSString *displayName) {
    if (!channelId || !displayName) return;
    dispatch_sync(twab_emoteQueue(), ^{
        /**
         * Prevent unlimited growth 
         * 
         * actually it will work badly 
         * because twitch caches 'UserIdentity' response
         * so likely there won't be secondary query 
         * and cache will be empty
         * 
         * but whaaaaateeeeever 
         */
        if (twab_channelNames.count > 1000) {
            [twab_channelNames removeAllObjects];
        }
        twab_channelNames[channelId] = displayName;
    });
}

static NSString *twab_getChannelName(NSString *channelId) {
    if (!channelId || [channelId isEqualToString:TWAB_GLOBAL_ROOM]) return @"Global";
    __block NSString *name = nil;
    dispatch_sync(twab_emoteQueue(), ^{
        name = twab_channelNames[channelId];
    });
    return name ?: channelId;
}

// ─── Emote loaders ──────────────────────────────────────────────────────────

// Loader helpers are deliberately defensive — third-party JSON shapes can
// drift without notice. Every container access is type-guarded so a
// surprise null/array/string at any level fails the request rather than
// crashing the chat thread.

// Current custom emote load process
// 0. GQL query with "operationName":"ChannelEmotes" triggers emote set loading 
// 1. Load room's emote set if there is a local one for room-id
// 2. Prefetch custom cdns if there is no local file
// 3. (If local file exists) Launch background task to check if there are changes in emote sets
// 4. (If local file exists) Update local file or pass
// 5. Save cache file

// Get path to emote's cache by room id
static NSString *twab_cachePathForRoom(NSString *roomId) {
    if (!roomId.length) return nil;
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *cachesDir = paths.firstObject;
    NSString *fileName = [NSString stringWithFormat:@"twab_room_cache_%@.plist", roomId];
    return [cachesDir stringByAppendingPathComponent:fileName];
}

// Save emote's cache by room id
static void twab_saveRoomCache(NSString *roomId) {
    if (!roomId.length) return;
    
    dispatch_async(twab_emoteQueue(), ^{
        NSMutableDictionary *storage = twab_roomEmotesStorage();
        NSDictionary *roomWords = storage[roomId];
        if (!roomWords || roomWords.count == 0) return;
        
        NSString *path = twab_cachePathForRoom(roomId);
        if (path) {
            BOOL success = [roomWords writeToFile:path atomically:YES];
            if (success) {
                os_log(OS_LOG_DEFAULT, "[TWAB-Emote] Successfully dumped cache for room=%{public}@ (%lu emotes)", roomId, (unsigned long)roomWords.count);
            }
        }
    });
}

// Update file's modification time
// so the cache cleanup can sort correctly
static void twab_touchCacheFile(NSString *filePath) {
    if (!filePath.length) return;
    NSDictionary *attrs = @{NSFileModificationDate: [NSDate date]};
    [[NSFileManager defaultManager] setAttributes:attrs ofItemAtPath:filePath error:nil];
}


// Load emote's cache by room id
static BOOL twab_loadRoomCacheSync(NSString *roomId) {
    if (!roomId.length) return NO;
    NSString *path = twab_cachePathForRoom(roomId);
    NSDictionary *cachedData = [NSDictionary dictionaryWithContentsOfFile:path];
    
    if (!cachedData || cachedData.count == 0) return NO;
    
    for (NSString *word in cachedData) {
        NSDictionary *entry = cachedData[word];
        if (!entry) continue;
        
        NSString *provider = entry[@"provider"];
        NSString *realId   = entry[@"id"];
        BOOL animated      = [entry[@"animated"] boolValue];

        twab_registerEmote(word, provider, realId, roomId, animated);
    }
    
    os_log(OS_LOG_DEFAULT, "[TWAB-Emote] Loaded %lu emotes from cache for room=%{public}@", (unsigned long)cachedData.count, roomId);
    twab_touchCacheFile(path); 
    return YES;
}

// Called once at startup
// Deletes the room's emote cache if more than 30 days have passed since last usage
// or there are more than 50 cached rooms already
static void CleanupEmoteCache(void) {
    dispatch_async(twab_emoteQueue(), ^{

        NSFileManager *fm = [NSFileManager defaultManager];

        NSString *cachesDir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        NSURL *cachesURL = [NSURL fileURLWithPath:cachesDir isDirectory:YES];

        NSError *error = nil;
        NSArray<NSURL *> *allFiles = [fm contentsOfDirectoryAtURL:cachesURL
                                    includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                                                        options:NSDirectoryEnumerationSkipsHiddenFiles
                                                            error:&error];

        NSPredicate *roomCachePredicate = [NSPredicate predicateWithBlock:^BOOL(NSURL *fileURL, NSDictionary *bindings) {
            NSString *fileName = fileURL.lastPathComponent;
            return [fileName hasPrefix:@"twab_room_cache_"] && [fileName hasSuffix:@".plist"];
        }];
        NSArray<NSURL *> *files = [allFiles filteredArrayUsingPredicate:roomCachePredicate];

        if (!files || files.count == 0) return;

        NSDate *expirationDate = [NSDate dateWithTimeIntervalSinceNow:-(30 * 24 * 60 * 60)];

        NSMutableArray<NSURL *> *sortedFiles = [files mutableCopy];
        [sortedFiles sortUsingComparator:^NSComparisonResult(NSURL *url1, NSURL *url2) {
            NSDate *d1, *d2;
            [url1 getResourceValue:&d1 forKey:NSURLContentModificationDateKey error:nil];
            [url2 getResourceValue:&d2 forKey:NSURLContentModificationDateKey error:nil];
            return [d2 compare:d1]; 
        }];

        const NSUInteger kMaxRoomsLimit = 50;

        for (NSUInteger i = 0; i < sortedFiles.count; i++) {
            NSURL *fileURL = sortedFiles[i];
            NSDate *modDate = nil;
            [fileURL getResourceValue:&modDate forKey:NSURLContentModificationDateKey error:nil];

            BOOL isTooOld = modDate && ([modDate compare:expirationDate] == NSOrderedAscending);
            BOOL isOverCapacity = (i >= kMaxRoomsLimit);

            if (isTooOld || isOverCapacity) {
                os_log(OS_LOG_DEFAULT, "[TWAB-Storage] Removing cache file (too old or over cap), file=%{public}@", fileURL);
                [fm removeItemAtURL:fileURL error:nil];
            }
        }
    });
}


static NSDictionary *twab_makeEmoteFingerprint(NSDictionary *words) {
    if (!words || words.count == 0) return @{};
    
    NSMutableDictionary *fp = [NSMutableDictionary dictionaryWithCapacity:words.count];
    [words enumerateKeysAndObjectsUsingBlock:^(NSString *word, NSDictionary *entry, BOOL *stop) {
        if (entry[@"id"]) fp[word] = entry[@"id"];
    }];
    return fp;
}

static NSMutableSet *twab_activeSyncRooms(void) {
    static NSMutableSet *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSMutableSet set];
    });
    return set;
}

static void twab_syncAndVerifyEmoteCache(NSString *room) {
    if (!room.length) return;

    NSMutableSet *activeSyncs = twab_activeSyncRooms();
    if ([activeSyncs containsObject:room]) {
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] Sync already in progress for room=%{public}@, skipping", room);
        return;
    }
    [activeSyncs addObject:room];

    NSDictionary *storage = twab_roomEmotesStorage();
    NSDictionary *cachedSnapshot = [storage[room] copy];

    os_log(OS_LOG_DEFAULT, "[TWAB-Emote] Starting background network sync for room=%{public}@", room);

    twab_fetchNetworkEmotesForRoom(room, ^{
        NSDictionary *currentWords = storage[room];

        if (!cachedSnapshot || cachedSnapshot.count == 0) {
            twab_saveRoomCache(room);
            os_log(OS_LOG_DEFAULT, "[TWAB-Emote] Initial cache created & saved for room=%{public}@", room);
        } else {
            NSDictionary *oldFp = twab_makeEmoteFingerprint(cachedSnapshot);
            NSDictionary *newFp = twab_makeEmoteFingerprint(currentWords);

            if (![oldFp isEqualToDictionary:newFp]) {
                twab_saveRoomCache(room);
                os_log(OS_LOG_DEFAULT, "[TWAB-Emote] Emotes updated from network, saved new cache for room=%{public}@", room);
            } else {
                os_log(OS_LOG_DEFAULT, "[TWAB-Emote] Network emotes identical to cache, skipping disk write for room=%{public}@", room);
            }
        }

        [activeSyncs removeObject:room];
    });
}

static NSString *twab_urlWithProxy(NSString *urlString) {
    id enabledObj = [tweakDefaults objectForKey:TWABKeyEmotesProxyEnabled];
    BOOL isProxyActive = enabledObj ? [enabledObj boolValue] : YES;
    
    if (!isProxyActive) return urlString;
    
    NSString *proxyURL = [tweakDefaults stringForKey:TWABKeyEmotesProxyUrl];
    if (proxyURL.length == 0) {
        proxyURL = TWAB_DEFAULT_EMOTE_PROXY;
    }
    
    if ([proxyURL hasSuffix:@"/"]) {
        return [NSString stringWithFormat:@"%@%@", proxyURL, urlString];
    }
    return [NSString stringWithFormat:@"%@/%@", proxyURL, urlString];
}

static void twab_load7TVSet(NSString *url, NSString *room, void (^completion)(void)) {
    NSURL *requestURL = [NSURL URLWithString:url];
    if (!requestURL) {
        if (completion) completion();
        return;
    }
    
    [[NSURLSession.sharedSession dataTaskWithURL:[NSURL URLWithString:url]
                completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
    @try {
        if (e || !d) {
            os_log_error(OS_LOG_DEFAULT, "[TWAB-Emote] 7TV fetch failed url=%{public}@ err=%{public}@",
                         url, e.localizedDescription);
            return;
        }
        id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![j isKindOfClass:NSDictionary.class]) return;
        id set = j[@"emote_set"];  // /users/twitch wraps in emote_set
        if (![set isKindOfClass:NSDictionary.class]) set = j;
        id emotes = set[@"emotes"];
        if (![emotes isKindOfClass:NSArray.class]) return;
        NSUInteger n = 0;
        for (id em in emotes) {
            if (![em isKindOfClass:NSDictionary.class]) continue;
            NSString *name = em[@"name"];
            NSString *eid = em[@"id"];
            // animated flag lives at em.data.animated (7TV v3). Falls
            // back to NO if missing — safer to under-animate than to
            // request a non-existent .gif and render blank.
            BOOL animated = NO;
            id data = em[@"data"];
            if ([data isKindOfClass:NSDictionary.class]) {
                id a = ((NSDictionary *)data)[@"animated"];
                if ([a isKindOfClass:NSNumber.class]) animated = [a boolValue];
            }
            if ([name isKindOfClass:NSString.class] && name.length &&
                [eid isKindOfClass:NSString.class] && eid.length) {
                twab_registerEmote(name, @"7tv", eid, room, animated);
                n++;
            }
        }
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] 7TV +%lu %{public}@", (unsigned long)n, url);
    } @finally {
        if (completion) completion();
    }
    }] resume];
}

static void twab_loadBTTVChannel(NSString *roomId, NSString *urlString, void (^completion)(void)) {
    NSURL *requestURL = [NSURL URLWithString:urlString];
    if (!requestURL) {
        if (completion) completion();
        return;
    }

    if (!roomId.length || !urlString.length) return;

    NSURL *url = [NSURL URLWithString:urlString];

    [[NSURLSession.sharedSession dataTaskWithURL:url
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        @try {        
            if (e || !d) {
                os_log_error(OS_LOG_DEFAULT,
                            "[TWAB-Emote] BTTV channel fetch failed room=%{public}@ err=%{public}@",
                            roomId, e.localizedDescription);
                return;
            }

            id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if (![j isKindOfClass:NSDictionary.class]) return;

            NSUInteger n = 0;

            for (NSString *key in @[ @"channelEmotes", @"sharedEmotes" ]) {
                id arr = j[key];
                if (![arr isKindOfClass:NSArray.class]) continue;

                for (id em in arr) {
                    if (![em isKindOfClass:NSDictionary.class]) continue;

                    NSString *code = em[@"code"];
                    NSString *eid = em[@"id"];
                    NSString *imgType = em[@"imageType"];

                    BOOL animated = [imgType isKindOfClass:NSString.class] &&
                                    [imgType isEqualToString:@"gif"];

                    if ([code isKindOfClass:NSString.class] && code.length &&
                        [eid isKindOfClass:NSString.class] && eid.length) {
                        twab_registerEmote(code, @"bttv", eid, roomId, animated);
                        n++;
                    }
                }
            }
            os_log(OS_LOG_DEFAULT, "[TWAB-Emote] BTTV +%lu %{public}@", (unsigned long)n, url);
        } @finally {
            if (completion) completion();
        }
    }] resume];
}

static void twab_loadBTTVGlobal(NSString *urlString) {
    if (!urlString.length) return;

    NSURL *url = [NSURL URLWithString:urlString];

    [[NSURLSession.sharedSession dataTaskWithURL:url
                              completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (e || !d) {
            os_log_error(OS_LOG_DEFAULT,
                         "[TWAB-Emote] BTTV global fetch failed err=%{public}@",
                         e.localizedDescription);
            return;
        }

        id list = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![list isKindOfClass:NSArray.class]) return;

        NSUInteger n = 0;

        for (id em in list) {
            if (![em isKindOfClass:NSDictionary.class]) continue;

            NSString *code = em[@"code"];
            NSString *eid = em[@"id"];
            NSString *imgType = em[@"imageType"];

            BOOL animated = [imgType isKindOfClass:NSString.class] &&
                            [imgType isEqualToString:@"gif"];

            if ([code isKindOfClass:NSString.class] && code.length &&
                [eid isKindOfClass:NSString.class] && eid.length) {
                twab_registerEmote(code, @"bttv", eid, nil, animated);
                n++;
            }
        }
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] BTTV: Loaded +%lu global emotes", (unsigned long)n);
    }] resume];
}

static void twab_loadFFZSet(NSString *url, NSString *room, void(^completion)(BOOL success)) {
    if (!url.length) {
        if (completion) completion(NO);
        return;
    }

    os_log(OS_LOG_DEFAULT, "[TWAB-Emote] FFZ: Fetching room=%{public}@ url=%{public}@", room ?: @"GLOBAL", url);

    [[NSURLSession.sharedSession dataTaskWithURL:[NSURL URLWithString:url]
                            completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (e || !d) {
            os_log_error(OS_LOG_DEFAULT, "[TWAB-Emote] FFZ: Fetch failed url=%{public}@ err=%{public}@", url, e.localizedDescription);
            if (completion) completion(NO);
            return;
        }

        NSHTTPURLResponse *httpResp = [r isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)r : nil;
        if (httpResp && httpResp.statusCode != 200) {
            os_log_error(OS_LOG_DEFAULT, "[TWAB-Emote] FFZ: HTTP status %ld for url=%{public}@", (long)httpResp.statusCode, url);
            if (completion) completion(NO);
            return;
        }

        NSError *jsonError = nil;
        id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:&jsonError];
        if (!j) {
            os_log_error(OS_LOG_DEFAULT, "[TWAB-Emote] FFZ: Invalid JSON for url=%{public}@ err=%{public}@", url, jsonError.localizedDescription);
            if (completion) completion(NO);
            return;
        }

        // BTTV Cache (NSArray)
        if ([j isKindOfClass:NSArray.class]) {
            NSArray *arr = (NSArray *)j;
            NSUInteger n = 0;
            for (id em in arr) {
                if (![em isKindOfClass:NSDictionary.class]) continue;

                NSString *name = em[@"code"]; 
                NSNumber *idNum = em[@"id"];
                id animatedVal = em[@"animated"];
                BOOL animated = NO;
                if ([animatedVal isKindOfClass:NSNumber.class]) {
                    animated = [animatedVal boolValue];
                } else if ([animatedVal isKindOfClass:NSDictionary.class]) {
                    animated = ((NSDictionary *)animatedVal).count > 0;
                }

                if ([name isKindOfClass:NSString.class] && name.length && [idNum isKindOfClass:NSNumber.class]) {
                    twab_registerEmote(name, @"ffz", idNum.stringValue, room, animated);
                    n++;
                }
            }
            os_log(OS_LOG_DEFAULT, "[TWAB-Emote] FFZ (BTTV Cache): Loaded +%lu emotes for room=%{public}@", (unsigned long)n, room ?: @"GLOBAL");
            if (completion) completion(YES);
            return;
        }

        // FFZ (NSDictionary)
        if ([j isKindOfClass:NSDictionary.class]) {
            id sets = j[@"sets"];
            if (![sets isKindOfClass:NSDictionary.class]) {
                os_log_error(OS_LOG_DEFAULT, "[TWAB-Emote] FFZ: 'sets' missing or invalid for url=%{public}@", url);
                if (completion) completion(NO);
                return;
            }

            NSUInteger n = 0;
            for (NSString *setKey in sets) {
                id setVal = sets[setKey];
                if (![setVal isKindOfClass:NSDictionary.class]) continue;

                id arr = setVal[@"emoticons"];
                if (![arr isKindOfClass:NSArray.class]) continue;

                for (id em in arr) {
                    if (![em isKindOfClass:NSDictionary.class]) continue;

                    NSString *name = em[@"name"]; 
                    NSNumber *idNum = em[@"id"];
                    id animatedDict = em[@"animated"];
                    BOOL animated = [animatedDict isKindOfClass:NSDictionary.class] && ((NSDictionary *)animatedDict).count > 0;

                    if ([name isKindOfClass:NSString.class] && name.length && [idNum isKindOfClass:NSNumber.class]) {
                        twab_registerEmote(name, @"ffz", idNum.stringValue, room, animated);
                        n++;
                    }
                }
            }
            os_log(OS_LOG_DEFAULT, "[TWAB-Emote] FFZ (Native): Loaded +%lu emotes for room=%{public}@", (unsigned long)n, room ?: @"GLOBAL");
            if (completion) completion(YES);
            return;
        }

        if (completion) completion(NO);
    }] resume];
}

// Fetch global emote sets — called once at startup.
static void twab_loadGlobalEmotes(void) {
    NSString *sevenTVURL = twab_urlWithProxy(@"https://7tv.io/v3/emote-sets/global");
    NSString *bttvURL    = twab_urlWithProxy(@"https://api.betterttv.net/3/cached/emotes/global");
    
    NSString *ffzURL      = twab_urlWithProxy(@"https://api.betterttv.net/3/cached/frankerfacez/emotes/global");
    NSString *ffzFallback = twab_urlWithProxy(@"https://api.frankerfacez.com/v1/set/global");

    twab_load7TVSet(sevenTVURL, nil, nil);
    twab_loadBTTVGlobal(bttvURL);
    
    twab_loadFFZSet(ffzURL, nil, ^(BOOL success) {
        if (!success) {
            twab_loadFFZSet(ffzFallback, nil, nil);
        }
    });
}

static void twab_fetchNetworkEmotesForRoom(NSString *room, void (^completion)(void)) {
    if (!room.length) {
        if (completion) completion();
        return;
    }

    dispatch_group_t group = dispatch_group_create();

    NSString *sevenTVURL  = twab_urlWithProxy([NSString stringWithFormat:@"https://7tv.io/v3/users/twitch/%@", room]);
    NSString *bttvURL     = twab_urlWithProxy([NSString stringWithFormat:@"https://api.betterttv.net/3/cached/users/twitch/%@", room]);
    NSString *ffzURL      = twab_urlWithProxy([NSString stringWithFormat:@"https://api.betterttv.net/3/cached/frankerfacez/users/twitch/%@", room]);
    NSString *ffzFallback = twab_urlWithProxy([NSString stringWithFormat:@"https://api.frankerfacez.com/v1/room/id/%@", room]);

    // 7TV
    dispatch_group_enter(group);
    twab_load7TVSet(sevenTVURL, room, ^{
        dispatch_group_leave(group);
    });

    // BTTV
    dispatch_group_enter(group);
    twab_loadBTTVChannel(room, bttvURL, ^{
        dispatch_group_leave(group);
    });

    // FFZ (bttv cache -> ffz)
    dispatch_group_enter(group);
    twab_loadFFZSet(ffzURL, room, ^(BOOL success) {
        if (!success) {
            twab_loadFFZSet(ffzFallback, room, ^(BOOL fallbackSuccess) {
                dispatch_group_leave(group);
            });
        } else {
            dispatch_group_leave(group);
        }
    });

    dispatch_group_notify(group, twab_emoteQueue(), ^{
        if (completion) completion();
    });
}

// Fetch channel-specific emote sets for a given Twitch room id. Fully async —
// never blocks the WebSocket thread, even on the seen-room check. Touches
// the LRU and may evict the oldest channel(s) past the cap.
void twab_loadChannelEmotes(NSString *roomId) {
    if (!roomId.length) return;

    NSString *room = [roomId copy];

    dispatch_barrier_async(twab_emoteQueue(), ^{
        NSMutableDictionary *storage = twab_roomEmotesStorage();

        if (storage[room] != nil) {
            twab_touchRoomInLRU(room);
            return;
        }

        storage[room] = [NSMutableDictionary dictionary];
        twab_touchRoomInLRU(room);
        
        os_log(OS_LOG_DEFAULT, "[TWAB-Emote] loading channel room=%{public}@", room);

        BOOL hasCache = twab_loadRoomCacheSync(room);
        // NSDictionary *cachedSnapshot = nil;
        
        if (hasCache) {
            os_log(OS_LOG_DEFAULT, "[TWAB-Emote] emote set loaded from cache, room=%{public}@", room);
            dispatch_async(twab_emoteQueue(), ^{
                twab_syncAndVerifyEmoteCache(roomId);
            });
        
        } else {
            twab_fetchNetworkEmotesForRoom(room, ^{
                twab_saveRoomCache(room);
                os_log(OS_LOG_DEFAULT, "[TWAB-Emote] Network fetch finished, saved initial cache for room=%{public}@", room);
            });
        }
    });
}

// Clear every emote registry and re-fetch the global sets. Channel sets
// re-load lazily on the next ROOMSTATE/PRIVMSG for each room (twab_injectIRCEmotes
// calls twab_loadChannelEmotes on every PRIVMSG, and loadedRooms is now empty,
// so the current channel repopulates within a message or two). Non-static so
// the settings "Reload Emotes" action can call it. Safe from any thread —
// all mutation happens under the emote queue's barrier.
void twab_reloadEmotes(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        activeContext = nil;
    });

    dispatch_barrier_async(twab_emoteQueue(), ^{
        [twab_byFakeId() removeAllObjects];
        [twab_lruRooms() removeAllObjects];
        // os_log(OS_LOG_DEFAULT, "[TWAB-Emote] registry cleared by user reload");
    });
    // Re-fetch globals off the barrier — twab_loadGlobalEmotes only kicks off
    // async URL tasks, and each registration takes its own barrier.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        twab_loadGlobalEmotes();
    });
}

// ─── URL redirect ───────────────────────────────────────────────────────────

// Single source of truth for the CDN URL format used by a given emote.
// Both the hot-path URL rewrite (twab_rewriteEmoteURL) and the background
// prefetcher (twab_prefetchEmoteImage) call into this so the two paths
// can't drift.
//
// Format selection: Twitch's renderer animates emotes by decoding the
// response bytes — native animated emotes are served as image/gif from
// static-cdn.jtvnw.net (verified empirically). iOS UIImage natively
// decodes animated GIF but NOT animated WebP, so animated emotes have
// to be served as GIF.
//
// 7TV: animated emotes have a .gif variant on their CDN; static emotes
// often DON'T (only .webp / .avif / .png), so blindly requesting .gif
// 404s for those. The animated flag from the API drives the extension.
//
// BTTV: /2x serves GIF for animated emotes, PNG for static. Single URL
// works for both, no need to branch.
//
// FFZ: animated emotes live at /animated/<scale>.gif; static at /<scale>
// (no extension). The flag drives the path.
NSURL *twab_computeEmoteCDNURL(NSString *provider, NSString *realId, BOOL animated, NSInteger requestedScale) {
    NSString *baseCDN = nil;
    
    if ([provider isEqualToString:@"7tv"]) {
        NSInteger scale = (requestedScale >= 1 && requestedScale <= 4) ? requestedScale : 1;
        NSString *ext = animated ? @"gif" : @"webp";
        baseCDN = [NSString stringWithFormat:@"https://cdn.7tv.app/emote/%@/%ldx.%@", realId, (long)scale, ext];
    }
    else if ([provider isEqualToString:@"bttv"]) {
        NSInteger scale = (requestedScale >= 1 && requestedScale <= 3) ? requestedScale : 1;
        baseCDN = [NSString stringWithFormat:@"https://cdn.betterttv.net/emote/%@/%ldx", realId, (long)scale];
    }
    else if ([provider isEqualToString:@"ffz"]) {
        NSInteger scale = (requestedScale == 1 || requestedScale == 2 || requestedScale == 4) ? requestedScale : 1;
        if (animated) {
            baseCDN = [NSString stringWithFormat:@"https://cdn.frankerfacez.com/emote/%@/animated/%ld.gif", realId, (long)scale];
        } else {
            baseCDN = [NSString stringWithFormat:@"https://cdn.frankerfacez.com/emote/%@/%ld", realId, (long)scale];
        }
    }

    if (!baseCDN) return nil;
    return [NSURL URLWithString:twab_urlWithProxy(baseCDN)];
}

static NSURL *twab_rewriteEmoteURL(NSURL *url) {
    NSString *s = url.absoluteString;
    // Autocomplete fetches emoticons from 'emoticons/v1/' so rewriting it too
    if (!s || (![s containsString:@"emoticons/v2/"] && ![s containsString:@"emoticons/v1/"])) return nil;

    /*
        https://static-cdn.jtvnw.net/emoticons/v1/{ID}/2.0
        https://static-cdn.jtvnw.net/emoticons/v2/{ID}/default/dark/2.0
    */

    NSArray<NSString *> *parts = url.pathComponents;
    if (parts.count < 4) return nil;

    NSString *fakeId = parts[3];
    NSDictionary *entry = twab_entryForFakeId(fakeId);
    if (!entry) return nil;
    
    NSInteger requestedScale = (NSInteger)[url.lastPathComponent doubleValue];
    if (requestedScale <= 0) requestedScale = 1;

    NSString *provider = entry[@"provider"];
    NSString *realId = entry[@"id"];
    NSNumber *animBox = entry[@"animated"];
    BOOL animated = [animBox isKindOfClass:NSNumber.class] && [animBox boolValue];

    NSURL *computed_url = twab_computeEmoteCDNURL(provider, realId, animated, requestedScale);
    NSString *name = entry[@"word"];
    os_log(OS_LOG_DEFAULT, "[TWAB-Emote-Rewrite] provider=%{public}@ realID=%{public}@ scale=%ld animated=%{public}s name=%{public}@ url=%{public}@", 
           provider, realId, (long)requestedScale, animated ? "YES" : "NO", name, computed_url);

    return computed_url;
}

// static void appendJSONToSingleFile(NSData *jsonData) {
//     if (!jsonData || jsonData.length == 0) return;
    
//     NSArray *cachesDirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
//     NSString *filePath = [cachesDirs.firstObject stringByAppendingPathComponent:@"TWAB_GQL_Stream.jsonl"];
    
//     NSFileManager *fm = [NSFileManager defaultManager];
//     if (![fm fileExistsAtPath:filePath]) {
//         [fm createFileAtPath:filePath contents:nil attributes:nil];
//     }
    
//     NSFileHandle *fileHandle = [NSFileHandle fileHandleForWritingAtPath:filePath];
//     if (fileHandle) {
//         [fileHandle seekToEndOfFile];
//         [fileHandle writeData:jsonData];
//         [fileHandle writeData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
//         [fileHandle closeFile];
//     }
// }

static NSDictionary *twab_buildEmoteSet(NSString *setId, NSString *roomKey) {
    if (!roomKey) return nil;
    
    __block NSDictionary *roomWords = nil;
    dispatch_sync(twab_emoteQueue(), ^{
        NSDictionary *roomStorage = twab_roomEmotesStorage();
        roomWords = [roomStorage[roomKey] copy];
    });
    
    if (!roomWords || roomWords.count == 0) return nil;
    
    NSMutableArray *emotes = [NSMutableArray arrayWithCapacity:roomWords.count];
    [roomWords enumerateKeysAndObjectsUsingBlock:^(NSString *word, NSDictionary *entry, BOOL *stop) {
        BOOL isAnimated = [entry[@"animated"] boolValue];
        [emotes addObject:@{
            @"__typename": @"Emote",
            @"id": entry[@"fake"] ?: @"",
            @"token": entry[@"word"] ?: word,
            @"state": @"ACTIVE",
            @"assetType": isAnimated ? @"ANIMATED" : @"STATIC",
            @"modifiers": [NSNull null]
        }];
    }];
    
    return @{
        @"__typename": @"EmoteSet",
        @"id": setId,
        @"owner": [NSNull null], 
        @"emotes": emotes
    };
}

static NSDictionary *twab_appendObjectToPath(NSDictionary *dict, NSArray<NSString *> *keyPath, id newObject) {
    if (![dict isKindOfClass:[NSDictionary class]] || keyPath.count == 0 || !newObject) return dict;
    
    NSMutableDictionary *current = [dict mutableCopy];
    NSString *key = keyPath.firstObject;
    
    if (keyPath.count == 1) {
        id existing = current[key];
        NSMutableArray *array = [existing isKindOfClass:[NSArray class]] ? [existing mutableCopy] : [NSMutableArray array];

        // Check if emote set is unique
        NSString *newSetId = [newObject isKindOfClass:[NSDictionary class]] ? newObject[@"id"] : nil;
        BOOL alreadyExists = NO;
        if (newSetId.length > 0) {
            for (id item in array) {
                if ([item isKindOfClass:[NSDictionary class]] && [item[@"id"] isEqualToString:newSetId]) {
                    alreadyExists = YES;
                    break;
                }
            }
        }
        if (!alreadyExists) {
            [array addObject:newObject];
        }

        current[key] = array;
        return current;
    }
    
    id child = current[key];
    NSMutableDictionary *childDict = [child isKindOfClass:[NSDictionary class]] ? [child mutableCopy] : [NSMutableDictionary dictionary];
    
    if ([key isEqualToString:@"channel"] && !childDict[@"__typename"]) {
        childDict[@"__typename"] = @"Channel";
    }
    
    NSArray *subPath = [keyPath subarrayWithRange:NSMakeRange(1, keyPath.count - 1)];
    current[key] = twab_appendObjectToPath(childDict, subPath, newObject);
    return current;
}

static NSDictionary *twab_processGQLResponse(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return dict;
    
    NSString *opName = dict[@"extensions"][@"operationName"];
    if (!opName) return dict;

    if ([opName isEqualToString:@"UserIdentity"]) {
        NSDictionary *userObj = dict[@"data"][@"user"];
        if ([userObj isKindOfClass:[NSDictionary class]]) {
            NSString *uId = userObj[@"userID"];
            NSString *dName = userObj[@"displayName"];
            twab_cacheChannelName(uId, dName);
            os_log(OS_LOG_DEFAULT, "[TWAB-ChannelName] Got identity userId=%{public}@ channelName=%{public}@", uId, dName);
        }
        return dict;
    }

    if ([opName isEqualToString:@"ChannelEmotes"]) {
#if TWAB_USE_RAW_GQL_QUERY
        NSString *roomId = dict[@"data"][@"user"][@"id"];
#else        
        NSString *roomId = [currentActiveRoomId copy];
#endif
        NSDictionary *set = twab_buildEmoteSet(
            [NSString stringWithFormat:@"twab_local_set_%@", roomId],
            roomId
        );
        if (!set) return dict;
        
        os_log(OS_LOG_DEFAULT, "[TWAB-EmoteGQL-RES-INJECT] Injecting into ChannelEmotes for room=%{public}@", roomId);
        return twab_appendObjectToPath(dict, @[ @"data", @"user", @"channel", @"localEmoteSets" ], set);
    }
    
    if ([opName isEqualToString:@"CurrentUserEmotes"]) {
        NSDictionary *set = twab_buildEmoteSet(@"twab_global_custom_set", TWAB_GLOBAL_ROOM);
        
        if (!set) return dict;
        
        os_log(OS_LOG_DEFAULT, "[TWAB-EmoteGQL-RES-INJECT] Injecting into CurrentUserEmotes (global)");
        return twab_appendObjectToPath(dict, @[ @"data", @"currentUser", @"emoteSets" ], set);
    }

    if ([opName isEqualToString:@"EmoteCard"]) {
        id emoteObj = dict[@"data"][@"emote"];
        
        // skip if EmoteCard belongs to native emote
        if (emoteObj != [NSNull null] && emoteObj != nil) {
            return dict;
        }

        NSString *fakeId = [twab_lastRequestedEmoteID copy];
        if (!fakeId) return dict;

        NSString *provider = nil;
        NSString *emoteId = nil;
        NSString *channelId = nil;

        if (!twab_parseFakeEmoteID(fakeId, &provider, &emoteId, &channelId)) {
            return dict;
        }

        NSString *channelName = twab_getChannelName(channelId);
        NSDictionary *entry = twab_entryForFakeId(fakeId);
        if(!entry) return dict;
        NSString *token = [NSString stringWithFormat:@"%@ (%@)", entry[@"word"], provider];;

        os_log(OS_LOG_DEFAULT, "[TWAB-EmoteCardGQL-RES-INJECT] Injecting EmoteCard for fakeId=%{public}@ (%{public}@)", fakeId, channelName);

        return @{
            @"data": @{
                @"emote": @{
                    @"__typename": @"Emote",
                    @"id": fakeId,
                    @"token": token,
                    @"type": [channelId isEqualToString:TWAB_GLOBAL_ROOM] ? @"GLOBALS" : @"FOLLOWER",
                    @"subscriptionProduct": [NSNull null],
                    @"bitsBadgeTierSummary": [NSNull null],
                    @"setID": @"0",
                    @"owner": @{
                        @"__typename": @"User",
                        @"channel": @{
                            @"localEmoteSets": [NSNull null],
                            @"__typename": @"Channel"
                        },
                        @"stream": [NSNull null],
                        @"userID": channelId ?: @"0",
                        @"name": channelName,
                        @"displayName": channelName,
                        @"subscriptionProducts": [NSNull null]
                    }
                }
            },
            @"extensions": dict[@"extensions"]
        };
    }

    return dict;
}

%hook NSJSONSerialization

+ (id)JSONObjectWithData:(NSData *)data options:(NSJSONReadingOptions)opt error:(NSError **)error {
    id jsonObject = %orig(data, opt, error);
    if (!data || !jsonObject) return jsonObject;

    if ([jsonObject isKindOfClass:[NSDictionary class]]) {
        return twab_processGQLResponse(jsonObject);
    }
    
    if ([jsonObject isKindOfClass:[NSArray class]]) {
        NSArray *array = jsonObject;
        NSMutableArray *mutableArray = nil;

        for (NSUInteger i = 0; i < array.count; i++) {
            id item = array[i];
            if (![item isKindOfClass:[NSDictionary class]]) continue;

            NSDictionary *processed = twab_processGQLResponse(item);
            if (processed != item) {
                if (!mutableArray) mutableArray = [array mutableCopy];
                mutableArray[i] = processed;
            }
        }
        return mutableArray ?: jsonObject;
    }

    return jsonObject;
}

%end

// The leaf NSURLSession implementation in iOS is __NSURLSessionLocal,
// which overrides dataTaskWithRequest:. Twitch's video stack ends up
// calling this concrete class directly, so any %hook on the parent
// NSURLSession is shadowed for video traffic. Consolidating all our
// dataTaskWithRequest: logic here:
//   1. Diagnostic log (TWAB-URL, first 200 calls)
//   2. Ad-host hard block (TWAdBlockEnabled)
//   3. GQL platform spoof on request body (TWAdBlockEnabled)
//   4. 7TV/BTTV/FFZ emote URL redirect (TWEmotesEnabled)
//   5. Playlist host proxy URL rewrite (TWAdBlockEnabled + TWAdBlockProxyEnabled)
//
// Order matters: ad host block → body spoof → emote redirect → proxy route.
// The proxy route only rewrites the URL (Luminous-style); the
// session-switch fallback was removed because it crashes Twitch's video
// stack when the substituted session is foreign to __NSURLSessionLocal.
%hook __NSURLSessionLocal
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request {
    // Recursion guard: when the proxy-routing fallback below creates a
    // task on a foreign proxy-configured session, that session's
    // dataTaskWithRequest: call re-enters this hook. The guard makes the
    // recursive call return %orig immediately so the proxy session sets
    // up its task naturally and we don't re-route forever.
    NSMutableDictionary *_td = [NSThread currentThread].threadDictionary;
    if ([_td[@"twab_inProxyDispatch"] boolValue]) {
        return %orig(request);
    }

    // Caching gql headers once 
    // so we can make some gql queries by ourselves 
    static dispatch_once_t onceToken;
    if (request.URL && [request.URL.host containsString:@"gql.twitch.tv"]) {
        NSDictionary *allHeaders = request.allHTTPHeaderFields;
        NSString *auth = allHeaders[@"Authorization"] ?: allHeaders[@"authorization"];
        if (auth.length > 0) {
            dispatch_once(&onceToken, ^{
                NSMutableDictionary *extracted = [NSMutableDictionary dictionary];
                
                extracted[@"Authorization"] = auth;
                
                NSString *clientId = allHeaders[@"Client-ID"] ?: allHeaders[@"client-id"] ?: allHeaders[@"Client-Id"];
                if (clientId) extracted[@"Client-ID"] = clientId;
                
                NSString *deviceId = allHeaders[@"X-Device-Id"] ?: allHeaders[@"x-device-id"];
                if (deviceId) extracted[@"X-Device-Id"] = deviceId;

                NSString *sessionId = allHeaders[@"Client-Session-Id"] ?: allHeaders[@"client-session-id"];
                if (sessionId) extracted[@"Client-Session-Id"] = sessionId;

                NSString *ua = allHeaders[@"User-Agent"] ?: allHeaders[@"user-agent"];
                if (ua) extracted[@"User-Agent"] = ua;

                extracted[@"Content-Type"] = @"application/json";

                GQLCachedHeaders = [extracted copy];
                
                os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Cached GQL headers once. Auth: %{public}@...", 
                    [auth substringToIndex:MIN((NSUInteger)15, auth.length)]);
            });
        }
    }

    // Targeted diagnostic only. Logging every URL through this hook
    // floods the system log past what Console.app / idevicesyslog can
    // keep up with under Twitch's request rate; the relevant
    // [TWAB-Proxy] and rewrite lines get dropped. Only log playlist /
    // segment hosts (and our own proxy host) so the signal is preserved.
    NSString *_host = request.URL.host;
    if (_host && (twab_isPlaylistHost(_host) ||
                  [_host hasSuffix:@"ttvnw.net"])) {
        // os_log(OS_LOG_DEFAULT, "[TWAB-URL] __NSURLSessionLocal host=%{public}@ path=%{public}@", _host, request.URL.path ?: @"?");
    }

    // Emote URL capture — log every distinct emoticons/v2/ URL the chat
    // requests (deduped so each unique URL prints once). Used to compare
    // the URL format Twitch uses for native animated emotes (likely has
    // "/animated/" in the path) vs static emotes (likely "/static/"). If
    // Twitch's renderer keys animation off the URL path, we can route
    // our synthetic IDs through the same scheme.
    // NSString *_path = request.URL.path;
    // if (_path && [_path containsString:@"emoticons/v2/"]) {
    //     static NSMutableSet<NSString *> *seenEmoteURLs;
    //     static dispatch_once_t once;
    //     dispatch_once(&once, ^{ seenEmoteURLs = [NSMutableSet set]; });
    //     NSString *urlString = request.URL.absoluteString;
    //     @synchronized (seenEmoteURLs) {
    //         if (urlString && ![seenEmoteURLs containsObject:urlString]) {
    //             [seenEmoteURLs addObject:urlString];
    //             // os_log(OS_LOG_DEFAULT, "[TWAB-EmoteURL] %{public}@", urlString);
    //         }
    //     }
    // }

    BOOL adBlockOn = [tweakDefaults boolForKey:TWABKeyAdBlockEnabled];
    BOOL emotesOn = [tweakDefaults boolForKey:TWABKeyEmotesEnabled];

    if (adBlockOn && twab_isAdHost(request.URL.host)) return nil;

    if (emotesOn && [request.URL.host containsString:@"gql.twitch.tv"]) {
        NSData *body = request.HTTPBody;
        if (body) {
            NSError *jsonError = nil;

#if TWAB_USE_RAW_GQL_QUERY
            id jsonObj = [NSJSONSerialization JSONObjectWithData:body options:NSJSONReadingMutableContainers error:&jsonError];
#else
            id jsonObj = [NSJSONSerialization JSONObjectWithData:body options:0 error:&jsonError];
#endif

            if (!jsonError && jsonObj) {
                BOOL isArray = [jsonObj isKindOfClass:[NSArray class]];

#if TWAB_USE_RAW_GQL_QUERY
                NSMutableArray *requests = isArray ? (NSMutableArray *)jsonObj : [NSMutableArray arrayWithObject:jsonObj];
                BOOL wasModified = NO;
#else
                NSArray *requests = isArray ? jsonObj : @[jsonObj];
#endif

                for (NSUInteger i = 0; i < requests.count; i++) {
                    id item = requests[i];
                    if (![item isKindOfClass:[NSDictionary class]]) continue;

#if TWAB_USE_RAW_GQL_QUERY
                    NSMutableDictionary *req = (NSMutableDictionary *)item;
#else
                    NSDictionary *req = (NSDictionary *)item;
#endif

                    NSString *opName = req[@"operationName"];
                    NSDictionary *vars = req[@"variables"];
                    if (![vars isKindOfClass:[NSDictionary class]]) continue;

                    if ([opName isEqualToString:@"ChannelEmotes"]) {
                        NSString *chID = vars[@"channelID"];
                        if (chID.length && ![currentActiveRoomId isEqualToString:chID]) {
                            currentActiveRoomId = [chID copy];
                            os_log(OS_LOG_DEFAULT, "[TWAB-EmoteGQL-request] Captured active roomID: %{public}@", currentActiveRoomId);
                            twab_loadChannelEmotes(currentActiveRoomId);
                        }

#if TWAB_USE_RAW_GQL_QUERY
                        NSMutableDictionary *ext = [req[@"extensions"] mutableCopy];
                        if (!ext) ext = [NSMutableDictionary dictionary];
                        
                        [ext removeObjectForKey:@"persistedQuery"];
                        req[@"extensions"] = ext;

                        req[@"query"] = 
                            @"query ChannelEmotes($channelID: ID!) { "
                            @"user(id: $channelID) { "
                                @"__typename "
                                @"id "
                                @"subscriptionProducts { "
                                    @"__typename "
                                    @"tier "
                                    @"owner { __typename userID: id name: login displayName smallProfileImageURL: profileImageURL(width: 70) } "
                                    @"emoteGroups { "
                                        @"__typename "
                                        @"id "
                                        @"owner { __typename userID: id name: login displayName smallProfileImageURL: profileImageURL(width: 70) } "
                                        @"emotes { __typename id token state assetType modifiers { __typename id: code } } "
                                    @"} "
                                @"}"
                                @"channel { "
                                    @"__typename "
                                    @"localEmoteSets { "
                                        @"__typename "
                                        @"id "
                                        @"owner { __typename userID: id name: login displayName smallProfileImageURL: profileImageURL(width: 70) } "
                                        @"emotes { __typename id token state assetType modifiers { __typename id: code } } "
                                    @"} "
                                @"}"
                            @"}"
                            @"}";

                        wasModified = YES;
                        os_log(OS_LOG_DEFAULT, "[TWAB-EmoteGQL-request] Replaced persistedQuery with raw query for ChannelEmotes");
#endif
                    } 
                    else if ([opName isEqualToString:@"EmoteCard"]) {
                        NSString *emoteID = vars[@"emoteID"];
                        if (emoteID.length) {
                            [twab_emoteLock lock];
                            twab_lastRequestedEmoteID = [emoteID copy];
                            [twab_emoteLock unlock];
                            os_log(OS_LOG_DEFAULT, "[TWAB-Emote-Card] Intercepted EmoteCard ID: %{public}@", emoteID);
                        }
                    }
                }

#if TWAB_USE_RAW_GQL_QUERY
                if (wasModified) {
                    id finalJson = isArray ? requests : requests.firstObject;
                    NSData *newBody = [NSJSONSerialization dataWithJSONObject:finalJson options:0 error:nil];
                    
                    if (newBody) {
                        NSMutableURLRequest *mutableRequest = [request mutableCopy];
                        mutableRequest.HTTPBody = newBody;
                        return %orig(mutableRequest);
                    }
                }
#endif
            }
        }
    }

    // GQL platform spoof — twab_requestDataForRequest: no-ops for non-gql hosts.
    if (adBlockOn) {
        NSData *body = request.HTTPBody;
        NSData *xformed = [body twab_requestDataForRequest:request];
        if (xformed != body) {
            if (![request isKindOfClass:NSMutableURLRequest.class]) request = request.mutableCopy;
            ((NSMutableURLRequest *)request).HTTPBody = xformed;
        }
    }

    // Emote URL rewrite (jtvnw.net emoticons -> 7TV/BTTV/FFZ CDNs).
    if (emotesOn) {
        NSURL *real = twab_rewriteEmoteURL(request.URL);
        if (real) {
            if (![request isKindOfClass:NSMutableURLRequest.class]) request = request.mutableCopy;
            ((NSMutableURLRequest *)request).URL = real;
            return %orig(request);
        }
    }

    // Master playlist routing. Two paths:
    //   1. ttv-lol-pro V2 / Luminous proxies — rewrite URL to
    //      proxy/<type>/<encoded "channel.m3u8?sanitized-query">.
    //      Returns clean (ad-free) master playlist; variant URLs go
    //      direct to Twitch CDN. Tries each configured proxy in order;
    //      first whose /ping returns 200 wins.
    //   2. Standard HTTP CONNECT proxies — create a proxy-configured
    //      NSURLSession via twab_proxySessionWithAddress: and dispatch
    //      the task there. Proxy tunnels CONNECT to usher.ttvnw.net so
    //      Twitch's ad-targeting (which keys off client IP) misses.
    //      Proxy session is strong-associated with the returned task so
    //      it can't be deallocated mid-request.
    //
    // Subscriber/Turbo users bypass both paths — their accounts already
    // serve ad-free playlists, so proxying just exposes their token.
    if (twab_isMasterPlaylistHost(request.URL.host)) {
        BOOL proxyEnabled = [tweakDefaults boolForKey:TWABKeyAdBlockProxyEnabled];
        NSArray<NSString *> *proxyAddrs = twab_effectiveProxyAddresses();
        os_log(OS_LOG_DEFAULT, "[TWAB-URL] master playlist seen host=%{public}@ adBlock=%d proxyEnabled=%d proxies=%lu", request.URL.host, adBlockOn, proxyEnabled, (unsigned long)proxyAddrs.count);

        if (adBlockOn && proxyEnabled && proxyAddrs.count && !twab_isExternalPlayback()) {
            if (twab_userIsAdExempt(request.URL.query)) {
                // os_log(OS_LOG_DEFAULT, "[TWAB-URL] subscriber/turbo detected — skipping proxy host=%{public}@", request.URL.host);
            } else {
                BOOL rewrote = NO;
                for (NSString *proxyAddr in proxyAddrs) {
                    BOOL isPrefixProxy = [proxyAddr hasPrefix:@"prefix+"];
                    NSString *cleanAddr = isPrefixProxy ? [proxyAddr substringFromIndex:7] : proxyAddr;

                    NSURL *proxyURL = twab_normalizedProxyURL(cleanAddr);
                    if (!proxyURL) continue;

                    NSURL *rewritten = nil;

                    if (isPrefixProxy) {
                        rewritten = [request.URL twab_URLWithPrefixProxyString:proxyURL.absoluteString];
                    } else {
                        rewritten = [request.URL twab_URLWithProxyURL:proxyURL];
                    }

                    if (rewritten && ![rewritten isEqual:request.URL]) {
                        if (![request isKindOfClass:NSMutableURLRequest.class]) {
                            request = request.mutableCopy;
                        }
                        ((NSMutableURLRequest *)request).URL = rewritten;

                        NSString *auth = twab_basicAuthHeader(proxyURL);
                        if (auth) {
                            [(NSMutableURLRequest *)request setValue:auth forHTTPHeaderField:@"Authorization"];
                        }
                        rewrote = YES;
                        break;
                    }
                }

                if (!rewrote) {
                    // Standard HTTP CONNECT proxy fallback on the first
                    // parseable proxy. Cast to NSURLSession because
                    // __NSURLSessionLocal is only forward-declared here.
                    NSString *connectAddr = nil;
                    for (NSString *a in proxyAddrs) {
                        if (twab_normalizedProxyURL(a)) { connectAddr = a; break; }
                    }
                    if (connectAddr) {
                        NSURLSession *proxySession = [(NSURLSession *)self twab_proxySessionWithAddress:connectAddr];
                        if (proxySession) {
                            _td[@"twab_inProxyDispatch"] = @YES;
                            NSURLSessionDataTask *task = [proxySession dataTaskWithRequest:request];
                            _td[@"twab_inProxyDispatch"] = nil;
                            if (task) {
                                static char proxySessionKey;
                                objc_setAssociatedObject(task, &proxySessionKey, proxySession,
                                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                                // os_log(OS_LOG_DEFAULT, "[TWAB-URL] routed master playlist via HTTP CONNECT proxy host=%{public}@", request.URL.host);
                                return task;
                            }
                        }
                    }
                    os_log(OS_LOG_DEFAULT, "[TWAB-URL] master playlist NOT rewritten/routed host=%{public}@", request.URL.host);
                } else {
                    os_log(OS_LOG_DEFAULT, "[TWAB-URL] master playlist rewritten/routed host=%{public}@", request.URL.host);
                }
            }
        }
    }

    return %orig(request);
}
%end

static NSString *twab_CleanBaseText(NSString *text) {
    if (!text) return @"";
    
    NSString *cleaned = text;
    
    if ([cleaned hasSuffix:kTwitchBypassSuffix]) {
        cleaned = [cleaned substringToIndex:cleaned.length - kTwitchBypassSuffix.length];
    } else if ([cleaned hasSuffix:@"\U000E0000"]) {
        cleaned = [cleaned substringToIndex:cleaned.length - 1];
    }
    
    return [cleaned stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

NSString *twab_bypassMessageDuplicate(NSString *currentMessage, NSString *lastSentMessage) {
    if (!currentMessage || currentMessage.length == 0) return @"";

    NSString *baseCurrent = twab_CleanBaseText(currentMessage);
    if (baseCurrent.length == 0) return @"";

    NSString *result = baseCurrent;

    if (lastSentMessage && [baseCurrent isEqualToString:twab_CleanBaseText(lastSentMessage)]) {
        BOOL lastHadSuffix = [lastSentMessage hasSuffix:kTwitchBypassSuffix] || [lastSentMessage hasSuffix:@"\U000E0000"];
        
        if (!lastHadSuffix) {
            result = [baseCurrent stringByAppendingString:kTwitchBypassSuffix];
        }
    }

    LastSentMessage = [result copy];

    return result;
}

/**
 * Twitch.ChatTranscriptView manages message swipe menu
 * Code above appends button 'Copy & Send' in it. When pressed it calls 'copy' method
 * which copies message content in pasteboard, then we extract text from it and call 'twab_sendMessageGQL'
 * to send message via raw GQL query. There are also problems with channelId determination
 * (just as in autocomplete), so we extract it from Twitch.ChannelChatViewController, 
 * private ivar ChannelIdentityInfo (first 8 bytes is a channelId but with strange flag,
 * second 8 bytes - clean channelId)
 * 
 * To make raw query we use cached headers (They were cached in '__NSURLSessionLocal')
 */
void twab_sendMessageGQL(NSString *channelId, NSString *textToSend) {
    if (textToSend.length == 0) return;

    NSDictionary *headers = GQLCachedHeaders;
    if (!headers || (!headers[@"Authorization"] && !headers[@"authorization"])) {
        os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Error: No cached GQL headers or missing Authorization token!");
        return;
    }

    NSURL *url = [NSURL URLWithString:@"https://gql.twitch.tv/gql"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    [request setAllHTTPHeaderFields:headers];

    NSString *nonce = [[NSUUID UUID] UUIDString];

    NSDictionary *payload = @{
        @"operationName": @"SendChatMessage",
        @"extensions": @{
            @"clientLibrary": @{
                @"name": @"apollo-ios",
                @"version": @"1.25.6"
            },
            @"persistedQuery": @{
                @"version": @1,
                @"sha256Hash": @"c442e23b9ec05ca77ea4bdf22aae9f7b2e7221e27d206a311de24e08c94973d5"
            }
        },
        @"variables": @{
            @"input": @{
                @"channelID": channelId,
                @"message": textToSend,
                @"nonce": nonce
            }
        }
    };

    NSError *jsonError = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&jsonError];
    if (jsonError || !jsonData) {
        os_log(OS_LOG_DEFAULT, "[TWAB-GQL] JSON Error: %{public}@", jsonError);
        return;
    }

    request.HTTPBody = jsonData;

    os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Sending GQL request for message: '%{public}@' (nonce: %{public}@)...", textToSend, nonce);

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Network Error: %{public}@", error);
            return;
        }

        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
        NSString *responseString = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];

        os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Response Status: %ld", (long)httpResponse.statusCode);
        os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Response Body: %{public}@", responseString ?: @"<empty>");
    }];

    [task resume];
}

static NSString *twab_ExtractChannelIdentityInfo(id chatVC) {
    if (!chatVC) return nil;

    unsigned int ivarCount = 0;
    Ivar *ivars = class_copyIvarList([chatVC class], &ivarCount);
    NSString *result = nil;

    for (unsigned int i = 0; i < ivarCount; i++) {
        const char *ivarNameChar = ivar_getName(ivars[i]);

        if (ivarNameChar && strcmp(ivarNameChar, "channelIdentityInfo") == 0) {
            ptrdiff_t offset = ivar_getOffset(ivars[i]);
            uint8_t *structAddr = (uint8_t *)((uintptr_t)(__bridge void *)chatVC + offset);

            uint64_t q1 = *(uint64_t *)(structAddr + 8);
            
            if (q1 > 0 && q1 < 1000000000000LL) {
                result = [NSString stringWithFormat:@"%llu", q1];
            }

            break;
        }
    }

    if (ivars) free(ivars);
    return result;
}

static void twab_HandleCopyAndSendWithText(NSString *copiedText, UIView *sourceView) {
    if (copiedText.length == 0) return;

    UIResponder *responder = sourceView;
    Class targetClass = NSClassFromString(@"_TtC6Twitch25ChannelChatViewController");
    while (responder && ![responder isKindOfClass:targetClass]) {
        responder = responder.nextResponder;
    }
    UIViewController *chatVC = (UIViewController *)responder;
    if (!chatVC) return;

    NSString *channelId = twab_ExtractChannelIdentityInfo(chatVC);

    if (channelId && copiedText.length > 0) {
        NSString *textToSend = twab_bypassMessageDuplicate(copiedText, LastSentMessage);
        twab_sendMessageGQL(channelId, textToSend);
        // Update lastMessage
        os_log(OS_LOG_DEFAULT, "[TWAB-LastSent] LastMessage=%{public}@", LastSentMessage);
    }
}

%hook _TtC6Twitch18ChatTranscriptView

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    UISwipeActionsConfiguration *origConfig = %orig(tableView, indexPath);
    
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    __block NSString *capturedText = nil;
    if (cell && [cell respondsToSelector:@selector(copy:)]) {
        [cell copy:nil];
        capturedText = [UIPasteboard generalPasteboard].string;
    }

    os_log(OS_LOG_DEFAULT, "[TWAB-SwipeMenu] CapturedText=%{public}@", capturedText);
    UIContextualAction *copySendAction = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
                                                                                title:@"Copy & Send"
                                                                              handler:^(UIContextualAction *action, UIView *sourceView, void (^completionHandler)(BOOL)) {
        if (capturedText.length > 0) {
            twab_HandleCopyAndSendWithText(capturedText, sourceView);
        }
        completionHandler(YES);
    }];

    copySendAction.backgroundColor = [UIColor colorWithRed:0.57 green:0.27 blue:1.00 alpha:1.00];
    if (@available(iOS 13.0, *)) {
        copySendAction.image = [UIImage systemImageNamed:@"paperplane.fill"];
    }

    NSMutableArray *actions = [NSMutableArray arrayWithObject:copySendAction];
    if (origConfig && origConfig.actions.count > 0) {
        [actions addObjectsFromArray:origConfig.actions];
    }

    UISwipeActionsConfiguration *config = [UISwipeActionsConfiguration configurationWithActions:actions];
    
    // performsFirstActionWithFullSwipe: YES / NO
    config.performsFirstActionWithFullSwipe = YES; 
    return config;
}

%end

/**
 * Same logic for 'Copy & Send' button but using message's context menu
 */
@interface _TtC6Twitch24ChatMessageTableViewCell : UITableViewCell
- (void)copy:(id)sender;
@end

%hook _TtC6Twitch24ChatMessageTableViewCell

- (UIContextMenuConfiguration *)contextMenuInteraction:(id)interaction 
                         configurationForMenuAtLocation:(CGPoint)location {
    

    UIContextMenuConfiguration *config = %orig(interaction, location);
    if (!config) {
        os_log(OS_LOG_DEFAULT, "[TWAB-ContextMenu] orig returned nil config");
        return nil;
    }

    // ChannelChatViewController contains private IVAR ChannelIdentityInfo
    // similar to autocomplete logic we can extract current channelId 
    UIResponder *responder = self.superview; 
    Class targetClass = NSClassFromString(@"_TtC6Twitch25ChannelChatViewController");
    while (responder && ![responder isKindOfClass:targetClass]) {
        responder = responder.nextResponder;
    }
    UIViewController *chatVC = (UIViewController *)responder;

    NSString *channelId = twab_ExtractChannelIdentityInfo(chatVC);
    os_log(OS_LOG_DEFAULT, "[TWAB-ContextMenu] Extracted channelID: %{public}@", channelId);

    if (!channelId) return config;

    __weak _TtC6Twitch24ChatMessageTableViewCell *weakSelf = self;

    UIContextMenuActionProvider origProvider = [config valueForKey:@"actionProvider"];

    UIContextMenuActionProvider newProvider = ^UIMenu *(NSArray<UIMenuElement *> *suggestedActions) {
        UIMenu *origMenu = origProvider ? origProvider(suggestedActions) : nil;

        UIAction *copyAndSendAction = [UIAction actionWithTitle:@"Copy & Send"
                                                          image:[UIImage systemImageNamed:@"paperplane.fill"]
                                                     identifier:nil
                                                        handler:^(__kindof UIAction *action) {
            _TtC6Twitch24ChatMessageTableViewCell *strongSelf = weakSelf;
            if (!strongSelf) return;

            if ([strongSelf respondsToSelector:@selector(copy:)]) {
                [strongSelf copy:nil];
            }

            NSString *copiedText = [UIPasteboard generalPasteboard].string;
            os_log(OS_LOG_DEFAULT, "[TWAB-ContextMenu] Action clicked | Text: %{public}@", copiedText);

            if (copiedText.length > 0) {
                NSString *textToSend = twab_bypassMessageDuplicate(copiedText, LastSentMessage);
                twab_sendMessageGQL(channelId, textToSend);
                // Update lastMessage
                os_log(OS_LOG_DEFAULT, "[TWAB-LastSent] LastMessage=%{public}@", LastSentMessage);
            }        
        }];

        NSMutableArray *items = [origMenu.children mutableCopy] ?: [NSMutableArray array];
        [items addObject:copyAndSendAction];

        return [origMenu menuByReplacingChildren:items];
    };

    [config setValue:newProvider forKey:@"actionProvider"];
    return config;
}

%end

// ─── IRC tag injection ──────────────────────────────────────────────────────
//
// IRC tagged-PRIVMSG format:
//   @badges=...;emotes=305288392:0-7;room-id=12345;... :nick!... PRIVMSG #ch :hi PogChamp
//
// emotes= value format: emoteId:start-end[,start-end][/emoteId:start-end[...]]
// Twitch indexes positions in Unicode code points, not UTF-16 units.

// Extract a tag value from the leading "@key=value;key=value;..." section.
// Returns nil if not found.
static NSString *twab_extractTag(NSString *tagsPart, NSString *key) {
    NSString *needle = [key stringByAppendingString:@"="];
    NSRange r = [tagsPart rangeOfString:needle];
    if (r.location == NSNotFound) return nil;
    NSUInteger start = r.location + r.length;
    NSRange semi = [tagsPart rangeOfString:@";"
                                  options:0
                                    range:NSMakeRange(start, tagsPart.length - start)];
    NSUInteger end = (semi.location == NSNotFound) ? tagsPart.length : semi.location;
    return [tagsPart substringWithRange:NSMakeRange(start, end - start)];
}

static NSString *twab_removeTag(NSString *tags, NSString *key) {
    if (!tags.length || ![tags containsString:key]) return tags;

    NSArray<NSString *> *components = [tags componentsSeparatedByString:@";"];
    NSMutableArray<NSString *> *filtered = [NSMutableArray arrayWithCapacity:components.count];

    NSString *prefix = [key stringByAppendingString:@"="];        // @"flags="
    NSString *atPrefix = [@"@" stringByAppendingString:prefix];  // @"@flags="

    for (NSString *comp in components) {
        if ([comp hasPrefix:atPrefix]) {
            [filtered addObject:[@"@" stringByAppendingString:prefix]];
        } else if ([comp hasPrefix:prefix]) {
            [filtered addObject:prefix];
        } else {
            [filtered addObject:comp];
        }
    }

    NSString *result = [filtered componentsJoinedByString:@";"];

    if ([tags hasPrefix:@"@"] && ![result hasPrefix:@"@"] && result.length > 0) {
        result = [@"@" stringByAppendingString:result];
    }

    return result;
}

// Count grapheme clusters over a range. Close enough to Unicode code points
// for normal chat content (emoji ZWJ sequences differ, but those are rare
// in chat text and Twitch's parser is grapheme-cluster oriented anyway).
// static NSUInteger twab_charCount(NSString *s, NSRange range) {
//     __block NSUInteger n = 0;
//     [s enumerateSubstringsInRange:range
//                           options:NSStringEnumerationByComposedCharacterSequences
//                        usingBlock:^(NSString *sub, NSRange r, NSRange er, BOOL *stop) {
//         n++;
//     }];
//     return n;
// }

// Observe non-PRIVMSG lines (ROOMSTATE etc.) for room-id so we can preload
// channel emotes before any chat message arrives.
// static void twab_observeIRCLine(NSString *line) {
//     if (![line hasPrefix:@"@"]) return;
//     if (![line containsString:@" ROOMSTATE #"]) return;
//     NSRange tagsEnd = [line rangeOfString:@" :"];
//     if (tagsEnd.location == NSNotFound) return;
    // NSString *tagsPart = [line substringToIndex:tagsEnd.location];
    // NSString *roomId = twab_extractTag(tagsPart, @"room-id");
    // if (roomId.length) {
    //     // currentActiveRoomId = roomId;
    //     // twab_loadChannelEmotes(roomId);
    // }
// }

static BOOL twab_isMediaText(NSString *text) {
    if (!text.length || ![text containsString:@"https"]) return NO;

    os_log(OS_LOG_DEFAULT, "[TWAB-GIF-isMedia] text=%{public}@", text);
    NSMutableCharacterSet *trimSet = [NSMutableCharacterSet whitespaceAndNewlineCharacterSet];
    [trimSet addCharactersInString:@"\U000E0000"]; // duplicate bypass character should be trimmed

    NSString *trimmedText = [text stringByTrimmingCharactersInSet:trimSet];
    if (!trimmedText.length) return NO;

    static NSRegularExpression *mediaRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *pattern = @"(?:^|[^\\S\\r\\n])https?://\\S*?(?:\\.(?:jpg|jpeg|png|gif|webp)\\S*|7tv\\.app/emotes/\\S*|kappa\\.lol/\\S*|kappalol\\.fun/\\S*|imgur\\.com/\\S*|giphy\\.com/\\S*|ibb\\.co/\\S*)(?=\\s|$)";
        mediaRegex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                options:NSRegularExpressionCaseInsensitive
                                                                  error:nil];
    });

    return [mediaRegex firstMatchInString:trimmedText options:0 range:NSMakeRange(0, trimmedText.length)] != nil;
}

static NSCache<NSString *, NSString *> *g7TvCache = nil;

static void twab_prefetch7TvEmote(NSString *emoteId) {
    if (!emoteId.length) return;

    NSString *apiUrlStr = [NSString stringWithFormat:@"https://api.7tv.app/v3/emotes/%@", emoteId];
    NSURL *url = [NSURL URLWithString:apiUrlStr];
    
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 5.0;

    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || !data) return;

        NSError *jsonErr = nil;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
        if (jsonErr || ![json isKindOfClass:[NSDictionary class]]) return;

        BOOL isAnimated = [json[@"animated"] boolValue];
        NSString *ext = isAnimated ? @"4x.gif" : @"4x.webp";

        [g7TvCache setObject:ext forKey:emoteId];
        os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Cached 7TV emote %{public}@ -> %{public}@", emoteId, ext);
    }] resume];
}

static NSString *twab_resolveDirectMediaUrl(NSString *rawUrl) {
    if (!rawUrl.length) return nil;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        g7TvCache = [[NSCache alloc] init];
        g7TvCache.countLimit = 50; 
    });

    NSString *targetUrl = rawUrl;

    // -------------------------------------------------------------------------
    // 1. 7TV: https://7tv.app/emotes/{ID}
    // 7tv.app/emotes/{ID} -> cdn.7tv.app/emote/{ID}.ext
    // 7tv holds webp for any emote but it is static in chat
    // So using cache: if cache miss than return .webp by default and fetch api in background
    // -------------------------------------------------------------------------
    if ([rawUrl containsString:@"7tv.app/emotes/"]) {
        NSRegularExpression *sevenTvRegex = [NSRegularExpression regularExpressionWithPattern:@"https?://7tv\\.app/emotes/([a-zA-Z0-9]+)"
                                                                                       options:NSRegularExpressionCaseInsensitive
                                                                                         error:nil];
        NSTextCheckingResult *match = [sevenTvRegex firstMatchInString:rawUrl options:0 range:NSMakeRange(0, rawUrl.length)];
        if (match && match.numberOfRanges > 1) {
            NSString *emoteId = [rawUrl substringWithRange:[match rangeAtIndex:1]];

            NSString *cachedExt = [g7TvCache objectForKey:emoteId];
            if (cachedExt) {
                targetUrl = [NSString stringWithFormat:@"https://cdn.7tv.app/emote/%@/%@", emoteId, cachedExt];
                os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Resolved 7TV URL (from cache): %{public}@ -> %{public}@", rawUrl, targetUrl);
            } 
            else {
                // Cache miss: background prefetch with fallback to .webp
                twab_prefetch7TvEmote(emoteId);
                
                targetUrl = [NSString stringWithFormat:@"https://cdn.7tv.app/emote/%@/4x.webp", emoteId];
                os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Resolved 7TV URL (fallback .webp): %{public}@ -> %{public}@", rawUrl, targetUrl);
            }

        }
    }

    // -------------------------------------------------------------------------
    // 2. Kappa.lol: https://kappa.lol/{ID}
    // Just passing as it works like direct url
    // -------------------------------------------------------------------------
    else if ([rawUrl containsString:@"kappa.lol/"]) {
        targetUrl = rawUrl;
    }

    // -------------------------------------------------------------------------
    // 3. Imgur: imgur.com/<ID> -> i.imgur.com/<ID>.jpg
    // Somehow .jpg is enough to display both animated and static media
    // -------------------------------------------------------------------------
    else if ([rawUrl containsString:@"imgur.com/"]) {
        
        // ignore albums
        if ([rawUrl containsString:@"/a/"] || [rawUrl containsString:@"/gallery/"]) {
            os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Imgur album/gallery skipped: %{public}@", rawUrl);
            return nil;
        }

        // pass direct urls
        if ([rawUrl containsString:@".png"] || [rawUrl containsString:@".jpg"] || 
            [rawUrl containsString:@".jpeg"] || [rawUrl containsString:@".gif"]) {
            targetUrl = rawUrl;
        } 
        else {
            // imgur.com/<ID> -> i.imgur.com/<ID>.jpg
            NSRegularExpression *imgurRegex = [NSRegularExpression regularExpressionWithPattern:@"https?://(?:i\\.)?imgur\\.com/([a-zA-Z0-9]+)"
                                                                                         options:NSRegularExpressionCaseInsensitive
                                                                                           error:nil];
            NSTextCheckingResult *match = [imgurRegex firstMatchInString:rawUrl options:0 range:NSMakeRange(0, rawUrl.length)];
            if (match && match.numberOfRanges > 1) {
                NSString *imageId = [rawUrl substringWithRange:[match rangeAtIndex:1]];
                targetUrl = [NSString stringWithFormat:@"https://i.imgur.com/%@.jpg", imageId];
                os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Resolved Imgur page: %{public}@ -> %{public}@", rawUrl, targetUrl);
            }
        }

    }

    // -------------------------------------------------------------------------
    // 4. Giphy: https://giphy.com/gifs/... -> https://i.giphy.com/media/{ID}/giphy.gif
    // -------------------------------------------------------------------------
    else if ([rawUrl containsString:@"giphy.com/"]) {
        if ([rawUrl containsString:@"/media/"]) {
            targetUrl = rawUrl;
        }
        else {
            NSRegularExpression *giphyRegex = [NSRegularExpression regularExpressionWithPattern:@"https?://(?:www\\.)?giphy\\.com/gifs/(?:[a-zA-Z0-9-]+-)?([a-zA-Z0-9]+)"
                                                                                        options:NSRegularExpressionCaseInsensitive
                                                                                        error:nil];
            NSTextCheckingResult *match = [giphyRegex firstMatchInString:rawUrl options:0 range:NSMakeRange(0, rawUrl.length)];
            if (match && match.numberOfRanges > 1) {
                NSString *giphyId = [rawUrl substringWithRange:[match rangeAtIndex:1]];
                targetUrl = [NSString stringWithFormat:@"https://i.giphy.com/media/%@/giphy.gif", giphyId];
                os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Resolved Giphy URL: %{public}@ -> %{public}@", rawUrl, targetUrl);
            }
        }

    }

    // -------------------------------------------------------------------------
    // 5. KappaLol: kappalol.fun/<ID> -> kappalol.fun/api/v1/files/<ID>/download
    // -------------------------------------------------------------------------
    else if ([rawUrl containsString:@"kappalol.fun/"]) {
        
        NSRegularExpression *kappaLolRegex =
            [NSRegularExpression regularExpressionWithPattern:@"https?://(?:www\\.)?kappalol\\.fun/([a-zA-Z0-9]+)"
                                                       options:NSRegularExpressionCaseInsensitive
                                                         error:nil];

        NSTextCheckingResult *match =
            [kappaLolRegex firstMatchInString:rawUrl
                                    options:0
                                        range:NSMakeRange(0, rawUrl.length)];

        if (match && match.numberOfRanges > 1) {
            NSString *fileId = [rawUrl substringWithRange:[match rangeAtIndex:1]];
            targetUrl = [NSString stringWithFormat:@"https://kappalol.fun/api/v1/files/%@/download", fileId];
            os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Resolved KappaLol: %{public}@ -> %{public}@", rawUrl, targetUrl);
        }
    }

    // -------------------------------------------------------------------------
    // 5. ibb: ibb.co/<ID> -> i.ibb.co/<ID>/image.gif
    // -------------------------------------------------------------------------
    else if ([rawUrl containsString:@"ibb.co/"]) {
        
        NSRegularExpression *ibbRegex =
            [NSRegularExpression regularExpressionWithPattern:@"https?://(?:www\\.)?ibb\\.co/([a-zA-Z0-9]+)"
                                                       options:NSRegularExpressionCaseInsensitive
                                                         error:nil];

        NSTextCheckingResult *match =
            [ibbRegex firstMatchInString:rawUrl
                                    options:0
                                        range:NSMakeRange(0, rawUrl.length)];

        if (match && match.numberOfRanges > 1) {
            NSString *fileId = [rawUrl substringWithRange:[match rangeAtIndex:1]];
            targetUrl = [NSString stringWithFormat:@"https://i.ibb.co/%@/image.gif", fileId];
            os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Resolved ibb: %{public}@ -> %{public}@", rawUrl, targetUrl);
        }
    }

    return twab_urlWithProxy(targetUrl);
}

static NSString *twab_processGifLine(NSString *rawText, NSString *linePrefix, NSMutableString *tagsPart, NSString *middlePart) {
    os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Candidate text detected: %{public}@", rawText);
    NSError *regexErr = nil;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"https?://\\S+"
                                                                            options:NSRegularExpressionCaseInsensitive
                                                                              error:&regexErr];
    if (regexErr) {
        os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Regex error: %{public}@", regexErr.localizedDescription);
    } else {
        NSTextCheckingResult *match = [regex firstMatchInString:rawText options:0 range:NSMakeRange(0, rawText.length)];
        
        if (match && match.range.location != NSNotFound) {
            NSString *rawGifUrl = [rawText substringWithRange:match.range];
            os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Extracted RAW URL: %{public}@", rawGifUrl);
            
            NSString *resolvedUrl = twab_resolveDirectMediaUrl(rawGifUrl);
            if (!resolvedUrl.length) return nil;
            
            NSString *gifId = @"custom_gif";
            
            if (![tagsPart containsString:@"gifs="]) {
                NSString *placeholder = [rawGifUrl stringByReplacingOccurrencesOfString:@"https://" withString:@""];
                NSUInteger end = placeholder.length > 0 ? placeholder.length - 1 : 0;
                
                NSString *gifTag = [NSString stringWithFormat:@"gifs=0-%lu|%@|%@", 
                                    (unsigned long)end, gifId, resolvedUrl];
                
                [tagsPart insertString:[NSString stringWithFormat:@"%@;", gifTag] atIndex:1];
                
                NSString *finalGifLine = [NSString stringWithFormat:@"%@%@%@", tagsPart, middlePart, placeholder];
                os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Injecting combined line: %{public}@", finalGifLine);
                
                return finalGifLine;
            } else {
                os_log(OS_LOG_DEFAULT, "[TWAB-GIF] 'gifs=' tag already present. Skipping.");
            }
        } else {
            os_log(OS_LOG_DEFAULT, "[TWAB-GIF] Regex failed to find valid URL in text.");
        }
    }
    return nil;
}

// Due to limitations, we cannot use special modifiers for other emotions
// also some characters (such as zero‑width spaces, etc.) disrupt Twitch's internals
// therefore, we clean the text
static NSString *twab_cleanModifiers(NSString *text) {
    if (!text.length) return text;

    NSUInteger len = text.length;
    unichar *buf = malloc(len * sizeof(unichar));
    if (!buf) return text;
    
    [text getCharacters:buf range:NSMakeRange(0, len)];
    NSUInteger outLen = 0;
    
    for (NSUInteger i = 0; i < len; i++) {
        unichar c = buf[i];
        
        // Zero-width spaces, joiners, formatting, variation selectors (BMP)
        if (c == 0x200B || c == 0x200C || c == 0x200D || c == 0x200E || c == 0x200F || 
            c == 0xFEFF || c == 0x2060 || (c >= 0xFE00 && c <= 0xFE0F)) {
            continue;
        }
        
        // U+E0000 - U+E01EF tag characters & variation selector supplements
        // High surrogate 0xDB40 + Low surrogate 0xDC00..0xDFFF
        if (c == 0xDB40 && i + 1 < len) {
            unichar nextC = buf[i + 1];
            if (nextC >= 0xDC00 && nextC <= 0xDFFF) {
                i++; 
                continue;
            }
        }
        
        buf[outLen++] = c;
    }
    
    NSString *cleaned = [[NSString alloc] initWithCharactersNoCopy:buf length:outLen freeWhenDone:YES];
    
    if (![cleaned containsString:@"!"]) {
        return cleaned;
    }

    static NSSet<NSString *> *modifiers = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        modifiers = [NSSet setWithObjects:@"r!", @"l!", @"v!", @"h!", @"s!", @"w!", @"c!", @"p!", @"z!", nil];
    });

    NSArray<NSString *> *words = [cleaned componentsSeparatedByString:@" "];
    NSMutableArray<NSString *> *cleanWords = [NSMutableArray arrayWithCapacity:words.count];

    for (NSString *word in words) {
        if (![modifiers containsObject:[word lowercaseString]]) {
            [cleanWords addObject:word];
        }
    }

    return [cleanWords componentsJoinedByString:@" "];
}

// "NOTE: It’s possible for a message to begin with with \001ACTION when /me is used by a user in chat. 
// In these cases emote positions should be considered to begin after \001ACTION, 
// which includes its succeeding whitespace"
// https://dev.twitch.tv/docs/chat/irc/
static NSUInteger twab_actionOffset(NSString *text) {
    static NSString *actionPrefix = @"\001ACTION ";
    return [text hasPrefix:actionPrefix] ? actionPrefix.length : 0;
}


static NSString *twab_injectIRCEmotes(NSString *line) {
    if (![line hasPrefix:@"@"]) return nil;
    NSRange privmsg = [line rangeOfString:@" PRIVMSG #"];
    if (privmsg.location == NSNotFound) return nil;

    NSRange textSep = [line rangeOfString:@" :"
                                  options:0
                                    range:NSMakeRange(privmsg.location,
                                                      line.length - privmsg.location)];
    if (textSep.location == NSNotFound) return nil;
    NSUInteger textStart = textSep.location + 2;
    if (textStart >= line.length) return nil;

    NSString *rawText = [line substringFromIndex:textStart];
    NSString *text = twab_cleanModifiers(rawText);

    NSString *linePrefix = [line substringToIndex:textStart];

    NSRange tagsEnd = [line rangeOfString:@" :"];
    if (tagsEnd.location == NSNotFound) return nil;

    NSString *rawTags = [line substringToIndex:tagsEnd.location];
    NSMutableString *tagsPart = [rawTags mutableCopy];    
    
    // NSString *middlePart = [line substringWithRange:NSMakeRange(tagsEnd.location, textStart - tagsEnd.location)];
    
    // // Show some media formats
    // if (twab_isMediaText(text)) {
    //     NSString *mediaLine = twab_processGifLine(text, linePrefix, tagsPart, middlePart);
    //     if(mediaLine) return mediaLine;
    // }

    NSString *roomId = twab_extractTag(tagsPart, @"room-id");
    if (roomId.length) twab_loadChannelEmotes(roomId);

    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *emotesMap = [NSMutableDictionary dictionary];
    
    NSUInteger utf16Len = text.length;
    unichar buffer[utf16Len];
    [text getCharacters:buffer range:NSMakeRange(0, utf16Len)];
    
    // 0 if there is no action and action.length otherwise
    // check description above the function
    NSUInteger actionOffset = twab_actionOffset(text);

    NSUInteger wordStartUTF16 = 0;
    
    for (NSUInteger i = 0; i <= utf16Len; i++) {
        BOOL isEnd = (i == utf16Len);
        unichar c = isEnd ? ' ' : buffer[i];
        BOOL isSpace = (c == ' ');

        if (isSpace || isEnd) {
            NSUInteger wordUTF16Len = i - wordStartUTF16;
            if (wordUTF16Len > 0) {
                NSString *word = [[NSString alloc] initWithCharacters:&buffer[wordStartUTF16] length:wordUTF16Len];
                
                NSString *fakeId = twab_fakeIdForWord(word, roomId); 
                
                if (fakeId) {
                    NSUInteger start = wordStartUTF16 - actionOffset;
                    NSUInteger end = i - 1 - actionOffset; 
                    NSString *rangeStr = [NSString stringWithFormat:@"%lu-%lu", (unsigned long)start, (unsigned long)end];
                    
                    if (!emotesMap[fakeId]) {
                        emotesMap[fakeId] = [NSMutableArray array];
                    }
                    [emotesMap[fakeId] addObject:rangeStr];
                }
            }
            wordStartUTF16 = i + 1;
        }
    }

    if (emotesMap.count == 0) {
        if ([text isEqualToString:rawText]) return nil; 
        return [linePrefix stringByAppendingString:text];
    }

    NSMutableArray<NSString *> *newEntries = [NSMutableArray arrayWithCapacity:emotesMap.count];
    for (NSString *fakeId in emotesMap) {
        NSString *ranges = [emotesMap[fakeId] componentsJoinedByString:@","];
        [newEntries addObject:[NSString stringWithFormat:@"%@:%@", fakeId, ranges]];
    }

    NSString *combined = [newEntries componentsJoinedByString:@"/"];
    
    NSString *newTags;
    NSRange emotesTag = [tagsPart rangeOfString:@"emotes="];
    if (emotesTag.location == NSNotFound) {
        if (tagsPart.length > 0 && ![tagsPart hasSuffix:@";"]) {
            [tagsPart appendString:@";"];
        }
        newTags = [tagsPart stringByAppendingFormat:@"emotes=%@", combined];
    } else {
        NSUInteger valStart = emotesTag.location + emotesTag.length;
        NSRange semicolon = [tagsPart rangeOfString:@";"
                                             options:0
                                               range:NSMakeRange(valStart, tagsPart.length - valStart)];
        NSUInteger valEnd = (semicolon.location == NSNotFound) ? tagsPart.length : semicolon.location;
        NSString *existing = [tagsPart substringWithRange:NSMakeRange(valStart, valEnd - valStart)];
        NSString *newVal = existing.length ? [existing stringByAppendingFormat:@"/%@", combined] : combined;
        newTags = [NSString stringWithFormat:@"%@emotes=%@%@",
                    [tagsPart substringToIndex:emotesTag.location],
                    newVal,
                    [tagsPart substringFromIndex:valEnd]];
    }

    NSString *lineMiddle = [line substringWithRange:NSMakeRange(tagsEnd.location, textStart - tagsEnd.location)];
    return [newTags stringByAppendingFormat:@"%@%@", lineMiddle, text];
}

static NSString *twab_buildMediaLine(NSString *line) {
    if (![line hasPrefix:@"@"]) return nil;
    NSRange privmsg = [line rangeOfString:@" PRIVMSG #"];
    if (privmsg.location == NSNotFound) return nil;

    NSRange textSep = [line rangeOfString:@" :"
                                  options:0
                                    range:NSMakeRange(privmsg.location,
                                                      line.length - privmsg.location)];
    if (textSep.location == NSNotFound) return nil;
    NSUInteger textStart = textSep.location + 2;
    if (textStart >= line.length) return nil;

    NSString *rawText = [line substringFromIndex:textStart];
    NSString *text = twab_cleanModifiers(rawText);
    if (!twab_isMediaText(text)) return nil;

    NSString *linePrefix = [line substringToIndex:textStart];

    NSRange tagsEnd = [line rangeOfString:@" :"];
    if (tagsEnd.location == NSNotFound) return nil;

    NSString *rawTags = [line substringToIndex:tagsEnd.location];
    NSMutableString *tagsPart = [rawTags mutableCopy];

    NSString *middlePart = [line substringWithRange:NSMakeRange(tagsEnd.location, textStart - tagsEnd.location)];

    return twab_processGifLine(text, linePrefix, tagsPart, middlePart);
}

/**
 * Replace IRC CLEARMSG & CLEARCHAT with NOTICE
 * so the <Message deleted> will not hide messages
 * 
 * NOTICE itself will be displayed in chat as a system message
 */
static NSString *twab_buildNoticeFromClearMsg(NSString *line) {
    if (!line) return nil;
    // os_log(OS_LOG_DEFAULT, "[TWAB-ClearMessage] incoming=%{public}@", line);
    NSString *user = twab_extractTag(line, @"login");
    if (!user || user.length == 0) user = @"User";

    NSRange cmdRange = [line rangeOfString:@" CLEARMSG #"];
    if (cmdRange.location == NSNotFound) return nil;

    NSString *afterCmd = [line substringFromIndex:cmdRange.location + cmdRange.length];
    NSRange spaceRange = [afterCmd rangeOfString:@" "];
    if (spaceRange.location == NSNotFound) return nil;

    NSString *channel = [@"#" stringByAppendingString:[afterCmd substringToIndex:spaceRange.location]];

    NSString *msgText = @"";
    NSString *afterChannel = [afterCmd substringFromIndex:spaceRange.location];
    NSRange colonRange = [afterChannel rangeOfString:@" :"];
    
    if (colonRange.location != NSNotFound) {
        msgText = [afterChannel substringFromIndex:colonRange.location + colonRange.length];
        if (msgText.length > 10) {
            msgText = [[msgText substringToIndex:10] stringByAppendingString:@"..."];
        }
    }

    NSString* result = [NSString stringWithFormat:@"@msg-id=delete_message_success :tmi.twitch.tv NOTICE %@ :Message (%@) from %@ was deleted.", channel, msgText, user];
    os_log(OS_LOG_DEFAULT, "[TWAB-ClearMessage] %{public}@", result);
    return result;
}

static NSString *twab_buildNoticeFromClearChat(NSString *line) {
    if (!line) return nil;
    // os_log(OS_LOG_DEFAULT, "[TWAB-ClearChat] incoming=%{public}@", line);
    NSString *durationSec = twab_extractTag(line, @"ban-duration");

    NSRange cmdRange = [line rangeOfString:@" CLEARCHAT #"];
    if (cmdRange.location == NSNotFound) return nil;

    NSString *afterCmd = [line substringFromIndex:cmdRange.location + cmdRange.length];
    NSRange spaceRange = [afterCmd rangeOfString:@" "];
    if (spaceRange.location == NSNotFound) return nil;

    NSString *channel = [@"#" stringByAppendingString:[afterCmd substringToIndex:spaceRange.location]];

    NSString *afterChannel = [afterCmd substringFromIndex:spaceRange.location + 1];
    if ([afterChannel hasPrefix:@":"]) {
        afterChannel = [afterChannel substringFromIndex:1];
    }

    NSString *targetUser = [afterChannel stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (targetUser.length == 0) return nil;

    NSString* result = nil;
    if (durationSec.length > 0) {
        result = [NSString stringWithFormat:@"@msg-id=msg_timedout :tmi.twitch.tv NOTICE %@ :%@ was timed out for %@ seconds.", channel, targetUser, durationSec];
    } else {
        result = [NSString stringWithFormat:@"@msg-id=msg_timedout :tmi.twitch.tv NOTICE %@ :%@ was permanently banned.", channel, targetUser];
    }
    os_log(OS_LOG_DEFAULT, "[TWAB-ClearChat] %{public}@", result);
    return result;
}

void twab_claimChannelPointsGQL(NSString *channelId, NSString *claimId) {
    if (channelId.length == 0 || claimId.length == 0) return;

    NSDictionary *headers = GQLCachedHeaders;
    if (!headers || (!headers[@"Authorization"] && !headers[@"authorization"])) {
        os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Error: No cached GQL headers or missing Authorization token!");
        return;
    }

    NSURL *url = [NSURL URLWithString:@"https://gql.twitch.tv/gql"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    [request setAllHTTPHeaderFields:headers];

    NSDictionary *payload = @{
        @"operationName": @"ClaimChannelPoints",
        @"extensions": @{
            @"clientLibrary": @{
                @"name": @"apollo-ios",
                @"version": @"1.25.6"
            },
            @"persistedQuery": @{
                @"version": @1,
                @"sha256Hash": @"bb04fa30fb690d918db7776b4734f6ae86cd88e3029b4dabcf677eab0f9855b1"
            }
        },
        @"variables": @{
            @"input": @{
                @"channelID": channelId,
                @"claimID": claimId
            }
        }
    };

    NSError *jsonError = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&jsonError];
    if (jsonError || !jsonData) {
        os_log(OS_LOG_DEFAULT, "[TWAB-GQL] JSON Error: %{public}@", jsonError);
        return;
    }

    request.HTTPBody = jsonData;

    os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Claiming channel points: channelID=%{public}@, claimID=%{public}@", channelId, claimId);

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Network Error: %{public}@", error);
            return;
        }

        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
        NSString *responseString = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;

        os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Claim Response Status: %ld", (long)httpResponse.statusCode);
        os_log(OS_LOG_DEFAULT, "[TWAB-GQL] Claim Response Body: %{public}@", responseString ?: @"<empty>");
    }];

    [task resume];
}

static void twab_handlePointsClaimAvailable(NSString *rawString) {
    NSData *outerData = [rawString dataUsingEncoding:NSUTF8StringEncoding];
    if (!outerData) {
        return;
    }

    id outerObj = [NSJSONSerialization JSONObjectWithData:outerData options:0 error:nil];
    if (![outerObj isKindOfClass:[NSDictionary class]]) {
        return;
    }

    NSDictionary *notification = outerObj[@"notification"];
    if (![notification isKindOfClass:[NSDictionary class]]) {
        return;
    }

    NSString *notifType = notification[@"type"];
    if (![notifType isKindOfClass:[NSString class]] || ![notifType isEqualToString:@"pubsub"]) {
        return;
    }

    NSString *pubsubStr = notification[@"pubsub"];
    if (![pubsubStr isKindOfClass:[NSString class]] || pubsubStr.length == 0) {
        return;
    }

    NSData *innerData = [pubsubStr dataUsingEncoding:NSUTF8StringEncoding];
    if (!innerData) {
        return;
    }

    id innerObj = [NSJSONSerialization JSONObjectWithData:innerData options:0 error:nil];
    if (![innerObj isKindOfClass:[NSDictionary class]]) {
        return;
    }

    NSString *eventType = innerObj[@"type"];
    if (![eventType isKindOfClass:[NSString class]] || ![eventType isEqualToString:@"claim-available"]) {
        return;
    }

    NSDictionary *data = innerObj[@"data"];
    if (![data isKindOfClass:[NSDictionary class]]) {
        return;
    }

    NSDictionary *claim = data[@"claim"];
    if (![claim isKindOfClass:[NSDictionary class]]) {
        return;
    }

    NSString *claimID = claim[@"id"];
    NSString *channelID = claim[@"channel_id"];
    if (![claimID isKindOfClass:[NSString class]] || claimID.length == 0 ||
        ![channelID isKindOfClass:[NSString class]] || channelID.length == 0) {
        return;
    }

    os_log(OS_LOG_DEFAULT, "[TWAB-claim] channelID=%{public}@ claimID=%{public}@", channelID, claimID);
    twab_claimChannelPointsGQL(channelID, claimID);
}

// Wrap the completion handler to rewrite each received text frame.
//
// The same WebSocket task can have its `receiveMessageWithCompletionHandler:`
// reached through either the public class or the private subclass. Without
// the associated-object marker, we'd double-wrap the handler whenever both
// hook sites fire for the same call, processing the message twice.

static char twab_handlerWrappedKey;

typedef void (^twab_recvHandler)(NSURLSessionWebSocketMessage *message, NSError *error);

static twab_recvHandler twab_wrapHandler(twab_recvHandler h) {
    if (!h) return h;
    if (objc_getAssociatedObject(h, &twab_handlerWrappedKey)) return h;
    twab_recvHandler wrapped = ^(NSURLSessionWebSocketMessage *msg, NSError *err) {
        if (!msg || msg.type != NSURLSessionWebSocketMessageTypeString || !msg.string) {
            h(msg, err);
            return;
        }
        NSString *s = msg.string;
        unichar first = s.length ? [s characterAtIndex:0] : 0;
        if (first != '@' && first != ':' && first != 'P') {
            // os_log(OS_LOG_DEFAULT, "[TWAB-pubsub] %{public}@", msg.string);
            if([tweakDefaults boolForKey:TWABKeyPointAutoClaimEnabled]) {
                twab_handlePointsClaimAvailable(s);
            }
            h(msg, err);
            return;
        }
        if (![tweakDefaults boolForKey:TWABKeyEmotesEnabled]) {
            h(msg, err);
            return;
        }
        NSArray<NSString *> *lines = [s componentsSeparatedByString:@"\r\n"];
        NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:lines.count];
        BOOL changed = NO;
        for (NSString *line in lines) {
            if ([line containsString:@" CLEARMSG #"]) {
                NSString *mod = twab_buildNoticeFromClearMsg(line);
                if (mod) {
                    [out addObject:mod];
                    changed = YES;
                    continue;
                }
            } else if ([line containsString:@" CLEARCHAT #"]) {
                NSString *mod = twab_buildNoticeFromClearChat(line);
                if (mod) {
                    [out addObject:mod];
                    changed = YES;
                    continue;
                }
            } else if ([line containsString:@" PRIVMSG #"]) {
                // removing flags (https://github.com/Chatterino/chatterino2/issues/1772)
                NSString *processedLine = line;
                NSRange tagsEnd = [line rangeOfString:@" :"];
                if (tagsEnd.location != NSNotFound && [line hasPrefix:@"@"]) {
                    NSString *rawTags = [line substringToIndex:tagsEnd.location];
                    NSString *cleanTags = twab_removeTag(rawTags, @"flags");
                    processedLine = [cleanTags stringByAppendingString:[line substringFromIndex:tagsEnd.location]];
                }

                NSString *mediaLine = twab_buildMediaLine(processedLine);
                if (mediaLine) {
                    [out addObject:mediaLine];
                    [out addObject:processedLine];
                    changed = YES;
                    continue;
                }

                NSString *injected = twab_injectIRCEmotes(processedLine);
                if (injected) {
                    [out addObject:injected];
                    changed = YES;
                    continue;
                }

                if (![processedLine isEqualToString:line]) {
                    [out addObject:processedLine];
                    changed = YES;
                    continue;
                }
            }

            [out addObject:line];
        }
        if (changed) {
            NSString *joined = [out componentsJoinedByString:@"\r\n"];
            h([[NSURLSessionWebSocketMessage alloc] initWithString:joined], err);
        } else {
            h(msg, err);
        }
    };
    objc_setAssociatedObject(wrapped, &twab_handlerWrappedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return wrapped;
}

// NSURLSessionWebSocketTask (public) is sometimes the dispatch target; the
// concrete impl is __NSURLSessionWebSocketTask (private). Hook both.

%hook NSURLSessionWebSocketTask
- (void)receiveMessageWithCompletionHandler:(void (^)(NSURLSessionWebSocketMessage *, NSError *))handler {
    %orig(twab_wrapHandler(handler));
}
%end

%group PrivateWS
%hook __NSURLSessionWebSocketTask
- (void)receiveMessageWithCompletionHandler:(void (^)(NSURLSessionWebSocketMessage *, NSError *))handler {
    %orig(twab_wrapHandler(handler));
}
%end
%end

%ctor {
    %init;
    if (objc_getClass("__NSURLSessionWebSocketTask")) %init(PrivateWS);
    // NB: defaults for TWABKeyEmotesEnabled / TWABKeyEmotePrefetchEnabled
    // are set in Tweak.x's %ctor, NOT here — Logos doesn't guarantee
    // inter-file ctor ordering and tweakDefaults may be nil at this
    // point, making any setBool: silently fail.
    CleanupEmoteCache();
    twab_loadGlobalEmotes();
    
    twab_channelNames = [NSMutableDictionary dictionary];
}
