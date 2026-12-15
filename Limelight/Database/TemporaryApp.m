//
//  TemporaryApp.m
//  Moonlight
//
//  Created by Cameron Gutman on 9/30/15.
//  Copyright © 2015 Moonlight Stream. All rights reserved.
//

#import "TemporaryApp.h"

@implementation TemporaryApp {
    // Review-30: snapshot of the host UUID for identity.
    // host is weak; without this, hash/isEqual changed
    // under an app already sitting in a set when its host
    // deallocated, corrupting set lookups.
    NSString *_hostUUIDSnapshot;
}

- (void)setHost:(TemporaryHost *)host {
    _host = host;
    if (host.uuid.length > 0) {
        _hostUUIDSnapshot = [host.uuid copy];
    }
}

- (NSString *)gpHostUUID {
    if (_hostUUIDSnapshot.length == 0 && self.host.uuid.length > 0) {
        // The host gained its UUID after being attached.
        _hostUUIDSnapshot = [self.host.uuid copy];
    }
    return _hostUUIDSnapshot;
}

- (id) initFromApp:(App*)app withTempHost:(TemporaryHost*)tempHost {
    self = [self init];
    
    self.id = app.id;
    self.name = app.name ?: @""; // Review-11 B-L3
    self.hdrSupported = app.hdrSupported;
    self.hidden = app.hidden;
    self.host = tempHost;
    
    return self;
}

- (void) propagateChangesToParent:(App*)parent withHost:(Host*)host {
    parent.id = self.id;
    // Review-12 B-L6: never overwrite a stored name with nil/empty.
    if (self.name.length > 0 || parent.name.length == 0) {
        parent.name = self.name ?: @"";
    }
    parent.hdrSupported = self.hdrSupported;
    parent.hidden = self.hidden;
    parent.host = host;
}

- (NSComparisonResult)compareName:(TemporaryApp *)other {
    // Review-11 B-L3: nil-coalesce both sides (compare:nil raises).
    return [(self.name ?: @"") caseInsensitiveCompare:(other.name ?: @"")];
}

- (NSUInteger)hash {
    // Review-30: host is weak now and may be nil; messaging
    // nil yields 0, which is consistent with isEqual below
    // (identity-less apps are only equal to themselves).
    return [[self gpHostUUID] hash] * 31 + [self.id hash];
}

- (BOOL)isEqual:(id)object {
    if (self == object) {
        return YES;
    }

    if (![object isKindOfClass:[self class]]) {
        return NO;
    }

    // Review-30: equality needs a non-empty host UUID and
    // app id on both sides (mirrors TemporaryHost) — two
    // identity-less apps (nil/empty UUID or id, e.g. after
    // the weak host deallocated) are not the same app, and
    // treating them as equal collapsed distinct entries in
    // sets. The old cast to the CoreData App class was
    // also wrong; the other object is a TemporaryApp.
    TemporaryApp *other = (TemporaryApp*)object;
    return [self gpHostUUID].length > 0 && self.id.length > 0 &&
    [[self gpHostUUID] isEqualToString:[other gpHostUUID]] &&
    [self.id isEqualToString:other.id];
}

@end
