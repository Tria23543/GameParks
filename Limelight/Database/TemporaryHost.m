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
// of the junk resurrecting every launch). Scope is part
// of usable: a private/CGNAT/link-local/ULA address in
// externalAddress (or a loopback/special-range address in
// any field, an IPv4/hostname in ipv6Address) parses fine
// but can never be dialled as that field, so it clears
// here instead of being polled forever.
static NSString *GPRepairedStoredAddress(NSString *value,
                                         NSString *field,
                                         BOOL *junkOut) {
    *junkOut = NO;
    if (value.length == 0) {
        return nil;
    }
    NSString *repaired =
        [TemporaryHost gpValidatedAddress:value forField:field];
    if (repaired == nil) {
        *junkOut = YES;
    }
    return repaired;
}

// One address field's propagate rule: a validated
// non-empty value overwrites; empty-string or an
// explicitly cleared field persists the clear; plain nil
// is unknown and preserves stored. A non-empty value that
// fails validation (junk, wrong scope for the field)
// never overwrites a stored valid address, and clears a
// stored value that is itself junk/wrong-scope so the
// repair persists instead of resurrecting next launch.
static NSString *GPPropagatedAddress(NSString *value,
                                     NSString *field,
                                     NSSet<NSString*> *clearedFields,
                                     NSString *parentValue) {
    NSString *parentValidated =
        [TemporaryHost gpValidatedAddress:parentValue forField:field];
    if (value.length > 0) {
        NSString *validated =
            [TemporaryHost gpValidatedAddress:value forField:field];
        return validated != nil ? validated : parentValidated;
    }
    if (value != nil || [clearedFields containsObject:field]) {
        return nil;
    }
    // Unknown preserves a valid stored address (in its
    // repaired form); a junk/wrong-scope stored value
    // clears rather than resurrecting on the next launch.
    return parentValidated;
}

@implementation TemporaryHost

+ (nullable NSString*) gpValidatedAddress:(nullable NSString*)value
                                forField:(NSString*)field {
    NSString *trimmed = [value stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0
        || [trimmed isEqualToString:@"(null):47989"]
        || [trimmed isEqualToString:@":47989"]
        || [trimmed isEqualToString:@"(null)"]) {
        return nil;
    }
    NSString *candidate = trimmed;
    if ([Utils addressPortStringToAddress:candidate] == nil) {
        // Bare IPv6 literal (no brackets/port), possibly
        // zoned (older clients).
        NSString *rebuilt =
            [Utils addressAndPortToAddressPortString:trimmed port:47989];
        if (rebuilt == nil || ![trimmed containsString:@":"]) {
            return nil;
        }
        candidate = rebuilt;
    }
    candidate =
        [Utils gpAddressPortStringByStrippingNonLinkLocalZone:candidate];
    NSString *address = [Utils addressPortStringToAddress:candidate];
    if (address.length == 0) {
        return nil;
    }
    NSInteger rank =
        [Utils gpLocalRankForAddressPortString:candidate];
    // An IP literal has a canonical key even when its scope
    // is unusable (rank -1: loopback/special/mapped); a
    // hostname has none and keeps the benefit of the doubt
    // except in ipv6Address, where only a literal belongs.
    BOOL isIPLiteral = rank >= 0
        || [Utils gpCanonicalAddressKeyForAddressPortString:candidate] != nil;
    if ([field isEqualToString:@"externalAddress"]) {
        // Public/global only (rank 3 IPv4, 7 IPv6): a
        // private/CGNAT/link-local/ULA external address is
        // unreachable from outside and only poisons polls.
        if (isIPLiteral && rank != 3 && rank != 7) {
            return nil;
        }
    } else if ([field isEqualToString:@"ipv6Address"]) {
        if (!isIPLiteral || rank < 0
            || ![address containsString:@":"]) {
            return nil;
        }
    } else if (isIPLiteral && rank < 0) {
        return nil; // address/localAddress: usable IP or hostname
    }
    return candidate;
}

- (void) gpPruneClearedAddressFieldsForRepopulatedFields {
    if (self.gpClearedAddressFields.count == 0) {
        return;
    }
    NSMutableSet<NSString*> *kept =
        [NSMutableSet setWithSet:self.gpClearedAddressFields];
    if (self.address.length > 0) [kept removeObject:@"address"];
    if (self.externalAddress.length > 0) {
        [kept removeObject:@"externalAddress"];
    }
    if (self.localAddress.length > 0) {
        [kept removeObject:@"localAddress"];
    }
    if (self.ipv6Address.length > 0) {
        [kept removeObject:@"ipv6Address"];
    }
    self.gpClearedAddressFields =
        kept.count > 0 ? [kept copy] : nil;
}

- (id) init {
    self = [super init];
    // Review-30: name/appList are nonnull to Swift, but
    // init never set name — manual-add/populate only fill
    // it when the hostname is non-empty, so a nameless host
    // handed Swift a nil String and trapped on first use.
    self.name = @"";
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
    self.address = GPRepairedStoredAddress(host.address, @"address", &junk);
    if (junk) [cleared addObject:@"address"];
    self.externalAddress = GPRepairedStoredAddress(host.externalAddress, @"externalAddress", &junk);
    if (junk) [cleared addObject:@"externalAddress"];
    self.localAddress = GPRepairedStoredAddress(host.localAddress, @"localAddress", &junk);
    if (junk) [cleared addObject:@"localAddress"];
    self.ipv6Address = GPRepairedStoredAddress(host.ipv6Address, @"ipv6Address", &junk);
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
    // Audit-net V4: a stored record with no pinned cert was
    // never authenticated; its MAC/address sets must not be
    // re-persisted (or trusted for wake/polling) until
    // pairing or pinned HTTPS confirms them.
    self.gpUnverifiedDiscovery = host.serverCert.length == 0;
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
    // Audit-net V4: unverified (unauthenticated-discovery)
    // hosts persist only name/UUID/address below. MAC and
    // local/external/IPv6 sets are cleared in the store
    // until pairing/pinned HTTPS confirms them, so a fake
    // first-seen PC cannot plant a wake target or poll
    // addresses that survive relaunch.
    BOOL gpUnverified = self.gpUnverifiedDiscovery
        && self.serverCert.length == 0;
    // Avoid overwriting existing data with nil if
    // we don't have everything populated in the temporary
    // host.
    // A field repopulated since it was cleared no longer
    // carries its cleared marker into this save.
    [self gpPruneClearedAddressFieldsForRepopulatedFields];
    parentHost.address = GPPropagatedAddress(
        self.address, @"address",
        self.gpClearedAddressFields, parentHost.address);
    parentHost.externalAddress = gpUnverified ? nil
        : GPPropagatedAddress(
        self.externalAddress, @"externalAddress",
        self.gpClearedAddressFields, parentHost.externalAddress);
    parentHost.localAddress = gpUnverified ? nil
        : GPPropagatedAddress(
        self.localAddress, @"localAddress",
        self.gpClearedAddressFields, parentHost.localAddress);
    parentHost.ipv6Address = gpUnverified ? nil
        : GPPropagatedAddress(
        self.ipv6Address, @"ipv6Address",
        self.gpClearedAddressFields, parentHost.ipv6Address);
    // Audit-net V4: unverified discovery clears the stored MAC.
    // Audit D-13: empty identity values never overwrite
    // stored ones (nil was guarded; empty was not).
    if (gpUnverified) {
        parentHost.mac = nil;
    } else if (self.mac.length > 0) {
        parentHost.mac = self.mac;
    }
    if (self.serverCert.length > 0) {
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
    // Audit D-13: unknown/zero capability and pair
    // verdicts do not erase known stored values.
    if (self.serverCodecModeSupport != 0
        || parentHost.serverCodecModeSupport == 0) {
        parentHost.serverCodecModeSupport = self.serverCodecModeSupport;
    }
    if (self.pairState != PairStateUnknown
        || parentHost.pairState.intValue == PairStateUnknown) {
        parentHost.pairState = [NSNumber numberWithInt:self.pairState];
    }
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
