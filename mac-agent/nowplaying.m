// libnowplaying.dylib — prints the Mac's Now Playing info as one line of JSON.
//
// Since macOS 15.4, MediaRemote only answers processes Apple allowlists, which no longer
// includes third-party apps. /usr/bin/perl is allowlisted, so macremoted runs:
//   /usr/bin/perl -e '<load this dylib with DynaLoader and call np_print>'
// This library only reads; it never sends commands.
//
// Output: {"title","artist","album","app","bundleID","pid","playing","duration","elapsed",
//          "artwork" (base64, when MediaRemote provides it and it is ≤ 400 KB)} or {} when nothing plays.

#import <AppKit/AppKit.h>
#include <dlfcn.h>
#include <stdio.h>

typedef void (*MRGetInfo)(dispatch_queue_t, void (^)(NSDictionary *));
typedef void (*MRGetPID)(dispatch_queue_t, void (^)(int));
typedef void (*MRGetPlaying)(dispatch_queue_t, void (^)(BOOL));

static id value(NSDictionary *info, NSString *suffix) {
    return info[[@"kMRMediaRemoteNowPlayingInfo" stringByAppendingString:suffix]];
}

void np_print(void) {
    @autoreleasepool {
        void *handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        MRGetInfo getInfo = handle ? (MRGetInfo)dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") : NULL;
        MRGetPID getPID = handle ? (MRGetPID)dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationPID") : NULL;
        MRGetPlaying getPlaying = handle ? (MRGetPlaying)dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying") : NULL;
        if (!getInfo) { printf("{\"error\":\"MediaRemote unavailable\"}\n"); fflush(stdout); return; }

        dispatch_queue_t queue = dispatch_queue_create("nowplaying", NULL);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_time_t (^deadline)(void) = ^{ return dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC); };

        __block NSDictionary *info = nil;
        getInfo(queue, ^(NSDictionary *d) { info = d; dispatch_semaphore_signal(done); });
        dispatch_semaphore_wait(done, deadline());

        __block int pid = 0;
        if (getPID) {
            getPID(queue, ^(int p) { pid = p; dispatch_semaphore_signal(done); });
            dispatch_semaphore_wait(done, deadline());
        }
        __block BOOL playing = NO;
        __block BOOL knowPlaying = NO;
        if (getPlaying) {
            getPlaying(queue, ^(BOOL p) { playing = p; knowPlaying = YES; dispatch_semaphore_signal(done); });
            dispatch_semaphore_wait(done, deadline());
        }

        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        NSString *title = value(info, @"Title");
        if (info.count > 0 && [title isKindOfClass:NSString.class] && title.length > 0) {
            out[@"title"] = title;
            for (NSString *key in @[@"Artist", @"Album"]) {
                id v = value(info, key);
                if ([v isKindOfClass:NSString.class] && [v length] > 0) out[key.lowercaseString] = v;
            }
            NSNumber *rate = value(info, @"PlaybackRate");
            double playbackRate = [rate isKindOfClass:NSNumber.class] ? rate.doubleValue : 0;
            out[@"playing"] = (knowPlaying ? playing : playbackRate > 0) ? @YES : @NO;

            NSNumber *duration = value(info, @"Duration");
            if ([duration isKindOfClass:NSNumber.class] && duration.doubleValue > 0) out[@"duration"] = duration;
            NSNumber *elapsed = value(info, @"ElapsedTime");
            NSDate *stamp = value(info, @"Timestamp");
            if ([elapsed isKindOfClass:NSNumber.class]) {
                double e = elapsed.doubleValue;
                if ([stamp isKindOfClass:NSDate.class] && playbackRate > 0) e += -stamp.timeIntervalSinceNow * playbackRate;
                if ([duration isKindOfClass:NSNumber.class] && duration.doubleValue > 0) e = MIN(e, duration.doubleValue);
                out[@"elapsed"] = @(MAX(e, 0));
            }
            NSData *art = value(info, @"ArtworkData");
            if ([art isKindOfClass:NSData.class] && art.length > 0 && art.length <= 400 * 1024) {
                out[@"artwork"] = [art base64EncodedStringWithOptions:0];
            }
            if (pid > 0) {
                out[@"pid"] = @(pid);
                NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                if (app.localizedName) out[@"app"] = app.localizedName;
                if (app.bundleIdentifier) out[@"bundleID"] = app.bundleIdentifier;
            }
        }

        NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
        fwrite(json.bytes, 1, json.length, stdout);
        fputc('\n', stdout);
        fflush(stdout);
    }
}
