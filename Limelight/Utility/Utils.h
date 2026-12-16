//
//  Utils.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

@interface Utils : NSObject

typedef NS_ENUM(int, PairState) {
    PairStateUnknown,
    PairStateUnpaired,
    PairStatePaired
};

typedef NS_ENUM(int, State) {
    StateUnknown,
    StateOffline,
    StateOnline
};

FOUNDATION_EXPORT NSString *const deviceName;

+ (NSData*) randomBytes:(NSInteger)length;
// Audit-net P10: constant-time equality for pairing hashes/pins.
+ (BOOL) gpConstantTimeEqualData:(NSData*)a toData:(NSData*)b;
+ (NSString*) bytesToHex:(NSData*)data;
+ (NSData*) hexToBytes:(NSString*) hex;
+ (void) addHelpOptionToDialog:(UIAlertController*)dialog;
+ (BOOL) isActiveNetworkVPN;
+ (BOOL) parseAddressPortString:(NSString*)addressPort address:(NSRange*)address port:(NSRange*)port;
+ (NSString*) addressPortStringToAddress:(NSString*)addressPort;
+ (unsigned short) addressPortStringToPort:(NSString*)addressPort;
+ (NSString*) addressAndPortToAddressPortString:(NSString*)address port:(unsigned short)port;
// Review-21 B3: one special-range/scope validation shared by
// STUN results, reported LocalIP/ExternalIP, mDNS candidates
// and the best-global IPv6 pick, so no path accepts an
// address another path rejects as unusable.
+ (BOOL) gpIsUsableIPv4HostOrder:(uint32_t)hostOrder external:(BOOL)external;
+ (BOOL) gpIsUsableIPv6Bytes:(const uint8_t*)bytes external:(BOOL)external hasScope:(BOOL)hasScope;
// Review-21 B1: unified local-candidate rank for an
// address[:port] string (lower is better, -1 = not a usable
// local candidate). IPv4 RFC1918 > CGNAT > link-local >
// other usable IPv4, then IPv6 ULA > site-local > scoped
// link-local > other usable IPv6 — the mDNS ranking order.
+ (NSInteger) gpLocalRankForAddressPortString:(NSString*)addressPort;
// Review-22 B2: canonical identity of an address[:port]
// string for dedupe/proven checks — inet_ntop-normalised IP
// (plus zone, when present), port ignored. Nil for hostnames
// and junk, so callers fall back to string comparison there.
+ (NSString*) gpCanonicalAddressKeyForAddressPortString:(NSString*)addressPort;
// A zone only names an interface for link-local IPv6. Strip
// it from any other stored address[:port] (preserving the
// presence/absence of a port); a hostname's single trailing
// root dot is canonicalised away the same way. Other
// strings pass through.
+ (NSString*) gpAddressPortStringByStrippingNonLinkLocalZone:(NSString*)addressPort;

#if !TARGET_OS_TV
+ (void) launchUrl:(NSString*)urlString;
#endif

@end

@interface NSString (NSStringWithTrim)

- (NSString*) trim;

@end
