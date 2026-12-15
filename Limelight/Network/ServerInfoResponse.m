//
//  ServerInfoResponse.m
//  Moonlight
//
//  Created by Diego Waxemberg on 2/1/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "ServerInfoResponse.h"
#import "WakeOnLanManager.h"
#include <arpa/inet.h>

// Review-13 B-L14: server-supplied identity text is shown in
// UI and used as keys — strip controls, cap length.
static NSString* GPCleanServerString(NSString *raw, NSUInteger cap) {
    if (raw == nil) return nil;
    NSString *clean = [[raw componentsSeparatedByCharactersInSet:
        [NSCharacterSet controlCharacterSet]] componentsJoinedByString:@" "];
    clean = [clean stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return clean.length > cap ? [clean substringToIndex:cap] : clean;
}
// Review-13 B-L14: a reported IP must parse as a literal and
// not be unspecified; a "local" address must not be loopback.
static BOOL GPIsUsableReportedIP(NSString *raw, BOOL rejectLoopback) {
    struct in_addr v4;
    struct in6_addr v6;
    if (inet_pton(AF_INET, [raw UTF8String], &v4) == 1) {
        uint32_t host = ntohl(v4.s_addr);
        if (host == 0) return NO;
        if (rejectLoopback && (host >> 24) == 127) return NO;
        return YES;
    }
    if (inet_pton(AF_INET6, [raw UTF8String], &v6) == 1) {
        static const uint8_t zero[16] = {0};
        if (memcmp(&v6, zero, 16) == 0) return NO;
        if (rejectLoopback && IN6_IS_ADDR_LOOPBACK(&v6)) return NO;
        return YES;
    }
    return NO;
}
#import <libxml2/libxml/xmlreader.h>

@implementation ServerInfoResponse
@synthesize data, statusCode, statusMessage;

- (void) populateWithData:(NSData *)xml {
    self.data = xml;
    [super parseData];
}

- (void) populateHost:(TemporaryHost*)host {
    // Review-7: a response missing these tags used to overwrite
    // known identity fields with nil (a nil UUID breaks host
    // identity/pairing matching). Keep the existing value when
    // the tag is absent or empty.
    NSString *name = GPCleanServerString([self getStringTag:TAG_HOSTNAME], 128);
    if (name.length > 0) {
        host.name = name;
    }
    NSString *uuid = GPCleanServerString([self getStringTag:TAG_UNIQUE_ID], 128);
    if (uuid.length > 0) {
        host.uuid = uuid;
    }
    NSString *mac = [[self getStringTag:TAG_MAC_ADDRESS] trim];
    // Review-13 B-L14: only a valid MAC overwrites the known
    // one (junk broke Wake-on-LAN silently).
    if (mac.length > 0 && [WakeOnLanManager isValidMacAddress:mac]) {
        host.mac = mac;
    }
    // Review-12 B-L11: preserve the known current game when
    // the tag is missing (nil overwrote it).
    NSString *currentGame = [[self getStringTag:TAG_CURRENT_GAME] trim];
    // Review-13 B-L14: digits only ("0" = none); junk/empty
    // preserves the known value instead of overwriting it.
    if (currentGame.length > 0
        && [currentGame rangeOfCharacterFromSet:
            [[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound) {
        host.currentGame = currentGame;
    }
    
    NSInteger httpsPort;
    // Review-11 B-L8: a server-supplied port outside 1-65535
    // truncated into a wrong port (99999 -> 34463); fall back
    // to the default instead.
    if ([self getIntTag:TAG_HTTPS_PORT value:&httpsPort]
        && httpsPort >= 1 && httpsPort <= 65535) {
        host.httpsPort = (unsigned short)httpsPort;
    }
    else if (host.httpsPort == 0) {
        // Review-12 B-L11: default only when nothing is known —
        // a missing/junk tag must not overwrite a known
        // custom HTTPS port with 47984.
        host.httpsPort = 47984;
    }
    
    // We might get an IPv4 loopback address if we're using GS IPv6 Forwarder
    NSString *lanAddr = [[self getStringTag:TAG_LOCAL_IP] trim];
    // Review-7: a missing/empty LocalIP fell into this branch
    // (nil hasPrefix: is NO) and stored "(null):47989" / ":47989"
    // as the local address, which every later poll then tried.
    if (lanAddr.length > 0 && GPIsUsableReportedIP(lanAddr, YES)) {
        unsigned short localPort;
        
        // If we reached this host through this port, store our port there
        if (host.activeAddress && [lanAddr isEqualToString:[Utils addressPortStringToAddress:host.activeAddress]]) {
            localPort = [Utils addressPortStringToPort:host.activeAddress];
        }
        else if (host.localAddress) {
            // If there's an existing local address, use the port from that
            localPort = [Utils addressPortStringToPort:host.localAddress];
        }
        else {
            // If all else fails, use 47989
            localPort = 47989;
        }
        
        host.localAddress = [Utils addressAndPortToAddressPortString:lanAddr port:localPort];
    }
    
    // This is a Sunshine extension for WAN port remapping
    NSInteger externalHttpPort;
    // Review-11 B-L8: validate before it truncates into the
    // unsigned-short port parameter below.
    if (![self getIntTag:TAG_EXTERNAL_PORT value:&externalHttpPort]
        || externalHttpPort < 1 || externalHttpPort > 65535) {
        // Review-12 B-L11: preserve a known external port on a
        // missing/junk tag before falling back.
        if (host.externalAddress) {
            externalHttpPort = [Utils addressPortStringToPort:host.externalAddress];
        }
        else if (host.activeAddress) {
            externalHttpPort = [Utils addressPortStringToPort:host.activeAddress];
        }
        else {
            // Otherwise use the default
            externalHttpPort = 47989;
        }
    }
    
    // Modern GFE versions don't actually give us a WAN address anymore
    // so we leave the one that we populated from mDNS discovery via STUN.
    NSString *wanAddr = [[self getStringTag:TAG_EXTERNAL_IP] trim];
    if (wanAddr.length > 0 && GPIsUsableReportedIP(wanAddr, NO)) {
        host.externalAddress = [Utils addressAndPortToAddressPortString:wanAddr port:externalHttpPort];
    }
    else if (host.externalAddress) {
        // If we have an external address (via STUN) already, we still need to populate the port
        // Review-11 B-L4: an unparseable stored address yields
        // nil here — keep the old value rather than storing
        // nil/"(null):port" over it.
        NSString *rebuilt = [Utils addressAndPortToAddressPortString:[Utils addressPortStringToAddress:host.externalAddress] port:(unsigned short)externalHttpPort];
        if (rebuilt != nil) {
            host.externalAddress = rebuilt;
        }
    }
    
    NSString *state = [[self getStringTag:TAG_STATE] trim];
    if (state.length > 0 && ![state hasSuffix:@"_SERVER_BUSY"]) {
        // GFE 2.8 started keeping currentgame set to the last game played. As a result, it no longer
        // has the semantics that its name would indicate. To contain the effects of this change as much
        // as possible, we'll force the current game to zero if the server isn't in a streaming session.
        host.currentGame = @"0";
    }
    
    // GFE uses the Mjolnir codename in their state enum values.
    // Review-12 B-L11: only overwrite when state was reported.
    if (state.length > 0) {
        host.isNvidiaServerSoftware = [state containsString:@"MJOLNIR"];
    }
    
    NSInteger pairStatus;
    if ([self getIntTag:TAG_PAIR_STATUS value:&pairStatus]
        && (pairStatus == 0 || pairStatus == 1)) {
        // Review-13 B-M1: the server saying "paired" is not
        // enough — without the pinned cert there is nothing to
        // verify TLS against, so this phone must pair again.
        host.pairState = (pairStatus && host.serverCert.length > 0)
            ? PairStatePaired : PairStateUnpaired;
    } else if (host.pairState == PairStateUnknown) {
        // Review-12 B-L11: missing/junk PairStatus preserves a
        // known pair state instead of resetting it to Unknown.
        host.pairState = PairStateUnknown;
    }
    
    NSInteger codecMode;
    if ([self getIntTag:@"ServerCodecModeSupport" value:&codecMode]
        && codecMode >= 0 && codecMode <= 0xFFFF) {
        host.serverCodecModeSupport = (int)codecMode;
    }
}

@end
