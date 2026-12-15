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

- (void) updateUniqueId:(NSString*)uniqueId {
    [_managedObjectContext performBlockAndWait:^{
        Settings *settings = [self retrieveSettings];
        if (settings == nil) {
            return; // Review-12 B-M1: no store, nothing to write
        }
        settings.uniqueId = uniqueId;
        [self saveData];
    }];
}

- (NSString*) getUniqueId {
    __block NSString *uid;
    
    [_managedObjectContext performBlockAndWait:^{
        uid = [self retrieveSettings].uniqueId;
    }];

    return uid;
}

- (void) saveSettingsWithBitrate:(NSInteger)bitrate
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
    
    [_managedObjectContext performBlockAndWait:^{
        Settings* settingsToSave = [self retrieveSettings];
        if (settingsToSave == nil) {
            return; // Review-12 B-M1: no store, nothing to write
        }
        settingsToSave.framerate = [NSNumber numberWithInteger:framerate];
        settingsToSave.bitrate = [NSNumber numberWithInteger:bitrate];
        settingsToSave.height = [NSNumber numberWithInteger:height];
        settingsToSave.width = [NSNumber numberWithInteger:width];
        settingsToSave.audioConfig = [NSNumber numberWithInteger:audioConfig];
        settingsToSave.onscreenControls = [NSNumber numberWithInteger:onscreenControls];
        settingsToSave.optimizeGames = optimizeGames;
        settingsToSave.multiController = multiController;
        settingsToSave.swapABXYButtons = swapABXYButtons;
        settingsToSave.playAudioOnPC = audioOnPC;
        settingsToSave.preferredCodec = preferredCodec;
        settingsToSave.useFramePacing = useFramePacing;
        settingsToSave.enableHdr = enableHdr;
        settingsToSave.btMouseSupport = btMouseSupport;
        settingsToSave.absoluteTouchMode = absoluteTouchMode;
        settingsToSave.statsOverlay = statsOverlay;
        
        [self saveData];
    }];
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
            if (record.host == parent
                && record.id.length > 0
                && [keptIds containsObject:record.id]
                && ![applist containsObject:record]) {
                [self->_managedObjectContext deleteObject:record];
            }
        }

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
        // we should only ever have 1 settings object stored
        return [fetchedRecords objectAtIndex:0];
    }
}

- (void) removeApp:(TemporaryApp*)app {
    [_managedObjectContext performBlockAndWait:^{
        App* managedApp = [self getAppForTemporaryApp:app withAppRecords:[self fetchRecords:@"App"]];
        if (managedApp != nil) {
            [self->_managedObjectContext deleteObject:managedApp];
            [self saveData];
        }
    }];
}

- (void) removeHost:(TemporaryHost*)host {
    [_managedObjectContext performBlockAndWait:^{
        Host* managedHost = [self getHostForTemporaryHost:host withHostRecords:[self fetchRecords:@"Host"]];
        if (managedHost != nil) {
            [self->_managedObjectContext deleteObject:managedHost];
            [self saveData];
        }
    }];
}

- (void) saveData {
    NSError* error;
    if ([_managedObjectContext hasChanges] && ![_managedObjectContext save:&error]) {
        Log(LOG_E, @"Unable to save hosts to database: %@", error);
    }

    [_appDelegate saveContext];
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
        for (Host* host in hosts) {
            if (host.uuid.length > 0) {
                if ([seenUUIDs containsObject:host.uuid]) {
                    continue;
                }
                [seenUUIDs addObject:host.uuid];
            }
            [tempHosts addObject:[[TemporaryHost alloc] initFromHost:host]];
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
    return fetchedRecords;
}

@end

