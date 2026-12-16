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
#import "WakeOnLanManager.h" // GPBoundedGetAddrInfo

#include <Limelight.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <netdb.h>

@interface DiscoveryManager ()
- (void) gpNotifyHosts:(NSArray*)hosts
     removalGeneration:(NSUInteger)removalGeneration;
- (BOOL) isHostPaused:(TemporaryHost *)host;
- (void) gpBumpDataVersionForUUIDLocked:(NSString*)uuid;
- (void) gpStartWorkerForHostLocked:(TemporaryHost *)host;
- (BOOL) gpRelocateKnownPairedHostUUID:(NSString*)uuid
                             toAddress:(NSString*)address;
@end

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
    // Review-16 L4: pause refcounts, keyed like the paused
    // entries above (UUID string, or pointer for UUID-less
    // hosts). Overlapping operations (activation, app-list
    // fetch, quit) each pause the same host; the first to
    // finish used to resume polling under the others.
    NSMutableDictionary* _pausedCountsByUUID;
    NSMutableDictionary* _pausedUUIDlessCounts;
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
    // Review-16 H1: per-UUID removal generation, bumped
    // when that host is removed. A discovery worker
    // compares it across its out-of-lock Core Data save
    // to tell removal apart from a plain discovery stop.
    // The generation is MONOTONIC for the life of the
    // process: it is never cleared or reset on (re-)add.
    // Clearing it made remove -> re-add -> remove return
    // to the value an in-flight probe/save had snapshotted
    // (ABA), so the second removal read as "never removed"
    // and the removed host was resurrected. Entries are
    // retained per removed UUID — bounded by the number
    // of distinct PCs ever removed in one run.
    NSMutableDictionary* _removalGenerationsByUUID;
    // Per-host data version, bumped whenever the manager
    // merges a sighting into, pauses, removes or (re-)adds
    // a host. A discovery worker captures it with its
    // snapshot and rechecks it around its out-of-lock save
    // so a stale snapshot cannot overwrite newer host data
    // (see DiscoveryWorker gpSaveSnapshotConditionally:).
    // Monotonic per UUID for the life of the process, like
    // the removal generations above.
    NSMutableDictionary* _dataVersionsByUUID;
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
    _pausedCountsByUUID = [NSMutableDictionary dictionary];
    _pausedUUIDlessCounts = [NSMutableDictionary dictionary];
    _removalGenerationsByUUID = [NSMutableDictionary dictionary];
    _dataVersionsByUUID = [NSMutableDictionary dictionary];
    for (TemporaryHost* host in hosts)
    {
        [self addHostToDiscovery:host];
    }
    [self gpNotifyHosts:_hostQueue
      removalGeneration:_removalGeneration];
    
    _opQueue = [[NSOperationQueue alloc] init];
    _opQueue.maxConcurrentOperationCount = 4; // Audit M17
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

// Review-21 B2: is this add-host address local-scope? The
// STUN gate used inet_addr() on the raw entry, so a LAN
// address with a port ("192.168.1.5:47989") or a hostname
// ("mypc.local") never parsed as LAN and STUN never ran —
// the host simply never got an external address. Strip the
// port, parse IP literals directly, and resolve hostnames:
// every resolved address must be local-scope (a name
// resolving to both LAN and public addresses may have been
// reached over the public one, whose WAN is not ours to
// attribute to this host).
+ (BOOL) gpHostAddressIsLocalScope:(NSString*)hostAddress {
    NSString *address = [Utils addressPortStringToAddress:hostAddress];
    if (address.length == 0) {
        return NO;
    }
    NSInteger rank = [Utils gpLocalRankForAddressPortString:address];
    if (rank >= 0) {
        // Ranks 0-2 (RFC1918/CGNAT/link-local IPv4) and 4-6
        // (ULA/site/scoped-link-local IPv6) are local scope;
        // 3/7 are other usable (public/global) addresses.
        return rank <= 2 || (rank >= 4 && rank <= 6);
    }
    // Review-32: bounded like STUN. A manual-add hostname
    // ("mypc.local") resolved through a raw synchronous
    // getaddrinfo on the add thread — no timeout, tens of
    // seconds on a broken resolver, inside the scanner's
    // validation bound. GPBoundedGetAddrInfo waits at
    // most 2 s on the capped dedicated DNS queue; a
    // timeout/cap failure reads as not proven local,
    // exactly like a resolution failure did.
    struct addrinfo* result = NULL;
    if (!GPBoundedGetAddrInfo(address, nil, AF_UNSPEC,
                              SOCK_STREAM, 0, 2.0, &result)
        || result == NULL) {
        return NO;
    }
    BOOL sawAddress = NO;
    BOOL allLocal = YES;
    NSUInteger checked = 0;
    for (struct addrinfo* ai = result; ai != NULL; ai = ai->ai_next) {
        if (++checked > 32) { // cap: treat overflow as not proven local
            allLocal = NO;
            break;
        }
        char addrStr[INET6_ADDRSTRLEN];
        const void *addrBytes = NULL;
        BOOL hasScope = NO;
        if (ai->ai_family == AF_INET
            && ai->ai_addrlen >= sizeof(struct sockaddr_in)) {
            addrBytes = &((struct sockaddr_in*)ai->ai_addr)->sin_addr;
        } else if (ai->ai_family == AF_INET6
                   && ai->ai_addrlen >= sizeof(struct sockaddr_in6)) {
            struct sockaddr_in6* sin6 = (struct sockaddr_in6*)ai->ai_addr;
            addrBytes = &sin6->sin6_addr;
            hasScope = sin6->sin6_scope_id != 0;
        } else {
            continue;
        }
        if (inet_ntop(ai->ai_family, addrBytes, addrStr, sizeof(addrStr)) == NULL) {
            allLocal = NO;
            break;
        }
        NSString *resolved = [NSString stringWithUTF8String:addrStr];
        if (hasScope) {
            resolved = [resolved stringByAppendingString:@"%1"];
        }
        NSInteger resolvedRank =
            [Utils gpLocalRankForAddressPortString:resolved];
        sawAddress = YES;
        // Review-22 B1: rank -1 (special/loopback/mapped/
        // unusable) satisfied "<= 2" and counted as local
        // scope, so a hostname resolving to e.g. a
        // documentation or mapped-loopback address qualified
        // for STUN attribution. Local ranks are 0-2 and 4-6.
        if (!((resolvedRank >= 0 && resolvedRank <= 2)
              || (resolvedRank >= 4 && resolvedRank <= 6))) {
            allLocal = NO;
            break;
        }
    }
    freeaddrinfo(result);
    return sawAddress && allLocal;
}

// This ensures that only RFC 1918 IPv4 addresses can be passed to
// the Add PC dialog. This is required to comply with Apple App Store
// Guideline 4.2.7a.
+ (BOOL) gpHostnameResolvesOnlyUsable:(NSString*)hostAddress {
    NSString *bare = [Utils addressPortStringToAddress:hostAddress]
        ?: hostAddress;
    if (bare.length == 0) return NO;
    // IP literal: usable-rank check, no DNS. Cloud
    // metadata addresses are never a Sunshine PC.
    if ([bare isEqualToString:@"169.254.169.254"]
        || [bare.lowercaseString isEqualToString:@"fd00:ec2::254"]) {
        return NO;
    }
    struct in_addr v4;
    struct in6_addr v6;
    NSString *literal = [bare componentsSeparatedByString:@"%"].firstObject;
    if (inet_pton(AF_INET, [bare UTF8String], &v4) == 1
        || inet_pton(AF_INET6, [literal UTF8String], &v6) == 1) {
        return [Utils gpLocalRankForAddressPortString:hostAddress] >= 0;
    }
    struct addrinfo *result = NULL;
    if (!GPBoundedGetAddrInfo(bare, nil, AF_UNSPEC, SOCK_STREAM, 0, 2.0, &result)
        || result == NULL) {
        return NO;
    }
    BOOL saw = NO;
    BOOL ok = YES;
    for (struct addrinfo *cur = result; cur != NULL; cur = cur->ai_next) {
        char text[INET6_ADDRSTRLEN];
        const void *addrPtr = NULL;
        if (cur->ai_family == AF_INET && cur->ai_addr != NULL) {
            addrPtr = &((struct sockaddr_in*)cur->ai_addr)->sin_addr;
        } else if (cur->ai_family == AF_INET6 && cur->ai_addr != NULL) {
            addrPtr = &((struct sockaddr_in6*)cur->ai_addr)->sin6_addr;
        } else {
            continue;
        }
        if (inet_ntop(cur->ai_family, addrPtr, text, sizeof(text)) == NULL) {
            ok = NO;
            break;
        }
        saw = YES;
        NSString *resolved = [NSString stringWithUTF8String:text];
        if ([resolved isEqualToString:@"169.254.169.254"]
            || [resolved.lowercaseString isEqualToString:@"fd00:ec2::254"]
            || [Utils gpLocalRankForAddressPortString:resolved] < 0) {
            ok = NO;
            break;
        }
    }
    freeaddrinfo(result);
    return saw && ok;
}

+ (BOOL) isProhibitedAddress:(NSString*)address {
#ifdef ENABLE_APP_STORE_RESTRICTIONS
    struct addrinfo* result = NULL;

    // We're explicitly using AF_INET here because we don't want to
    // ever receive a synthesized IPv6 address here, even on NAT64.
    // IPv6 addresses are not restricted here because we cannot easily
    // tell whether they are local or not.
    // Review-21 B2: strip any :port first — getaddrinfo on
    // "1.2.3.4:47989" failed and the address was waved
    // through as not prohibited.
    // Review-32: bounded like STUN (2 s, capped dedicated
    // queue) — this ran a raw synchronous getaddrinfo on
    // the manual-add thread. Timeout/cap failure keeps
    // the existing failure semantics (not prohibited).
    NSString *bareAddress = [Utils addressPortStringToAddress:address];
    if (!GPBoundedGetAddrInfo(bareAddress ?: address, nil,
                              AF_INET, 0, 0, 2.0, &result)
        || result == NULL) {
        Log(LOG_W, @"getaddrinfo(%@) failed or timed out", address);
        return NO;
    }
    
    // Audit-net P5: EVERY resolved address must be LAN,
    // not just the first — a mixed answer must not wave
    // a public/rebinding address through.
    BOOL ret = NO;
    BOOL saw = NO;
    for (struct addrinfo *cur = result; cur != NULL; cur = cur->ai_next) {
        if (cur->ai_family != AF_INET || cur->ai_addr == NULL
            || cur->ai_addrlen < sizeof(struct sockaddr_in)) {
            continue;
        }
        saw = YES;
        if (![DiscoveryManager isAddressLAN:((struct sockaddr_in*)cur->ai_addr)->sin_addr.s_addr]) {
            ret = YES;
            break;
        }
    }
    freeaddrinfo(result);
    return saw && ret;
#else
    return NO;
#endif
}

- (ServerInfoResponse*) getServerInfoResponseForAddress:(NSString*)address {
    // Certless, address-only probe: plain HTTP by
    // construction, sent explicitly as such. The answer is
    // unauthenticated — callers must not let it populate or
    // merge into a known paired host (see discoverHost:).
    HttpManager* hMan = [[HttpManager alloc] initWithAddress:address httpsPort:0 serverCert:nil];
    ServerInfoResponse* serverInfoResponse = [[ServerInfoResponse alloc] init];
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResponse withUrlRequest:[hMan newHttpServerInfoRequest]]];
    return serverInfoResponse;
}

// Review-31: address relocation for a known paired host
// found at a new address by an unauthenticated sighting
// (subnet scan, manual add, off-queue mDNS poll). The
// sighting proves only that something at this address
// claims the known UUID, so the relocation is IN MEMORY
// ONLY: activeAddress moves, nothing is populated from
// the sighting and nothing is saved here. The queued
// host's pinned-HTTPS worker poll (kicked below when
// discovery is running and the host is not paused; the
// worker polls activeAddress first) is what authenticates
// the new address, and only its populate+save persists
// the move. An impersonator claiming the UUID therefore
// gets at most a pinned-TLS failure at its address, never
// a persisted record. Returns YES when the registry holds
// a protected host with this UUID (whether or not the
// address actually changed), NO when there is no such
// host — callers use that to decide whether the sighting
// may populate/save as an ordinary unpaired discovery.
- (BOOL) gpRelocateKnownPairedHostUUID:(NSString*)uuid
                             toAddress:(NSString*)address {
    if (uuid.length == 0) {
        return NO;
    }
    NSArray *hostsSnapshot = nil;
    NSUInteger removalGeneration = 0;
    @synchronized (_hostQueue) {
        TemporaryHost *queued = [self getHostInDiscovery:uuid];
        if (queued == nil
            || (queued.serverCert.length == 0
                && queued.pairState != PairStatePaired)) {
            return NO;
        }
        NSString *relocated = [TemporaryHost
            gpValidatedAddress:
                [Utils gpAddressPortStringByStrippingNonLinkLocalZone:address]
                      forField:@"address"];
        if (relocated != nil
            && ![relocated isEqualToString:queued.activeAddress]) {
            queued.activeAddress = relocated;
            [self gpBumpDataVersionForUUIDLocked:uuid];
            Log(LOG_D, @"Known paired host %@ sighted at %@; "
                @"relocating activeAddress in memory pending "
                @"pinned-HTTPS poll", uuid, relocated);
            // Publish the move: the consumer's instance of
            // this host may be a divergent object whose
            // activeAddress (and hosts signature) would
            // otherwise never see the relocation. Snapshot
            // under the lock, notify outside it; publishing
            // a list persists nothing.
            hostsSnapshot = [_hostQueue copy];
            removalGeneration = _removalGeneration;
        }
        if (![self isHostPaused:queued]) {
            // No-op unless discovery is running and no
            // worker is already polling this host.
            [self gpStartWorkerForHostLocked:queued];
        }
    }
    if (hostsSnapshot != nil) {
        [self gpNotifyHosts:hostsSnapshot
          removalGeneration:removalGeneration];
    }
    return YES;
}

- (void) discoverHost:(NSString *)hostAddress withCallback:(void (^)(TemporaryHost *, NSString*))callback {
    [self discoverHost:hostAddress withCallback:callback shouldAddToDiscovery:nil];
}

- (void) discoverHost:(NSString *)hostAddress withCallback:(void (^)(TemporaryHost *, NSString*))callback shouldAddToDiscovery:(BOOL (^)(void))shouldAddToDiscovery {
    [self discoverHost:hostAddress withCallback:callback
        shouldAddToDiscovery:shouldAddToDiscovery
        removalGenerationsAtStart:nil];
}

- (void) discoverHost:(NSString *)hostAddress withCallback:(void (^)(TemporaryHost *, NSString*))callback shouldAddToDiscovery:(BOOL (^)(void))shouldAddToDiscovery removalGenerationsAtStart:(NSDictionary<NSString *, NSNumber *> *)removalGenerationsAtStart {
    BOOL prohibitedAddress = [DiscoveryManager isProhibitedAddress:hostAddress];
    NSString* prohibitedAddressMessage = [NSString stringWithFormat: @"GameParks only supports adding PCs on your local network on %s.",
    #if TARGET_OS_TV
                                   "tvOS"
    #else
                                   "iOS"
    #endif
                             ];
    // Review-26: removal generations as this discover
    // started. A host removed WHILE the (blocking) probe
    // ran must not be re-added by it — that resurrected
    // scanned/manually-added PCs the user had just
    // removed. A removal completed before the discover
    // started is in the snapshot and does not block a
    // deliberate re-add. The scanner instead supplies the
    // snapshot from when its SWEEP started: with a
    // probe-start baseline, a removal earlier in the sweep
    // (before this address was probed) read as "removed
    // before the discover" and the sweep re-queued the PC.
    NSDictionary *removalBaseline =
        removalGenerationsAtStart ?: [self gpRemovalGenerationsSnapshot];
    // Audit-net P5: a hostname must resolve only to usable
    // addresses (no loopback/special/multicast results)
    // before we speak HTTP pairing/discovery to it. This
    // does not fully pin DNS (NSURLSession re-resolves;
    // see SECURITY.md), but a rebinding answer that
    // already points at loopback/metadata is refused.
    if (![DiscoveryManager gpHostnameResolvesOnlyUsable:hostAddress]) {
        callback(nil, @"That address resolves to an unusable network address. Check the address, then try again.");
        return;
    }
    ServerInfoResponse* serverInfoResponse = [self getServerInfoResponseForAddress:hostAddress];
    
    TemporaryHost* host = nil;
    if ([serverInfoResponse isStatusOk]) {
        host = [[TemporaryHost alloc] init];
        host.activeAddress = host.address =
            [Utils gpAddressPortStringByStrippingNonLinkLocalZone:hostAddress];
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

        // Known paired host: this probe was unauthenticated
        // HTTP, so whoever answered reporting the known
        // UUID must not merge its name/MAC/addresses/HTTPS
        // port/pair state/codec/current game into (and
        // through the worker's save, persist over) the
        // known record. Hand back the known host with the
        // updated marker — a manual re-add still selects
        // it, a sweep still must not adopt it, and its
        // pinned-HTTPS worker poll remains the only writer
        // of its identity fields.
        // Review-31: but the answering address itself must
        // not be discarded. It used to be: a paired PC
        // whose IP changed was found by the sweep (and by
        // manual add at the new IP), this early return
        // left activeAddress at the dead old address, the
        // sweep dropped the find as already-known, and
        // manual add selected/activated the old address —
        // the PC stayed unreachable until mDNS happened to
        // merge it. Relocate activeAddress in memory only
        // (see gpRelocateKnownPairedHostUUID:toAddress:);
        // the pinned-HTTPS poll authenticates the new
        // address before anything persists it.
        TemporaryHost *knownHost = nil;
        @synchronized (_hostQueue) {
            TemporaryHost *queued = [self getHostInDiscovery:host.uuid];
            if (queued != nil
                && (queued.serverCert.length > 0
                    || queued.pairState == PairStatePaired)) {
                knownHost = queued;
            }
        }
        if (knownHost != nil) {
            if (shouldAddToDiscovery != nil && !shouldAddToDiscovery()) {
                callback(nil, @"Discovery superseded");
                return;
            }
            if (![self gpRelocateKnownPairedHostUUID:host.uuid
                                           toAddress:hostAddress]
                && [self getHostInDiscovery:host.uuid] == nil) {
                // Removed between the check above and the
                // relocation: do not hand back (and let a
                // manual add select/persist) a removed host.
                callback(nil, @"Discovery superseded");
                return;
            }
            callback(knownHost, @"Host information updated");
            return;
        }

        // Check if this is a new PC
        if (![self getHostInDiscovery:host.uuid]) {
            BOOL lanProven = NO; // Review-21 B2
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
                        lanProven = YES; // Review-21 B2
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
                // Review-21 B2: local scope of the entered
                // address itself, port stripped and hostname
                // resolved — inet_addr() on the raw entry
                // never matched "192.168.1.5:47989" or
                // "mypc.local", so STUN never ran for them.
                lanProven =
                    [DiscoveryManager gpHostAddressIsLocalScope:hostAddress];
            }

            if (prohibitedAddress) {
                callback(nil, prohibitedAddressMessage);
                return;
            }
            else if (lanProven) {
                // Don't send a STUN request if we're connected to a VPN. We'll likely get the VPN
                // gateway's external address rather than the external address of the LAN.
                // Audit-net P6: STUN user-disableable.
                BOOL gpStunEnabled =
                    [[NSUserDefaults standardUserDefaults] objectForKey:@"GPStunEnabled"] == nil
                    || [[NSUserDefaults standardUserDefaults] boolForKey:@"GPStunEnabled"];
                if (gpStunEnabled && ![Utils isActiveNetworkVPN]) {
                    // This host was discovered over a permissible LAN address, so we can update our
                    // external address for this host.
                    struct in_addr wanAddr = {0}; // Review-20 B2
                    int err = LiFindExternalAddressIP4("stun.moonlight-stream.org", 3478, &wanAddr.s_addr);
                    // Review-20 B2 + Review-21 B3: only a
                    // usable public IPv4 becomes the external
                    // address, via the shared external
                    // validation (special ranges included).
                    BOOL wanUsable = err == 0
                        && [Utils gpIsUsableIPv4HostOrder:ntohl(wanAddr.s_addr)
                                                 external:YES];
                    if (wanUsable) {
                        char addrStr[INET_ADDRSTRLEN];
                        inet_ntop(AF_INET, &wanAddr, addrStr, sizeof(addrStr));
                        // Review-26: keep the port. STUN used
                        // to overwrite the external address
                        // bare, discarding the ExternalPort
                        // populateHost: had just stored (WAN
                        // remap) — and for a custom-port host
                        // with no such tag, the entered port.
                        // A bare address read back as 47989.
                        unsigned short externalPort =
                            host.externalAddress.length > 0
                            ? [Utils addressPortStringToPort:host.externalAddress]
                            : [Utils addressPortStringToPort:hostAddress];
                        host.externalAddress = [Utils
                            addressAndPortToAddressPortString:
                                [NSString stringWithUTF8String:addrStr]
                                                         port:externalPort];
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
        // Review-26: removed since the baseline snapshot
        // (probe start, or sweep start for the scanner) —
        // do not resurrect it. The
        // generation check and the add are atomic under
        // the host-queue lock (recursive; removal bumps
        // the generation under the same lock), so a
        // removal cannot slip between them. The generation
        // is monotonic and never cleared on re-add, so a
        // moved generation with the host queued again
        // means removed AND deliberately re-added during
        // the probe: merging into the queued host is then
        // correct, and only a moved generation with the
        // host absent blocks the add.
        BOOL removedDuringProbe;
        BOOL addedToDiscovery = NO;
        @synchronized (_hostQueue) {
            BOOL generationMoved =
                [_removalGenerationsByUUID[host.uuid] unsignedIntegerValue]
                != [removalBaseline[host.uuid] unsignedIntegerValue];
            removedDuringProbe = generationMoved
                && [self getHostInDiscovery:host.uuid] == nil;
            if (!removedDuringProbe) {
                addedToDiscovery = [self addHostToDiscovery:host];
            }
        }
        if (removedDuringProbe) {
            callback(nil, @"Discovery superseded");
            return;
        }

        if (!addedToDiscovery) {
            // Review-26: hand back the known (merged) host
            // with the marker, so a manual re-add can select
            // and publish it instead of reporting success
            // for a PC nothing pointed at. Callers that must
            // not adopt known hosts (the subnet scanner)
            // key off the non-nil error.
            callback([self getHostInDiscovery:host.uuid] ?: host,
                     @"Host information updated");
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

// Review-16 L4: the key an existing paused entry for this
// host lives under — its current UUID, or the pre-rewrite
// UUID whose entry holds this exact object. Nil if the
// host is not paused by UUID.
- (NSString*) pausedKeyForHost:(TemporaryHost *)host {
    if (host.uuid.length > 0 && _pausedHostsByUUID[host.uuid] != nil) {
        return host.uuid;
    }
    for (NSString* uuid in _pausedHostsByUUID) {
        if (_pausedHostsByUUID[uuid] == host) {
            return uuid;
        }
    }
    return nil;
}

- (void) addPausedHost:(TemporaryHost *)host {
    NSString* key = [self pausedKeyForHost:host];
    if (key != nil) {
        _pausedCountsByUUID[key] =
            @([_pausedCountsByUUID[key] unsignedIntegerValue] + 1);
        return;
    }
    if ([_pausedUUIDlessHosts indexOfObjectIdenticalTo:host] != NSNotFound) {
        NSValue* pointer = [NSValue valueWithPointer:(__bridge void*)host];
        _pausedUUIDlessCounts[pointer] =
            @([_pausedUUIDlessCounts[pointer] unsignedIntegerValue] + 1);
        return;
    }
    if (host.uuid.length > 0) {
        _pausedHostsByUUID[host.uuid] = host;
        _pausedCountsByUUID[host.uuid] = @1;
    } else {
        [_pausedUUIDlessHosts addObject:host];
        _pausedUUIDlessCounts[[NSValue valueWithPointer:(__bridge void*)host]] = @1;
    }
}

// Review-16 L4: one resume balances one pause. Returns YES
// while other pauses still hold the host (polling must not
// restart yet).
- (BOOL) decrementPausedHost:(TemporaryHost *)host {
    NSString* key = [self pausedKeyForHost:host];
    if (key != nil) {
        NSUInteger count = [_pausedCountsByUUID[key] unsignedIntegerValue];
        if (count > 1) {
            _pausedCountsByUUID[key] = @(count - 1);
            return YES;
        }
        [_pausedHostsByUUID removeObjectForKey:key];
        [_pausedCountsByUUID removeObjectForKey:key];
        return NO;
    }
    NSUInteger identityIndex = [_pausedUUIDlessHosts indexOfObjectIdenticalTo:host];
    if (identityIndex != NSNotFound) {
        NSValue* pointer = [NSValue valueWithPointer:(__bridge void*)host];
        NSUInteger count = [_pausedUUIDlessCounts[pointer] unsignedIntegerValue];
        if (count > 1) {
            _pausedUUIDlessCounts[pointer] = @(count - 1);
            return YES;
        }
        [_pausedUUIDlessHosts removeObjectAtIndex:identityIndex];
        [_pausedUUIDlessCounts removeObjectForKey:pointer];
    }
    return NO;
}

// Force-clear every pause for this host (removal): the
// refcount dies with the queue entry.
- (void) removePausedHost:(TemporaryHost *)host {
    if (host.uuid.length > 0) {
        [_pausedHostsByUUID removeObjectForKey:host.uuid];
        [_pausedCountsByUUID removeObjectForKey:host.uuid];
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
    [_pausedCountsByUUID removeObjectsForKeys:staleKeys];
    NSUInteger identityIndex = [_pausedUUIDlessHosts indexOfObjectIdenticalTo:host];
    if (identityIndex != NSNotFound) {
        [_pausedUUIDlessHosts removeObjectAtIndex:identityIndex];
    }
    [_pausedUUIDlessCounts removeObjectForKey:
        [NSValue valueWithPointer:(__bridge void*)host]];
}

// Caller holds @synchronized (_hostQueue).
- (void) gpBumpDataVersionForUUIDLocked:(NSString*)uuid {
    if (uuid.length == 0) {
        return;
    }
    _dataVersionsByUUID[uuid] =
        @([_dataVersionsByUUID[uuid] unsignedIntegerValue] + 1);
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
    
    // The removal generation is deliberately NOT cleared
    // here: it is monotonic (see the ivar note), or a
    // remove -> re-add -> remove cycle aliases the value
    // an in-flight probe/save snapshotted. Consumers that
    // see the generation move recheck whether the host is
    // queued again before treating it as removed.
    TemporaryHost *existingHost = [self getHostInDiscovery:host.uuid];
    if (existingHost != nil) {
        // NB: Our logic here depends on the fact that we never propagate
        // the entire TemporaryHost to existingHost. In particular, when mDNS
        // discovers a PC and we poll it, we will do so over HTTP which will
        // not have accurate pair state. For a known paired
        // host the merge below is address relocation only:
        // state and codec support from an unauthenticated
        // sighting are not copied over the pinned record
        // (its HTTPS worker poll owns those fields).
        BOOL protectedExisting = existingHost.serverCert.length > 0
            || existingHost.pairState == PairStatePaired;
        if (protectedExisting) {
            // Review-32: relocation-only was honoured for
            // state/codec but not for the addresses
            // themselves — the merge below copied the
            // sighting's address/local/external/IPv6,
            // candidate list and cleared markers over the
            // pinned record, and the next worker save
            // persisted them. An impersonator claiming
            // the known UUID over mDNS + unauthenticated
            // HTTP (the identity probe proves only that
            // something at the address claims the UUID)
            // could thus rewrite where the paired host is
            // reached, permanently. For a protected host
            // the sighting may now move ONLY activeAddress,
            // in memory: it is not a persisted field, the
            // worker polls it first, and only its
            // pinned-HTTPS populate+save writes the new
            // address fields to the record. Stored
            // address/local/external/IPv6/candidates and
            // cleared markers are untouched pending that
            // authentication, so a failed pinned poll
            // leaves the known record exactly as it was
            // and the stored addresses remain in the poll
            // list behind the relocated active one.
            NSString *relocated = [TemporaryHost
                gpValidatedAddress:host.activeAddress
                          forField:@"address"];
            if (relocated == nil) {
                relocated = [TemporaryHost
                    gpValidatedAddress:host.localAddress
                              forField:@"address"];
            }
            if (relocated != nil
                && ![relocated isEqualToString:existingHost.activeAddress]) {
                existingHost.activeAddress = relocated;
                Log(LOG_D, @"Known paired host %@ sighted at %@; "
                    @"relocating activeAddress in memory pending "
                    @"pinned-HTTPS poll", existingHost.uuid, relocated);
            }
            [self gpBumpDataVersionForUUIDLocked:existingHost.uuid];
            if (![self isHostPaused:existingHost]) {
                // No-op unless discovery is running and no
                // worker is already polling this host; the
                // poll is what authenticates the relocation.
                [self gpStartWorkerForHostLocked:existingHost];
            }
            return NO;
        }

        // The sighting's activeAddress is the address that
        // actually answered (validated mDNS probe, worker
        // poll, manual add) — or, for a raw mDNS sighting,
        // its first-ranked candidate. When it is a
        // local-scope address it outranks the sighting's
        // localAddress/candidate order: the mDNS fallback
        // merge used to install the dead primary candidate
        // as localAddress and first candidate even though
        // activeAddress had been corrected to the answering
        // fallback, so every worker poll burned a timeout
        // on the dead address first (it polls address,
        // then localAddress, then candidates). Put the
        // answering address first in both.
        NSString *effectiveLocalAddress = host.localAddress;
        NSArray<NSString*> *effectiveCandidates =
            host.gpLocalAddressCandidates;
        NSString *activeLocal = [TemporaryHost
            gpValidatedAddress:host.activeAddress
                      forField:@"localAddress"];
        NSInteger activeRank = activeLocal != nil
            ? [Utils gpLocalRankForAddressPortString:activeLocal] : -1;
        BOOL activeIsLocalScope = (activeRank >= 0 && activeRank <= 2)
            || (activeRank >= 4 && activeRank <= 6);
        NSString *provenActiveKey = nil;
        if (activeIsLocalScope) {
            effectiveLocalAddress = activeLocal;
            NSString *activeKey = [Utils
                gpCanonicalAddressKeyForAddressPortString:activeLocal];
            provenActiveKey = activeKey;
            NSMutableArray<NSString*> *reordered =
                [NSMutableArray arrayWithObject:activeLocal];
            for (NSString *candidate in host.gpLocalAddressCandidates) {
                NSString *key = [Utils
                    gpCanonicalAddressKeyForAddressPortString:candidate];
                if (activeKey != nil && [key isEqualToString:activeKey]) {
                    continue; // canonical duplicate of the head
                }
                [reordered addObject:candidate];
            }
            effectiveCandidates = [reordered copy];
        }

        // Update address of existing host. Review-13 B-L12:
        // only non-empty values overwrite — an mDNS sighting
        // with empty fields used to blank the known addresses,
        // the active address and the online state. Values
        // are validated for their field's scope before
        // merging: a sighting carrying a private
        // externalAddress or junk local/ipv6 value must not
        // overwrite (or resurrect over) the known address.
        NSString *mergedAddress = [TemporaryHost
            gpValidatedAddress:host.address forField:@"address"];
        if (mergedAddress != nil) {
            existingHost.address = mergedAddress;
        } else if (provenActiveKey != nil
                   && existingHost.address.length > 0
                   && host.localAddress.length > 0) {
            // The worker polls address before localAddress:
            // if the stored address IS the sighting's dead
            // primary (the PC was added by that local IP),
            // relocate it to the answering address too, or
            // the dead address is still tried first every
            // round. A stored public/hostname address (not
            // canonically the dead primary) is untouched.
            NSString *storedKey = [Utils
                gpCanonicalAddressKeyForAddressPortString:existingHost.address];
            NSString *primaryKey = [Utils
                gpCanonicalAddressKeyForAddressPortString:host.localAddress];
            if (storedKey != nil && primaryKey != nil
                && [storedKey isEqualToString:primaryKey]
                && ![storedKey isEqualToString:provenActiveKey]) {
                existingHost.address = activeLocal;
            }
        }
        NSString *mergedLocal = [TemporaryHost
            gpValidatedAddress:effectiveLocalAddress
                      forField:@"localAddress"];
        if (mergedLocal != nil) {
            existingHost.localAddress = mergedLocal;
        }
        NSString *mergedIPv6 = [TemporaryHost
            gpValidatedAddress:host.ipv6Address
                      forField:@"ipv6Address"];
        if (mergedIPv6 != nil) {
            existingHost.ipv6Address = mergedIPv6;
        }
        NSString *mergedExternal = [TemporaryHost
            gpValidatedAddress:host.externalAddress
                      forField:@"externalAddress"];
        if (mergedExternal != nil) {
            existingHost.externalAddress = mergedExternal;
        }
        NSString *mergedActive = [TemporaryHost
            gpValidatedAddress:host.activeAddress forField:@"address"];
        if (mergedActive != nil) {
            existingHost.activeAddress = mergedActive;
        }
        // An explicitly cleared sighting field clears the
        // existing value only when that value is itself
        // junk/wrong-scope; a valid existing address (e.g.
        // STUN-learned external) survives a sighting that
        // merely pruned its own junk copy, and its marker
        // is pruned below as repopulated.
        if (host.address.length == 0
            && [host.gpClearedAddressFields containsObject:@"address"]
            && [TemporaryHost gpValidatedAddress:existingHost.address
                                        forField:@"address"] == nil) {
            existingHost.address = nil;
        }
        if (effectiveLocalAddress.length == 0
            && [host.gpClearedAddressFields containsObject:@"localAddress"]
            && [TemporaryHost gpValidatedAddress:existingHost.localAddress
                                        forField:@"localAddress"] == nil) {
            existingHost.localAddress = nil;
        }
        if (host.externalAddress.length == 0
            && [host.gpClearedAddressFields containsObject:@"externalAddress"]
            && [TemporaryHost gpValidatedAddress:existingHost.externalAddress
                                        forField:@"externalAddress"] == nil) {
            existingHost.externalAddress = nil;
        }
        if (host.ipv6Address.length == 0
            && [host.gpClearedAddressFields containsObject:@"ipv6Address"]
            && [TemporaryHost gpValidatedAddress:existingHost.ipv6Address
                                        forField:@"ipv6Address"] == nil) {
            existingHost.ipv6Address = nil;
        }
        if (effectiveCandidates.count > 0) {
            // Review-20 B1, validated: only usable ranked
            // candidates merge, capped like every producer.
            NSMutableArray<NSString*> *candidates =
                [NSMutableArray array];
            for (NSString *candidate in effectiveCandidates) {
                NSString *validated = [TemporaryHost
                    gpValidatedAddress:candidate
                              forField:@"localAddress"];
                if (validated != nil
                    && [Utils gpLocalRankForAddressPortString:validated] >= 0) {
                    [candidates addObject:validated];
                    if (candidates.count >= 8) break;
                }
            }
            if (candidates.count > 0) {
                existingHost.gpLocalAddressCandidates =
                    [candidates copy];
            }
        } else if (effectiveLocalAddress.length > 0
                   && host.activeAddress.length > 0) {
            // Review-22 B2: a sighting that reached the host
            // on a local address outside the existing
            // candidate list (canonical comparison) proves
            // that list stale — clear it instead of merging
            // the old candidates back into every poll. A
            // sighting with no proven local address (empty
            // mDNS/DB merge) leaves candidates untouched.
            NSString *localKey = [Utils
                gpCanonicalAddressKeyForAddressPortString:effectiveLocalAddress];
            NSString *activeKey = [Utils
                gpCanonicalAddressKeyForAddressPortString:host.activeAddress];
            BOOL provenLocal = localKey != nil
                && [localKey isEqualToString:activeKey];
            BOOL listed = NO;
            for (NSString *candidate in existingHost.gpLocalAddressCandidates) {
                NSString *key = [Utils
                    gpCanonicalAddressKeyForAddressPortString:candidate];
                if (localKey != nil && [key isEqualToString:localKey]) {
                    listed = YES;
                    break;
                }
            }
            if (provenLocal && !listed) {
                existingHost.gpLocalAddressCandidates = nil;
            }
        }
        // v2.60 group C: Apollo extensions merge only
        // when the sighting actually carried them — a
        // sighting without the tags (HTTP, mDNS) must not
        // clear what paired HTTPS reported.
        if (host.gpApolloPermission != nil) {
            existingHost.gpApolloPermission = host.gpApolloPermission;
        }
        if (host.gpServerCommands != nil) {
            existingHost.gpServerCommands = host.gpServerCommands;
        }
        if (host.gpClearedAddressFields.count > 0) {
            NSMutableSet<NSString*> *cleared = [NSMutableSet
                setWithSet:existingHost.gpClearedAddressFields ?: [NSSet set]];
            [cleared unionSet:host.gpClearedAddressFields];
            existingHost.gpClearedAddressFields = [cleared copy];
        }
        // Markers for fields this merge (or an earlier
        // repopulate) filled are stale — prune them so
        // they cannot block merge-back or persist a clear
        // over the valid value later.
        [existingHost gpPruneClearedAddressFieldsForRepopulatedFields];
        if (!protectedExisting && host.state != StateUnknown) {
            existingHost.state = host.state;
        }
        // Review-26: codec support merges only when the
        // sighting actually reported it. It was never
        // copied, so an mDNS sighting's fresh codec info
        // was dropped; copying unconditionally would let
        // a sighting with no codec tag (0) wipe the known
        // support the stream config negotiates from.
        if (!protectedExisting && host.serverCodecModeSupport != 0) {
            existingHost.serverCodecModeSupport =
                host.serverCodecModeSupport;
        }
        [self gpBumpDataVersionForUUIDLocked:existingHost.uuid];
        return NO;
    }
    else {
        @synchronized (_hostQueue) {
            [self gpBumpDataVersionForUUIDLocked:host.uuid];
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
        if (host.uuid.length > 0) {
            // Review-16 H1: per-host generation for the
            // worker save recheck.
            _removalGenerationsByUUID[host.uuid] =
                @([_removalGenerationsByUUID[host.uuid] unsignedIntegerValue] + 1);
            [self gpBumpDataVersionForUUIDLocked:host.uuid];
        }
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
        // A pausing operation owns the host now: invalidate
        // any worker snapshot taken before the pause so its
        // conditional save cannot land under the operation.
        [self gpBumpDataVersionForUUIDLocked:host.uuid];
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
        // Review-16 L4: balance one pause; while other
        // pauses still hold this host, polling stays off.
        if ([self decrementPausedHost:host]) {
            return;
        }
        [self gpStartWorkerForHostLocked:host];
    }
}

// Review-16 L4: unpaired repoll kick (see the header) —
// never decrements another operation's pause.
- (void) repollHostIfNotPaused:(TemporaryHost *)host {
    @synchronized (_hostQueue) {
        if ([self isHostPaused:host]) {
            return;
        }
        [self gpStartWorkerForHostLocked:host];
    }
}

// Caller holds @synchronized (_hostQueue).
- (void) gpStartWorkerForHostLocked:(TemporaryHost *)host {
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
    // host.
    // Review-26: a fresh mDNS sighting has NO UUID (the poll
    // is what learns it), so the UUID-keyed check above
    // never fired for real sightings — and a PAUSED host
    // (activation/quit/app-list in flight, worker cancelled
    // by the pause) was polled off-queue anyway, exactly
    // what the pause exists to prevent. Match the sighting
    // to a queued host by its local addresses (canonical
    // identity; the shared STUN external address is not
    // identity and is excluded), and merge-only when that
    // host is paused or already being polled — but only
    // after the sighting's UUID is validated against the
    // known host (below). An address match alone is not
    // identity: a different PC can now hold a known host's
    // address (DHCP reuse), and merging its sighting
    // unvalidated overwrote the known host's addresses,
    // candidates and codec support with the stranger's.
    // An unmatched sighting, or a matched host neither
    // paused nor polled, still polls below: the poll
    // validates identity, so a different PC now at a known
    // address is added as itself, not merged into the
    // known host. (No codec seeding from the known host:
    // the merge copies codec support only when the
    // sighting reported it, and seeding an unvalidated
    // sighting could carry the known host's codec support
    // onto a different PC.)
    NSString *knownUUIDToValidate = nil;
    // Review-27: the sighting address that matched the
    // known host, kept for the identity probe below.
    NSString *matchedAddressToValidate = nil;
    @synchronized (_hostQueue) {
        TemporaryHost *known = host.uuid.length > 0
            ? [self getHostInDiscovery:host.uuid] : nil;
        NSString *matchedAddress = nil;
        if (known == nil) {
            NSMutableDictionary<NSString*, NSString*> *sightingKeys =
                [NSMutableDictionary dictionary];
            NSMutableArray<NSString*> *sightingAddresses =
                [NSMutableArray array];
            if (host.localAddress.length > 0) {
                [sightingAddresses addObject:host.localAddress];
            }
            if (host.activeAddress.length > 0) {
                [sightingAddresses addObject:host.activeAddress];
            }
            if (host.ipv6Address.length > 0) {
                [sightingAddresses addObject:host.ipv6Address];
            }
            [sightingAddresses addObjectsFromArray:
                host.gpLocalAddressCandidates ?: @[]];
            for (NSString *address in sightingAddresses) {
                // Port is part of the identity: two PCs
                // can share one IP on different ports.
                NSString *key = [Utils
                    gpCanonicalAddressKeyForAddressPortString:address];
                key = key != nil
                    ? [NSString stringWithFormat:@"%@|%u", key,
                       [Utils addressPortStringToPort:address]]
                    : address;
                if (key.length > 0 && sightingKeys[key] == nil) {
                    sightingKeys[key] = address;
                }
            }
            for (TemporaryHost *queued in _hostQueue) {
                NSMutableArray<NSString*> *queuedAddresses =
                    [NSMutableArray array];
                if (queued.address.length > 0) {
                    [queuedAddresses addObject:queued.address];
                }
                if (queued.localAddress.length > 0) {
                    [queuedAddresses addObject:queued.localAddress];
                }
                if (queued.activeAddress.length > 0) {
                    [queuedAddresses addObject:queued.activeAddress];
                }
                if (queued.ipv6Address.length > 0) {
                    [queuedAddresses addObject:queued.ipv6Address];
                }
                [queuedAddresses addObjectsFromArray:
                    queued.gpLocalAddressCandidates ?: @[]];
                for (NSString *address in queuedAddresses) {
                    NSString *key = [Utils
                        gpCanonicalAddressKeyForAddressPortString:address];
                    key = key != nil
                        ? [NSString stringWithFormat:@"%@|%u", key,
                           [Utils addressPortStringToPort:address]]
                        : address;
                    if (key.length > 0 && sightingKeys[key] != nil) {
                        known = queued;
                        matchedAddress = sightingKeys[key];
                        break;
                    }
                }
                if (known != nil) {
                    break;
                }
            }
        }
        if (known != nil) {
            BOOL workerRunning = NO;
            for (DiscoveryWorker* worker in [_opQueue operations]) {
                if (![worker isCancelled] && [self worker:worker matchesHost:known]) {
                    workerRunning = YES;
                    break;
                }
            }
            if (workerRunning || [self isHostPaused:known]) {
                if (host.uuid.length > 0) {
                    // Matched by UUID above, so the sighting
                    // already carries the known identity.
                    [self addHostToDiscovery:host]; // merge only
                    return;
                }
                if (known.uuid.length == 0) {
                    return; // no identity to validate against
                }
                // Address-matched only: validate the UUID
                // before merging (outside the lock, below).
                knownUUIDToValidate = [known.uuid copy];
                matchedAddressToValidate = [matchedAddress copy];
            }
        }
    }
    if (knownUUIDToValidate != nil) {
        // Read-only identity probe of the sighting's own
        // address. It populates and saves nothing — the
        // pause still blocks the worker's populate/save of
        // the known host — it only answers "is the PC at
        // this address still the known host?" Fast-fail
        // HTTP; the primary already is HTTP.
        NSString *probeAddress = host.activeAddress.length > 0
            ? host.activeAddress
            : (host.localAddress.length > 0
               ? host.localAddress
               : (host.gpLocalAddressCandidates.firstObject
                  ?: host.ipv6Address));
        // Review-27: fall back to the address that matched
        // the known host when the primary probe is
        // inconclusive. The primary is the sighting's
        // first-ranked candidate, which can be a dead
        // interface address; probing only it left a
        // genuine sighting unvalidated (never merged)
        // even though the matched address would have
        // answered as the known host. A definitive answer
        // (the known UUID, or a different one) at either
        // address stops the loop — a different PC at the
        // primary must not be overridden by the matched
        // address, or its addresses would merge into the
        // known host.
        NSMutableArray<NSString*> *probeAddresses =
            [NSMutableArray array];
        if (probeAddress.length > 0) {
            [probeAddresses addObject:probeAddress];
        }
        if (matchedAddressToValidate.length > 0) {
            NSString *primaryKey = probeAddress.length > 0
                ? [Utils gpCanonicalAddressKeyForAddressPortString:probeAddress]
                : nil;
            NSString *matchedKey = [Utils
                gpCanonicalAddressKeyForAddressPortString:matchedAddressToValidate];
            BOOL sameAddress = primaryKey != nil && matchedKey != nil
                ? [primaryKey isEqualToString:matchedKey]
                    && [Utils addressPortStringToPort:probeAddress]
                        == [Utils addressPortStringToPort:matchedAddressToValidate]
                : [probeAddress isEqualToString:matchedAddressToValidate];
            if (!sameAddress) {
                [probeAddresses addObject:matchedAddressToValidate];
            }
        }
        if (probeAddresses.count == 0) {
            return; // unvalidated: never merge
        }
        BOOL identifiedAsDifferentHost = NO;
        for (NSString *address in probeAddresses) {
            HttpManager *probeMan = [[HttpManager alloc]
                initWithAddress:address httpsPort:0 serverCert:nil];
            ServerInfoResponse *probeResp =
                [[ServerInfoResponse alloc] init];
            [probeMan executeRequestSynchronously:
                [HttpRequest requestForResponse:probeResp
                                 withUrlRequest:[probeMan newHttpServerInfoRequest:true]]];
            if ([probeResp isStatusOk]
                && [probeResp gpIsForHostUUID:knownUUIDToValidate]) {
                // Validated: merge under the known identity,
                // rechecking discovery/removal and that the
                // known host is still queued, atomically with
                // the merge. The answering address becomes
                // the active one — merging the sighting's
                // dead primary over the known host's active
                // address would undo the fallback. The merge
                // likewise installs it as localAddress and
                // first candidate (see
                // gpAddHostToDiscoveryLocked:), so the
                // worker does not poll the dead primary
                // first on every round.
                @synchronized (_hostQueue) {
                    if (!shouldDiscover
                        || removalGeneration != _removalGeneration
                        || [self getHostInDiscovery:knownUUIDToValidate] == nil) {
                        return;
                    }
                    host.uuid = knownUUIDToValidate;
                    host.activeAddress = address;
                    [self addHostToDiscovery:host]; // merge only
                }
                return;
            }
            if ([probeResp isStatusOk]
                && [probeResp gpIsForHostUUID:nil]) {
                // Identified as a DIFFERENT PC now at a known
                // address: fall through to the poll below, which
                // adds it as itself. The known host is untouched.
                Log(LOG_D, @"mDNS sighting at %@ is a different host than %@",
                    address, knownUUIDToValidate);
                identifiedAsDifferentHost = YES;
                break;
            }
            // No answer, or an answer with no UUID:
            // inconclusive at this address — try the
            // matched-address fallback before giving up.
        }
        // Unvalidated at every probed address: the sighting
        // must not merge into the known host. The known
        // host's worker (or its resume) still polls the
        // matched address and validates identity there.
        if (!identifiedAsDifferentHost) {
            Log(LOG_D, @"mDNS sighting at %@ not validated as %@; not merging",
                probeAddresses.firstObject, knownUUIDToValidate);
            return;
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
    NSArray *hostsSnapshot = nil;
    @synchronized (_hostQueue) {
        if (!shouldDiscover || removalGeneration != _removalGeneration) {
            return;
        }
        if ([self addHostToDiscovery:host]) {
            Log(LOG_D, @"Found new host through MDNS: %@:", host.name);
            // Review-16 H1: snapshot under the lock, call
            // back outside it — no callback (which may
            // synchronously touch the main queue / Core
            // Data) runs while holding the host-queue lock.
            hostsSnapshot = [_hostQueue copy];
        } else {
            Log(LOG_D, @"Found existing host through MDNS: %@", host.name);
        }
    }
    if (hostsSnapshot != nil) {
        // removalGeneration was rechecked equal inside the
        // lock above, so it is the snapshot's stamp.
        [self gpNotifyHosts:hostsSnapshot
          removalGeneration:removalGeneration];
    }
}

// Review-27: stamped callback when the consumer supports
// it, plain list otherwise (legacy UI).
- (void) gpNotifyHosts:(NSArray*)hosts
     removalGeneration:(NSUInteger)removalGeneration {
    if ([_callback respondsToSelector:
            @selector(updateAllHosts:removalGeneration:)]) {
        [_callback updateAllHosts:hosts
                removalGeneration:removalGeneration];
    } else {
        [_callback updateAllHosts:hosts];
    }
}

- (NSUInteger) gpRemovalGeneration {
    @synchronized (_hostQueue) {
        return _removalGeneration;
    }
}

- (NSArray*) gpHostsSnapshot {
    @synchronized (_hostQueue) {
        return [_hostQueue copy];
    }
}

- (NSDictionary<NSString*, NSNumber*>*) gpRemovalGenerationsSnapshot {
    @synchronized (_hostQueue) {
        return [_removalGenerationsByUUID copy];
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
    // Review-16 H1: weak capture — the manager owns the
    // operation queue that owns queued workers, so a strong
    // capture would cycle. The lock is recursive, so these
    // are safe to call from inside the worker's locked
    // snapshot section as well as after it.
    __weak DiscoveryManager *weakSelf = self;
    worker.gpRemovalGenerationForUUID = ^NSUInteger(NSString *uuid) {
        DiscoveryManager *strongSelf = weakSelf;
        if (strongSelf == nil || uuid.length == 0) {
            return 0;
        }
        @synchronized (strongSelf->_hostQueue) {
            return [strongSelf->_removalGenerationsByUUID[uuid]
                unsignedIntegerValue];
        }
    };
    worker.gpHostIsQueued = ^BOOL(NSString *uuid) {
        DiscoveryManager *strongSelf = weakSelf;
        return strongSelf != nil && uuid.length > 0
            && [strongSelf getHostInDiscovery:uuid] != nil;
    };
    worker.gpDataVersionForUUID = ^NSUInteger(NSString *uuid) {
        DiscoveryManager *strongSelf = weakSelf;
        if (strongSelf == nil || uuid.length == 0) {
            return 0;
        }
        @synchronized (strongSelf->_hostQueue) {
            return [strongSelf->_dataVersionsByUUID[uuid]
                unsignedIntegerValue];
        }
    };
    worker.gpHostIsPaused = ^BOOL(NSString *uuid) {
        DiscoveryManager *strongSelf = weakSelf;
        if (strongSelf == nil || uuid.length == 0) {
            return NO;
        }
        @synchronized (strongSelf->_hostQueue) {
            TemporaryHost *queued =
                [strongSelf getHostInDiscovery:uuid];
            return queued != nil
                && [strongSelf isHostPaused:queued];
        }
    };
    // Review-31: registry check by learned UUID (see
    // DiscoveryWorker.h). The relocation helper is the
    // check: it returns YES only for a queued protected
    // host, and moves that host's activeAddress in memory
    // to the sighting address pending its pinned poll.
    worker.gpHandleUnauthenticatedKnownPairedHost =
        ^BOOL(NSString *uuid, NSString *address) {
            DiscoveryManager *strongSelf = weakSelf;
            return strongSelf != nil
                && [strongSelf gpRelocateKnownPairedHostUUID:uuid
                                                   toAddress:address];
        };
    return worker;
}

@end
