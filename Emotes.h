#pragma once
#import <os/log.h>
#import <objc/runtime.h>
#import <UIKit/UIKit.h>

extern dispatch_queue_t twab_emoteQueue(void);

extern NSString *const TWAB_GLOBAL_ROOM;

extern NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSDictionary *> *> *twab_roomEmotesStorage(void);

extern void twab_touchRoomInLRU(NSString *roomId);

extern void twab_loadChannelEmotes(NSString *roomId);

extern NSURL *twab_computeEmoteCDNURL(NSString *provider, NSString *realId, BOOL animated, NSInteger requestedScale);

extern NSString *const kTwitchBypassSuffix;

extern NSString *twab_bypassMessageDuplicate(NSString *currentMessage, NSString *lastSentMessage);

extern NSString *LastSentMessage;