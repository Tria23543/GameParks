//
//  GPSessionController.m
//  GameParks
//
//  See the header for the contract. The method bodies for selection,
//  pairing, the app list and stream configuration are ports of
//  MainFrameViewController's, with UI calls replaced by notifications
//  and the two pairing blocks. Deviations from upstream are marked
//  "GP:" at the site.
//

#import "GPSessionController.h"

#import "CryptoManager.h"
#import "IdManager.h"
#import "DataManager.h"
#import "TemporarySettings.h"
#import "DiscoveryManager.h"
#import "HttpManager.h"
#import "HttpRequest.h"
#import "HttpResponse.h"
#import "ServerInfoResponse.h"
#import "AppListResponse.h"
#import "ConnectionHelper.h"
#import "AppAssetManager.h"
#import "PairManager.h"
#import "WakeOnLanManager.h"
#import "StreamConfiguration.h"
#import "StreamFrameViewController.h"
#import "ControllerSupport.h"
#import "Moonlight-Swift.h"

#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include <Limelight.h>
#include <unistd.h>
#include <arpa/inet.h> // Round-32 address canonicalisation

NSNotificationName const GPHostsChangedNotification = @"GPHostsChanged";
NSNotificationName const GPAppListChangedNotification = @"GPAppListChanged";
NSNotificationName const GPHostInfoErrorNotification = @"GPHostInfoError";
NSString * const GPHostInfoErrorMessageKey = @"message";

@interface GPSessionController () <DiscoveryCallback, PairCallback, AppAssetCallback>
/// GP v2.7 (C-22): selectedHost is readonly in the public header;
/// internally it stays readwrite, but every internal write goes
/// through the _selectedHost ivar or setSelectedHostInternal: so
/// the A-55 generation bump is never bypassed.
@property (nonatomic, readwrite, nullable) TemporaryHost *selectedHost;
- (void)armPairingWatchdogForGeneration:(NSUInteger)generation;
- (void)armPairingWatchdogForGeneration:(NSUInteger)generation delay:(NSTimeInterval)delay;
- (void)restartDiscoveryAfterStalePairingExitForGeneration:(NSUInteger)generation;
- (void)startPairing:(NSString *)PIN generation:(NSUInteger)generation;
- (void)pairSuccessful:(NSData *)serverCert generation:(NSUInteger)generation;
- (void)pairFailed:(NSString *)message generation:(NSUInteger)generation;
- (void)alreadyPairedWithGeneration:(NSUInteger)generation;
- (void)updateAllHosts:(NSArray *)hosts
     removalGeneration:(NSUInteger)removalGeneration;
- (void)gpPersistSelectedHost;
- (void)gpPersistFallbackSelection;
- (TemporaryHost *)hostWithUUID:(NSString *)uuid;
- (NSString *)hostKeyForHost:(TemporaryHost *)host;
- (NSArray<NSString *> *)gpAliasKeysForHost:(TemporaryHost *)host;
- (void)gpMigrateHostKeyAliasesForHost:(TemporaryHost *)host;
- (void)setSelectedHostInternal:(TemporaryHost *)host
               fallbackAware:(BOOL)fallbackAware;
- (void)activateHost:(TemporaryHost *)host
       userInitiated:(BOOL)userInitiated
        skipFastPath:(BOOL)skipFastPath
             mayPair:(BOOL)mayPair
   pairRetryAttempts:(NSUInteger)pairRetryAttempts
          forceProbe:(BOOL)forceProbe
          completion:(void (^)(void))completion;
- (void)fetchAppListForHost:(TemporaryHost *)host
                 completion:(void (^)(void))completion;
- (void)scanLocalNetworkForce:(BOOL)force
                   completion:(void (^)(void))completion;
- (void)gpFinishActivationForKey:(NSString *)key
                      completion:(void (^)(void))completion;
- (void)gpFinishFetchForKey:(NSString *)key
                 completion:(void (^)(void))completion;
- (void)gpDrainScanCompletions;
- (TemporaryApp *)gpAppForConfig:(StreamConfiguration *)config
                          onHost:(TemporaryHost *)host;
- (TemporaryHost *)knownHostForHost:(TemporaryHost *)host;
- (void)retrieveMissingAssetsForHost:(TemporaryHost *)host;
@end

// GP v2.5 (A-13): PairManager's callbacks carry no sender, so each
// pairing attempt gets its own callback proxy stamped with that
// attempt's generation. A stale operation's callbacks are dropped by
// the session before they can touch current pairing state.
@interface GPGenerationPairCallback : NSObject <PairCallback>
@property (nonatomic, weak) GPSessionController *session;
@property (nonatomic) NSUInteger generation;
@end

// GP v2.7 (C-25): prune entry point added to AppAssetManager this
// cycle. Declared here as a category so this file compiles against
// the manager's interface either way; the implementation lives in
// AppAssetManager.
@interface AppAssetManager (GPBoxArtSignaturePruning)
- (void)pruneBoxArtSignaturesKeepingUUIDs:(NSSet<NSString *> *)uuids;
@end

@implementation GPGenerationPairCallback
- (void)startPairing:(NSString *)PIN { [self.session startPairing:PIN generation:self.generation]; }
- (void)pairSuccessful:(NSData *)serverCert { [self.session pairSuccessful:serverCert generation:self.generation]; }
- (void)pairFailed:(NSString *)message { [self.session pairFailed:message generation:self.generation]; }
- (void)alreadyPaired { [self.session alreadyPairedWithGeneration:self.generation]; }
@end

@implementation GPSessionController {
    NSOperationQueue *_opQueue;
    DiscoveryManager *_discMan;
    NSData *_clientCert;
    NSString *_uniqueId;

    NSArray<TemporaryHost *> *_hosts;
    NSMutableDictionary<NSString *, NSString *> *_appListErrors;
    NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *_pingSamplesMs;
    // Round-31: sample timestamps parallel to _pingSamplesMs
    // (ping expiry), and the last moment each host was
    // proved online by a successful server-info/app-list
    // round trip (failure currency — a stale failure must
    // not mark a proved-online PC offline).
    NSMutableDictionary<NSString *, NSMutableArray<NSDate *> *> *_pingSampleDates;
    NSMutableDictionary<NSString *, NSDate *> *_lastOnlineProofAt;

    TemporaryHost *_pairingHost;
    BOOL _pairingInProgress;
    BOOL _pairingCancelled;

    GPSubnetScanner *_scanner;
    BOOL _scanInProgress;
    BOOL _gpDidInitialAutoScan; // audit-net V10
    NSDate *_lastScanStart;

    AppAssetManager *_assetManager;
    BOOL _assetRefreshScheduled;
    TemporaryHost *_assetRefreshHost;

    // GP v2.5 (A-11): in-flight coalescing, keyed by host UUID.
    // GP v2.7 (C-13): the value stored per key is the host
    // generation the operation started under, so an ending
    // operation removes the key ONLY if it is still its own —
    // a stale operation must not clear its successor's key after
    // a remove + re-add cycle re-registered the same key.
    NSMutableDictionary<NSString *, NSNumber *> *_activationInFlight;
    NSMutableDictionary<NSString *, NSNumber *> *_fetchInFlight;
    // Round-32: completions joined onto a coalesced
    // activation/fetch/scan, drained exactly once when
    // that operation's chain finishes (forced refresh).
    NSMutableDictionary<NSString *, NSMutableArray *> *_activationCompletions;
    NSMutableDictionary<NSString *, NSMutableArray *> *_fetchCompletions;
    NSMutableArray *_scanCompletions;
    // GP v2.5 (A-55/A-10): per-host generation, bumped when a host is
    // removed so stale waits/failures can recognise themselves.
    NSMutableDictionary<NSString *, NSNumber *> *_hostGenerations;

    // GP v2.5 (A-13/A-54): pairing generation + current operation.
    NSUInteger _pairingGeneration;
    PairManager *_currentPairManager;
    // Review-10 B-L5: the most recent attempt, kept after
    // cancel clears _currentPairManager. A new attempt depends
    // on it finishing, so a cancelled attempt's in-flight
    // /unpair (past its cancelled check) can never land after
    // — and tear down — a later successful pairing.
    PairManager *_previousPairManager;
    // GP v2.7 (C-15): the moment the current attempt's PIN window
    // closes — PIN delivery time + the pairing sheet's own 120 s
    // PIN timeout — or nil while no PIN has been delivered. The
    // session watchdog defers to this deadline (+ grace) instead
    // of firing first and making the sheet's Try again unreachable.
    NSDate *_pairingPINWindowEnd;
    // When the current attempt claimed pairing. A retry
    // operation does not start until its cancelled
    // predecessor finishes (B-L5 dependency), and that
    // predecessor can be parked in the /pair request for
    // its full 180 s timeout (+ 5 s HTTP deadline) — the
    // watchdog must not spend the retry's whole budget
    // waiting for a PIN that cannot be delivered yet.
    // Main-queue confined, like the rest of pairing state.
    NSDate *_pairingClaimDate;

    // GP v2.5 (A-60): scan generation, so a cancelled sweep's late
    // completion cannot clear a newer sweep's in-progress flag.
    NSUInteger _scanGeneration;

    BOOL _started;
    BOOL _streamActive;
    // v2.68: launch stand-down (Connecting shown, stream not
    // yet started). Set by noteLaunchBegan, cleared by
    // noteStreamStarted (the stream latch takes over),
    // noteLaunchEnded (cancel/failure/pairing sheet) and
    // noteStreamEnded. While either latch is on, app-list
    // fetches, missing-art retrieval, diagnostics and the
    // subnet sweep defer/no-op instead of competing with
    // the launch/stream for Wi-Fi; deferred hosts drain on
    // stream end / launch abandon / foregrounding.
    BOOL _launchActive;
    NSMutableDictionary<NSString *, TemporaryHost *> *_deferredFetchHosts;
    NSMutableDictionary<NSString *, TemporaryHost *> *_deferredAssetHosts;
    // Review-4 B-M1: discovery mutates the SAME host instances
    // the screens render, so updateAllHosts:' signature gate
    // (comparing those instances against themselves) can never
    // see a state flip. This poll keeps the previous signature
    // STRING and posts GPHostsChanged when the live signature
    // diverges from it.
    NSTimer *_gpHostsSignatureTimer;
    NSString *_gpLastHostsSignature;
    // Review-3 B4: bumped when a launch begins; a delayed
    // end-session quit scheduled under an older generation is
    // cancelled instead of quitting from under the new launch.
    NSUInteger _gpLaunchGeneration;
}

+ (instancetype)sharedController {
    static GPSessionController *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[GPSessionController alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _hosts = @[];
        _appListErrors = [NSMutableDictionary dictionary];
        _pingSamplesMs = [NSMutableDictionary dictionary];
        _pingSampleDates = [NSMutableDictionary dictionary];
        _lastOnlineProofAt = [NSMutableDictionary dictionary];
        _activationInFlight = [NSMutableDictionary dictionary];
        _fetchInFlight = [NSMutableDictionary dictionary];
        _activationCompletions = [NSMutableDictionary dictionary];
        _fetchCompletions = [NSMutableDictionary dictionary];
        _scanCompletions = [NSMutableArray array];
        _hostGenerations = [NSMutableDictionary dictionary];
        _deferredFetchHosts = [NSMutableDictionary dictionary]; // v2.68
        _deferredAssetHosts = [NSMutableDictionary dictionary]; // v2.68
    }
    return self;
}

- (DiscoveryManager *)discoveryManager {
    return _discMan;
}

- (BOOL)pairingInProgress {
    return _pairingInProgress;
}

- (NSUInteger)currentLaunchGeneration {
    return _gpLaunchGeneration; // Review-11 B-L10
}

#pragma mark - Setup (upstream: viewDidLoad)

- (void)start {
    if (_started) {
        return;
    }
    _started = YES;

    // Set up crypto — identical to upstream.
    [CryptoManager generateKeyPairUsingSSL];
    _uniqueId = [IdManager getUniqueId];
    _clientCert = [CryptoManager readCertFromFile];

    _opQueue = [[NSOperationQueue alloc] init];
    _opQueue.maxConcurrentOperationCount = 4; // Audit M17

    [self seedSettingsIfNeeded];
    [self migrateOscToAutoIfNeeded];

    // Upstream retrieveSavedHosts, including the activeAddress fixups.
    // GameParks: prefer the address the PC was added by over its
    // private LAN address, so a cloud/remote PC starts on its public
    // address instead of an unreachable private one (at home the two
    // are the same address).
    DataManager *dataMan = [[DataManager alloc] init];
    NSMutableArray<TemporaryHost *> *loaded = [NSMutableArray array];
    NSArray<TemporaryHost *> *storedHosts = [dataMan getHosts];
    if (storedHosts == nil) {
        // D-06: fetch failed — the stored PCs are unknown,
        // not absent. Discovery still runs; nothing is
        // seeded or deleted on this basis.
        Log(LOG_E, @"GameParks: could not load stored hosts");
    }
    for (TemporaryHost *host in storedHosts ?: @[]) {
        if (host.activeAddress == nil) {
            host.activeAddress = host.address;
        }
        if (host.activeAddress == nil) {
            host.activeAddress = host.localAddress;
        }
        if (host.activeAddress == nil) {
            host.activeAddress = host.externalAddress;
        }
        if (host.activeAddress == nil) {
            host.activeAddress = host.ipv6Address;
        }
        [loaded addObject:host];
    }
    _hosts = [self sortedHosts:loaded];
    [self gpPublishHostShortcuts]; // Review-14 B-F4

    _discMan = [[DiscoveryManager alloc] initWithHosts:_hosts andCallback:self];
    [_discMan startDiscovery];
    [self gpStartHostsSignaturePoll]; // Review-4 B-M1

    // GP: upstream's box-art fetcher, with this session as its
    // callback (upstream: MainFrameViewController's _appManager).
    _assetManager = [[AppAssetManager alloc] initWithCallback:self];

    _scanner = [[GPSubnetScanner alloc] init];
    // Audit-net V10: startup sweep is automatic, not
    // explicit — it honours the auto-scan setting/gate.
    [self scanLocalNetworkForce:NO];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appWillResignActive)
                                                 name:UIApplicationWillResignActiveNotification
                                               object:nil];

    // Round-30: restore the host selected last time (by UUID)
    // instead of forgetting it and falling back to the
    // alphabetically first PC. With no stored choice, the
    // first known PC is selected explicitly (the screens
    // rendered it anyway) so selection, activation and the
    // rendered host agree. Not user-initiated, so this never
    // starts pairing on its own.
    NSString *storedUUID = [[NSUserDefaults standardUserDefaults]
        stringForKey:@"GPSelectedHostUUIDV1"];
    TemporaryHost *restored = storedUUID.length > 0
        ? [self hostWithUUID:storedUUID] : nil;
    if (restored == nil) {
        // Round-32: a UUID-less selection persists by its
        // stable key (canonical MAC / name+address).
        NSString *storedKey = [[NSUserDefaults standardUserDefaults]
            stringForKey:@"GPSelectedHostKeyV1"];
        if (storedKey.length > 0) {
            for (TemporaryHost *host in _hosts) {
                if ([[self hostKeyForHost:host] isEqualToString:storedKey]
                    || [[self gpAliasKeysForHost:host]
                        containsObject:storedKey]) {
                    restored = host;
                    break;
                }
            }
        }
    }
    _selectedHost = restored ?: _hosts.firstObject;
    if (_selectedHost != nil) {
        // Round-31: a fallback selection (stored PC absent
        // at launch) must not persist over the stored
        // choice — the stored PC may simply be off/asleep
        // and reappear; only an explicit selection replaces
        // it.
        [self gpPersistFallbackSelection];
        [self activateHost:_selectedHost userInitiated:NO skipFastPath:NO];
    }
}

#pragma mark - GP v2.5 coalescing / generation helpers

/// Round-32: canonical MAC (12 lowercase hex digits) from
/// any spelling — colon, hyphen, Cisco dotted, contiguous,
/// any case — or nil for a fragment/junk/all-zero/
/// broadcast/multicast address. Mirrors gpCanonicalMAC in
/// GPComponents.swift.
- (NSString *)gpCanonicalMAC:(NSString *)mac {
    NSString *raw = [mac stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (raw.length == 0) {
        return nil;
    }
    NSString *digits = nil;
    NSCharacterSet *hex = [NSCharacterSet
        characterSetWithCharactersInString:@"0123456789abcdefABCDEF"];
    BOOL (^allHex)(NSString *) = ^BOOL(NSString *value) {
        return value.length > 0
            && [value rangeOfCharacterFromSet:[hex invertedSet]].location
                == NSNotFound;
    };
    if ([raw containsString:@":"] || [raw containsString:@"-"]) {
        NSString *separator = [raw containsString:@":"] ? @":" : @"-";
        NSArray<NSString *> *groups =
            [raw componentsSeparatedByString:separator];
        if (groups.count != 6) {
            return nil;
        }
        for (NSString *group in groups) {
            if (group.length != 2 || !allHex(group)) {
                return nil;
            }
        }
        digits = [[groups componentsJoinedByString:@""] lowercaseString];
    } else if ([raw containsString:@"."]) {
        NSArray<NSString *> *groups =
            [raw componentsSeparatedByString:@"."];
        if (groups.count != 3) {
            return nil;
        }
        for (NSString *group in groups) {
            if (group.length != 4 || !allHex(group)) {
                return nil;
            }
        }
        digits = [[groups componentsJoinedByString:@""] lowercaseString];
    } else {
        if (raw.length != 12 || !allHex(raw)) {
            return nil;
        }
        digits = [raw lowercaseString];
    }
    if ([digits isEqualToString:@"000000000000"]
        || [digits isEqualToString:@"ffffffffffff"]) {
        return nil;
    }
    unsigned int firstByte = 0;
    [[NSScanner scannerWithString:[digits substringToIndex:2]]
        scanHexInt:&firstByte];
    if (firstByte & 1) {
        return nil; // multicast: no single PC's identity
    }
    return digits;
}

/// Round-32: canonical address for identity comparison —
/// port/brackets stripped, hostname lowercased with the
/// trailing root dot removed, IPv4 octets normalised,
/// IPv6 rendered via inet_ntop. Nil for junk. Mirrors
/// gpCanonicalAddress in GPComponents.swift.
- (NSString *)gpCanonicalAddress:(NSString *)address {
    NSString *raw = [address stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (raw.length == 0) {
        return nil;
    }
    if ([raw hasPrefix:@"["]) {
        NSRange closing = [raw rangeOfString:@"]"];
        if (closing.location == NSNotFound) {
            return nil;
        }
        NSString *rest = [raw substringFromIndex:closing.location + 1];
        if (rest.length > 0) {
            if (![rest hasPrefix:@":"]) {
                return nil;
            }
            NSString *port = [rest substringFromIndex:1];
            if (port.length == 0
                || [port rangeOfCharacterFromSet:
                        [[NSCharacterSet decimalDigitCharacterSet]
                            invertedSet]].location != NSNotFound) {
                return nil;
            }
        }
        raw = [raw substringWithRange:
            NSMakeRange(1, closing.location - 1)];
    } else if ([[raw componentsSeparatedByString:@":"]
                   count] == 2) {
        NSRange colon = [raw rangeOfString:@":"
                                   options:NSBackwardsSearch];
        NSString *port = [raw substringFromIndex:colon.location + 1];
        if (port.length == 0
            || [port rangeOfCharacterFromSet:
                    [[NSCharacterSet decimalDigitCharacterSet]
                        invertedSet]].location != NSNotFound) {
            return nil;
        }
        raw = [raw substringToIndex:colon.location];
    }
    if ([raw hasSuffix:@"."]) {
        raw = [raw substringToIndex:raw.length - 1];
    }
    if (raw.length == 0
        || [raw rangeOfCharacterFromSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]].location
            != NSNotFound
        || [raw rangeOfCharacterFromSet:
                [NSCharacterSet characterSetWithCharactersInString:
                    @"/?#@\\"]].location != NSNotFound) {
        return nil;
    }
    NSString *lowered = [raw lowercaseString];
    if ([lowered containsString:@":"]) {
        NSString *literal = lowered;
        NSString *zone = nil;
        NSRange percent = [literal rangeOfString:@"%"];
        if (percent.location != NSNotFound) {
            zone = [literal substringFromIndex:percent.location + 1];
            literal = [literal substringToIndex:percent.location];
            if (zone.length == 0) {
                return nil;
            }
        }
        struct in6_addr addr;
        if (inet_pton(AF_INET6, [literal UTF8String], &addr) != 1) {
            return nil;
        }
        char buffer[INET6_ADDRSTRLEN];
        if (inet_ntop(AF_INET6, &addr, buffer, sizeof(buffer)) == NULL) {
            return nil;
        }
        NSString *canonical = [NSString stringWithUTF8String:buffer];
        return zone != nil
            ? [NSString stringWithFormat:@"%@%%%@", canonical, zone]
            : canonical;
    }
    NSArray<NSString *> *parts =
        [lowered componentsSeparatedByString:@"."];
    BOOL allNumeric = YES;
    for (NSString *part in parts) {
        if (part.length == 0
            || [part rangeOfCharacterFromSet:
                    [[NSCharacterSet decimalDigitCharacterSet]
                        invertedSet]].location != NSNotFound) {
            allNumeric = NO;
            break;
        }
    }
    if (allNumeric) {
        if (parts.count != 4) {
            return nil;
        }
        NSMutableArray<NSString *> *octets = [NSMutableArray array];
        for (NSString *part in parts) {
            if (part.length > 3) {
                return nil;
            }
            NSInteger value = [part integerValue];
            if (value < 0 || value > 255) {
                return nil;
            }
            [octets addObject:[NSString stringWithFormat:@"%ld",
                                (long)value]];
        }
        return [octets componentsJoinedByString:@"."];
    }
    if (lowered.length > 253) {
        return nil;
    }
    for (NSString *label in parts) {
        if (label.length == 0 || label.length > 63
            || [label hasPrefix:@"-"] || [label hasSuffix:@"-"]) {
            return nil;
        }
    }
    return lowered;
}

- (NSString *)gpCanonicalHostName:(NSString *)name {
    NSArray<NSString *> *words = [[name lowercaseString]
        componentsSeparatedByCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    for (NSString *word in words) {
        if (word.length > 0) {
            [kept addObject:word];
        }
    }
    return [kept componentsJoinedByString:@" "];
}

/// Round-32: the UUID-less identity keys this host may
/// already have state stored under (canonical MAC key and
/// name+address key), for alias migration when it gains a
/// UUID or a field is re-spelled.
- (NSArray<NSString *> *)gpAliasKeysForHost:(TemporaryHost *)host {
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSString *mac = [self gpCanonicalMAC:host.mac];
    if (mac != nil) {
        [keys addObject:[@"mac:" stringByAppendingString:mac]];
    }
    // Stability order, activeAddress last (it is
    // route-derived and flips); an alias per address field
    // so a route flip migrates instead of orphaning.
    NSString *name = [self gpCanonicalHostName:host.name];
    BOOL addedAddressKey = NO;
    for (NSString *candidate in @[host.address ?: @"",
                                  host.localAddress ?: @"",
                                  host.externalAddress ?: @"",
                                  host.ipv6Address ?: @"",
                                  host.activeAddress ?: @""]) {
        NSString *address = [self gpCanonicalAddress:candidate];
        if (address == nil) {
            continue;
        }
        NSString *key = [NSString stringWithFormat:@"nouuid:%@|%@",
                         name, address];
        if (![keys containsObject:key]) {
            [keys addObject:key];
        }
        addedAddressKey = YES;
    }
    if (!addedAddressKey && name.length > 0) {
        [keys addObject:[NSString stringWithFormat:@"nouuid:%@|",
                          name]];
    }
    return keys;
}

- (NSString *)hostKeyForHost:(TemporaryHost *)host {
    // Review-12 B-L3: an empty UUID is as unmatchable as nil.
    // Round-32: a UUID-less host keys by its stable
    // identity (canonical MAC, else canonical
    // name+address), not its pointer — a replacement
    // instance of the same PC keeps its generation,
    // in-flight state, online proof, ping and app-list
    // error instead of orphaning them. The pointer is
    // only for a host with no identity at all.
    if (host.uuid.length > 0) {
        return host.uuid;
    }
    NSArray<NSString *> *aliases = [self gpAliasKeysForHost:host];
    if (aliases.count > 0) {
        return aliases.firstObject;
    }
    return [NSString stringWithFormat:@"%p", host];
}

/// Round-32: move any state stored under this host's
/// alias keys (UUID-less forms, re-spellings) onto its
/// current key — the migration that lets a host gain a
/// UUID without losing generation/in-flight/proof/ping/
/// error state. Call on the main queue at operation
/// entry points; the dictionaries are individually
/// synchronised where they already were.
- (void)gpMigrateHostKeyAliasesForHost:(TemporaryHost *)host {
    if (host == nil) {
        return;
    }
    NSString *current = [self hostKeyForHost:host];
    for (NSString *alias in [self gpAliasKeysForHost:host]) {
        if ([alias isEqualToString:current]) {
            continue;
        }
        @synchronized (_hostGenerations) {
            NSNumber *old = _hostGenerations[alias];
            if (old != nil) {
                NSUInteger merged = MAX(old.unsignedIntegerValue,
                    [_hostGenerations[current] unsignedIntegerValue]);
                _hostGenerations[current] = @(merged);
                [_hostGenerations removeObjectForKey:alias];
            }
        }
        @synchronized (_activationInFlight) {
            if (_activationInFlight[current] == nil
                && _activationInFlight[alias] != nil) {
                _activationInFlight[current] = _activationInFlight[alias];
            }
            [_activationInFlight removeObjectForKey:alias];
        }
        @synchronized (_fetchInFlight) {
            if (_fetchInFlight[current] == nil
                && _fetchInFlight[alias] != nil) {
                _fetchInFlight[current] = _fetchInFlight[alias];
            }
            [_fetchInFlight removeObjectForKey:alias];
        }
        @synchronized (_activationCompletions) {
            NSMutableArray *old = _activationCompletions[alias];
            if (old.count > 0) {
                NSMutableArray *merged =
                    _activationCompletions[current]
                        ?: [NSMutableArray array];
                [merged addObjectsFromArray:old];
                _activationCompletions[current] = merged;
            }
            [_activationCompletions removeObjectForKey:alias];
        }
        @synchronized (_fetchCompletions) {
            NSMutableArray *old = _fetchCompletions[alias];
            if (old.count > 0) {
                NSMutableArray *merged =
                    _fetchCompletions[current] ?: [NSMutableArray array];
                [merged addObjectsFromArray:old];
                _fetchCompletions[current] = merged;
            }
            [_fetchCompletions removeObjectForKey:alias];
        }
        if (_appListErrors[current] == nil
            && _appListErrors[alias] != nil) {
            _appListErrors[current] = _appListErrors[alias];
        }
        [_appListErrors removeObjectForKey:alias];
        if (_pingSamplesMs[current] == nil
            && _pingSamplesMs[alias] != nil) {
            _pingSamplesMs[current] = _pingSamplesMs[alias];
            _pingSampleDates[current] = _pingSampleDates[alias];
        }
        [_pingSamplesMs removeObjectForKey:alias];
        [_pingSampleDates removeObjectForKey:alias];
        @synchronized (_lastOnlineProofAt) {
            NSDate *old = _lastOnlineProofAt[alias];
            NSDate *kept = _lastOnlineProofAt[current];
            if (old != nil
                && (kept == nil
                    || [old compare:kept] == NSOrderedDescending)) {
                _lastOnlineProofAt[current] = old;
            }
            [_lastOnlineProofAt removeObjectForKey:alias];
        }
    }
}

/// Round-32: drain joined completions exactly once, on
/// the main queue.
- (void)gpFinishActivationForKey:(NSString *)key
                      completion:(void (^)(void))completion {
    NSMutableArray *pending = nil;
    @synchronized (_activationCompletions) {
        pending = _activationCompletions[key];
        [_activationCompletions removeObjectForKey:key];
    }
    if (completion == nil && pending.count == 0) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        for (void (^block)(void) in pending) {
            block();
        }
        if (completion != nil) {
            completion();
        }
    });
}

- (void)gpFinishFetchForKey:(NSString *)key
                 completion:(void (^)(void))completion {
    NSMutableArray *pending = nil;
    @synchronized (_fetchCompletions) {
        pending = _fetchCompletions[key];
        [_fetchCompletions removeObjectForKey:key];
    }
    if (completion == nil && pending.count == 0) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        for (void (^block)(void) in pending) {
            block();
        }
        if (completion != nil) {
            completion();
        }
    });
}

- (NSUInteger)generationForHostKey:(NSString *)key {
    @synchronized (_hostGenerations) {
        return [_hostGenerations[key] unsignedIntegerValue];
    }
}

- (NSUInteger)bumpGenerationForHostKey:(NSString *)key {
    @synchronized (_hostGenerations) {
        NSUInteger generation = [_hostGenerations[key] unsignedIntegerValue] + 1;
        _hostGenerations[key] = @(generation);
        return generation;
    }
}

/// Review-26: the session's own instance for a host, or nil
/// when it is not a known host at all (removed, or never
/// added). Identity first, then UUID — a divergent instance
/// of a known UUID resolves to the session instance, the
/// one discovery and the screens actually track.
- (TemporaryHost *)knownHostForHost:(TemporaryHost *)host {
    if (host == nil) {
        return nil;
    }
    if ([_hosts indexOfObjectIdenticalTo:host] != NSNotFound) {
        return host;
    }
    TemporaryHost *byUUID = [self hostWithUUID:host.uuid];
    if (byUUID != nil) {
        return byUUID;
    }
    // Round-32: a UUID-less divergent instance resolves by
    // its stable identity key, but only when exactly one
    // known host carries it — never a first-in-list guess
    // between duplicates.
    NSString *key = [self hostKeyForHost:host];
    if ([key hasPrefix:@"mac:"] || [key hasPrefix:@"nouuid:"]) {
        TemporaryHost *match = nil;
        for (TemporaryHost *candidate in _hosts) {
            if ([[self hostKeyForHost:candidate] isEqualToString:key]
                || [[self gpAliasKeysForHost:candidate]
                    containsObject:key]) {
                if (match != nil && match != candidate) {
                    return nil;
                }
                match = candidate;
            }
        }
        return match;
    }
    return nil;
}

/// GP v2.7 (C-13): end-of-operation key removal is generation-
/// aware in both coalescing paths. The key is removed only when
/// the generation stored with it still matches the ending
/// operation's generation; after a remove + re-add, the key
/// belongs to the successor operation (stored under the newer
/// generation) and a stale operation ending must leave it alone.
- (void)endActivationForKey:(NSString *)key generation:(NSUInteger)generation {
    @synchronized (_activationInFlight) {
        if ([_activationInFlight[key] unsignedIntegerValue] == generation) {
            [_activationInFlight removeObjectForKey:key];
        }
    }
}

- (void)endFetchForKey:(NSString *)key generation:(NSUInteger)generation {
    @synchronized (_fetchInFlight) {
        if ([_fetchInFlight[key] unsignedIntegerValue] == generation) {
            [_fetchInFlight removeObjectForKey:key];
        }
    }
}

/// GP v2.5 (A-55) / v2.6 (B-05, B-34): a result — success OR
/// failure — may only be applied when nothing has superseded the
/// operation that produced it: the operation's generation is still
/// current (the host was not removed, and the selection has not
/// moved to another host, since it started — see
/// setSelectedHostInternal:) and the passed instance IS the
/// session's instance for that UUID (identity, not mere existence:
/// a divergent instance's results are dropped, per B-34).
/// Concurrent same-host operations are already coalesced (A-11),
/// so a late result cannot race a concurrent one for the same host
/// through these paths.
- (BOOL)resultIsCurrentForHost:(TemporaryHost *)host generation:(NSUInteger)generation key:(NSString *)key {
    if ([self generationForHostKey:key] != generation) {
        return NO;
    }
    return [self hostWithUUID:host.uuid] == host || host == _selectedHost;
}

/// Round-30: persist the selection by UUID so a relaunch
/// returns to the same PC. Clearing the selection clears
/// the stored choice.
/// Round-31: selecting a UUID-less host clears it too —
/// it cannot be restored, and leaving the previous PC's
/// UUID stored resurrected that PC as the selection on
/// the next launch instead of the one actually chosen.
- (void)gpPersistSelectedHost {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (_selectedHost.uuid.length > 0) {
        [defaults setObject:_selectedHost.uuid forKey:@"GPSelectedHostUUIDV1"];
        [defaults removeObjectForKey:@"GPSelectedHostKeyV1"];
    } else if (_selectedHost != nil) {
        // Round-32: a UUID-less selection persists by its
        // stable key instead of clearing the stored choice
        // (which resurrected the previously selected PC).
        [defaults removeObjectForKey:@"GPSelectedHostUUIDV1"];
        NSString *key = [self hostKeyForHost:_selectedHost];
        if ([key hasPrefix:@"mac:"] || [key hasPrefix:@"nouuid:"]) {
            [defaults setObject:key forKey:@"GPSelectedHostKeyV1"];
        } else {
            [defaults removeObjectForKey:@"GPSelectedHostKeyV1"];
        }
    } else {
        [defaults removeObjectForKey:@"GPSelectedHostUUIDV1"];
        [defaults removeObjectForKey:@"GPSelectedHostKeyV1"];
    }
}

/// Round-31: persist a FALLBACK selection (launch restore
/// miss, first scanned host, rescan with no selection)
/// only when it does not overwrite a stored choice whose
/// PC is currently absent. An explicit selection always
/// persists via gpPersistSelectedHost.
/// Round-32: activation and removal-replacement are
/// fallback selections too (see setSelectedHostInternal:
/// fallbackAware:) — they used to persist through the
/// explicit path and defeat this preservation.
- (void)gpPersistFallbackSelection {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *storedUUID = [defaults stringForKey:@"GPSelectedHostUUIDV1"];
    if (storedUUID.length > 0
        && ![storedUUID isEqualToString:_selectedHost.uuid]
        && [self hostWithUUID:storedUUID] == nil) {
        return; // keep the absent PC's stored choice
    }
    NSString *storedKey = [defaults stringForKey:@"GPSelectedHostKeyV1"];
    if (storedKey.length > 0 && _selectedHost != nil
        && ![[self hostKeyForHost:_selectedHost] isEqualToString:storedKey]
        && ![[self gpAliasKeysForHost:_selectedHost]
            containsObject:storedKey]) {
        BOOL present = NO;
        for (TemporaryHost *host in _hosts) {
            if ([[self hostKeyForHost:host] isEqualToString:storedKey]
                || [[self gpAliasKeysForHost:host]
                    containsObject:storedKey]) {
                present = YES;
                break;
            }
        }
        if (!present) {
            return; // keep the absent PC's stored choice
        }
    }
    [self gpPersistSelectedHost];
}

/// Round-31: online-proof bookkeeping for failure
/// currency (see _lastOnlineProofAt).
- (void)gpMarkOnlineProofForHost:(TemporaryHost *)host {
    if (host == nil) {
        return;
    }
    @synchronized (_lastOnlineProofAt) {
        _lastOnlineProofAt[[self hostKeyForHost:host]] = [NSDate date];
    }
}

- (NSDate *)gpLastOnlineProofForHost:(TemporaryHost *)host {
    if (host == nil) {
        return nil;
    }
    @synchronized (_lastOnlineProofAt) {
        return _lastOnlineProofAt[[self hostKeyForHost:host]];
    }
}

/// GP v2.6 (A-55 completion): moving the selection to a DIFFERENT
/// host bumps the previous host's generation, so any activation or
/// fetch still in flight for it recognises itself as superseded and
/// drops its result instead of applying it to a host the user has
/// left. Re-selecting the same host (including a divergent instance
/// of the same UUID — the key is the UUID) bumps nothing.
- (void)setSelectedHostInternal:(TemporaryHost *)host {
    [self setSelectedHostInternal:host fallbackAware:NO];
}

/// Round-32: fallbackAware selections (activation of a
/// fallback host, removal replacement) must not persist
/// over a stored choice whose PC is absent; explicit
/// selections (selectHost:, add-by-address) always do.
- (void)setSelectedHostInternal:(TemporaryHost *)host
               fallbackAware:(BOOL)fallbackAware {
    TemporaryHost *previous = _selectedHost;
    _selectedHost = host;
    if (fallbackAware) {
        [self gpPersistFallbackSelection];
    } else {
        [self gpPersistSelectedHost];
    }
    // Audit R-03/D-02: THE host-profile switch point.
    // Every route that changes the effective host goes
    // through here — explicit selection (selectHost:,
    // add-by-address, shortcut, pairing/host/game pages),
    // fallback activation, launch restore (activateHost:
    // re-affirms the restored host), removal replacement
    // — so the active profile always follows the
    // selection and globals are never snapshotted into
    // the wrong PC's profile. Re-affirming the same host
    // reconciles a diverged active profile and is
    // otherwise a no-op in GPHostProfiles. A nil host
    // (rollback/removal with no replacement) leaves the
    // profile with the host the globals belong to;
    // removal snapshots+clears it explicitly.
    if (host != nil) {
        [GPGroupCBridge switchHostProfileWithHost:host
                                         previous:previous];
    }
    if (previous == nil || previous == host) {
        return;
    }
    NSString *previousKey = [self hostKeyForHost:previous];
    NSString *newKey = host != nil ? [self hostKeyForHost:host] : nil;
    if (![previousKey isEqualToString:newKey]) {
        [self bumpGenerationForHostKey:previousKey];
    }
}

/// v2.68: the central launch/stream network gate. YES while
/// Connecting is up or a stream is live — background work
/// (app-list fetch, box-art retrieval, diagnostics, subnet
/// sweep) must not compete with either for Wi-Fi. Main-queue
/// confined like the latches it reads; the diagnostics loop
/// reads it from its probe queue, where a stale read only
/// delays the abort by one attempt.
- (BOOL)gpNetworkStandDownActive {
    return _streamActive || _launchActive;
}

/// v2.68: remember a host whose app-list fetch was deferred
/// by the gate, keyed by stable host key so repeats coalesce.
- (void)gpDeferFetchForHost:(TemporaryHost *)host {
    if (host != nil) {
        _deferredFetchHosts[[self hostKeyForHost:host]] = host;
    }
}

/// v2.68: as above for a missing-art retrieval that needs no
/// fresh app list (foreground sweep, stale-write re-queue).
- (void)gpDeferAssetRefreshForHost:(TemporaryHost *)host {
    if (host != nil) {
        _deferredAssetHosts[[self hostKeyForHost:host]] = host;
    }
}

/// v2.68: run everything the gate deferred. Only when the
/// stand-down is fully over, no pairing owns the network,
/// and the app is active — otherwise the hosts stay
/// remembered for the next drain point (stream end, launch
/// abandon, foregrounding, pairing exit). A deferred fetch
/// covers its host's asset refresh too (both its cached and
/// fresh paths retrieve), so asset-only hosts are the rest.
/// Hosts removed while deferred are dropped, never revived.
- (void)gpDrainDeferredRefreshes {
    if ([self gpNetworkStandDownActive] || _pairingInProgress
        || [UIApplication sharedApplication].applicationState
            != UIApplicationStateActive) {
        return;
    }
    if (_deferredFetchHosts.count == 0
        && _deferredAssetHosts.count == 0) {
        return;
    }
    NSDictionary<NSString *, TemporaryHost *> *fetchHosts =
        [_deferredFetchHosts copy];
    NSDictionary<NSString *, TemporaryHost *> *assetHosts =
        [_deferredAssetHosts copy];
    [_deferredFetchHosts removeAllObjects];
    [_deferredAssetHosts removeAllObjects];
    for (NSString *key in fetchHosts) {
        TemporaryHost *known = [self knownHostForHost:fetchHosts[key]];
        if (known != nil) {
            [self fetchAppListForHost:known];
        }
    }
    for (NSString *key in assetHosts) {
        if (fetchHosts[key] != nil) {
            continue; // the fetch above retrieves its art too
        }
        TemporaryHost *known = [self knownHostForHost:assetHosts[key]];
        if (known != nil) {
            [self retrieveMissingAssetsForHost:known];
        }
    }
}

/// GP v2.5 (A-63): fetch box art for any app of this host that lacks
/// a file, stopping any queued retrieval first (A-56).
- (void)retrieveMissingAssetsForHost:(TemporaryHost *)host {
    if (host == nil || _assetManager == nil) {
        return;
    }
    // v2.68: deferred while launching/streaming (the asset
    // manager's own suspension is the backstop for callers
    // that reach it directly).
    if ([self gpNetworkStandDownActive]) {
        [self gpDeferAssetRefreshForHost:host];
        return;
    }
    for (TemporaryApp *app in host.appList) {
        // GP v2.6 (B-21): resolve the path from the explicit host this
        // method was given, not from app.host — the retriever writes
        // via the explicit host, so the missing check must look in
        // the same directory it writes to.
        if (![[NSFileManager defaultManager] fileExistsAtPath:[AppAssetManager boxArtPathForApp:app host:host]]) {
            // GP v2.7 (C-02): scoped stop — other hosts' in-flight
            // batches on the shared queue are left untouched.
            [_assetManager stopRetrievingForHost:host];
            [_assetManager retrieveAssetsFromHost:host];
            return;
        }
    }
}

/// GP v2.5 (A-60): cancelling a sweep clears the session's
/// in-progress flag synchronously; the scanner's group completion
/// may land seconds later and must not gate the next foreground scan.
- (void)cancelScanSynchronously {
    _scanGeneration += 1;
    [_scanner cancel];
    _scanInProgress = NO;
    _lastScanStart = nil;
    // Round-32: a cancelled sweep still completes any
    // refresh waiting on it — the spinner must not hang.
    [self gpDrainScanCompletions];
}

/// Round-32: invoke joined scan completions exactly once.
- (void)gpDrainScanCompletions {
    NSMutableArray *pending = nil;
    @synchronized (_scanCompletions) {
        pending = [_scanCompletions mutableCopy];
        [_scanCompletions removeAllObjects];
    }
    if (pending.count == 0) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        for (void (^block)(void) in pending) {
            block();
        }
    });
}

/// Writes Glenda's settled defaults (1080p, 60 fps, 20 Mb/s, codec
/// Auto, stats overlay on, Optimize game settings on) only when
/// the database still holds the engine's factory defaults and no earlier GameParks version has
/// seeded it — her saved settings are never overwritten.
- (void)seedSettingsIfNeeded {
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"GPSeededSettingsV1"]) {
        return;
    }
    DataManager *dataMan = [[DataManager alloc] init];
    TemporarySettings *current = [dataMan getSettings];
    // GP v2.6 (B-27/A-19 principle): with no record there is nothing
    // to inspect — leave the flag unwritten so a later launch, once
    // a record exists, still makes the fresh-install decision.
    if (current == nil) {
        return;
    }
    // Every field the seed overwrites must still hold its
    // Core Data factory value (Moonlight v1.10 model), not
    // just bitrate/size: a profile that kept 720p/10 Mb/s
    // but deliberately changed e.g. frame rate, codec, OSC,
    // HDR or the stats overlay was silently reset wholesale.
    // preferredCodec is the one ambiguous field: the model
    // default is "YES" (the renamed useHevc2 boolean, read
    // back as 1), while 0 is Auto, the value an untouched
    // migrated profile can also hold — both are factory
    // states; a deliberate HEVC/AV1 choice (2/3) blocks.
    // Fields the seed does not write (uniqueId,
    // deviceGyroMode) are not part of the decision.
    BOOL factoryDefaults = [current.bitrate intValue] == 10000
        && [current.framerate intValue] == 60
        && [current.width intValue] == 1280
        && [current.height intValue] == 720
        && [current.audioConfig intValue] == 2
        && [current.onscreenControls intValue] == 1
        && current.optimizeGames
        && current.multiController
        && !current.swapABXYButtons
        && !current.playAudioOnPC
        && (current.preferredCodec == CODEC_PREF_AUTO
            || current.preferredCodec == CODEC_PREF_H264)
        && !current.useFramePacing
        && !current.enableHdr
        && !current.btMouseSupport
        && !current.absoluteTouchMode
        && !current.statsOverlay;
    if (!factoryDefaults) {
        // GP v2.6 (B-27): the record was inspected and is NOT the
        // engine's factory defaults — a deliberate choice. Write
        // the done-flag here too, so a host-less profile that later
        // lands exactly on factory values is not silently
        // re-seeded on the next launch.
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"GPSeededSettingsV1"];
        return;
    }
    // GP v2.5 (A-61): factory-valued settings in a profile that
    // already has saved hosts are a pre-GameParks user's deliberate
    // choice, not a fresh install — leave them, and never revisit.
    NSArray *storedHosts = [dataMan getHosts];
    if (storedHosts == nil) {
        // D-06: unknown is not "no hosts" — leave the
        // flag unwritten and decide on a later launch
        // instead of seeding over a deliberate profile.
        return;
    }
    if (storedHosts.count > 0) {
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"GPSeededSettingsV1"];
        return;
    }
    BOOL seeded = [dataMan saveSettingsWithBitrate:20000
                           framerate:60
                              height:1080
                               width:1920
                         audioConfig:2
                    onscreenControls:1 // OnScreenControlsLevelAuto — show only with no controller connected
                       optimizeGames:YES
                     multiController:YES
                     swapABXYButtons:NO
                           audioOnPC:NO
                      preferredCodec:0 // CODEC_PREF_AUTO — never forced
                      useFramePacing:NO
                           enableHdr:NO
                      btMouseSupport:NO
                   absoluteTouchMode:NO
                        statsOverlay:YES];
    // Review-16 L1: flags only on a confirmed save. A
    // failed save used to mark seeding done anyway, so the
    // fresh-install defaults (Optimize ON included) were
    // never retried on a later launch.
    if (!seeded) {
        return;
    }
    // GP v2.5 (A-38): GameParks itself wrote the OSC value above;
    // record that provenance for the OSC migration.
    // Audit D-23: both flags in one defaults batch, so
    // a crash cannot leave one without the other.
    [[NSUserDefaults standardUserDefaults]
        setValuesForKeysWithDictionary:@{
            @"GPGameParksWroteOscV25": @YES,
            @"GPSeededSettingsV1": @YES,
        }];
}

/// One-time migration (v2.1): GameParks v1–v2.0 seeded the on-screen
/// controls level as 2, believing it meant "on". In the engine's enum
/// 2 is OnScreenControlsLevelSimple — a fixed set of touch buttons
/// that is always visible, controller or not. The intended behaviour
/// is Auto (1): full touch controls only while no physical controller
/// is connected, hidden (or reduced to the buttons the controller
/// lacks) when one is. A stored 2 is ambiguous, though: it may be a
/// GameParks seed, OR a deliberate Simple choice made in upstream's
/// own settings screen (GP v2.5, A-38 — an earlier version of this
/// comment asserted the first was the only possibility; that premise
/// was wrong). So the rewrite below fires only when the
/// GPGameParksWroteOscV25 provenance marker proves GameParks itself
/// wrote the value; an unmarked 2 is left untouched — the safe
/// direction. 0 (user turned controls off) and any other value are
/// likewise left untouched, and every other setting is preserved.
- (void)migrateOscToAutoIfNeeded {
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"GPMigratedOscAutoV21"]) {
        return;
    }
    // GP v2.5 (A-19): the done-flag is written only AFTER the record
    // has been inspected and any rewrite saved (below, and in the
    // early exits once inspection has happened).
    DataManager *dataMan = [[DataManager alloc] init];
    TemporarySettings *current = [dataMan getSettings];
    // GP v2.6 (A-19): no record — nothing has been inspected, so
    // the done-flag must NOT be written; a later launch with a
    // record present still owes the migration decision.
    if (current == nil) {
        return;
    }
    if ([current.onscreenControls intValue] != 2) {
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"GPMigratedOscAutoV21"];
        return;
    }
    // GP v2.5 (A-38): a stored 2 can also be a deliberate Simple
    // choice made in upstream's settings screen. Migrate only when a
    // GameParks-provenance marker proves GameParks wrote the value.
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"GPGameParksWroteOscV25"]) {
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"GPMigratedOscAutoV21"];
        return;
    }
    BOOL migrated = [dataMan saveSettingsWithBitrate:[current.bitrate intValue]
                           framerate:[current.framerate intValue]
                              height:[current.height intValue]
                               width:[current.width intValue]
                         audioConfig:[current.audioConfig intValue]
                    onscreenControls:1 // OnScreenControlsLevelAuto
                       optimizeGames:current.optimizeGames
                     multiController:current.multiController
                     swapABXYButtons:current.swapABXYButtons
                           audioOnPC:current.playAudioOnPC
                      preferredCodec:(uint32_t)current.preferredCodec
                      useFramePacing:current.useFramePacing
                           enableHdr:current.enableHdr
                      btMouseSupport:current.btMouseSupport
                   absoluteTouchMode:current.absoluteTouchMode
                        statsOverlay:current.statsOverlay];
    // Review-16 L1: done-flags only on a confirmed save —
    // a failed migration save retries next launch instead
    // of being marked done with the old value still stored.
    if (!migrated) {
        return;
    }
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"GPGameParksWroteOscV25"];
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"GPMigratedOscAutoV21"];
}

#pragma mark - App lifecycle (upstream: beginForegroundRefresh / handleEnterBackground)

- (void)appDidBecomeActive {
    // Review-4 B-M1: the signature poll resumes first — it
    // skips pairing/streaming itself, so it is safe even when
    // the guards below return early.
    [self gpStartHostsSignaturePoll];
    // Review-3 B2: discovery/scan/activation must not restart
    // under a pairing attempt (polling breaks pairing; its own
    // exits restart discovery).
    if (_pairingInProgress) {
        return;
    }
    if (_streamActive) {
        // Upstream's observers are removed while streaming; mirror by
        // doing nothing until the stream ends.
        return;
    }
    [_discMan resetDiscoveryState];
    [_discMan startDiscovery];
    [self scanLocalNetworkForce:NO];
    if (_selectedHost != nil && _selectedHost.pairState == PairStatePaired) {
        [self activateHost:_selectedHost userInitiated:NO skipFastPath:NO];
        // GP v2.5 (A-63): foregrounding also recovers any box art a
        // cancelled/failed earlier cycle left missing.
        [self retrieveMissingAssetsForHost:_selectedHost];
    }
    // v2.68: refresh work deferred by a launch/stream that
    // ended into the background (or under pairing) runs now.
    // Both drains no-op while a launch is still up (the
    // Connecting screen foregrounding) — the gate inside
    // each decides. Unsuspend first so the session drain's
    // retrievals are not re-deferred by the manager.
    if (!_launchActive) {
        [_assetManager setRetrievalSuspended:NO];
    }
    [self gpDrainDeferredRefreshes];
}

- (void)appWillResignActive {
    [self gpStopHostsSignaturePoll]; // Review-4 B-M1
    [_discMan stopDiscovery];
    [self cancelScanSynchronously];
    [_assetManager stopRetrieving];
}

#pragma mark - DiscoveryCallback

- (void)updateAllHosts:(NSArray *)hosts {
    // Unstamped list: no snapshot generation to check.
    [self updateAllHosts:hosts removalGeneration:NSUIntegerMax];
}

- (void)updateAllHosts:(NSArray *)hosts
     removalGeneration:(NSUInteger)removalGeneration {
    // We must copy the array here because it could be modified
    // before our main thread dispatch happens (upstream does this).
    NSArray *hostsCopy = [NSArray arrayWithArray:hosts];
    // Review-27: host generations as this update arrived. The
    // list is a snapshot; a host removed while the main-queue
    // block below waits (its generation bumped, and it is no
    // longer in _hosts) must not be resurrected by the stale
    // snapshot replacing the list wholesale. A removal that
    // completed before the update arrived is in the snapshot
    // and does not block a genuine rediscovery in the list.
    NSDictionary<NSString *, NSNumber *> *generationsAtStart;
    @synchronized (_hostGenerations) {
        generationsAtStart = [_hostGenerations copy];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        // Review-27: a removal after the snapshot was taken
        // (even before this update arrived, which the
        // generation snapshot above cannot see) moves the
        // discovery removal generation past the stamp —
        // refresh from the queue instead of applying the
        // stale list. _discMan is set by the time this
        // block runs, including for the init-time update.
        NSArray *effectiveHosts = hostsCopy;
        if (removalGeneration != NSUIntegerMax
            && self->_discMan != nil
            && removalGeneration
                != [self->_discMan gpRemovalGeneration]) {
            effectiveHosts = [self->_discMan gpHostsSnapshot];
        }
        // Reconcile the snapshot with the current list rather
        // than replacing it: snapshot hosts removed since the
        // update arrived are dropped (unless re-added since,
        // in which case the session's current instance wins
        // over the snapshot's stale one), and hosts added
        // since the snapshot was taken are kept — a stale
        // list must neither resurrect the removed nor drop
        // the newly added.
        NSMutableArray<TemporaryHost *> *reconciled =
            [NSMutableArray array];
        NSMutableSet<NSString *> *seenUUIDs = [NSMutableSet set];
        for (TemporaryHost *host in effectiveHosts) {
            TemporaryHost *current = [self hostWithUUID:host.uuid];
            if (current == nil
                && [self->_hosts indexOfObjectIdenticalTo:host]
                    != NSNotFound) {
                current = host;
            }
            NSString *hostKey = [self hostKeyForHost:host];
            if (current == nil
                && [self generationForHostKey:hostKey]
                    != [generationsAtStart[hostKey] unsignedIntegerValue]) {
                continue; // removed while this update waited
            }
            // Paired-host relocation (network worker):
            // the snapshot instance may carry a newer
            // activeAddress for a known host (the PC moved
            // / was re-added at a new address). Adopt it
            // in memory only — never persist an address
            // from an unauthenticated snapshot; the next
            // authenticated server-info round trip is what
            // may persist it.
            if (current != nil && current != host
                && host.activeAddress.length > 0) {
                current.activeAddress = host.activeAddress;
            }
            TemporaryHost *winner = current ?: host;
            if (winner.uuid.length > 0) {
                if ([seenUUIDs containsObject:winner.uuid]) {
                    continue;
                }
                [seenUUIDs addObject:winner.uuid];
            }
            if ([reconciled indexOfObjectIdenticalTo:winner]
                    == NSNotFound) {
                [reconciled addObject:winner];
            }
        }
        for (TemporaryHost *host in self->_hosts) {
            BOOL listed = [reconciled indexOfObjectIdenticalTo:host]
                != NSNotFound
                || (host.uuid.length > 0
                    && [seenUUIDs containsObject:host.uuid]);
            if (!listed) {
                [reconciled addObject:host];
            }
        }
        NSArray<TemporaryHost *> *sorted =
            [self sortedHosts:reconciled];
        // GP: publish only on a real change. Discovery polls every
        // couple of seconds; notifying unconditionally would rebuild
        // the screens constantly and eat touches mid-tap.
        NSString *gpSortedSignature = [self hostsSignature:sorted];
        if ([gpSortedSignature isEqualToString:[self hostsSignature:self->_hosts]]) {
            return;
        }
        self->_hosts = sorted;
        [self reresolveSelection];
        [self postHostsChangedWithSignature:gpSortedSignature]; // Audit M11
    });
}

/// Adopts a host validated by the subnet scanner. discoverHost has
/// already added it to DiscoveryManager's queue, so this only
/// persists it and merges it into the visible list.
/// generationsAtStart is captured when the sweep starts
/// (Review-27): capturing at adoption time was too late — a
/// removal landing between discoverHost adding the host and
/// the scanner handing it over was already in the captured
/// generation, so the adoption persisted and re-listed a PC
/// the user had just removed.
- (void)adoptScannedHost:(TemporaryHost *)host
      generationsAtStart:(NSDictionary<NSString *, NSNumber *> *)generationsAtStart {
    if (host.uuid.length == 0) {
        return; // Review-13 B-L3: unmatchable, unpersistable
    }
    NSString *hostKey = [self hostKeyForHost:host];
    NSUInteger generation =
        [generationsAtStart[hostKey] unsignedIntegerValue];
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self generationForHostKey:hostKey] != generation) {
            // Removed during the sweep (or since). If it was
            // also re-added, that path already persisted and
            // listed it; adopting the scanned instance over
            // it would only overwrite the re-add.
            return;
        }
        DataManager *dataMan = [[DataManager alloc] init];
        if (![dataMan updateHost:host]) {
            // D-06: shown from discovery, but not saved —
            // the next sweep/poll retries the persist.
            Log(LOG_E, @"GameParks: could not save scanned host %@",
                host.name);
        }
        // Review-12 B-L3: a UUID-less host is identified by
        // pointer only, so re-adopting the same object does not
        // duplicate it and a different UUID-less host is not
        // mistaken for it.
        BOOL alreadyKnown = [self hostWithUUID:host.uuid] != nil
            || [self->_hosts indexOfObjectIdenticalTo:host] != NSNotFound;
        if (!alreadyKnown) {
            NSMutableArray<TemporaryHost *> *merged = [self->_hosts mutableCopy];
            [merged addObject:host];
            self->_hosts = [self sortedHosts:merged];
            if (self->_selectedHost == nil) {
                // R-03: through the selection path, so the
                // settings profile follows too.
                [self setSelectedHostInternal:host fallbackAware:YES];
            }
            [self postHostsChanged];
        }
    });
}

#pragma mark - Subnet scan

- (void)rescanLocalNetwork {
    [self rescanLocalNetworkWithCompletion:nil];
}

- (void)rescanLocalNetworkWithCompletion:(void (^)(void))completion {
    // Round-30: this is the explicit user refresh (Search
    // again / pull-to-refresh) — it must never silently
    // no-op on the 20 s sweep throttle, and it must also
    // reactivate/refetch the selected host, not just sweep.
    // Round-32: completion fires exactly once when the
    // sweep AND the forced probe/fetch chain finish, and
    // the probe is forced past the StateUnknown wait — a
    // refresh used to end having probed and fetched
    // nothing when the state was still unknown.
    // v2.68: _launchActive too — a refresh must not restart
    // the sweep/fetch under Connecting (unreachable from the
    // covered screens, but the gate is central, not per-UI).
    if (_pairingInProgress || _streamActive || _launchActive) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        return;
    }
    [_discMan resetDiscoveryState];
    [_discMan startDiscovery];
    if (_selectedHost == nil && _hosts.count > 0) {
        [self setSelectedHostInternal:_hosts.firstObject
                      fallbackAware:YES]; // R-03
    }
    TemporaryHost *selected = _selectedHost;
    BOOL willActivate = selected != nil
        && [self knownHostForHost:selected] != nil;
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);
    [self scanLocalNetworkForce:YES completion:^{
        dispatch_group_leave(group);
    }];
    if (willActivate) {
        // Round-31 ordering: exactly one chain — server-info
        // first, app list after it succeeds (see the
        // activation success path).
        dispatch_group_enter(group);
        [self activateHost:selected userInitiated:NO
              skipFastPath:YES mayPair:NO pairRetryAttempts:0
                forceProbe:YES completion:^{
            dispatch_group_leave(group);
        }];
    }
    if (completion != nil) {
        dispatch_group_notify(group, dispatch_get_main_queue(),
                              completion);
    }
}

- (void)scanLocalNetworkForce:(BOOL)force {
    [self scanLocalNetworkForce:force completion:nil];
}

- (void)scanLocalNetworkForce:(BOOL)force
                   completion:(void (^)(void))completion {
    // v2.68: internal stand-down guard. Callers mostly check
    // already, but the sweep itself must never start under a
    // launch/stream — a sweep begun just before Connecting
    // used to run its full burst through the stream (only
    // the stream push cancelled it). No deferral: the next
    // foreground/stream-end scan is the retry, on the same
    // 20 s cadence as before.
    if ([self gpNetworkStandDownActive]) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        return;
    }
    if (_discMan == nil || _scanner == nil) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        return;
    }
    // Audit-net V10: automatic sweeps are gated. The
    // user setting can disable them entirely (explicit
    // Search again still works); a non-forced sweep
    // (foreground/stream-end) runs only when a known PC
    // exists to look for, or once per launch for first
    // discovery — not on every Wi-Fi the phone joins.
    NSUserDefaults *gpDefaults = [NSUserDefaults standardUserDefaults];
    BOOL gpAutoScanEnabled =
        [gpDefaults objectForKey:@"GPAutoScanEnabled"] == nil
        || [gpDefaults boolForKey:@"GPAutoScanEnabled"];
    if (!gpAutoScanEnabled && !force) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        return;
    }
    if (_scanInProgress) {
        // Round-32: join the sweep already running instead
        // of completing before it (or never).
        if (completion != nil) {
            @synchronized (_scanCompletions) {
                [_scanCompletions addObject:[completion copy]];
            }
        }
        return;
    }
    if (!force && _lastScanStart != nil
        && [[NSDate date] timeIntervalSinceDate:_lastScanStart] < 20) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        return;
    }
    if (completion != nil) {
        @synchronized (_scanCompletions) {
            [_scanCompletions addObject:[completion copy]];
        }
    }
    // Review-27: capture host generations before the sweep
    // starts (see adoptScannedHost:generationsAtStart:).
    NSDictionary<NSString *, NSNumber *> *generationsAtStart;
    @synchronized (_hostGenerations) {
        generationsAtStart = [_hostGenerations copy];
    }
    // Same sweep-start moment, DiscoveryManager's removal
    // generations: every probe's discoverHost checks against
    // this baseline (atomically with its queue add), so a PC
    // removed during the sweep — even before its address was
    // probed — is not re-queued for updateAllHosts to
    // re-list. The adopt-side check above alone could not
    // stop that queue resurrection.
    NSDictionary<NSString *, NSNumber *> *removalGenerationsAtStart =
        [_discMan gpRemovalGenerationsSnapshot];
    _scanInProgress = YES;
    _lastScanStart = [NSDate date];
    _scanGeneration += 1;
    NSUInteger scanGeneration = _scanGeneration;
    // Review-12 B-L13: custom-port candidates from known hosts.
    // Harvest ONLY from local addresses (the recorded local
    // address and the ranked mDNS candidates): those ports are
    // the GameStream HTTP port this PC actually uses on the
    // LAN. The active/manual/external (WAN) address ports and
    // httpsPort + 5 used to be harvested too — a WAN forward
    // (443/8080/…) or an HTTPS port that was never the LAN
    // base then swept that port on every LAN address,
    // probing unrelated services. A custom-port PC known
    // only by a manual/WAN address is not sweep-discovered
    // on that port until a local address is recorded for it;
    // manual add/activation at that address is unchanged.
    // The scanner's own plausible-port filter still applies
    // on top of this provenance restriction.
    NSMutableSet<NSNumber*> *candidatePorts = [NSMutableSet set];
    for (TemporaryHost *known in _hosts) {
        NSMutableArray<NSString *> *localAddresses =
            [NSMutableArray array];
        if (known.localAddress.length > 0) {
            [localAddresses addObject:known.localAddress];
        }
        [localAddresses addObjectsFromArray:
            known.gpLocalAddressCandidates ?: @[]];
        for (NSString *address in localAddresses) {
            if (address.length > 0) {
                [candidatePorts addObject:@([Utils addressPortStringToPort:address])];
            }
        }
    }
    // Deterministic order (set enumeration is arbitrary);
    // the scanner also sorts, this keeps the hand-off stable.
    _scanner.candidatePorts = [[candidatePorts allObjects]
        sortedArrayUsingSelector:@selector(compare:)];
    __weak typeof(self) weakSelf = self;
    [_scanner scanWithDiscoveryManager:_discMan
           removalGenerationsAtStart:removalGenerationsAtStart
                                onHost:^(TemporaryHost *host) {
        [weakSelf adoptScannedHost:host
                generationsAtStart:generationsAtStart];
    } completion:^(BOOL completed) {
        GPSessionController *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf->_scanGeneration != scanGeneration) {
            return;
        }
        strongSelf->_scanInProgress = NO;
        if (!completed) {
            // A superseded/cancelled sweep must not throttle the
            // next real attempt for the full interval.
            strongSelf->_lastScanStart = nil;
        }
        [strongSelf gpDrainScanCompletions]; // Round-32
    }];
}

#pragma mark - Selection & activation (upstream: hostClicked:view:)

- (void)selectHost:(TemporaryHost *)host {
    [self setSelectedHostInternal:host];
}

- (void)activateHost:(TemporaryHost *)host userInitiated:(BOOL)userInitiated skipFastPath:(BOOL)skipFastPath {
    [self activateHost:host userInitiated:userInitiated skipFastPath:skipFastPath mayPair:userInitiated];
}

// Review-3 B3: userInitiated used to mean both "surface errors"
// and "may start pairing". Reconnect wants the first without the
// second — pairing with no sheet up is invisible (PIN nowhere,
// discovery stopped until the watchdog).
- (void)activateHost:(TemporaryHost *)host userInitiated:(BOOL)userInitiated skipFastPath:(BOOL)skipFastPath mayPair:(BOOL)mayPair {
    [self activateHost:host userInitiated:userInitiated skipFastPath:skipFastPath
               mayPair:mayPair pairRetryAttempts:0
            forceProbe:NO completion:nil];
}

- (void)activateHost:(TemporaryHost *)host userInitiated:(BOOL)userInitiated skipFastPath:(BOOL)skipFastPath mayPair:(BOOL)mayPair pairRetryAttempts:(NSUInteger)pairRetryAttempts forceProbe:(BOOL)forceProbe completion:(void (^)(void))completion {
    // Review-26: membership first. Activating a removed
    // (or never-added) host re-selected it, probed it,
    // and could fetch/pair it back into existence — the
    // Connecting screen's timed re-activations did exactly
    // this after a removal. A divergent instance of a
    // known UUID activates the session's instance instead.
    TemporaryHost *knownHost = [self knownHostForHost:host];
    if (knownHost == nil) {
        Log(LOG_W, @"GameParks: activation for a host that is not known; ignoring");
        dispatch_async(dispatch_get_main_queue(), ^{
            [self postHostsChanged];
            if (completion != nil) {
                completion();
            }
        });
        return;
    }
    host = knownHost;
    [self gpMigrateHostKeyAliasesForHost:host]; // Round-32
    // Review-8: a FRESH pairing request (sheet shown / Try again)
    // clears any cancelled flag left by an earlier cancel, so the
    // coalesced-retry guard below can use that flag to tell
    // "user cancelled this sheet" apart from a new attempt.
    if (mayPair && pairRetryAttempts == 0) {
        _pairingCancelled = NO;
    }
    // Round-32: activation is not an explicit selection —
    // activating a fallback host must not persist over a
    // stored choice whose PC is absent. Explicit taps
    // select first (selectHost:), which already persisted.
    [self setSelectedHostInternal:host fallbackAware:YES];

    // Upstream fast path: online, paired, and a cached app list —
    // skip straight to the app list fetch.
    if (!skipFastPath
        && host.state == StateOnline
        && host.pairState == PairStatePaired
        && host.serverCert.length > 0 // Review-13 B-M1
        && host.appList.count > 0) {
        NSString *fastKey = [self hostKeyForHost:host];
        [self fetchAppListForHost:host completion:^{
            [self gpFinishActivationForKey:fastKey
                                completion:completion];
        }];
        return;
    }

    // GP v2.5 (A-11): coalesce concurrent activations per host.
    // GP v2.7 (C-13): the key is stored together with the current
    // generation so this operation's exit can remove only its own
    // registration (see endActivationForKey:generation:).
    NSString *hostKey = [self hostKeyForHost:host];
    NSUInteger generation = [self generationForHostKey:hostKey];
    BOOL coalesced = NO;
    @synchronized (_activationInFlight) {
        if (_activationInFlight[hostKey] != nil) {
            coalesced = YES;
            // Round-32: a coalesced non-pairing caller joins
            // the in-flight chain's completion instead of
            // completing early (or never). Pairing retries
            // carry their completion themselves below.
            if (!mayPair && !forceProbe && completion != nil) {
                @synchronized (_activationCompletions) {
                    NSMutableArray *pending =
                        _activationCompletions[hostKey]
                            ?: [NSMutableArray array];
                    [pending addObject:[completion copy]];
                    _activationCompletions[hostKey] = pending;
                }
            }
        } else {
            _activationInFlight[hostKey] = @(generation);
        }
    }
    if (coalesced) {
        // Review-7: a pairing activation must not be coalesced
        // away. Tapping Pair while the host page's own activation
        // was still in flight dropped the mayPair request, the
        // in-flight activation (mayPair NO) completed without
        // pairing, and the pairing sheet spun forever with no PIN
        // and no error. Retry until the in-flight activation ends
        // (bounded; the claim guard in startPairingWithHost: and
        // the selection check below keep a stale retry from
        // pairing a host the user has moved away from).
        // Review-8: the bound must outlast the slowest in-flight
        // activation (15 s unknown-state wait + 5 s HTTPS + 5 s
        // HTTP fallback = 25 s); 40 x 0.5 s = 20 s could still
        // exhaust and leave the sheet spinning. 240 x 0.5 s = 120 s
        // matches the pairing watchdog. The retry also aborts when
        // the sheet is gone (callback owner cleared on dismiss) or
        // the user cancelled — otherwise it started pairing
        // invisibly after Cancel, PIN nowhere.
        if (mayPair && pairRetryAttempts < 240) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (self->_pairingInProgress || host.pairState == PairStatePaired
                    || self->_pairingCancelled
                    || self.pairingCallbackOwner == nil) {
                    if (completion != nil) {
                        completion();
                    }
                    return;
                }
                TemporaryHost *selected = self->_selectedHost;
                if (selected != host
                    && !(host.uuid.length > 0 && [selected.uuid isEqualToString:host.uuid])) {
                    if (completion != nil) {
                        completion();
                    }
                    return;
                }
                [self activateHost:host userInitiated:userInitiated
                    skipFastPath:skipFastPath mayPair:mayPair
               pairRetryAttempts:pairRetryAttempts + 1
                      forceProbe:forceProbe completion:completion];
            });
        } else if (mayPair && completion != nil) {
            // Retry bound exhausted: complete, never hang.
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        // Round-32: a forced probe must not be coalesced
        // away by an in-flight activation that may end in
        // the StateUnknown wait without probing — retry
        // until this activation can run its own probe.
        if (forceProbe && !mayPair) {
            if (pairRetryAttempts < 240) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.5 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                    [self activateHost:host
                         userInitiated:userInitiated
                          skipFastPath:skipFastPath mayPair:mayPair
                     pairRetryAttempts:pairRetryAttempts + 1
                            forceProbe:YES completion:completion];
                });
            } else if (completion != nil) {
                dispatch_async(dispatch_get_main_queue(), completion);
            }
        }
        return;
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // Wait for the PC's status to be known (upstream does this).
        // GP v2.5 (A-10): bounded (max 15 iterations) and abandoned if
        // the host was removed (generation bump) or a stream started.
        int unknownWaits = 0;
        // Round-32: a forced refresh probes immediately —
        // waiting out StateUnknown and returning probed and
        // fetched nothing.
        while (!forceProbe && host.state == StateUnknown
               && unknownWaits++ < 15) {
            if ([self generationForHostKey:hostKey] != generation || self->_streamActive) {
                break;
            }
            sleep(1);
        }
        // GP v2.6 (B-24): the wait loop's abandon only breaks the
        // loop — re-check here, before ANY network work, so a host
        // removed during the final sleep (its state may have just
        // resolved to Online) or a stream that just started gets no
        // server-info round trip, fetch, or pairing attempt.
        if ([self generationForHostKey:hostKey] != generation || self->_streamActive) {
            [self endActivationForKey:hostKey generation:generation];
            [self gpFinishActivationForKey:hostKey
                                completion:completion];
            return;
        }
        if (!forceProbe && host.state == StateUnknown) {
            [self endActivationForKey:hostKey generation:generation];
            // GP v2.6 (B-44): this exit used to post nothing, so
            // screens waiting on GPHostsChanged never learned the
            // activation had ended.
            dispatch_async(dispatch_get_main_queue(), ^{
                [self postHostsChanged];
            });
            [self gpFinishActivationForKey:hostKey
                                completion:completion];
            return;
        }

        // GP v2.6 (B-07): deliberately NO early return for
        // StateOffline (v2.5 returned here without any network I/O).
        // The cached state is discovery-owned and may be stale; an
        // activation is a real probe — the server-info round trip
        // below is what re-proves the host, and the success branch
        // restores StateOnline from it. GPConnecting's timed
        // re-activations inside its online wait depend on this:
        // for an Offline host they used to be no-ops, so a launch
        // on a reachable PC could only recover if a discovery poll
        // happened to beat the wait's deadline.

        // Tag the serverinfo answer by how it was obtained,
        // matching DiscoveryWorker/PairManager: a known
        // paired/pinned host (pinned cert, or a recorded
        // pairing whose cert is gone) may only be populated
        // from a pinned-HTTPS answer. The old single request
        // carried an HTTP fallback (401 / cert-trust), and
        // its unauthenticated answer was populated — and
        // later persisted — exactly like an authenticated
        // one, so an impersonator at the address reporting
        // the known UUID could rewrite name/MAC/addresses/
        // httpsPort/pairState/codec/currentGame. Now the
        // two are separate explicit requests with no
        // HttpManager fallback: HTTP is probed only when
        // pinned HTTPS definitively refuses us, and its
        // answer is tagged unauthenticated (below it may
        // only signal re-pair for a protected host).
        // Certless/unpaired hosts poll over plain HTTP as
        // before — first pairing has nothing pinned yet.
        // Snapshotted before the request, like the worker:
        // the fields must describe one moment.
        BOOL protectedHost = host.serverCert.length > 0
            || host.pairState == PairStatePaired;
        HttpManager *hMan = [[HttpManager alloc] initWithHost:host];
        ServerInfoResponse *serverInfoResp = [[ServerInfoResponse alloc] init];

        // Round-32: the ping sample measures only the
        // successful round trip — reset before the HTTP
        // fallback so a failed HTTPS attempt's time is not
        // folded into the sample.
        NSDate *successfulRequestStart = [NSDate date];
        // Exempt this host from discovery while handling the request.
        [self->_discMan pauseDiscoveryForHost:host];
        NSURLRequest *primaryRequest = [hMan newServerInfoRequest:false];
        BOOL authenticated =
            [primaryRequest.URL.scheme isEqualToString:@"https"];
        [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp
                                                          withUrlRequest:primaryRequest]];
        if (authenticated && ![serverInfoResp isStatusOk]
            && (serverInfoResp.statusCode == 401
                || serverInfoResp.statusCode
                    == NSURLErrorServerCertificateUntrusted)) {
            // Pinned HTTPS refused us (server unpaired this
            // client, or its cert changed): one explicit
            // unauthenticated HTTP probe, as the old fallback
            // did — but tagged, never mistaken for HTTPS.
            authenticated = NO;
            successfulRequestStart = [NSDate date];
            serverInfoResp = [[ServerInfoResponse alloc] init];
            [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp
                                                              withUrlRequest:[hMan newHttpServerInfoRequest]]];
        }
        [self->_discMan resumeDiscoveryForHost:host];
        // Round-32: when this failure actually completed —
        // online-proof currency is judged against this, not
        // the request start (see below).
        NSDate *failureCompletion = [NSDate date];

        // Review-26: a status-OK response from a DIFFERENT
        // PC (the address was reassigned; pinned HTTPS
        // refused and the HTTP probe answered) is a failure
        // for this host, never a populate: it used to
        // overwrite the known host's UUID/pair state and
        // then fetch — or pair — the wrong PC.
        BOOL identityMismatch = [serverInfoResp isStatusOk]
            && ![serverInfoResp gpIsForHostUUID:host.uuid];
        if (![serverInfoResp isStatusOk] || identityMismatch) {
            Log(LOG_W, @"Failed to get server info: %@",
                identityMismatch ? @"answered by a different PC"
                                 : serverInfoResp.statusMessage);
            dispatch_async(dispatch_get_main_queue(), ^{
                // GP v2.8 (D-07): end the coalescing registration
                // inside the main-queue block, before the currency
                // check — mirroring the fetch paths — so a
                // same-generation retry cannot register (and then
                // be failed by this stale block) in between.
                [self endActivationForKey:hostKey generation:generation];
                [self gpFinishActivationForKey:hostKey
                                    completion:completion];
                // GP v2.5 (A-55): never apply a stale failure.
                if (![self resultIsCurrentForHost:host generation:generation key:hostKey]) {
                    return;
                }
                // Round-32 currency: only a successful round
                // trip that completed AFTER this failure
                // completed supersedes it. A proof from
                // before the failure finished is older
                // evidence than the failure — it used to
                // suppress the offline mark and the
                // user-initiated error for a PC that had
                // just failed to answer.
                NSDate *proof = [self gpLastOnlineProofForHost:host];
                if (proof != nil
                    && [proof compare:failureCompletion]
                        == NSOrderedDescending) {
                    [self postHostsChanged];
                    return;
                }
                @synchronized (host) { host.state = StateOffline; } // Audit M3
                if (userInitiated) {
                    [self postHostInfoError:host
                                    message:identityMismatch
                        ? @"That address now answers as a different PC. Remove this PC and add it again at its current address."
                        : (serverInfoResp.statusMessage ?: @"Could not reach this PC.")];
                }
                [self postHostsChanged];
            });
            return;
        }

        // GP v2.6 (B-05) / v2.7 (B-05 completed): gate successes
        // as well as failures with the SAME generation+identity
        // test the fetch path uses — if the host was removed, the
        // selection moved to another host, OR this instance has
        // been superseded by a divergent instance of the same UUID
        // (list replacement via updateAllHosts:/reresolveSelection
        // does not bump the generation) while the request was in
        // flight, apply nothing: no populate, no StateOnline
        // write, no ping sample, no fetch, and above all no
        // pairing attempt for a superseded host. Safe on this
        // background queue: the generation dictionary is
        // synchronised, and _hosts is only ever replaced (never
        // mutated), so the identity half reads a stable array.
        if (![self resultIsCurrentForHost:host generation:generation key:hostKey]) {
            [self endActivationForKey:hostKey generation:generation];
            [self gpFinishActivationForKey:hostKey
                                completion:completion];
            return;
        }

        if (!authenticated && protectedHost) {
            // Unauthenticated HTTP answering with the known
            // UUID (identity checked above): re-pair signal
            // only, exactly as in DiscoveryWorker. Nothing
            // is populated and nothing is persisted from
            // this answer — no name/MAC/addresses/httpsPort/
            // codec/currentGame, and the claimed PairStatus
            // is not adopted either. The in-memory pair
            // state flips to unpaired (so the UI offers
            // pairing, and the mayPair path below starts a
            // fresh PIN pairing through PairManager, which
            // re-probes and clears any stale server-side
            // pairing); a later pinned-HTTPS answer
            // repopulates the real values. The answering
            // address needs no recording here: activation
            // already probed host.activeAddress.
            Log(LOG_W, @"Unauthenticated serverinfo for known paired host %@; signalling re-pair only", host.uuid);
            @synchronized (host) { host.pairState = PairStateUnpaired; }
        } else {
            // Authenticated pinned-HTTPS answer, or a
            // certless/unpaired host's HTTP answer (first
            // pairing): update the host object with this
            // data.
            // Audit M3: background mutation serialised
            // against main-thread signature/UI reads.
            @synchronized (host) {
                [serverInfoResp populateHost:host];
            }
        }
        // GP v2.6 (B-07): populateHost: never assigns state — but a
        // successful server-info round trip IS proof the PC is
        // online, so activation restores StateOnline itself. (The
        // only other Online writer is the discovery worker; the
        // app-list failure path writing StateOffline is what used
        // to strand a reachable host behind the A-12 gate.)
        @synchronized (host) { host.state = StateOnline; } // Audit M3
        [self gpMarkOnlineProofForHost:host]; // Round-31

        NSInteger elapsedMs = MAX((NSInteger)(-[successfulRequestStart timeIntervalSinceNow] * 1000), 1);
        dispatch_async(dispatch_get_main_queue(), ^{
            // GP v2.6 (B-05): don't record a ping sample for a
            // host that was superseded while this block queued.
            if (![self resultIsCurrentForHost:host generation:generation key:hostKey]) {
                return;
            }
            // Round-32: keyed by stable host key, so a
            // UUID-less host has a ping too.
            NSString *pingKey = [self hostKeyForHost:host];
            NSMutableArray<NSNumber *> *samples = [NSMutableArray arrayWithArray:self->_pingSamplesMs[pingKey] ?: @[]];
            NSMutableArray<NSDate *> *sampleDates = [NSMutableArray arrayWithArray:self->_pingSampleDates[pingKey] ?: @[]];
            // Round-31: samples expire — drop anything older
            // than the ping window so the average never
            // mixes a previous network/session into today's.
            NSDate *pingCutoff = [NSDate dateWithTimeIntervalSinceNow:-120];
            while (sampleDates.count > 0
                   && [sampleDates.firstObject compare:pingCutoff] == NSOrderedAscending) {
                [sampleDates removeObjectAtIndex:0];
                if (samples.count > 0) {
                    [samples removeObjectAtIndex:0];
                }
            }
            if (sampleDates.count != samples.count) {
                // Dates and samples must stay parallel; a
                // mismatch (pre-Round-31 samples in memory)
                // restarts the series rather than guessing.
                [samples removeAllObjects];
                [sampleDates removeAllObjects];
            }
            [samples addObject:@(elapsedMs)];
            [sampleDates addObject:[NSDate date]];
            while (samples.count > 10) {
                [samples removeObjectAtIndex:0];
                [sampleDates removeObjectAtIndex:0];
            }
            self->_pingSamplesMs[pingKey] = samples;
            self->_pingSampleDates[pingKey] = sampleDates;
            [self postHostsChanged];
        });

        if (host.pairState == PairStatePaired && host.serverCert.length > 0) {
            Log(LOG_I, @"Already Paired");
            // Round-32: the activation completion transfers
            // to the fetch — a forced refresh is not done
            // until the app list lands.
            [self fetchAppListForHost:host completion:^{
                [self gpFinishActivationForKey:hostKey
                                    completion:completion];
            }];
        }
        // Only pair when this was the result of explicit user action
        // that may pair (the pairing sheet path).
        else if (mayPair) {
            Log(LOG_I, @"Trying to pair");
            [self startPairingWithHost:host httpManager:hMan];
            [self gpFinishActivationForKey:hostKey
                                completion:completion];
        }
        else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self postHostsChanged];
            });
            [self gpFinishActivationForKey:hostKey
                                completion:completion];
        }
        [self endActivationForKey:hostKey generation:generation];
    });
}

#pragma mark - Pairing (upstream: hostClicked pairing branch + PairCallback)

- (void)pairSelectedHost {
    if (_selectedHost != nil) {
        [self activateHost:_selectedHost userInitiated:YES skipFastPath:NO];
    }
}

/// Runs on a background queue (called from activateHost's block) —
/// this is the queue discipline whose absence on the main queue
/// deadlocked v1.1's pairing.
- (void)startPairingWithHost:(TemporaryHost *)host httpManager:(HttpManager *)hMan {
    // GP v2.5 (A-54): pairing state is confined to the main queue.
    // This method runs on a background queue (from activateHost), so
    // the claim is taken synchronously on main before anything else.
    __block BOOL claimed = NO;
    __block NSUInteger generation = 0;
    void (^claim)(void) = ^{
        if (self->_pairingInProgress) {
            return;
        }
        // GP v2.6 (B-05): never start pairing a host that is no
        // longer the session's host — removed, or the selection
        // moved to another PC while the activation that led here
        // was in flight. (Runs on the main queue, like all pairing
        // state, so the identity check reads live state.)
        if ([self hostWithUUID:host.uuid] != host && host != self->_selectedHost) {
            return;
        }
        self->_pairingInProgress = YES;
        self->_pairingCancelled = NO;
        self->_pairingHost = host;
        // GP v2.7 (C-15): no PIN exists yet for this attempt, so
        // there is no PIN window for the watchdog to defer to.
        self->_pairingPINWindowEnd = nil;
        self->_pairingClaimDate = [NSDate date];
        self->_pairingGeneration += 1;
        generation = self->_pairingGeneration;
        claimed = YES;
        // Arm the watchdog AT CLAIM, not after queueing:
        // identity generation and stopDiscoveryBlocking
        // below run on this background thread and can stall
        // (or be cancelled under) before any operation is
        // queued — an attempt wedged there had no watchdog
        // at all and pairing stayed claimed for the life
        // of the process. The wake block's generation /
        // PIN-window / predecessor deferrals already
        // assume a claim-time arm.
        [self armPairingWatchdogForGeneration:generation];
    };
    if ([NSThread isMainThread]) {
        claim();
    } else {
        dispatch_sync(dispatch_get_main_queue(), claim);
    }
    if (!claimed) {
        return;
    }

    // Review-14 B-F9: refresh the client identity before
    // pairing — the startup cache went stale/nil when initial
    // generation failed or the identity was regenerated since.
    [CryptoManager generateKeyPairUsingSSL];
    _clientCert = [CryptoManager readCertFromFile];
    if (_clientCert.length == 0) {
        [self pairFailed:@"Couldn't create this phone's pairing identity. Restart the app and try again."
              generation:generation];
        // If a cancel/watchdog superseded this attempt
        // during identity generation, pairFailed: above is
        // dropped as stale and its discovery restart never
        // runs — the stale-exit helper covers that (after a
        // current attempt's pairFailed: it merely repeats
        // that restart, which is idempotent).
        [self restartDiscoveryAfterStalePairingExitForGeneration:generation];
        return;
    }

    // Recheck currency immediately before stopping
    // discovery. A cancel during identity generation
    // already restarted discovery; without this check
    // this thread then stopped it again and stale-exited
    // at the store check below with no restart, leaving
    // discovery dead until the next foreground/stream
    // transition. (A cancel landing between this check
    // and the stop completing is covered by the stale
    // exit at the store check.)
    __block BOOL currentBeforeStop = NO;
    void (^recheck)(void) = ^{
        currentBeforeStop = self->_pairingGeneration == generation
            && self->_pairingInProgress;
    };
    if ([NSThread isMainThread]) {
        recheck();
    } else {
        dispatch_sync(dispatch_get_main_queue(), recheck);
    }
    if (!currentBeforeStop) {
        [self restartDiscoveryAfterStalePairingExitForGeneration:generation];
        return;
    }

    // Polling the server while pairing causes the server to screw
    // up, so discovery stops completely first (upstream's words).
    [_discMan stopDiscoveryBlocking];

    // GP v2.5 (A-13): the operation gets a generation-stamped proxy
    // callback and is retained, so cancelPairing can cancel it and
    // its late callbacks are ignored once superseded. (A-115: the old
    // nil-PairManager branch was dead code and is gone.)
    GPGenerationPairCallback *callback = [[GPGenerationPairCallback alloc] init];
    callback.session = self;
    callback.generation = generation;
    PairManager *pMan = [[PairManager alloc] initWithManager:hMan clientCert:_clientCert callback:callback];

    __block BOOL stillCurrent = NO;
    __block PairManager *previousPairManager = nil;
    void (^store)(void) = ^{
        if (self->_pairingGeneration == generation && self->_pairingInProgress) {
            previousPairManager = self->_previousPairManager;
            self->_previousPairManager = pMan;
            self->_currentPairManager = pMan;
            stillCurrent = YES;
        }
    };
    if ([NSThread isMainThread]) {
        store();
    } else {
        dispatch_sync(dispatch_get_main_queue(), store);
    }
    if (!stillCurrent) {
        [pMan cancel];
        // A cancel/watchdog during stopDiscoveryBlocking
        // restarted discovery, then the stop completed
        // after it and killed it again — this stale exit
        // owes the restart (unless a newer attempt owns
        // pairing now; the helper checks).
        [self restartDiscoveryAfterStalePairingExitForGeneration:generation];
        return;
    }
    // Review-10 B-L5: serialize attempts (see the ivar note).
    BOOL hasPreviousDependency = previousPairManager != nil
        && previousPairManager != pMan
        && ![previousPairManager isFinished];
    if (hasPreviousDependency) {
        [pMan addDependency:previousPairManager];
    }
    // Review-30: release the retained attempt once it
    // finishes — _previousPairManager (with its
    // HttpManager, cert and callback proxy) otherwise
    // stayed alive for the life of the process after the
    // last pairing. The dependency only needs it while
    // unfinished; a successor that already replaced it is
    // protected by the identity check. Also drops the
    // dependency, or the retained latest attempt would
    // chain-retain every earlier attempt.
    __weak PairManager *weakPairManager = pMan;
    __weak GPSessionController *weakSelf = self;
    pMan.completionBlock = ^{
        if (hasPreviousDependency) {
            [weakPairManager removeDependency:previousPairManager];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            GPSessionController *strongSelf = weakSelf;
            if (strongSelf != nil
                && strongSelf->_previousPairManager == weakPairManager) {
                strongSelf->_previousPairManager = nil;
            }
        });
    };
    [_opQueue addOperation:pMan];

    // GP v2.5 (A-54) / v2.7 (C-15): the watchdog was armed
    // at claim (see the claim block) — it covers identity
    // generation, the discovery stop and this queueing,
    // not only the queued operation, and its wake block
    // defers to the PIN window / predecessor as before.
}

/// Pairing stops discovery outright (startPairingWithHost:), so
/// every pairing exit owes discovery a restart — but only where
/// discovery is supposed to be running at all. An exit that lands
/// while the app is backgrounded/inactive (appWillResignActive
/// stopped discovery; appDidBecomeActive restarts it on return,
/// pairing no longer being in progress) or while a stream is
/// active (noteStreamStarted stopped it; noteStreamEnded restarts
/// it) must not resurrect polling in the background or under the
/// stream. All pairing exits — watchdog, cancel, success,
/// failure, already-paired, and removeHost cancelling the
/// attempt — restart through here.
- (void)restartDiscoveryAfterPairingExit {
    if (_streamActive) {
        return;
    }
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        return;
    }
    [_discMan startDiscovery];
    // v2.68: a stream that ended under a pairing attempt
    // left its deferred refresh remembered; pairing owning
    // the network is over, so drain it now (the drain's own
    // guards still apply). Unsuspend first for the same
    // reason as foregrounding — unless a launch is up.
    if (!_launchActive) {
        [_assetManager setRetrievalSuspended:NO];
    }
    [self gpDrainDeferredRefreshes];
}

/// Stale pairing-start exit (superseded during identity
/// generation / the discovery stop, before the operation
/// was queued): restart discovery only when this attempt
/// really was superseded (generation moved past it) AND
/// no newer attempt owns pairing now — a newer owner's
/// own start stops discovery and its exits restart it, so
/// restarting under it would resurrect polling mid-pair.
/// Checked on the main queue at execution time, not call
/// time, so a claim landing in between is seen. The
/// stream/app-state guards live in
/// restartDiscoveryAfterPairingExit; startDiscovery is
/// idempotent when discovery is already running (the
/// cancel that superseded this attempt may already have
/// restarted it, and this thread may not have stopped it
/// again).
- (void)restartDiscoveryAfterStalePairingExitForGeneration:(NSUInteger)generation {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_pairingInProgress
            || self->_pairingGeneration == generation) {
            return;
        }
        [self restartDiscoveryAfterPairingExit];
    });
}

/// GP v2.7 (C-15): arms the A-54 pairing watchdog for one attempt.
/// With no PIN delivered yet it fires 120 s out, exactly as
/// before — a PairManager that never delivers a PIN and never
/// completes is still caught. Once a PIN has been delivered,
/// startPairing: records the end of the sheet's own 120 s PIN
/// window in _pairingPINWindowEnd, and the watchdog instead fires
/// 30 s AFTER that window: if it wakes while the window is still
/// open (the claim-time arm always predates PIN delivery, so it
/// always would), it re-arms itself to the later deadline rather
/// than delivering a terminal failure. Timeline in the dead-PIN
/// case: claim → PIN delivered at T1 → sheet's PIN timeout fires
/// at T1+120 s and reveals Try again → only if nothing recovers
/// does this watchdog deliver the failure, at T1+150 s. A retry
/// still queued behind its cancelled predecessor (no PIN yet,
/// operation unfinished) likewise defers, bounded by the
/// predecessor's own request deadline — see the wake block.
- (void)armPairingWatchdogForGeneration:(NSUInteger)generation {
    // GP v2.8 (D-08): the caller runs on a background queue, but
    // A-54 confines _pairingPINWindowEnd to the main queue — read
    // the window on main at arm time (synchronously, the same
    // claim/store discipline as startPairingWithHost:; the re-arm
    // from the wake block below is already on main and reads
    // directly). The deadline math is unchanged: no PIN → 120 s,
    // PIN delivered → window end + 30 s.
    __block NSTimeInterval delay = 120;
    void (^computeDelay)(void) = ^{
        if (self->_pairingPINWindowEnd != nil) {
            delay = MAX([self->_pairingPINWindowEnd timeIntervalSinceNow] + 30, 1);
        }
    };
    if ([NSThread isMainThread]) {
        computeDelay();
    } else {
        dispatch_sync(dispatch_get_main_queue(), computeDelay);
    }
    [self armPairingWatchdogForGeneration:generation delay:delay];
}

- (void)armPairingWatchdogForGeneration:(NSUInteger)generation delay:(NSTimeInterval)delay {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!self->_pairingInProgress || self->_pairingGeneration != generation) {
            return;
        }
        // A PIN is on screen and its sheet window has not yet
        // elapsed: defer to the window's end + grace, do not fail.
        if (self->_pairingPINWindowEnd != nil
            && [[NSDate date] compare:self->_pairingPINWindowEnd] == NSOrderedAscending) {
            [self armPairingWatchdogForGeneration:generation];
            return;
        }
        // No PIN yet and the operation has not finished: it
        // may still be queued behind its cancelled
        // predecessor (B-L5 dependency), which can be
        // parked in the /pair request until that request's
        // 180 s timeout + 5 s HTTP deadline — all of it
        // started before this attempt claimed, so the
        // predecessor is done by claim + 185 s at the
        // latest. Failing at the plain 120 s mark killed
        // exactly the retry that was waiting correctly,
        // before its PIN could ever be delivered. Re-check
        // in short steps until claim + 210 s (the 185 s
        // bound plus scheduling margin); a PIN delivered
        // in the meantime hands over to the PIN-window
        // deferral above, and an operation that finished
        // without a callback still fails immediately.
        if (self->_pairingPINWindowEnd == nil
            && self->_currentPairManager != nil
            && !self->_currentPairManager.isFinished
            && self->_pairingClaimDate != nil) {
            NSTimeInterval predecessorWaitRemaining =
                [self->_pairingClaimDate timeIntervalSinceNow] + 210;
            if (predecessorWaitRemaining > 0) {
                [self armPairingWatchdogForGeneration:generation
                                                delay:MIN(15, predecessorWaitRemaining)];
                return;
            }
        }
        self->_pairingGeneration += 1;
        [self->_currentPairManager cancel];
        self->_currentPairManager = nil;
        self->_pairingInProgress = NO;
        self->_pairingHost = nil;
        self->_pairingPINWindowEnd = nil;
        self->_pairingClaimDate = nil;
        [self restartDiscoveryAfterPairingExit];
        if (self.onPairingResult) {
            self.onPairingResult(NO, @"Pairing timed out. Try again.");
        }
        [self postHostsChanged];
    });
}

- (void)cancelPairing {
    // GP v2.5 (A-13/A-54): main-queue confined; bump the generation,
    // cancel the actual PairManager operation, and clear state so a
    // late callback from it is dropped as stale.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self cancelPairing];
        });
        return;
    }
    _pairingGeneration += 1;
    [_currentPairManager cancel];
    _currentPairManager = nil;
    _pairingCancelled = YES;
    _pairingInProgress = NO;
    _pairingHost = nil;
    _pairingPINWindowEnd = nil; // GP v2.7 (C-15)
    [self restartDiscoveryAfterPairingExit];
}

- (void)startPairing:(NSString *)PIN {
    [self startPairing:PIN generation:_pairingGeneration];
}

- (void)startPairing:(NSString *)PIN generation:(NSUInteger)generation {
    // Needs to be synchronous to ensure the PIN UI is shown before
    // any potential failure callback could be invoked (upstream).
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (generation != self->_pairingGeneration) {
            return; // GP v2.5 (A-13): stale attempt's PIN.
        }
        // GP v2.7 (C-15): the sheet arms its own 120 s PIN timeout
        // from this delivery (showPIN), so record when that window
        // closes — the session watchdog defers to it (+ grace)
        // instead of expiring first and hiding Try again.
        self->_pairingPINWindowEnd = [NSDate dateWithTimeIntervalSinceNow:120];
        if (self.onPairingPIN) {
            self.onPairingPIN(PIN);
        }
    });
}

- (void)pairSuccessful:(NSData *)serverCert {
    [self pairSuccessful:serverCert generation:_pairingGeneration];
}

- (void)pairSuccessful:(NSData *)serverCert generation:(NSUInteger)generation {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation != self->_pairingGeneration) {
            return; // GP v2.5 (A-13): stale attempt — ignore.
        }
        // GP v2.8 (D-09): advance the generation on exit, like
        // the watchdog, so a second terminal callback from this
        // same attempt fails the A-13 gate above. Nothing below
        // re-checks the generation, so this exit's own result
        // posting, clearing and fetch still run as before.
        self->_pairingGeneration += 1;
        self->_currentPairManager = nil;
        // GP: apply the result to the host that was actually paired
        // (upstream applies it to its selected host; v1.2 shipped a
        // bug doing exactly that when the two differed).
        TemporaryHost *host = self->_pairingHost ?: self->_selectedHost;
        if (host != nil && serverCert.length == 0) {
            // Review-13 B-M1: success with no cert is not
            // paired — nothing to pin, HTTPS would be unverified.
            host.pairState = PairStateUnpaired;
            self->_pairingInProgress = NO;
            self->_pairingHost = nil;
            self->_pairingPINWindowEnd = nil;
            [self restartDiscoveryAfterPairingExit];
            if (self.onPairingResult) {
                self.onPairingResult(NO, @"Pairing didn't finish — the PC sent no certificate. Try pairing again.");
            }
            [self postHostsChanged];
            return;
        }
        BOOL persisted = YES;
        if (host != nil) {
            host.serverCert = serverCert;
            host.pairState = PairStatePaired;
            host.gpUnverifiedDiscovery = NO; // audit-net V4
            // GP: persist immediately instead of waiting for the
            // next discovery poll to save the host.
            DataManager *dataMan = [[DataManager alloc] init];
            persisted = [dataMan updateHost:host]; // D-06
        }
        self->_pairingInProgress = NO;
        self->_pairingHost = nil;
        self->_pairingPINWindowEnd = nil; // GP v2.7 (C-15)
        [self restartDiscoveryAfterPairingExit];
        if (self.onPairingResult) {
            // D-06: pairing succeeded on the PC but the
            // pinned cert could not be saved — say so
            // instead of reporting a durable success that
            // vanishes on relaunch. The in-memory pairing
            // still works this session and discovery's
            // next poll retries the save.
            self.onPairingResult(persisted, persisted ? nil
                : @"Paired, but GameParks couldn't save the pairing on this phone. It will work until the app closes; pair again if it asks next time.");
        }
        if (host != nil) {
            [self fetchAppListForHost:host];
        }
        [self postHostsChanged];
    });
}

- (void)pairFailed:(NSString *)message {
    [self pairFailed:message generation:_pairingGeneration];
}

- (void)pairFailed:(NSString *)message generation:(NSUInteger)generation {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation != self->_pairingGeneration) {
            return; // GP v2.5 (A-13): stale attempt — ignore.
        }
        // GP v2.8 (D-09): advance the generation on exit, like
        // the watchdog — see pairSuccessful:generation:.
        self->_pairingGeneration += 1;
        self->_currentPairManager = nil;
        BOOL cancelled = self->_pairingCancelled;
        self->_pairingInProgress = NO;
        self->_pairingHost = nil;
        self->_pairingPINWindowEnd = nil; // GP v2.7 (C-15)
        self->_pairingCancelled = NO;
        [self restartDiscoveryAfterPairingExit];
        // A failure arriving after the user cancelled is expected
        // (discovery resuming disrupts the attempt) — swallow it.
        if (!cancelled && self.onPairingResult) {
            self.onPairingResult(NO, message);
        }
        [self postHostsChanged];
    });
}

- (void)alreadyPaired {
    [self alreadyPairedWithGeneration:_pairingGeneration];
}

- (void)alreadyPairedWithGeneration:(NSUInteger)generation {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (generation != self->_pairingGeneration) {
            return; // GP v2.5 (A-13): stale attempt — ignore.
        }
        // GP v2.8 (D-09): advance the generation on exit, like
        // the watchdog — see pairSuccessful:generation:.
        self->_pairingGeneration += 1;
        self->_currentPairManager = nil;
        TemporaryHost *host = self->_pairingHost ?: self->_selectedHost;
        self->_pairingInProgress = NO;
        self->_pairingHost = nil;
        self->_pairingPINWindowEnd = nil; // GP v2.7 (C-15)
        if (host != nil && host.serverCert.length == 0) {
            // Review-13 B-M1: server thinks we're paired but we
            // hold no pinned cert — report unpaired so the user
            // pairs again instead of streaming unverified.
            host.pairState = PairStateUnpaired;
            self->_pairingCancelled = NO;
            [self restartDiscoveryAfterPairingExit];
            if (self.onPairingResult) {
                self.onPairingResult(NO, @"This phone has no saved certificate for your PC, so it needs to pair again. Tap Pair and enter the new PIN.");
            }
            [self postHostsChanged];
            return;
        }
        // GP v2.6 (B-30): mirror the sibling exits — a stale
        // cancelled flag from an earlier attempt must not survive
        // into the next one, and screens are told the outcome
        // directly, not only via the app-list post below.
        self->_pairingCancelled = NO;
        // Discovery was stopped before the pairing attempt began.
        [self restartDiscoveryAfterPairingExit];
        if (self.onPairingResult) {
            self.onPairingResult(YES, nil);
        }
        if (host != nil) {
            [self fetchAppListForHost:host];
        }
        [self postHostsChanged];
    });
}

#pragma mark - App list (upstream: alreadyPaired + updateApplist:forHost:)

- (void)fetchAppListForHost:(TemporaryHost *)host {
    [self fetchAppListForHost:host completion:nil];
}

- (void)fetchAppListForHost:(TemporaryHost *)host
                 completion:(void (^)(void))completion {
    // v2.68: central launch/stream gate. Every activation
    // path, pairing exit, corrupt-cover trigger and screen
    // retry funnels through here, and both arms below queue
    // bulk box-art downloads — during Connecting/stream the
    // fetch defers whole (remembered for the drain) instead
    // of saturating Wi-Fi. The completion still fires, so
    // activation/refresh chains waiting on it never hang;
    // the cached list keeps rendering meanwhile.
    if (host != nil && [self gpNetworkStandDownActive]) {
        [self gpDeferFetchForHost:host];
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        return;
    }
    if (host == nil || host.serverCert.length == 0) {
        // Review-13 B-M1: applist is pinned HTTPS. Round-32:
        // still complete — a refresh chain must not hang.
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        return;
    }
    [self gpMigrateHostKeyAliasesForHost:host]; // Round-32
    // GP v2.5 (A-11): coalesce concurrent app-list fetches per host.
    // GP v2.6 (B-33): the coalescing check now comes FIRST — in v2.5
    // the cached-list block below ran before it, so every coalesced
    // duplicate caller still stop+restarted the host's box-art
    // retrieval even though its network fetch was coalesced away.
    NSString *fetchKey = [self hostKeyForHost:host];
    // GP v2.7 (C-13): capture the generation BEFORE registering,
    // and store it with the key, so this fetch's completions can
    // remove only their own registration.
    NSUInteger generation = [self generationForHostKey:fetchKey];
    BOOL fetchCoalesced = NO;
    @synchronized (_fetchInFlight) {
        if (_fetchInFlight[fetchKey] != nil) {
            fetchCoalesced = YES;
            // Round-32: join the in-flight fetch's
            // completion instead of completing early.
            if (completion != nil) {
                @synchronized (_fetchCompletions) {
                    NSMutableArray *pending =
                        _fetchCompletions[fetchKey]
                            ?: [NSMutableArray array];
                    [pending addObject:[completion copy]];
                    _fetchCompletions[fetchKey] = pending;
                }
            }
        } else {
            _fetchInFlight[fetchKey] = @(generation);
        }
    }
    if (fetchCoalesced) {
        return;
    }

    // Serve the cached list immediately when we have one (upstream).
    if (host.appList.count > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // GP v2.7 (C-14): this block used to be ungated — an
            // activation that passed its check just before a
            // removal still posted GPAppListChanged and restarted
            // box-art retrieval for the dead host. Apply the same
            // generation+identity currency test as the network
            // completions before posting or retrieving.
            if (![self resultIsCurrentForHost:host generation:generation key:fetchKey]) {
                return;
            }
            [self postAppListChanged:host];
            // v2.68: this block was queued before the gate
            // closed (fetch started, then Connecting/stream):
            // posting the cached list is harmless, but the
            // bulk retrieval must not re-queue now — defer
            // the refresh to the drain instead.
            if ([self gpNetworkStandDownActive]) {
                [self gpDeferFetchForHost:host];
                return;
            }
            // GP v2.5 (A-63/A-56): serving the cached list also
            // recovers missing box art; stop queued retrievers first.
            // GP v2.7 (C-02): scoped stop — only this host's batch.
            [self->_assetManager stopRetrievingForHost:host];
            [self->_assetManager retrieveAssetsFromHost:host];
        });
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // Exempt this host from discovery while handling the query.
        [self->_discMan pauseDiscoveryForHost:host];
        AppListResponse *appListResp = [ConnectionHelper getAppListForHost:host];
        [self->_discMan resumeDiscoveryForHost:host];
        NSDate *fetchCompletion = [NSDate date]; // Round-32

        if (![appListResp isStatusOk] || [appListResp getAppList] == nil) {
            Log(LOG_W, @"Failed to get applist: %@", appListResp.statusMessage);
            dispatch_async(dispatch_get_main_queue(), ^{
                // GP v2.7 (C-13): remove only this fetch's own
                // coalescing registration.
                [self endFetchForKey:fetchKey generation:generation];
                [self gpFinishFetchForKey:fetchKey
                               completion:completion];
                // GP v2.5 (A-55): never apply a stale failure.
                if (![self resultIsCurrentForHost:host generation:generation key:fetchKey]) {
                    return;
                }
                // GP: the failure is recorded and posted so the
                // screens show an honest state with Retry, where
                // upstream shows an alert and drops to host selection.
                // Round-32: stable host key — a UUID-less
                // host's error is recorded and shown too.
                self->_appListErrors[[self hostKeyForHost:host]] =
                    appListResp.statusMessage ?: @"Could not load the game list.";
                // Round-31: an app-list failure is not proof
                // the PC is offline — the forced-refresh
                // race had it marking a PC offline that
                // server-info had just proved online.
                // Discovery/activation own the online state;
                // only a host with no recent online proof
                // (and not currently online) is marked
                // offline here. The error above is recorded
                // either way, so screens still show it.
                // Round-32: proof AGE at the failure's
                // completion decides. A proof that completed
                // after this failure, or within the last
                // minute, keeps the PC online (the error
                // above is still shown with the cached
                // list); a stale StateOnline with an old or
                // absent proof no longer suppresses the
                // offline mark forever.
                NSDate *proof = [self gpLastOnlineProofForHost:host];
                BOOL provedOnline = proof != nil
                    && ([proof compare:fetchCompletion]
                            == NSOrderedDescending
                        || [fetchCompletion timeIntervalSinceDate:proof]
                            <= 60);
                if (!provedOnline) {
                    host.state = StateOffline;
                }
                [self postAppListChanged:host];
                [self postHostsChanged];
            });
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            // GP v2.7 (C-13): remove only this fetch's own
            // coalescing registration.
            [self endFetchForKey:fetchKey generation:generation];
            [self gpFinishFetchForKey:fetchKey
                           completion:completion];
            // GP v2.6 (B-05): gate successes as well as failures —
            // a list landing after the host was removed (or the
            // selection moved on) must not rewrite its apps in
            // Core Data, restart asset retrieval, or post change
            // notifications for a superseded host.
            if (![self resultIsCurrentForHost:host generation:generation key:fetchKey]) {
                return;
            }
            BOOL saved = [self updateAppList:[appListResp getAppList]
                                     forHost:host
                                    complete:appListResp.appListComplete];
            // Round-31: a successful app list is itself
            // proof the PC is online.
            host.state = StateOnline;
            [self gpMarkOnlineProofForHost:host];
            if (saved) {
                [self->_appListErrors
                    removeObjectForKey:[self hostKeyForHost:host]];
            } else {
                // D-06: the list is shown, but saving it
                // failed — record it instead of clearing
                // the error as if all was persisted.
                self->_appListErrors[[self hostKeyForHost:host]] =
                    @"GameParks couldn't save the game list on this phone.";
            }
            [self postAppListChanged:host];
            [self postHostsChanged];
            // GP: with a fresh app list in hand, fetch any box art
            // the host serves that isn't already cached on disk
            // (upstream calls retrieveAssetsFromHost the same way;
            // the retrievers run in the background, max 4 at once).
            // GP v2.7 (C-08): retrieve WITHOUT stopping — this same
            // call's cached-list block already stop+retrieved at
            // entry, and stopping again here discards that batch's
            // running retrievers only to re-fetch them. B-01's
            // in-flight dedup makes the overlap safe: apps already
            // being retrieved are skipped, the rest queue now.
            // v2.68: unless the launch/stream gate closed while
            // the fetch was in flight — the fresh list above
            // still lands, but its bulk cover download (the
            // first-post-update full re-download) defers to
            // the drain instead of saturating the stream.
            if ([self gpNetworkStandDownActive]) {
                [self gpDeferFetchForHost:host];
            } else {
                [self->_assetManager retrieveAssetsFromHost:host];
            }
        });
    });
}

/// AppAssetCallback — a box-art file has landed in the on-disk
/// cache (AppAssetRetriever delivers this on the main thread).
/// The screens re-render through the normal app-list notification;
/// arrivals are coalesced so a burst of covers produces one
/// rebuild, not one per image (and the screens' own scroll-aware
/// deferral holds it until scrolling ends regardless).
- (void)receivedAssetForApp:(TemporaryApp *)app {
    [self receivedAssetForApp:app success:YES];
}

- (void)receivedAssetForApp:(TemporaryApp *)app success:(BOOL)success {
    // GP v2.5 (A-65): failures write nothing, so they must not
    // trigger a rebuild; and the coalesced post re-captures a
    // non-nil host from any arrival during the window.
    if (!success) {
        return;
    }
    if (app.host != nil) {
        _assetRefreshHost = app.host;
    }
    if (_assetRefreshScheduled) {
        return;
    }
    _assetRefreshScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self->_assetRefreshScheduled = NO;
        TemporaryHost *host = self->_assetRefreshHost;
        self->_assetRefreshHost = nil;
        if (host != nil) {
            [self postAppListChanged:host];
        }
    });
}

/// Review-11 B-L7: the stale-write re-queue gate — only a
/// host still in the known list, with the app active.
- (BOOL)appAssetManagerShouldRequeueForHost:(TemporaryHost *)host {
    // v2.68: no re-queue under a launch/stream — remember
    // the host so the drain recovers the missing cover
    // after, instead of dropping the retry entirely.
    if ([self gpNetworkStandDownActive]) {
        [self gpDeferAssetRefreshForHost:host];
        return NO;
    }
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        return NO;
    }
    for (TemporaryHost *known in _hosts) {
        if (known == host
            || (host.uuid.length > 0 && [known.uuid isEqualToString:host.uuid])) {
            return YES;
        }
    }
    return NO;
}

- (NSString *)appListErrorForHost:(TemporaryHost *)host {
    if (host == nil) {
        return nil;
    }
    // Round-32: stable host key (UUID-less hosts included),
    // with alias fallback for a host that gained a UUID
    // since the error was recorded.
    NSString *error = _appListErrors[[self hostKeyForHost:host]];
    if (error == nil) {
        for (NSString *alias in [self gpAliasKeysForHost:host]) {
            error = _appListErrors[alias];
            if (error != nil) {
                break;
            }
        }
    }
    return error;
}

/// Upstream updateApplist:forHost:, with the merge built
/// as a fresh set (Round-32): the old loop mutated
/// savedApp.host while the app sat in an NSSet — re-keying
/// it under a changed hash — then removed departed apps
/// from that same set in a do/while that restarted until
/// nothing was removed. When a removal missed its bucket
/// in the corrupted set, removeObject: silently did
/// nothing and the loop spun forever. Now: iterate copies,
/// collect kept/removed by identity, and assign a fresh
/// set built after every host assignment.
- (BOOL)updateAppList:(NSSet *)newList
              forHost:(TemporaryHost *)host
             complete:(BOOL)complete {
    DataManager *database = [[DataManager alloc] init];
    NSArray<TemporaryApp *> *oldApps = [host.appList allObjects];
    NSArray<TemporaryApp *> *incoming = [newList allObjects];
    // Audit D-01: an empty list never deletes stored
    // apps (mirrors DataManager's guard at the caller,
    // before removeApp: can bypass it), and a partial
    // list (truncated/invalid entries — see
    // AppListResponse.appListComplete) merges without
    // deleting the apps absent from it.
    if (incoming.count == 0 && oldApps.count > 0) {
        Log(LOG_W, @"GameParks: empty app list for %@; keeping %lu stored apps",
            host.name, (unsigned long)oldApps.count);
        return YES;
    }
    NSMutableArray<TemporaryApp *> *kept = [NSMutableArray array];
    NSMutableSet<NSString *> *keptIDs = [NSMutableSet set];

    for (TemporaryApp *app in incoming) {
        if (app.id.length > 0 && [keptIDs containsObject:app.id]) {
            continue; // duplicate id in one list: first wins
        }
        TemporaryApp *savedApp = nil;
        for (TemporaryApp *candidate in oldApps) {
            if (candidate == app
                || (app.id.length > 0
                    && [app.id isEqualToString:candidate.id])) {
                savedApp = candidate;
                break;
            }
        }
        if (savedApp != nil) {
            // Review-12 B-L6: preserve the known name when
            // the server sent none.
            if (app.name.length > 0
                && ![app.name isEqualToString:savedApp.name]) {
                // Audit D-15: renamed on the PC — migrate
                // per-app state to the new name-bearing key
                // instead of orphaning it.
                NSString *oldName = savedApp.name;
                savedApp.name = app.name;
                if (oldName.length > 0) {
                    [GPGroupCBridge migrateRenamedAppStateWithHost:host
                        app:savedApp oldName:oldName];
                }
            }
            // GP v2.6 (B-21): refresh the saved app's host
            // (box-art read/write directory agreement).
            savedApp.host = host;
            savedApp.hdrSupported = app.hdrSupported;
            // Don't propagate hidden: local data prevails.
            if (![kept containsObject:savedApp]) {
                [kept addObject:savedApp];
            }
        } else {
            app.host = host;
            [kept addObject:app];
        }
        if (app.id.length > 0) {
            [keptIDs addObject:app.id];
        }
    }

    BOOL saved = YES;
    // Departed apps: in the old list, not kept by identity.
    for (TemporaryApp *app in oldApps) {
        BOOL stillKept = NO;
        for (TemporaryApp *keptApp in kept) {
            if (keptApp == app) {
                stillKept = YES;
                break;
            }
        }
        if (!stillKept) {
            if (!complete) {
                // D-01: partial list — absence proves
                // nothing; keep the stored app.
                [kept addObject:app];
                continue;
            }
            // Remove the record too, or the database hits a
            // constraint violation with the app unlisted.
            if (![database removeApp:app]) {
                saved = NO; // D-06
            } else {
                // Audit D-07: departed app's per-app
                // state goes with it.
                app.host = host;
                [GPGroupCBridge cleanupRemovedAppStateWithHost:host
                    app:app];
            }
        }
    }

    host.appList = [NSSet setWithArray:kept];
    if (![database updateAppsForExistingHost:host]) {
        saved = NO; // D-06
    }
    return saved;
}

#pragma mark - Host actions (upstream: hostLongClicked menu)

- (BOOL)canWakeHost:(TemporaryHost *)host {
    return [WakeOnLanManager isValidMacAddress:host.mac];
}

- (BOOL)wakeHost:(TemporaryHost *)host {
    // Review-11 B-L5: validate synchronously so the caller
    // knows whether a wake packet will actually be sent.
    if (![self canWakeHost:host]) {
        return NO;
    }
    // Review-12 B-L5: return the actual send result, not a
    // promise — the success alert fired even when every
    // sendto failed. UDP sends to literal addresses (plus the
    // broadcast fallback) do not block meaningfully.
    return [WakeOnLanManager wakeHost:host];
}

- (void)removeHost:(TemporaryHost *)host {
    // GP v2.5 (A-62): all state mutated here is main-queue state —
    // dispatch to main at entry when called from anywhere else.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self removeHost:host];
        });
        return;
    }
    // Audit D-06: delete from the database FIRST. The
    // old order removed the host in memory regardless,
    // so a failed delete silently resurrected the PC on
    // next launch. On failure nothing has changed yet
    // and the user can retry.
    DataManager *dataMan = [[DataManager alloc] init];
    if (![dataMan removeHost:host]) {
        Log(LOG_E, @"GameParks: could not remove host %@", host.name);
        [self postHostInfoError:host
                        message:@"GameParks couldn't remove this PC from the phone's storage. Try again."];
        [self postHostsChanged];
        return;
    }
    // Audit D-02: snapshot the globals into the removed
    // PC's profile and clear the active key, before a
    // replacement selection switches profiles.
    [GPGroupCBridge hostProfileHostRemovedWithHost:host];
    // Audit D-07: explicit removal forgets the PC's
    // per-app state and profile too (see bridge).
    [GPGroupCBridge cleanupRemovedHostStateWithHost:host];
    // Audit-net V14: best-effort server-side unpair before
    // forgetting the host, so Sunshine stops trusting this
    // phone's certificate. Fire-and-forget on a background
    // queue (removal itself must not wait on a dead PC);
    // the remove alert tells the user to also remove the
    // phone in Sunshine if the PC was unreachable. The
    // snapshot carries only address/cert/UUID.
    if (host.serverCert.length > 0 && host.activeAddress.length > 0) {
        TemporaryHost *snapshot = [[TemporaryHost alloc] init];
        snapshot.activeAddress = host.activeAddress;
        snapshot.address = host.address;
        snapshot.httpsPort = host.httpsPort;
        snapshot.serverCert = host.serverCert;
        snapshot.uuid = host.uuid;
        snapshot.name = host.name;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            HttpManager *hMan = [[HttpManager alloc] initWithHost:snapshot];
            [hMan executeRequestSynchronously:
                [HttpRequest requestWithUrlRequest:[hMan newUnpairRequest]]];
        });
    }
    [_discMan removeHostFromDiscovery:host];
    // Review-11 B-L7: stop this host's box-art retrieval —
    // in-flight retrievers otherwise completed after removal
    // and their stale-write re-queue resurrected the host's
    // art and signature.
    [_assetManager stopRetrievingForHost:host];
    // A discovery poll save that landed between the
    // delete above and the discovery removal (before its
    // generation bump armed the worker rollback) may
    // have recreated the record: delete again
    // (idempotent). A save landing after the bump is
    // rolled back by the worker itself.
    if (![dataMan removeHost:host]) {
        Log(LOG_E, @"GameParks: second remove failed for %@", host.name);
        [self postHostInfoError:host
                        message:@"GameParks couldn't fully remove this PC from the phone's storage. It may reappear; remove it again if it does."];
    }
    NSMutableArray<TemporaryHost *> *remaining = [_hosts mutableCopy];
    [remaining removeObject:host];
    _hosts = [remaining copy];
    // Review-4 B-L1: identity, or a non-empty UUID match — a
    // nil/empty UUID must not leave a removed host selected
    // (nor clear a different nil-UUID host's selection).
    BOOL removedWasSelected = _selectedHost == host
        || (host.uuid.length > 0 && [_selectedHost.uuid isEqualToString:host.uuid]);
    if (removedWasSelected) {
        _selectedHost = nil;
        // Round-32: forget the stored choice only when the
        // removed PC IS the stored choice. Removing a
        // fallback selection used to clear a stored absent
        // PC's choice (and the replacement then persisted
        // over it).
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSString *storedUUID = [defaults stringForKey:@"GPSelectedHostUUIDV1"];
        NSString *storedKey = [defaults stringForKey:@"GPSelectedHostKeyV1"];
        BOOL removedWasStored =
            (host.uuid.length > 0
                && [storedUUID isEqualToString:host.uuid])
            || (storedKey.length > 0
                && ([[self hostKeyForHost:host] isEqualToString:storedKey]
                    || [[self gpAliasKeysForHost:host]
                        containsObject:storedKey]));
        if (removedWasStored) {
            [defaults removeObjectForKey:@"GPSelectedHostUUIDV1"];
            [defaults removeObjectForKey:@"GPSelectedHostKeyV1"];
        }
    } else if (host.uuid.length > 0
               && [[[NSUserDefaults standardUserDefaults]
                    stringForKey:@"GPSelectedHostUUIDV1"] isEqualToString:host.uuid]) {
        [[NSUserDefaults standardUserDefaults]
            removeObjectForKey:@"GPSelectedHostUUIDV1"];
    }
    // Round-32: clear state under the stable key and every
    // alias form, not only the UUID.
    NSMutableArray<NSString *> *removedKeys =
        [NSMutableArray arrayWithObject:[self hostKeyForHost:host]];
    [removedKeys addObjectsFromArray:[self gpAliasKeysForHost:host]];
    if (host.uuid.length > 0) {
        [removedKeys addObject:host.uuid];
    }
    for (NSString *key in removedKeys) {
        [_appListErrors removeObjectForKey:key];
        [_pingSamplesMs removeObjectForKey:key];
        [_pingSampleDates removeObjectForKey:key];
        @synchronized (_lastOnlineProofAt) {
            [_lastOnlineProofAt removeObjectForKey:key];
        }
    }
    if (_pairingHost != nil
        && (_pairingHost == host
            || (host.uuid.length > 0 && [_pairingHost.uuid isEqualToString:host.uuid]))) {
        _pairingHost = nil;
        _pairingPINWindowEnd = nil; // GP v2.7 (C-15)
        _pairingGeneration += 1;
        [_currentPairManager cancel];
        _currentPairManager = nil;
        _pairingInProgress = NO;
        // Removing the pairing host is a pairing exit like
        // any other: pairing stopped discovery outright, so
        // restart it (guarded — not in the background, not
        // under a stream) or discovery stayed stopped until
        // the next foreground/stream transition.
        [self restartDiscoveryAfterPairingExit];
    }
    // Invalidate any in-flight activation/fetch for this host (A-55).
    [self bumpGenerationForHostKey:[self hostKeyForHost:host]];
    // GP v2.6 (B-25): also drop the host's coalescing keys and any
    // pending asset-refresh reference. The sets otherwise drain
    // only via the in-flight operations themselves, so a host
    // re-added under the same UUID was silently un-activatable
    // until the stale (now generation-dead) work happened to end.
    NSString *removedKey = [self hostKeyForHost:host];
    @synchronized (_activationInFlight) {
        [_activationInFlight removeObjectForKey:removedKey];
    }
    @synchronized (_fetchInFlight) {
        [_fetchInFlight removeObjectForKey:removedKey];
    }
    if (_assetRefreshHost != nil
        && (_assetRefreshHost == host
            || (host.uuid.length > 0 && [_assetRefreshHost.uuid isEqualToString:host.uuid]))) {
        _assetRefreshHost = nil;
    }
    // GP v2.7 (C-25): the host is gone from _hosts at this point —
    // prune its box-art signature entry (and any other removed
    // hosts') by handing the manager the UUIDs that remain.
    NSMutableSet<NSString *> *remainingUUIDs = [NSMutableSet set];
    for (TemporaryHost *remainingHost in _hosts) {
        if (remainingHost.uuid.length > 0) {
            [remainingUUIDs addObject:remainingHost.uuid];
        }
    }
    [_assetManager pruneBoxArtSignaturesKeepingUUIDs:remainingUUIDs];
    // Round-31: removing the selected PC left the selection
    // nil while the screens rendered the first remaining PC
    // — a host that was never selected or activated, so its
    // state/app list never refreshed. Reselect the first
    // remaining PC (the one the screens render) and
    // activate it, so selection, rendering and activation
    // agree again.
    TemporaryHost *replacement = removedWasSelected
        ? _hosts.firstObject : nil;
    if (replacement != nil) {
        // Round-32: a removal replacement is a fallback —
        // it must not persist over a stored absent choice.
        [self setSelectedHostInternal:replacement fallbackAware:YES];
    }
    [self postHostsChanged];
    if (replacement != nil && !_streamActive && !_pairingInProgress) {
        [self activateHost:replacement userInitiated:NO
              skipFastPath:NO mayPair:NO];
    }
}

- (void)addHostAtAddress:(NSString *)address
              completion:(void (^)(BOOL, NSString *))completion {
    // Review-26: host generations as the add started. A
    // removal landing while discoverHost probes (or before
    // the main-queue block below runs) bumps the host's
    // generation; persisting/selecting then would
    // resurrect a PC the user just removed. A removal
    // completed before the add is in the snapshot and
    // does not block this deliberate re-add.
    NSDictionary<NSString *, NSNumber *> *generationsAtStart;
    @synchronized (_hostGenerations) {
        generationsAtStart = [_hostGenerations copy];
    }
    // Same add-start moment for DiscoveryManager's removal
    // generations (the sweep-start variant): a removal
    // landing after the tap but before the probe starts on
    // the queue below must not be re-queued by discoverHost
    // for updateAllHosts to re-list, even though the
    // generation check in the callback blocks persisting it.
    NSDictionary<NSString *, NSNumber *> *removalGenerationsAtStart =
        [_discMan gpRemovalGenerationsSnapshot];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        [self->_discMan discoverHost:address withCallback:^(TemporaryHost *host, NSString *error) {
            if (host != nil && host.uuid.length == 0) {
                // Review-13 B-L3: never report success for a
                // host that cannot be persisted/matched.
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(NO, @"That address answered, but didn't identify itself as a Sunshine PC. Check Sunshine is running there, then try again.");
                });
            }
            else if (host != nil) {
                // Review-26: the already-known case arrives
                // as host + @"Host information updated"
                // (discoverHost merged into the known host).
                // It takes the same persist/list/select/post
                // path as a new host — it used to report
                // success while selecting and publishing
                // nothing, so re-adding a known PC by
                // address appeared to do nothing.
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSString *hostKey = [self hostKeyForHost:host];
                    // Review-27: a moved generation blocks the
                    // add only while the host is absent. If it
                    // was removed AND re-added during the probe
                    // it is present again, and failing this
                    // deliberate add (or persisting the probe's
                    // stale instance over the re-add) is wrong —
                    // persist/select the present instance, the
                    // same refinement discoverHost already makes
                    // for its queue merge.
                    TemporaryHost *present =
                        [self hostWithUUID:host.uuid];
                    if (present == nil
                        && [self generationForHostKey:hostKey]
                            != [generationsAtStart[hostKey] unsignedIntegerValue]) {
                        completion(NO, @"That PC was removed while it was being added.");
                        return;
                    }
                    // Paired-host relocation (network
                    // worker): re-adding a known paired/
                    // pinned PC by a new address arrives as
                    // @"Host information updated" from an
                    // unauthenticated probe. Adopt the new
                    // activeAddress in memory only and do
                    // NOT persist it yet — authenticate
                    // before persist. The repoll below runs
                    // the discovery worker's authenticated
                    // round trip, which is what may persist
                    // the relocated address.
                    BOOL knownProtectedUpdate =
                        [error isEqualToString:@"Host information updated"]
                        && (host.serverCert.length > 0
                            || host.pairState == PairStatePaired);
                    if (present != nil && present != host
                        && host.activeAddress.length > 0) {
                        present.activeAddress = host.activeAddress;
                    }
                    if (!knownProtectedUpdate) {
                        // GP: persist now; upstream relies on
                        // the discovery worker's next poll to
                        // save it.
                        DataManager *dataMan = [[DataManager alloc] init];
                        if (![dataMan updateHost:present ?: host]) {
                            // D-06: do not list/select/report
                            // success for a PC that was not
                            // saved.
                            completion(NO, @"Found the PC, but GameParks couldn't save it on this phone. Try again.");
                            return;
                        }
                    }
                    if (present == nil) {
                        NSMutableArray<TemporaryHost *> *merged = [self->_hosts mutableCopy];
                        [merged addObject:host];
                        self->_hosts = [self sortedHosts:merged];
                    }
                    // GP v2.6 (A-55): route through the helper so
                    // focusing the newly added host supersedes any
                    // in-flight work for the previously selected one.
                    [self setSelectedHostInternal:present ?: host];
                    [self postHostsChanged];
                    completion(YES, nil);
                    if (knownProtectedUpdate
                        && [self->_discMan respondsToSelector:
                                @selector(repollHostIfNotPaused:)]) {
                        [self->_discMan repollHostIfNotPaused:present ?: host];
                    }
                });
            }
            else if ([error isEqualToString:@"Discovery superseded"]) {
                // Review-26: removed during the probe.
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(NO, @"That PC was removed while it was being added.");
                });
            }
            else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(NO, error ?: @"PC not found at that address.");
                });
            }
        } shouldAddToDiscovery:nil
          removalGenerationsAtStart:removalGenerationsAtStart];
    });
}

#pragma mark - Running app & quit (upstream: findRunningApp + quit flow)

- (TemporaryApp *)runningAppForHost:(TemporaryHost *)host {
    for (TemporaryApp *app in host.appList) {
        if ([app.id isEqualToString:host.currentGame]) {
            return app;
        }
    }
    return nil;
}

- (void)quitApp:(TemporaryApp *)app
         onHost:(TemporaryHost *)host
     completion:(void (^)(BOOL))completion {
    [self quitApp:app onHost:host launchGeneration:nil completion:completion];
}

// Review-4 B-M2: the delayed end-session quit carries its
// launch generation into the quit path and rechecks it (and
// _streamActive) immediately before the quit HTTP request —
// the check at scheduling time left a window where a relaunch
// could start and still be quit from under itself. A nil
// generation is the ordinary user-requested quit (no check).
- (void)quitApp:(TemporaryApp *)app
         onHost:(TemporaryHost *)host
launchGeneration:(NSNumber *)launchGeneration
     completion:(void (^)(BOOL))completion {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (launchGeneration != nil
            && (self->_streamActive
                || self->_gpLaunchGeneration != launchGeneration.unsignedIntegerValue)) {
            Log(LOG_I, @"GameParks: delayed end-session quit superseded by a new launch; not quitting");
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO);
            });
            return;
        }
        // Snapshotted with the HttpManager's pinned cert,
        // before any request (as in activation): whether
        // this is a protected host must describe the moment
        // the quit started, so a re-pair signal landing
        // mid-quit cannot downgrade the post-quit
        // verification below to trusting plain HTTP.
        BOOL protectedHost = host.serverCert.length > 0
            || host.pairState == PairStatePaired;
        HttpManager *hMan = [[HttpManager alloc] initWithHost:host];
        HttpResponse *quitResponse = [[HttpResponse alloc] init];
        HttpRequest *quitRequest = [HttpRequest requestForResponse:quitResponse
                                                   withUrlRequest:[hMan newQuitAppRequest]];

        // Review-6: recheck immediately before the request, not
        // only at this block's start — a relaunch beginning in
        // between must not be quit from under itself.
        if (launchGeneration != nil
            && (self->_streamActive
                || self->_gpLaunchGeneration != launchGeneration.unsignedIntegerValue)) {
            Log(LOG_I, @"GameParks: delayed end-session quit superseded by a new launch; not quitting");
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO);
            });
            return;
        }

        // Exempt this host from discovery while handling the quit.
        [self->_discMan pauseDiscoveryForHost:host];
        [hMan executeRequestSynchronously:quitRequest];
        if (quitResponse.statusCode == 200) {
            // Tag the verifying serverinfo by how it was
            // obtained, exactly as activation does: the old
            // single request carried an HTTP fallback (401 /
            // cert-trust), and its unauthenticated answer
            // both verified the quit and was populated (and
            // later persisted) like an authenticated one —
            // an impersonator at the address reporting the
            // known UUID and a non-busy state could fake a
            // successful quit and rewrite the known paired
            // host. Now the two are separate explicit
            // requests with no HttpManager fallback: HTTP is
            // probed only when pinned HTTPS definitively
            // refuses us, and its answer stays tagged
            // unauthenticated. Certless/unpaired hosts verify
            // over plain HTTP as before.
            ServerInfoResponse *serverInfoResp = [[ServerInfoResponse alloc] init];
            NSURLRequest *primaryRequest = [hMan newServerInfoRequest:false];
            BOOL authenticated =
                [primaryRequest.URL.scheme isEqualToString:@"https"];
            [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp
                                                              withUrlRequest:primaryRequest]];
            if (authenticated && ![serverInfoResp isStatusOk]
                && (serverInfoResp.statusCode == 401
                    || serverInfoResp.statusCode
                        == NSURLErrorServerCertificateUntrusted)) {
                // Pinned HTTPS refused us: one explicit
                // unauthenticated HTTP probe, as the old
                // fallback did — but tagged, never mistaken
                // for HTTPS.
                authenticated = NO;
                serverInfoResp = [[ServerInfoResponse alloc] init];
                [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp
                                                                  withUrlRequest:[hMan newHttpServerInfoRequest]]];
            }
            // Review-26: the verifying serverinfo must be
            // THIS host's — a different PC answering at the
            // address neither proves the quit nor gets to
            // populate the known host.
            if (![serverInfoResp isStatusOk]
                || ![serverInfoResp gpIsForHostUUID:host.uuid]) {
                // On newer host versions, the quit request succeeds even though the app doesn't
                // really quit if another client tries to kill your app. Patch the response to
                // look like an error in that case, so the UI behaves (upstream's reasoning).
                quitResponse.statusCode = 599;
            }
            else if (!authenticated && protectedHost) {
                // Unauthenticated HTTP answering with the
                // known UUID: re-pair signal only, exactly
                // as in activation — nothing is populated
                // (so nothing from this answer is later
                // persisted) and the claimed state is not
                // adopted. It also cannot verify the quit:
                // patch to the same failure as an unverified
                // quit above, so success/currentGame are
                // not claimed on an impersonator's word.
                Log(LOG_W, @"Unauthenticated serverinfo for known paired host %@; signalling re-pair only, quit unverified", host.uuid);
                host.pairState = PairStateUnpaired;
                quitResponse.statusCode = 599;
            }
            else if ([[serverInfoResp getStringTag:@"state"] hasSuffix:@"_SERVER_BUSY"]) {
                quitResponse.statusCode = 599;
            }
            else {
                // Authenticated pinned-HTTPS answer, or a
                // certless/unpaired host's HTTP answer:
                // verified, update the host as before.
                [serverInfoResp populateHost:host];
            }
        }
        [self->_discMan resumeDiscoveryForHost:host];

        BOOL success = (quitResponse.statusCode == 200);
        if (success) {
            host.currentGame = @"0";
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self postHostsChanged];
            completion(success);
        });
    });
}

#pragma mark - Stream launch (upstream: prepareToStreamApp: + createStreamFrame segue)

- (UIViewController *)streamViewControllerForApp:(TemporaryApp *)app {
    _gpLaunchGeneration += 1; // Review-3 B4 (also covers restart)
    StreamConfiguration *config = [self streamConfigForApp:app];
    if (config == nil) {
        return nil;
    }
    NSString *storyboardName = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad)
        ? @"iPad" : @"iPhone";
    UIStoryboard *storyboard = [UIStoryboard storyboardWithName:storyboardName bundle:nil];
    StreamFrameViewController *streamFrame =
        [storyboard instantiateViewControllerWithIdentifier:@"streamFrame"];
    // The one assignment upstream's prepareForSegue: performs.
    streamFrame.streamConfig = config;
    return streamFrame;
}

/// GameParks v2.11: find the host/app a live configuration names
/// and rebuild through the launch path above. The certificate is
/// the host identity (addresses change; the cert is what pairing
/// pinned). The app object gets its host assigned first, exactly
/// like GPConnecting does before building a configuration.
- (UIViewController *)streamViewControllerForRestartOfConfig:(StreamConfiguration *)config {
    if (config == nil || config.serverCert == nil || config.appID == nil) {
        return nil;
    }
    for (TemporaryHost *host in self.hosts) {
        if (host.serverCert == nil || ![host.serverCert isEqual:config.serverCert]) {
            continue;
        }
        TemporaryApp *app = [self gpAppForConfig:config onHost:host];
        if (app != nil) {
            app.host = host;
            return [self streamViewControllerForApp:app];
        }
        // The cert matched but the app is not in this host's list:
        // no other host can be the right one.
        return nil;
    }
    return nil;
}

/// Round-32: the app a live config names, matched by id
/// AND name — Sunshine reusing an id for a different game
/// must not restart (or quit) that game as if it were the
/// streaming one. Names compare trimmed; an empty config
/// name only matches an empty app name.
- (TemporaryApp *)gpAppForConfig:(StreamConfiguration *)config
                          onHost:(TemporaryHost *)host {
    NSString *configName = [config.appName
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    for (TemporaryApp *app in host.appList) {
        if (app.id.length == 0
            || ![app.id isEqualToString:config.appID]) {
            continue;
        }
        NSString *appName = [app.name
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        if ([appName isEqualToString:configName]) {
            return app;
        }
    }
    return nil;
}

/// GameParks v2.16: see the header for why this exists.
/// GameParks v2.17: the quit is no longer sent immediately. The
/// caller is leaving the stream, and its pop restarts discovery —
/// that first poll should meet a host that is simply idle. v2.16
/// sent the quit at once: quitApp: had the host paused while
/// discovery restarted, so startDiscovery skipped it, and the one
/// poll left ran while the host was still ending the session.
/// When that poll missed, nothing ever polled again (workers are
/// one-shot; there is no periodic re-poll) and Home showed the PC
/// offline. So: wait a beat, let the restart land, then quit —
/// and poll once more after the quit, when the host has settled.
- (void)endSessionForConfig:(StreamConfiguration *)config {
    if (config == nil || config.serverCert == nil || config.appID == nil) {
        return;
    }
    NSUInteger gpGeneration = _gpLaunchGeneration;
    // Audit H2: assert a background task at End Stream time
    // so locking/backgrounding the phone inside the 1 s
    // delay (or mid-quit HTTP) cannot suspend the app before
    // the quit is sent and leave the host session running.
    // Ended exactly once — on supersede, on no host/app
    // match, in the quit completion, or by the expiration
    // handler if iOS runs out of patience first.
    NSObject *gpBgLock = [[NSObject alloc] init];
    __block UIBackgroundTaskIdentifier gpBgTask = UIBackgroundTaskInvalid;
    void (^gpEndBgTask)(void) = ^{
        UIBackgroundTaskIdentifier task;
        @synchronized (gpBgLock) {
            task = gpBgTask;
            gpBgTask = UIBackgroundTaskInvalid;
        }
        if (task != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:task];
        }
    };
    gpBgTask = [[UIApplication sharedApplication]
        beginBackgroundTaskWithName:@"End stream quit"
                  expirationHandler:^{
                      Log(LOG_W, @"GameParks: end-stream quit background time expired");
                      gpEndBgTask();
                  }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // A new stream starting within the beat means the user
        // changed their mind — never quit from under it. The
        // generation covers a launch still in Connecting, before
        // noteStreamStarted sets _streamActive (Review-3 B4).
        if (self->_streamActive || self->_gpLaunchGeneration != gpGeneration) {
            gpEndBgTask();
            return;
        }
        [self gpEndSessionForConfigNow:config
                            generation:gpGeneration
                     endBackgroundTask:gpEndBgTask];
    });
}

/// Resolve the config's host/app (the restart lookup's rules) and
/// send the quit. Runs on a background queue; quitApp: does its
/// own HTTP there and calls back on the main queue.
- (void)gpEndSessionForConfigNow:(StreamConfiguration *)config
                      generation:(NSUInteger)generation
               endBackgroundTask:(void (^)(void))endBackgroundTask {
    for (TemporaryHost *host in self.hosts) {
        if (host.serverCert == nil || ![host.serverCert isEqual:config.serverCert]) {
            continue;
        }
        TemporaryApp *matchedApp = [self gpAppForConfig:config
                                                 onHost:host];
        if (matchedApp != nil) {
            TemporaryApp *app = matchedApp;
            app.host = host;
            // Review-4 B-M2: generation travels into the quit
            // path for the final recheck before the request.
            [self quitApp:app onHost:host launchGeneration:@(generation) completion:^(BOOL success) {
                Log(LOG_I, @"GameParks: end-session request for %@ %@", app.name, success ? @"succeeded" : @"did not complete");
                // Poll once more, a few seconds on, when the
                // host has finished ending the session — so
                // Home's online state is set by a poll that met
                // a settled host. Review-16 L4: pauses are
                // refcounted, so this unpaired kick must not
                // use resumeDiscoveryForHost: — it would
                // balance (and end) a pause another operation
                // took in the intervening seconds.
                TemporaryHost *hostToRepoll = host;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [self->_discMan repollHostIfNotPaused:hostToRepoll];
                });
                // Audit H2: the quit has completed (or been
                // superseded inside quitApp:); release the
                // background task asserted at End Stream.
                // The repoll above is discovery, not quit
                // protection, so it does not hold the task.
                if (endBackgroundTask != nil) {
                    endBackgroundTask();
                }
            }];
            return;
        }
        // The cert matched but the app is not in this host's list:
        // no other host can be the right one.
        if (endBackgroundTask != nil) {
            endBackgroundTask();
        }
        return;
    }
    // No host matched the config's certificate: no quit
    // will be sent, so release the background task.
    if (endBackgroundTask != nil) {
        endBackgroundTask();
    }
}

/// v2.60 group C: certificate match, like the restart
/// lookup — addresses change, the pinned cert is the
/// host identity.
- (TemporaryHost *)hostForConfig:(StreamConfiguration *)config {
    if (config == nil || config.serverCert == nil) {
        return nil;
    }
    for (TemporaryHost *host in self.hosts) {
        if (host.serverCert != nil
            && [host.serverCert isEqual:config.serverCert]) {
            return host;
        }
    }
    return nil;
}

/// v2.60 group C: Copy from PC (Apollo clipboard read).
/// Fresh paired-HTTPS serverinfo first: the Permission
/// tag decides supported vs no-permission before the
/// clipboard endpoint is touched, and its absence is
/// stock Sunshine — reported honestly, never faked.
/// clipboard_read is PERM bit 17 (0x20000).
- (void)fetchClipboardTextFromHost:(TemporaryHost *)host
                        completion:(void (^)(GPClipboardResult,
                                             NSString *_Nullable,
                                             NSString *_Nullable))completion {
    if (completion == nil) {
        return;
    }
    if (host == nil || host.serverCert.length == 0
        || host.activeAddress.length == 0
        || host.pairState != PairStatePaired) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(GPClipboardResultFailed, nil,
                       @"This phone isn't paired with the PC, so its clipboard can't be read.");
        });
        return;
    }
    NSString *hostUUID = [host.uuid copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        GPClipboardResult result = GPClipboardResultFailed;
        NSString *text = nil;
        NSString *message = nil;
        HttpManager *httpManager = [[HttpManager alloc] initWithHost:host];

        ServerInfoResponse *serverInfo = [[ServerInfoResponse alloc] init];
        [httpManager executeRequestSynchronously:
            [HttpRequest requestForResponse:serverInfo
                             withUrlRequest:[httpManager newServerInfoRequest:NO]]];
        if (![serverInfo isStatusOk]
            || ![serverInfo gpIsForHostUUID:hostUUID]) {
            message = @"The PC didn't answer, so its clipboard couldn't be read. Check the PC and your Wi-Fi, then try again.";
        } else {
            // Keep the host's Apollo view fresh for the
            // Power menu too. Audit R-24: host objects are
            // main-thread state — populate there, not on
            // this background queue. Enqueued before the
            // completion below, so it lands first.
            dispatch_async(dispatch_get_main_queue(), ^{
                [serverInfo populateHost:host];
            });
            NSNumber *permission = [serverInfo gpApolloPermission];
            if (permission == nil) {
                result = GPClipboardResultNotSupported;
                message = @"Copy from PC needs Apollo on the PC — stock Sunshine doesn't share its clipboard. Paste clipboard (phone to PC) still works.";
            } else if ((permission.unsignedIntValue & 0x20000) == 0) {
                result = GPClipboardResultNoPermission;
                message = @"Apollo hasn't given this phone clipboard-read permission. On the PC, open Apollo's web UI, find this device under paired clients, and grant it the clipboard permission.";
            } else {
                GPClipboardResponse *clipboard = [[GPClipboardResponse alloc] init];
                [httpManager executeRequestSynchronously:
                    [HttpRequest requestForResponse:clipboard
                                     withUrlRequest:[httpManager newClipboardRequest]]];
                if (clipboard.statusCode == 403) {
                    result = GPClipboardResultNoPermission;
                    message = @"Apollo refused clipboard access for this phone. Grant this device the clipboard permission in Apollo's web UI on the PC.";
                } else if (clipboard.statusCode == 404) {
                    result = GPClipboardResultNotSupported;
                    message = @"This PC's server software doesn't offer clipboard copy. Paste clipboard (phone to PC) still works.";
                } else if (clipboard.statusCode != 200) {
                    message = @"The PC couldn't send its clipboard. Try again in a moment.";
                } else if (clipboard.data.length == 0) {
                    result = GPClipboardResultEmpty;
                    message = @"The PC's clipboard is empty — copy something on the PC first.";
                } else if (clipboard.data.length > 256 * 1024) {
                    message = @"The PC's clipboard is too large to copy here (over 256 KB of text).";
                } else {
                    NSString *decoded = [[NSString alloc]
                        initWithData:clipboard.data
                            encoding:NSUTF8StringEncoding];
                    // Validate: real text only — NUL and
                    // other controls (bar tab/newline/CR)
                    // mean the body wasn't clipboard text.
                    BOOL valid = decoded != nil;
                    if (valid) {
                        NSMutableCharacterSet *bad =
                            [[NSCharacterSet controlCharacterSet] mutableCopy];
                        [bad removeCharactersInString:@"\t\n\r"];
                        valid = [decoded rangeOfCharacterFromSet:bad].location
                            == NSNotFound;
                    }
                    if (!valid) {
                        message = @"The PC sent something that isn't text, so nothing was copied.";
                    } else if (decoded.length == 0) {
                        result = GPClipboardResultEmpty;
                        message = @"The PC's clipboard is empty — copy something on the PC first.";
                    } else {
                        result = GPClipboardResultSuccess;
                        text = decoded;
                    }
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(result, text, message);
        });
    });
}

/// Upstream prepareToStreamApp:, verbatim apart from building and
/// returning a local configuration instead of setting an ivar.
- (StreamConfiguration *)streamConfigForApp:(TemporaryApp *)app {
    // Review-13 B-M1: no cert / address / app id, no stream —
    // a nil cert config streamed with unverified TLS.
    if (app.host == nil || app.host.serverCert.length == 0
        || app.host.activeAddress.length == 0 || app.id.length == 0) {
        return nil;
    }
    // GP v2.6 (B-28): a missing settings record must fail the
    // build, not produce a zero-valued config via nil-messaging
    // (0x0, 0 fps, 0 kbps) that sails past the caller's nil check
    // and fails down in the engine with no GameParks message.
    DataManager *settingsMan = [[DataManager alloc] init];
    TemporarySettings *streamSettings = [settingsMan getSettings];
    if (streamSettings == nil) {
        return nil;
    }
    StreamConfiguration *streamConfig = [[StreamConfiguration alloc] init];
    streamConfig.host = app.host.activeAddress;
    streamConfig.httpsPort = app.host.httpsPort;
    streamConfig.appID = app.id;
    streamConfig.appName = app.name;
    streamConfig.serverCert = app.host.serverCert;

    // v2.60 group C: per-game override (bitrate /
    // resolution / frame rate / layout for this game
    // only). The bridge also publishes the transient
    // active-stream keys (panel edits + layout) and
    // clears them when this game has no override, so the
    // globals rule exactly as before. Values are
    // re-validated here — the store is user defaults,
    // not a trusted source.
    NSDictionary<NSString *, NSNumber *> *perGame =
        [GPGroupCBridge perGameOverrideWithHost:app.host app:app];
    NSNumber *perGameFps = perGame[@"fps"];
    NSNumber *perGameWidth = perGame[@"width"];
    NSNumber *perGameHeight = perGame[@"height"];
    NSNumber *perGameBitrate = perGame[@"bitrateKbps"];

    // streamSettings was fetched (and nil-checked) at the top —
    // GP v2.6 (B-28).
    streamConfig.frameRate = (perGameFps != nil
        && perGameFps.intValue >= 1 && perGameFps.intValue <= 240)
        ? perGameFps.intValue
        : [streamSettings.framerate intValue];
    if (@available(iOS 10.3, *)) {
        // Don't stream more FPS than the display can show
        if (streamConfig.frameRate > [UIScreen mainScreen].maximumFramesPerSecond) {
            streamConfig.frameRate = (int)[UIScreen mainScreen].maximumFramesPerSecond;
            Log(LOG_W, @"Clamping FPS to maximum refresh rate: %d", streamConfig.frameRate);
        }
    }

    if (perGameWidth != nil && perGameHeight != nil
        && perGameWidth.intValue >= 320 && perGameWidth.intValue <= 7680
        && perGameHeight.intValue >= 240 && perGameHeight.intValue <= 4320) {
        streamConfig.width = perGameWidth.intValue;
        streamConfig.height = perGameHeight.intValue;
    } else {
        streamConfig.height = [streamSettings.height intValue];
        streamConfig.width = [streamSettings.width intValue];
    }
#if TARGET_OS_TV
    // Don't allow streaming 4K on the Apple TV HD
    struct utsname systemInfo;
    uname(&systemInfo);
    if (strcmp(systemInfo.machine, "AppleTV5,3") == 0 && streamConfig.height >= 2160) {
        Log(LOG_W, @"4K streaming not supported on Apple TV HD");
        streamConfig.width = 1920;
        streamConfig.height = 1080;
    }
#endif

    streamConfig.bitRate = (perGameBitrate != nil
        && perGameBitrate.intValue >= 1000
        && perGameBitrate.intValue <= 200000)
        ? perGameBitrate.intValue
        : [streamSettings.bitrate intValue];
    streamConfig.optimizeGameSettings = streamSettings.optimizeGames;
    streamConfig.playAudioOnPC = streamSettings.playAudioOnPC;
    streamConfig.useFramePacing = streamSettings.useFramePacing;
    // Audit IN-23/IN-35: per-game swap/multi win over the
    // globals here, BEFORE the gamepad mask is computed,
    // so the mask reflects the resolved stream state.
    NSNumber *perGameSwap = perGame[@"swapABXY"];
    NSNumber *perGameMulti = perGame[@"multiController"];
    streamConfig.swapABXYButtons = perGameSwap != nil
        ? perGameSwap.boolValue : streamSettings.swapABXYButtons;

    // multiController must be set before calling getConnectedGamepadMask
    streamConfig.multiController = perGameMulti != nil
        ? perGameMulti.boolValue : streamSettings.multiController;
    streamConfig.gamepadMask = [ControllerSupport getConnectedGamepadMask:streamConfig];

    // Probe for supported channel configurations
    int physicalOutputChannels = (int)[AVAudioSession sharedInstance].maximumOutputNumberOfChannels;
    Log(LOG_I, @"Audio device supports %d channels", physicalOutputChannels);

    int numberOfChannels = MIN([streamSettings.audioConfig intValue], physicalOutputChannels);
    Log(LOG_I, @"Selected number of audio channels %d", numberOfChannels);
    if (numberOfChannels >= 8) {
        streamConfig.audioConfiguration = AUDIO_CONFIGURATION_71_SURROUND;
    }
    else if (numberOfChannels >= 6) {
        streamConfig.audioConfiguration = AUDIO_CONFIGURATION_51_SURROUND;
    }
    else {
        streamConfig.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    }

    streamConfig.serverCodecModeSupport = app.host.serverCodecModeSupport;

    switch (streamSettings.preferredCodec) {
        case CODEC_PREF_AV1:
#if defined(__IPHONE_16_0) || defined(__TVOS_16_0)
            if (VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) {
                streamConfig.supportedVideoFormats |= VIDEO_FORMAT_AV1_MAIN8;
            }
#endif
            // Fall-through

        case CODEC_PREF_AUTO:
        case CODEC_PREF_HEVC:
        default: // Review-4 B-L2: an exotic stored pref gets Auto's formats, not none
            if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
                streamConfig.supportedVideoFormats |= VIDEO_FORMAT_H265;
            }
            // Fall-through

        case CODEC_PREF_H264:
            streamConfig.supportedVideoFormats |= VIDEO_FORMAT_H264;
            break;
    }

    // HEVC is supported if the user wants it (or it's required by the chosen resolution) and the SoC supports it
    if ((streamConfig.width > 4096 || streamConfig.height > 4096 || streamSettings.enableHdr) && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
        streamConfig.supportedVideoFormats |= VIDEO_FORMAT_H265;

        // HEVC Main10 is supported if the user wants it and the display supports it
        if (streamSettings.enableHdr && (AVPlayer.availableHDRModes & AVPlayerHDRModeHDR10) != 0) {
            streamConfig.supportedVideoFormats |= VIDEO_FORMAT_H265_MAIN10;
        }
    }

#if defined(__IPHONE_16_0) || defined(__TVOS_16_0)
    // Add the AV1 Main10 format if AV1 and HDR are both enabled and supported
    if ((streamConfig.supportedVideoFormats & VIDEO_FORMAT_MASK_AV1) && streamSettings.enableHdr &&
        VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) && (AVPlayer.availableHDRModes & AVPlayerHDRModeHDR10) != 0) {
        streamConfig.supportedVideoFormats |= VIDEO_FORMAT_AV1_MAIN10;
    }
#endif

    return streamConfig;
}

- (void)noteLaunchBegan {
    _gpLaunchGeneration += 1;
    // v2.68: Connecting is up — stand background network
    // work down NOW, not at the stream push. The subnet
    // sweep is cancelled outright (one-shot; the next
    // foreground/stream-end scan retries on the usual
    // cadence, and cancel clears the throttle stamp), and
    // box-art retrieval suspends + stops so a bulk cover
    // download cannot run through Connecting or tail into
    // the stream. Steady discovery deliberately keeps
    // running until noteStreamStarted: Connecting's online
    // wait can still need it to relocate a PC whose address
    // moved, and stopping it here would need a restore on
    // every cancel/failure path. Activation's own
    // server-info probes (the wait's engine) are untouched;
    // only its app-list/box-art tail defers via the gate.
    _launchActive = YES;
    [self cancelScanSynchronously];
    [_assetManager setRetrievalSuspended:YES];
    [_assetManager stopRetrieving];
}

/// v2.68: Connecting went away without launching. Clears
/// the launch latch and runs what the gate deferred. While
/// a stream is active this is the stream push's own
/// disappear — the stream-end path owns the drain, so
/// no-op. Idempotent when no launch was up.
- (void)noteLaunchEnded {
    if (_streamActive || !_launchActive) {
        return;
    }
    _launchActive = NO;
    [_assetManager setRetrievalSuspended:NO];
    [self gpDrainDeferredRefreshes];
}

- (void)noteStreamStarted {
    // Audit L7: session state is main-confined by design;
    // every caller is a UI/navigation path.
    NSAssert([NSThread isMainThread], @"GPSessionController is main-confined");
    _gpLaunchGeneration += 1;
    _streamActive = YES;
    _launchActive = NO; // v2.68: stream latch supersedes launch
    [_discMan stopDiscovery];
    [self cancelScanSynchronously];
    // Audit M8: box-art retrieval/decode stand down and
    // the decoded cache sheds for the stream.
    // v2.68: suspension too (already on from Connecting in
    // the normal path; this covers launches that reach the
    // stream without it, e.g. restart-to-apply).
    [_assetManager setRetrievalSuspended:YES];
    [_assetManager stopRetrieving];
    [GPGroupCBridge suspendBoxArtForStream];
}

- (void)noteStreamEnded {
    // Review-3 B2: only on an actual stream transition — the
    // navigation delegate also fires this when the root first
    // shows, which must not restart discovery/scan/activation
    // (start already did), least of all under a pairing attempt.
    if (!_streamActive) {
        return;
    }
    _streamActive = NO;
    _launchActive = NO; // v2.68: push-failure rollback path too
    // v2.68: retrieval may resume. Cleared before the
    // pairing/background exits below so the suspension can
    // never stick; the manager's drain itself is
    // foreground-only, and the session drain at the end of
    // this method (or foregrounding) runs the rest.
    [_assetManager setRetrievalSuspended:NO];
    // Audit D-22: transient active-stream keys die with
    // the stream — a stale per-game layout/opacity/touch
    // must never leak into the next stream or the
    // Settings preview. (Launch republishes them.)
    NSUserDefaults *gpDefaults = [NSUserDefaults standardUserDefaults];
    for (NSString *key in @[@"GPActiveStreamAppKey",
                            @"GPActiveStreamLayout",
                            @"GPActiveStreamOpacity",
                            @"GPActiveStreamSize",
                            @"GPActiveStreamPositions",
                            @"GPActiveStreamOscLevel",
                            @"GPActiveStreamTouchAbsolute"]) {
        [gpDefaults removeObjectForKey:key];
    }
    [GPGroupCBridge resumeBoxArtAfterStream]; // Audit M8
    if (_pairingInProgress) {
        return;
    }
    // Review-4 B-L5: a stream ending into the background must
    // not restart discovery/scan/activation there;
    // appDidBecomeActive runs the same refresh on return.
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        return;
    }
    // Upstream beginForegroundRefresh.
    [_discMan resetDiscoveryState];
    [_discMan startDiscovery];
    [self scanLocalNetworkForce:NO];
    if (_selectedHost != nil && _selectedHost.pairState == PairStatePaired) {
        // skipFastPath: upstream deliberately re-fetches server info
        // after streaming so the current-game state is correct.
        [self activateHost:_selectedHost userInitiated:NO skipFastPath:YES];
    }
    // v2.68: everything the launch/stream gate deferred
    // (app-list fetches, missing covers) runs now — after
    // the activation above so a deferred fetch for the
    // selected host coalesces with its chain.
    [self gpDrainDeferredRefreshes];
}

#pragma mark - Ping

- (NSInteger)lastPingMsForHost:(TemporaryHost *)host {
    // Round-31: a ping never expired and was shown for an
    // offline/unknown PC (and labelled Home for a remote
    // one — the labels are fixed at the call sites). Only
    // an online host with a sample inside the window has
    // a ping to show.
    if (host == nil || host.state != StateOnline) {
        return -1;
    }
    // Round-32: stable host key — UUID-less hosts have a
    // ping, and a host that gained a UUID keeps its samples
    // via alias migration at activation/fetch entry.
    NSString *pingKey = [self hostKeyForHost:host];
    NSMutableArray<NSNumber *> *samples =
        [NSMutableArray arrayWithArray:_pingSamplesMs[pingKey] ?: @[]];
    NSMutableArray<NSDate *> *sampleDates =
        [NSMutableArray arrayWithArray:_pingSampleDates[pingKey] ?: @[]];
    if (samples.count == 0 || sampleDates.count != samples.count) {
        return -1;
    }
    NSDate *pingCutoff = [NSDate dateWithTimeIntervalSinceNow:-120];
    while (sampleDates.count > 0
           && [sampleDates.firstObject compare:pingCutoff] == NSOrderedAscending) {
        [sampleDates removeObjectAtIndex:0];
        [samples removeObjectAtIndex:0];
    }
    _pingSamplesMs[pingKey] = samples;
    _pingSampleDates[pingKey] = sampleDates;
    if (samples.count == 0) {
        return -1;
    }
    NSInteger total = 0;
    for (NSNumber *sample in samples) {
        total += sample.integerValue;
    }
    return total / (NSInteger)samples.count;
}

#pragma mark - Connection diagnostics (safe-a)

- (void)runConnectionDiagnosticsForHost:(TemporaryHost *)host
                             completion:(void (^)(NSDictionary<NSString *, NSNumber *> * _Nullable,
                                                  NSString * _Nullable))completion {
    if (completion == nil) {
        return;
    }
    if (host == nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, @"No PC is selected yet. Add or select a PC first, then run the test again.");
        });
        return;
    }
    // v2.68: diagnostics are repeated probe traffic — they
    // never run under a launch/stream (the screen is covered
    // then anyway; this also stops a test started just
    // before a launch from probing through it, via the
    // in-loop check below).
    if ([self gpNetworkStandDownActive]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, @"The connection test can't run while a game is launching or streaming. Leave the stream, then run the test again.");
        });
        return;
    }
    // Snapshot identity/pairing facts up front: the host
    // object may be replaced or repopulated while the
    // probe runs, and the answers must be judged against
    // the PC the user tapped Test for.
    NSString *hostUUID = [host.uuid copy];
    BOOL protectedHost = host.serverCert.length > 0
        || host.pairState == PairStatePaired;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        HttpManager *hMan = [[HttpManager alloc] initWithHost:host];
        // Exempt this host from discovery while probing,
        // exactly as activation does; resumed on the one
        // exit path below.
        [self->_discMan pauseDiscoveryForHost:host];

        NSMutableArray<NSNumber *> *samplesMs = [NSMutableArray array];
        NSInteger attempts = 0;
        NSInteger failures = 0;
        BOOL identityMismatch = NO;
        BOOL refusedPairing = NO;
        NSString *lastStatusMessage = nil;
        const NSInteger maxAttempts = 8;
        BOOL stoppedForStream = NO; // v2.68
        for (NSInteger i = 0; i < maxAttempts; i++) {
            // v2.68: a launch/stream began mid-test — stop
            // probing; partial samples are discarded below
            // rather than reported as a full test.
            if ([self gpNetworkStandDownActive]) {
                stoppedForStream = YES;
                break;
            }
            if (i > 0) {
                [NSThread sleepForTimeInterval:0.1];
            }
            attempts++;
            // Request creation can itself do network work
            // (the HTTPS-port lookup), so it happens
            // BEFORE the timer starts; only the round
            // trip is measured. fastFail bounds each
            // attempt at the short timeout so an offline
            // PC fails the test in seconds, not minutes.
            NSURLRequest *request = [hMan newServerInfoRequest:true];
            if (request == nil) {
                failures++;
            } else {
                ServerInfoResponse *resp = [[ServerInfoResponse alloc] init];
                NSDate *start = [NSDate date];
                [hMan executeRequestSynchronously:
                    [HttpRequest requestForResponse:resp
                                     withUrlRequest:request]];
                NSTimeInterval elapsed = -[start timeIntervalSinceNow];
                if ([resp isStatusOk]
                    && [resp gpIsForHostUUID:hostUUID]) {
                    [samplesMs addObject:@(MAX(elapsed * 1000.0, 1.0))];
                } else {
                    failures++;
                    if ([resp isStatusOk]) {
                        identityMismatch = YES;
                    } else if (resp.statusCode == 401
                               || resp.statusCode
                                   == NSURLErrorServerCertificateUntrusted) {
                        refusedPairing = YES;
                    }
                    if (resp.statusMessage.length > 0) {
                        lastStatusMessage = resp.statusMessage;
                    }
                }
            }
            // A PC that has not answered three times in a
            // row is offline for this test's purposes —
            // stop instead of stacking up timeouts. (With
            // at least one success, all attempts run so
            // the loss share means something.)
            if (samplesMs.count == 0 && failures >= 3) {
                break;
            }
        }

        NSDictionary<NSString *, NSNumber *> *results = nil;
        NSString *errorMessage = nil;
        if (stoppedForStream) {
            errorMessage = @"The connection test stopped because a game started launching or streaming. Leave the stream, then run the test again.";
        } else if (samplesMs.count == 0) {
            if (identityMismatch) {
                errorMessage = @"That address now answers as a different PC. Remove this PC and add it again at its current address.";
            } else if (protectedHost && refusedPairing) {
                errorMessage = @"This PC refused the paired connection — it may have been unpaired or its certificate changed. Open the PC page and pair again, then run the test.";
            } else {
                errorMessage = @"This PC didn't answer. Check it's on, Sunshine is running, and this phone can reach it, then run the test again.";
                if (lastStatusMessage.length > 0) {
                    Log(LOG_W, @"Diagnostics probe failed: %@", lastStatusMessage);
                }
            }
        } else {
            double total = 0;
            double minMs = samplesMs.firstObject.doubleValue;
            double maxMs = 0;
            for (NSNumber *sample in samplesMs) {
                double value = sample.doubleValue;
                total += value;
                minMs = MIN(minMs, value);
                maxMs = MAX(maxMs, value);
            }
            NSMutableDictionary<NSString *, NSNumber *> *mutable =
                [NSMutableDictionary dictionary];
            mutable[@"attempts"] = @(attempts);
            mutable[@"successes"] = @((NSInteger)samplesMs.count);
            mutable[@"avgMs"] = @(total / samplesMs.count);
            mutable[@"minMs"] = @(minMs);
            mutable[@"maxMs"] = @(maxMs);
            mutable[@"lossPercent"] =
                @(attempts > 0 ? (double)failures / attempts * 100.0 : 0);
            if (samplesMs.count >= 2) {
                double jitterTotal = 0;
                for (NSUInteger i = 1; i < samplesMs.count; i++) {
                    jitterTotal += fabs(samplesMs[i].doubleValue
                                        - samplesMs[i - 1].doubleValue);
                }
                mutable[@"jitterMs"] =
                    @(jitterTotal / (samplesMs.count - 1));
            }
            // Rough reply-speed estimate: one app-list
            // fetch (paired HTTPS only — the request is
            // nil without it), with the fastest server-info
            // round trip subtracted as the latency part.
            // What remains is mostly transfer time for a
            // small body, so this is an estimate with wide
            // error bars, labelled as such on screen; when
            // the transfer part is too small to measure,
            // the key is absent and the screen shows —.
            // v2.68: the app-list speed probe is the largest
            // transfer here — skip it if the gate closed
            // during the sample loop; the sample results
            // still stand, the speed key is simply absent.
            if (protectedHost && ![self gpNetworkStandDownActive]) {
                NSURLRequest *appListRequest = [hMan newAppListRequest];
                if (appListRequest != nil) {
                    HttpResponse *appListResp = [[HttpResponse alloc] init];
                    NSDate *start = [NSDate date];
                    [hMan executeRequestSynchronously:
                        [HttpRequest requestForResponse:appListResp
                                         withUrlRequest:appListRequest]];
                    double elapsedMs = -[start timeIntervalSinceNow] * 1000.0;
                    double transferMs = elapsedMs - minMs;
                    NSUInteger bytes = appListResp.data.length;
                    if ([appListResp isStatusOk] && bytes > 0
                        && transferMs >= 2.0) {
                        double mbps = (double)bytes * 8.0
                            / (transferMs / 1000.0) / 1000000.0;
                        mutable[@"speedMbpsEstimate"] =
                            @(MIN(mbps, 1000.0));
                    }
                }
            }
            results = [mutable copy];
        }

        [self->_discMan resumeDiscoveryForHost:host];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(results, errorMessage);
        });
    });
}

#pragma mark - Helpers

- (NSArray<TemporaryHost *> *)sortedHosts:(NSArray<TemporaryHost *> *)hosts {
    return [hosts sortedArrayUsingSelector:@selector(compareName:)];
}

- (TemporaryHost *)hostWithUUID:(NSString *)uuid {
    if (uuid.length == 0) {
        return nil; // Review-12 B-L3: empty matches nothing
    }
    for (TemporaryHost *host in _hosts) {
        if ([host.uuid isEqualToString:uuid]) {
            return host;
        }
    }
    return nil;
}

- (void)reresolveSelection {
    // Round-32: re-resolve by UUID or stable identity key
    // (UUID-less hosts included), via knownHostForHost:.
    if (_selectedHost != nil) {
        _selectedHost = [self knownHostForHost:_selectedHost]
            ?: _selectedHost;
    }
    if (_pairingHost != nil) {
        _pairingHost = [self knownHostForHost:_pairingHost]
            ?: _pairingHost;
    }
}

/// A cheap fingerprint of everything the screens render from the
/// host list. Discovery polls that change nothing produce the same
/// signature and are dropped in updateAllHosts:.
- (NSString *)hostsSignature:(NSArray<TemporaryHost *> *)hosts {
    NSMutableString *signature = [NSMutableString string];
    for (TemporaryHost *host in hosts) {
      @synchronized (host) { // Audit M3: vs background populate
        // GP v2.5 (A-09): every rendered/launch-relevant field —
        // codec support, HTTPS port, MAC, addresses, a hash of the
        // server cert, and the app list's CONTENTS (id+name+HDR per
        // app, sorted), not just its count.
        NSUInteger certHash = 2166136261u;
        const unsigned char *certBytes = [host.serverCert bytes];
        for (NSUInteger i = 0; i < [host.serverCert length]; i++) {
            certHash ^= certBytes[i];
            certHash *= 16777619u;
        }
        NSMutableString *appsSignature = [NSMutableString string];
        NSArray<TemporaryApp *> *apps = [[host.appList allObjects] sortedArrayUsingComparator:
            ^NSComparisonResult(TemporaryApp *a, TemporaryApp *b) {
                NSComparisonResult byId = [(a.id ?: @"") compare:(b.id ?: @"")];
                return byId != NSOrderedSame ? byId : [(a.name ?: @"") compare:(b.name ?: @"")];
            }];
        for (TemporaryApp *app in apps) {
            // GP v2.6 (B-29): per-app hidden is rendered state
            // (sortedApps filters on it) — a merge that changes
            // only visibility must still change the signature.
            [appsSignature appendFormat:@"%@=%@/%d/%d,", app.id ?: @"", app.name ?: @"", app.hdrSupported ? 1 : 0, app.hidden ? 1 : 0];
        }
        // GP v2.6 (B-29): host.address joins the field list — a
        // poll that changes only it was previously dropped by the
        // A-09 gate, so no screen rebuilt. (The old trailing
        // "sel:" component is gone: both sides were computed with
        // the same current selection, so it could never differ.)
        [signature appendFormat:@"%@|%@|%d|%d|%@|%d|%hu|%@|%@|%@|%@|%@|%@|%lu|%@;",
         host.uuid ?: @"", host.name ?: @"", (int)host.state, (int)host.pairState,
         host.currentGame ?: @"", host.serverCodecModeSupport, host.httpsPort,
         host.mac ?: @"", host.address ?: @"", host.localAddress ?: @"", host.externalAddress ?: @"",
         host.ipv6Address ?: @"", host.activeAddress ?: @"",
         (unsigned long)certHash, appsSignature];
      } // @synchronized (host)
    }
    return signature;
}

// Review-4 B-M1: see the ivar comment. Weak capture, stopped
// on resign-active, skipped while pairing/streaming (the
// baseline is left stale then, so a flip during pairing or a
// stream still posts once the poll resumes — unless an exit
// already posted, which refreshes the baseline below).
- (void)gpStartHostsSignaturePoll {
    if (_gpHostsSignatureTimer != nil) {
        return;
    }
    if (_gpLastHostsSignature == nil) {
        _gpLastHostsSignature = [self hostsSignature:_hosts];
    }
    __weak typeof(self) weakSelf = self;
    _gpHostsSignatureTimer = [NSTimer scheduledTimerWithTimeInterval:4.0 // Audit M11/L1
                                                             repeats:YES
                                                               block:^(NSTimer *timer) {
        GPSessionController *strongSelf = weakSelf;
        if (strongSelf == nil
            || strongSelf->_pairingInProgress
            || strongSelf->_streamActive) {
            return;
        }
        NSString *signature = [strongSelf hostsSignature:strongSelf->_hosts];
        if (![signature isEqualToString:strongSelf->_gpLastHostsSignature]) {
            // Audit M11: reuse the fingerprint just computed.
            [strongSelf postHostsChangedWithSignature:signature];
        }
    }];
    _gpHostsSignatureTimer.tolerance = 0.5; // Audit L1
}

- (void)gpStopHostsSignaturePoll {
    [_gpHostsSignatureTimer invalidate];
    _gpHostsSignatureTimer = nil;
}

- (void)postHostsChanged {
    [self postHostsChangedWithSignature:nil];
}

- (void)postHostsChangedWithSignature:(NSString *)signature {
    // Review-4 B-M1: every post refreshes the poll's baseline,
    // so the poll only fires for mutations nobody posted about.
    _gpLastHostsSignature = signature ?: [self hostsSignature:_hosts];
    [self gpPublishHostShortcuts]; // Review-14 B-F4
    [[NSNotificationCenter defaultCenter] postNotificationName:GPHostsChangedNotification object:self];
}

// Review-14 B-F4: publish home-screen shortcuts from the
// GameParks session (only the legacy UI did, so the shortcut
// consumer added in round 13 had nothing to consume). Legacy
// eligibility: cached app list; paired hosts qualify too.
// Deterministic host order, capped at iOS's 4 dynamic items,
// cleared when no host qualifies.
- (void)gpPublishHostShortcuts {
#if !TARGET_OS_TV
    NSMutableArray<UIApplicationShortcutItem *> *items = [NSMutableArray array];
    for (TemporaryHost *host in _hosts) {
        if (items.count >= 4) break;
        // Round-32: a whitespace-only name published a
        // blank shortcut title — trim, skip if empty, and
        // publish the trimmed name.
        NSString *title = [host.name
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (host.uuid.length == 0 || title.length == 0) continue;
        if (host.appList.count == 0 && host.pairState != PairStatePaired) continue;
        [items addObject:[[UIApplicationShortcutItem alloc]
            initWithType:@"PC"
            localizedTitle:title
            localizedSubtitle:nil
            icon:[UIApplicationShortcutIcon iconWithType:UIApplicationShortcutIconTypePlay]
            userInfo:@{@"UUID": host.uuid}]];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication sharedApplication].shortcutItems = items;
    });
#endif
}

- (void)postAppListChanged:(TemporaryHost *)host {
    [self gpPublishHostShortcuts]; // Review-14 B-F4 eligibility may change
    [[NSNotificationCenter defaultCenter] postNotificationName:GPAppListChangedNotification object:host];
}

- (void)postHostInfoError:(TemporaryHost *)host message:(NSString *)message {
    [[NSNotificationCenter defaultCenter] postNotificationName:GPHostInfoErrorNotification
                                                        object:host
                                                      userInfo:@{GPHostInfoErrorMessageKey: message}];
}

@end
