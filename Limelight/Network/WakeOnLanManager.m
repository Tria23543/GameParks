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
#include <limits.h>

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
    [candidates addObject:@"255.255.255.255"];
    NSMutableSet<NSString*> *seenCandidates = [NSMutableSet set];
    for (NSString* address in candidates) {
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
            if (err == (long)[wolPayload length]) {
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
            if (err == (long)[wolPayload length]) {
                sentAny = YES;
            }
        }
        close(wolSocket);
    }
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
