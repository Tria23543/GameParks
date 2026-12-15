//
//  DiscoveryManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/1/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "MDNSManager.h"
#import "TemporaryHost.h"

@protocol DiscoveryCallback <NSObject>

- (void) updateAllHosts:(NSArray*)hosts;
@optional
// Review-27: the host list stamped with the discovery
// removal generation at snapshot time. A consumer that
// applies the list asynchronously compares the stamp
// against gpRemovalGeneration; a mismatch means a host
// was removed after the snapshot was taken, so the list
// is stale and must be refreshed (gpHostsSnapshot)
// instead of resurrecting the removed host.
- (void) updateAllHosts:(NSArray*)hosts
     removalGeneration:(NSUInteger)removalGeneration;

@end

@interface DiscoveryManager : NSObject <MDNSCallback>

- (id) initWithHosts:(NSArray*)hosts andCallback:(id<DiscoveryCallback>) callback;
- (void) startDiscovery;
- (void) stopDiscovery;
- (void) stopDiscoveryBlocking;
- (void) resetDiscoveryState;
// Review-27: current removal generation / queue snapshot,
// for the stamped updateAllHosts: check above.
- (NSUInteger) gpRemovalGeneration;
- (NSArray*) gpHostsSnapshot;
// Per-UUID removal generations, snapshotted under the
// host-queue lock. Captured when a subnet sweep starts and
// handed back (via the scanner) to the discoverHost variant
// below, so a host removed at any point during the sweep —
// including before its address was even probed — is not
// re-queued by that sweep.
- (NSDictionary<NSString*, NSNumber*>*) gpRemovalGenerationsSnapshot;
- (BOOL) addHostToDiscovery:(TemporaryHost*)host;
- (void) removeHostFromDiscovery:(TemporaryHost*)host;
- (void) pauseDiscoveryForHost:(TemporaryHost *)host;
- (void) resumeDiscoveryForHost:(TemporaryHost *)host;
// Review-16 L4: pauses are refcounted per host — every
// pause must be balanced by a resume, and polling restarts
// only when the count reaches zero. This is the unpaired
// "poll once more" kick: it starts a worker if none is
// running and the host is not paused, without touching
// the refcount.
- (void) repollHostIfNotPaused:(TemporaryHost *)host;
- (void) discoverHost:(NSString*)hostAddress withCallback:(void (^)(TemporaryHost*, NSString*))callback;
// GP v2.5 (A-57): token-aware variant. shouldAddToDiscovery is consulted
// immediately before the host would be added to the discovery queue; if
// it returns NO, the add (and its updateAllHosts side effect) is skipped
// and the callback receives (nil, @"Discovery superseded").
- (void) discoverHost:(NSString*)hostAddress withCallback:(void (^)(TemporaryHost*, NSString*))callback shouldAddToDiscovery:(BOOL (^)(void))shouldAddToDiscovery;
// Sweep-start variant: removalGenerationsAtStart is the
// gpRemovalGenerationsSnapshot taken when the caller's sweep
// began, used as the removal baseline instead of one taken
// when this probe starts. Snapshotting at probe start was
// too late for a sweep — a removal earlier in the sweep was
// already in the baseline, so discoverHost re-queued the
// removed PC (and the next updateAllHosts re-listed it) even
// though adoption was generation-blocked. The generation
// check and the queue add remain atomic under the host-queue
// lock. Nil means snapshot at probe start (legacy callers;
// manual add passes its own add-start snapshot).
- (void) discoverHost:(NSString*)hostAddress withCallback:(void (^)(TemporaryHost*, NSString*))callback shouldAddToDiscovery:(BOOL (^)(void))shouldAddToDiscovery removalGenerationsAtStart:(NSDictionary<NSString*, NSNumber*>*)removalGenerationsAtStart;

@end
