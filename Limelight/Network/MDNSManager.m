//
//  MDNSManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/14/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "MDNSManager.h"
#import "TemporaryHost.h"

#include <arpa/inet.h>

#include <Limelight.h>

@implementation MDNSManager {
    NSNetServiceBrowser* mDNSBrowser;
    NSMutableArray* services;
    BOOL scanActive;
    BOOL timerPending;
    NSUInteger searchGeneration; // Review-19 B1
    NSMutableSet* retryPending; // Review-14 B-F13
}

static NSString* NV_SERVICE_TYPE = @"_nvstream._tcp";

- (id) initWithCallback:(id<MDNSCallback>)callback {
    self = [super init];
    
    self.callback = callback;
    
    scanActive = FALSE;
    
    mDNSBrowser = [[NSNetServiceBrowser alloc] init];
    [mDNSBrowser setDelegate:self];
    
    services = [[NSMutableArray alloc] init];
    retryPending = [[NSMutableSet alloc] init];
    
    return self;
}

// Review-12 B-L13: scanActive/timerPending/services are
// touched from main, browser-delegate and timer threads.
- (BOOL) gpScanActive {
    @synchronized (self) {
        return scanActive;
    }
}

- (void) searchForHosts {
    NSUInteger generation;
    @synchronized (self) {
        if (scanActive) {
            return;
        }
        Log(LOG_I, @"Starting mDNS discovery");
        scanActive = TRUE;
        // Review-19 B1: every scan owns a generation. The old
        // timerPending flag raced stop/start: a timer that had
        // checked scanActive (stopped) but not yet cleared
        // timerPending let a fresh searchForHosts see the flag
        // still set and start no timer chain, then cleared it
        // and returned — an active scan whose search was never
        // restarted again.
        generation = ++searchGeneration;
        timerPending = TRUE;
    }
    // Just invoke the timer callback to save a little code
    [self gpStartSearchTimerWithGeneration:generation];
}

- (void) stopSearching {
    BOOL wasActive;
    @synchronized (self) { // Review-12 B-L13
        wasActive = scanActive;
        scanActive = FALSE;
        searchGeneration++; // Review-19 B1: retire pending timers
        timerPending = FALSE;
        // Review-15 B5: pending retries die with the scan —
        // left in the set, they blocked every future retry
        // for that service (the timer callback returned
        // early while stopped, without removing its entry).
        [retryPending removeAllObjects];
    }
    if (!wasActive) {
        return;
    }
    Log(LOG_I, @"Stopping mDNS discovery");
    [mDNSBrowser stop];
}

- (void) forgetHosts {
    @synchronized (self) { // Review-12 B-L13
        [services removeAllObjects];
        [retryPending removeAllObjects]; // Review-15 B5
    }
}

+ (NSString*)sockAddrToString:(NSData*)addrData {
    // Review-13 B-L14: never cast a short/unknown-family
    // buffer to sockaddr_in6 and read past its end.
    if (addrData.length < sizeof(struct sockaddr)) {
        return nil;
    }
    char addrStr[INET6_ADDRSTRLEN];
    struct sockaddr* addr = (struct sockaddr*)[addrData bytes];
    if (addr->sa_family == AF_INET
        && addrData.length >= sizeof(struct sockaddr_in)) {
        struct sockaddr_in* sin = (struct sockaddr_in*)addr;
        uint32_t h = ntohl(sin->sin_addr.s_addr);
        unsigned short port = ntohs(sin->sin_port);
        // Review-14 B-F13: port 0 / unspecified / loopback /
        // multicast / reserved mDNS records are not a host.
        // Review-21 B3: same special-range validation as
        // STUN/reported addresses (documentation, benchmarking
        // and IETF-special records are not a host either).
        if (port == 0
            || ![Utils gpIsUsableIPv4HostOrder:h external:NO]) {
            return nil;
        }
        inet_ntop(addr->sa_family, &sin->sin_addr, addrStr, sizeof(addrStr));
        return [NSString stringWithFormat: @"%s:%u", addrStr, port];
    }
    else if (addr->sa_family == AF_INET6
             && addrData.length >= sizeof(struct sockaddr_in6)) {
        struct sockaddr_in6* sin6 = (struct sockaddr_in6*)addr;
        unsigned short port = ntohs(sin6->sin6_port);
        // Review-14 B-F13 + Review-20 B1 (link-local without
        // a scope ID names no interface and cannot be dialed)
        // + Review-21 B3: one shared validation — special
        // ranges (documentation/benchmarking/ORCHID/discard/
        // mapped/NAT64) are not a host on any path.
        if (port == 0
            || ![Utils gpIsUsableIPv6Bytes:sin6->sin6_addr.s6_addr
                                  external:NO
                                  hasScope:sin6->sin6_scope_id != 0]) {
            return nil;
        }
        inet_ntop(addr->sa_family, &sin6->sin6_addr, addrStr, sizeof(addrStr));
        if (sin6->sin6_scope_id != 0
            && IN6_IS_ADDR_LINKLOCAL(&sin6->sin6_addr)) {
            // Only link-local keeps its zone; a scope id on a
            // global/ULA record names no interface for that
            // address and must not be stored/dialed as one.
            return [NSString stringWithFormat: @"[%s%%%u]:%u", addrStr, sin6->sin6_scope_id, port];
        }
        else {
            return [NSString stringWithFormat: @"[%s]:%u", addrStr, port];
        }
    }
    return nil;
}

+ (BOOL)isAddress:(uint8_t*)address inSubnet:(uint8_t*)subnet netmask:(int)bits {
    for (int i = 0; i < bits; i++) {
        uint8_t mask = 0x80 >> (i % 8); // Review-10 B-L3: prefix bits are MSB-first
        if ((address[i / 8] & mask) != (subnet[i / 8] & mask)) {
            return NO;
        }
    }
    return YES;
}

+ (BOOL)isLocalIpv6Address:(NSData*)addrData {
    if (addrData.length < sizeof(struct sockaddr_in6)) {
        return NO; // Review-13 B-L14
    }
    struct sockaddr_in6* sin6 = (struct sockaddr_in6*)[addrData bytes];
    if (sin6->sin6_family != AF_INET6) {
        return NO;
    }
    
    uint8_t* addrBytes = sin6->sin6_addr.s6_addr;
    // Review-9 B-L1: sized for the longest prefix checked
    // (zero-filled), never a 2-byte buffer read past its end.
    uint8_t prefix[16] = {0};
    
    // fe80::/10
    prefix[0] = 0xfe;
    prefix[1] = 0x80;
    if ([MDNSManager isAddress:addrBytes inSubnet:prefix netmask:10]) {
        // Link-local
        return YES;
    }
    
    // fec0::/10
    prefix[0] = 0xfe;
    prefix[1] = 0xc0;
    if ([MDNSManager isAddress:addrBytes inSubnet:prefix netmask:10]) {
        // Site local
        return YES;
    }
    
    // fc00::/7
    prefix[0] = 0xfc;
    prefix[1] = 0x00;
    if ([MDNSManager isAddress:addrBytes inSubnet:prefix netmask:7]) {
        // ULA
        return YES;
    }
    
    return NO;
}

+ (NSString*)getBestIpv6Address:(NSArray<NSData*>*)addresses {
    for (NSData* addrData in addresses) {
        if (addrData.length < sizeof(struct sockaddr_in6)) {
            continue; // Review-13 B-L14
        }
        struct sockaddr_in6* sin6 = (struct sockaddr_in6*)[addrData bytes];
        if (sin6->sin6_family != AF_INET6) {
            continue;
        }
        // Review-21 B3: best-global means the same external
        // scope every other path uses — global unicast only,
        // no local/site/link-local, documentation,
        // benchmarking, ORCHID, discard, mapped/NAT64, and
        // no Teredo/6to4 (their embedded IPv4 decides
        // reachability). This used to accept e.g.
        // 2001:db8::/32 documentation and 100::/64 discard
        // records as the host's global address.
        if (![Utils gpIsUsableIPv6Bytes:sin6->sin6_addr.s6_addr
                               external:YES
                               hasScope:sin6->sin6_scope_id != 0]) {
            continue;
        }
        // Review-15 B6: a rejected record (port 0 etc.) yields
        // nil — keep looking instead of returning nil over
        // later usable addresses.
        NSString *candidate = [MDNSManager sockAddrToString:addrData];
        if (candidate != nil) {
            return candidate;
        }
    }

    return nil;
}

// Review-20 B1: local-address ranking. mDNS returns every
// interface's address in no useful order; taking the first
// IPv4 could pick a link-local/CGNAT/public address over
// the LAN one and the host never answered. RFC1918 first,
// then CGNAT (100.64/10, Tailscale-style), then link-local
// (169.254/16), then anything else. Lower is better;
// -1 = not a usable candidate of this family.
+ (NSInteger)gpIpv4LocalRank:(NSData*)addrData {
    if (addrData.length < sizeof(struct sockaddr_in)) {
        return -1;
    }
    struct sockaddr_in* sin = (struct sockaddr_in*)[addrData bytes];
    if (sin->sin_family != AF_INET) {
        return -1;
    }
    uint32_t h = ntohl(sin->sin_addr.s_addr);
    // Review-21 B3: unusable/special IPv4 is not a candidate
    // at any rank (it used to rank 3, "other", and only the
    // sockAddrToString: nil kept some of them out).
    if (![Utils gpIsUsableIPv4HostOrder:h external:NO]) {
        return -1;
    }
    uint32_t a = h >> 24, b = (h >> 16) & 0xFF;
    if (a == 10 || (a == 172 && b >= 16 && b <= 31)
        || (a == 192 && b == 168)) {
        return 0; // RFC1918
    }
    if (a == 100 && b >= 64 && b <= 127) {
        return 1; // CGNAT shared address space
    }
    if (a == 169 && b == 254) {
        return 2; // link-local
    }
    return 3;
}

+ (NSInteger)gpIpv6LocalRank:(NSData*)addrData {
    if (![MDNSManager isLocalIpv6Address:addrData]) {
        return -1;
    }
    struct sockaddr_in6* sin6 = (struct sockaddr_in6*)[addrData bytes];
    uint8_t* bytes = sin6->sin6_addr.s6_addr;
    if ((bytes[0] & 0xFE) == 0xFC) {
        return 0; // ULA fc00::/7
    }
    if (IN6_IS_ADDR_LINKLOCAL(&sin6->sin6_addr)) {
        // fe80::/10: only usable with a scope ID (also
        // enforced in sockAddrToString:).
        return sin6->sin6_scope_id != 0 ? 2 : -1;
    }
    return 1; // site-local fec0::/10
}

- (void)netServiceDidResolveAddress:(NSNetService *)service {
    // Review-9 B-L3: a resolve finishing after discovery
    // stopped (e.g. pairing began) must not deliver a host
    // and restart polling.
    if (![self gpScanActive]) {
        return;
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<NSData*>* addresses = [service addresses];
        // Raw cap BEFORE dedupe: dedupe-first (below) must
        // not iterate an unbounded record list from a
        // hostile/broken responder. 256 raw records still
        // leaves ample room for dedupe to surface distinct
        // candidates before the 32-record cap.
        if (addresses.count > 256) {
            addresses = [addresses subarrayWithRange:NSMakeRange(0, 256)];
        }
        // Review-23 B1: dedupe BEFORE the cap, by canonical
        // identity (zone-canonical, port ignored). The cap
        // used to run first and candidate dedupe was exact
        // string match, so 32 records of one address in
        // different textual/zone/port forms crowded every
        // real candidate out of the list, and the same
        // scoped address filled several of the 8 candidate
        // slots. First occurrence wins (order/rank kept);
        // records with no canonical identity dedupe on
        // their raw bytes.
        {
            NSMutableArray<NSData*>* dedupedAddresses =
                [NSMutableArray array];
            NSMutableSet* seenAddresses = [NSMutableSet set];
            for (NSData* addrData in addresses) {
                NSString* candidate =
                    [MDNSManager sockAddrToString:addrData];
                id key = candidate != nil
                    ? ([Utils gpCanonicalAddressKeyForAddressPortString:candidate]
                       ?: candidate)
                    : (id)addrData;
                if ([seenAddresses containsObject:key]) {
                    continue;
                }
                [seenAddresses addObject:key];
                [dedupedAddresses addObject:addrData];
            }
            addresses = dedupedAddresses;
        }
        if (addresses.count > 32) { // Review-14 B-F13 cap
            addresses = [addresses subarrayWithRange:NSMakeRange(0, 32)];
        }
        
        for (NSData* addrData in addresses) {
            Log(LOG_D, @"Resolved mDNS address"); // audit-net V15
        }
        
        TemporaryHost* host = [[TemporaryHost alloc] init];

        // Review-20 B1: rank every usable local candidate
        // instead of taking the first record. IPv4 candidates
        // (RFC1918 > CGNAT > link-local > other) come before
        // local IPv6 (ULA > site-local > scoped link-local);
        // fe80 without a scope is rejected outright. The
        // ranked list is retained on the host so the worker
        // can fall through to the next candidate.
        NSMutableArray<NSString*>* candidates = [NSMutableArray array];
        // Review-23 B1: canonical dedupe (see above) — the
        // 8-slot cap below must spend slots on distinct
        // addresses, not textual variants of one.
        NSMutableSet<NSString*>* seenCandidateKeys = [NSMutableSet set];
        for (NSInteger rank = 0; rank <= 3; rank++) {
            for (NSData* addrData in addresses) {
                if ([MDNSManager gpIpv4LocalRank:addrData] != rank) {
                    continue;
                }
                NSString* candidate = [MDNSManager sockAddrToString:addrData];
                NSString* key = candidate != nil
                    ? ([Utils gpCanonicalAddressKeyForAddressPortString:candidate]
                       ?: candidate) : nil;
                if (candidate != nil
                    && ![seenCandidateKeys containsObject:key]) {
                    [seenCandidateKeys addObject:key];
                    [candidates addObject:candidate];
                }
            }
        }
        BOOL hasUsableIpv4 = candidates.count > 0;
        for (NSInteger rank = 0; rank <= 2; rank++) {
            for (NSData* addrData in addresses) {
                if ([MDNSManager gpIpv6LocalRank:addrData] != rank) {
                    continue;
                }
                NSString* candidate = [MDNSManager sockAddrToString:addrData];
                NSString* key = candidate != nil
                    ? ([Utils gpCanonicalAddressKeyForAddressPortString:candidate]
                       ?: candidate) : nil;
                if (candidate != nil
                    && ![seenCandidateKeys containsObject:key]) {
                    [seenCandidateKeys addObject:key];
                    [candidates addObject:candidate];
                }
            }
        }
        if (candidates.count > 8) {
            candidates = [[candidates subarrayWithRange:NSMakeRange(0, 8)] mutableCopy];
        }
        host.gpLocalAddressCandidates = candidates.count > 0 ? [candidates copy] : nil;
        host.localAddress = candidates.firstObject;
        if (host.localAddress != nil) {
            Log(LOG_D, @"Local address chosen: %@ -> %@ (%lu candidates)",
                [service hostName], host.localAddress,
                (unsigned long)candidates.count);
        }

        // Review-20 B2: STUN once, and only after a usable
        // IPv4 local address validated. It used to run inside
        // the per-record loop — once per IPv4 record, before
        // that record was even validated, so rejected records
        // still triggered (repeated) STUN requests.
        // Don't send a STUN request if we're connected to a VPN. We'll likely get the VPN
        // gateway's external address rather than the external address of the LAN.
        // Audit-net P6: STUN is user-disableable (Settings).
        BOOL gpStunEnabled =
            [[NSUserDefaults standardUserDefaults] objectForKey:@"GPStunEnabled"] == nil
            || [[NSUserDefaults standardUserDefaults] boolForKey:@"GPStunEnabled"];
        if (hasUsableIpv4 && gpStunEnabled && ![Utils isActiveNetworkVPN]) {
            // Since we discovered this host over IPv4 mDNS, we know we're on the same network
            // as the PC and we can use our current WAN address as a likely candidate
            // for our PC's external address.
            struct in_addr wanAddr = {0}; // Review-15 B6: was uninitialised on STUN failure
            int err = LiFindExternalAddressIP4("stun.moonlight-stream.org", 3478, &wanAddr.s_addr);
            // Review-21 B3: shared external validation — STUN
            // used to accept documentation/benchmarking/IETF
            // special results the reported-external check
            // rejects, and stored them as the WAN address.
            BOOL wanUsable = err == 0
                && [Utils gpIsUsableIPv4HostOrder:ntohl(wanAddr.s_addr)
                                         external:YES];
            if (wanUsable) { // Review-14 B-F13 STUN scope
                char addrStr[INET_ADDRSTRLEN];
                inet_ntop(AF_INET, &wanAddr, addrStr, sizeof(addrStr));
                // Review-26: store the HTTP port with the
                // STUN address (the mDNS record's port, via
                // the chosen local address). Bare, it read
                // back as 47989 and a custom-port host's
                // external address pointed at a dead port
                // until a serverinfo ExternalPort tag
                // happened to repair it.
                host.externalAddress = [Utils
                    addressAndPortToAddressPortString:
                        [NSString stringWithUTF8String:addrStr]
                                                 port:[Utils addressPortStringToPort:host.localAddress]];
                Log(LOG_D, @"External IPv4 address (STUN): %@ -> %@", [service hostName], host.externalAddress);
            }
            else {
                Log(LOG_E, @"STUN failed to get WAN address: %d", err);
            }
        }

        host.ipv6Address = [MDNSManager getBestIpv6Address:addresses];
        Log(LOG_D, @"IPv6 address chosen: %@ -> %@", [service hostName], host.ipv6Address);
        
        host.activeAddress = host.localAddress;
        // Review-14 B-F13: clean/cap the mDNS host name.
        NSString *cleanName = [[service.hostName
            componentsSeparatedByCharactersInSet:
                [NSCharacterSet controlCharacterSet]]
            componentsJoinedByString:@" "];
        cleanName = [cleanName stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (cleanName.length > 128) {
            cleanName = [cleanName substringWithRange:
                [cleanName rangeOfComposedCharacterSequencesForRange:
                    NSMakeRange(0, 128)]];
        }
        host.name = cleanName.length > 0 ? cleanName : @"PC";
        host.gpUnverifiedDiscovery = YES; // audit-net V4: mDNS sighting
        if (![self gpScanActive]) {
            return; // Review-9 B-L3: stopped while resolving
        }
        [self.callback updateHost:host];
    });
}

- (void)netService:(NSNetService *)sender didNotResolve:(NSDictionary *)errorDict {
    Log(LOG_W, @"Did not resolve address for: %@\n%@", sender, [errorDict description]);

    if (![self gpScanActive]) {
        return; // Review-9 B-L3: no retries while stopped
    }
    @synchronized (self) { // Review-14 B-F13 one retry per service
        // Review-16 L3: only retry a service still in the
        // browser's list — a removed service's late
        // didNotResolve used to schedule a retry that
        // resurrected it.
        if (![services containsObject:sender]
            || [retryPending containsObject:sender]) {
            return;
        }
        [retryPending addObject:sender];
    }
    [NSTimer scheduledTimerWithTimeInterval:2.0
                                     target:self
                                   selector:@selector(retryResolveTimerCallback:)
                                   userInfo:sender
                                    repeats:NO];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)aNetServiceBrowser didFindService:(NSNetService *)aNetService moreComing:(BOOL)moreComing {
    Log(LOG_D, @"Found service: %@", aNetService);
    
    if (![self gpScanActive]) {
        return; // Review-9 B-L3: do not resolve while stopped
    }
    BOOL isNewService = NO;
    @synchronized (self) { // Review-12 B-L13
        if (![services containsObject:aNetService]
            && services.count < 64) { // Review-14 B-F13 cap
            [services addObject:aNetService];
            isNewService = YES;
        }
    }
    if (isNewService) {
        Log(LOG_D, @"Found new host: %@", aNetService.name);
        [aNetService setDelegate:self];
        [aNetService resolveWithTimeout:5];
    }
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)aNetServiceBrowser didRemoveService:(NSNetService *)aNetService moreComing:(BOOL)moreComing {
    Log(LOG_D, @"Removing service: %@", aNetService);
    @synchronized (self) {
        [services removeObject:aNetService];
        [retryPending removeObject:aNetService]; // Review-15 B5
    }
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)aNetServiceBrowser didNotSearch:(NSDictionary *)errorDict {
    Log(LOG_W, @"Did not perform search: \n%@", [errorDict description]);
    
    // We'll schedule a retry in startSearchTimerCallback
}

- (void)startSearchTimerCallback:(NSTimer *)timer {
    [self gpStartSearchTimerWithGeneration:[timer.userInfo unsignedIntegerValue]];
}

// Review-19 B1: generation-stamped search chain. The claim
// (still the current generation and still scanning) is made
// atomically under the lock, and rechecked before scheduling
// the next link — a timer from a stopped/superseded scan
// neither restarts the browser nor clears the live chain's
// timerPending, and a fresh scan always starts its own chain.
- (void)gpStartSearchTimerWithGeneration:(NSUInteger)generation {
    @synchronized (self) {
        if (generation != searchGeneration || !scanActive) {
            return;
        }
    }

    Log(LOG_D, @"Restarting mDNS search");
    [mDNSBrowser stop];
    [mDNSBrowser searchForServicesOfType:NV_SERVICE_TYPE inDomain:@""];

    // Search again in 5 seconds. We need to do this because
    // we want more aggressive querying than Bonjour will normally
    // do for when we're at the hosts screen. This also covers scenarios
    // where discovery didn't work, like if WiFi was disabled.
    @synchronized (self) {
        if (generation != searchGeneration || !scanActive) {
            return;
        }
        timerPending = TRUE;
    }
    [NSTimer scheduledTimerWithTimeInterval:5.0
                                     target:self
                                   selector:@selector(startSearchTimerCallback:)
                                   userInfo:@(generation)
                                    repeats:NO];
}

- (void)retryResolveTimerCallback:(NSTimer *)timer {
    NSNetService* service = timer.userInfo;
    // Review-15 B5: clear the pending entry even when stopped
    // — returning first left it set forever.
    @synchronized (self) { [retryPending removeObject:service]; }
    // Check if we've been stopped since this was queued
    if (![self gpScanActive]) {
        return;
    }
    // Review-16 L3: membership recheck at fire time — the
    // service may have been removed (didRemoveService)
    // during the retry delay; resolving it again would
    // deliver a host the browser no longer sees.
    @synchronized (self) {
        if (![services containsObject:service]) {
            return;
        }
    }
    Log(LOG_D, @"Retrying mDNS resolution for %@", service);
    
    if (service.hostName == nil) {
        [service setDelegate:self];
        [service resolveWithTimeout:5];
    }
}

@end
