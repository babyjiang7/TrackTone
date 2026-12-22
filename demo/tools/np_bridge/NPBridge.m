// np_bridge.dylib — minimal MediaRemote per-client now-playing reader.
//
// The private MediaRemote APIs only answer processes with the right provenance;
// a plain self-built executable gets isPlaying=false / nil info. So this dylib is
// loaded *inside* /usr/bin/perl via DynaLoader: its constructor does the work,
// prints one JSON line to stdout and exits.
//
// Invoke:  NP_BRIDGE=1 /usr/bin/perl -e 'use DynaLoader; DynaLoader::dl_load_file($ARGV[0], 0) or die $!;' np_bridge.dylib
//
// Output:  [{"bundleIdentifier":"com.apple.Music","processIdentifier":123,"state":1,"playing":true,
//            "title":"…","artist":"…","album":"…","playbackRate":1}, …]
//   state: 1 playing · 2 paused · 3 stopped · 4 interrupted · 0 unknown (UINT32_MAX = no answer)
//
// API facts (see lyrimuse's nowplaying-clients.m for the reverse-engineered notes):
//   MRMediaRemoteGetNowPlayingClients(queue, ^(NSArray *clients))
//   MRMediaRemoteGetNowPlayingInfoForClient(client, NULL, 0, queue, ^(CFDictionaryRef info))   // 5 args
//   MRMediaRemoteGetPlaybackStateForClient(client, NULL, queue, ^(uint32_t state))            // 4 args

#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>

typedef void (*GetClientsFn)(dispatch_queue_t, void (^)(NSArray *));
typedef void (*GetInfoForClientFn)(void *, void *, long, dispatch_queue_t, void (^)(CFDictionaryRef));
typedef void (*GetPlaybackStateForClientFn)(void *, void *, dispatch_queue_t, void (^)(uint32_t));

#define WAIT(sem, ms) dispatch_semaphore_wait((sem), dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms) * NSEC_PER_MSEC))

static NSString *K(const char *suffix) {
    return [NSString stringWithFormat:@"kMRMediaRemoteNowPlayingInfo%s", suffix];
}

static NSString *stringOf(id obj) {
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj stringValue];
    return nil;
}

__attribute__((constructor))
static void np_bridge_run(void) {
    if (!getenv("NP_BRIDGE")) return;   // only when explicitly asked (perl passes the env)

    @autoreleasepool {
        void *handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (!handle) { fputs("[]\n", stdout); fflush(stdout); exit(0); }

        GetClientsFn getClients = (GetClientsFn)dlsym(handle, "MRMediaRemoteGetNowPlayingClients");
        GetInfoForClientFn getInfo = (GetInfoForClientFn)dlsym(handle, "MRMediaRemoteGetNowPlayingInfoForClient");
        GetPlaybackStateForClientFn getState = (GetPlaybackStateForClientFn)dlsym(handle, "MRMediaRemoteGetPlaybackStateForClient");
        if (!getClients || !getInfo || !getState) { fputs("[]\n", stdout); fflush(stdout); exit(0); }

        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);

        // 1) clients
        __block NSArray *clients = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        getClients(q, ^(NSArray *c) {
            clients = c ? [c copy] : nil;
            dispatch_semaphore_signal(sem);
        });
        WAIT(sem, 1500);

        NSMutableArray *out = [NSMutableArray array];
        for (id c in clients ?: @[]) {
            @autoreleasepool {
                id bidObj = ((id (*)(id, SEL))objc_msgSend)(c, sel_getUid("bundleIdentifier"));
                NSString *bundleID = stringOf(bidObj) ?: @"";
                int pid = 0;
                SEL pidSel = sel_getUid("processIdentifier");
                if ([c respondsToSelector:pidSel]) pid = ((int (*)(id, SEL))objc_msgSend)(c, pidSel);

                // 2) playback state
                __block uint32_t state = UINT32_MAX;
                dispatch_semaphore_t semState = dispatch_semaphore_create(0);
                getState(c, NULL, q, ^(uint32_t s) {
                    state = s;
                    dispatch_semaphore_signal(semState);
                });
                WAIT(semState, 800);

                // 3) now-playing info
                __block CFDictionaryRef infoRef = NULL;
                dispatch_semaphore_t semInfo = dispatch_semaphore_create(0);
                getInfo(c, NULL, 0, q, ^(CFDictionaryRef info) {
                    infoRef = info ? CFRetain(info) : NULL;
                    dispatch_semaphore_signal(semInfo);
                });
                WAIT(semInfo, 1200);

                NSDictionary *info = infoRef ? (__bridge NSDictionary *)infoRef : nil;
                NSNumber *rate = info[K("PlaybackRate")];
                // playing: state 1 = playing (needs rate != 0), 2/3/4 = not playing, else fall back to rate.
                BOOL playing = NO;
                switch (state) {
                    case 1: playing = (rate == nil || rate.doubleValue > 0); break;
                    case 2: case 3: case 4: playing = NO; break;
                    default: playing = (rate != nil && rate.doubleValue > 0); break;
                }

                NSMutableDictionary *d = [NSMutableDictionary dictionary];
                d[@"bundleIdentifier"] = bundleID;
                d[@"processIdentifier"] = @(pid);
                d[@"state"] = @(state);
                d[@"playing"] = @(playing);
                NSString *t = stringOf(info[K("Title")]);
                if (t) d[@"title"] = t;
                NSString *a = stringOf(info[K("Artist")]);
                if (a) d[@"artist"] = a;
                NSString *al = stringOf(info[K("Album")]);
                if (al) d[@"album"] = al;
                if (rate) d[@"playbackRate"] = rate;
                [out addObject:d];
                if (infoRef) CFRelease(infoRef);
            }
        }

        NSError *err = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:out options:0 error:&err];
        if (data) {
            fwrite(data.bytes, 1, data.length, stdout);
            fputc('\n', stdout);
        } else {
            fputs("[]\n", stdout);
        }
        fflush(stdout);
        exit(0);
    }
}
