/**
 * Why didn't you use native autocomplete?
 * 
 * - It works only with emotes from gql's operation 'CurrentUserEmotes',  
 *   (e.g. global emotes and the ones that can be used at every channel (active subscriptions, unlocked emotes and others))  
 *   'CurrentUserEmotes' called once at home page or first launched stream
 *   Since 'CurrentUserEmotes' already has been injected with global 7tv, bttv and ffz emotes, 
 *   autocomplete works fine with them. But I didn't found the way 
 *   to trigger 'CurrentUserEmotes' or to inject in existing emote storage 
 * 
 * - I tried to hook UI controller ('Twitch.ChatSuggestionListController')
 *   and then append custom emotes to output list. It worked unstably 
 *   and had some limitations that I didn't figure out how to solve
 * 
 * So I decided to make another autocomplete and worked well
 * Somehow it works faster than the native one working with ~1000 custom emotes
 * compared to ~400 natives
 *
 * But since ':' is occupied by native autocomplete, '?' is used here 
 * 
 * 
 * UPD: 
 *      Twitch.EmoteManager has method (void)requestUserEmoteSetsUpdate
 *      it triggers 'CurrentUserEmotes query
 */

/** 
 * Difficulties with obtaining current channel's id
 * 
 * I tried to get current channel's id (or room id) by some other ways (without byte parsing)
 * but it didn't work:
 * - from ingoing IRC 
 *      won't work if there are 0 messages in chat and ROOMSTATE already has been sent in past
 * - from gql queries 
 *      every chat switch triggers 'ChatRestrictions' 
 *      and some other queries which includes channelId in payload 
 *      but if you try to spam switches between chats you'll get some 
 *      delays in queries - it very likely will unsynchronize query's channelId and the actual one  
 * - from UI (stream title)
 *      but it works quite bad since you need to support title extraction
 *      from offline chat, PiP and offline chat, online stream
 * 
 * So I found workaround (twab_ExtractChannelIdentity): 
 * 'Twitch.ChatInputView' has private ivar 'channelIdentity',
 * 'channelIdentity' starts with 8 bytes integer that represents 
 * current channelId (also there is a 'channelName' right after 
 * and some other things but it is unused for autocomplete logic)
 * channelId allows autocomplete to show suggestions list only 
 * for this exact room  
 */

#import "Emotes.h"

@interface TWABAutocompleteContext : NSObject
@property (nonatomic, copy) NSString *roomId;
@property (nonatomic, copy) NSDictionary *roomEmotes;
@end

@implementation TWABAutocompleteContext
@end

@interface TWABEmoteImageLoader : NSObject
+ (instancetype)sharedLoader;
- (void)loadImageWithURLString:(NSString *)urlString completion:(void(^)(UIImage *image))completion;
@end

@interface TWABEmoteCell : UITableViewCell
@property (nonatomic, strong) UIImageView *emoteImageView;
@end

@interface TWABSuggestionsView : UITableView <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, copy) NSArray<NSDictionary *> *items;
@property (nonatomic, copy) void (^onSelectText)(NSString *text);
@property (nonatomic, assign) NSInteger maxVisibleRows;
@property (nonatomic, strong) UIView *handleContainerView;
@property (nonatomic, weak) UIView *inputView;
@property (nonatomic, assign) BOOL isExpanded;           
@property (nonatomic, assign) CGFloat userExpandedHeight;
- (CGFloat)calculateTargetHeight;
@end

// Emotes of current chat input
TWABAutocompleteContext *activeContext = nil;

static const NSInteger kMaxEmoteSuggestions = 20;

// Autocomplete menu
static TWABSuggestionsView *overlayView = nil;

static __weak UITextView *inputChatViewText = nil;

NSArray<NSDictionary *> *twab_searchEmotes(NSString *query, NSDictionary<NSString *, NSDictionary *> *roomWords) {
    if (!query || query.length == 0 || !roomWords || roomWords.count == 0) {
        return @[];
    }

    NSString *lowerQuery = [query lowercaseString];
    NSUInteger queryLength = lowerQuery.length;

    NSMutableArray<NSDictionary *> *prefixMatches = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *substringMatches = [NSMutableArray array];

    [roomWords enumerateKeysAndObjectsUsingBlock:^(NSString *word, NSDictionary *entry, BOOL *stop) {
        NSString *lowerWord = [word lowercaseString];

        if ([lowerWord hasPrefix:lowerQuery]) {
            [prefixMatches addObject:entry];
        } 
        else if (queryLength > 1 && [lowerWord containsString:lowerQuery]) {
            [substringMatches addObject:entry];
        }
    }];

    NSComparator lengthAndAlphaComparator = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSString *wordA = [NSString stringWithFormat:@"%@", a[@"word"] ?: @""];
        NSString *wordB = [NSString stringWithFormat:@"%@", b[@"word"] ?: @""];

        if (wordA.length != wordB.length) {
            return wordA.length < wordB.length ? NSOrderedAscending : NSOrderedDescending;
        }
        return [wordA compare:wordB options:NSCaseInsensitiveSearch];
    };

    [prefixMatches sortUsingComparator:lengthAndAlphaComparator];

    if (prefixMatches.count >= kMaxEmoteSuggestions) {
        return [prefixMatches subarrayWithRange:NSMakeRange(0, kMaxEmoteSuggestions)];
    }

    NSMutableArray<NSDictionary *> *results = [NSMutableArray arrayWithArray:prefixMatches];
    
    if (substringMatches.count > 0) {
        [substringMatches sortUsingComparator:lengthAndAlphaComparator];

        NSUInteger spaceLeft = kMaxEmoteSuggestions - results.count;
        NSUInteger itemsToAdd = MIN(substringMatches.count, spaceLeft);

        if (itemsToAdd > 0) {
            [results addObjectsFromArray:[substringMatches subarrayWithRange:NSMakeRange(0, itemsToAdd)]];
        }
    }

    return results;
}

static NSString *twab_ExtractChannelIdentity(UIView *inputView) {
    if (!inputView) return nil;

    unsigned int ivarCount = 0;
    Ivar *ivars = class_copyIvarList([inputView class], &ivarCount);

    NSString *result = nil;

    for (unsigned int i = 0; i < ivarCount; i++) {
        const char *ivarNameChar = ivar_getName(ivars[i]);

        if (ivarNameChar && strcmp(ivarNameChar, "channelIdentity") == 0) {
            ptrdiff_t offset = ivar_getOffset(ivars[i]);
            uint8_t *structAddr =
                (uint8_t *)((uintptr_t)(__bridge void *)inputView + offset);

            int64_t rawId = *(int64_t *)structAddr;

            if (rawId > 0 && rawId < 1000000000000LL) {
                result = [NSString stringWithFormat:@"%lld", rawId];
            }

            break;
        }
    }

    if (ivars) free(ivars);
    return result;
}


static void twab_PrepareAutocompleteContext(UIView *inputView) {
    NSString *extractedRoomId = twab_ExtractChannelIdentity(inputView);
    
    if (!extractedRoomId.length) {
        os_log(OS_LOG_DEFAULT, "[TWAB-CONTEXT] Could not extract roomId from inputView");
        return;
    }
    
    // Check if room already has been loaded
    if (activeContext && 
        [activeContext.roomId isEqualToString:extractedRoomId] &&
        activeContext.roomEmotes != nil
    ) {
        os_log(OS_LOG_DEFAULT, "[TWAB-CONTEXT] Context already active for roomId: %{public}@ (Emotes count: %lu)", 
                extractedRoomId, (unsigned long)activeContext.roomEmotes.count);
        return;
    }
    
    __block NSMutableDictionary *combinedEmotes = [NSMutableDictionary dictionary];
    __block BOOL hasRoomCache = NO;

    dispatch_sync(twab_emoteQueue(), ^{
        NSDictionary *storage = twab_roomEmotesStorage();
        
        NSDictionary *globalDict = storage[TWAB_GLOBAL_ROOM];
        if (globalDict.count > 0) {
            [combinedEmotes addEntriesFromDictionary:globalDict];
        }
        
        NSDictionary *roomDict = storage[extractedRoomId];
        if (roomDict.count > 0) {
            [combinedEmotes addEntriesFromDictionary:roomDict];
            twab_touchRoomInLRU(extractedRoomId);
            hasRoomCache = YES;
        }
    });

    if (!hasRoomCache) {
        twab_loadChannelEmotes(extractedRoomId);
    }

    TWABAutocompleteContext *newContext = [[TWABAutocompleteContext alloc] init];
    newContext.roomId = extractedRoomId;
    newContext.roomEmotes = [combinedEmotes copy];

    activeContext = newContext;    

    os_log(OS_LOG_DEFAULT, "[TWAB-CONTEXT] Switched context -> RoomID: %{public}@, Loaded %lu emotes (Global + Room)", 
            newContext.roomId, (unsigned long)newContext.roomEmotes.count);
}

static UIColor* twab_BackgroundColor(void) {
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull trait) {
            if (trait.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return [UIColor colorWithRed:0.0549 green:0.0549 blue:0.0627 alpha:1.0]; // twitch's native colors
            } else {
                return [UIColor colorWithRed:0.9686 green:0.9686 blue:0.9725 alpha:1.0];
            }
        }];
    }
    return [UIColor colorWithRed:0.12 green:0.12 blue:0.14 alpha:1.0];
}

static UIColor* twab_TextColor(void) {
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull trait) {
            if (trait.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return [UIColor whiteColor]; 
            } else {
                return [UIColor blackColor]; 
            }
        }];
    }
    return [UIColor whiteColor];
}

static UIColor* twab_SeparatorColor(void) {
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull trait) {
            if (trait.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return [UIColor colorWithWhite:1.0 alpha:0.12];
            } else {
                return [UIColor colorWithWhite:0.0 alpha:0.12];
            }
        }];
    }
    return [UIColor colorWithWhite:1.0 alpha:0.12];
}

@implementation TWABEmoteImageLoader {
    NSCache<NSString *, UIImage *> *_imageCache;
}

+ (instancetype)sharedLoader {
    static TWABEmoteImageLoader *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[TWABEmoteImageLoader alloc] init];
    });
    return shared;
}

- (instancetype)init {
    if (self = [super init]) {
        _imageCache = [[NSCache alloc] init];
        _imageCache.countLimit = 300;
    }
    return self;
}

- (void)loadImageWithURLString:(NSString *)urlString completion:(void(^)(UIImage *image))completion {
    if (!urlString || urlString.length == 0) {
        if (completion) completion(nil);
        return;
    }

    UIImage *cachedImage = [_imageCache objectForKey:urlString];
    if (cachedImage) {
        if (completion) completion(cachedImage);
        return;
    }

    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        if (completion) completion(nil);
        return;
    }

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *image = nil;
        if (data && !error) {
            image = [UIImage imageWithData:data];
            if (image) {
                [self->_imageCache setObject:image forKey:urlString];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(image);
        });
    }];
    [task resume];
}
@end

@implementation TWABEmoteCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if (self = [super initWithStyle:style reuseIdentifier:reuseIdentifier]) {
        self.backgroundColor = [UIColor clearColor];
        
        self.textLabel.textColor = twab_TextColor();
        self.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        
        _emoteImageView = [[UIImageView alloc] init];
        _emoteImageView.contentMode = UIViewContentModeScaleAspectFit;
        _emoteImageView.clipsToBounds = YES;
        [self.contentView addSubview:_emoteImageView];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    
    CGFloat leftPadding = 12.0;
    CGFloat slotWidth   = 56.0; 
    CGFloat slotHeight  = 28.0; 
    CGFloat spacing     = 10.0; 
    
    CGFloat slotY = (self.contentView.bounds.size.height - slotHeight) / 2.0;
    self.emoteImageView.frame = CGRectMake(leftPadding, slotY, slotWidth, slotHeight);
    
    CGFloat textX = leftPadding + slotWidth + spacing;
    CGFloat textWidth = self.contentView.bounds.size.width - textX - leftPadding;
    self.textLabel.frame = CGRectMake(textX, 0, textWidth, self.contentView.bounds.size.height);
}

@end

static void twab_UpdateOverlayPosition(UIView *inputView) {
    if (!overlayView || overlayView.hidden || !inputView) return;
    
    UIWindow *window = inputView.window;
    if (!window || overlayView.items.count == 0) {
        overlayView.hidden = YES;
        return;
    }
    
    CGRect inputFrameInWindow = [inputView convertRect:inputView.bounds toView:nil];
    
    CGFloat topSafeArea = 0.0;
    if (@available(iOS 11.0, *)) {
        topSafeArea = window.safeAreaInsets.top;
    }
    
    CGFloat maxAvailableHeight = inputFrameInWindow.origin.y - topSafeArea - 8.0;
    if (maxAvailableHeight < 40.0) maxAvailableHeight = 40.0;
    
    CGFloat targetHeight = [overlayView calculateTargetHeight];
    CGFloat height = MIN(targetHeight, maxAvailableHeight);
    
    CGFloat width = inputFrameInWindow.size.width;
    CGFloat x = inputFrameInWindow.origin.x;
    CGFloat y = inputFrameInWindow.origin.y - height - 4.0;
    
    overlayView.frame = CGRectMake(x, y, width, height);
}

@implementation TWABSuggestionsView

- (instancetype)initWithFrame:(CGRect)frame style:(UITableViewStyle)style {
    if (self = [super initWithFrame:frame style:style]) {
        self.dataSource = self;
        self.delegate = self;
        self.maxVisibleRows = 3;
        self.isExpanded = NO;
        self.userExpandedHeight = 0;
        
        self.backgroundColor = twab_BackgroundColor();
        self.separatorColor = twab_SeparatorColor();
        self.layer.cornerRadius = 10.0;
        self.clipsToBounds = YES;
        self.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
        self.rowHeight = 40.0;
        self.showsVerticalScrollIndicator = YES;
        
        self.contentInset = UIEdgeInsetsMake(18.0, 0, 0, 0);
        self.scrollIndicatorInsets = UIEdgeInsetsMake(18.0, 0, 0, 0);
        
        _handleContainerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, frame.size.width, 18.0)];
        _handleContainerView.backgroundColor = twab_BackgroundColor();
        
        UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 36.0, 4.0)];
        pill.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
        pill.center = CGPointMake(_handleContainerView.bounds.size.width / 2.0, _handleContainerView.bounds.size.height / 2.0);
        pill.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.5];
        pill.layer.cornerRadius = 2.0;
        [_handleContainerView addSubview:pill];
        
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePanGesture:)];
        [_handleContainerView addGestureRecognizer:pan];
        
        [self addSubview:_handleContainerView];
        
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(twab_handleLayoutChange)
                                                     name:UIKeyboardDidChangeFrameNotification
                                                   object:nil];
        }
    return self;
}

- (void)twab_handleLayoutChange {
    if (self.hidden || !self.inputView) return;
    twab_UpdateOverlayPosition(self.inputView);
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (!_handleContainerView.hidden) {
        CGFloat topOffset = self.contentOffset.y;
        _handleContainerView.frame = CGRectMake(0, topOffset, self.bounds.size.width, 18.0);
        _handleContainerView.backgroundColor = twab_BackgroundColor();
        [self bringSubviewToFront:_handleContainerView];
    }
}

- (CGFloat)calculateTargetHeight {
    NSInteger totalCount = self.items.count;
    if (totalCount == 0) return 0;
    
    BOOL canExpand = totalCount > self.maxVisibleRows;
    CGFloat handleHeight = canExpand ? 18.0 : 0.0;
    
    CGFloat minHeight = (MIN(totalCount, self.maxVisibleRows) * self.rowHeight) + handleHeight;
    CGFloat totalContentHeight = (totalCount * self.rowHeight) + handleHeight;
    
    if (canExpand && self.isExpanded && self.userExpandedHeight > minHeight) {
        return MIN(self.userExpandedHeight, totalContentHeight);
    }
    
    return minHeight;
}

- (void)handlePanGesture:(UIPanGestureRecognizer *)pan {
    if (!self.superview || self.items.count <= self.maxVisibleRows) return;
    
    CGPoint translation = [pan translationInView:self.superview];
    [pan setTranslation:CGPointZero inView:self.superview];
    
    CGFloat currentBottom = self.frame.origin.y + self.frame.size.height;
    CGFloat handleHeight = 18.0;
    
    CGFloat minHeight = (MIN(self.items.count, self.maxVisibleRows) * self.rowHeight) + handleHeight;
    CGFloat maxAllowedHeight = self.superview.bounds.size.height * 0.6;
    CGFloat totalContentHeight = (self.items.count * self.rowHeight) + handleHeight;
    CGFloat maxHeight = MAX(minHeight, MIN(totalContentHeight, maxAllowedHeight));
    
    CGFloat newHeight = self.frame.size.height - translation.y;
    newHeight = MAX(minHeight, MIN(maxHeight, newHeight));
    
    if (newHeight > minHeight + 5.0) {
        self.isExpanded = YES;
        self.userExpandedHeight = newHeight;
    } else {
        self.isExpanded = NO;
        self.userExpandedHeight = minHeight;
    }
    
    CGFloat newY = currentBottom - newHeight;
    self.frame = CGRectMake(self.frame.origin.x, newY, self.frame.size.width, newHeight);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.items.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellID = @"TWABEmoteCell";
    TWABEmoteCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (!cell) {
        cell = [[TWABEmoteCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cellID];
    }
    
    NSDictionary *item = self.items[indexPath.row];
    NSString *name     = item[@"word"];
    NSString *provider = item[@"provider"];
    NSString *realId   = item[@"id"];
    NSNumber *animBox  = item[@"animated"];
    BOOL animated = [animBox isKindOfClass:NSNumber.class] && [animBox boolValue];

    NSURL *url = twab_computeEmoteCDNURL(provider, realId, animated, 1);
    NSString *urlString = url.absoluteString;

    cell.textLabel.text = name;
    cell.emoteImageView.image = nil;
    
    if (urlString.length > 0) {
        NSString *currentURL = urlString;
        cell.accessibilityHint = currentURL;
        
        [[TWABEmoteImageLoader sharedLoader] loadImageWithURLString:urlString completion:^(UIImage *image) {
            if ([cell.accessibilityHint isEqualToString:currentURL]) {
                cell.emoteImageView.image = image;
            }
        }];
    }
    
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row < self.items.count) {
        NSDictionary *item = self.items[indexPath.row];
        NSString *selectedText = item[@"name"] ?: item[@"word"] ?: @"";
        if (self.onSelectText && selectedText.length > 0) {
            self.onSelectText(selectedText);
        }
    }
}

- (void)setItems:(NSArray<NSDictionary *> *)items {
    _items = [items copy];
    [self reloadData];
    
    BOOL canExpand = _items.count > self.maxVisibleRows;
    CGFloat handleHeight = canExpand ? 18.0 : 0.0;
    
    _handleContainerView.hidden = !canExpand;
    
    UIEdgeInsets insets = UIEdgeInsetsMake(handleHeight, 0, 0, 0);
    self.contentInset = insets;
    self.scrollIndicatorInsets = insets;
    
    [self setContentOffset:CGPointMake(0, -handleHeight) animated:NO];
}

@end

static NSString *twab_GetCurrentQueryFromTextView(UITextView *tv) {
    if (!tv || ![tv isKindOfClass:[UITextView class]]) return nil;

    NSUInteger location = tv.selectedRange.location;
    if (location > tv.text.length) return nil;

    NSString *textBeforeCursor = [tv.text substringToIndex:location];
    if (!textBeforeCursor.length) return nil;

    NSRange questionRange = [textBeforeCursor rangeOfString:@"?" options:NSBackwardsSearch];
    if (questionRange.location == NSNotFound) return nil;

    if (questionRange.location > 0) {
        unichar charBefore = [textBeforeCursor characterAtIndex:questionRange.location - 1];
        if (![[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:charBefore]) {
            return nil;
        }
    }

    NSString *query = [textBeforeCursor substringFromIndex:questionRange.location + 1];

    if ([query rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound) {
        return nil;
    }

    return query;
}

static void twab_ReplaceQueryInTextView(UITextView *tv, NSString *replacementText) {
    if (!tv || ![tv isKindOfClass:[UITextView class]]) return;
    
    NSUInteger location = tv.selectedRange.location;
    NSString *plainText = tv.text;
    if (location > plainText.length) return;
    
    NSString *textBeforeCursor = [plainText substringToIndex:location];
    NSRange questionRange = [textBeforeCursor rangeOfString:@"?" options:NSBackwardsSearch];
    if (questionRange.location == NSNotFound) return;
    
    NSRange rangeToReplace = NSMakeRange(questionRange.location, location - questionRange.location);
    NSString *replacementWithSpace = [NSString stringWithFormat:@"%@ ", replacementText];
    
    if (tv.textStorage) {
        [tv.textStorage replaceCharactersInRange:rangeToReplace withString:replacementWithSpace];
    } else {
        NSMutableString *newText = [plainText mutableCopy];
        [newText replaceCharactersInRange:rangeToReplace withString:replacementWithSpace];
        tv.text = newText;
    }
    
    NSUInteger newCursorLocation = questionRange.location + replacementWithSpace.length;
    tv.selectedRange = NSMakeRange(newCursorLocation, 0);
    
    if ([tv.delegate respondsToSelector:@selector(textViewDidChange:)]) {
        [tv.delegate textViewDidChange:tv];
    }
}

%hook _TtC6Twitch13ChatInputView

- (void)layoutSubviews {
    %orig;
    if (overlayView && !overlayView.hidden) {
        twab_UpdateOverlayPosition((UIView *)self);
    }
}
- (void)sendButtonTapped {
    if (inputChatViewText.text.length > 0) {
        // Work only for inputs without EmoteAttachments
        if (![inputChatViewText.text containsString:@"\uFFFC"]) {
            NSString *processed = twab_bypassMessageDuplicate(inputChatViewText.text, LastSentMessage);
            inputChatViewText.text = processed;
        }

        os_log(OS_LOG_DEFAULT, "[TWAB-LastSent] LastMessage=%{public}@", LastSentMessage);
    }    
    %orig;
    if (overlayView) {
        overlayView.hidden = YES;
        overlayView.isExpanded = NO;
    }
}

- (BOOL)textView:(UITextView *)textView shouldChangeTextInRange:(NSRange)range replacementText:(NSString *)text {
    if ([text isEqualToString:@"\n"]) {
        if (textView.text.length > 0) {
            if (![inputChatViewText.text containsString:@"\uFFFC"]) {
                NSString *processed = twab_bypassMessageDuplicate(textView.text, LastSentMessage);
                textView.text = processed;
                os_log(OS_LOG_DEFAULT, "[TWAB-LastSent] LastMessage=%{public}@", LastSentMessage);
            }
        }
        if (overlayView) {
            overlayView.hidden = YES;
            overlayView.isExpanded = NO;
        }
    }
    return %orig;
}

- (void)textViewDidChange:(id)textView {
    %orig;
    
    static NSString *lastSingleMatch = nil;

    UIView *inputView = (UIView *)self;
    twab_PrepareAutocompleteContext(inputView);
    NSString *query = twab_GetCurrentQueryFromTextView((UITextView *)textView);

    if (query != nil && query.length > 0) {
        if (!overlayView) {
            overlayView = [[TWABSuggestionsView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
        }
        
        __weak UITextView *weakTv = (UITextView *)textView;
        overlayView.onSelectText = ^(NSString *selectedText) {
            if (weakTv) {
                twab_ReplaceQueryInTextView(weakTv, selectedText);
            }
            overlayView.hidden = YES;
            overlayView.isExpanded = NO; 
        };
        
        NSArray *searchResults = twab_searchEmotes(query, activeContext.roomEmotes);

        /**
         * Simple logic for emote autosubstition
         * if there is only one option in searchResult left
         * then substitute it without waiting for user's selection  
         * although it looks twitchy
         */
        // if (searchResults.count == 1) {
        //     NSString *match = searchResults.firstObject[@"word"];
        //     if (weakTv) {
        //         twab_ReplaceQueryInTextView(weakTv, match);
        //         if (overlayView) {
        //             overlayView.hidden = YES;
        //             overlayView.isExpanded = NO;
        //         }
        //         return;
        //     }
        // }

        /**
         * Slightly more complex logic
         * The substition occurs only if two consecutive 
         * insertions resulted in a same single option
         * 
         * Example: roomEmotes = ["Starege", "EZ"]
         * query = "s", searchResults = ["Starege"] <- do nothing 
         * query = "st", searchResults = ["Starege"] <- substitute (one option for the 2nd time)
         * 
         * Also there is an autosubstition for case insensitive exact match 
         */
        if (searchResults.count == 1) {
            NSString *match = searchResults.firstObject[@"word"];
            if (([query caseInsensitiveCompare:match] == NSOrderedSame) || 
                (query.length >= 2 && [match isEqualToString:lastSingleMatch])) {
                if (weakTv) twab_ReplaceQueryInTextView(weakTv, match);
                if (overlayView) {
                    overlayView.hidden = YES;
                    overlayView.isExpanded = NO;
                }
                lastSingleMatch = nil;
                return;
            }
            lastSingleMatch = match;
        } else {
            lastSingleMatch = nil;
        }

        overlayView.items = searchResults;
        [overlayView reloadData];
        
        UIWindow *window = inputView.window;
        if (window && overlayView.items.count > 0) {
            overlayView.inputView = (UIView *)self;
            
            if (overlayView.superview != window) {
                [window addSubview:overlayView];
            }
            
            overlayView.hidden = NO;
            [window bringSubviewToFront:overlayView];
            twab_UpdateOverlayPosition((UIView *)self);
        } else {
            if (overlayView) overlayView.hidden = YES;
        }
    } else {
        lastSingleMatch = nil;
        if (overlayView) {
            overlayView.hidden = YES;
            overlayView.isExpanded = NO; 
        }
    }
}

- (void)textViewDidBeginEditing:(UITextView *)textView {
    %orig(textView);
    inputChatViewText = textView;
}

- (void)textViewDidEndEditing:(id)textView {
    %orig;
    if (overlayView) {
        overlayView.hidden = YES;
        overlayView.isExpanded = NO;
    }
}

%end
