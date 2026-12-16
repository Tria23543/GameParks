//
//  Utils.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "Utils.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netdb.h>
#include <net/if.h> // Review-23 B1 zone canonicalisation
#include <limits.h>

@implementation Utils
NSString *const deviceName = @"roth";

// ASCII-only digit/zone parsing. decimalDigitCharacterSet
// also matches non-ASCII digits (which integerValue reads
// as 0 or another value), and integerValue/intValue on a
// long numeric zone overflows/truncates — "%4294967297"
// aliased scope 1. A numeric zone is a uint32 interface
// index: 1...UINT_MAX, parsed with an overflow check.
static BOOL GPIsASCIIDigits(NSString *string) {
    if (string.length == 0) return NO;
    for (NSUInteger i = 0; i < string.length; i++) {
        unichar c = [string characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    return YES;
}
static BOOL GPParseZoneScopeId(NSString *zone, unsigned int *scopeIdOut) {
    if (!GPIsASCIIDigits(zone)) return NO;
    unsigned long long value = 0;
    for (NSUInteger i = 0; i < zone.length; i++) {
        value = value * 10 + ([zone characterAtIndex:i] - '0');
        if (value > UINT_MAX) return NO; // overflow: no aliasing
    }
    if (value == 0) return NO; // %0 names no interface
    if (scopeIdOut != NULL) *scopeIdOut = (unsigned int)value;
    return YES;
}
static BOOL GPIsValidZoneName(NSString *zone) {
    if (zone.length == 0 || zone.length > 16
        || [zone rangeOfCharacterFromSet:
            [[NSCharacterSet characterSetWithCharactersInString:
                @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"] invertedSet]].location != NSNotFound) {
        return NO;
    }
    // All-digit zones must be a real scope id, not overflow.
    return !GPIsASCIIDigits(zone) || GPParseZoneScopeId(zone, NULL);
}

// One trailing root dot ("mypc.example.com.") is the same
// host as without it. Strip exactly that one dot for
// identity/scope purposes; ".." is junk and stays junk.
static NSString *GPStripTrailingRootDot(NSString *address) {
    if (address.length > 1 && [address hasSuffix:@"."]
        && ![address hasSuffix:@".."]) {
        return [address substringToIndex:address.length - 1];
    }
    return address;
}

+ (NSData*) randomBytes:(NSInteger)length {
    // Audit-net P10: validate length and allocation; nil on
    // failure (callers length-check pairing/stream secrets).
    if (length <= 0 || length > 1048576) {
        return nil;
    }
    char* bytes = malloc((size_t)length);
    if (bytes == NULL) {
        return nil;
    }
    arc4random_buf(bytes, (size_t)length);
    NSData* randomData = [NSData dataWithBytes:bytes length:(NSUInteger)length];
    free(bytes);
    return randomData;
}

+ (BOOL) gpConstantTimeEqualData:(NSData*)a toData:(NSData*)b {
    if (a.length != b.length) {
        return NO;
    }
    const unsigned char *ab = [a bytes];
    const unsigned char *bb = [b bytes];
    unsigned char diff = 0;
    for (NSUInteger i = 0; i < a.length; i++) {
        diff |= (unsigned char)(ab[i] ^ bb[i]);
    }
    return diff == 0;
}

+ (NSData*) hexToBytes:(NSString*) hex {
    // Strict: the whole string must be hex digit pairs.
    // strtoul per pair silently coerced junk — "zz" became a
    // zero byte, "1g" became 0x01, whitespace/signs/"0x" were
    // partly consumed — so a malformed server-controlled
    // pairing field decoded to plausible bytes instead of
    // failing. Odd length likewise dropped its trailing
    // nibble. Any of those is nil now; every caller already
    // length-/nil-checks the result (pairing stages, cert
    // parse, AES, the validated-MAC payload). Empty stays
    // empty data: it is the valid encoding of no bytes.
    // Parsed by unichar, not UTF8String: the old code mixed
    // UTF-16 length with UTF-8 bytes for non-ASCII input.
    if (hex == nil || hex.length % 2 != 0) {
        return nil;
    }
    NSMutableData* data = [NSMutableData dataWithCapacity:hex.length / 2];
    for (NSUInteger i = 0; i < hex.length; i += 2) {
        unsigned int byte = 0;
        for (NSUInteger j = 0; j < 2; j++) {
            unichar c = [hex characterAtIndex:i + j];
            unsigned int nibble;
            if (c >= '0' && c <= '9') nibble = c - '0';
            else if (c >= 'a' && c <= 'f') nibble = c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') nibble = c - 'A' + 10;
            else return nil;
            byte = (byte << 4) | nibble;
        }
        unsigned char b = (unsigned char)byte;
        [data appendBytes:&b length:1];
    }
    return data;
}

+ (NSString*) bytesToHex:(NSData*)data {
    const unsigned char* bytes = [data bytes];
    NSMutableString *hex = [[NSMutableString alloc] init];
    for (int i = 0; i < [data length]; i++) {
        [hex appendFormat:@"%02X" , bytes[i]];
    }
    return hex;
}

+ (BOOL)isActiveNetworkVPN {
    NSDictionary *dict = CFBridgingRelease(CFNetworkCopySystemProxySettings());
    NSArray *keys = [dict[@"__SCOPED__"] allKeys];
    for (NSString *key in keys) {
        if ([key containsString:@"tap"] ||
            [key containsString:@"tun"] ||
            [key containsString:@"ppp"] ||
            [key containsString:@"ipsec"]) {
            return YES;
        }
    }
    return NO;
}

#if !TARGET_OS_TV
+ (void) launchUrl:(NSString*)urlString {
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:urlString] options:@{} completionHandler:nil];
}
#endif

+ (void) addHelpOptionToDialog:(UIAlertController*)dialog {
#if !TARGET_OS_TV
    // tvOS doesn't have a browser
    [dialog addAction:[UIAlertAction actionWithTitle:@"Help" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
        [Utils launchUrl:@"https://github.com/moonlight-stream/moonlight-docs/wiki/Troubleshooting"];
    }]];
#endif
}

+ (BOOL) parseAddressPortString:(NSString*)addressPort address:(NSRange*)address port:(NSRange*)port {
    // Review-12 B-L7: validate the whole string. The old parse
    // accepted spaces, schemes, paths, junk after a bracket and
    // unbracketed IPv6 (cut at the first colon, so
    // "2001:db8::1" became host "2001"), and callers then built
    // URLs like "http://(null):47989" or polled a wrong host.
    if (addressPort.length == 0) {
        return FALSE;
    }
    // Review-15 B2: NULL out-params are tolerated (Connection
    // passed port:NULL and the writes below crashed). Ranges
    // land in locals when the caller does not want them.
    NSRange localAddress, localPort;
    if (address == NULL) address = &localAddress;
    if (port == NULL) port = &localPort;
    *address = NSMakeRange(NSNotFound, 0);
    *port = NSMakeRange(NSNotFound, 0);
    NSCharacterSet *forbidden = [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n/?#@\\"];
    if ([addressPort rangeOfCharacterFromSet:forbidden].location != NSNotFound
        || [addressPort rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
        return FALSE;
    }

    if ([addressPort hasPrefix:@"["]) {
        // Bracketed IPv6, optionally with :port after the bracket.
        NSUInteger closing = [addressPort rangeOfString:@"]"].location;
        if (closing == NSNotFound || closing < 3) {
            return FALSE;
        }
        NSString *inside = [addressPort substringWithRange:NSMakeRange(1, closing - 1)];
        if (![inside containsString:@":"] || ![self gpIsValidIPv6String:inside]) {
            return FALSE; // Review-13 B-L14
        }
        *address = NSMakeRange(1, closing - 1);
        NSString *rest = [addressPort substringFromIndex:closing + 1];
        if (rest.length == 0) {
            *port = NSMakeRange(NSNotFound, 0);
            return TRUE;
        }
        if (![rest hasPrefix:@":"] || rest.length < 2) {
            return FALSE;
        }
        *port = NSMakeRange(closing + 2, rest.length - 1);
        return [self gpIsValidPortString:[addressPort substringWithRange:*port]];
    }
    if ([addressPort containsString:@"["] || [addressPort containsString:@"]"]) {
        return FALSE;
    }

    NSUInteger colons = [[addressPort componentsSeparatedByString:@":"] count] - 1;
    if (colons == 0) {
        if (![self gpIsValidHostString:addressPort]) {
            return FALSE;
        }
        *address = NSMakeRange(0, [addressPort length]);
        *port = NSMakeRange(NSNotFound, 0);
        return TRUE;
    }
    if (colons > 1) {
        // Unbracketed IPv6 literal with no port.
        if (![self gpIsValidIPv6String:addressPort]) {
            return FALSE; // Review-13 B-L14
        }
        *address = NSMakeRange(0, [addressPort length]);
        *port = NSMakeRange(NSNotFound, 0);
        return TRUE;
    }
    NSUInteger separator = [addressPort rangeOfString:@":"].location;
    NSString *host = [addressPort substringToIndex:separator];
    NSString *portString = [addressPort substringFromIndex:separator + 1];
    if (![self gpIsValidHostString:host] || ![self gpIsValidPortString:portString]) {
        return FALSE;
    }
    *address = NSMakeRange(0, separator);
    *port = NSMakeRange(separator + 1, portString.length);
    return TRUE;
}

+ (BOOL) gpIsValidHostString:(NSString*)host {
    // Review-13 B-L14: real label/IP rules. "..", "-x-",
    // "a..b", 64-char labels and "999.999.999.999" all passed
    // the old charset check and were stored/polled forever.
    // A single trailing root dot is a valid FQDN spelling
    // ("mypc.example.com.", "mypc.") and is accepted: it is
    // stripped for validation (and canonicalised away by
    // the address builders below), while "..", a leading
    // dot and an empty core stay rejected. The 253 limit
    // applies to the core; with the root dot it is 254.
    NSString *core = [host hasSuffix:@"."]
        ? [host substringToIndex:host.length - 1] : host;
    if (core.length == 0 || core.length > 253) {
        return FALSE;
    }
    if ([core rangeOfCharacterFromSet:
        [[NSCharacterSet characterSetWithCharactersInString:
            @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._"] invertedSet]].location != NSNotFound) {
        return FALSE;
    }
    // IP-looking (digits and dots only) must really parse.
    // Checked on the core, so "1.2.3.4." is the IPv4 it
    // spells (and the rank/canonical helpers below strip
    // the dot the same way, so it cannot pose as a
    // hostname to scope checks).
    if ([core rangeOfCharacterFromSet:
        [[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet]].location == NSNotFound) {
        struct in_addr addr;
        return inet_pton(AF_INET, [core UTF8String], &addr) == 1;
    }
    for (NSString *label in [core componentsSeparatedByString:@"."]) {
        if (label.length == 0 || label.length > 63
            || [label hasPrefix:@"-"] || [label hasSuffix:@"-"]
            || [label hasPrefix:@"_"] || [label hasSuffix:@"_"]) {
            return FALSE;
        }
    }
    return TRUE;
}

+ (BOOL) gpIsValidIPv6String:(NSString*)host {
    // Review-13 B-L14: ":::", "1::2::3", "%zone junk" passed
    // the charset check; inet_pton is the authority. A zone
    // suffix (%en0 / %12) is stripped before parsing.
    NSString *literal = host;
    NSRange zone = [literal rangeOfString:@"%"];
    if (zone.location != NSNotFound) {
        NSString *zoneName = [literal substringFromIndex:zone.location + 1];
        if (!GPIsValidZoneName(zoneName)) {
            return FALSE; // incl. numeric-zone overflow / %0
        }
        literal = [literal substringToIndex:zone.location];
    }
    struct in6_addr addr;
    return inet_pton(AF_INET6, [literal UTF8String], &addr) == 1;
}

+ (BOOL) gpIsValidPortString:(NSString*)portString {
    if (portString.length == 0 || portString.length > 5) {
        return FALSE;
    }
    // Review-23 B6: digits only. NSScanner's scanInteger
    // accepts a leading sign, so "+47989" (and "-1" via
    // the range check's shadow) parsed as a port — a
    // signed port is not an address anyone dials, and it
    // canonicalised differently from the same unsigned
    // port everywhere identity was compared. ASCII digits
    // only: decimalDigitCharacterSet also matches e.g.
    // Arabic-Indic/fullwidth digits, which are not a port
    // any URL/socket parser accepts.
    if (!GPIsASCIIDigits(portString)) {
        return FALSE;
    }
    NSInteger port = [portString integerValue];
    return port >= 1 && port <= 65535;
}

+ (BOOL) gpIsUsableIPv4HostOrder:(uint32_t)h external:(BOOL)external {
    uint32_t a = h >> 24, b = (h >> 16) & 0xFF, c = (h >> 8) & 0xFF;
    if (h == 0 || a == 0 || a == 127) return NO; // unspecified/this-net/loopback
    if (a >= 224) return NO; // multicast/reserved/broadcast
    // Special ranges are never a real host, local or external:
    if (a == 192 && b == 0 && (c == 0 || c == 2)) return NO; // IETF special / TEST-NET-1
    if (a == 198 && (b == 18 || b == 19)) return NO; // benchmarking 198.18/15
    if (a == 198 && b == 51 && c == 100) return NO; // TEST-NET-2
    if (a == 203 && b == 0 && c == 113) return NO; // TEST-NET-3
    // Review-22 B3: AS112/AMT anycast blocks are globally
    // reachable (external scope keeps them) but are never a
    // local host address.
    if (!external
        && ((a == 192 && b == 31 && c == 196)   // AS112-v4 192.31.196/24
            || (a == 192 && b == 52 && c == 193) // AMT 192.52.193/24
            || (a == 192 && b == 12 && c == 109) // AS112 192.12.109/24
            || (a == 192 && b == 175 && c == 48))) return NO; // direct-delegation AS112
    if (external) {
        if (a == 10 || (a == 172 && b >= 16 && b <= 31)
            || (a == 192 && b == 168)) return NO; // private
        if (a == 169 && b == 254) return NO; // link-local
        if (a == 100 && b >= 64 && b <= 127) return NO; // CGNAT
        // Broader special blocks the reported-external check
        // has always rejected; STUN now matches it (B3).
        if (a == 192 && b == 0) return NO;
        if (a == 198 && b == 51) return NO;
        if (a == 203 && b == 0) return NO;
    }
    return YES;
}

+ (BOOL) gpIsUsableIPv6Bytes:(const uint8_t*)bytes external:(BOOL)external hasScope:(BOOL)hasScope {
    if (bytes == NULL) return NO;
    struct in6_addr addr;
    memcpy(&addr, bytes, sizeof(addr));
    if (IN6_IS_ADDR_UNSPECIFIED(&addr) || IN6_IS_ADDR_LOOPBACK(&addr)
        || IN6_IS_ADDR_MULTICAST(&addr)) return NO;
    // Special ranges are never a real host, local or external:
    if (bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D
        && bytes[3] == 0xB8) return NO; // documentation 2001:db8::/32
    // Review-22 B3: documentation 3fff::/20 (RFC 9637) —
    // inside 2000::/3, so the external global check alone
    // accepted it as a WAN/global address.
    if (bytes[0] == 0x3F && bytes[1] == 0xFF
        && (bytes[2] & 0xF0) == 0x00) return NO; // 3fff::/20
    // Review-22 B3: 2001::/23 IETF Protocol Assignments is
    // special-purpose except its globally-reachable
    // subranges. Reject the whole /23 (Teredo 2001::/32,
    // benchmarking 2001:2::/48, LISP EID 2001:5::/32,
    // ORCHID 2001:10::/28, ORCHIDv2 2001:20::/28, drone
    // remote ID 2001:30::/28, PCP/DNS-SD anycast
    // 2001:1::1-3, and unassigned space) in both scopes;
    // AMT 2001:3::/32 and AS112 2001:4:112::/48 are
    // globally reachable, so external scope keeps them,
    // but neither is ever a local host address.
    if (bytes[0] == 0x20 && bytes[1] == 0x01
        && (bytes[2] & 0xFE) == 0x00) {
        BOOL amt = bytes[2] == 0 && bytes[3] == 0x03; // 2001:3::/32
        BOOL as112 = bytes[2] == 0 && bytes[3] == 0x04
            && bytes[4] == 0x01 && bytes[5] == 0x12; // 2001:4:112::/48
        if (!external || !(amt || as112)) return NO;
    }
    // Direct-delegation AS112 2620:4f:8000::/48: same rule.
    if (!external && bytes[0] == 0x26 && bytes[1] == 0x20
        && bytes[2] == 0x00 && bytes[3] == 0x4F
        && bytes[4] == 0x80 && bytes[5] == 0x00) return NO;
    if (bytes[0] == 0x01 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 0
        && bytes[4] == 0 && bytes[5] == 0 && bytes[6] == 0
        && bytes[7] == 0) return NO; // discard-only 100::/64
    if (bytes[0] == 0x01 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 0
        && bytes[4] == 0 && bytes[5] == 0 && bytes[6] == 0
        && bytes[7] == 1) return NO; // dummy 100:0:0:1::/64 (Review-22 B3)
    if (bytes[0] == 0x5F && bytes[1] == 0x00) return NO; // SRv6 SIDs 5f00::/16
    // IPv4-mapped/compatible and NAT64 embed an IPv4 address
    // whose scope this check cannot see (a mapped loopback
    // or private address bypassed every scope rule).
    BOOL first80Zero = YES;
    for (int i = 0; i < 10; i++) {
        if (bytes[i] != 0) first80Zero = NO;
    }
    if (first80Zero && bytes[10] == 0xFF && bytes[11] == 0xFF) return NO; // ::ffff:0:0/96
    BOOL first96Zero = first80Zero && bytes[10] == 0 && bytes[11] == 0;
    if (first96Zero) return NO; // ::/96 compatible (incl. ::1, already above)
    if (bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF
        && bytes[3] == 0x9B) return NO; // NAT64 64:ff9b::/96 + 64:ff9b:1::/48
    if (IN6_IS_ADDR_LINKLOCAL(&addr) && !hasScope) return NO; // fe80::/10 needs a scope
    if (external) {
        // Global unicast only (2000::/3), minus tunnels whose
        // embedded IPv4 decides reachability, not this address.
        if ((bytes[0] & 0xE0) != 0x20) return NO;
        // Teredo 2001::/32 is covered by the 2001::/23
        // rule above (Review-22 B3).
        if (bytes[0] == 0x20 && bytes[1] == 0x02) return NO; // 6to4 2002::/16
    }
    return YES;
}

+ (NSInteger) gpLocalRankForAddressPortString:(NSString*)addressPort {
    NSString *address = [self addressPortStringToAddress:addressPort];
    if (address.length == 0) {
        address = addressPort; // bare address without a port
    }
    if (address.length == 0) return -1;
    address = GPStripTrailingRootDot(address);
    struct in_addr v4;
    if (inet_pton(AF_INET, [address UTF8String], &v4) == 1) {
        uint32_t h = ntohl(v4.s_addr);
        if (![self gpIsUsableIPv4HostOrder:h external:NO]) return -1;
        uint32_t a = h >> 24, b = (h >> 16) & 0xFF;
        if (a == 10 || (a == 172 && b >= 16 && b <= 31)
            || (a == 192 && b == 168)) return 0; // RFC1918
        if (a == 100 && b >= 64 && b <= 127) return 1; // CGNAT
        if (a == 169 && b == 254) return 2; // link-local
        return 3; // other usable IPv4
    }
    NSString *literal = address;
    BOOL hasScope = NO;
    NSRange zone = [literal rangeOfString:@"%"];
    if (zone.location != NSNotFound) {
        NSString *zoneName = [literal substringFromIndex:zone.location + 1];
        if (!GPIsValidZoneName(zoneName)) {
            return -1; // %0 / overflowing / junk zone: no scope
        }
        hasScope = YES;
        literal = [literal substringToIndex:zone.location];
    }
    struct in6_addr v6;
    if (inet_pton(AF_INET6, [literal UTF8String], &v6) == 1) {
        if (![self gpIsUsableIPv6Bytes:v6.s6_addr external:NO hasScope:hasScope]) {
            return -1;
        }
        if ((v6.s6_addr[0] & 0xFE) == 0xFC) return 4; // ULA
        if (v6.s6_addr[0] == 0xFE && (v6.s6_addr[1] & 0xC0) == 0xC0) return 5; // site-local
        if (IN6_IS_ADDR_LINKLOCAL(&v6)) return 6; // scoped link-local
        return 7; // other usable IPv6
    }
    return -1;
}

+ (NSString*) gpCanonicalAddressKeyForAddressPortString:(NSString*)addressPort {
    NSString *address = [self addressPortStringToAddress:addressPort];
    if (address.length == 0) {
        address = addressPort;
    }
    if (address.length == 0) return nil;
    address = GPStripTrailingRootDot(address);
    struct in_addr v4;
    if (inet_pton(AF_INET, [address UTF8String], &v4) == 1) {
        char buf[INET_ADDRSTRLEN];
        if (inet_ntop(AF_INET, &v4, buf, sizeof(buf)) == NULL) return nil;
        return [NSString stringWithUTF8String:buf];
    }
    NSString *literal = address;
    NSString *zone = nil;
    NSRange zoneRange = [literal rangeOfString:@"%"];
    if (zoneRange.location != NSNotFound) {
        zone = [literal substringFromIndex:zoneRange.location + 1];
        literal = [literal substringToIndex:zoneRange.location];
    }
    struct in6_addr v6;
    if (inet_pton(AF_INET6, [literal UTF8String], &v6) == 1) {
        char buf[INET6_ADDRSTRLEN];
        if (inet_ntop(AF_INET6, &v6, buf, sizeof(buf)) == NULL) return nil;
        NSString *canonical = [NSString stringWithUTF8String:buf];
        // Review-23 B1: canonicalise the zone. "%en0",
        // "%12" (en0's index) and "%012" are one scope but
        // produced three identities, so the same scoped
        // candidate deduped/proved as several addresses.
        // A zone on a non-link-local address names no
        // scope at all and is dropped from the identity.
        if (zone.length == 0 || !IN6_IS_ADDR_LINKLOCAL(&v6)) {
            return canonical;
        }
        unsigned int scopeId = 0;
        BOOL numericZone = GPIsASCIIDigits(zone);
        if (numericZone) {
            // Overflow/%0 must not truncate into another
            // scope's identity ("%4294967297" == scope 1).
            // Keep the zero-stripped digits as a distinct
            // identity instead; address parsing rejects it.
            if (!GPParseZoneScopeId(zone, &scopeId)) {
                NSString *stripped = zone;
                while (stripped.length > 1
                       && [stripped hasPrefix:@"0"]) {
                    stripped = [stripped substringFromIndex:1];
                }
                return [NSString stringWithFormat:@"%@%%%@",
                        canonical, stripped];
            }
        } else {
            scopeId = if_nametoindex([zone UTF8String]);
        }
        NSString *canonicalZone = scopeId != 0
            ? [NSString stringWithFormat:@"%u", scopeId]
            : [zone lowercaseString];
        return [NSString stringWithFormat:@"%@%%%@",
                canonical, canonicalZone];
    }
    return nil; // hostname/junk: no canonical IP identity
}

+ (NSString*) gpAddressPortStringByStrippingNonLinkLocalZone:(NSString*)addressPort {
    if (addressPort.length == 0) return addressPort;
    NSRange addressRange, portRange;
    if (![self parseAddressPortString:addressPort
                              address:&addressRange port:&portRange]) {
        return addressPort; // junk/hostname handling is the caller's
    }
    NSString *address = [addressPort substringWithRange:addressRange];
    // Canonicalise a trailing root dot away too (parse
    // above already proved it is a single dot on a valid
    // host): "mypc.example.com.:47989" and the dotless
    // spelling are one stored/dialled address, not two.
    if (![address containsString:@":"]
        && ![GPStripTrailingRootDot(address) isEqualToString:address]) {
        NSString *core = GPStripTrailingRootDot(address);
        return portRange.location == NSNotFound ? core
            : [NSString stringWithFormat:@"%@:%@", core,
               [addressPort substringWithRange:portRange]];
    }
    NSRange zone = [address rangeOfString:@"%"];
    if (zone.location == NSNotFound) return addressPort;
    NSString *literal = [address substringToIndex:zone.location];
    struct in6_addr v6;
    if (inet_pton(AF_INET6, [literal UTF8String], &v6) != 1
        || IN6_IS_ADDR_LINKLOCAL(&v6)) {
        return addressPort; // only link-local keeps its zone
    }
    if (portRange.location == NSNotFound) {
        return [addressPort hasPrefix:@"["]
            ? [NSString stringWithFormat:@"[%@]", literal] : literal;
    }
    return [NSString stringWithFormat:@"[%@]:%@",
            literal, [addressPort substringWithRange:portRange]];
}

+ (NSString*) addressPortStringToAddress:(NSString*)addressPort {
    NSRange addressRange, portRange;
    if (![self parseAddressPortString:addressPort address:&addressRange port:&portRange]) {
        return nil;
    }
    
    return [addressPort substringWithRange:addressRange];
}

+ (unsigned short) addressPortStringToPort:(NSString*)addressPort {
    NSRange addressRange, portRange;
    if (![self parseAddressPortString:addressPort address:&addressRange port:&portRange] || portRange.location == NSNotFound) {
        return 47989;
    }

    // Review-11 B-L8: validate the whole port string and its
    // range — "99999" truncated to a wrong port, "0"/"-1"/
    // "abc" became 0/65535, all silently polled forever.
    NSString *portString = [addressPort substringWithRange:portRange];
    NSScanner *scanner = [NSScanner scannerWithString:portString];
    NSInteger port = 0;
    if (![scanner scanInteger:&port] || ![scanner isAtEnd]
        || port < 1 || port > 65535) {
        return 47989;
    }
    return (unsigned short)port;
}

+ (NSString*) addressAndPortToAddressPortString:(NSString*)address port:(unsigned short)port {
    // Review-11 B-L4: no address, no string — formatting nil
    // produced the literal "(null):47989".
    if (address.length == 0) {
        return nil;
    }
    // Review-11 B-L8: port 0 is never a real host port.
    if (port == 0) {
        port = 47989;
    }
    // Review-12 B-L7: an address that does not parse back is
    // not stored (no "(null):port", no scheme/path junk).
    if ([address hasPrefix:@"["] && [address hasSuffix:@"]"]) {
        address = [address substringWithRange:NSMakeRange(1, address.length - 2)];
    }
    // Never store a zone on a non-link-local address: it
    // names no interface there, yet URL/Wake paths treated
    // it as a scope and could dial/send on the wrong one.
    {
        NSRange zone = [address rangeOfString:@"%"];
        if (zone.location != NSNotFound) {
            NSString *literal = [address substringToIndex:zone.location];
            struct in6_addr v6;
            if (inet_pton(AF_INET6, [literal UTF8String], &v6) == 1
                && !IN6_IS_ADDR_LINKLOCAL(&v6)) {
                address = literal;
            }
        }
    }
    // Store the dotless canonical form of an FQDN (see
    // GPStripTrailingRootDot); ".." is left for the probe
    // below to reject.
    if (![address containsString:@":"]) {
        address = GPStripTrailingRootDot(address);
    }
    NSString *probe = [address containsString:@":"]
        ? [NSString stringWithFormat:@"[%@]:%u", address, port]
        : [NSString stringWithFormat:@"%@:%u", address, port];
    if ([self addressPortStringToAddress:probe] == nil) {
        return nil;
    }
    return probe;
}

@end

@implementation NSString (NSStringWithTrim)

- (NSString *)trim {
    return [self stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

@end
