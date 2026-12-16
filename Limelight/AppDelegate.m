//
//  AppDelegate.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/17/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "AppDelegate.h"
#if !TARGET_OS_TV
#import "GPBootstrap.h"
#import "GPSessionController.h"
#import "Moonlight-Swift.h"
#endif

@interface AppDelegate () {
    NSUInteger _gpShortcutGeneration; // Review-15 B10
}
@end

@implementation AppDelegate

@synthesize managedObjectContext = _managedObjectContext;
@synthesize managedObjectModel = _managedObjectModel;
@synthesize persistentStoreCoordinator = _persistentStoreCoordinator;

static NSOperationQueue* mainQueue;

#if TARGET_OS_TV
static NSString* DB_NAME = @"Moonlight_tvOS.bin";
#else
static NSString* DB_NAME = @"Limelight_iOS.sqlite";
#endif

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
#if !TARGET_OS_TV
    UIApplicationShortcutItem* shortcut = [launchOptions valueForKey:UIApplicationLaunchOptionsShortcutItemKey];
    if (shortcut != nil) {
        id rawUuid = [shortcut.userInfo objectForKey:@"UUID"];
        _pcUuidToLoad = [rawUuid isKindOfClass:[NSString class]] ? rawUuid : nil; // Review-15 B10
    }

    // GameParks: replace the stock front-end with the GameParks UI.
    // The streaming engine (discovery, pairing, streaming) is unchanged.
    if (self.window != nil) {
        [GPBootstrap installInWindow:self.window];
    }
    [self gpConsumeShortcut]; // Review-13 B-L20
#endif
    return YES;
}

#if !TARGET_OS_TV
// Review-13 B-L20: consume the home-screen shortcut. The
// GameParks UI replaced MainFrameViewController — the only
// consumer of pcUuidToLoad — so the shortcut did nothing and
// its completion handler was never called. Select the PC and
// open its page when the tab root is topmost; always clear
// the pending UUID and answer the completion exactly once.
- (void)gpConsumeShortcut {
    // Review-15 B10: generation-stamped. A second shortcut
    // arriving while this one is being consumed (selectHost
    // can re-enter) supersedes it — the stale one must not
    // push its page or answer YES over the newer request.
    NSUInteger generation = ++_gpShortcutGeneration;
    id rawUuid = _pcUuidToLoad;
    NSString *uuid = [rawUuid isKindOfClass:[NSString class]] ? rawUuid : nil;
    void (^completion)(BOOL) = _shortcutCompletionHandler;
    _pcUuidToLoad = nil;
    _shortcutCompletionHandler = nil;
    if (uuid.length == 0) {
        if (completion != nil) completion(NO);
        return;
    }
    GPSessionController *session = [GPSessionController sharedController];
    TemporaryHost *found = nil;
    for (TemporaryHost *host in session.hosts) {
        if ([host.uuid isEqualToString:uuid]) {
            found = host;
            break;
        }
    }
    if (found == nil) {
        if (completion != nil) completion(NO);
        return;
    }
    // Review-16 L6: openability BEFORE selecting. The old
    // order selected the shortcut's PC first and only then
    // discovered the page could not open (modal up, stream
    // screen on top, transition running) — the shortcut
    // reported failure but had silently moved the
    // selection anyway. A transition in flight also counts
    // as not openable: pushing into it is dropped or
    // corrupts the stack.
    UIViewController *root = self.window.rootViewController;
    UINavigationController *nav =
        [root isKindOfClass:[UINavigationController class]]
            ? (UINavigationController *)root : nil;
    UIViewController *top = nav.topViewController;
    BOOL alreadyOpen = [top isKindOfClass:[GPHostViewController class]]
        && [[(GPHostViewController *)top gpHostUuid] isEqualToString:uuid];
    BOOL canOpen = nav != nil
        && root.presentedViewController == nil
        && nav.transitionCoordinator == nil
        && top.transitionCoordinator == nil
        && ([top isKindOfClass:[GPTabBarController class]] || alreadyOpen);
    if (!canOpen) {
        if (completion != nil) completion(NO);
        return;
    }
    TemporaryHost *previousSelection = session.selectedHost;
    [session selectHost:found];
    if (generation != _gpShortcutGeneration) {
        // Superseded (B10): roll the selection back unless
        // the newer shortcut already moved it elsewhere.
        if (session.selectedHost == found) {
            [session selectHost:previousSelection];
        }
        if (completion != nil) completion(NO);
        return;
    }
    // Review-15 B10: answer YES only if the PC page actually
    // opened (or is already open for this host).
    BOOL opened = alreadyOpen;
    if (!alreadyOpen) {
        GPHostViewController *page =
            [[GPHostViewController alloc] initWithHost:found];
        [nav pushViewController:page animated:NO];
        opened = nav.topViewController == page;
    }
    if (!opened && session.selectedHost == found) {
        // Review-16 L6: the push did not take — restore the
        // selection the shortcut displaced.
        [session selectHost:previousSelection];
    }
    if (completion != nil) completion(opened);
}
#endif

#if !TARGET_OS_TV
- (void)application:(UIApplication *)application performActionForShortcutItem:(UIApplicationShortcutItem *)shortcutItem completionHandler:(void (^)(BOOL succeeded))completionHandler {
    // Review-15 B10: a still-pending earlier shortcut is
    // answered (NO, superseded) instead of its completion
    // handler being overwritten and never called.
    if (_shortcutCompletionHandler != nil) {
        void (^stale)(BOOL) = _shortcutCompletionHandler;
        _shortcutCompletionHandler = nil;
        stale(NO);
    }
    _gpShortcutGeneration += 1;
    id rawUuid = [shortcutItem.userInfo objectForKey:@"UUID"];
    _pcUuidToLoad = [rawUuid isKindOfClass:[NSString class]] ? rawUuid : nil;
    _shortcutCompletionHandler = completionHandler;
    [self gpConsumeShortcut]; // Review-13 B-L20
}

// GameParks: orientation follows the visible screen — the GameParks UI
// is portrait-only, the stream screen is landscape. The app's root is a
// navigation controller holding the whole GameParks flow, so resolve
// the top view controller (through any presented controller) and use
// its mask. Without this, the Info.plist value rules every screen.
- (UIInterfaceOrientationMask)application:(UIApplication *)application supportedInterfaceOrientationsForWindow:(UIWindow *)window {
    UIViewController* vc = window.rootViewController;
    // Walk the presented chain, but never resolve to an alert: an
    // alert's own mask (all orientations) would briefly unlock
    // rotation for the screen underneath it.
    while (vc.presentedViewController != nil) {
        UIViewController* presented = vc.presentedViewController;
        if ([presented isKindOfClass:[UIAlertController class]]) {
            break;
        }
        vc = presented;
    }
    if ([vc isKindOfClass:[UINavigationController class]]) {
        vc = [(UINavigationController*)vc topViewController];
    }
    if (vc != nil) {
        return [vc supportedInterfaceOrientations];
    }
    return UIInterfaceOrientationMaskPortrait;
}
#endif

- (void)applicationWillResignActive:(UIApplication *)application
{
    // Sent when the application is about to move from active to inactive state. This can occur for certain types of temporary interruptions (such as an incoming phone call or SMS message) or when the user quits the application and it begins the transition to the background state.
    // Use this method to pause ongoing tasks, disable timers, and throttle down OpenGL ES frame rates. Games should use this method to pause the game.
}

- (void)applicationDidEnterBackground:(UIApplication *)application
{
    // Use this method to release shared resources, save user data, invalidate timers, and store enough application state information to restore your application to its current state in case it is terminated later.
    // If your application supports background execution, this method is called instead of applicationWillTerminate: when the user quits.
}

- (void)applicationWillEnterForeground:(UIApplication *)application
{
    // Called as part of the transition from the background to the inactive state; here you can undo many of the changes made on entering the background.
}

- (void)applicationDidBecomeActive:(UIApplication *)application
{
    // Restart any tasks that were paused (or not yet started) while the application was inactive. If the application was previously in the background, optionally refresh the user interface.
}

- (void)applicationWillTerminate:(UIApplication *)application
{
    // Saves changes in the application's managed object context before the application terminates.
    [self saveContext];
}

- (BOOL)saveContext // Review-14 B-F7
{
    // Audit D-12: no context = nothing was saved;
    // reporting success hid a dead store.
    __block BOOL gpSaved = NO;
    NSManagedObjectContext *managedObjectContext = [self managedObjectContext];
    if (managedObjectContext != nil) {
        gpSaved = YES;
        // Review-13 B-L18: synchronous parent save. The async
        // performBlock meant DataManager's saveData returned
        // before anything reached disk — a kill in that window
        // lost the just-paired cert / settings / host removal.
        [managedObjectContext performBlockAndWait:^{
            if (![managedObjectContext hasChanges]) {
                return;
            }
            NSError *error = nil;
            if (![managedObjectContext save:&error]) {
                Log(LOG_E, @"Critical database error: %@, %@", error, [error userInfo]);
                gpSaved = NO;
            }
            
#if TARGET_OS_TV
            NSData* dbData = [NSData dataWithContentsOfURL:[[[[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask] lastObject] URLByAppendingPathComponent:DB_NAME]];
            [[NSUserDefaults standardUserDefaults] setObject:dbData forKey:DB_NAME];
#endif
        }];
    }
    return gpSaved;
}

#pragma mark - Core Data stack

// Returns the managed object context for the application.
// If the context doesn't already exist, it is created and bound to the persistent store coordinator for the application.
- (NSManagedObjectContext *)managedObjectContext
{
    // Review-12 B-L12: synchronised stack — concurrent first
    // access from discovery/session threads could build two
    // contexts/coordinators and split the store.
    @synchronized (self) {
        if (_managedObjectContext != nil) {
            return _managedObjectContext;
        }
        NSPersistentStoreCoordinator *coordinator = [self persistentStoreCoordinator];
        if (coordinator != nil) {
            _managedObjectContext = [[NSManagedObjectContext alloc] initWithConcurrencyType:NSPrivateQueueConcurrencyType];
            [_managedObjectContext setPersistentStoreCoordinator:coordinator];
        }
        return _managedObjectContext;
    }
}

// Returns the managed object model for the application.
// If the model doesn't already exist, it is created from the application's model.
- (NSManagedObjectModel *)managedObjectModel
{
    @synchronized (self) { // Review-12 B-L12
        if (_managedObjectModel != nil) {
            return _managedObjectModel;
        }
        NSURL *modelURL = [[NSBundle mainBundle] URLForResource:@"Limelight" withExtension:@"momd"];
        _managedObjectModel = modelURL ? [[NSManagedObjectModel alloc] initWithContentsOfURL:modelURL]
                                       : [NSManagedObjectModel mergedModelFromBundles:nil];
        return _managedObjectModel;
    }
}

// Returns the persistent store coordinator for the application.
// If the coordinator doesn't already exist, it is created and the application's store added to it.
- (NSPersistentStoreCoordinator *)persistentStoreCoordinator
{
    @synchronized (self) { // Review-12 B-L12 (recursive: model getter re-takes it)
        return [self gpPersistentStoreCoordinatorLocked];
    }
}

- (NSPersistentStoreCoordinator *)gpPersistentStoreCoordinatorLocked
{
    if (_persistentStoreCoordinator != nil) {
        return _persistentStoreCoordinator;
    }

    // Review-11 B-M1: bounded recovery. The old code dropped
    // the database and recursed — but _persistentStoreCoordinator
    // was already set, so the recursion returned the same
    // store-less coordinator and the add was never retried;
    // every fetch then failed for the life of the process.
    // Now: at most two attempts (the second on a fresh
    // coordinator after dropping the store file), and a
    // second failure surfaces as nil instead of a coordinator
    // with no store.
    NSManagedObjectModel *model = [self managedObjectModel];
    if (model == nil) {
        Log(LOG_E, @"Critical database error: no managed object model");
        return nil;
    }
    // Audit D-26: explicit file protection for the
    // store (it holds pairing certs): readable after
    // first unlock, matching background-refresh needs.
    // Backup inclusion stays: hosts/settings are user
    // data a restore should bring back; caches (box
    // art) already live outside backup.
    NSDictionary *options = [NSDictionary dictionaryWithObjectsAndKeys:
                             [NSNumber numberWithBool:YES], NSMigratePersistentStoresAutomaticallyOption,
                             [NSNumber numberWithBool:YES], NSInferMappingModelAutomaticallyOption,
                             NSFileProtectionCompleteUntilFirstUserAuthentication,
                             NSPersistentStoreFileProtectionKey, nil];
    NSString* storeType;

#if TARGET_OS_TV
    // Use a binary store for tvOS since we will need exclusive access to the file
    // to serialize into NSUserDefaults.
    storeType = NSBinaryStoreType;
#else
    storeType = NSSQLiteStoreType;
#endif

    for (int attempt = 0; attempt < 2; attempt++) {
        NSPersistentStoreCoordinator *coordinator =
            [[NSPersistentStoreCoordinator alloc] initWithManagedObjectModel:model];

        // We must ensure the persistent store is ready to opened
        [self preparePersistentStore];

        NSError *error = nil;
        if ([coordinator addPersistentStoreWithType:storeType configuration:nil URL:[self getStoreURL] options:options error:&error]) {
            _persistentStoreCoordinator = coordinator;
            if (attempt > 0) {
                // Fresh store is live after a quarantine:
                // keep the two newest quarantined copies
                // for recovery, prune older ones (D-03).
                [self gpPruneQuarantinedDatabasesKeeping:2];
            }
            return _persistentStoreCoordinator;
        }

        Log(LOG_E, @"Critical database error: %@, %@", error, [error userInfo]);
        if (attempt == 0 && [self gpStoreErrorIsCorruption:error]) {
            // Audit D-03: quarantine (never delete) the
            // corrupt store, then retry once on a fresh
            // coordinator (the ivar stays nil until an add
            // actually succeeds). If the quarantine move
            // fails, do not overwrite the only copy —
            // surface nil and leave the file in place.
            if (![self gpQuarantineDatabase]) {
                Log(LOG_E, @"Critical database error: corrupt store could not be quarantined; leaving it in place");
                return nil;
            }
        } else if (attempt == 0) {
            // Review-12 B-L12: disk-full / IO / busy is not
            // corruption — dropping the database would destroy
            // the user's hosts/settings for a transient fault.
            // Surface nil and leave the file for a later launch.
            return nil;
        }
    }

    Log(LOG_E, @"Critical database error: persistent store could not be opened after retry");
    return nil;
}

#pragma mark - Application's Documents directory

// Returns the URL to the application's Documents directory.
- (NSURL *)applicationDocumentsDirectory
{
    return [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
}

// Review-12 B-L12: only corruption / incompatible-schema
// errors justify dropping the store.
- (BOOL) gpStoreErrorIsCorruption:(NSError*)error {
    if (error == nil) {
        return NO;
    }
    if ([error.domain isEqualToString:NSCocoaErrorDomain]) {
        // Incompatible version hash / schema, migration failure.
        return error.code == 134100 || error.code == 134140
            || error.code == 134110 || error.code == 134120
            || error.code == 134130;
    }
    if ([error.domain isEqualToString:@"NSSQLiteErrorDomain"]) {
        // SQLITE_CORRUPT (11), SQLITE_NOTADB (26). Not FULL (13),
        // IOERR (10), BUSY (5) or CANTOPEN (14).
        return error.code == 11 || error.code == 26;
    }
    NSError *underlying = error.userInfo[NSUnderlyingErrorKey];
    return underlying != nil && underlying != error
        && [self gpStoreErrorIsCorruption:underlying];
}

// Audit D-03: move a corrupt/incompatible store (plus
// its WAL/SHM/journal sidecars, so SQLite cannot
// resurrect or re-corrupt the fresh store) to a
// timestamped quarantine name in the same directory
// instead of deleting it. The quarantined copy is the
// only record of the user's hosts, pinned certs and
// settings; it stays available for recovery. Returns
// NO when the move fails — the caller must then leave
// the original in place rather than overwrite it.
- (BOOL) gpQuarantineDatabase
{
    NSURL *storeURL = [self getStoreURL];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyyMMddHHmmss";
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    NSString *stamp = [formatter stringFromDate:[NSDate date]];
    NSString *quarantineName = [NSString stringWithFormat:
        @"%@.quarantine-%@", DB_NAME, stamp];
    NSURL *directory = [storeURL URLByDeletingLastPathComponent];
    // Same-second repeat: find a free stamp suffix.
    NSUInteger counter = 2;
    while ([fm fileExistsAtPath:
               [[directory URLByAppendingPathComponent:quarantineName] path]]
           && counter <= 10) {
        quarantineName = [NSString stringWithFormat:
            @"%@.quarantine-%@-%lu", DB_NAME, stamp,
            (unsigned long)counter++];
    }
    BOOL movedAny = NO;
    for (NSString *suffix in @[@"", @"-wal", @"-shm", @"-journal"]) {
        NSURL *source = [NSURL fileURLWithPath:
            [[storeURL path] stringByAppendingString:suffix]];
        if (![fm fileExistsAtPath:[source path]]) {
            continue;
        }
        NSURL *destination = [directory URLByAppendingPathComponent:
            [quarantineName stringByAppendingString:suffix]];
        NSError *moveError = nil;
        if (![fm moveItemAtURL:source toURL:destination error:&moveError]) {
            Log(LOG_E, @"Database quarantine move failed for %@: %@",
                [source lastPathComponent], moveError);
            return NO;
        }
        movedAny = YES;
    }
    if (movedAny) {
        Log(LOG_E, @"Corrupt database quarantined as %@ — hosts/settings "
            @"were reset; the quarantined copy is kept for recovery",
            quarantineName);
        [[NSUserDefaults standardUserDefaults]
            setObject:quarantineName
               forKey:@"GPDatabaseQuarantinedName"];
        [[NSUserDefaults standardUserDefaults]
            setObject:[NSDate date]
               forKey:@"GPDatabaseQuarantinedAt"];
    }

#if TARGET_OS_TV
    // Quarantine the NSUserDefaults copy on tvOS too.
    NSData *stored = [[NSUserDefaults standardUserDefaults]
        dataForKey:DB_NAME];
    if (stored != nil) {
        [[NSUserDefaults standardUserDefaults]
            setObject:stored forKey:quarantineName];
        [[NSUserDefaults standardUserDefaults]
            removeObjectForKey:DB_NAME];
    }
#endif
    return YES;
}

// Keep the newest `keep` quarantine sets (grouped by
// stamp), delete older ones. Only called after a fresh
// store opened successfully.
- (void) gpPruneQuarantinedDatabasesKeeping:(NSUInteger)keep
{
    NSURL *directory = [[self getStoreURL]
        URLByDeletingLastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm
        contentsOfDirectoryAtPath:[directory path] error:nil] ?: @[];
    NSString *prefix = [DB_NAME stringByAppendingString:@".quarantine-"];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *byStamp =
        [NSMutableDictionary dictionary];
    for (NSString *name in names) {
        if (![name hasPrefix:prefix]) continue;
        NSString *rest = [name substringFromIndex:prefix.length];
        // Stamp is yyyyMMddHHmmss, optionally -<counter>,
        // then an optional sidecar suffix.
        NSString *stamp = rest.length >= 14
            ? [rest substringToIndex:14] : rest;
        NSMutableArray *group = byStamp[stamp]
            ?: [NSMutableArray array];
        [group addObject:name];
        byStamp[stamp] = group;
    }
    NSArray<NSString *> *stamps = [[byStamp allKeys]
        sortedArrayUsingSelector:@selector(compare:)];
    if (stamps.count <= keep) return;
    for (NSString *stamp in [stamps subarrayWithRange:
             NSMakeRange(0, stamps.count - keep)]) {
        for (NSString *name in byStamp[stamp]) {
            [fm removeItemAtURL:
                [directory URLByAppendingPathComponent:name]
                          error:nil];
        }
    }
}

- (void) preparePersistentStore
{
#if TARGET_OS_TV
    // On tvOS, we may need to inflate the DB from NSUserDefaults
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *cacheDirectory = [paths objectAtIndex:0];
    NSString *dbPath = [cacheDirectory stringByAppendingPathComponent:DB_NAME];
    
    // Always prefer the on disk version
    if (![[NSFileManager defaultManager] fileExistsAtPath:dbPath]) {
        // If that is unavailable, inflate it from NSUserDefaults
        NSData* data = [[NSUserDefaults standardUserDefaults] dataForKey:DB_NAME];
        if (data != nil) {
            Log(LOG_I, @"Inflating database from NSUserDefaults");
            [data writeToFile:dbPath atomically:YES];
        }
        else {
            Log(LOG_I, @"No database on disk or in NSUserDefaults");
        }
    }
    else {
        Log(LOG_I, @"Using cached database");
    }
#endif
}

- (NSURL*) getStoreURL {
#if TARGET_OS_TV
    // We use the cache folder to store our database on tvOS.
    // (tvOS has no persistent Application Support; the
    // NSUserDefaults copy in saveContext is the persistence
    // mechanism there — see SECURITY.md, audit-net V16.)
    return [[[[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask] lastObject] URLByAppendingPathComponent:DB_NAME];
#else
    // Audit-net V16: Application Support, not backed-up
    // Documents. Migrate an existing Documents store
    // (with WAL/SHM sidecars) on first use, then protect
    // and backup-exclude the new location.
    NSURL *support = [[[NSFileManager defaultManager]
        URLsForDirectory:NSApplicationSupportDirectory
               inDomains:NSUserDomainMask] lastObject];
    if (support == nil) {
        return [[self applicationDocumentsDirectory] URLByAppendingPathComponent:DB_NAME];
    }
    [[NSFileManager defaultManager] createDirectoryAtURL:support
        withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *storeURL = [support URLByAppendingPathComponent:DB_NAME];
    NSURL *legacyURL = [[self applicationDocumentsDirectory]
        URLByAppendingPathComponent:DB_NAME];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:storeURL.path]
        && [fm fileExistsAtPath:legacyURL.path]) {
        BOOL moved = [fm copyItemAtURL:legacyURL toURL:storeURL error:nil];
        if (moved) {
            for (NSString *suffix in @[@"-wal", @"-shm", @"-journal"]) {
                NSURL *legacySide = [NSURL fileURLWithPath:
                    [legacyURL.path stringByAppendingString:suffix]];
                NSURL *newSide = [NSURL fileURLWithPath:
                    [storeURL.path stringByAppendingString:suffix]];
                if ([fm fileExistsAtPath:legacySide.path]) {
                    [fm copyItemAtURL:legacySide toURL:newSide error:nil];
                }
            }
            [fm removeItemAtURL:legacyURL error:nil];
            for (NSString *suffix in @[@"-wal", @"-shm", @"-journal"]) {
                [fm removeItemAtPath:[legacyURL.path stringByAppendingString:suffix]
                               error:nil];
            }
        } else {
            return legacyURL; // migration failed: keep working store
        }
    }
    if ([fm fileExistsAtPath:storeURL.path]) {
        [storeURL setResourceValue:@YES
                            forKey:NSURLIsExcludedFromBackupKey error:nil];
        [fm setAttributes:@{NSFileProtectionKey:
            NSFileProtectionCompleteUntilFirstUserAuthentication}
             ofItemAtPath:storeURL.path error:nil];
    }
    return storeURL;
#endif
}

@end
