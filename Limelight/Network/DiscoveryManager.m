//
//  DiscoveryManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/1/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "DiscoveryManager.h"
#import "CryptoManager.h"
#import "HttpManager.h"
#import "Utils.h"
#import "DataManager.h"
#import "DiscoveryWorker.h"
#import "ServerInfoResponse.h"
#import "IdManager.h"

#include <Limelight.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <netdb.h>

@implementation DiscoveryManager {
    NSMutableArray* _hostQueue;
    // GP v2.8 (D-15): paused hosts are tracked by UUID string, not
    // in an NSMutableSet keyed by TemporaryHost's UUID-based hash —
    // populateHost: can assign/rewrite a host's UUID while it is
    // paused, which would strand its set entry under the old hash.
    // Hosts with no UUID at pause time are kept in a separate list
    // matched by pointer identity.
    NSMutableDictionary* _pausedHostsByUUID;
    NSMutableArray* _pausedUUIDlessHosts;
    id<DiscoveryCallback> _callback;
    MDNSManager* _mdnsMan;
    NSOperationQueue* _opQueue;
    NSString* _uniqueId;
    NSData* _cert;
    BOOL shouldDiscover;
    // Review-9 B-M2: bumped on every host removal, so an
    // mDNS updateHost: poll that was in flight across a
    // removal can tell and not re-add the removed host.
    NSUInteger _removalGeneration;
}

- (id)initWithHosts:(NSArray *)hosts andCallback:(id<DiscoveryCallback>)callback {
    self = [super init];
    
    // Using addHostToDiscovery ensures no duplicates
    // will make it into the list from the database
    _callback = callback;
    shouldDiscover = NO;
    _hostQueue = [NSMutableArray array];
    _pausedHostsByUUID = [NSMutableDictionary dictionary];
    _pausedUUIDlessHosts = [NSMutableArray array];
    for (TemporaryHost* host in hosts)
    {
        [self addHostToDiscovery:host];
    }
    [_callback updateAllHosts:_hostQueue];
    
    _opQueue = [[NSOperationQueue alloc] init];
    _mdnsMan = [[MDNSManager alloc] initWithCallback:self];
    [CryptoManager generateKeyPairUsingSSL];
    _uniqueId = [IdManager getUniqueId];
    _cert = [CryptoManager readCertFromFile];
    return self;
}

+ (BOOL) isAddressLAN:(in_addr_t)addr {
    addr = htonl(addr);
    
    // 10.0.0.0/8
    if ((addr & 0xFF000000) == 0x0A000000) {
        return YES;
    }
    // 172.16.0.0/12
    else if ((addr & 0xFFF00000) == 0xAC100000) {
        return YES;
    }
    // 192.168.0.0/16
    else if ((addr & 0xFFFF0000) == 0xC0A80000) {
        return YES;
    }
    // 169.254.0.0/16
    else if ((addr & 0xFFFF0000) == 0xA9FE0000) {
        return YES;
    }
    // 100.64.0.0/10 - RFC6598 official CGN address (shouldn't see this in a LAN)
    else if ((addr & 0xFFC00000) == 0x64400000) {
        return YES;
    }
    
    return NO;
}

// This ensures that only RFC 1918 IPv4 addresses can be passed to
// the Add PC dialog. This is required to comply with Apple App Store
// Guideline 4.2.7a.
+ (BOOL) isProhibitedAddress:(NSString*)address {
#ifdef ENABLE_APP_STORE_RESTRICTIONS
    struct addrinfo hints;
    struct addrinfo* result;
    int err;
    
    // We're explicitly using AF_INET here because we don't want to
    // ever receive a synthesized IPv6 address here, even on NAT64.
    // IPv6 addresses are not restricted here because we cannot easily
    // tell whether they are local or not.
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    err = getaddrinfo([address UTF8String], NULL, &hints, &result);
    if (err != 0 || result == NULL) {
        Log(LOG_W, @"getaddrinfo(%@) failed: %d", address, err);
        return NO;
    }
    
    if (result->ai_family != AF_INET || result->ai_addr == NULL
        || result->ai_addrlen < sizeof(struct sockaddr_in)) {
        // Review-13 B-L14: family/length checked before the
        // sockaddr_in cast (assert compiled out in Release).
        Log(LOG_W, @"Unexpected address family: %d", result->ai_family);
        freeaddrinfo(result);
        return NO;
    }
    
    BOOL ret = ![DiscoveryManager isAddressLAN:((struct sockaddr_in*)result->ai_addr)->sin_addr.s_addr];
    freeaddrinfo(result);

    return ret;
#else
    return NO;
#endif
}

- (ServerInfoResponse*) getServerInfoResponseForAddress:(NSString*)address {
    HttpManager* hMan = [[HttpManager alloc] initWithAddress:address httpsPort:0 serverCert:nil];
    ServerInfoResponse* serverInfoResponse = [[ServerInfoResponse alloc] init];
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResponse withUrlRequest:[hMan newServerInfoRequest:false] fallbackError:401 fallbackRequest:[hMan newHttpServerInfoRequest]]];
    return serverInfoResponse;
}

- (void) discoverHost:(NSString *)hostAddress withCallback:(void (^)(TemporaryHost *, NSString*))callback {
    [self discoverHost:hostAddress withCallback:callback shouldAddToDiscovery:nil];
}

- (void) discoverHost:(NSString *)hostAddress withCallback:(void (^)(TemporaryHost *, NSString*))callback shouldAddToDiscovery:(BOOL (^)(void))shouldAddToDiscovery {
    BOOL prohibitedAddress = [DiscoveryManager isProhibitedAddress:hostAddress];
    NSString* prohibitedAddressMessage = [NSString stringWithFormat: @"GameParks only supports adding PCs on your local network on %s.",
    #if TARGET_OS_TV
                                   "tvOS"
    #else
                                   "iOS"
    #endif
                             ];
    ServerInfoResponse* serverInfoResponse = [self getServerInfoResponseForAddress:hostAddress];
    
    TemporaryHost* host = nil;
    if ([serverInfoResponse isStatusOk]) {
        host = [[TemporaryHost alloc] init];
        host.activeAddress = host.address = hostAddress;
        host.state = StateOnline;
        [serverInfoResponse populateHost:host];
        if (host.uuid.length == 0) {
            // Review-13 B-L3: a UUID-less host cannot be
            // persisted or matched — reporting success added
            // a phantom PC that vanished (or duplicated) on
            // the next launch.
            callback(nil, @"That address answered, but didn't identify itself as a Sunshine PC. Check Sunshine is running there, then try again.");
            return;
        }
        
        // Check if this is a new PC
        if (![self getHostInDiscovery:host.uuid]) {
            // Enforce LAN restriction for App Store Guideline 4.2.7a
            if ([DiscoveryManager isProhibitedAddress:hostAddress]) {
                // We have a prohibited address. This might be because the user specified their WAN address
                // instead of their LAN address. If that's the case, we'll try their LAN address and if we
                // can reach it through that address, we'll allow it.
                ServerInfoResponse* lanInfo = [self getServerInfoResponseForAddress:host.localAddress];
                if ([lanInfo isStatusOk]) {
                    TemporaryHost* lanHost = [[TemporaryHost alloc] init];
                    [lanInfo populateHost:lanHost];
                    
                    if (![lanHost.uuid isEqualToString:host.uuid]) {
                        // This is a different host, so it's prohibited
                        prohibitedAddress = YES;
                    }
                    else {
                        // This is the same host that is reachable on the LAN
                        prohibitedAddress = NO;
                    }
                }
                else {
                    // LAN request failed, so it's a prohibited address
                    prohibitedAddress = YES;
                }
            }
            else {
                // It's an RFC 1918 IPv4 address or IPv6 address which counts as LAN
                prohibitedAddress = NO;
            }
            
            if (prohibitedAddress) {
                callback(nil, prohibitedAddressMessage);
                return;
            }
            else if ([DiscoveryManager isAddressLAN:inet_addr([hostAddress UTF8String])]) {
                // Don't send a STUN request if we're connected to a VPN. We'll likely get the VPN
                // gateway's external address rather than the external address of the LAN.
                if (![Utils isActiveNetworkVPN]) {
                    // This host was discovered over a permissible LAN address, so we can update our
                    // external address for this host.
                    struct in_addr wanAddr;
                    int err = LiFindExternalAddressIP4("stun.moonlight-stream.org", 3478, &wanAddr.s_addr);
                    if (err == 0) {
                        char addrStr[INET_ADDRSTRLEN];
                        inet_ntop(AF_INET, &wanAddr, addrStr, sizeof(addrStr));
                        host.externalAddress = [NSString stringWithFormat: @"%s", addrStr];
                    }
                }
            }
        }
        
        // GP v2.5 (A-57): re-check the caller's token as late as
        // possible — immediately before the add side effect.
        if (shouldAddToDiscovery != nil && !shouldAddToDiscovery()) {
            callback(nil, @"Discovery superseded");
            return;
        }

        if (![self addHostToDiscovery:host]) {
            callback(nil, @"Host information updated");
        } else if (shouldAddToDiscovery != nil && !shouldAddToDiscovery()) {
            // GP v2.8 (D-13): the check above and the add are not
            // atomic — the sweep may have been abandoned/superseded
            // while addHostToDiscovery: ran (it can start a worker).
            // Re-check now that the host is queued and undo the add
            // through the normal removal path (which cancels the
            // just-started worker by the B-06 matcher first) so the
            // host does not remain queued from a superseded sweep.
            [self removeHostFromDiscovery:host];
            callback(nil, @"Discovery superseded");
        } else {
            callback(host, nil);
        }
    } else if (!prohibitedAddress) {
        callback(nil, @"Could not connect to host.\n\nIf you're hosting using GeForce Experience, make sure you've enabled the toggle on the SHIELD tab.\n\nIf you're hosting using Sunshine, ensure it is running properly. If you're using a non-default port, you will need to include that here.");
    } else {
        callback(nil, prohibitedAddressMessage);
    }
}

- (void) resetDiscoveryState {
    // Allow us to rediscover hosts that were already found before
    [_mdnsMan forgetHosts];
}

// GP v2.8 (D-15): paused-host bookkeeping. All three helpers must
// be called while holding @synchronized (_hostQueue), as every
// existing _pausedHosts use did. A paused entry is found again even
// if the host's UUID was assigned/rewritten while paused: removal
// and lookup sweep the dictionary by value identity as well as by
// the host's current UUID key, and the UUID-less list is matched by
// pointer identity only.
- (BOOL) isHostPaused:(TemporaryHost *)host {
    if (host.uuid.length > 0 && _pausedHostsByUUID[host.uuid] != nil) {
        return YES;
    }
    for (TemporaryHost* pausedHost in [_pausedHostsByUUID allValues]) {
        if (pausedHost == host) {
            return YES;
        }
    }
    return [_pausedUUIDlessHosts indexOfObjectIdenticalTo:host] != NSNotFound;
}

- (void) addPausedHost:(TemporaryHost *)host {
    if (host.uuid.length > 0) {
        _pausedHostsByUUID[host.uuid] = host;
    } else if ([_pausedUUIDlessHosts indexOfObjectIdenticalTo:host] == NSNotFound) {
        [_pausedUUIDlessHosts addObject:host];
    }
}

- (void) removePausedHost:(TemporaryHost *)host {
    if (host.uuid.length > 0) {
        [_pausedHostsByUUID removeObjectForKey:host.uuid];
    }
    // The entry may be stored under the host's pre-rewrite UUID;
    // drop every entry whose value is this exact object.
    NSMutableArray* staleKeys = [NSMutableArray array];
    for (NSString* uuid in _pausedHostsByUUID) {
        if (_pausedHostsByUUID[uuid] == host) {
            [staleKeys addObject:uuid];
        }
    }
    [_pausedHostsByUUID removeObjectsForKeys:staleKeys];
    NSUInteger identityIndex = [_pausedUUIDlessHosts indexOfObjectIdenticalTo:host];
    if (identityIndex != NSNotFound) {
        [_pausedUUIDlessHosts removeObjectAtIndex:identityIndex];
    }
}

// Review-12 B-L13: shouldDiscover is read/written from main,
// mDNS and worker threads; all transitions and reads go
// through the host-queue lock.
- (BOOL) gpShouldDiscover {
    @synchronized (_hostQueue) {
        return shouldDiscover;
    }
}

- (void) startDiscovery {
    // Review-12 B-L13: atomic already-running check — two
    // concurrent starts each added a worker per host.
    @synchronized (_hostQueue) {
        if (shouldDiscover) {
            return;
        }
        Log(LOG_I, @"Starting discovery");
        shouldDiscover = YES;
        [_mdnsMan searchForHosts];
        for (TemporaryHost* host in _hostQueue) {
            if ([self isHostPaused:host]) {
                continue;
            }
            BOOL workerAlreadyRunning = NO;
            for (DiscoveryWorker* worker in [_opQueue operations]) {
                if (![worker isCancelled] && [self worker:worker matchesHost:host]) {
                    workerAlreadyRunning = YES;
                    break;
                }
            }
            if (!workerAlreadyRunning) {
                [_opQueue addOperation:[self createWorkerForHost:host]];
            }
        }
    }
}

- (void) stopDiscovery {
    @synchronized (_hostQueue) { // Review-12 B-L13
        if (!shouldDiscover) {
            return;
        }
        Log(LOG_I, @"Stopping discovery");
        shouldDiscover = NO;
        [_mdnsMan stopSearching];
        [_opQueue cancelAllOperations];
    }
}

- (void) stopDiscoveryBlocking {
    Log(LOG_I, @"Stopping discovery and waiting for workers to stop");
    
    @synchronized (_hostQueue) { // Review-12 B-L13
        if (shouldDiscover) {
            shouldDiscover = NO;
            [_mdnsMan stopSearching];
            [_opQueue cancelAllOperations];
        }
    }
    
    // Ensure we always wait, just in case discovery
    // was stopped already but in an async manner that
    // left operations in progress.
    [_opQueue waitUntilAllOperationsAreFinished];
    
    Log(LOG_I, @"All discovery workers stopped");
}

- (BOOL) addHostToDiscovery:(TemporaryHost *)host {
    // Review-10 B-L6: duplicate check + add atomic under the
    // host-queue lock (recursive — helpers below re-take it),
    // so a concurrent removal/add cannot interleave.
    @synchronized (_hostQueue) {
        return [self gpAddHostToDiscoveryLocked:host];
    }
}

- (BOOL) gpAddHostToDiscoveryLocked:(TemporaryHost *)host {
    if (host.uuid.length == 0) {
        return NO;
    }
    
    TemporaryHost *existingHost = [self getHostInDiscovery:host.uuid];
    if (existingHost != nil) {
        // NB: Our logic here depends on the fact that we never propagate
        // the entire TemporaryHost to existingHost. In particular, when mDNS
        // discovers a PC and we poll it, we will do so over HTTP which will
        // not have accurate pair state. The fields explicitly copied below
        // are accurate though.
        
        // Update address of existing host. Review-13 B-L12:
        // only non-empty values overwrite — an mDNS sighting
        // with empty fields used to blank the known addresses,
        // the active address and the online state.
        if (host.address.length > 0) {
            existingHost.address = host.address;
        }
        if (host.localAddress.length > 0) {
            existingHost.localAddress = host.localAddress;
        }
        if (host.ipv6Address.length > 0) {
            existingHost.ipv6Address = host.ipv6Address;
        }
        if (host.externalAddress.length > 0) {
            existingHost.externalAddress = host.externalAddress;
        }
        if (host.activeAddress.length > 0) {
            existingHost.activeAddress = host.activeAddress;
        }
        if (host.state != StateUnknown) {
            existingHost.state = host.state;
        }
        return NO;
    }
    else {
        @synchronized (_hostQueue) {
            [_hostQueue addObject:host];
            if (shouldDiscover) {
                [_opQueue addOperation:[self createWorkerForHost:host]];
            }
        }
        return YES;
    }
}

// GP v2.6 (B-06): worker matching is by UUID, the same identity
// TemporaryHost itself uses (isEqual:/hash are UUID-based, and
// getHostInDiscovery: below already matches by UUID). The old
// pointer test silently missed for a divergent instance of the
// same host: remove/pause left the worker running, and a surviving
// worker's discoverHost re-saves its host to Core Data — a removed
// host came back. Pointer equality is kept as a fast path for the
// common same-instance case (and for UUID-less hosts).
- (BOOL) worker:(DiscoveryWorker *)worker matchesHost:(TemporaryHost *)host {
    TemporaryHost *workerHost = [worker getHost];
    if (workerHost == host) {
        return YES;
    }
    return workerHost.uuid.length > 0 && host.uuid.length > 0
        && [workerHost.uuid isEqualToString:host.uuid];
}

- (void) removeHostFromDiscovery:(TemporaryHost *)host {
    @synchronized (_hostQueue) {
        _removalGeneration++; // Review-9 B-M2
        for (DiscoveryWorker* worker in [_opQueue operations]) {
            if ([self worker:worker matchesHost:host]) {
                [worker cancel];
            }
        }

        [_hostQueue removeObject:host];
        [self removePausedHost:host];
    }
}

- (void) pauseDiscoveryForHost:(TemporaryHost *)host {
    @synchronized (_hostQueue) {
        // Stop any worker for the host
        for (DiscoveryWorker* worker in [_opQueue operations]) {
            if ([self worker:worker matchesHost:host]) {
                [worker cancel];
            }
        }

        // Add it to the paused hosts list
        [self addPausedHost:host];
    }
}

- (void) resumeDiscoveryForHost:(TemporaryHost *)host {
    @synchronized (_hostQueue) {
        // Remove it from the paused hosts list
        [self removePausedHost:host];

        // Start discovery again. GP v2.6 (B-06): poll the queue's
        // own instance for this UUID, so the new worker updates the
        // host object the queue (and database saves) actually track,
        // not a divergent copy. GP v2.7 (C-16): if the UUID is not
        // in the queue at all, do not create a worker — falling back
        // to the passed instance would let a resume after removal
        // re-save the removed host to Core Data via its worker.
        // The non-empty guard mirrors the B-06 matcher (and
        // getHostInDiscovery: itself requires a non-empty UUID).
        if (shouldDiscover) {
            TemporaryHost *queuedHost = host.uuid.length > 0 ? [self getHostInDiscovery:host.uuid] : nil;
            if (queuedHost != nil) {
                // GP v2.8 (D-14): pause/remove already scan the
                // queue with the B-06 matcher before acting; do the
                // same here so an unpaired/duplicate resume cannot
                // stack a second perpetual poller for this host.
                BOOL workerAlreadyRunning = NO;
                for (DiscoveryWorker* worker in [_opQueue operations]) {
                    if (![worker isCancelled] && [self worker:worker matchesHost:queuedHost]) {
                        workerAlreadyRunning = YES;
                        break;
                    }
                }
                if (!workerAlreadyRunning) {
                    [_opQueue addOperation:[self createWorkerForHost:queuedHost]];
                }
            }
        }
    }
}

// Override from MDNSCallback - called in a worker thread
- (void)updateHost:(TemporaryHost*)host {
    // Review-9 B-L3: discovery stopped (e.g. for pairing) —
    // a late mDNS resolve must not start polling again.
    NSUInteger removalGeneration;
    @synchronized (_hostQueue) { // Review-12 B-L13
        if (!shouldDiscover) {
            return;
        }
        removalGeneration = _removalGeneration;
    }
    // Review-13 B-L12: if this host is already queued with a
    // worker running, merge the sighting's addresses and stop
    // — the off-queue poll below otherwise ran concurrently
    // with the queued worker, both populating/saving the same
    // host. (UUID unknown yet for a fresh mDNS sighting: the
    // poll is what learns it, so only known hosts merge.)
    if (host.uuid.length > 0) {
        @synchronized (_hostQueue) {
            TemporaryHost *known = [self getHostInDiscovery:host.uuid];
            if (known != nil) {
                BOOL workerRunning = NO;
                for (DiscoveryWorker* worker in [_opQueue operations]) {
                    if (![worker isCancelled] && [self worker:worker matchesHost:known]) {
                        workerRunning = YES;
                        break;
                    }
                }
                if (workerRunning) {
                    [self addHostToDiscovery:host]; // merge only
                    return;
                }
            }
        }
    }
    // Discover the hosts before adding to eliminate duplicates
    Log(LOG_D, @"Found host through MDNS: %@:", host.name);
    // Since this is on a background thread, we do not need to use the opQueue
    DiscoveryWorker* worker = (DiscoveryWorker*)[self createWorkerForHost:host];
    // Review-9 B-M2: this worker is not on the queue, so
    // removal cannot cancel it; give it the generation check
    // so it aborts before populating/saving a removed host.
    worker.gpShouldContinue = ^BOOL {
        @synchronized (self->_hostQueue) { // Review-12 B-L13
            return self->shouldDiscover
                && self->_removalGeneration == removalGeneration;
        }
    };
    [worker discoverHost];
    // Review-9 B-M2/B-L3: recheck after the blocking poll —
    // discovery may have stopped, or a host may have been
    // removed, while it ran; adding/saving now would
    // resurrect the removed host or poll during pairing.
    // Review-10 B-L6: recheck + add atomic under the
    // host-queue lock — removal (which bumps the generation
    // under the same lock) either happened first and the
    // recheck fails, or waits and then removes the host just
    // added. The old unlocked recheck let a removal slip
    // between check and add and the host came back.
    @synchronized (_hostQueue) {
        if (!shouldDiscover || removalGeneration != _removalGeneration) {
            return;
        }
        if ([self addHostToDiscovery:host]) {
            Log(LOG_I, @"Found new host through MDNS: %@:", host.name);
            [_callback updateAllHosts:_hostQueue];
        } else {
            Log(LOG_D, @"Found existing host through MDNS: %@", host.name);
        }
    }
}

- (TemporaryHost*) getHostInDiscovery:(NSString*)uuidString {
    @synchronized (_hostQueue) {
        for (TemporaryHost* discoveredHost in _hostQueue) {
            if (discoveredHost.uuid.length > 0 && [discoveredHost.uuid isEqualToString:uuidString]) {
                return discoveredHost;
            }
        }
    }
    return nil;
}

- (NSOperation*) createWorkerForHost:(TemporaryHost*)host {
    DiscoveryWorker* worker = [[DiscoveryWorker alloc] initWithHost:host uniqueId:_uniqueId];
    worker.gpRemovalLock = _hostQueue; // Review-10 B-L6
    return worker;
}

@end
