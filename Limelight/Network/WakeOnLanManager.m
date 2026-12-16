//
//  WakeOnLanManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "WakeOnLanManager.h"
#import "Utils.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <net/if.h> // Review-14 B-F14 zone scope
#include <ifaddrs.h>
#include <limits.h>
#include <mach/mach_time.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Directed subnet broadcast candidates for Wake-on-LAN.
// The limited broadcast (255.255.255.255) is dropped by some
// routers/interfaces and never leaves the local link segment
// it is sent on; the directed broadcast of the PC's own
// subnet (e.g. 192.168.1.255 for a /24) is the address the
// LAN actually delivers to every host on that subnet.
// Derived, in order:
//  - for each known local IPv4 candidate of the host: the
//    broadcast of the phone's en0 subnet when the candidate
//    sits in it (real netmask), else the candidate's /24
//    broadcast (the home-LAN assumption the subnet scanner
//    also makes; a wider real subnet still contains the /24
//    broadcast as a valid directed broadcast for hosts that
//    share the /24, and unicast candidates are sent too);
//  - if the host has no local IPv4 candidate at all (MAC /
//    IPv6 only), the phone's own en0 broadcast: the PC the
//    user is waking is presumed to be on this LAN.
// Each candidate carries the host candidate's port so the
// dynamic-port offsets below stay relative to the right base.
static BOOL GPIsLocalScopeIPv4(uint32_t h) {
    uint32_t a = h >> 24, b = (h >> 16) & 0xFF;
    return a == 10 || (a == 172 && b >= 16 && b <= 31)
        || (a == 192 && b == 168)
        || (a == 169 && b == 254)
        || (a == 100 && b >= 64 && b <= 127);
}

static NSArray<NSString*> *GPDirectedBroadcastCandidates(
        NSArray<NSString*> *hostCandidates) {
    // Phone's en0 IPv4 subnets: (address, mask) host-order.
    NSMutableArray<NSArray<NSNumber*>*> *en0Subnets = [NSMutableArray array];
    struct ifaddrs *ifaddr = NULL;
    if (getifaddrs(&ifaddr) == 0) {
        for (struct ifaddrs *cur = ifaddr; cur != NULL; cur = cur->ifa_next) {
            if (cur->ifa_addr == NULL
                || cur->ifa_addr->sa_family != AF_INET
                || cur->ifa_name == NULL
                || strcmp(cur->ifa_name, "en0") != 0
                || cur->ifa_netmask == NULL) {
                continue;
            }
            uint32_t addr = ntohl(((struct sockaddr_in *)cur->ifa_addr)->sin_addr.s_addr);
            uint32_t mask = ntohl(((struct sockaddr_in *)cur->ifa_netmask)->sin_addr.s_addr);
            // A /31 or /32 has no usable broadcast; a zero or
            // non-contiguous mask cannot derive one either.
            if (mask == 0 || mask == 0xFFFFFFFFu || mask == 0xFFFFFFFEu
                || !GPIsLocalScopeIPv4(addr)) {
                continue;
            }
            uint32_t inverted = ~mask;
            if ((inverted & (inverted + 1)) != 0) {
                continue; // non-contiguous netmask
            }
            [en0Subnets addObject:@[@(addr), @(mask)]];
        }
        freeifaddrs(ifaddr);
    }

    NSMutableArray<NSString*> *result = [NSMutableArray array];
    NSMutableSet<NSString*> *seen = [NSMutableSet set];
    for (NSString *candidate in hostCandidates) {
        if (candidate.length == 0) {
            continue;
        }
        NSString *literal = [[Utils addressPortStringToAddress:candidate]
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        struct in_addr parsed;
        if (inet_pton(AF_INET, [literal UTF8String], &parsed) != 1) {
            continue;
        }
        uint32_t h = ntohl(parsed.s_addr);
        if (!GPIsLocalScopeIPv4(h)) {
            continue;
        }
        uint32_t broadcast = 0;
        for (NSArray<NSNumber*> *subnet in en0Subnets) {
            uint32_t addr = subnet[0].unsignedIntValue;
            uint32_t mask = subnet[1].unsignedIntValue;
            if ((h & mask) == (addr & mask)) {
                broadcast = addr | ~mask;
                break;
            }
        }
        if (broadcast == 0) {
            broadcast = h | 0x000000FFu; // /24 assumption
        }
        if (broadcast == h || broadcast == 0xFFFFFFFFu) {
            continue;
        }
        struct in_addr broadcastAddr;
        broadcastAddr.s_addr = htonl(broadcast);
        char text[INET_ADDRSTRLEN];
        if (inet_ntop(AF_INET, &broadcastAddr, text, sizeof(text)) == NULL) {
            continue;
        }
        NSString *entry = [NSString stringWithFormat:@"%s:%u", text,
            [Utils addressPortStringToPort:candidate]];
        if (![seen containsObject:entry]) {
            [seen addObject:entry];
            [result addObject:entry];
        }
    }
    if (result.count == 0) {
        for (NSArray<NSNumber*> *subnet in en0Subnets) {
            uint32_t broadcast = subnet[0].unsignedIntValue
                | ~subnet[1].unsignedIntValue;
            struct in_addr broadcastAddr;
            broadcastAddr.s_addr = htonl(broadcast);
            char text[INET_ADDRSTRLEN];
            if (inet_ntop(AF_INET, &broadcastAddr, text, sizeof(text)) == NULL) {
                continue;
            }
            NSString *entry = [NSString stringWithUTF8String:text];
            if (![seen containsObject:entry]) {
                [seen addObject:entry];
                [result addObject:entry];
            }
        }
    }
    return result;
}

@implementation WakeOnLanManager

static const int numStaticPorts = 2;
static const int staticPorts[numStaticPorts] = {
    9, // Standard WOL port (privileged port)
    47009, // Port opened by Moonlight Internet Hosting Tool for WoL (non-privileged port)
};
static const int numDynamicPorts = 5;
static const int dynamicPorts[numDynamicPorts] = {
    47998, 47999, 48000, 48002, 48010, // Ports opened by GFE/Sunshine
};

+ (void) populateAddress:(struct sockaddr_storage*)addr withPort:(unsigned short)port {
    if (addr->ss_family == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in*)addr;
        sin->sin_port = htons(port);
    }
    else if (addr->ss_family == AF_INET6) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6*)addr;
        sin6->sin6_port = htons(port);
    }
}

+ (BOOL) isValidMacAddress:(NSString*)mac {
    // Canonical forms only: bare 12 hex, six 2-hex groups
    // with one consistent ':'/'-' separator, or Cisco
    // dotted 4.4.4. Stripping every separator anywhere let
    // junk like "a:b:c:d:e:f:0:1:2:3:4:5", mixed separators
    // and separator-padded strings validate as a MAC —
    // including as legacy-adoption identity evidence.
    NSString *value = [mac stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *hex = nil;
    if (value.length == 12) {
        hex = value;
    } else if (value.length == 17) {
        unichar sep = [value characterAtIndex:2];
        if (sep != ':' && sep != '-') return NO;
        for (NSUInteger i = 2; i < 17; i += 3) {
            if ([value characterAtIndex:i] != sep) return NO;
        }
        hex = [value stringByReplacingOccurrencesOfString:
            [NSString stringWithCharacters:&sep length:1] withString:@""];
    } else if (value.length == 14) {
        if ([value characterAtIndex:4] != '.'
            || [value characterAtIndex:9] != '.') return NO;
        hex = [value stringByReplacingOccurrencesOfString:@"." withString:@""];
    } else {
        return NO;
    }
    if (hex.length != 12) {
        return NO;
    }
    NSCharacterSet *nonHex = [[NSCharacterSet characterSetWithCharactersInString:
        @"0123456789abcdefABCDEF"] invertedSet];
    if ([hex rangeOfCharacterFromSet:nonHex].location != NSNotFound) {
        return NO;
    }
    // All-zero is "no MAC reported", not an address.
    if ([hex rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"123456789abcdefABCDEF"]].location == NSNotFound) {
        return NO;
    }
    // Review-12 B-L5: broadcast (ff:ff:…) and multicast (low
    // bit of the first octet set) are not a PC's MAC — a wake
    // packet addressed to them wakes nothing in particular.
    unsigned int firstOctet = 0;
    [[NSScanner scannerWithString:[hex substringToIndex:2]] scanHexInt:&firstOctet];
    return (firstOctet & 0x01) == 0;
}

+ (BOOL) wakeHost:(TemporaryHost*)host {
    // Review-11 B-L5: validate first; success is only
    // reported for a packet that could actually wake.
    if (![WakeOnLanManager isValidMacAddress:host.mac]) {
        Log(LOG_W, @"WOL: unusable MAC address: %@", host.mac);
        return NO;
    }
    NSData* wolPayload = [WakeOnLanManager createPayload:host];
    if (wolPayload.length != 102) {
        return NO;
    }
    // Review-12 B-L5: success means a packet actually went out.
    BOOL sentAny = NO;

    // Review-13 B-L13: literal IPs only, parsed with
    // inet_pton. getaddrinfo ran synchronously per address
    // on the caller's thread — the Wake button and
    // Connecting's wake step are on the UI thread, and a
    // hostname lookup for a sleeping PC could hang the
    // interface for seconds (and would not resolve anyway).
    // Review-14 B-F14: Wake-on-LAN is a LAN mechanism. The
    // external/WAN address (and any public address) cannot wake
    // a sleeping PC, yet a packet sent there counted as success.
    // Candidates are local-scope only, deduped below.
    // Review-22 B4: the ranked mDNS candidates are wake
    // targets too — a host whose localAddress interface is
    // asleep/down may still wake via another ranked LAN
    // address, and they were never tried.
    NSMutableArray<NSString*> *candidates = [NSMutableArray arrayWithObjects:
        host.localAddress ?: @"", host.address ?: @"",
        host.ipv6Address ?: @"", host.activeAddress ?: @"", nil];
    for (NSString *candidate in host.gpLocalAddressCandidates) {
        if (candidate.length > 0) {
            [candidates addObject:candidate];
        }
    }
    // Directed subnet broadcast(s) derived from the host's
    // local candidates / the phone's en0 subnet, then the
    // limited broadcast as an extra attempt only: a packet
    // that went out ONLY to 255.255.255.255 is not counted
    // as a successful wake below (it is dropped by some
    // routers/interfaces, so sendto succeeding proved
    // nothing about delivery to the PC's subnet).
    NSArray<NSString*> *gpBroadcasts =
        GPDirectedBroadcastCandidates(candidates);
    [candidates addObjectsFromArray:gpBroadcasts];
    [candidates addObject:@"255.255.255.255"];
    NSSet<NSString*> *gpBroadcastSet =
        [NSSet setWithArray:gpBroadcasts];
    NSMutableSet<NSString*> *seenCandidates = [NSMutableSet set];
    // Audit-net V12: directed unicast first; broadcasts
    // only as fallback when no unicast packet went out.
    // Pass 0 = unicast candidates, pass 1 = broadcasts.
    for (int gpWakePass = 0; gpWakePass < 2; gpWakePass++) {
    if (gpWakePass == 1 && sentAny) {
        break;
    }
    for (NSString* address in candidates) {
        BOOL gpIsBroadcast =
            [address isEqualToString:@"255.255.255.255"]
            || [gpBroadcastSet containsObject:address];
        if (gpWakePass == 0 && gpIsBroadcast) {
            continue;
        }
        if (gpWakePass == 1 && !gpIsBroadcast) {
            continue;
        }
        if (address.length == 0) {
            continue;
        }
        NSString* rawAddress = [Utils addressPortStringToAddress:address];
        unsigned short basePort = [Utils addressPortStringToPort:address];
        NSString *literal = [rawAddress stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        // Review-14 B-F14: keep the IPv6 zone — stripping it
        // made link-local sends fail or leave on the wrong
        // interface. Resolve name/numeric scope to sin6_scope_id.
        unsigned int scopeId = 0;
        NSRange zone = [literal rangeOfString:@"%"];
        if (zone.location != NSNotFound) {
            NSString *zoneName = [literal substringFromIndex:zone.location + 1];
            literal = [literal substringToIndex:zone.location];
            // Strict scope parse: intValue truncated an
            // overflowing numeric zone into another
            // interface's index and accepted "12junk".
            BOOL allDigits = zoneName.length > 0;
            unsigned long long parsed = 0;
            for (NSUInteger i = 0; i < zoneName.length; i++) {
                unichar c = [zoneName characterAtIndex:i];
                if (c < '0' || c > '9') { allDigits = NO; break; }
                parsed = parsed * 10 + (c - '0');
                if (parsed > UINT_MAX) { allDigits = NO; parsed = 0; break; }
            }
            if (allDigits) {
                scopeId = (unsigned int)parsed; // %0 stays 0: unusable below
            } else if (zoneName.length > 0) {
                scopeId = if_nametoindex([zoneName UTF8String]);
            }
        }
        // A zone on a non-link-local address is not a scope:
        // ignore it for dedupe and for the send below.
        {
            struct in6_addr probe;
            if (inet_pton(AF_INET6, [literal UTF8String], &probe) == 1
                && !IN6_IS_ADDR_LINKLOCAL(&probe)) {
                scopeId = 0;
            }
        }
        // Review-22 B2/B4: canonical dedupe — the same IP
        // in expanded/compressed IPv6 form is one target.
        NSString *canonical = [Utils
            gpCanonicalAddressKeyForAddressPortString:address];
        NSString *dedupeKey = [NSString stringWithFormat:@"%@|%u|%u",
            canonical ?: literal, basePort, scopeId];
        if ([seenCandidates containsObject:dedupeKey]) {
            continue;
        }
        [seenCandidates addObject:dedupeKey];
        struct sockaddr_storage addr;
        memset(&addr, 0, sizeof(addr));
        socklen_t addrLen = 0;
        // Only unicast and directed-broadcast sends confirm a
        // wake; the limited broadcast is an extra attempt.
        BOOL countsTowardSuccess = YES;
        struct sockaddr_in *v4 = (struct sockaddr_in *)&addr;
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&addr;
        if (inet_pton(AF_INET, [literal UTF8String], &v4->sin_addr) == 1) {
            uint32_t h = ntohl(v4->sin_addr.s_addr);
            uint32_t a = h >> 24, b = (h >> 16) & 0xFF;
            BOOL localScope = h == 0xFFFFFFFFu                  // broadcast
                || a == 10 || (a == 172 && b >= 16 && b <= 31)
                || (a == 192 && b == 168)                       // private
                || (a == 169 && b == 254)                       // link-local
                || (a == 100 && b >= 64 && b <= 127);           // CGNAT LAN
            if (!localScope) {
                continue; // public/loopback/multicast/reserved
            }
            if (h == 0xFFFFFFFFu) {
                countsTowardSuccess = NO; // limited broadcast
            }
            v4->sin_family = AF_INET;
            addrLen = sizeof(struct sockaddr_in);
        } else if (inet_pton(AF_INET6, [literal UTF8String], &v6->sin6_addr) == 1) {
            BOOL linkLocal = IN6_IS_ADDR_LINKLOCAL(&v6->sin6_addr);
            BOOL uniqueLocal = (v6->sin6_addr.s6_addr[0] & 0xFE) == 0xFC;
            // Review-22 B4: site-local fec0::/10 is a ranked
            // local candidate everywhere else (Utils rank 5,
            // mDNS) but Wake rejected it, so a fec0-only host
            // could be polled yet never woken.
            BOOL siteLocal = v6->sin6_addr.s6_addr[0] == 0xFE
                && (v6->sin6_addr.s6_addr[1] & 0xC0) == 0xC0;
            if (!linkLocal && !uniqueLocal && !siteLocal) {
                continue; // global/loopback/multicast/unspecified
            }
            if (linkLocal && scopeId == 0) {
                continue; // unscoped link-local cannot be sent to
            }
            v6->sin6_family = AF_INET6;
            v6->sin6_scope_id = scopeId;
            addrLen = sizeof(struct sockaddr_in6);
        } else {
            continue; // hostname or junk: skip, never resolve
        }
        int wolSocket = socket(addr.ss_family, SOCK_DGRAM, IPPROTO_UDP);
        if (wolSocket < 0) {
            continue;
        }
        int val = 1;
        setsockopt(wolSocket, SOL_SOCKET, SO_BROADCAST, &val, sizeof(val));
        for (int j = 0; j < numStaticPorts; j++) {
            [WakeOnLanManager populateAddress:&addr withPort:staticPorts[j]];
            long err = sendto(wolSocket, [wolPayload bytes],
                              [wolPayload length], 0,
                              (struct sockaddr*)&addr, addrLen);
            if (err == (long)[wolPayload length] && countsTowardSuccess) {
                sentAny = YES;
            }
        }
        for (int j = 0; j < numDynamicPorts; j++) {
            int portValue = ((int)dynamicPorts[j] - 47989) + basePort;
            if (portValue < 1 || portValue > 65535) {
                continue;
            }
            [WakeOnLanManager populateAddress:&addr
                                     withPort:(unsigned short)portValue];
            long err = sendto(wolSocket, [wolPayload bytes],
                              [wolPayload length], 0,
                              (struct sockaddr*)&addr, addrLen);
            if (err == (long)[wolPayload length] && countsTowardSuccess) {
                sentAny = YES;
            }
        }
        close(wolSocket);
    }
    } // audit-net V12 passes
    return sentAny; // Review-12 B-L5
}

+ (NSData*) createPayload:(TemporaryHost*)host {
    NSMutableData* payload = [[NSMutableData alloc] initWithCapacity:102];
    
    // 6 bytes of FF
    UInt8 header = 0xFF;
    for (int i = 0; i < 6; i++) {
        [payload appendBytes:&header length:1];
    }
    
    // 16 repitiions of MAC address
    NSData* macAddress = [self macStringToBytes:host.mac];
    for (int j = 0; j < 16; j++) {
        [payload appendData:macAddress];
    }
    
    return payload;
}

+ (NSData*) macStringToBytes:(NSString*)mac {
    // Review-11 B-L5: strip every separator the validator
    // accepts, so the payload bytes match the validated MAC.
    NSString* macString = [[[mac stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]]
        stringByReplacingOccurrencesOfString:@":" withString:@""]
                           stringByReplacingOccurrencesOfString:@"-" withString:@""];
    macString = [macString stringByReplacingOccurrencesOfString:@"." withString:@""];
    Log(LOG_D, @"MAC: %@", macString);
    return [Utils hexToBytes:macString];
}

@end

// ------------------------------------------------------------------
// Local STUN implementation (the sole one: upstream
// SimpleStun.c was removed from the vendored tree,
// audit-net P9)
// LiFindExternalAddressIP4.
//
// Why local: the vendored engine is in-tree now, and
// this validated implementation is the only
// LiFindExternalAddressIP4 definition that ships.
//
// What was wrong upstream: attributes were advanced by
// 4 + length with NO 4-byte padding, so any attribute whose
// length was not a multiple of 4 misaligned every following
// attribute (a spoofed or merely ordinary response could
// yield a garbage "external" address); the header's message
// length was ignored, so attributes were read from trailing
// bytes beyond the STUN message; and the sender was never
// checked (recvUdpSocket discards it), so any host that
// could guess/observe the transaction ID — or race the real
// server — could dictate the external address. The first
// packet also ended the wait even if malformed.
// This version: sender must match a resolved STUN server
// address+port, attributes are bounded by the message
// length and advanced with padding, the XOR-MAPPED-ADDRESS
// type must match exactly (no comprehension-bit masking),
// and non-matching/malformed packets are ignored until the
// 3 s deadline instead of ending or winning the exchange.
static BOOL GPParseStunBindingSuccess(const unsigned char *buf,
                                      ssize_t length,
                                      const unsigned char transactionId[12],
                                      unsigned int *wanAddr) {
    if (length < 20) {
        return NO;
    }
    unsigned int messageType = (buf[0] << 8) | buf[1];
    unsigned int messageLength = (buf[2] << 8) | buf[3];
    static const unsigned char cookie[4] = {0x21, 0x12, 0xA4, 0x42};
    if (messageType != 0x0101 // Binding Success Response
        || memcmp(buf + 4, cookie, 4) != 0
        || memcmp(buf + 8, transactionId, 12) != 0) {
        return NO;
    }
    // Message length excludes the 20-byte header, is a
    // multiple of 4, and bounds every attribute: trailing
    // datagram bytes beyond it are not part of the message.
    if ((messageLength % 4) != 0
        || 20 + (ssize_t)messageLength > length) {
        return NO;
    }
    ssize_t offset = 20;
    ssize_t end = 20 + (ssize_t)messageLength;
    while (end - offset >= 4) {
        unsigned int attributeType = (buf[offset] << 8) | buf[offset + 1];
        unsigned int attributeLength = (buf[offset + 2] << 8) | buf[offset + 3];
        // Attribute values are padded to a multiple of 4;
        // the padding is inside the message length.
        ssize_t paddedLength = (ssize_t)((attributeLength + 3) & ~3u);
        if (4 + paddedLength > end - offset) {
            return NO;
        }
        if (attributeType == 0x0020) { // XOR-MAPPED-ADDRESS, exact
            if (attributeLength != 8 || buf[offset + 5] != 0x01) {
                return NO; // not an IPv4 XOR-mapped address
            }
            unsigned char addressBytes[4];
            for (int i = 0; i < 4; i++) {
                addressBytes[i] = buf[offset + 8 + i] ^ cookie[i];
            }
            unsigned int result = 0;
            memcpy(&result, addressBytes, sizeof(result));
            if (result == 0) {
                return NO;
            }
            *wanAddr = result; // network byte order, as before
            return YES;
        }
        offset += 4 + paddedLength;
    }
    return NO;
}

// Review-31: monotonic clock for the STUN deadline.
// CFAbsoluteTimeGetCurrent is wall clock: an NTP step or
// manual clock change mid-exchange could stretch the 3 s
// deadline (or the retransmit schedule) arbitrarily, or
// end it instantly. mach_absolute_time never steps.
static double GPMonotonicSeconds(void) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    long double nanos = (long double)mach_absolute_time()
        * (long double)timebase.numer
        / (long double)timebase.denom;
    return (double)(nanos / 1000000000.0L);
}

// Review-31: bounded DNS. getaddrinfo has no timeout
// parameter and can block for tens of seconds on a broken
// resolver — on the mDNS resolve thread, the manual-add
// thread, and inside the subnet scanner's validation
// bound. Run it on a side queue and wait at most the
// caller's timeout; on timeout the context is marked
// abandoned and the resolver block frees its own result
// when it eventually returns, so nothing leaks and no
// late result is used.
// Review-32: the side queue was the global pool, and an
// abandoned resolution keeps its pool thread until
// getaddrinfo eventually returns. Every mDNS resolve,
// manual add and sweep validation could dispatch another,
// so a broken resolver accumulated abandoned threads
// without bound and starved the shared pool for unrelated
// work. Resolutions now run on a dedicated queue behind
// a hard in-flight cap: a slot is taken before dispatch
// and released only when getaddrinfo actually returns
// (abandonment does not free it), so at most
// GPBoundedDNSMaxInFlight resolver threads ever exist,
// however many waiters time out. At the cap, callers fail
// fast — STUN/external-address learning and the
// manual-add local-scope check are both best-effort —
// instead of queueing unbounded work behind a wedged
// resolver. A block that reaches the head of the queue
// already abandoned skips getaddrinfo entirely.
static const double GPStunDNSTimeoutSeconds = 2.0;
static const long GPBoundedDNSMaxInFlight = 4;

@interface GPBoundedResolveContext : NSObject
@property (nonatomic, copy) NSString *host;
@property (nonatomic, copy) NSString *service;
@property (nonatomic) int family;
@property (nonatomic) int socktype;
@property (nonatomic) int protocol;
@property (nonatomic) struct addrinfo *result;
@property (nonatomic) int error;
@property (nonatomic) BOOL completed;
@property (nonatomic) BOOL abandoned;
@property (nonatomic, strong) dispatch_semaphore_t done;
@end

@implementation GPBoundedResolveContext
@end

// On success *outAddrs is caller-owned (freeaddrinfo).
BOOL GPBoundedGetAddrInfo(NSString *host, NSString *service,
                          int family, int socktype, int protocol,
                          NSTimeInterval timeoutSeconds,
                          struct addrinfo **outAddrs) {
    *outAddrs = NULL;
    if (host.length == 0 || timeoutSeconds <= 0) {
        return NO;
    }
    static dispatch_queue_t resolveQueue;
    static dispatch_semaphore_t resolveSlots;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        resolveQueue = dispatch_queue_create(
            "com.gameparks.bounded-dns", DISPATCH_QUEUE_CONCURRENT);
        resolveSlots =
            dispatch_semaphore_create(GPBoundedDNSMaxInFlight);
    });
    // Fail fast at the cap: queueing behind abandoned
    // resolutions would just time out anyway, and an
    // unbounded queue of waiting contexts is the leak
    // this cap exists to prevent.
    if (dispatch_semaphore_wait(resolveSlots, DISPATCH_TIME_NOW) != 0) {
        Log(LOG_W, @"Bounded DNS: %ld resolutions already in flight; "
            @"not resolving %@", GPBoundedDNSMaxInFlight, host);
        return NO;
    }
    GPBoundedResolveContext *context =
        [[GPBoundedResolveContext alloc] init];
    context.host = host;
    context.service = service;
    context.family = family;
    context.socktype = socktype;
    context.protocol = protocol;
    context.done = dispatch_semaphore_create(0);
    dispatch_async(resolveQueue, ^{
        // Already abandoned while queued (the waiter timed
        // out before a thread picked this up): do not spend
        // a getaddrinfo on a result nobody will read.
        BOOL skip = NO;
        @synchronized (context) {
            skip = context.abandoned;
        }
        if (!skip) {
            struct addrinfo hints;
            memset(&hints, 0, sizeof(hints));
            hints.ai_family = context.family;
            hints.ai_socktype = context.socktype;
            hints.ai_protocol = context.protocol;
            struct addrinfo *result = NULL;
            int error = getaddrinfo([context.host UTF8String],
                                    context.service.length > 0
                                        ? [context.service UTF8String]
                                        : NULL,
                                    &hints, &result);
            @synchronized (context) {
                if (context.abandoned) {
                    if (result != NULL) {
                        freeaddrinfo(result);
                    }
                } else {
                    context.result = result;
                    context.error = error;
                    context.completed = YES;
                }
            }
        }
        dispatch_semaphore_signal(context.done);
        // The slot frees only now — when getaddrinfo has
        // actually returned — never at waiter timeout.
        dispatch_semaphore_signal(resolveSlots);
    });
    long waitResult = dispatch_semaphore_wait(
        context.done,
        dispatch_time(DISPATCH_TIME_NOW,
                      (int64_t)(timeoutSeconds * NSEC_PER_SEC)));
    @synchronized (context) {
        if (!context.completed) {
            // Timed out (or the resolver is between setting
            // the result and signalling, which the lock
            // above already excluded): abandon it; the
            // block frees its result when it returns, and
            // its slot stays taken until then.
            context.abandoned = YES;
            (void)waitResult;
            return NO;
        }
        if (context.error != 0 || context.result == NULL) {
            if (context.result != NULL) {
                freeaddrinfo(context.result);
                context.result = NULL;
            }
            return NO;
        }
        *outAddrs = context.result;
        context.result = NULL;
        return YES;
    }
}

// On success *outAddrs is caller-owned (freeaddrinfo).
static BOOL GPResolveStunServer(const char *server,
                                unsigned short port,
                                struct addrinfo **outAddrs) {
    *outAddrs = NULL;
    NSString *host = [NSString stringWithUTF8String:server];
    if (host == nil) {
        return NO;
    }
    return GPBoundedGetAddrInfo(
        host, [NSString stringWithFormat:@"%u", port],
        AF_INET, SOCK_DGRAM, IPPROTO_UDP,
        GPStunDNSTimeoutSeconds, outAddrs);
}

int LiFindExternalAddressIP4(const char *stunServer,
                             unsigned short stunPort,
                             unsigned int *wanAddr) {
    if (stunServer == NULL || wanAddr == NULL) {
        return -1;
    }
    // Audit-net P6: cache the result for 10 minutes —
    // every mDNS sighting used to disclose the phone's
    // public IP/timing to STUN/DNS infrastructure.
    static unsigned int gpCachedWanAddr = 0;
    static double gpCachedAt = 0;
    @synchronized ([WakeOnLanManager class]) {
        if (gpCachedWanAddr != 0
            && GPMonotonicSeconds() - gpCachedAt < 600) {
            *wanAddr = gpCachedWanAddr;
            return 0;
        }
    }
    struct addrinfo *stunAddrs = NULL;
    if (!GPResolveStunServer(stunServer, stunPort, &stunAddrs)) {
        Log(LOG_W, @"STUN: failed to resolve server");
        return -1;
    }
    // Audit-net P6: spoofed DNS must not aim STUN UDP at
    // a LAN/loopback/special address. Only public server
    // addresses are used; if none remain, fail.
    {
        BOOL anyPublic = NO;
        for (struct addrinfo *cur = stunAddrs; cur != NULL; cur = cur->ai_next) {
            if (cur->ai_family == AF_INET && cur->ai_addr != NULL) {
                uint32_t h = ntohl(((struct sockaddr_in*)cur->ai_addr)->sin_addr.s_addr);
                if ([Utils gpIsUsableIPv4HostOrder:h external:YES]) {
                    anyPublic = YES;
                    break;
                }
            }
        }
        if (!anyPublic) {
            Log(LOG_W, @"STUN: server resolved only to non-public addresses; refusing");
            freeaddrinfo(stunAddrs);
            return -1;
        }
    }
    int sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (sock < 0) {
        freeaddrinfo(stunAddrs);
        return -1;
    }

    unsigned char request[20];
    memset(request, 0, sizeof(request));
    request[0] = 0x00;
    request[1] = 0x01; // Binding Request; length 0, no attributes
    request[4] = 0x21;
    request[5] = 0x12;
    request[6] = 0xA4;
    request[7] = 0x42; // magic cookie
    arc4random_buf(request + 8, 12); // transaction ID

    // Monotonic deadline (Review-31, GPMonotonicSeconds
    // above): wall clock could step mid-exchange and
    // stretch or collapse the 3 s window.
    double start = GPMonotonicSeconds();
    const double timeoutSeconds = 3.0;
    double nextRetransmit = 0;
    int result = -2; // no usable response before the deadline
    while (result != 0) {
        double elapsed = GPMonotonicSeconds() - start;
        if (elapsed >= timeoutSeconds) {
            break;
        }
        if (elapsed >= nextRetransmit) {
            for (struct addrinfo *current = stunAddrs;
                 current != NULL; current = current->ai_next) {
                if (current->ai_family != AF_INET || current->ai_addr == NULL
                    || ![Utils gpIsUsableIPv4HostOrder:
                            ntohl(((struct sockaddr_in*)current->ai_addr)->sin_addr.s_addr)
                                              external:YES]) {
                    continue; // audit-net P6
                }
                sendto(sock, request, sizeof(request), 0,
                       current->ai_addr, (socklen_t)current->ai_addrlen);
            }
            nextRetransmit = elapsed + 1.0;
        }
        double waitSeconds = timeoutSeconds - elapsed;
        double untilRetransmit = nextRetransmit - elapsed;
        if (untilRetransmit < waitSeconds) {
            waitSeconds = untilRetransmit;
        }
        struct pollfd pfd;
        pfd.fd = sock;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int waitMs = (int)(waitSeconds * 1000);
        if (waitMs < 1) {
            waitMs = 1; // never busy-spin on a sub-ms slice
        }
        int ready = poll(&pfd, 1, waitMs);
        if (ready <= 0 || !(pfd.revents & POLLIN)) {
            continue; // timeout slice or EINTR: re-check deadline
        }
        unsigned char buffer[1024];
        struct sockaddr_storage sender;
        socklen_t senderLength = sizeof(sender);
        ssize_t received = recvfrom(sock, buffer, sizeof(buffer), 0,
                                    (struct sockaddr *)&sender,
                                    &senderLength);
        if (received <= 0) {
            continue;
        }
        // Verify the sender: it must be one of the resolved
        // STUN server addresses, from the STUN port. Anything
        // else is ignored, not accepted and not fatal.
        BOOL senderKnown = NO;
        if (sender.ss_family == AF_INET) {
            struct sockaddr_in *sender4 = (struct sockaddr_in *)&sender;
            for (struct addrinfo *current = stunAddrs;
                 current != NULL; current = current->ai_next) {
                struct sockaddr_in *server4 =
                    (struct sockaddr_in *)current->ai_addr;
                if (sender4->sin_addr.s_addr == server4->sin_addr.s_addr
                    && sender4->sin_port == server4->sin_port
                    && [Utils gpIsUsableIPv4HostOrder:
                            ntohl(sender4->sin_addr.s_addr)
                                              external:YES]) {
                    senderKnown = YES;
                    break;
                }
            }
        }
        if (!senderKnown) {
            continue;
        }
        if (GPParseStunBindingSuccess(buffer, received, request + 8,
                                      wanAddr)) {
            result = 0;
        }
        // A malformed packet from the server does not end the
        // exchange; the retransmit/deadline loop continues.
    }
    if (result != 0) {
        Log(LOG_W, @"STUN: no usable response from server");
    } else {
        @synchronized ([WakeOnLanManager class]) {
            gpCachedWanAddr = *wanAddr;
            gpCachedAt = GPMonotonicSeconds();
        }
    }
    close(sock);
    freeaddrinfo(stunAddrs);
    return result;
}
