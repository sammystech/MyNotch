// MediaRemoteBridge — loaded INTO /usr/bin/perl by MyNotch.
//
// Since macOS 15.4 MediaRemote only answers Apple-signed processes, so a
// third-party app gets nothing from MRMediaRemoteGetNowPlayingInfo. Apple's
// own /usr/bin/perl still qualifies, so MyNotch runs
//   /usr/bin/perl -e '<DynaLoader stub>' MediaRemoteBridge.dylib
// and the stub calls `mynotch_np_main` (installed as an XSUB). From inside
// perl's process this file talks to MediaRemote and:
//   stdout: one JSON object per line, only when the state changes
//           {"title","artist","album","duration","elapsed","timestamp",
//            "rate","playing","bundle","parent", optional "artwork" (base64)}
//           or {"empty":true} when nothing is playing.
//           "artwork" appears when the track or its cover changed ("" = no cover).
//   stdin:  one command per line: play | pause | toggle | next | prev |
//           seek <seconds>. EOF (MyNotch quit or died) → exit.
// The function never returns to perl; it ends the process with exit().
//
// Everything MediaRemote is looked up with dlsym, so a missing symbol on some
// future macOS just yields less data instead of a crash.

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

typedef void (*GetInfoFn)(dispatch_queue_t, void (^)(CFDictionaryRef));
typedef void (*GetPlayingFn)(dispatch_queue_t, void (^)(Boolean));
typedef void (*GetClientFn)(dispatch_queue_t, void (^)(id));
typedef void (*RegisterFn)(dispatch_queue_t);
typedef Boolean (*SendCommandFn)(int, CFDictionaryRef);
typedef void (*SetElapsedFn)(double);
typedef CFStringRef (*ClientStringFn)(id);

static GetInfoFn      MRGetInfo;
static GetPlayingFn   MRGetPlaying;
static GetClientFn    MRGetClient;
static SendCommandFn  MRSendCommand;
static SetElapsedFn   MRSetElapsed;
static ClientStringFn MRClientBundle;
static ClientStringFn MRClientParent;

static dispatch_queue_t gQueue;          // serial: all state lives on it
static NSString *gLastLine;              // last JSON printed (without artwork)
static uint64_t gLastArtHash;            // 0 = no cover sent yet / none
static NSString *gLastTrack;             // which track that cover was sent for
static BOOL gRefreshPending;

// MediaRemote's key constants are CFStrings whose value is their own name;
// prefer the real symbol, fall back to that name.
static NSString *MRKey(void *lib, const char *name) {
    CFStringRef *p = (CFStringRef *)dlsym(lib, name);
    return p && *p ? (__bridge NSString *)*p : [NSString stringWithUTF8String:name];
}

static NSString *kTitle, *kArtist, *kAlbum, *kDuration, *kElapsed, *kTimestamp,
                *kRate, *kArtwork;

static uint64_t fnv1a(NSData *d) {
    const uint8_t *b = d.bytes;
    uint64_t h = 1469598103934665603ULL;
    for (NSUInteger i = 0; i < d.length; i++) { h ^= b[i]; h *= 1099511628211ULL; }
    return h ? h : 1;
}

static void emit(NSDictionary *obj) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    if (!json) return;
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

// Live streams can report an infinite duration, and NSJSONSerialization throws
// on infinity/NaN (that killed the helper), so those become 0.
static id num(id v) { return [v isKindOfClass:[NSNumber class]] && isfinite([v doubleValue]) ? v : @0; }
static id str(id v) { return [v isKindOfClass:[NSString class]] ? v : @""; }

static void publish(NSDictionary *info, BOOL playing, NSString *bundle, NSString *parent) {
    if (!info || ![str(info[kTitle]) length]) {
        if (![gLastLine isEqualToString:@"empty"]) {
            gLastLine = @"empty";
            gLastArtHash = 0;
            gLastTrack = nil;
            emit(@{ @"empty": @YES });
        }
        return;
    }
    NSDate *ts = [info[kTimestamp] isKindOfClass:[NSDate class]] ? info[kTimestamp] : [NSDate date];
    NSMutableDictionary *o = [@{
        @"title": str(info[kTitle]),
        @"artist": str(info[kArtist]),
        @"album": str(info[kAlbum]),
        @"duration": num(info[kDuration]),
        @"elapsed": num(info[kElapsed]),
        @"timestamp": @(ts.timeIntervalSince1970),
        @"rate": num(info[kRate]),
        @"playing": @(playing),
        @"bundle": bundle ?: @"",
        @"parent": parent ?: @"",
    } mutableCopy];

    NSData *art = [info[kArtwork] isKindOfClass:[NSData class]] ? info[kArtwork] : nil;
    uint64_t h = art.length ? fnv1a(art) : 0;
    // MyNotch drops the cover on every track change, so a new track always gets
    // its cover, even when the bytes match (next song on the same album).
    NSString *track = [@[ o[@"title"], o[@"artist"], o[@"album"], o[@"bundle"], o[@"parent"] ]
        componentsJoinedByString:@"\x1f"];
    BOOL artChanged = h != gLastArtHash || ![track isEqualToString:gLastTrack];

    NSData *keyJSON = [NSJSONSerialization dataWithJSONObject:o options:NSJSONWritingSortedKeys error:nil];
    NSString *key = [[NSString alloc] initWithData:keyJSON encoding:NSUTF8StringEncoding];
    if (!artChanged && [key isEqualToString:gLastLine]) return;   // nothing new
    gLastLine = key;
    if (artChanged) {
        gLastArtHash = h;
        gLastTrack = track;
        o[@"artwork"] = art.length ? [art base64EncodedStringWithOptions:0] : @"";
    }
    emit(o);
}

static void refresh(void) {
    if (!MRGetInfo) return;
    MRGetInfo(gQueue, ^(CFDictionaryRef cfInfo) {
        NSDictionary *info = [(__bridge NSDictionary *)cfInfo copy];
        void (^withPlaying)(BOOL) = ^(BOOL playing) {
            if (!MRGetClient) { publish(info, playing, nil, nil); return; }
            MRGetClient(gQueue, ^(id client) {
                NSString *b = nil, *p = nil;
                if (client && MRClientBundle) b = (__bridge NSString *)MRClientBundle(client);
                if (client && MRClientParent) p = (__bridge NSString *)MRClientParent(client);
                publish(info, playing, b, p);
            });
        };
        if (MRGetPlaying) {
            MRGetPlaying(gQueue, ^(Boolean playing) { withPlaying(playing); });
        } else {
            withPlaying([num(info[kRate]) doubleValue] > 0);
        }
    });
}

// Notifications arrive in bursts (title, then artwork, then rate…): coalesce.
static void scheduleRefresh(void) {
    if (gRefreshPending) return;
    gRefreshPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC), gQueue, ^{
        gRefreshPending = NO;
        refresh();
    });
}

static void handleCommand(NSString *line) {
    NSArray *parts = [line componentsSeparatedByString:@" "];
    NSString *verb = parts.firstObject;
    // MRCommand values: 0 play, 1 pause, 2 toggle, 4 next, 5 previous.
    int cmd = -1;
    if ([verb isEqualToString:@"play"]) cmd = 0;
    else if ([verb isEqualToString:@"pause"]) cmd = 1;
    else if ([verb isEqualToString:@"toggle"]) cmd = 2;
    else if ([verb isEqualToString:@"next"]) cmd = 4;
    else if ([verb isEqualToString:@"prev"]) cmd = 5;
    if (cmd >= 0 && MRSendCommand) MRSendCommand(cmd, NULL);
    if ([verb isEqualToString:@"seek"] && parts.count > 1 && MRSetElapsed) {
        MRSetElapsed([parts[1] doubleValue]);
        // MyNotch already moved its bar. If the player refused the seek (ads,
        // live streams) nothing changes here, so resend the real position.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), gQueue, ^{
            gLastLine = nil;
            refresh();
        });
    }
    scheduleRefresh();
}

__attribute__((visibility("default")))
void mynotch_np_main(void *perlInterp, void *cv) {
    (void)perlInterp; (void)cv;
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        void *lib = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
        if (!lib) { fprintf(stderr, "MediaRemote: dlopen failed\n"); exit(2); }
        MRGetInfo      = (GetInfoFn)dlsym(lib, "MRMediaRemoteGetNowPlayingInfo");
        MRGetPlaying   = (GetPlayingFn)dlsym(lib, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
        MRGetClient    = (GetClientFn)dlsym(lib, "MRMediaRemoteGetNowPlayingClient");
        MRSendCommand  = (SendCommandFn)dlsym(lib, "MRMediaRemoteSendCommand");
        MRSetElapsed   = (SetElapsedFn)dlsym(lib, "MRMediaRemoteSetElapsedTime");
        MRClientBundle = (ClientStringFn)dlsym(lib, "MRNowPlayingClientGetBundleIdentifier");
        MRClientParent = (ClientStringFn)dlsym(lib, "MRNowPlayingClientGetParentAppBundleIdentifier");
        RegisterFn reg = (RegisterFn)dlsym(lib, "MRMediaRemoteRegisterForNowPlayingNotifications");
        if (!MRGetInfo) { fprintf(stderr, "MediaRemote: no GetNowPlayingInfo\n"); exit(2); }

        kTitle     = MRKey(lib, "kMRMediaRemoteNowPlayingInfoTitle");
        kArtist    = MRKey(lib, "kMRMediaRemoteNowPlayingInfoArtist");
        kAlbum     = MRKey(lib, "kMRMediaRemoteNowPlayingInfoAlbum");
        kDuration  = MRKey(lib, "kMRMediaRemoteNowPlayingInfoDuration");
        kElapsed   = MRKey(lib, "kMRMediaRemoteNowPlayingInfoElapsedTime");
        kTimestamp = MRKey(lib, "kMRMediaRemoteNowPlayingInfoTimestamp");
        kRate      = MRKey(lib, "kMRMediaRemoteNowPlayingInfoPlaybackRate");
        kArtwork   = MRKey(lib, "kMRMediaRemoteNowPlayingInfoArtworkData");

        gQueue = dispatch_queue_create("mynotch.mediaremote", DISPATCH_QUEUE_SERIAL);
        if (reg) reg(gQueue);

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        for (NSString *n in @[ @"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
                               @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
                               @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
                               @"kMRMediaRemoteNowPlayingPlaybackQueueChangedNotification" ]) {
            [nc addObserverForName:n object:nil queue:nil usingBlock:^(NSNotification *note) {
                dispatch_async(gQueue, ^{ scheduleRefresh(); });
            }];
        }

        // Safety net for a missed notification; dedup keeps stdout quiet.
        dispatch_source_t tick = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
        dispatch_source_set_timer(tick, dispatch_time(DISPATCH_TIME_NOW, 0), 3 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
        dispatch_source_set_event_handler(tick, ^{ refresh(); });
        dispatch_resume(tick);

        // Commands on stdin; EOF means MyNotch is gone → leave with it.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            char buf[256];
            while (fgets(buf, sizeof buf, stdin)) {
                NSString *line = [[NSString stringWithUTF8String:buf]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (line.length) dispatch_async(gQueue, ^{ handleCommand(line); });
            }
            exit(0);
        });

        CFRunLoopRun();   // MediaRemote notifications are delivered via the main run loop
    }
    exit(0);
}
