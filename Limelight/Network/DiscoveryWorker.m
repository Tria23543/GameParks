//
//  DiscoveryWorker.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "DiscoveryWorker.h"
#import "Utils.h"
#import "HttpManager.h"
#import "ServerInfoResponse.h"
#import "HttpRequest.h"
#import "DataManager.h"

@implementation DiscoveryWorker {
    TemporaryHost* _host;
    NSString* _uniqueId;
    NSUInteger _gpPollRound;      // audit-net V11 cadence
    NSUInteger _gpOfflineRounds;  // audit-net V11 backoff
}

static const float POLL_RATE = 2.0f; // Poll every 2 seconds

- (id) initWithHost:(TemporaryHost*)host uniqueId:(NSString*)uniqueId {
    self = [super init];
    _host = host;
    _uniqueId = uniqueId;
    return self;
}

- (TemporaryHost*) getHost {
    return _host;
}

// Review-9 B-M2: cancelled, or the manager says this poll's
// world changed underneath it (host removed / discovery
// stopped) — either way, touch nothing.
- (BOOL) gpAborted {
    return self.cancelled
        || (self.gpShouldContinue != nil && !self.gpShouldContinue());
}

// Review-16 H1: a detached copy of every field
// propagateChangesToParent: persists, taken under the
// removal lock so the save outside the lock cannot observe
// a half-populated host or race a concurrent merge.
- (TemporaryHost*) gpCopyHost:(TemporaryHost*)source {
    TemporaryHost *snapshot = [[TemporaryHost alloc] init];
    snapshot.state = source.state;
    snapshot.pairState = source.pairState;
    snapshot.activeAddress = source.activeAddress;
    snapshot.currentGame = source.currentGame;
    snapshot.httpsPort = source.httpsPort;
    snapshot.isNvidiaServerSoftware = source.isNvidiaServerSoftware;
    snapshot.serverCert = source.serverCert;
    snapshot.address = source.address;
    snapshot.externalAddress = source.externalAddress;
    snapshot.localAddress = source.localAddress;
    snapshot.ipv6Address = source.ipv6Address;
    snapshot.gpLocalAddressCandidates = source.gpLocalAddressCandidates; // Review-20 B1
    snapshot.gpClearedAddressFields = source.gpClearedAddressFields;
    snapshot.mac = source.mac;
    snapshot.serverCodecModeSupport = source.serverCodecModeSupport;
    snapshot.gpApolloPermission = source.gpApolloPermission; // v2.60 group C
    snapshot.gpServerCommands = source.gpServerCommands;
    snapshot.name = source.name;
    snapshot.uuid = source.uuid;
    return snapshot;
}

- (TemporaryHost*) gpSnapshotHost {
    return [self gpCopyHost:_host];
}

// Review-16 H1: if this host was removed while its save
// was in flight (removal generation moved), delete the
// record the save just wrote — the removal's own delete
// may already have run before the save landed. A mere
// discovery stop does not move the generation, so the
// record stays. The generation is monotonic and is not
// cleared on re-add, so a moved generation alone does
// not prove the host is gone: it may have been removed
// and deliberately re-added during the save, in which
// case the record must stay. Only a moved generation
// with the host absent from the queue rolls back, and
// the queued check is bracketed by generation reads so
// a removal landing during the check is not missed.
// Bounded against remove/re-add churn.
- (void) gpRollbackSaveIfRemoved:(TemporaryHost*)snapshot
             removalGeneration:(NSUInteger)removalGeneration {
    if (self.gpRemovalGenerationForUUID == nil
        || snapshot.uuid.length == 0) {
        return;
    }
    NSUInteger generation = removalGeneration;
    BOOL recordDeleted = NO;
    for (int attempt = 0; attempt < 5; attempt++) {
        NSUInteger current = self.gpRemovalGenerationForUUID(snapshot.uuid);
        if (current == generation) {
            return; // not removed during the save
        }
        if (self.gpHostIsQueued != nil
            && self.gpHostIsQueued(snapshot.uuid)) {
            if (self.gpRemovalGenerationForUUID(snapshot.uuid) != current) {
                continue; // removed again during the check
            }
            if (!recordDeleted) {
                return; // removed and re-added; record stays
            }
            // Re-added after our rollback delete removed
            // the record: restore it, then loop to recheck
            // that no removal landed during the re-save.
            generation = current;
            recordDeleted = NO;
            if (![[[DataManager alloc] init] updateHost:snapshot]) {
                Log(LOG_E, @"DiscoveryWorker: rollback re-save failed for %@",
                    snapshot.name);
            }
            continue;
        }
        DataManager *dataManager = [[DataManager alloc] init];
        if (![dataManager removeHost:snapshot]) {
            Log(LOG_E, @"DiscoveryWorker: rollback delete failed for %@",
                snapshot.name);
        }
        recordDeleted = YES;
        NSUInteger afterDelete =
            self.gpRemovalGenerationForUUID(snapshot.uuid);
        if (afterDelete != current) {
            continue; // removed again during the delete
        }
        if (self.gpHostIsQueued == nil
            || !self.gpHostIsQueued(snapshot.uuid)) {
            return; // removal stands, record deleted
        }
        // Re-added while the rollback delete ran, with no
        // removal since: its record must exist. Re-save,
        // then loop to recheck that no removal landed
        // during the re-save.
        generation = afterDelete;
        recordDeleted = NO;
        if (![dataManager updateHost:snapshot]) {
            Log(LOG_E, @"DiscoveryWorker: rollback re-save failed for %@",
                snapshot.name);
        }
    }
}

static BOOL GPFieldEqual(id a, id b) {
    return a == b || [a isEqual:b];
}

// Does this snapshot still describe the live host? Every
// field gpSnapshotHost copies is compared, so a mutation
// of the host object by ANY owner (mDNS merge, pairing
// success writing the new cert, activation populate) —
// not only manager-versioned ones — is detected before a
// stale snapshot can overwrite it in the store. Caller
// holds the removal lock.
- (BOOL) gpSnapshotMatchesCurrentHost:(TemporaryHost*)snapshot {
    return snapshot.state == _host.state
        && snapshot.pairState == _host.pairState
        && GPFieldEqual(snapshot.activeAddress, _host.activeAddress)
        && GPFieldEqual(snapshot.currentGame, _host.currentGame)
        && snapshot.httpsPort == _host.httpsPort
        && snapshot.isNvidiaServerSoftware == _host.isNvidiaServerSoftware
        && GPFieldEqual(snapshot.serverCert, _host.serverCert)
        && GPFieldEqual(snapshot.address, _host.address)
        && GPFieldEqual(snapshot.externalAddress, _host.externalAddress)
        && GPFieldEqual(snapshot.localAddress, _host.localAddress)
        && GPFieldEqual(snapshot.ipv6Address, _host.ipv6Address)
        && GPFieldEqual(snapshot.gpLocalAddressCandidates,
                        _host.gpLocalAddressCandidates)
        && GPFieldEqual(snapshot.gpClearedAddressFields,
                        _host.gpClearedAddressFields)
        && GPFieldEqual(snapshot.mac, _host.mac)
        && snapshot.serverCodecModeSupport == _host.serverCodecModeSupport
        && GPFieldEqual(snapshot.name, _host.name)
        && GPFieldEqual(snapshot.uuid, _host.uuid);
}

- (BOOL) gpHostPausedForSave:(NSString*)uuid {
    return uuid.length > 0 && self.gpHostIsPaused != nil
        && self.gpHostIsPaused(uuid);
}

// Conditional/versioned save. The snapshot was taken under
// the removal lock, but the Core Data save itself must run
// outside it (see DiscoveryWorker.h) — and in that window
// newer host data can land (an mDNS merge, a pairing
// success, another populate) and even be saved by its
// owner, after which this stale snapshot's save overwrote
// it in the store. So: recheck under the lock immediately
// before saving (abort, pause, data version, field
// equality) and re-snapshot the current host if anything
// moved; after saving, recheck again and save the fresh
// state if it moved during the save. Bounded — the next
// poll (2 s) is the backstop, not an unbounded loop.
// Review-31: the paused/aborted exits used to abandon a
// save that had ALREADY landed stale: fields moved during
// the out-of-lock save, then a pause (or discovery stop)
// landed before the post-check, the method returned, and
// the stale snapshot stayed as the stored record — the
// newer data's owner had saved first and this save
// overwrote it, with no poll coming to repair it while
// paused. Once a save has landed, a moved-fields recheck
// now corrective-re-saves the current host even when
// paused/aborted (still bounded by the attempt cap, and
// still rolled back if the host was removed). Before any
// save has landed, paused/aborted still returns at once:
// nothing stale was written, and the pausing operation /
// resume repoll owns persistence.
// Review-32: that corrective never actually ran. The
// post-save recheck re-snapshotted the fresh host before
// looping, so the pre-check's "moved" compared the FRESH
// snapshot against the live host, read unmoved, and the
// paused/aborted exit returned with the stale record
// still stored. The debt is now a persistent flag:
// correctiveOwed is set by the post-save recheck when
// the landed save is stale, survives the re-snapshot,
// and is cleared only by a save whose post-check finds
// the live host unchanged. The paused/aborted exit
// consults the flag, not the (already refreshed)
// snapshot comparison.
// Review-32: the post-save comparison also used the
// snapshot DataManager had just mutated. updateHost:
// merge-fills nil snapshot fields from the stored record
// (MAC, name, addresses, cert, pair state) and prunes
// cleared markers, so a live host still nil in such a
// field never matched its own saved snapshot: every
// save read "moved", re-snapshotted nil, saved, was
// merge-filled again, and spun to the attempt cap.
// The comparison now uses a pre-merge copy taken
// immediately before the save: merge-filled fields are
// ignored (the stored value was preserved, not
// overwritten, so nothing is stale), while a live field
// that genuinely changed during the save still differs
// from the pre-merge copy and still owes a corrective.
- (void) gpSaveSnapshotConditionally:(TemporaryHost*)snapshot
                 removalGeneration:(NSUInteger)removalGeneration
                       dataVersion:(NSUInteger)dataVersion {
    id lock = self.gpRemovalLock ?: self;
    BOOL correctiveOwed = NO;
    for (int attempt = 0; attempt < 8; attempt++) {
        TemporaryHost *preMergeSnapshot = nil;
        @synchronized (lock) {
            NSUInteger currentVersion = self.gpDataVersionForUUID != nil
                ? self.gpDataVersionForUUID(snapshot.uuid) : dataVersion;
            BOOL moved = currentVersion != dataVersion
                || ![self gpSnapshotMatchesCurrentHost:snapshot];
            if ([self gpAborted]
                || [self gpHostPausedForSave:snapshot.uuid]) {
                if (!correctiveOwed) {
                    return;
                }
                // Corrective re-save of the current host,
                // despite the pause/abort (see above) —
                // unless the host was removed since the
                // landed save: then the rollback after that
                // save owns the record, and re-saving this
                // (possibly superseded) instance would
                // resurrect or overwrite the re-add.
                if (self.gpRemovalGenerationForUUID != nil
                    && self.gpRemovalGenerationForUUID(snapshot.uuid)
                        != removalGeneration) {
                    return;
                }
            }
            if (moved) {
                snapshot = [self gpSnapshotHost];
                dataVersion = currentVersion;
                if (self.gpRemovalGenerationForUUID != nil) {
                    removalGeneration =
                        self.gpRemovalGenerationForUUID(snapshot.uuid);
                }
            }
            // Pre-merge copy for the post-save comparison
            // (see above): updateHost: mutates the
            // snapshot it is handed, this copy it cannot.
            preMergeSnapshot = [self gpCopyHost:snapshot];
        }
        DataManager *dataManager = [[DataManager alloc] init];
        if (![dataManager updateHost:snapshot]) {
            // D-06: surfaced, not silent — the next poll
            // (2 s) retries the save.
            Log(LOG_E, @"DiscoveryWorker: could not save host %@",
                snapshot.name);
        }
        [self gpRollbackSaveIfRemoved:snapshot
                  removalGeneration:removalGeneration];
        @synchronized (lock) {
            NSUInteger currentVersion = self.gpDataVersionForUUID != nil
                ? self.gpDataVersionForUUID(snapshot.uuid) : dataVersion;
            if ([self gpSnapshotMatchesCurrentHost:preMergeSnapshot]) {
                // The live host still equals what this save
                // set out to persist (merge-filled nils
                // aside, which preserved the stored
                // values). A version bump with no field
                // change — a pause landing, say — leaves
                // nothing stale either.
                return; // saved state is still the newest
            }
            // Moved during the save: the landed record is
            // stale and a corrective save is owed. The
            // flag persists across the re-snapshot below,
            // so the loop's pre-check performs that save
            // even if a pause/abort landed meanwhile.
            correctiveOwed = YES;
            snapshot = [self gpSnapshotHost];
            dataVersion = currentVersion;
            if (self.gpRemovalGenerationForUUID != nil) {
                removalGeneration =
                    self.gpRemovalGenerationForUUID(snapshot.uuid);
            }
        }
    }
}

- (void)main {
    while (!self.cancelled) {
        [self discoverHost];
        if (!self.cancelled) {
            // Audit-net V11: back off offline hosts instead
            // of polling every address every 2 s forever.
            // Online/unknown keeps the responsive 2 s;
            // offline doubles to a 30 s cap (60 s for a
            // never-paired sighting). A wake/activation/
            // mDNS sighting still kicks an immediate poll
            // through the manager, so recovery is not
            // delayed by the backoff in practice.
            NSTimeInterval delay = POLL_RATE;
            if (_host.state == StateOffline) {
                _gpOfflineRounds += 1;
                NSUInteger shift = MIN(_gpOfflineRounds, (NSUInteger)4);
                delay = MIN(POLL_RATE * (1 << shift),
                            _host.serverCert.length > 0 ? 30.0 : 60.0);
            } else {
                _gpOfflineRounds = 0;
            }
            // Audit M17: interruptible sleep — a stopped worker
            // exits within 100 ms instead of lingering the
            // whole (possibly backed-off) interval into
            // stream start.
            NSTimeInterval gpSlept = 0;
            while (!self.cancelled && gpSlept < delay) {
                [NSThread sleepForTimeInterval:0.1];
                gpSlept += 0.1;
            }
        }
    }
}

- (NSArray*) getHostAddressList {
    _gpPollRound += 1; // audit-net V11
    NSMutableArray *array = [[NSMutableArray alloc] initWithCapacity:6];

    // Review-31: the active address first — it is the last
    // address that actually answered, and after a paired
    // host's in-memory relocation (scan/manual/mDNS sighting
    // at a new IP) it is the ONLY field naming the new
    // address: this list never included it, so the pinned
    // poll that was supposed to authenticate the relocation
    // kept polling the dead stored addresses and the move
    // never persisted. Dedupe below collapses repeats.
    if (_host.activeAddress.length > 0) {
        [array addObject:[Utils gpAddressPortStringByStrippingNonLinkLocalZone:_host.activeAddress]];
    }
    // GameParks: then the address the user actually added the PC by.
    // For a cloud/remote PC that is its public IP or hostname,
    // while localAddress is the machine's private LAN address, which
    // is unreachable from the phone and would burn a connection
    // timeout on every poll before falling through. At home the two
    // are the same address and the dedupe below collapses them.
    if (_host.address.length > 0) {
        [array addObject:[Utils gpAddressPortStringByStrippingNonLinkLocalZone:_host.address]];
    }
    if (_host.localAddress.length > 0) {
        [array addObject:[Utils gpAddressPortStringByStrippingNonLinkLocalZone:_host.localAddress]];
    }
    // Review-20 B1: ranked mDNS candidates next (dedupe
    // below collapses the localAddress repeat).
    for (NSString *candidate in (_host.gpUnverifiedDiscovery
            ? @[] : _host.gpLocalAddressCandidates)) {
        if (candidate.length > 0) {
            [array addObject:[Utils gpAddressPortStringByStrippingNonLinkLocalZone:candidate]];
        }
    }
    // Audit-net V11/V4: WAN/external address is polled
    // every 5th round (local paths first, and an
    // unverified sighting's external address — which may
    // be attacker-planted — is not polled at all until
    // pairing/pinned HTTPS verifies the record). If it
    // is the only address, it is always polled.
    if (_host.externalAddress.length > 0
        && !_host.gpUnverifiedDiscovery
        && (_gpPollRound % 5 == 1 || array.count == 0)) {
        [array addObject:[Utils gpAddressPortStringByStrippingNonLinkLocalZone:_host.externalAddress]];
    }
    if (_host.ipv6Address.length > 0) {
        [array addObject:[Utils gpAddressPortStringByStrippingNonLinkLocalZone:_host.ipv6Address]];
    }
    
    // Remove duplicate addresses from the list, preserving
    // insertion order. Review-22 B2: identity is canonical
    // IP + port, not the raw string — the same IPv6 address
    // in expanded/compressed form (or bracketed vs not)
    // used to be polled twice per round. Hostnames keep
    // string identity.
    NSMutableSet<NSString*> *seen = [NSMutableSet set];
    NSMutableArray<NSString*> *deduped = [NSMutableArray array];
    for (NSString *address in array) {
        NSString *key = [Utils gpCanonicalAddressKeyForAddressPortString:address];
        if (key != nil) {
            key = [NSString stringWithFormat:@"%@|%u", key,
                   [Utils addressPortStringToPort:address]];
        } else {
            key = address;
        }
        if ([seen containsObject:key]) {
            continue;
        }
        [seen addObject:key];
        [deduped addObject:address];
    }
    array = deduped;
    
    return array;
}

- (void) discoverHost {
    BOOL receivedResponse = NO;
    // Capture the poll inputs under the removal lock: the
    // address list, cert, UUID and pair state must describe
    // one moment, not a mix of pre- and post-merge values
    // read field by field while an mDNS merge rewrites them.
    id lock = self.gpRemovalLock ?: self;
    NSArray *addresses = nil;
    NSData *cert = nil;
    NSString *knownUUID = nil;
    BOOL protectedHost = NO;
    State initialState = StateUnknown;
    unsigned short httpsPort = 0;
    // Review-32: poll-start identity of the host's mutable
    // state, for the deferred unauthenticated signal's
    // apply-time recheck below. The poll can block for
    // seconds per address; a pairing success, an mDNS
    // relocation or any manager merge landing meanwhile
    // makes the remembered signal describe a world that
    // no longer exists.
    NSString *initialActiveAddress = nil;
    PairState initialPairState = PairStateUnknown;
    NSUInteger initialDataVersion = 0;
    BOOL hasInitialDataVersion = NO;
    @synchronized (lock) {
        addresses = [self getHostAddressList];
        cert = _host.serverCert;
        knownUUID = _host.uuid;
        // A known paired host: a pinned cert to authenticate
        // against, or a recorded pairing whose cert is gone.
        // Either way an unauthenticated HTTP answer must not
        // populate or persist its identity fields.
        protectedHost = cert.length > 0
            || _host.pairState == PairStatePaired;
        initialState = _host.state;
        httpsPort = _host.httpsPort;
        initialActiveAddress = [_host.activeAddress copy];
        initialPairState = _host.pairState;
        if (self.gpDataVersionForUUID != nil
            && knownUUID.length > 0) {
            initialDataVersion =
                self.gpDataVersionForUUID(knownUUID);
            hasInitialDataVersion = YES;
        }
    }

    Log(LOG_D, @"%@ has %d unique addresses", _host.name, [addresses count]);

    // Review-31: an unauthenticated answer for a protected
    // host is REMEMBERED, not applied on the spot. It used
    // to break the loop at the first such address, flipping
    // pairState to unpaired and activeAddress to that
    // address even when a later address in the same round
    // would have answered over pinned HTTPS (the PC moved,
    // an impersonator or the stale interface answered HTTP
    // first). Polling now continues over the remaining
    // addresses (and the second try, skipping addresses
    // that already definitively refused pinned HTTPS), and
    // the re-pair signal is applied after the loops only
    // if nothing authenticated.
    NSString *unauthenticatedAddress = nil;
    NSMutableSet<NSString*> *unauthenticatedAddresses =
        [NSMutableSet set];

    // Give the PC 2 tries to respond before declaring it offline if we've seen it before.
    // If this is an unknown PC, update the status after 1 attempt to get the UI refreshed quickly.
    for (int i = 0; i < (initialState == StateUnknown ? 1 : 2); i++) {
        for (NSString *address in addresses) {
            if ([unauthenticatedAddresses containsObject:address]) {
                continue; // already refused pinned HTTPS this round
            }
            if ([self gpAborted]) {
                // Get out without updating the status because
                // it might not have finished checking the various
                // addresses
                return;
            }

            BOOL authenticated = NO;
            ServerInfoResponse* serverInfoResp =
                [self requestInfoAtAddress:address cert:cert
                                 httpsPort:httpsPort
                             authenticated:&authenticated];
            // Review-9 B-M2: the request above can block for
            // seconds; if the host was removed (worker
            // cancelled) meanwhile, do not populate or re-save
            // it — that resurrected removed hosts in the
            // database.
            if ([self gpAborted]) {
                return;
            }
            BOOL answerMatches = [self checkResponse:serverInfoResp
                                         forHostUUID:knownUUID];
            if (answerMatches) {
                if (!authenticated && protectedHost) {
                    // Unauthenticated HTTP fallback answering
                    // with the known UUID (pinned HTTPS
                    // refused us, or no cert is pinned): it
                    // may ONLY signal re-pair. An impersonator
                    // at this address reporting the known UUID
                    // must not set name/MAC/addresses/HTTPS
                    // port/pair state/codec/current game via
                    // populateHost: or have them persisted.
                    // Remember the first such address and keep
                    // polling for an authenticated answer
                    // (Review-31, above); the signal is
                    // applied after the loops if none comes.
                    if (unauthenticatedAddress == nil) {
                        unauthenticatedAddress = address;
                    }
                    [unauthenticatedAddresses addObject:address];
                    continue;
                }
                if (!authenticated && !protectedHost
                    && self.gpHandleUnauthenticatedKnownPairedHost != nil) {
                    // Review-31: this worker's own host object
                    // is an unidentified sighting (off-queue
                    // mDNS poll), so protectedHost above was
                    // derived from the SIGHTING — no UUID, no
                    // cert, no pair state — and read NO even
                    // when the PC answering is a known paired
                    // host. Its unauthenticated HTTP answer
                    // was then populated onto the sighting
                    // and saved over the known record
                    // (name/MAC/addresses/HTTPS port/pair
                    // state/codec/current game, all
                    // attacker-chosen if an impersonator
                    // claimed the UUID). Check the known-host
                    // registry by the LEARNED UUID before
                    // populate/save: if a protected host is
                    // registered, the manager relocates its
                    // activeAddress in memory only and
                    // repolls it over pinned HTTPS, and this
                    // sighting populates and saves nothing.
                    NSString *learnedUUID = GPCleanServerString(
                        [serverInfoResp getStringTag:TAG_UNIQUE_ID], 128);
                    if (learnedUUID.length > 0
                        && self.gpHandleUnauthenticatedKnownPairedHost(
                               learnedUUID, address)) {
                        Log(LOG_W, @"mDNS sighting answered as known paired host %@; not populating or saving the sighting", learnedUUID);
                        return;
                    }
                }
                receivedResponse = YES;
                // Review-16 H1: abort check + populate +
                // snapshot under the removal lock, but the
                // Core Data save OUTSIDE it. DataManager
                // synchronously hops to the main queue, and
                // the main thread may be waiting for this
                // very lock (pause/remove/start from the UI)
                // — saving under the lock deadlocked. The
                // snapshot is saved after the lock is
                // released, conditionally on the host data
                // version/fields not having moved (see
                // gpSaveSnapshotConditionally:), with the
                // per-host removal-generation recheck rolling
                // the save back if (and only if) this host
                // was removed while the save was in flight,
                // preserving the Review-10 no-resurrection
                // guarantee without deleting the record when
                // discovery merely stopped (e.g. for pairing).
                TemporaryHost *snapshot = nil;
                NSUInteger removalGeneration = 0;
                NSUInteger dataVersion = 0;
                @synchronized (lock) {
                    if ([self gpAborted]) {
                        return;
                    }
                    _host.activeAddress = address;
                    [serverInfoResp populateHost:_host];
                    // State is part of the snapshot: set it
                    // here, under the lock, not after the
                    // save from a stale read.
                    _host.state = StateOnline;
                    snapshot = [self gpSnapshotHost];
                    if (self.gpRemovalGenerationForUUID != nil) {
                        removalGeneration =
                            self.gpRemovalGenerationForUUID(snapshot.uuid);
                    }
                    if (self.gpDataVersionForUUID != nil) {
                        dataVersion =
                            self.gpDataVersionForUUID(snapshot.uuid);
                    }
                }
                [self gpSaveSnapshotConditionally:snapshot
                              removalGeneration:removalGeneration
                                    dataVersion:dataVersion];
                break;
            }
        }

        if (receivedResponse) {
            Log(LOG_D, @"Received serverinfo response on try %d", i);
            break;
        }
    }

    if (!receivedResponse && unauthenticatedAddress != nil) {
        // Review-31: nothing authenticated on any address,
        // so the remembered unauthenticated answer is the
        // round's result: signal re-pair only. Nothing was
        // populated and nothing is saved; the in-memory
        // pair state flips to unpaired (so the UI offers
        // pairing) and the answering address is kept in
        // memory only, as the pairing target. A later
        // pinned-HTTPS answer repopulates and re-saves the
        // real values.
        // Review-32: recheck at apply time, atomically
        // under the lock, that the host is still the one
        // this poll started on. The signal was deferred
        // across every remaining address and try, and it
        // used to apply blind: a pairing that succeeded
        // during the poll (pairState/cert rewritten by
        // its owner, no version bump), an mDNS relocation
        // of activeAddress to a newer address, or any
        // manager merge/pause/remove (data-version bump)
        // was overwritten with the stale unpaired signal
        // and the impersonator's address. Any movement
        // suppresses the signal — and the state write
        // below, which is the same stale poll result —
        // and the next poll re-derives it against the
        // current host if it still holds.
        BOOL signalSuppressedAsStale = NO;
        @synchronized (lock) {
            if ([self gpAborted]) {
                return;
            }
            BOOL versionMoved = hasInitialDataVersion
                && self.gpDataVersionForUUID != nil
                && self.gpDataVersionForUUID(knownUUID)
                    != initialDataVersion;
            BOOL activeMoved =
                !GPFieldEqual(_host.activeAddress,
                              initialActiveAddress);
            BOOL pairStateMoved =
                _host.pairState != initialPairState;
            if (versionMoved || activeMoved || pairStateMoved) {
                signalSuppressedAsStale = YES;
            } else {
                _host.activeAddress = unauthenticatedAddress;
                _host.pairState = PairStateUnpaired;
                _host.state = StateOnline;
            }
        }
        if (signalSuppressedAsStale) {
            Log(LOG_W, @"Unauthenticated serverinfo for known paired host %@ superseded during poll; not signalling re-pair", knownUUID);
            return;
        }
        Log(LOG_W, @"Unauthenticated serverinfo for known paired host %@; signalling re-pair only", knownUUID);
        receivedResponse = YES;
    }

    // State write under the lock with the abort check: an
    // unlocked write here could resurrect Online/Offline
    // over a removal/pause that landed during the poll.
    @synchronized (lock) {
        if ([self gpAborted]) {
            return; // Review-9 B-M2: removed while polling
        }
        _host.state = receivedResponse ? StateOnline : StateOffline;
    }
    if (receivedResponse) {
        Log(LOG_D, @"Received response from: %@\n{\n\t address:%@ \n\t localAddress:%@ \n\t externalAddress:%@ \n\t ipv6Address:%@ \n\t uuid:%@ \n\t mac:%@ \n\t pairState:%d \n\t online:%d \n\t activeAddress:%@ \n}", _host.name, _host.address, _host.localAddress, _host.externalAddress, _host.ipv6Address, _host.uuid, _host.mac, _host.pairState, _host.state, _host.activeAddress);
    }
}

// Poll one address, tagging how the answer was obtained.
// authenticatedOut is YES only for a status-OK answer over
// pinned-cert HTTPS. The HTTP fallback is an explicit,
// separate probe (no HttpManager fallback request), issued
// only when pinned HTTPS definitively refuses us (401 /
// cert untrusted): its answer is unauthenticated and the
// caller may use it only to signal re-pair for a known
// paired host. Certless hosts poll over plain HTTP as
// before (discovery of an unpaired PC has nothing pinned
// to authenticate against yet).
- (ServerInfoResponse*) requestInfoAtAddress:(NSString*)address
                                        cert:(NSData*)cert
                                   httpsPort:(unsigned short)knownHttpsPort
                               authenticated:(BOOL*)authenticatedOut {
    *authenticatedOut = NO;
    // Review-26: poll on the known HTTPS port. Passing 0
    // made every poll of a paired host first do an HTTP
    // serverinfo lookup just to learn the port it already
    // knew. Both requests are fastFail here: this is a
    // 2 s-cadence poll, not a user action.
    BOOL httpsPath = cert.length > 0;
    HttpManager* hMan = [[HttpManager alloc] initWithAddress:address httpsPort:knownHttpsPort serverCert:cert];
    ServerInfoResponse* response = [[ServerInfoResponse alloc] init];
    if (!httpsPath) {
        [hMan executeRequestSynchronously:[HttpRequest requestForResponse:response
                                                           withUrlRequest:[hMan newHttpServerInfoRequest:true]]];
        return response;
    }
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:response
                                                       withUrlRequest:[hMan newServerInfoRequest:true]]];
    if ([response isStatusOk]) {
        *authenticatedOut = YES;
        return response;
    }
    // A known port that now refuses / fails TLS may simply
    // have moved (Sunshine reconfigured): one retry with
    // the port lookup (httpsPort 0) relearns it instead of
    // polling the dead port forever. The lookup itself is
    // HTTP, but it only chooses the port — the answer that
    // counts still has to pass pinned-cert HTTPS, and this
    // manager is address-only, so the looked-up port is not
    // written onto the host unless that authenticated
    // answer populates it. Timeouts do not retry — an
    // offline host must not double every poll.
    // Review-32: a cert/401 refusal is the same stale-port
    // shape and must relearn too. Sunshine's HTTPS port
    // moved and something else now holds the old one — a
    // different TLS service (pin mismatch) or a Sunshine
    // instance this client is not paired with (401) — and
    // the refusal used to skip the lookup entirely and go
    // straight to the unauthenticated re-pair signal,
    // every poll, even though the real host was answering
    // pinned HTTPS on its new port. Lookup first, pinned
    // verify on the learned port; only if that also
    // refuses cert/401 does the unauthenticated probe
    // below run. An impersonator gains nothing: the
    // learned port is used in memory for this one pinned
    // attempt and persists only via an authenticated
    // populate. (knownHttpsPort == 0 already did the
    // lookup inside the first request, so no repeat.)
    if (knownHttpsPort != 0
        && (response.statusCode == NSURLErrorCannotConnectToHost
            || response.statusCode == NSURLErrorSecureConnectionFailed
            || response.statusCode == 401
            || response.statusCode
                == NSURLErrorServerCertificateUntrusted)) {
        HttpManager* lookupMan = [[HttpManager alloc] initWithAddress:address httpsPort:0 serverCert:cert];
        ServerInfoResponse* lookupResponse = [[ServerInfoResponse alloc] init];
        [lookupMan executeRequestSynchronously:[HttpRequest requestForResponse:lookupResponse
                                                               withUrlRequest:[lookupMan newServerInfoRequest:true]]];
        if ([lookupResponse isStatusOk]) {
            *authenticatedOut = YES;
            return lookupResponse;
        }
        response = lookupResponse;
    }
    if (response.statusCode == 401
        || response.statusCode == NSURLErrorServerCertificateUntrusted) {
        // Pinned HTTPS refused us: explicit unauthenticated
        // HTTP probe, tagged as such for the caller.
        ServerInfoResponse* probeResponse = [[ServerInfoResponse alloc] init];
        [hMan executeRequestSynchronously:[HttpRequest requestForResponse:probeResponse
                                                           withUrlRequest:[hMan newHttpServerInfoRequest:true]]];
        return probeResponse;
    }
    return response;
}

- (BOOL) checkResponse:(ServerInfoResponse*)response
           forHostUUID:(NSString*)knownUUID {
    if ([response isStatusOk]) {
        // If the response is from a different host then do not update this host
        // Review-14 B-F3: compare cleaned-to-cleaned; empty host
        // UUID is unknown, and a UUID-less response never proves
        // this host (it used to succeed and mark the wrong PC).
        if ([response gpIsForHostUUID:knownUUID]) { // Review-26 shared guard
            return YES;
        } else {
            Log(LOG_D, @"Received response from incorrect host (UUID mismatch)"); // audit-net V15
        }
    }
    return NO;
}

@end
