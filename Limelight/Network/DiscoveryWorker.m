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
- (TemporaryHost*) gpSnapshotHost {
    TemporaryHost *snapshot = [[TemporaryHost alloc] init];
    snapshot.state = _host.state;
    snapshot.pairState = _host.pairState;
    snapshot.activeAddress = _host.activeAddress;
    snapshot.currentGame = _host.currentGame;
    snapshot.httpsPort = _host.httpsPort;
    snapshot.isNvidiaServerSoftware = _host.isNvidiaServerSoftware;
    snapshot.serverCert = _host.serverCert;
    snapshot.address = _host.address;
    snapshot.externalAddress = _host.externalAddress;
    snapshot.localAddress = _host.localAddress;
    snapshot.ipv6Address = _host.ipv6Address;
    snapshot.gpLocalAddressCandidates = _host.gpLocalAddressCandidates; // Review-20 B1
    snapshot.gpClearedAddressFields = _host.gpClearedAddressFields;
    snapshot.mac = _host.mac;
    snapshot.serverCodecModeSupport = _host.serverCodecModeSupport;
    snapshot.name = _host.name;
    snapshot.uuid = _host.uuid;
    return snapshot;
}

// Review-16 H1: if this host was removed while its save
// was in flight (removal generation moved), delete the
// record the save just wrote — the removal's own delete
// may already have run before the save landed. A mere
// discovery stop does not move the generation, so the
// record stays. If the host was re-added during the
// rollback delete (generation moved again and it is back
// in the queue), save the snapshot once more; bounded.
- (void) gpRollbackSaveIfRemoved:(TemporaryHost*)snapshot
             removalGeneration:(NSUInteger)removalGeneration {
    if (self.gpRemovalGenerationForUUID == nil
        || snapshot.uuid.length == 0) {
        return;
    }
    NSUInteger generation = removalGeneration;
    for (int attempt = 0; attempt < 3; attempt++) {
        NSUInteger current = self.gpRemovalGenerationForUUID(snapshot.uuid);
        if (current == generation) {
            return; // not removed during the save
        }
        DataManager *dataManager = [[DataManager alloc] init];
        [dataManager removeHost:snapshot];
        NSUInteger afterDelete =
            self.gpRemovalGenerationForUUID(snapshot.uuid);
        if (afterDelete == current) {
            return; // removal stands, record deleted
        }
        if (self.gpHostIsQueued == nil
            || !self.gpHostIsQueued(snapshot.uuid)) {
            return; // changed again, but not re-added
        }
        // Re-added while the rollback ran: its record must
        // exist. Re-save and recheck against the new
        // generation.
        generation = afterDelete;
        [dataManager updateHost:snapshot];
    }
}

- (void)main {
    while (!self.cancelled) {
        [self discoverHost];
        if (!self.cancelled) {
            [NSThread sleepForTimeInterval:POLL_RATE];
        }
    }
}

- (NSArray*) getHostAddressList {
    NSMutableArray *array = [[NSMutableArray alloc] initWithCapacity:3];

    // GameParks: try the address the user actually added the PC by
    // first. For a cloud/remote PC that is its public IP or hostname,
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
    for (NSString *candidate in _host.gpLocalAddressCandidates) {
        if (candidate.length > 0) {
            [array addObject:[Utils gpAddressPortStringByStrippingNonLinkLocalZone:candidate]];
        }
    }
    if (_host.externalAddress.length > 0) {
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
    NSArray *addresses = [self getHostAddressList];
    
    Log(LOG_D, @"%@ has %d unique addresses", _host.name, [addresses count]);
    
    // Give the PC 2 tries to respond before declaring it offline if we've seen it before.
    // If this is an unknown PC, update the status after 1 attempt to get the UI refreshed quickly.
    for (int i = 0; i < (_host.state == StateUnknown ? 1 : 2); i++) {
        for (NSString *address in addresses) {
            if ([self gpAborted]) {
                // Get out without updating the status because
                // it might not have finished checking the various
                // addresses
                return;
            }
            
            ServerInfoResponse* serverInfoResp = [self requestInfoAtAddress:address cert:_host.serverCert];
            // Review-9 B-M2: the request above can block for
            // seconds; if the host was removed (worker
            // cancelled) meanwhile, do not populate or re-save
            // it — that resurrected removed hosts in the
            // database.
            if ([self gpAborted]) {
                return;
            }
            receivedResponse = [self checkResponse:serverInfoResp];
            if (receivedResponse) {
                // Review-16 H1: abort check + populate +
                // snapshot under the removal lock, but the
                // Core Data save OUTSIDE it. DataManager
                // synchronously hops to the main queue, and
                // the main thread may be waiting for this
                // very lock (pause/remove/start from the UI)
                // — saving under the lock deadlocked. The
                // snapshot is saved after the lock is
                // released; a per-host removal-generation
                // recheck then rolls the save back if (and
                // only if) this host was removed while the
                // save was in flight, preserving the
                // Review-10 no-resurrection guarantee without
                // deleting the record when discovery merely
                // stopped (e.g. for pairing).
                TemporaryHost *snapshot = nil;
                NSUInteger removalGeneration = 0;
                @synchronized (self.gpRemovalLock ?: self) {
                    if ([self gpAborted]) {
                        return;
                    }
                    _host.activeAddress = address;
                    [serverInfoResp populateHost:_host];
                    snapshot = [self gpSnapshotHost];
                    if (self.gpRemovalGenerationForUUID != nil) {
                        removalGeneration =
                            self.gpRemovalGenerationForUUID(snapshot.uuid);
                    }
                }
                DataManager *dataManager = [[DataManager alloc] init];
                [dataManager updateHost:snapshot];
                [self gpRollbackSaveIfRemoved:snapshot
                          removalGeneration:removalGeneration];
                break;
            }
        }
        
        if (receivedResponse) {
            Log(LOG_D, @"Received serverinfo response on try %d", i);
            break;
        }
    }

    if ([self gpAborted]) {
        return; // Review-9 B-M2: removed while polling
    }
    _host.state = receivedResponse ? StateOnline : StateOffline;
    if (receivedResponse) {
        Log(LOG_D, @"Received response from: %@\n{\n\t address:%@ \n\t localAddress:%@ \n\t externalAddress:%@ \n\t ipv6Address:%@ \n\t uuid:%@ \n\t mac:%@ \n\t pairState:%d \n\t online:%d \n\t activeAddress:%@ \n}", _host.name, _host.address, _host.localAddress, _host.externalAddress, _host.ipv6Address, _host.uuid, _host.mac, _host.pairState, _host.state, _host.activeAddress);
    }
}

- (ServerInfoResponse*) requestInfoAtAddress:(NSString*)address cert:(NSData*)cert {
    // Review-26: poll on the known HTTPS port. Passing 0
    // made every poll of a paired host first do an HTTP
    // serverinfo lookup just to learn the port it already
    // knew, and the 401 fallback then waited the normal
    // (non-fastFail) timeout. Both requests are fastFail
    // here: this is a 2 s-cadence poll, not a user action.
    unsigned short knownHttpsPort = _host.httpsPort;
    HttpManager* hMan = [[HttpManager alloc] initWithAddress:address httpsPort:knownHttpsPort serverCert:cert];
    ServerInfoResponse* response = [[ServerInfoResponse alloc] init];
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:response
                                                       withUrlRequest:[hMan newServerInfoRequest:true]
                                       fallbackError:401 fallbackRequest:[hMan newHttpServerInfoRequest:true]]];
    // A known port that now refuses / fails TLS may simply
    // have moved (Sunshine reconfigured): one retry with
    // the port lookup (httpsPort 0) relearns it instead of
    // polling the dead port forever. Timeouts do not
    // retry — an offline host must not double every poll.
    if (![response isStatusOk] && knownHttpsPort != 0
        && (response.statusCode == NSURLErrorCannotConnectToHost
            || response.statusCode == NSURLErrorSecureConnectionFailed)) {
        HttpManager* lookupMan = [[HttpManager alloc] initWithAddress:address httpsPort:0 serverCert:cert];
        ServerInfoResponse* lookupResponse = [[ServerInfoResponse alloc] init];
        [lookupMan executeRequestSynchronously:[HttpRequest requestForResponse:lookupResponse
                                                               withUrlRequest:[lookupMan newServerInfoRequest:true]
                                               fallbackError:401 fallbackRequest:[lookupMan newHttpServerInfoRequest:true]]];
        if ([lookupResponse isStatusOk]) {
            return lookupResponse;
        }
    }
    return response;
}

- (BOOL) checkResponse:(ServerInfoResponse*)response {
    if ([response isStatusOk]) {
        // If the response is from a different host then do not update this host
        // Review-14 B-F3: compare cleaned-to-cleaned; empty host
        // UUID is unknown, and a UUID-less response never proves
        // this host (it used to succeed and mark the wrong PC).
        if ([response gpIsForHostUUID:_host.uuid]) { // Review-26 shared guard
            return YES;
        } else {
            Log(LOG_I, @"Received response from incorrect host: %@ expected: %@", [response getStringTag:TAG_UNIQUE_ID], _host.uuid);
        }
    }
    return NO;
}

@end
