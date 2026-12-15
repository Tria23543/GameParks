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
    
    self.address = host.address;
    self.externalAddress = host.externalAddress;
    self.localAddress = host.localAddress;
    self.ipv6Address = host.ipv6Address;
    self.mac = host.mac;
    self.name = host.name ?: @""; // Review-11 B-L3: name is non-null to Swift
    self.uuid = host.uuid;
    self.serverCodecModeSupport = host.serverCodecModeSupport;
    self.serverCert = host.serverCert;
    
    // Older clients stored a non-URL-escaped IPv6 string. Try to detect that and fix it up.
    // Review-11 B-L4: only a non-empty value — nil fell into
    // this branch (![nil containsString:] is YES) and became
    // the literal "(null):47989", which was then persisted
    // and polled forever. Scrub that stored form too.
    if ([self.ipv6Address isEqualToString:@"(null):47989"]
        || [self.ipv6Address isEqualToString:@":47989"]) {
        self.ipv6Address = nil;
    }
    else if (self.ipv6Address.length > 0 && ![self.ipv6Address containsString:@"["]) {
        self.ipv6Address = [Utils addressAndPortToAddressPortString:self.ipv6Address port:47989];
    }
    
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
    if (self.address != nil) {
        parentHost.address = self.address;
    }
    if (self.externalAddress != nil) {
        parentHost.externalAddress = self.externalAddress;
    }
    if (self.localAddress != nil) {
        parentHost.localAddress = self.localAddress;
    }
    if (self.ipv6Address != nil) {
        parentHost.ipv6Address = self.ipv6Address;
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
