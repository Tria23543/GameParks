#include <ctype.h> // Review-23 B6 tolower
//
//  DataManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/28/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "DataManager.h"
#import "TemporaryApp.h"
#import "TemporarySettings.h"
#import "WakeOnLanManager.h"

// Review-23 B6: UUID-less legacy record adoption. Records
// written before updateHost: refused UUID-less hosts sit
// in the store with no UUID: they never match a
// rediscovered host (which now arrives with its UUID), so
// updateHost: created a second record and the legacy one
// — with the pinned server cert, pair state and app list
// — resurfaced as a duplicate/unpaired PC forever, and
// removeHost: could not delete it at all. A legacy record
// is adopted (its UUID assigned by propagateChanges)
// only on strong identity evidence: the same pinned cert,
// the same valid MAC, or the same name AND a shared
// LOCAL-scope address. Name or address alone never adopts,
// and a shared external/public address is not evidence at
// all (every PC behind one NAT shares it; a DHCP/WAN
// reassignment must not inherit another PC's pinned cert).
static NSString *GPNormalisedMACForAdoption(NSString *mac) {
    // Strict validator (canonical forms, no zero/broadcast/
    // multicast): extracting any 12 hex digits from junk
    // made unrelated strings "the same MAC".
    if (![WakeOnLanManager isValidMacAddress:mac]) {
        return nil;
    }
    NSMutableString *digits = [NSMutableString string];
    for (NSUInteger i = 0; i < mac.length; i++) {
        unichar c = [mac characterAtIndex:i];
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')
            || (c >= 'A' && c <= 'F')) {
            [digits appendFormat:@"%c", (char)tolower(c)];
        }
    }
    return digits.length == 12 ? digits : nil;
}
static NSSet<NSString*> *GPLocalAddressKeysForAdoption(
        NSArray<NSString*> *addresses) {
    NSMutableSet<NSString*> *keys = [NSMutableSet set];
    for (NSString *address in addresses) {
        if (address.length == 0) {
            continue;
        }
        NSInteger rank = [Utils gpLocalRankForAddressPortString:address];
        BOOL localScope = (rank >= 0 && rank <= 2)
            || (rank >= 4 && rank <= 6);
        if (!localScope) {
            continue; // public/global/hostname: not local evidence
        }
        NSString *key =
            [Utils gpCanonicalAddressKeyForAddressPortString:address];
        if (key != nil) {
            [keys addObject:key];
        }
    }
    return keys;
}
// Adoption evidence strength: 3 = same pinned cert,
// 2 = same valid MAC, 1 = same name + shared local
// address, 0 = no adoption. Identity CONFLICTS veto
// weaker evidence: a record pinned to a different cert
// is a different pairing identity however well its
// MAC/name/address match (cloned MAC, reused DHCP
// address, generic hostname), and a record carrying a
// different valid MAC is a different NIC however well
// its name+local address match. The two deliberate
// exceptions: a cert match adopts despite a MAC change
// (NIC replaced, same pinned identity), and a MAC match
// adopts despite a name change (PC renamed) — neither
// exception can cross a cert conflict.
static NSInteger GPLegacyMatchEvidence(Host *record,
                                       TemporaryHost *host) {
    if (record.uuid.length > 0) {
        return 0; // only UUID-less legacy records adopt
    }
    if (record.serverCert.length > 0 && host.serverCert.length > 0) {
        return [record.serverCert isEqualToData:host.serverCert]
            ? 3 : 0;
    }
    // Audit-net P4: a paired/pinned legacy record is
    // adopted ONLY on cert evidence. MAC and name+local
    // address are unauthenticated, claimable values; they
    // may adopt only an unpaired, certless record.
    if (record.serverCert.length > 0
        || [record.pairState intValue] == PairStatePaired) {
        return 0;
    }
    NSString *recordMAC = GPNormalisedMACForAdoption(record.mac);
    NSString *hostMAC = GPNormalisedMACForAdoption(host.mac);
    if (recordMAC != nil && hostMAC != nil) {
        return [recordMAC isEqualToString:hostMAC] ? 2 : 0;
    }
    if (record.name.length == 0 || host.name.length == 0
        || [record.name caseInsensitiveCompare:host.name]
               != NSOrderedSame) {
        return 0;
    }
    // Local evidence only: address/local/ipv6 fields that
    // rank local-scope (never externalAddress, never a
    // public address in any field).
    NSSet<NSString*> *recordKeys = GPLocalAddressKeysForAdoption(
        @[record.address ?: @"", record.localAddress ?: @"",
          record.ipv6Address ?: @""]);
    NSMutableArray<NSString*> *hostAddresses = [NSMutableArray arrayWithObjects:
        host.address ?: @"", host.localAddress ?: @"",
        host.ipv6Address ?: @"", host.activeAddress ?: @"", nil];
    [hostAddresses addObjectsFromArray:host.gpLocalAddressCandidates ?: @[]];
    NSSet<NSString*> *hostKeys =
        GPLocalAddressKeysForAdoption(hostAddresses);
    return [recordKeys intersectsSet:hostKeys] ? 1 : 0;
}
static BOOL GPLegacyRecordMatchesHost(Host *record,
                                      TemporaryHost *host) {
    return GPLegacyMatchEvidence(record, host) > 0;
}
// Best-record score for duplicate/legacy merge: the keeper
// is the record carrying the most irreplaceable state
// (pinned cert + paired, apps, valid MAC, usable local
// address), not whichever fetch order returned first.
static NSInteger GPHostRecordScore(Host *record) {
    NSInteger score = 0;
    if (record.serverCert.length > 0) score += 40;
    if ([record.pairState intValue] == PairStatePaired
        && record.serverCert.length > 0) score += 40;
    score += MIN((NSInteger)record.appList.count, 20);
    if (GPNormalisedMACForAdoption(record.mac) != nil) score += 10;
    NSInteger rank =
        [Utils gpLocalRankForAddressPortString:record.localAddress ?: @""];
    if ((rank >= 0 && rank <= 2) || (rank >= 4 && rank <= 6)) score += 5;
    if (record.name.length > 0) score += 2;
    // Only validated addresses count: junk/wrong-scope
    // values are cleared on merge, so they must not make
    // a shell record outscore the record carrying the
    // usable address.
    if ([TemporaryHost gpValidatedAddress:record.address
                                 forField:@"address"] != nil) score += 1;
    if ([TemporaryHost gpValidatedAddress:record.externalAddress
                                 forField:@"externalAddress"] != nil) score += 1;
    if ([TemporaryHost gpValidatedAddress:record.ipv6Address
                                 forField:@"ipv6Address"] != nil) score += 1;
    return score;
}
// Merge a duplicate record's apps into the keeper before
// the duplicate is deleted: apps the keeper lacks move
// over; same-id apps keep the keeper's, filling a missing
// name/hidden flag from the duplicate.
static void GPMergeDuplicateApps(Host *duplicate, Host *keeper,
                                 NSManagedObjectContext *context) {
    if (duplicate == keeper) return;
    NSMutableDictionary<NSString*, App*> *keeperById =
        [NSMutableDictionary dictionary];
    for (App *app in keeper.appList) {
        if (app.id.length > 0 && keeperById[app.id] == nil) {
            keeperById[app.id] = app;
        }
    }
    for (App *app in [duplicate.appList copy]) {
        App *existing = app.id.length > 0 ? keeperById[app.id] : nil;
        if (existing == nil) {
            app.host = keeper;
            if (app.id.length > 0) keeperById[app.id] = app;
        } else {
            if (existing.name.length == 0 && app.name.length > 0) {
                existing.name = app.name;
            }
            existing.hidden = existing.hidden || app.hidden;
            existing.hdrSupported =
                existing.hdrSupported || app.hdrSupported;
            [context deleteObject:app];
        }
    }
}
// Merge a record's pinned cert + paired state into the
// temporary host. Paired state belongs to the cert it was
// paired under: it merges when the host adopts that cert
// or already carries the same cert — never onto a
// different cert. Every duplicate must be offered, not
// just the one that supplied the cert: the best-scored
// duplicate may carry the cert unpaired while a lesser
// duplicate carries the same cert paired, and stopping
// at the cert donor lost the pairing. allowPairedUpgrade
// is NO when the host arrived carrying its cert with an
// authoritative Unpaired from the server (PairStatus 0):
// a stale duplicate must not resurrect a revoked pairing.
// A certless host's Unpaired is not authoritative —
// populateHost: computes it without a pinned cert.
static void GPMergeRecordCertAndPairState(Host *record,
                                          TemporaryHost *host,
                                          BOOL allowPairedUpgrade) {
    if (record.serverCert.length == 0) {
        return;
    }
    if (host.serverCert.length == 0) {
        host.serverCert = record.serverCert;
        if ([record.pairState intValue] == PairStatePaired) {
            host.pairState = PairStatePaired;
        }
    } else if ([host.serverCert isEqualToData:record.serverCert]
               && [record.pairState intValue] == PairStatePaired
               && allowPairedUpgrade) {
        host.pairState = PairStatePaired;
    }
}
// Record-to-record form for getHosts duplicate merge:
// both sides are stored state (no fresh server verdict),
// so paired under the same/adopted cert always survives;
// the next poll's PairStatus corrects it if revoked.
static void GPMergeDuplicateCertAndPairState(Host *duplicate,
                                             Host *keeper) {
    if (duplicate.serverCert.length == 0) {
        return;
    }
    if (keeper.serverCert.length == 0) {
        keeper.serverCert = duplicate.serverCert;
        if ([duplicate.pairState intValue] == PairStatePaired) {
            keeper.pairState = @(PairStatePaired);
        }
    } else if ([keeper.serverCert isEqualToData:duplicate.serverCert]
               && [duplicate.pairState intValue] == PairStatePaired) {
        keeper.pairState = @(PairStatePaired);
    }
}
// Validated address merge: a valid current value wins
// (in repaired form); a junk/wrong-scope current value
// is treated as empty so a duplicate's valid address can
// replace it (and clears if none does); a junk/wrong-
// scope incoming value never merges, leaving the field
// empty for the next duplicate instead of blocking it
// with junk. Raw copying merged "(null):47989", private
// external addresses and special-range locals straight
// past every scope check the producers apply.
static NSString *GPMergedAddressValue(NSString *current,
                                      NSString *field,
                                      NSString *incoming) {
    NSString *currentValidated =
        [TemporaryHost gpValidatedAddress:current forField:field];
    if (currentValidated != nil) {
        return currentValidated;
    }
    return [TemporaryHost gpValidatedAddress:incoming forField:field];
}
// Host form: an explicitly cleared field (marker, or an
// empty-string value) is never merged back from a
// duplicate — the clear may be a pruned stale address a
// duplicate still carries. The empty-string form is
// converted to a marker so later duplicates in the same
// merge stay blocked too.
static void GPMergeRecordAddressIntoHost(TemporaryHost *host,
                                         NSString *field,
                                         NSString *incoming) {
    NSString *current = [host valueForKey:field];
    if (current.length == 0
        && (current != nil
            || [host.gpClearedAddressFields containsObject:field])) {
        if (current != nil) {
            NSMutableSet<NSString*> *cleared = [NSMutableSet
                setWithSet:host.gpClearedAddressFields ?: [NSSet set]];
            [cleared addObject:field];
            host.gpClearedAddressFields = [cleared copy];
            [host setValue:nil forKey:field];
        }
        return;
    }
    [host setValue:GPMergedAddressValue(current, field, incoming)
            forKey:field];
}

// Exact-remove matcher for a UUID-less host: every identity
// field both sides carry must agree (no conflicting cert/
// MAC/name), and at least one strong field must actually
// match. Strong-evidence adoption matching alone deleted
// every same-MAC/same-name+local legacy record when the
// user removed just the one shown.
static NSInteger GPExactLegacyMatchScore(Host *record,
                                         TemporaryHost *host) {
    if (record.uuid.length > 0) return -1;
    NSInteger score = 0;
    if (record.serverCert.length > 0 && host.serverCert.length > 0) {
        if (![record.serverCert isEqualToData:host.serverCert]) return -1;
        score += 4;
    }
    NSString *recordMAC = GPNormalisedMACForAdoption(record.mac);
    NSString *hostMAC = GPNormalisedMACForAdoption(host.mac);
    if (recordMAC != nil && hostMAC != nil) {
        if (![recordMAC isEqualToString:hostMAC]) return -1;
        score += 4;
    }
    BOOL nameMatches = NO;
    if (record.name.length > 0 && host.name.length > 0) {
        if ([record.name caseInsensitiveCompare:host.name]
                != NSOrderedSame) return -1;
        nameMatches = YES;
        score += 1;
    }
    NSSet<NSString*> *recordKeys = GPLocalAddressKeysForAdoption(
        @[record.address ?: @"", record.localAddress ?: @"",
          record.ipv6Address ?: @""]);
    NSMutableArray<NSString*> *hostAddresses = [NSMutableArray arrayWithObjects:
        host.address ?: @"", host.localAddress ?: @"",
        host.ipv6Address ?: @"", host.activeAddress ?: @"", nil];
    [hostAddresses addObjectsFromArray:host.gpLocalAddressCandidates ?: @[]];
    BOOL localMatches = [recordKeys intersectsSet:
        GPLocalAddressKeysForAdoption(hostAddresses)];
    if (localMatches) {
        score += 2;
    }
    // Name alone or local address alone is not exact:
    // require cert/MAC agreement, or name+local together.
    BOOL strong = score >= 4 || (nameMatches && localMatches);
    return strong ? score : -1;
}

@implementation DataManager {
    NSManagedObjectContext *_managedObjectContext;
    AppDelegate *_appDelegate;
}

- (id) init {
    self = [super init];
    
    // HACK: Avoid calling [UIApplication delegate] off the UI thread to keep
    // Main Thread Checker happy.
    if ([NSThread isMainThread]) {
        _appDelegate = (AppDelegate *)[[UIApplication sharedApplication] delegate];
    }
    else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            self->_appDelegate = (AppDelegate *)[[UIApplication sharedApplication] delegate];
        });
    }
    
    _managedObjectContext = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSMainQueueConcurrencyType];
    [_managedObjectContext setParentContext:[_appDelegate managedObjectContext]];
    
    return self;
}

- (BOOL) updateUniqueId:(NSString*)uniqueId {
    __block BOOL gpSaved = NO; // Review-16 L1
    [_managedObjectContext performBlockAndWait:^{
        Settings *settings = [self retrieveSettings];
        if (settings == nil) {
            return; // Review-12 B-M1: no store, nothing to write
        }
        settings.uniqueId = uniqueId;
        gpSaved = [self saveData];
    }];
    return gpSaved;
}

- (NSString*) getUniqueId {
    __block NSString *uid;
    
    [_managedObjectContext performBlockAndWait:^{
        uid = [self retrieveSettings].uniqueId;
    }];

    return uid;
}

- (BOOL) saveSettingsWithBitrate:(NSInteger)bitrate
                       framerate:(NSInteger)framerate
                          height:(NSInteger)height
                           width:(NSInteger)width
                     audioConfig:(NSInteger)audioConfig
                onscreenControls:(NSInteger)onscreenControls
                   optimizeGames:(BOOL)optimizeGames
                 multiController:(BOOL)multiController
                 swapABXYButtons:(BOOL)swapABXYButtons
                       audioOnPC:(BOOL)audioOnPC
                  preferredCodec:(uint32_t)preferredCodec
                  useFramePacing:(BOOL)useFramePacing
                       enableHdr:(BOOL)enableHdr
                  btMouseSupport:(BOOL)btMouseSupport
               absoluteTouchMode:(BOOL)absoluteTouchMode
                    statsOverlay:(BOOL)statsOverlay {
    __block BOOL gpSaved = NO; // Review-14 B-F7
    [_managedObjectContext performBlockAndWait:^{
        Settings* settingsToSave = [self retrieveSettings];
        if (settingsToSave == nil) {
            return; // Review-12 B-M1: no store, nothing to write
        }
        // Review-13 B-L9: clamp on save too, so an exotic
        // value never reaches the store in the first place.
        settingsToSave.framerate = [NSNumber numberWithInteger:
            framerate <= 0 ? 60 : MIN(MAX(framerate, 1), 240)];
        settingsToSave.bitrate = [NSNumber numberWithInteger:
            bitrate <= 0 ? 20000 : MIN(MAX(bitrate, 1000), 200000)];
        BOOL gpSizeOk = width >= 320 && width <= 7680
            && height >= 240 && height <= 4320;
        settingsToSave.height = [NSNumber numberWithInteger:gpSizeOk ? height : 1080];
        settingsToSave.width = [NSNumber numberWithInteger:gpSizeOk ? width : 1920];
        settingsToSave.audioConfig = [NSNumber numberWithInteger:
            audioConfig >= 8 ? 8 : (audioConfig >= 6 ? 6 : 2)];
        settingsToSave.onscreenControls = [NSNumber numberWithInteger:
            (onscreenControls < 0 || onscreenControls > 3) ? 1 : onscreenControls];
        settingsToSave.optimizeGames = optimizeGames;
        settingsToSave.multiController = multiController;
        settingsToSave.swapABXYButtons = swapABXYButtons;
        settingsToSave.playAudioOnPC = audioOnPC;
        settingsToSave.preferredCodec = preferredCodec > 3 ? 0 : preferredCodec;
        settingsToSave.useFramePacing = useFramePacing;
        settingsToSave.enableHdr = enableHdr;
        settingsToSave.btMouseSupport = btMouseSupport;
        settingsToSave.absoluteTouchMode = absoluteTouchMode;
        settingsToSave.statsOverlay = statsOverlay;

        gpSaved = [self saveData];
    }];
    return gpSaved;
}

- (BOOL) updateHost:(TemporaryHost *)host {
    // Review-11 B-L2: a nil/empty UUID is unmatchable — there
    // is no record this host could be identified with, and
    // persisting it created a fresh duplicate record on every
    // update (nil never matched) or merged distinct hosts
    // into one record (empty matched empty). Don't persist.
    if (host.uuid.length == 0) {
        Log(LOG_W, @"DataManager: not persisting host with no UUID: %@", host.name);
        return NO; // D-06: not persisted is a failure
    }
    __block BOOL gpSaved = NO;
    [_managedObjectContext performBlockAndWait:^{
        NSArray *hostRecords = [self fetchRecords:@"Host"];
        if (hostRecords == nil) {
            return; // Review-12 B-L12: fetch failed — no duplicate
        }
        // Add a new persistent managed object if one doesn't exist
        Host* parent = [self getHostForTemporaryHost:host withHostRecords:hostRecords];
        if (parent == nil) {
            NSEntityDescription* entity = [NSEntityDescription entityForName:@"Host" inManagedObjectContext:self->_managedObjectContext];
            if (entity == nil) {
                return; // Review-11 B-M1: no store — surface, don't crash
            }
            parent = [[Host alloc] initWithEntity:entity insertIntoManagedObjectContext:self->_managedObjectContext];
        }
        
        // Fields repopulated since they were cleared lose
        // their cleared markers before any merge decision.
        [host gpPruneClearedAddressFieldsForRepopulatedFields];
        // Paired-state upgrade authority (see
        // GPMergeRecordCertAndPairState): only a host that
        // arrived certless, or with no pair verdict yet,
        // may be upgraded by a stored duplicate.
        BOOL allowPairedUpgrade = host.serverCert.length == 0
            || host.pairState == PairStateUnknown;

        // Review-13 B-L5: delete duplicate records for this
        // UUID — display dedupe left them in the store to
        // resurface (stale cert/addresses) on a later fetch.
        // Review-23 B6: matching UUID-less legacy records
        // other than the adopted one are duplicates of the
        // same PC and go too. Merge strongest-evidence
        // first, then best-record score, before deleting:
        // a duplicate may be the only record carrying the
        // pinned cert, paired state, valid MAC, addresses
        // or apps, and deleting it unmerged lost exactly
        // the state adoption exists to preserve. Evidence
        // outranks score — a name+local match stuffed with
        // apps must not supply the cert ahead of the
        // cert-matching record.
        NSMutableArray<Host*> *duplicates = [NSMutableArray array];
        for (Host* record in hostRecords) {
            if (record != parent
                && ([record.uuid isEqualToString:host.uuid]
                    || GPLegacyRecordMatchesHost(record, host))) {
                [duplicates addObject:record];
            }
        }
        [duplicates sortUsingComparator:
            ^NSComparisonResult(Host *a, Host *b) {
                NSInteger ea = a.uuid.length > 0 ? 4
                    : GPLegacyMatchEvidence(a, host);
                NSInteger eb = b.uuid.length > 0 ? 4
                    : GPLegacyMatchEvidence(b, host);
                if (ea != eb) return ea > eb ? NSOrderedAscending
                                             : NSOrderedDescending;
                NSInteger sa = GPHostRecordScore(a);
                NSInteger sb = GPHostRecordScore(b);
                if (sa != sb) return sa > sb ? NSOrderedAscending
                                             : NSOrderedDescending;
                return [[[[a objectID] URIRepresentation] absoluteString]
                    compare:[[[b objectID] URIRepresentation] absoluteString]];
            }];
        // Adopting/keeping a record preserves what only it
        // knows — the pinned cert and paired state a fresh
        // rediscovery does not carry (its pairState was
        // computed without a cert), and the MAC. Without
        // this, propagateChanges overwrote pairState with
        // Unpaired (it always writes pairState). The parent
        // is the keeper identity, so it merges first: a
        // legacy duplicate pinned to a different cert than
        // the parent's is then recognisable as a conflict
        // below instead of supplying the cert itself.
        GPMergeRecordCertAndPairState(parent, host,
                                      allowPairedUpgrade);
        if (GPNormalisedMACForAdoption(host.mac) == nil
            && GPNormalisedMACForAdoption(parent.mac) != nil) {
            host.mac = parent.mac;
        }
        if (host.name.length == 0 && parent.name.length > 0) {
            host.name = parent.name;
        }
        // Keeper addresses before duplicates', validated
        // the same way: a duplicate's stale address must
        // not overwrite the parent's valid one via the
        // host, and a junk parent address clears/fills
        // instead of persisting through propagate.
        GPMergeRecordAddressIntoHost(host, @"address",
                                     parent.address);
        GPMergeRecordAddressIntoHost(host, @"localAddress",
                                     parent.localAddress);
        GPMergeRecordAddressIntoHost(host, @"externalAddress",
                                     parent.externalAddress);
        GPMergeRecordAddressIntoHost(host, @"ipv6Address",
                                     parent.ipv6Address);
        for (Host* record in duplicates) {
            // Identity conflict: a legacy record pinned to
            // a different cert than the one this host now
            // carries (from the parent or a stronger-
            // evidence duplicate) matched only on weaker
            // evidence against the certless host. It may be
            // another PC (cloned MAC, reused address) —
            // neither merge nor delete it; it stays for the
            // user to remove explicitly. Same-UUID records
            // are the same identity by definition and still
            // merge/delete, cert conflict notwithstanding
            // (reinstall), but their paired state never
            // lands on a different cert (helper enforces).
            if (record.uuid.length == 0
                && record.serverCert.length > 0
                && host.serverCert.length > 0
                && ![record.serverCert isEqualToData:host.serverCert]) {
                continue;
            }
            GPMergeRecordCertAndPairState(record, host,
                                          allowPairedUpgrade);
            if (GPNormalisedMACForAdoption(host.mac) == nil
                && GPNormalisedMACForAdoption(record.mac) != nil) {
                host.mac = record.mac;
            }
            if (host.name.length == 0 && record.name.length > 0) {
                host.name = record.name;
            }
            // Validated merge only, and never merge back a
            // field this host explicitly cleared.
            GPMergeRecordAddressIntoHost(host, @"address",
                                         record.address);
            GPMergeRecordAddressIntoHost(host, @"localAddress",
                                         record.localAddress);
            GPMergeRecordAddressIntoHost(host, @"externalAddress",
                                         record.externalAddress);
            GPMergeRecordAddressIntoHost(host, @"ipv6Address",
                                         record.ipv6Address);
            GPMergeDuplicateApps(record, parent,
                                 self->_managedObjectContext);
            [self->_managedObjectContext deleteObject:record];
        }
        // Merged addresses repopulate fields; any marker
        // that survived beside a now-valid value is stale.
        [host gpPruneClearedAddressFieldsForRepopulatedFields];
        // Push changes from the temp host to the persistent one
        [host propagateChangesToParent:parent];

        gpSaved = [self saveData]; // D-06
    }];
    return gpSaved;
}

- (BOOL) updateAppsForExistingHost:(TemporaryHost *)host {
    __block BOOL gpSaved = NO;
    [_managedObjectContext performBlockAndWait:^{
        NSArray *hostRecords = [self fetchRecords:@"Host"];
        NSArray *appRecords = [self fetchRecords:@"App"];
        if (hostRecords == nil || appRecords == nil) {
            return; // Review-12 B-L12: fetch failed — no duplicates
        }
        Host* parent = [self getHostForTemporaryHost:host withHostRecords:hostRecords];
        if (parent == nil) {
            // The host must exist to be updated
            return;
        }
        // An empty app list never wipes stored apps: a
        // status-ok-but-empty applist (broken/partial
        // server response) deleted every stored app record
        // below. Keep the stored list; a genuinely emptied
        // host still shows its last known apps rather than
        // losing favourites/hidden state irrecoverably.
        if (host.appList.count == 0 && parent.appList.count > 0) {
            Log(LOG_W, @"DataManager: empty app list for %@; keeping %lu stored apps",
                host.name, (unsigned long)parent.appList.count);
            gpSaved = YES; // deliberate no-op, not a failure
            return;
        }
        gpSaved = YES; // cleared below if any part fails
        // Adopting a legacy record here too: assign the
        // known UUID so its apps match by host UUID below
        // instead of duplicating beside the legacy ones.
        if (parent.uuid.length == 0 && host.uuid.length > 0) {
            parent.uuid = host.uuid;
        }

        NSMutableSet *applist = [[NSMutableSet alloc] init];
        for (TemporaryApp* app in host.appList) {
            // Add a new persistent managed object if one doesn't exist
            App* parentApp = [self getAppForTemporaryApp:app withAppRecords:appRecords];
            if (parentApp == nil) {
                NSEntityDescription* entity = [NSEntityDescription entityForName:@"App" inManagedObjectContext:self->_managedObjectContext];
                if (entity == nil) {
                    gpSaved = NO; // Review-11 B-M1: no store
                    continue;
                }
                parentApp = [[App alloc] initWithEntity:entity insertIntoManagedObjectContext:self->_managedObjectContext];
            }
            
            [app propagateChangesToParent:parentApp withHost:parent];

            [applist addObject:parentApp];
        }
        // Review-12 B-L6/L12: delete stored duplicate app
        // records for this host (same id, not the kept record)
        // so they cannot resurface on the next fetch.
        NSMutableSet *keptIds = [NSMutableSet set];
        for (App *kept in applist) {
            if (kept.id.length > 0) {
                [keptIds addObject:kept.id];
            }
        }
        for (App *record in appRecords) {
            // Review-13 B-L5: any record of this host not in
            // the kept set is a duplicate or an orphan left
            // by parent.appList reassignment — delete it, or
            // it resurfaces on the next fetch.
            if (record.host == parent && ![applist containsObject:record]) {
                [self->_managedObjectContext deleteObject:record];
            }
        }
        (void)keptIds;

        parent.appList = applist;

        gpSaved = [self saveData] && gpSaved; // D-06
    }];
    return gpSaved;
}

- (TemporarySettings*) getSettings {
    __block TemporarySettings *tempSettings;
    
    [_managedObjectContext performBlockAndWait:^{
        // Review-12 B-M1: propagate nil (see TemporarySettings).
        Settings *settings = [self retrieveSettings];
        tempSettings = settings != nil
            ? [[TemporarySettings alloc] initFromSettings:settings] : nil;
    }];
    
    return tempSettings;
}

- (Settings*) retrieveSettings {
    NSArray* fetchedRecords = [self fetchRecords:@"Settings"];
    if (fetchedRecords == nil) {
        return nil; // Review-12 B-L12: fetch failed, don't create a duplicate
    }
    if (fetchedRecords.count == 0) {
        // create a new settings object with the default values
        NSEntityDescription* entity = [NSEntityDescription entityForName:@"Settings" inManagedObjectContext:_managedObjectContext];
        if (entity == nil) {
            return nil; // Review-11 B-M1: no store — callers nil-message
        }
        Settings* settings = [[Settings alloc] initWithEntity:entity insertIntoManagedObjectContext:_managedObjectContext];
        // Audit D-12: a fresh record is validated and
        // persisted immediately — returning an unsaved
        // record whose fields are whatever the model
        // defaults happen to be (and which a later save
        // failure silently drops) made every reader
        // trust state that was never stored.
        settings.bitrate = @10000;
        settings.framerate = @60;
        settings.width = @1280;
        settings.height = @720;
        settings.audioConfig = @2;
        settings.onscreenControls = @1;
        settings.optimizeGames = YES;
        settings.multiController = YES;
        settings.swapABXYButtons = NO;
        settings.playAudioOnPC = NO;
        settings.preferredCodec = 1; // model factory (useHevc rename)
        settings.useFramePacing = NO;
        settings.enableHdr = NO;
        settings.btMouseSupport = NO;
        settings.absoluteTouchMode = NO;
        settings.statsOverlay = NO;
        if (![self saveData]) {
            [_managedObjectContext deleteObject:settings];
            return nil;
        }
        return settings;
    } else {
        // We should only ever have 1 settings object stored.
        // Review-13 B-L5: delete duplicates instead of
        // ignoring them — a later fetch could return a
        // different first record and settings would flip.
        // Audit D-12: the keeper is the record carrying
        // the most deliberate state (uniqueId + fields
        // off factory), not an arbitrary fetch-order
        // first; a uniqueId only a duplicate holds is
        // merged onto the keeper before deletion.
        Settings *keeper = fetchedRecords[0];
        NSInteger keeperScore = -1;
        for (Settings *record in fetchedRecords) {
            NSInteger score = 0;
            if (record.uniqueId.length > 0) score += 4;
            if (record.bitrate.intValue != 10000) score++;
            if (record.width.intValue != 1280
                || record.height.intValue != 720) score++;
            if (record.framerate.intValue != 60) score++;
            if (record.audioConfig.intValue != 2) score++;
            if (record.onscreenControls.intValue != 1) score++;
            if (record.statsOverlay) score++;
            if (score > keeperScore) {
                keeperScore = score;
                keeper = record;
            }
        }
        if (fetchedRecords.count > 1) {
            for (Settings *record in fetchedRecords) {
                if (record == keeper) continue;
                if (keeper.uniqueId.length == 0
                    && record.uniqueId.length > 0) {
                    keeper.uniqueId = record.uniqueId;
                }
                [_managedObjectContext deleteObject:record];
            }
            [self saveData];
        }
        return keeper;
    }
}

- (BOOL) removeApp:(TemporaryApp*)app {
    __block BOOL gpSaved = NO;
    [_managedObjectContext performBlockAndWait:^{
        // D-14: predicate fetch for just this app.
        NSArray *records = (app.id.length > 0
                && app.host.uuid.length > 0)
            ? [self fetchRecords:@"App" predicate:
                [NSPredicate predicateWithFormat:
                    @"id == %@ AND host.uuid == %@",
                    app.id, app.host.uuid]]
            : @[];
        if (records == nil) {
            return; // D-06: fetch failed — delete nothing
        }
        // Review-13 B-L5: delete EVERY matching record — a
        // duplicate left behind resurrects the removed app.
        BOOL deleted = NO;
        for (App* record in records) {
            if (app.id.length > 0 && app.host.uuid.length > 0
                && [record.id isEqualToString:app.id]
                && [record.host.uuid isEqualToString:app.host.uuid]) {
                [self->_managedObjectContext deleteObject:record];
                deleted = YES;
            }
        }
        // Already absent is success (goal state holds).
        gpSaved = deleted ? [self saveData] : YES;
    }];
    return gpSaved;
}

- (BOOL) removeHost:(TemporaryHost*)host {
    __block BOOL gpSaved = NO;
    [_managedObjectContext performBlockAndWait:^{
        NSArray *records = [self fetchRecords:@"Host"];
        if (records == nil) {
            return; // fetch failed: delete nothing on a guess
        }
        BOOL deleted = NO;
        if (host.uuid.length > 0) {
            // Delete EVERY record with this UUID, plus its
            // matching legacy duplicates so they cannot
            // resurface (Review-13 B-L5 / Review-23 B6).
            for (Host* record in records) {
                if ([record.uuid isEqualToString:host.uuid]
                    || GPLegacyRecordMatchesHost(record, host)) {
                    [self->_managedObjectContext deleteObject:record];
                    deleted = YES;
                }
            }
        } else {
            // UUID-less legacy host: exact remove only —
            // the single best record whose carried identity
            // fields all agree with this host. Deleting
            // every strong-evidence match removed other
            // legacy PCs sharing a MAC/name+local address.
            Host *best = nil;
            NSInteger bestScore = -1;
            for (Host* record in records) {
                NSInteger score = GPExactLegacyMatchScore(record, host);
                if (score > bestScore) {
                    bestScore = score;
                    best = record;
                }
            }
            if (best != nil) {
                [self->_managedObjectContext deleteObject:best];
                deleted = YES;
            }
        }
        gpSaved = deleted ? [self saveData] : YES;
    }];
    return gpSaved;
}

- (BOOL) saveData { // Review-14 B-F7: success is reportable
    NSError* error = nil;
    BOOL ok = YES;
    if ([_managedObjectContext hasChanges] && ![_managedObjectContext save:&error]) {
        Log(LOG_E, @"Unable to save hosts to database: %@", error);
        ok = NO;
    }
    if (![_appDelegate saveContext]) {
        ok = NO;
    }
    return ok;
}

- (NSArray* _Nullable) getHosts {
    __block NSMutableArray *tempHosts = [[NSMutableArray alloc] init];
    __block BOOL fetchFailed = NO;

    [_managedObjectContext performBlockAndWait:^{
        NSArray *hosts = [self fetchRecords:@"Host"];
        if (hosts == nil) {
            // D-06: a failed fetch is "unknown", not
            // "no hosts" — seeding/launch must not read
            // it as a fresh install.
            fetchFailed = YES;
            return;
        }
        // Stored duplicate host records (same UUID) showed
        // as two PCs. Keep the BEST record (cert/paired/
        // apps/MAC), merge the others into it, then delete
        // them — first-wins could keep an unpaired shell
        // and delete the record carrying the pinned cert.
        NSMutableDictionary<NSString*, Host*> *keeperByUUID =
            [NSMutableDictionary dictionary];
        for (Host* host in hosts) {
            if (host.uuid.length == 0) continue;
            Host *keeper = keeperByUUID[host.uuid];
            if (keeper == nil
                || GPHostRecordScore(host) > GPHostRecordScore(keeper)) {
                keeperByUUID[host.uuid] = host;
            }
        }
        BOOL storeChanged = NO;
        // Two passes: merge/delete duplicates first, then
        // snapshot keepers. One pass created the keeper's
        // TemporaryHost before later duplicates merged
        // into it whenever the keeper sorted first, so the
        // merged cert/paired state/addresses/apps never
        // reached the displayed host that launch.
        for (Host* host in hosts) {
            if (host.uuid.length > 0
                && keeperByUUID[host.uuid] != host) {
                Host *keeper = keeperByUUID[host.uuid];
                // Every duplicate is offered: paired state
                // under the keeper's cert may sit on a
                // duplicate that did not supply the cert.
                GPMergeDuplicateCertAndPairState(host, keeper);
                if (GPNormalisedMACForAdoption(keeper.mac) == nil
                    && GPNormalisedMACForAdoption(host.mac) != nil) {
                    keeper.mac = host.mac;
                }
                // Validated merge: junk/wrong-scope keeper
                // values are replaced or cleared, junk
                // duplicate values never merge.
                keeper.address = GPMergedAddressValue(
                    keeper.address, @"address", host.address);
                keeper.localAddress = GPMergedAddressValue(
                    keeper.localAddress, @"localAddress",
                    host.localAddress);
                keeper.externalAddress = GPMergedAddressValue(
                    keeper.externalAddress, @"externalAddress",
                    host.externalAddress);
                keeper.ipv6Address = GPMergedAddressValue(
                    keeper.ipv6Address, @"ipv6Address",
                    host.ipv6Address);
                if (keeper.name.length == 0) keeper.name = host.name;
                GPMergeDuplicateApps(host, keeper,
                                     self->_managedObjectContext);
                [self->_managedObjectContext deleteObject:host];
                storeChanged = YES;
            }
        }
        for (Host* host in hosts) {
            if (host.uuid.length > 0
                && keeperByUUID[host.uuid] != host) {
                continue; // merged + deleted above
            }
            // Repair the kept record itself in the store:
            // junk/wrong-scope stored addresses (a private
            // externalAddress above all) clear here instead
            // of resurrecting through every later merge,
            // and bare-IPv6/zoned forms persist repaired.
            NSString *repairedAddress = GPMergedAddressValue(
                host.address, @"address", nil);
            NSString *repairedLocal = GPMergedAddressValue(
                host.localAddress, @"localAddress", nil);
            NSString *repairedExternal = GPMergedAddressValue(
                host.externalAddress, @"externalAddress", nil);
            NSString *repairedIPv6 = GPMergedAddressValue(
                host.ipv6Address, @"ipv6Address", nil);
            if ((repairedAddress != host.address
                    && ![repairedAddress isEqual:host.address])
                || (repairedLocal != host.localAddress
                    && ![repairedLocal isEqual:host.localAddress])
                || (repairedExternal != host.externalAddress
                    && ![repairedExternal isEqual:host.externalAddress])
                || (repairedIPv6 != host.ipv6Address
                    && ![repairedIPv6 isEqual:host.ipv6Address])) {
                host.address = repairedAddress;
                host.localAddress = repairedLocal;
                host.externalAddress = repairedExternal;
                host.ipv6Address = repairedIPv6;
                storeChanged = YES;
            }
            [tempHosts addObject:[[TemporaryHost alloc] initFromHost:host]];
        }
        if (storeChanged && ![self saveData]) {
            Log(LOG_E, @"DataManager: getHosts duplicate-merge save failed");
        }
    }];

    return fetchFailed ? nil : tempHosts;
}

// Only call from within performBlockAndWait!!!
- (Host*) getHostForTemporaryHost:(TemporaryHost*)tempHost withHostRecords:(NSArray*)hosts {
    // Review-11 B-L2: nil/empty UUID matches nothing — not
    // even another nil/empty record.
    if (tempHost.uuid.length == 0) {
        return nil;
    }
    // Best UUID record, then best matching legacy record
    // (deterministic: fetch order breaks ties).
    Host *best = nil;
    for (Host* host in hosts) {
        if ([tempHost.uuid isEqualToString:host.uuid]
            && (best == nil
                || GPHostRecordScore(host) > GPHostRecordScore(best))) {
            best = host;
        }
    }
    if (best != nil) {
        return best;
    }
    // Review-23 B6: no UUID record — adopt a matching
    // UUID-less legacy record instead of creating a second
    // record beside it (see GPLegacyMatchEvidence).
    // Strongest evidence wins over best-record score: a
    // name+local record stuffed with apps must not be
    // adopted (and given this UUID) ahead of the record
    // carrying the same pinned cert.
    NSInteger bestEvidence = 0;
    for (Host* host in hosts) {
        NSInteger evidence = GPLegacyMatchEvidence(host, tempHost);
        if (evidence > 0
            && (best == nil || evidence > bestEvidence
                || (evidence == bestEvidence
                    && GPHostRecordScore(host)
                           > GPHostRecordScore(best)))) {
            best = host;
            bestEvidence = evidence;
        }
    }
    return best;
}

// Only call from within performBlockAndWait!!!
- (App*) getAppForTemporaryApp:(TemporaryApp*)tempApp withAppRecords:(NSArray*)apps {
    // Review-11 B-L2: an app with no id, or on a host with no
    // UUID, is unmatchable (empty==empty merged distinct apps).
    if (tempApp.id.length == 0 || tempApp.host.uuid.length == 0) {
        return nil;
    }
    for (App* app in apps) {
        if ([app.id isEqualToString:tempApp.id] &&
            [app.host.uuid isEqualToString:tempApp.host.uuid]) {
            return app;
        }
    }

    return nil;
}

// Audit D-14: predicate fetch so single-record paths
// do not materialise whole entities.
- (NSArray*) fetchRecords:(NSString*)entityName
                predicate:(NSPredicate*)predicate {
    NSFetchRequest* fetchRequest = [[NSFetchRequest alloc] init];
    NSEntityDescription* entity = [NSEntityDescription
        entityForName:entityName
        inManagedObjectContext:_managedObjectContext];
    if (entity == nil) {
        return nil;
    }
    [fetchRequest setEntity:entity];
    [fetchRequest setPredicate:predicate];
    NSError* error = nil;
    NSArray* fetchedRecords = [_managedObjectContext
        executeFetchRequest:fetchRequest error:&error];
    if (fetchedRecords == nil) {
        Log(LOG_E, @"DataManager: fetch of %@ failed: %@",
            entityName, error);
    }
    return fetchedRecords;
}

- (NSArray*) fetchRecords:(NSString*)entityName {
    NSArray* fetchedRecords;
    
    NSFetchRequest* fetchRequest = [[NSFetchRequest alloc] init];
    NSEntityDescription* entity = [NSEntityDescription entityForName:entityName inManagedObjectContext:_managedObjectContext];
    if (entity == nil) {
        // Review-12 B-L12: nil, not empty — "fetch failed" must
        // not read as "no records", or callers create duplicate
        // hosts/settings/apps on top of the existing ones.
        return nil;
    }
    [fetchRequest setEntity:entity];

    NSError* error = nil;
    fetchedRecords = [_managedObjectContext executeFetchRequest:fetchRequest error:&error];
    if (fetchedRecords == nil) {
        Log(LOG_E, @"DataManager: fetch of %@ failed: %@", entityName, error);
        return nil;
    }
    // Review-14 B-F12: deterministic order (objectID URI) so
    // duplicate Host/App/Settings keeper selection is the same
    // record every launch — unsorted fetch order flip-flopped
    // which duplicate's cert/address/settings won.
    return [fetchedRecords sortedArrayUsingComparator:
        ^NSComparisonResult(NSManagedObject *a, NSManagedObject *b) {
            return [[[[a objectID] URIRepresentation] absoluteString]
                compare:[[[b objectID] URIRepresentation] absoluteString]];
        }];
}

@end

