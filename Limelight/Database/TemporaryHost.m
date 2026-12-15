//
//  TemporaryHost.m
//  Moonlight
//
//  Created by Cameron Gutman on 12/1/15.
//  Copyright © 2015 Moonlight Stream. All rights reserved.
//

#import "DataManager.h"
#import "TemporaryHost.h"
#import "TemporaryApp.h"

// Repair one stored address field on load. Returns the
// usable form, or nil with *junkOut=YES when a non-empty
// stored value is unusable (so the caller marks the field
// cleared and the repair persists on the next save instead
// of the junk resurrecting every launch). Bare IPv6 gains
// brackets+default port (older clients); a zone on a
// non-link-local address is stripped.
static NSString *GPRepairedStoredAddress(NSString *value, BOOL *junkOut) {
    *junkOut = NO;
    if (value.length == 0) {
        return nil;
    }
    NSString *trimmed = [value stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0
        || [trimmed isEqualToString:@"(null):47989"]
        || [trimmed isEqualToString:@":47989"]
        || [trimmed isEqualToString:@"(null)"]) {
        *junkOut = YES;
        return nil;
    }
    if ([Utils addressPortStringToAddress:trimmed] != nil) {
        return [Utils gpAddressPortStringByStrippingNonLinkLocalZone:trimmed];
    }
    // Bare IPv6 literal (no brackets/port), possibly zoned.
    NSString *rebuilt =
        [Utils addressAndPortToAddressPortString:trimmed port:47989];
    if (rebuilt != nil && [trimmed containsString:@":"]) {
        return rebuilt;
    }
    *junkOut = YES;
    return nil;
}

@implementation TemporaryHost

- (id) init {
    self = [super init];
    self.appList = [[NSMutableSet alloc] init];
    self.currentGame = @"0";
    self.state = StateUnknown;
    
    return self;
}

- (id) initFromHost:(Host*)host {
    self = [self init];
    
    // Repair every stored address field, not just IPv6:
    // junk local/external/address values were polled
    // forever and, being nil after any in-memory scrub,
    // were never persisted as cleared (propagate treated
    // nil as unknown), so they resurrected each launch.
    NSMutableSet<NSString*> *cleared = [NSMutableSet set];
    BOOL junk = NO;
    self.address = GPRepairedStoredAddress(host.address, &junk);
    if (junk) [cleared addObject:@"address"];
    self.externalAddress = GPRepairedStoredAddress(host.externalAddress, &junk);
    if (junk) [cleared addObject:@"externalAddress"];
    self.localAddress = GPRepairedStoredAddress(host.localAddress, &junk);
    if (junk) [cleared addObject:@"localAddress"];
    self.ipv6Address = GPRepairedStoredAddress(host.ipv6Address, &junk);
    if (junk) [cleared addObject:@"ipv6Address"];
    self.gpClearedAddressFields = cleared.count > 0 ? [cleared copy] : nil;
    self.mac = host.mac;
    self.name = host.name ?: @""; // Review-11 B-L3: name is non-null to Swift
    self.uuid = host.uuid;
    self.serverCodecModeSupport = host.serverCodecModeSupport;
    self.serverCert = host.serverCert;
    
    // Ensure we don't use a stale cached pair state if we haven't pinned the cert yet.
    // Review-13 B-M1: an EMPTY cert is no cert — paired without
    // one must re-pair, not sail into unpinned HTTPS/streaming.
    self.pairState = host.serverCert.length > 0 ? [host.pairState intValue] : PairStateUnpaired;
    if (self.pairState < PairStateUnknown || self.pairState > PairStatePaired) {
        self.pairState = PairStateUnknown;
    }
    
    NSMutableSet *appList = [[NSMutableSet alloc] init];

    // Review-12 B-L6: stored duplicate app records (same id)
    // showed as two entries — the set cannot dedupe them when
    // equality keys on a possibly-empty host UUID. First wins,
    // preferring a named record over a nameless duplicate.
    NSMutableDictionary<NSString*, TemporaryApp*> *byId = [NSMutableDictionary dictionary];
    for (App* app in host.appList) {
        TemporaryApp *tempApp = [[TemporaryApp alloc] initFromApp:app withTempHost:self];
        if (tempApp.id.length > 0) {
            TemporaryApp *existing = byId[tempApp.id];
            if (existing != nil) {
                if (existing.name.length == 0 && tempApp.name.length > 0) {
                    [appList removeObject:existing];
                    byId[tempApp.id] = tempApp;
                    [appList addObject:tempApp];
                }
                continue;
            }
            byId[tempApp.id] = tempApp;
        }
        [appList addObject:tempApp];
    }

    self.appList = appList;
    
    return self;
}

- (void) propagateChangesToParent:(Host*)parentHost {
    // Avoid overwriting existing data with nil if
    // we don't have everything populated in the temporary
    // host.
    // Non-empty overwrites (zone-stripped for non-link-local);
    // empty-string or an explicitly cleared field persists
    // the clear; plain nil is unknown and preserves stored.
    if (self.address.length > 0) {
        parentHost.address =
            [Utils gpAddressPortStringByStrippingNonLinkLocalZone:self.address];
    } else if (self.address != nil
               || [self.gpClearedAddressFields containsObject:@"address"]) {
        parentHost.address = nil;
    }
    if (self.externalAddress.length > 0) {
        parentHost.externalAddress =
            [Utils gpAddressPortStringByStrippingNonLinkLocalZone:self.externalAddress];
    } else if (self.externalAddress != nil
               || [self.gpClearedAddressFields containsObject:@"externalAddress"]) {
        parentHost.externalAddress = nil;
    }
    if (self.localAddress.length > 0) {
        parentHost.localAddress =
            [Utils gpAddressPortStringByStrippingNonLinkLocalZone:self.localAddress];
    } else if (self.localAddress != nil
               || [self.gpClearedAddressFields containsObject:@"localAddress"]) {
        parentHost.localAddress = nil;
    }
    if (self.ipv6Address.length > 0) {
        parentHost.ipv6Address =
            [Utils gpAddressPortStringByStrippingNonLinkLocalZone:self.ipv6Address];
    } else if (self.ipv6Address != nil
               || [self.gpClearedAddressFields containsObject:@"ipv6Address"]) {
        parentHost.ipv6Address = nil;
    }
    if (self.mac != nil) {
        parentHost.mac = self.mac;
    }
    if (self.serverCert != nil) {
        parentHost.serverCert = self.serverCert;
    }
    // Review-11 B-L2/L3: never overwrite a stored identity
    // with nil/empty.
    if (self.name.length > 0) {
        parentHost.name = self.name;
    }
    if (self.uuid.length > 0) {
        parentHost.uuid = self.uuid;
    }
    parentHost.serverCodecModeSupport = self.serverCodecModeSupport;
    parentHost.pairState = [NSNumber numberWithInt:self.pairState];
}

- (NSComparisonResult)compareName:(TemporaryHost *)other {
    // Review-11 B-L3: caseInsensitiveCompare:nil raises —
    // a stored host with no name crashed every sort.
    return [(self.name ?: @"") caseInsensitiveCompare:(other.name ?: @"")];
}

- (NSUInteger)hash {
    return [self.uuid hash];
}

- (BOOL)isEqual:(id)object {
    if (self == object) {
        return YES;
    }
    
    if (![object isKindOfClass:[self class]]) {
        return NO;
    }
    
    // Review-11 B-L2: equality needs a non-empty UUID on both
    // sides — two UUID-less hosts are not the same host.
    NSString *otherUUID = ((TemporaryHost*)object).uuid;
    return self.uuid.length > 0 && [self.uuid isEqualToString:otherUUID];
}

@end
