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
        if (port == 0 || h == 0 || (h >> 24) == 0 || (h >> 24) == 127
            || (h >> 24) >= 224) {
            return nil;
        }
        inet_ntop(addr->sa_family, &sin->sin_addr, addrStr, sizeof(addrStr));
        return [NSString stringWithFormat: @"%s:%u", addrStr, port];
    }
    else if (addr->sa_family == AF_INET6
             && addrData.length >= sizeof(struct sockaddr_in6)) {
        struct sockaddr_in6* sin6 = (struct sockaddr_in6*)addr;
        unsigned short port = ntohs(sin6->sin6_port);
        if (port == 0 || IN6_IS_ADDR_UNSPECIFIED(&sin6->sin6_addr)
            || IN6_IS_ADDR_LOOPBACK(&sin6->sin6_addr)
            || IN6_IS_ADDR_MULTICAST(&sin6->sin6_addr)) {
            return nil; // Review-14 B-F13
        }
        inet_ntop(addr->sa_family, &sin6->sin6_addr, addrStr, sizeof(addrStr));
        if (sin6->sin6_scope_id != 0) {
            // Link-local addresses with scope IDs are special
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

        if ([MDNSManager isLocalIpv6Address:addrData]) {
            // Skip non-global addresses
            continue;
        }
        
        uint8_t* addrBytes = sin6->sin6_addr.s6_addr;
        // Review-9 B-L1: the Teredo check below compares 32
        // bits; the old prefix[2] was read 2 bytes past its
        // end (stack over-read, garbage match/miss).
        uint8_t prefix[16] = {0};
        
        // 2002::/16
        prefix[0] = 0x20;
        prefix[1] = 0x02;
        if ([MDNSManager isAddress:addrBytes inSubnet:prefix netmask:16]) {
            Log(LOG_I, @"Ignoring 6to4 address: %@", [MDNSManager sockAddrToString:addrData]);
            continue;
        }
        
        // 2001::/32
        prefix[0] = 0x20;
        prefix[1] = 0x01;
        if ([MDNSManager isAddress:addrBytes inSubnet:prefix netmask:32]) {
            Log(LOG_I, @"Ignoring Teredo address: %@", [MDNSManager sockAddrToString:addrData]);
            continue;
        }
        
        // Review-15 B6: a rejected record (port 0 / loopback /
        // multicast) yields nil — keep looking instead of
        // returning nil over later usable addresses.
        NSString *candidate = [MDNSManager sockAddrToString:addrData];
        if (candidate != nil) {
            return candidate;
        }
    }

    return nil;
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
        if (addresses.count > 32) { // Review-14 B-F13 cap
            addresses = [addresses subarrayWithRange:NSMakeRange(0, 32)];
        }
        
        for (NSData* addrData in addresses) {
            Log(LOG_I, @"Resolved address: %@ -> %@", [service hostName], [MDNSManager sockAddrToString: addrData]);
        }
        
        TemporaryHost* host = [[TemporaryHost alloc] init];
        
        // First, look for an IPv4 record for the local address
        for (NSData* addrData in addresses) {
            if (addrData.length < sizeof(struct sockaddr_in)) {
                continue; // Review-13 B-L14
            }
            struct sockaddr_in* sin = (struct sockaddr_in*)[addrData bytes];
            if (sin->sin_family != AF_INET) {
                continue;
            }
            
            // Don't send a STUN request if we're connected to a VPN. We'll likely get the VPN
            // gateway's external address rather than the external address of the LAN.
            if (![Utils isActiveNetworkVPN]) {
                // Since we discovered this host over IPv4 mDNS, we know we're on the same network
                // as the PC and we can use our current WAN address as a likely candidate
                // for our PC's external address.
                struct in_addr wanAddr = {0}; // Review-15 B6: was uninitialised on STUN failure
                int err = LiFindExternalAddressIP4("stun.moonlight-stream.org", 3478, &wanAddr.s_addr);
                uint32_t wanHost = ntohl(wanAddr.s_addr);
                uint32_t wa = wanHost >> 24, wb = (wanHost >> 16) & 0xFF;
                BOOL wanUsable = err == 0 && wanHost != 0 && wa != 0 && wa != 127
                    && wa < 224 && wa != 10
                    && !(wa == 172 && wb >= 16 && wb <= 31)
                    && !(wa == 192 && wb == 168)
                    && !(wa == 169 && wb == 254)
                    && !(wa == 100 && wb >= 64 && wb <= 127);
                if (wanUsable) { // Review-14 B-F13 STUN scope
                    char addrStr[INET_ADDRSTRLEN];
                    inet_ntop(AF_INET, &wanAddr, addrStr, sizeof(addrStr));
                    host.externalAddress = [NSString stringWithFormat: @"%s", addrStr];
                    Log(LOG_I, @"External IPv4 address (STUN): %@ -> %@", [service hostName], host.externalAddress);
                }
                else {
                    Log(LOG_E, @"STUN failed to get WAN address: %d", err);
                }
            }
            
            host.localAddress = [MDNSManager sockAddrToString:addrData];
            if (host.localAddress == nil) {
                continue; // Review-14 B-F13 rejected record
            }
            Log(LOG_I, @"Local address chosen: %@ -> %@", [service hostName], host.localAddress);
            break;
        }
        
        if (host.localAddress == nil) {
            // If we didn't find an IPv4 record, look for a local IPv6 record
            for (NSData* addrData in addresses) {
                if ([MDNSManager isLocalIpv6Address:addrData]) {
                    // Review-15 B6: rejected records convert to
                    // nil — continue to the next address instead
                    // of breaking with no local address.
                    host.localAddress = [MDNSManager sockAddrToString:addrData];
                    if (host.localAddress == nil) {
                        continue;
                    }
                    Log(LOG_I, @"Local address chosen: %@ -> %@", [service hostName], host.localAddress);
                    break;
                }
            }
        }
        
        host.ipv6Address = [MDNSManager getBestIpv6Address:addresses];
        Log(LOG_I, @"IPv6 address chosen: %@ -> %@", [service hostName], host.ipv6Address);
        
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
        Log(LOG_I, @"Found new host: %@", aNetService.name);
        [aNetService setDelegate:self];
        [aNetService resolveWithTimeout:5];
    }
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)aNetServiceBrowser didRemoveService:(NSNetService *)aNetService moreComing:(BOOL)moreComing {
    Log(LOG_I, @"Removing service: %@", aNetService);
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
    Log(LOG_I, @"Retrying mDNS resolution for %@", service);
    
    if (service.hostName == nil) {
        [service setDelegate:self];
        [service resolveWithTimeout:5];
    }
}

@end
