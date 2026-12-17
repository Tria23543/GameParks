//
//  AppAssetManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/25/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "TemporaryApp.h"
#import "HttpManager.h"
#import "TemporaryHost.h"

// Box-art storage bounds. A cover is display art a few hundred
// points across; nothing legitimate needs more than this on
// disk. The retriever re-encodes anything larger instead of
// storing the host's original bytes, and the manager evicts
// oldest-first past the total budget — without both, a host
// serving 16 MB covers for 1000 apps filled ~16 GB of cache.
#define GPBoxArtMaxStoredBytes (2 * 1024 * 1024)
#define GPBoxArtCacheBudgetBytes (256 * 1024 * 1024)

@protocol AppAssetCallback <NSObject>

- (void) receivedAssetForApp:(TemporaryApp*)app;

@optional
// GP v2.5 (A-65): success-aware variant. When the callback implements
// this, the retriever reports whether a file was actually written.
- (void) receivedAssetForApp:(TemporaryApp*)app success:(BOOL)success;
// Review-11 B-L7: gate for the stale-write re-queue — the
// manager re-queues only while the host is still known and
// the app is active, so a removed host / backgrounded app is
// not resurrected by a late completion.
- (BOOL) appAssetManagerShouldRequeueForHost:(TemporaryHost*)host;

@end

@interface AppAssetManager : NSObject

- (id) initWithCallback:(id<AppAssetCallback>)callback;
- (void) retrieveAssetsFromHost:(TemporaryHost*)host;
// v2.68: stream/launch stand-down. While suspended,
// retrieveAssetsFromHost: queues nothing and remembers the
// host instead; clearing the suspension (app active) runs
// one retrieval pass per remembered host. This is the
// central gate every caller shares — session fetch paths,
// the stale-write re-queue, legacy screens — so box-art
// bulk downloads cannot re-queue under a launch or stream
// through a path that forgot to check.
- (void) setRetrievalSuspended:(BOOL)suspended;
- (void) stopRetrieving;
// GP v2.7 (C-02): scoped variant of stopRetrieving — cancels only
// the given host's in-flight retrievers, leaving other hosts'
// batches on the shared queue untouched. Per-host stop+retrieve
// call sites should use this; plain stopRetrieving remains the
// global stop for lifecycle events (resign active, leaving the
// host screens).
- (void) stopRetrievingForHost:(TemporaryHost*)host;
// GP v2.7 (C-25): drop persisted box-art signature entries whose
// host UUID is not in the given set (called after a host is
// removed, so GPBoxArtListSignaturesV1 cannot grow without bound).
- (void) pruneBoxArtSignaturesKeepingUUIDs:(NSSet<NSString *> *)uuids;
+ (NSString*) boxArtPathForApp:(TemporaryApp*)app;
// GP v2.5 (A-67): path derived from an explicit host (the one the
// retriever was given), not from app.host.
+ (NSString*) boxArtPathForApp:(TemporaryApp*)app host:(TemporaryHost*)host;

@end
