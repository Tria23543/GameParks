//
//  DiscoveryWorker.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "TemporaryHost.h"

@interface DiscoveryWorker : NSOperation

// Review-9 B-M2: optional extra abort check for workers run
// outside the operation queue (the mDNS updateHost: poll),
// which queue cancellation cannot reach. Checked wherever
// cancellation is, before populate/save.
@property (nonatomic, copy) BOOL (^gpShouldContinue)(void);
// Review-10 B-L6 / Review-16 H1: the manager's host-queue
// lock object. Only the abort check + populate + snapshot
// run under it. The Core Data save itself must NOT: it
// synchronously hops to the main queue (DataManager init +
// main-queue context), and the main thread can be blocked
// waiting for this lock (pause/remove/start from the UI)
// — holding it across the save deadlocked.
// The save runs outside the lock from the snapshot, with a
// per-host removal-generation recheck afterwards (below)
// so a host removed mid-save is not resurrected.
@property (nonatomic, strong) id gpRemovalLock;
// Review-16 H1: the manager's per-UUID removal generation
// (0 = never removed; monotonic, never cleared or reset
// on re-add), and whether a UUID is currently in the
// discovery queue. Used to tell "this host was removed
// while its save was in flight" (roll the save back)
// apart from "discovery merely stopped" and from
// "removed and deliberately re-added" (the record must
// stay in both of those cases).
@property (nonatomic, copy) NSUInteger (^gpRemovalGenerationForUUID)(NSString *uuid);
@property (nonatomic, copy) BOOL (^gpHostIsQueued)(NSString *uuid);
// Per-host data version, bumped by the manager whenever it
// merges/pauses/removes the host. The worker captures it
// with its snapshot and rechecks it around the out-of-lock
// save: a moved version means newer host data exists than
// the snapshot holds, so the save must re-snapshot the
// current host instead of overwriting the newer data with
// the stale copy (and repeat if it moves again mid-save).
@property (nonatomic, copy) NSUInteger (^gpDataVersionForUUID)(NSString *uuid);
// Whether the host is currently paused (an activation /
// app-list / pairing operation owns it). A worker whose
// save lands while paused must not persist its snapshot
// under that operation — the resume repolls and saves.
@property (nonatomic, copy) BOOL (^gpHostIsPaused)(NSString *uuid);
// Review-31: known-host registry check by LEARNED UUID for
// a worker whose own host object is an unidentified sighting
// (the off-queue mDNS poll: no UUID, no cert, no pair state
// of its own, so its protectedHost derivation cannot see
// that the PC answering is a known paired host). Called
// with the UUID an unauthenticated answer claimed and the
// address it answered on, BEFORE anything is populated or
// saved. Returns YES when the registry holds a protected
// (pinned-cert or recorded-paired) host with that UUID —
// the manager then relocates that host's activeAddress
// in memory only and repolls it, and this worker must not
// populate or persist the sighting over the known record.
@property (nonatomic, copy) BOOL (^gpHandleUnauthenticatedKnownPairedHost)(NSString *uuid, NSString *address);

- (id) initWithHost:(TemporaryHost*)host uniqueId:(NSString*)uniqueId;
- (void) discoverHost;
- (TemporaryHost*) getHost;

@end
