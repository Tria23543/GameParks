//
//  AppAssetManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/25/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "AppAssetManager.h"
#import "CryptoManager.h"
#import "Utils.h"
#import "HttpResponse.h"
#import "AppAssetRetriever.h"
#import <UIKit/UIKit.h> // v2.68: suspension drain is foreground-only

@implementation AppAssetManager {
    NSOperationQueue* _opQueue;
    id<AppAssetCallback> _callback;
    // GP v2.5 (A-64): keys (host UUID | app id | name hash) with a
    // retriever already queued/running, so duplicate fetches are
    // not stacked. GP v2.6 (B-01): the value is the retriever itself,
    // so a later retrieve can tell a live retriever from a cancelled
    // one whose key was never cleaned up, and a stale completion
    // block can tell it is no longer the retriever for its key.
    NSMutableDictionary<NSString*, AppAssetRetriever*>* _inFlightRetrievers;
    // GP v2.6 (B-31): keys whose last completed (non-cancelled)
    // retrieval left no file on disk — the host serves no art for
    // them — stamped with when that was learned. They are not
    // re-requested on every trigger; an entry expires after
    // GPNoArtRetrySeconds (so a transient outage cannot strand a
    // cover for the whole session) and a host's entries are cleared
    // whenever its app-list signature changes.
    NSMutableDictionary<NSString*, NSDate*>* _noArtAppKeys;
    // GP v2.7 (C-01): per-host box-art epoch, bumped whenever the
    // host's app-list signature changes. A retriever captures the
    // epoch when it is created; if the epoch has moved by the time
    // it is about to write, its art predates the change and the
    // write is skipped (the file is left absent, so it is
    // re-fetched by the fresh retriever queued in the same pass).
    NSMutableDictionary<NSString*, NSNumber*>* _artEpochsByHost;
    // GP v2.7 (C-12): lock for the read-modify-write of the
    // persisted signature dictionary in NSUserDefaults, which the
    // B-03 code performed unsynchronised — two concurrent retrieves
    // for different hosts could copy the same stored dictionary and
    // the later write lost the earlier host's signature update.
    NSObject* _signatureLock;
    // Review-11 B-L7: stop epochs. stopRetrieving bumps the
    // global epoch, stopRetrievingForHost: the host's. A
    // retriever captures both at creation; its stale-write
    // re-queue fires only if neither has moved — a stop (host
    // removed, app backgrounded, leaving the screens) since
    // creation means nobody wants that work restarted.
    NSUInteger _globalStopEpoch;
    NSMutableDictionary<NSString*, NSNumber*>* _stopEpochsByHost;
    // v2.68: retrieval suspension (launch/stream). Guarded
    // by @synchronized(self) — retrieve callers are main-
    // queue in practice, but the re-queue completion and
    // legacy callers must not race the flag either way.
    // Hosts asked to retrieve while suspended are kept by
    // UUID and drained once on unsuspend (foreground only).
    BOOL _retrievalSuspended;
    NSMutableDictionary<NSString*, TemporaryHost*>* _suspendedHosts;
}

static const int MAX_REQUEST_COUNT = 4;

// FNV-1a-32 over the UTF-8 bytes: stable across launches, unlike
// -[NSString hash], whose algorithm is not guaranteed stable.
// GP v2.6 (B-43): the accumulation is done in a uint32_t so it wraps
// at 32 bits — this is now genuinely FNV-1a-32 (offset basis
// 2166136261, prime 16777619), matching the name. Filenames derived
// from it change once versus v2.5, so each cover is re-fetched once.
+ (NSUInteger) stableHashOfString:(NSString*)string {
    // Audit D-20: FNV-1a-64 (was 32-bit): signature and
    // filename collisions at 32 bits could serve another
    // game's art / skip a needed refresh. Cache files
    // re-fetch once under the longer names.
    uint64_t hash = 1469598103934665603ull;
    const char *bytes = [string UTF8String];
    for (NSUInteger i = 0; bytes[i] != '\0'; i++) {
        hash ^= (unsigned char)bytes[i];
        hash *= 1099511628211ull;
    }
    return (NSUInteger)hash;
}

// Review-7: the host UUID and app ID come from the server and
// were used verbatim as path components — a UUID or ID
// containing "/" or ".." could write/delete box art outside the
// cache directory. Keep only path-safe characters; real UUIDs
// (hex + dashes) and numeric app IDs pass through unchanged, so
// existing caches are not invalidated.
+ (NSString*) safePathComponent:(NSString*)component {
    NSMutableString *safe = [NSMutableString stringWithCapacity:component.length];
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"];
    for (NSUInteger i = 0; i < component.length; i++) {
        unichar c = [component characterAtIndex:i];
        [safe appendString:[allowed characterIsMember:c]
            ? [NSString stringWithCharacters:&c length:1] : @"_"];
    }
    if (safe.length == 0) {
        return [NSString stringWithFormat:@"%016lx",
                (unsigned long)[AppAssetManager stableHashOfString:component ?: @""]];
    }
    // Review-13 B-L15: sanitising must not COLLIDE distinct
    // components ("a/b" vs "a_b" shared one cache directory,
    // one host's art served for another). When sanitisation
    // changed anything, suffix a stable hash of the raw value.
    // Real UUIDs / numeric ids pass through unchanged, so the
    // existing cache survives.
    if (![safe isEqualToString:component]) {
        return [NSString stringWithFormat:@"%@-%016lx", safe,
                (unsigned long)[AppAssetManager stableHashOfString:component ?: @""]];
    }
    return safe;
}

+ (NSString*) boxArtPathForApp:(TemporaryApp*)app {
    return [AppAssetManager boxArtPathForApp:app host:app.host];
}

+ (NSString*) boxArtPathForApp:(TemporaryApp*)app host:(TemporaryHost*)host {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *filePath = [paths objectAtIndex:0];

    // GP v2.5 (cache invalidation, A-05): the version component
    // orphans every file cached by earlier versions in one place —
    // retriever, manager and the Swift catalog all resolve paths
    // through here. GP v2.9 (E-04): bumped "v25" -> "v29" — v2.8's
    // D-04 display change blesses any file that draws without
    // error, including blank-raster CORRUPT files written by
    // v2.7 and earlier whose raster decodes to nothing; orphaning
    // the pre-v2.9 cache once makes every cover re-fetch cleanly
    // under the v2.8+ retriever rules (which reject all-zero
    // rasters before writing). One-time cost: each cover is
    // re-downloaded once on first v2.9 use.
    filePath = [filePath stringByAppendingPathComponent:@"v29"];

    // Keep app assets separate by host UUID (A-67: the explicit host).
    filePath = [filePath stringByAppendingPathComponent:
        [AppAssetManager safePathComponent:host.uuid ?: @""]];

    // GP v2.5 (A-06): the file name is the app ID plus a stable hash
    // of the app name, so if Sunshine reassigns an ID to a different
    // game the old file is a cache miss, not the wrong game's art.
    NSString *fileName = [NSString stringWithFormat:@"%@-%016lx",
                          [AppAssetManager safePathComponent:app.id ?: @""],
                          (unsigned long)[AppAssetManager stableHashOfString:app.name ?: @""]];
    filePath = [filePath stringByAppendingPathComponent:fileName];

    // Add a png extension
    filePath = [filePath stringByAppendingPathExtension:@"png"];

    return filePath;
}

// GP v2.7 (C-25): the on-disk directory holding one host's box art
// (the boxArtPath prefix for that host's UUID).
+ (NSString*) boxArtDirectoryForHostKey:(NSString*)hostKey {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *dirPath = [paths objectAtIndex:0];
    dirPath = [dirPath stringByAppendingPathComponent:@"v29"];
    dirPath = [dirPath stringByAppendingPathComponent:
        [AppAssetManager safePathComponent:hostKey]];
    return dirPath;
}

// Total-cache budget enforcement. Per-file caps (retriever)
// bound one cover; without a total bound, enough apps/hosts
// still filled the cache without limit. Past
// GPBoxArtCacheBudgetBytes, evict oldest-modified first —
// stale hosts and long-unseen apps go before current art.
// Runs on a serial background queue; calls coalesce, and the
// protected paths of coalesced calls accumulate. A protected
// FILE (a just-written cover) is never evicted by the pass
// that produced it — evicting it would just re-queue the
// same fetch. A protected DIRECTORY (the host whose retrieve
// pass triggered this) only lowers its files' eviction
// priority: Review-31, it used to exempt the whole directory,
// so a current host whose own art alone exceeded the budget
// defeated enforcement entirely and the cache grew without
// bound. Unprotected files evict oldest-first, then files
// inside protected directories oldest-first, until the
// budget holds. Evicted covers are ordinary cache misses
// and re-fetch on the next retrieve trigger.
+ (void) gpEnforceBoxArtCacheBudgetProtectingPath:(NSString*)protectedPath {
    static dispatch_queue_t enforcementQueue;
    static NSMutableSet<NSString*> *pendingProtectedPaths;
    static BOOL enforcementScheduled;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        enforcementQueue = dispatch_queue_create(
            "com.gameparks.boxart-budget", DISPATCH_QUEUE_SERIAL);
        pendingProtectedPaths = [NSMutableSet set];
    });
    @synchronized ([AppAssetManager class]) {
        if (protectedPath.length > 0) {
            [pendingProtectedPaths addObject:protectedPath];
        }
        if (enforcementScheduled) {
            return;
        }
        enforcementScheduled = YES;
    }
    dispatch_async(enforcementQueue, ^{
        NSSet<NSString*> *protectedPaths;
        @synchronized ([AppAssetManager class]) {
            protectedPaths = [pendingProtectedPaths copy];
            [pendingProtectedPaths removeAllObjects];
            enforcementScheduled = NO;
        }
        NSArray *paths = NSSearchPathForDirectoriesInDomains(
            NSCachesDirectory, NSUserDomainMask, YES);
        if (paths.count == 0) {
            return;
        }
        NSString *rootPath = [[paths objectAtIndex:0]
            stringByAppendingPathComponent:@"v29"];
        NSURL *rootURL = [NSURL fileURLWithPath:rootPath];
        NSDirectoryEnumerator<NSURL*> *enumerator =
            [[NSFileManager defaultManager]
                enumeratorAtURL:rootURL
                includingPropertiesForKeys:@[
                    NSURLIsRegularFileKey,
                    NSURLFileSizeKey,
                    NSURLContentModificationDateKey,
                ]
                options:0
                errorHandler:nil];
        NSMutableArray<NSURL*> *files = [NSMutableArray array];
        // Review-32: the size each file contributed to
        // totalBytes, kept for the eviction accounting
        // below. Subtracting a size re-read at eviction
        // time from a total built at enumeration time
        // mixed two snapshots: a file replaced/grown
        // between them subtracted more than it ever
        // added, and the unsigned total underflowed to
        // ~2^64 — the loop then evicted every tier file
        // and still reported exabytes remaining.
        NSMutableDictionary<NSURL*, NSNumber*> *enumeratedSizes =
            [NSMutableDictionary dictionary];
        unsigned long long totalBytes = 0;
        for (NSURL *fileURL in enumerator) {
            NSNumber *isRegularFile = nil;
            NSNumber *fileSize = nil;
            [fileURL getResourceValue:&isRegularFile
                               forKey:NSURLIsRegularFileKey error:nil];
            if (!isRegularFile.boolValue) {
                continue;
            }
            [fileURL getResourceValue:&fileSize
                               forKey:NSURLFileSizeKey error:nil];
            totalBytes += fileSize.unsignedLongLongValue;
            enumeratedSizes[fileURL] =
                @(fileSize.unsignedLongLongValue);
            [files addObject:fileURL];
        }
        if (totalBytes <= GPBoxArtCacheBudgetBytes) {
            return;
        }
        [files sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
            NSDate *aDate = nil;
            NSDate *bDate = nil;
            [a getResourceValue:&aDate
                         forKey:NSURLContentModificationDateKey error:nil];
            [b getResourceValue:&bDate
                         forKey:NSURLContentModificationDateKey error:nil];
            if (aDate == nil && bDate == nil) return NSOrderedSame;
            if (aDate == nil) return NSOrderedAscending;
            if (bDate == nil) return NSOrderedDescending;
            return [aDate compare:bDate];
        }];
        // Review-31: two eviction tiers over the same
        // oldest-first order — unprotected files, then
        // files inside a protected directory. A file that
        // IS a protected path (just written) is in neither
        // tier and is never evicted by this pass.
        NSMutableArray<NSURL*> *unprotectedFiles =
            [NSMutableArray array];
        NSMutableArray<NSURL*> *directoryProtectedFiles =
            [NSMutableArray array];
        for (NSURL *fileURL in files) {
            NSString *filePath = fileURL.path;
            BOOL isProtectedFile = NO;
            BOOL isInProtectedDirectory = NO;
            for (NSString *protected in protectedPaths) {
                if ([filePath isEqualToString:protected]) {
                    isProtectedFile = YES;
                    break;
                }
                if ([filePath hasPrefix:
                        [protected stringByAppendingString:@"/"]]) {
                    isInProtectedDirectory = YES;
                }
            }
            if (isProtectedFile) {
                continue;
            }
            if (isInProtectedDirectory) {
                [directoryProtectedFiles addObject:fileURL];
            } else {
                [unprotectedFiles addObject:fileURL];
            }
        }
        // Saturating subtraction for every totalBytes
        // adjustment below: whatever the filesystem did
        // between enumeration and eviction, the unsigned
        // total must never wrap (Review-32, above).
        unsigned long long (^saturatingSubtract)(
            unsigned long long, unsigned long long) =
            ^unsigned long long(unsigned long long total,
                                unsigned long long amount) {
                return amount >= total ? 0 : total - amount;
            };
        for (NSArray<NSURL*> *tier in
             @[unprotectedFiles, directoryProtectedFiles]) {
            for (NSURL *fileURL in tier) {
                if (totalBytes <= GPBoxArtCacheBudgetBytes) {
                    break;
                }
                unsigned long long enumeratedSize =
                    enumeratedSizes[fileURL].unsignedLongLongValue;
                // Recheck the size before evicting (dropping
                // NSURL's cached value first, or the recheck
                // just re-reads the enumeration snapshot).
                [fileURL removeCachedResourceValueForKey:
                    NSURLFileSizeKey];
                NSNumber *currentSize = nil;
                [fileURL getResourceValue:&currentSize
                                   forKey:NSURLFileSizeKey error:nil];
                if (currentSize == nil) {
                    if (![[NSFileManager defaultManager]
                            fileExistsAtPath:fileURL.path]) {
                        // Already gone (another pass, a stale
                        // delete): its enumerated bytes no
                        // longer count against the budget.
                        totalBytes = saturatingSubtract(
                            totalBytes, enumeratedSize);
                    }
                    continue;
                }
                if (currentSize.unsignedLongLongValue
                        != enumeratedSize) {
                    // Changed since enumeration — most
                    // likely a retriever just rewrote this
                    // cover, so it is current art, not the
                    // stale file that was ranked. Skip it
                    // this pass (the next pass re-ranks it
                    // by its new mtime) and charge the
                    // total its current size, not the
                    // enumerated one.
                    totalBytes = saturatingSubtract(
                        totalBytes, enumeratedSize)
                        + currentSize.unsignedLongLongValue;
                    continue;
                }
                if ([[NSFileManager defaultManager] removeItemAtURL:fileURL
                                                              error:nil]) {
                    totalBytes = saturatingSubtract(
                        totalBytes, enumeratedSize);
                }
            }
            if (totalBytes <= GPBoxArtCacheBudgetBytes) {
                break;
            }
        }
        Log(LOG_I, @"AppAssetManager: box-art cache budget "
            @"enforced, %llu bytes remain", totalBytes);
    });
}

- (id) initWithCallback:(id<AppAssetCallback>)callback {
    self = [super init];
    _callback = callback;
    _opQueue = [[NSOperationQueue alloc] init];
    [_opQueue setMaxConcurrentOperationCount:MAX_REQUEST_COUNT];
    _inFlightRetrievers = [NSMutableDictionary dictionary];
    _noArtAppKeys = [NSMutableDictionary dictionary];
    _artEpochsByHost = [NSMutableDictionary dictionary];
    _signatureLock = [[NSObject alloc] init];
    _stopEpochsByHost = [NSMutableDictionary dictionary]; // Review-11 B-L7
    _suspendedHosts = [NSMutableDictionary dictionary]; // v2.68

    return self;
}

// GP v2.7 (C-01): the host's current box-art epoch (0 if the host's
// signature has never changed this session).
- (NSUInteger) artEpochForHostKey:(NSString*)hostKey {
    @synchronized (_artEpochsByHost) {
        return [_artEpochsByHost[hostKey] unsignedIntegerValue];
    }
}

- (void) bumpArtEpochForHostKey:(NSString*)hostKey {
    @synchronized (_artEpochsByHost) {
        _artEpochsByHost[hostKey] = @([_artEpochsByHost[hostKey] unsignedIntegerValue] + 1);
    }
}

// GP v2.7 (C-01/C-02): cancel one in-flight retriever and drop its
// key at once, so a fresh retriever can be queued for the key in
// the same pass. The cancelled retriever's completion block is
// identity-guarded, so it cannot evict its replacement's entry.
- (void) cancelInFlightRetrieverForKey:(NSString*)key {
    @synchronized (_inFlightRetrievers) {
        AppAssetRetriever *stale = _inFlightRetrievers[key];
        if (stale != nil) {
            [stale cancel];
            [_inFlightRetrievers removeObjectForKey:key];
        }
    }
}

// GP v2.7 (C-02): cancel only the given host's in-flight retrievers
// (keys are "<host UUID>|...") and drop their keys; every other
// host's queued/running retrievers are left untouched.
- (void) cancelInFlightRetrieversForHostKey:(NSString*)hostKey {
    NSString *prefix = [NSString stringWithFormat:@"%lu:%@|", (unsigned long)hostKey.length, hostKey]; // Review-13 B-L15
    @synchronized (_inFlightRetrievers) {
        NSMutableArray<NSString*> *mine = [NSMutableArray array];
        for (NSString *key in _inFlightRetrievers) {
            if ([key hasPrefix:prefix]) {
                [_inFlightRetrievers[key] cancel];
                [mine addObject:key];
            }
        }
        [_inFlightRetrievers removeObjectsForKeys:mine];
    }
}

// GP v2.6 (B-03): a host-side cover change must be able to reach
// the app. Two revalidation mechanisms, both on the existing
// retrieve triggers (app-list refresh, foreground) and neither
// re-downloading fresh covers:
//  1. App-list signature: a hash of the host's sorted id+name list
//     is kept per host (in memory and user defaults). When it
//     changes — an app gained, lost or renamed, which is when a
//     user is editing entries in Sunshine — every cached cover for
//     the host is deleted and re-fetched, and the B-31 no-art
//     memory for the host is cleared.
//  2. Age: a cached file older than GPBoxArtMaxAgeSeconds is
//     deleted and re-fetched, so a pure art swap in Sunshine (no
//     app-list change) still propagates within a week.
static const NSTimeInterval GPBoxArtMaxAgeSeconds = 7 * 24 * 60 * 60;
static const NSTimeInterval GPNoArtRetrySeconds = 60 * 60;
static NSString * const GPBoxArtSignatureDefaultsKey = @"GPBoxArtListSignaturesV1";

- (NSString*) appListSignatureForHost:(TemporaryHost*)host {
    NSMutableArray<NSString*> *parts = [NSMutableArray array];
    for (TemporaryApp *app in host.appList) {
        [parts addObject:[NSString stringWithFormat:@"%@=%@", app.id ?: @"", app.name ?: @""]];
    }
    [parts sortUsingSelector:@selector(compare:)];
    return [NSString stringWithFormat:@"%016lx",
            (unsigned long)[AppAssetManager stableHashOfString:[parts componentsJoinedByString:@"|"]]];
}

// GP v2.7 (C-12): read the persisted signature dictionary under the
// signature lock.
- (NSMutableDictionary*) mutableSignatureDictionary {
    @synchronized (_signatureLock) {
        return [[[NSUserDefaults standardUserDefaults] dictionaryForKey:GPBoxArtSignatureDefaultsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    }
}

// GP v2.7 (C-12): merge one host's signature into the persisted
// dictionary atomically — re-read under the lock, set, write back —
// so concurrent updates for other hosts are never lost.
- (void) persistSignature:(NSString*)signature forHostKey:(NSString*)hostKey {
    @synchronized (_signatureLock) {
        NSMutableDictionary *signatures = [[[NSUserDefaults standardUserDefaults] dictionaryForKey:GPBoxArtSignatureDefaultsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
        // Audit D-20: prune mistyped/oversized entries.
        for (id key in [signatures allKeys]) {
            if (![key isKindOfClass:[NSString class]]
                || ![signatures[key] isKindOfClass:[NSString class]]) {
                [signatures removeObjectForKey:key];
            }
        }
        signatures[hostKey] = signature;
        while (signatures.count > 64) {
            [signatures removeObjectForKey:
                [[signatures allKeys] sortedArrayUsingSelector:
                    @selector(compare:)].firstObject];
        }
        [[NSUserDefaults standardUserDefaults] setObject:signatures forKey:GPBoxArtSignatureDefaultsKey];
    }
}

// v2.68: see the header. Setting NO drains the hosts
// remembered while suspended, but only in the foreground:
// a stream ending into the background must not start bulk
// downloads there — the deferred hosts stay remembered and
// the session calls this again on foregrounding. Calling
// with NO while already unsuspended still drains, which is
// what makes that foreground retry work.
- (void) setRetrievalSuspended:(BOOL)suspended {
    NSArray<TemporaryHost*>* deferred = nil;
    @synchronized (self) {
        _retrievalSuspended = suspended;
        if (!suspended && _suspendedHosts.count > 0
            && [UIApplication sharedApplication].applicationState
                == UIApplicationStateActive) {
            deferred = [_suspendedHosts allValues];
            [_suspendedHosts removeAllObjects];
        }
    }
    for (TemporaryHost* host in deferred ?: @[]) {
        // A host removed while suspended must not be
        // resurrected by the drain (same gate as the
        // stale-write re-queue).
        id<AppAssetCallback> callback = _callback;
        if ([callback respondsToSelector:@selector(appAssetManagerShouldRequeueForHost:)]
            && ![callback appAssetManagerShouldRequeueForHost:host]) {
            continue;
        }
        [self retrieveAssetsFromHost:host];
    }
}

- (void) retrieveAssetsFromHost:(TemporaryHost*)host {
    // v2.68: suspended for a launch/stream — queue nothing,
    // remember the host for the unsuspend drain. Checked
    // before the signature pass below, whose file deletions
    // and signature persistence must also wait: a signature
    // persisted now with its refetch deferred would bless
    // missing art until the age check.
    @synchronized (self) {
        if (_retrievalSuspended) {
            if (host.uuid.length > 0) {
                _suspendedHosts[host.uuid] = host;
            }
            return;
        }
    }
    // GP v2.7 (C-10): a host with a nil/empty UUID would collide
    // with every other such host in every cover namespace — the
    // signature entry, the no-art and in-flight keys, and the
    // on-disk art directory all fall back to the same "" key, so
    // one host's list change could delete another's art. Skip
    // retrieval and signature persistence entirely for such a host.
    if (host.uuid.length == 0) {
        Log(LOG_W, @"AppAssetManager: skipping box art retrieval for host with no UUID: %@", host.name);
        return;
    }
    NSString *hostKey = host.uuid;
    // GP v2.6 (B-03, mechanism 1): app-list signature revalidation.
    // GP v2.7 (C-12): the read is taken under the signature lock,
    // and the write is deferred (see the end of this method).
    NSString *signature = [self appListSignatureForHost:host];
    // Audit D-20: type-check the persisted signature —
    // a mistyped defaults entry must not crash or be
    // trusted as a signature.
    id storedRaw = [self mutableSignatureDictionary][hostKey];
    NSString *storedSignature =
        [storedRaw isKindOfClass:[NSString class]] ? storedRaw : nil;
    BOOL signatureChanged = storedSignature != nil && ![storedSignature isEqualToString:signature];
    if (signatureChanged) {
        // GP v2.7 (C-01): bump the host's art epoch FIRST, before
        // any file is deleted or any retriever is examined. Every
        // retriever created before this moment carries the old
        // epoch and will skip its write even if it is already past
        // its isCancelled check, so pre-change art can never land
        // at a cover path after the change.
        [self bumpArtEpochForHostKey:hostKey];
        @synchronized (_noArtAppKeys) {
            NSString *prefix = [NSString stringWithFormat:@"%lu:%@|", (unsigned long)hostKey.length, hostKey]; // Review-13 B-L15
            NSMutableArray<NSString*> *mine = [NSMutableArray array];
            for (NSString *noArtKey in _noArtAppKeys) {
                if ([noArtKey hasPrefix:prefix]) {
                    [mine addObject:noArtKey];
                }
            }
            [_noArtAppKeys removeObjectsForKeys:mine];
        }
    }

    // GP v2.6 (B-31): deterministic order — host.appList is an NSSet,
    // so queue the retrievers name-sorted; real covers are not left
    // behind guaranteed-fail requests by set-order chance.
    NSArray<TemporaryApp*> *apps = [[host.appList allObjects] sortedArrayUsingComparator:^NSComparisonResult(TemporaryApp *a, TemporaryApp *b) {
        return [(a.name ?: @"") compare:(b.name ?: @"")];
    }];

    if (signatureChanged) {
        // GP v2.7 (C-25): the per-app deletion below only visits
        // apps in the host's CURRENT list, so art for apps removed
        // from the list would be orphaned in the host's directory
        // forever. On a signature change, delete every file in the
        // host's art directory that is not the cover path of a
        // current app.
        NSMutableSet<NSString*> *currentFileNames = [NSMutableSet set];
        for (TemporaryApp *app in apps) {
            [currentFileNames addObject:[[AppAssetManager boxArtPathForApp:app host:host] lastPathComponent]];
        }
        NSString *hostDir = [AppAssetManager boxArtDirectoryForHostKey:hostKey];
        NSArray<NSString*> *dirFiles = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:hostDir error:nil];
        for (NSString *fileName in dirFiles) {
            if (![currentFileNames containsObject:fileName]) {
                [[NSFileManager defaultManager] removeItemAtPath:[hostDir stringByAppendingPathComponent:fileName] error:nil];
            }
        }
    }

    for (TemporaryApp* app in apps) {
        NSString *path = [AppAssetManager boxArtPathForApp:app host:host];
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path];
        if (exists && signatureChanged) {
            // GP v2.6 (B-03): the app list changed — drop the cached
            // file so this retrieve re-fetches the current art.
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            exists = NO;
        } else if (exists) {
            // GP v2.6 (B-03): age revalidation for art-only changes.
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
            NSDate *mtime = attrs[NSFileModificationDate];
            // A cached file over the stored-byte cap predates
            // the cap (original host bytes up to 16 MB): drop
            // it so this pass re-fetches it bounded, instead
            // of blessing it until the age check fires.
            BOOL oversized = [attrs[NSFileSize] unsignedLongLongValue]
                > GPBoxArtMaxStoredBytes;
            if (oversized
                || (mtime != nil && [[NSDate date] timeIntervalSinceDate:mtime] > GPBoxArtMaxAgeSeconds)) {
                [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
                exists = NO;
            }
        }
        if (exists) {
            continue;
        }
        // Review-13 B-L15: length-prefix the host key so a
        // '|' inside it cannot alias another host/app pair.
        NSString *key = [NSString stringWithFormat:@"%lu:%@|%@|%016lx",
            (unsigned long)hostKey.length, hostKey, app.id ?: @"",
                         (unsigned long)[AppAssetManager stableHashOfString:app.name ?: @""]];
        if (signatureChanged) {
            // GP v2.7 (C-01): an in-flight retriever for this key is
            // fetching PRE-change art. Cancel it and remove its key
            // now, so the fresh retriever below is queued instead of
            // being suppressed by the live-entry check; its stale
            // completion is identity-guarded and cannot evict the
            // replacement, and the epoch bump above guarantees it
            // cannot write even if cancellation lands late.
            [self cancelInFlightRetrieverForKey:key];
        }
        @synchronized (_noArtAppKeys) {
            NSDate *noArtSince = _noArtAppKeys[key];
            if (noArtSince != nil
                && [[NSDate date] timeIntervalSinceDate:noArtSince] < GPNoArtRetrySeconds) {
                continue;
            }
            if (noArtSince != nil) {
                [_noArtAppKeys removeObjectForKey:key];
            }
        }
        AppAssetRetriever* retriever = [[AppAssetRetriever alloc] init];
        retriever.app = app;
        retriever.host = host;
        retriever.callback = _callback;
        // GP v2.7 (C-01): stamp the retriever with the host's
        // current art epoch; the write path re-checks it (via a
        // block that captures this manager weakly, so the block
        // cannot keep the manager — or, through it, the in-flight
        // dictionary — alive).
        NSUInteger epochAtCreation = [self artEpochForHostKey:hostKey];
        // Review-11 B-L7: stop epochs at creation (see ivars).
        NSUInteger globalStopEpochAtCreation;
        NSUInteger hostStopEpochAtCreation;
        @synchronized (_stopEpochsByHost) {
            globalStopEpochAtCreation = _globalStopEpoch;
            hostStopEpochAtCreation = [_stopEpochsByHost[hostKey] unsignedIntegerValue];
        }
        retriever.artEpoch = epochAtCreation;
        __weak AppAssetManager *weakSelf = self;
        retriever.artEpochStillCurrentBlock = ^BOOL{
            AppAssetManager *manager = weakSelf;
            return manager != nil && [manager artEpochForHostKey:hostKey] == epochAtCreation;
        };
        @synchronized (_inFlightRetrievers) {
            // GP v2.6 (B-01/A-64): skip only a retriever that is
            // actually still live. A cancelled one (e.g. stopRetrieving
            // ran immediately before this retrieve, per A-56) must not
            // suppress the re-queue — that interaction stranded every
            // cover past the first four until the next trigger.
            AppAssetRetriever *existing = _inFlightRetrievers[key];
            if (existing != nil && ![existing isCancelled]) {
                continue;
            }
            _inFlightRetrievers[key] = retriever;
        }
        __weak AppAssetRetriever *weakRetriever = retriever;
        // GP v2.7 (C-24): the completion block must not capture the
        // in-flight / no-art dictionaries (or this manager)
        // strongly — dictionary → retriever → completion block →
        // dictionary was a self-breaking retain cycle that pinned
        // any retriever whose completion never ran. Capture the
        // manager weakly and reach the dictionaries through it;
        // normal completion behaviour is unchanged.
        retriever.completionBlock = ^{
            AppAssetManager *manager = weakSelf;
            AppAssetRetriever *finished = weakRetriever;
            if (manager == nil || finished == nil) {
                return;
            }
            NSMutableDictionary<NSString*, AppAssetRetriever*> *inFlight = manager->_inFlightRetrievers;
            NSMutableDictionary<NSString*, NSDate*> *noArt = manager->_noArtAppKeys;
            @synchronized (inFlight) {
                // Only the retriever currently registered for the key
                // may clear it — a cancelled predecessor must not evict
                // its replacement's entry.
                if (inFlight[key] == finished) {
                    [inFlight removeObjectForKey:key];
                }
            }
            // GP v2.6 (B-31): a completed, non-cancelled retrieval
            // that left no file means the host has no art for this
            // app — remember it (until the app list changes) instead
            // of re-requesting it on every trigger. A cancelled
            // retrieval records nothing: it never really asked.
            // GP v2.7 (C-05): B-31 stamped this for ANY file-less
            // completion, including transport and write failures —
            // a host briefly down had all its missing covers
            // suppressed for the full hour after it recovered.
            // Stamp ONLY on the retriever's definitive no-art
            // outcome (4xx, or a 200 whose body never decodes).
            if (![finished isCancelled]
                && finished.retrievalOutcome == AppAssetRetrievalOutcomeDefinitiveNoArt
                && ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                @synchronized (noArt) {
                    noArt[key] = [NSDate date];
                }
            }
            // A new cover landed: enforce the total cache
            // budget (oldest-first eviction, this file
            // protected) so the cache cannot grow without
            // bound across apps/hosts.
            if (finished.retrievalOutcome == AppAssetRetrievalOutcomeWroteFile) {
                [AppAssetManager gpEnforceBoxArtCacheBudgetProtectingPath:path];
            }
            // GP v2.9 (E-01): a stale-write delete (D-01) can land
            // after a fresh retriever's write to the same path and
            // remove the FRESH art; the retriever reports failure
            // and the session's callback discards failures, so
            // without this the cover stayed missing until an
            // unrelated retrieve trigger. Re-queue the host's
            // retrieval pass from here — the mechanism itself, on
            // the main queue like every other retrieve call site.
            // The pass is idempotent: covers whose files exist are
            // skipped, the just-cleared key above lets the affected
            // app re-queue, and a fresh retriever is stamped with
            // the current epoch, so it can only go stale on a NEW
            // signature change — the re-queue cannot loop.
            // GP v2.10 (F-01): the non-cancellation condition is
            // dropped. The retriever reports this outcome on EITHER
            // arm of its post-write re-check (epoch-stale OR
            // cancelled), and the signature-change pass cancels the
            // stale retriever's key as a matter of course — so the
            // gate as written in v2.9 stranded exactly the
            // bump+cancel interleaving it existed to heal: fresh
            // art deleted, nothing re-queued. The outcome now
            // always re-queues. Termination, restated correctly
            // (the v2.9 sentence above covers only the epoch arm):
            // a re-queued retriever reports the stale outcome
            // again only if a NEW bump or cancel event lands
            // during its write window — both are external events,
            // and this pass itself, with the signature unchanged,
            // neither bumps the epoch nor cancels any retriever,
            // so no link in the chain generates the next one.
            if (finished.retrievalOutcome == AppAssetRetrievalOutcomeStaleWriteDeleted) {
                TemporaryHost *host = finished.host;
                dispatch_async(dispatch_get_main_queue(), ^{
                    // Review-11 B-L7: re-queue only if no stop
                    // landed since this retriever was created
                    // AND the callback still knows the host
                    // with the app active. The old unconditional
                    // re-queue resurrected removed hosts (art +
                    // signature re-persisted) and restarted
                    // retrieval in the background after
                    // stopRetrieving.
                    BOOL stopEpochCurrent;
                    @synchronized (manager->_stopEpochsByHost) {
                        stopEpochCurrent =
                            manager->_globalStopEpoch == globalStopEpochAtCreation
                            && [manager->_stopEpochsByHost[hostKey] unsignedIntegerValue] == hostStopEpochAtCreation;
                    }
                    if (!stopEpochCurrent) {
                        return;
                    }
                    id<AppAssetCallback> callback = manager->_callback;
                    if ([callback respondsToSelector:@selector(appAssetManagerShouldRequeueForHost:)]
                        && ![callback appAssetManagerShouldRequeueForHost:host]) {
                        return;
                    }
                    [manager retrieveAssetsFromHost:host];
                });
            }
        };

        [_opQueue addOperation:retriever];
    }

    // GP v2.7 (C-01/C-12): persist the new signature only AFTER the
    // refetch batch for this host has been queued above. The B-03
    // code persisted it before the loop, so an interruption (or the
    // in-flight suppression C-01 fixes) left the NEW signature
    // blessing PRE-change art with no later trigger revalidating it
    // until the 7-day age check; persisting last means an
    // interrupted pass leaves the old signature stored and the next
    // trigger re-runs the whole change path. The write itself is a
    // lock-guarded merge (persistSignature:forHostKey:), not the
    // old unsynchronised copy-modify-write.
    if (storedSignature == nil || signatureChanged) {
        [self persistSignature:signature forHostKey:hostKey];
    }
    // Also enforce the total budget on a pass that wrote
    // nothing (a pre-cap cache can already be far over it);
    // this host's own directory is deprioritised, not
    // exempt (Review-31): its oldest art still evicts once
    // everything unprotected is gone, or a current host
    // over budget alone would defeat enforcement.
    [AppAssetManager gpEnforceBoxArtCacheBudgetProtectingPath:
        [AppAssetManager boxArtDirectoryForHostKey:hostKey]];
}

- (void) stopRetrieving {
    // Review-11 B-L7: any retriever created before this stop
    // loses its re-queue (see _globalStopEpoch).
    @synchronized (_stopEpochsByHost) {
        _globalStopEpoch++;
    }
    [_opQueue cancelAllOperations];
    // GP v2.6 (B-01): cancelAllOperations alone left the cancelled
    // retrievers' keys in the in-flight set until their completion
    // blocks ran, so the stop+retrieve pairs (A-56) re-queued
    // nothing. Drop every cancelled retriever's entry now; the
    // retrieve-side isCancelled check covers any entry whose
    // completion lands between this clear and the re-queue.
    @synchronized (_inFlightRetrievers) {
        NSMutableArray<NSString*> *cancelledKeys = [NSMutableArray array];
        for (NSString *key in _inFlightRetrievers) {
            if ([_inFlightRetrievers[key] isCancelled]) {
                [cancelledKeys addObject:key];
            }
        }
        [_inFlightRetrievers removeObjectsForKeys:cancelledKeys];
    }
}

// GP v2.7 (C-02): scoped stop — cancel only this host's retrievers
// on the shared queue and drop their in-flight keys, so the
// caller's retrieveAssetsFromHost: for this host re-queues its own
// batch while other hosts' in-flight batches run on untouched.
// (Plain stopRetrieving above remains the global stop, used for
// lifecycle events where every host's work really should stop.)
- (void) stopRetrievingForHost:(TemporaryHost*)host {
    if (host.uuid.length == 0) {
        // No scoped namespace exists for a UUID-less host (C-10);
        // there is nothing of its own to cancel.
        return;
    }
    // Review-11 B-L7: bump the host stop epoch (see ivars).
    @synchronized (_stopEpochsByHost) {
        _stopEpochsByHost[host.uuid] = @([_stopEpochsByHost[host.uuid] unsignedIntegerValue] + 1);
    }
    [self cancelInFlightRetrieversForHostKey:host.uuid];
}

// GP v2.7 (C-25): prune persisted box-art signatures for hosts that
// no longer exist. GPBoxArtListSignaturesV1 previously gained an
// entry per host UUID and never lost one.
- (void) pruneBoxArtSignaturesKeepingUUIDs:(NSSet<NSString *> *)uuids {
    @synchronized (_signatureLock) {
        NSMutableDictionary *signatures = [[[NSUserDefaults standardUserDefaults] dictionaryForKey:GPBoxArtSignatureDefaultsKey] mutableCopy];
        if (signatures == nil) {
            return;
        }
        NSMutableArray<NSString*> *stale = [NSMutableArray array];
        for (NSString *uuid in signatures) {
            if (![uuids containsObject:uuid]) {
                [stale addObject:uuid];
            }
        }
        if (stale.count == 0) {
            return;
        }
        [signatures removeObjectsForKeys:stale];
        [[NSUserDefaults standardUserDefaults] setObject:signatures forKey:GPBoxArtSignatureDefaultsKey];
    }
}

@end
