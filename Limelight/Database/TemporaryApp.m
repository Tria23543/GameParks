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
    // Review-31: always update the snapshot, clearing it
    // when the new host has no UUID. The old code only
    // ever set it, so re-attaching to a different (or
    // UUID-less) host kept the previous host's identity
    // in hash/isEqual — the app compared as belonging to
    // a host it no longer belonged to.
    // Review-32: re-attaching therefore RE-KEYS identity
    // (isEqual follows the latest host — deliberate, see
    // Review-31), so the snapshot swap itself must be
    // safe against a concurrent hash/isEqual on another
    // thread: unsynchronised, the reader could load the
    // old snapshot pointer just as this assignment
    // released its last reference. The copy is taken
    // outside the lock; only the pointer swap is inside.
    // Re-keying cannot corrupt a set the app already sits
    // in (host.appList) because hash no longer mixes the
    // host in — see hash below.
    NSString *snapshot = host.uuid.length > 0 ? [host.uuid copy] : nil;
    @synchronized (self) {
        _hostUUIDSnapshot = snapshot;
    }
}

- (NSString *)gpHostUUID {
    // Review-31: no lazy backfill. Mutating the snapshot
    // on read changed hash/isEqual under an app already
    // sitting in a set (the exact corruption the snapshot
    // exists to prevent) the first time anything hashed it
    // after its host gained a UUID. The snapshot is
    // written only by setHost:; a host that gains its UUID
    // after being attached is picked up when the app is
    // re-attached, and until then the app is
    // identity-less (equal only to itself), never
    // silently re-keyed mid-set.
    // Review-32: read under the same lock setHost:
    // swaps under, and retain into a local before
    // returning, so a concurrent re-attach cannot free
    // the snapshot between the load and the retain.
    @synchronized (self) {
        NSString *snapshot = _hostUUIDSnapshot;
        return snapshot;
    }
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
    // Audit D-13: an empty id never overwrites identity.
    if (self.id.length > 0 || parent.id.length == 0) {
        parent.id = self.id;
    }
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
    // Review-32: hash on the app id ALONE, never the host
    // snapshot. setHost: re-keys identity (isEqual follows
    // the latest host), and apps live in host.appList
    // NSSets while callers re-attach them (app.host = host
    // over a list the app is already in): mixing the host
    // into the hash changed the bucket under a seated
    // member, so containsObject:/removeObject: missed it
    // and duplicates could enter. Equal apps always share
    // an id (isEqual requires it), so id-only hashing
    // keeps the hash/isEqual contract, re-attachment
    // never moves the bucket, and a lookup by a twin of
    // the NEW host finds the app while a twin of the old
    // host correctly does not. Same-id apps on different
    // hosts merely share a bucket; isEqual separates
    // them. (Messaging a nil id yields 0 — identity-less
    // apps collide in one bucket and are equal only to
    // themselves, as before.)
    return [self.id hash];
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
