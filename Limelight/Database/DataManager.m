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
// the same non-placeholder MAC, or the same name AND a
// shared canonical address. Name or address alone never
// adopts (a DHCP-reassigned address must not inherit
// another PC's pinned cert).
static NSString *GPNormalisedMACForAdoption(NSString *mac) {
    NSMutableString *digits = [NSMutableString string];
    for (NSUInteger i = 0; i < mac.length; i++) {
        unichar c = [mac characterAtIndex:i];
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')
            || (c >= 'A' && c <= 'F')) {
            [digits appendFormat:@"%c", (char)tolower(c)];
        }
    }
    if (digits.length != 12
        || [digits isEqualToString:@"000000000000"]) {
        return nil;
    }
    return digits;
}
static NSSet<NSString*> *GPAddressKeysForAdoption(
        NSArray<NSString*> *addresses) {
    NSMutableSet<NSString*> *keys = [NSMutableSet set];
    for (NSString *address in addresses) {
        if (address.length == 0) {
            continue;
        }
        NSString *key =
            [Utils gpCanonicalAddressKeyForAddressPortString:address];
        [keys addObject:key ?: [address lowercaseString]];
    }
    return keys;
}
static BOOL GPLegacyRecordMatchesHost(Host *record,
                                      TemporaryHost *host) {
    if (record.uuid.length > 0) {
        return NO; // only UUID-less legacy records adopt
    }
    if (record.serverCert.length > 0 && host.serverCert.length > 0
        && [record.serverCert isEqualToData:host.serverCert]) {
        return YES;
    }
    NSString *recordMAC = GPNormalisedMACForAdoption(record.mac);
    NSString *hostMAC = GPNormalisedMACForAdoption(host.mac);
    if (recordMAC != nil && [recordMAC isEqualToString:hostMAC]) {
        return YES;
    }
    if (record.name.length == 0 || host.name.length == 0
        || [record.name caseInsensitiveCompare:host.name]
               != NSOrderedSame) {
        return NO;
    }
    NSSet<NSString*> *recordKeys = GPAddressKeysForAdoption(
        @[record.address ?: @"", record.localAddress ?: @"",
          record.externalAddress ?: @"", record.ipv6Address ?: @""]);
    NSSet<NSString*> *hostKeys = GPAddressKeysForAdoption(
        @[host.address ?: @"", host.localAddress ?: @"",
          host.externalAddress ?: @"", host.ipv6Address ?: @"",
          host.activeAddress ?: @""]);
    return [recordKeys intersectsSet:hostKeys];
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

- (void) updateHost:(TemporaryHost *)host {
    // Review-11 B-L2: a nil/empty UUID is unmatchable — there
    // is no record this host could be identified with, and
    // persisting it created a fresh duplicate record on every
    // update (nil never matched) or merged distinct hosts
    // into one record (empty matched empty). Don't persist.
    if (host.uuid.length == 0) {
        Log(LOG_W, @"DataManager: not persisting host with no UUID: %@", host.name);
        return;
    }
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
        
        // Review-13 B-L5: delete duplicate records for this
        // UUID — display dedupe left them in the store to
        // resurface (stale cert/addresses) on a later fetch.
        // Review-23 B6: matching UUID-less legacy records
        // other than the adopted one are duplicates of the
        // same PC and go too.
        for (Host* record in hostRecords) {
            if (record != parent
                && ([record.uuid isEqualToString:host.uuid]
                    || GPLegacyRecordMatchesHost(record, host))) {
                [self->_managedObjectContext deleteObject:record];
            }
        }
        // Review-23 B6: adopting a legacy record preserves
        // what only it knows — the pinned cert and paired
        // state a fresh rediscovery does not carry (its
        // pairState was computed without a cert), and the
        // MAC. Without this, propagateChanges overwrote
        // the adopted record's pairState with Unpaired.
        if (parent.uuid.length == 0) {
            if (host.serverCert.length == 0
                && parent.serverCert.length > 0) {
                host.serverCert = parent.serverCert;
                if ([parent.pairState intValue] == PairStatePaired) {
                    host.pairState = PairStatePaired;
                }
            }
            if (host.mac.length == 0 && parent.mac.length > 0) {
                host.mac = parent.mac;
            }
        }
        // Push changes from the temp host to the persistent one
        [host propagateChangesToParent:parent];

        [self saveData];
    }];
}

- (void) updateAppsForExistingHost:(TemporaryHost *)host {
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

        NSMutableSet *applist = [[NSMutableSet alloc] init];
        for (TemporaryApp* app in host.appList) {
            // Add a new persistent managed object if one doesn't exist
            App* parentApp = [self getAppForTemporaryApp:app withAppRecords:appRecords];
            if (parentApp == nil) {
                NSEntityDescription* entity = [NSEntityDescription entityForName:@"App" inManagedObjectContext:self->_managedObjectContext];
                if (entity == nil) {
                    continue; // Review-11 B-M1: no store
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
        
        [self saveData];
    }];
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
        
        return settings;
    } else {
        // We should only ever have 1 settings object stored.
        // Review-13 B-L5: delete duplicates instead of
        // ignoring them — a later fetch could return a
        // different first record and settings would flip.
        if (fetchedRecords.count > 1) {
            for (NSUInteger i = 1; i < fetchedRecords.count; i++) {
                [_managedObjectContext deleteObject:fetchedRecords[i]];
            }
            [self saveData];
        }
        return [fetchedRecords objectAtIndex:0];
    }
}

- (void) removeApp:(TemporaryApp*)app {
    [_managedObjectContext performBlockAndWait:^{
        // Review-13 B-L5: delete EVERY matching record — a
        // duplicate left behind resurrects the removed app.
        BOOL deleted = NO;
        for (App* record in [self fetchRecords:@"App"] ?: @[]) {
            if (app.id.length > 0 && app.host.uuid.length > 0
                && [record.id isEqualToString:app.id]
                && [record.host.uuid isEqualToString:app.host.uuid]) {
                [self->_managedObjectContext deleteObject:record];
                deleted = YES;
            }
        }
        if (deleted) {
            [self saveData];
        }
    }];
}

- (void) removeHost:(TemporaryHost*)host {
    [_managedObjectContext performBlockAndWait:^{
        // Review-13 B-L5: delete EVERY record with this UUID.
        BOOL deleted = NO;
        for (Host* record in [self fetchRecords:@"Host"] ?: @[]) {
            // Review-23 B6: a UUID-less legacy host must be
            // forgettable too — matching legacy records
            // (strong identity, above) delete with it, and
            // a known-UUID host takes its legacy duplicates
            // with it so they cannot resurface.
            if ((host.uuid.length > 0
                    && [record.uuid isEqualToString:host.uuid])
                || GPLegacyRecordMatchesHost(record, host)) {
                [self->_managedObjectContext deleteObject:record];
                deleted = YES;
            }
        }
        if (deleted) {
            [self saveData];
        }
    }];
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

- (NSArray*) getHosts {
    __block NSMutableArray *tempHosts = [[NSMutableArray alloc] init];
    
    [_managedObjectContext performBlockAndWait:^{
        NSArray *hosts = [self fetchRecords:@"Host"];
        // Review-12 B-L6/L12: stored duplicate host records
        // (same UUID) showed as two PCs; first wins. A failed
        // fetch yields no hosts here, but update paths above
        // refuse to create duplicates on that basis.
        NSMutableSet *seenUUIDs = [NSMutableSet set];
        BOOL deletedDuplicate = NO;
        for (Host* host in hosts) {
            if (host.uuid.length > 0) {
                if ([seenUUIDs containsObject:host.uuid]) {
                    // Review-13 B-L5: delete, don't just hide.
                    [self->_managedObjectContext deleteObject:host];
                    deletedDuplicate = YES;
                    continue;
                }
                [seenUUIDs addObject:host.uuid];
            }
            [tempHosts addObject:[[TemporaryHost alloc] initFromHost:host]];
        }
        if (deletedDuplicate) {
            [self saveData];
        }
    }];
    
    return tempHosts;
}

// Only call from within performBlockAndWait!!!
- (Host*) getHostForTemporaryHost:(TemporaryHost*)tempHost withHostRecords:(NSArray*)hosts {
    // Review-11 B-L2: nil/empty UUID matches nothing — not
    // even another nil/empty record.
    if (tempHost.uuid.length == 0) {
        return nil;
    }
    for (Host* host in hosts) {
        if ([tempHost.uuid isEqualToString:host.uuid]) {
            return host;
        }
    }
    // Review-23 B6: no UUID record — adopt a matching
    // UUID-less legacy record instead of creating a second
    // record beside it (see GPLegacyRecordMatchesHost).
    for (Host* host in hosts) {
        if (GPLegacyRecordMatchesHost(host, tempHost)) {
            return host;
        }
    }

    return nil;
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

