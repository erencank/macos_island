#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOBluetooth/IOBluetooth.h>
#import <objc/message.h>
#import <dlfcn.h>

typedef void (*MRMediaRemoteGetNowPlayingInfoFn)(dispatch_queue_t queue, void (^handler)(NSDictionary *info));
typedef void (*MRMediaRemoteGetNowPlayingApplicationIsPlayingFn)(dispatch_queue_t queue, void (^handler)(Boolean isPlaying));
typedef Boolean (*MRMediaRemoteSendCommandFn)(int command, id userInfo);
typedef void (*MRMediaRemoteSetElapsedTimeFn)(double elapsedTime);
typedef void (*MRMediaRemoteRegisterForNowPlayingNotificationsFn)(dispatch_queue_t queue);

@interface NSObject (IslandBluetoothBatteryPrivate)
- (uint8_t)batteryPercentSingle;
- (uint8_t)batteryPercentCombined;
- (uint8_t)batteryPercentLeft;
- (uint8_t)batteryPercentRight;
- (uint8_t)batteryPercentCase;
@end

/// Reads the live battery percentage for a connected Bluetooth device by re-fetching from
/// `IOBluetoothDevice.pairedDevices` and reading the private `uint8_t` battery getters directly in Objective-C.
int island_bt_get_battery_percent(const char *addressOrNameCStr) {
    @autoreleasepool {
        NSString *target = addressOrNameCStr ? [NSString stringWithUTF8String:addressOrNameCStr] : @"";
        NSString *lowerTarget = [target lowercaseString];

        NSArray *paired = [IOBluetoothDevice pairedDevices];
        if (!paired) return -1;

        for (IOBluetoothDevice *dev in paired) {
            if (![dev isKindOfClass:[IOBluetoothDevice class]]) continue;

            NSString *addr = [[dev addressString] lowercaseString] ?: @"";
            NSString *name = [[dev name] lowercaseString] ?: @"";

            BOOL matches = (lowerTarget.length == 0) ||
                           [addr isEqualToString:lowerTarget] ||
                           [name isEqualToString:lowerTarget] ||
                           (name.length > 0 && [lowerTarget containsString:name]) ||
                           (lowerTarget.length > 0 && [name containsString:lowerTarget]);

            if (!matches) continue;
            if (lowerTarget.length == 0 && ![dev isConnected]) continue;

            int best = -1;
            if ([dev respondsToSelector:@selector(batteryPercentSingle)]) {
                uint8_t val = [dev batteryPercentSingle];
                if (val > 0 && val <= 100) best = (int)val;
            }
            if (best <= 0 && [dev respondsToSelector:@selector(batteryPercentCombined)]) {
                uint8_t val = [dev batteryPercentCombined];
                if (val > 0 && val <= 100) best = (int)val;
            }
            if (best <= 0) {
                int left = 0, right = 0;
                if ([dev respondsToSelector:@selector(batteryPercentLeft)]) {
                    left = (int)[dev batteryPercentLeft];
                }
                if ([dev respondsToSelector:@selector(batteryPercentRight)]) {
                    right = (int)[dev batteryPercentRight];
                }
                if (left > 0 && right > 0) {
                    best = MIN(left, right);
                } else if (left > 0) {
                    best = left;
                } else if (right > 0) {
                    best = right;
                }
            }

            if (best > 0 && best <= 100) {
                return best;
            }
        }
        return -1;
    }
}

void island_bt_print_battery_percent(void) {
    const char *filter = getenv("ISLAND_BT_QUERY");
    int pct = island_bt_get_battery_percent(filter);
    printf("%d\n", pct);
    fflush(stdout);
}

static void *loadMediaRemote(void) {
    static void *handle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    });
    return handle;
}

int island_mr_send_command(int command) {
    void *handle = loadMediaRemote();
    if (!handle) return 0;
    MRMediaRemoteSendCommandFn fn = (MRMediaRemoteSendCommandFn)dlsym(handle, "MRMediaRemoteSendCommand");
    if (!fn) return 0;
    Boolean ok = fn(command, nil);
    usleep(80000);
    return ok ? 1 : 0;
}

void island_mr_send_command_play(void) { island_mr_send_command(0); }
void island_mr_send_command_pause(void) { island_mr_send_command(1); }
void island_mr_send_command_toggle(void) { island_mr_send_command(2); }
void island_mr_send_command_next(void) { island_mr_send_command(4); }
void island_mr_send_command_prev(void) { island_mr_send_command(5); }

int island_mr_seek_to(double seconds) {
    void *handle = loadMediaRemote();
    if (!handle) return 0;
    MRMediaRemoteSetElapsedTimeFn fn = (MRMediaRemoteSetElapsedTimeFn)dlsym(handle, "MRMediaRemoteSetElapsedTime");
    if (!fn) return 0;
    fn(seconds);
    return 1;
}

static uint64_t island_fnv1a_hash(NSData *data) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    uint64_t hash = 14695981039346656037ULL;
    for (NSUInteger i = 0; i < len; i++) {
        hash ^= bytes[i];
        hash *= 1099511628211ULL;
    }
    return hash;
}

static NSString *island_build_now_playing_json(
    NSDictionary *nowPlayingInfo,
    BOOL playingState,
    BOOL deduplicateArtwork,
    NSUInteger *lastArtworkLength,
    uint64_t *lastArtworkHash,
    NSString * __strong *lastArtworkTitle
) {
    if (!nowPlayingInfo || nowPlayingInfo.count == 0) {
        if (lastArtworkLength) *lastArtworkLength = 0;
        if (lastArtworkHash) *lastArtworkHash = 0;
        if (lastArtworkTitle) *lastArtworkTitle = nil;
        return @"{}";
    }

    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSString *title = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoTitle"];
    NSString *artist = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoArtist"];
    NSString *album = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoAlbum"];
    NSNumber *duration = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoDuration"];
    NSNumber *elapsed = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoElapsedTime"];
    NSNumber *rate = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"];
    NSDate *timestampDate = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
    NSData *artworkData = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoArtworkData"];

    if (title) out[@"title"] = title;
    if (artist) out[@"artist"] = artist;
    if (album) out[@"album"] = album;
    if (duration) out[@"duration"] = duration;

    BOOL isPlaying = playingState || (rate != nil && [rate doubleValue] > 0.01);
    out[@"isPlaying"] = @(isPlaying);

    double baseElapsed = elapsed ? [elapsed doubleValue] : 0.0;
    double playbackRate = rate ? [rate doubleValue] : (isPlaying ? 1.0 : 0.0);
    NSDate *nowDate = [NSDate date];
    if (isPlaying && timestampDate && [timestampDate isKindOfClass:[NSDate class]]) {
        NSTimeInterval delta = [nowDate timeIntervalSinceDate:timestampDate];
        if (delta > 0 && delta < 36000) {
            baseElapsed += delta * (playbackRate > 0.01 ? playbackRate : 1.0);
        }
    }
    out[@"elapsedTime"] = @(baseElapsed);
    out[@"playbackRate"] = @(playbackRate);
    out[@"timestamp"] = @([nowDate timeIntervalSince1970]);
    out[@"appName"] = @"Now Playing";

    if (artworkData && [artworkData isKindOfClass:[NSData class]] && artworkData.length > 0 && artworkData.length < 4 * 1024 * 1024) {
        if (deduplicateArtwork && lastArtworkLength && lastArtworkHash && lastArtworkTitle) {
            uint64_t artHash = island_fnv1a_hash(artworkData);
            BOOL sameTitle = (title == nil && *lastArtworkTitle == nil) || (title != nil && [*lastArtworkTitle isEqualToString:title]);
            if (sameTitle && artworkData.length == *lastArtworkLength && artHash == *lastArtworkHash) {
                out[@"artworkUnchanged"] = @YES;
            } else {
                out[@"artworkBase64"] = [artworkData base64EncodedStringWithOptions:0];
                *lastArtworkLength = artworkData.length;
                *lastArtworkHash = artHash;
                *lastArtworkTitle = [title copy];
            }
        } else {
            out[@"artworkBase64"] = [artworkData base64EncodedStringWithOptions:0];
        }
    } else if (deduplicateArtwork && lastArtworkLength && lastArtworkHash && lastArtworkTitle) {
        BOOL sameTitle = (title != nil && *lastArtworkTitle != nil && [*lastArtworkTitle isEqualToString:title]);
        if (!sameTitle) {
            *lastArtworkLength = 0;
            *lastArtworkHash = 0;
            *lastArtworkTitle = nil;
        }
    }

    NSError *err = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:out options:0 error:&err];
    if (jsonData && !err) {
        return [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] ?: @"{}";
    }
    return @"{}";
}

static void island_fetch_now_playing_sync(
    MRMediaRemoteGetNowPlayingInfoFn getInfo,
    MRMediaRemoteGetNowPlayingApplicationIsPlayingFn getPlaying,
    NSDictionary * __strong *outInfo,
    BOOL *outPlaying
) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSDictionary *nowPlayingInfo = nil;
    __block Boolean playingState = false;

    dispatch_queue_t bgQueue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);

    getPlaying(bgQueue, ^(Boolean isPlaying) {
        playingState = isPlaying;
        getInfo(bgQueue, ^(NSDictionary *info) {
            nowPlayingInfo = [info copy];
            dispatch_semaphore_signal(sem);
        });
    });

    dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC));
    dispatch_semaphore_wait(sem, timeout);

    if (outInfo) *outInfo = nowPlayingInfo;
    if (outPlaying) *outPlaying = playingState ? YES : NO;
}

void island_mr_query_now_playing_json(void) {
    @autoreleasepool {
        void *handle = loadMediaRemote();
        if (!handle) {
            printf("{}\n");
            fflush(stdout);
            return;
        }

        MRMediaRemoteGetNowPlayingInfoFn getInfo = (MRMediaRemoteGetNowPlayingInfoFn)dlsym(handle, "MRMediaRemoteGetNowPlayingInfo");
        MRMediaRemoteGetNowPlayingApplicationIsPlayingFn getPlaying = (MRMediaRemoteGetNowPlayingApplicationIsPlayingFn)dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");

        if (!getInfo || !getPlaying) {
            printf("{}\n");
            fflush(stdout);
            return;
        }

        NSDictionary *nowPlayingInfo = nil;
        BOOL playingState = NO;
        island_fetch_now_playing_sync(getInfo, getPlaying, &nowPlayingInfo, &playingState);

        NSString *jsonStr = island_build_now_playing_json(nowPlayingInfo, playingState, NO, NULL, NULL, NULL);
        printf("%s\n", [jsonStr UTF8String]);
        fflush(stdout);
    }
}

void island_mr_stream_now_playing_json(void) {
    @autoreleasepool {
        void *handle = loadMediaRemote();
        if (!handle) {
            printf("{}\n");
            fflush(stdout);
            return;
        }

        MRMediaRemoteGetNowPlayingInfoFn getInfo = (MRMediaRemoteGetNowPlayingInfoFn)dlsym(handle, "MRMediaRemoteGetNowPlayingInfo");
        MRMediaRemoteGetNowPlayingApplicationIsPlayingFn getPlaying = (MRMediaRemoteGetNowPlayingApplicationIsPlayingFn)dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
        MRMediaRemoteRegisterForNowPlayingNotificationsFn registerNotifications = (MRMediaRemoteRegisterForNowPlayingNotificationsFn)dlsym(handle, "MRMediaRemoteRegisterForNowPlayingNotifications");

        if (!getInfo || !getPlaying) {
            printf("{}\n");
            fflush(stdout);
            return;
        }

        // Exit promptly if stdin closes (parent terminated or called stop())
        dispatch_source_t stdinSource = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_READ,
            STDIN_FILENO,
            0,
            dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0)
        );
        dispatch_source_set_event_handler(stdinSource, ^{
            char buf[64];
            ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
            if (n <= 0) {
                _exit(0);
            }
        });
        dispatch_source_set_cancel_handler(stdinSource, ^{
            _exit(0);
        });
        dispatch_resume(stdinSource);

        // Belt-and-suspenders parent-exit guard
        dispatch_source_t ppidTimer = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_TIMER,
            0,
            0,
            dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0)
        );
        dispatch_source_set_timer(ppidTimer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(ppidTimer, ^{
            if (getppid() == 1) {
                _exit(0);
            }
        });
        dispatch_resume(ppidTimer);

        dispatch_queue_t emitQueue = dispatch_queue_create("com.island.mr-stream-emit", DISPATCH_QUEUE_SERIAL);
        __block NSUInteger lastArtworkLength = 0;
        __block uint64_t lastArtworkHash = 0;
        __block NSString *lastArtworkTitle = nil;
        __block NSString *lastPendingTitle = nil;
        __block uint64_t artworkRetryGeneration = 0;
        __block BOOL emitPending = NO;

        typedef NS_ENUM(NSInteger, IslandEmitMode) {
            IslandEmitModeNormal = 0,
            IslandEmitModeDeferredCheck = 1,
            IslandEmitModeLateArtworkOnly = 2
        };

        __block void (^emitSnapshot)(IslandEmitMode mode) = nil;
        __block __weak void (^weakEmitSnapshot)(IslandEmitMode mode) = nil;
        emitSnapshot = ^(IslandEmitMode mode) {
            @autoreleasepool {
                NSDictionary *nowPlayingInfo = nil;
                BOOL playingState = NO;
                island_fetch_now_playing_sync(getInfo, getPlaying, &nowPlayingInfo, &playingState);

                NSString *title = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoTitle"];
                NSData *artworkData = nowPlayingInfo[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
                BOOL hasTitle = (title != nil && title.length > 0);
                BOOL hasArtwork = (artworkData != nil && [artworkData isKindOfClass:[NSData class]] && artworkData.length > 0);

                if (mode == IslandEmitModeLateArtworkOnly && (!hasTitle || !hasArtwork)) {
                    return;
                }

                if (mode == IslandEmitModeNormal && hasTitle && !hasArtwork && ![title isEqualToString:lastPendingTitle]) {
                    lastPendingTitle = [title copy];
                    artworkRetryGeneration++;
                    uint64_t gen = artworkRetryGeneration;
                    dispatch_after(
                        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)),
                        emitQueue,
                        ^{
                            void (^strongEmit)(IslandEmitMode) = weakEmitSnapshot;
                            if (strongEmit && artworkRetryGeneration == gen) {
                                strongEmit(IslandEmitModeDeferredCheck);
                            }
                        }
                    );
                    return;
                }

                NSString *jsonStr = island_build_now_playing_json(
                    nowPlayingInfo,
                    playingState,
                    YES,
                    &lastArtworkLength,
                    &lastArtworkHash,
                    &lastArtworkTitle
                );
                printf("%s\n", [jsonStr UTF8String]);
                fflush(stdout);

                if (!hasTitle || hasArtwork) {
                    artworkRetryGeneration++;
                    lastPendingTitle = hasTitle ? [title copy] : nil;
                } else if (mode == IslandEmitModeDeferredCheck) {
                    uint64_t gen = artworkRetryGeneration;
                    NSArray<NSNumber *> *lateDelaysMs = @[@300, @800];
                    for (NSNumber *delayMs in lateDelaysMs) {
                        dispatch_after(
                            dispatch_time(DISPATCH_TIME_NOW, (int64_t)([delayMs longLongValue] * NSEC_PER_MSEC)),
                            emitQueue,
                            ^{
                                void (^strongEmit)(IslandEmitMode) = weakEmitSnapshot;
                                if (strongEmit && artworkRetryGeneration == gen && lastArtworkLength == 0) {
                                    strongEmit(IslandEmitModeLateArtworkOnly);
                                }
                            }
                        );
                    }
                }
            }
        };
        weakEmitSnapshot = emitSnapshot;

        void (^scheduleCoalescedEmit)(void) = ^{
            dispatch_async(emitQueue, ^{
                if (emitPending) return;
                emitPending = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_MSEC)), emitQueue, ^{
                    emitPending = NO;
                    emitSnapshot(IslandEmitModeNormal);
                });
            });
        };

        NSArray<NSString *> *notificationNames = @[
            @"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
            @"kMRMediaRemoteNowPlayingPlaybackQueueDidChangeNotification",
            @"MRMediaRemoteNowPlayingInfoDidChangeNotification",
            @"MRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification"
        ];

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        for (NSString *name in notificationNames) {
            [center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification * _Nonnull note) {
                (void)note;
                scheduleCoalescedEmit();
            }];
        }

        if (registerNotifications) {
            registerNotifications(dispatch_get_main_queue());
        }

        // Emit initial snapshot immediately
        dispatch_async(emitQueue, ^{
            emitSnapshot(IslandEmitModeNormal);
        });

        [[NSRunLoop currentRunLoop] addPort:[NSMachPort port] forMode:NSDefaultRunLoopMode];
        [[NSRunLoop currentRunLoop] run];
    }
}

// MARK: - AirDrop Outgoing Node Helper Functions (SFAirDropNode)

CGImageRef island_airdrop_node_copy_display_icon(id node) {
    if (!node) return NULL;
    SEL sel = NSSelectorFromString(@"displayIcon");
    if (![node respondsToSelector:sel]) return NULL;
    typedef CGImageRef (*DisplayIconFn)(id, SEL);
    DisplayIconFn fn = (DisplayIconFn)objc_msgSend;
    CGImageRef img = fn(node, sel);
    if (img) {
        CGImageRetain(img);
    }
    return img;
}

int island_airdrop_node_start_send(
    id node,
    NSString *bundleID,
    NSString *sessionID,
    NSArray *items,
    NSString *desc,
    CGImageRef previewImage
) {
    if (!node) return 0;
    SEL sel = NSSelectorFromString(@"startSendForBundleID:sessionID:items:description:previewImage:fromShareSheet:");
    if (![node respondsToSelector:sel]) return 0;
    typedef void (*StartSendFn)(id, SEL, NSString *, NSString *, NSArray *, NSString *, CGImageRef, BOOL);
    StartSendFn fn = (StartSendFn)objc_msgSend;
    fn(node, sel, bundleID, sessionID, items, desc, previewImage, NO);
    return 1;
}

int island_airdrop_node_cancel_send(id node) {
    if (!node) return 0;
    SEL sel = NSSelectorFromString(@"cancelSend");
    if (![node respondsToSelector:sel]) return 0;
    typedef void (*CancelSendFn)(id, SEL);
    CancelSendFn fn = (CancelSendFn)objc_msgSend;
    fn(node, sel);
    return 1;
}

