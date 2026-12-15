//
//  TemporaryApp.h
//  Moonlight
//
//  Created by Cameron Gutman on 9/30/15.
//  Copyright © 2015 Moonlight Stream. All rights reserved.
//

#import "TemporaryHost.h"
#import "App+CoreDataClass.h"

@interface TemporaryApp : NSObject

@property (nullable, nonatomic, retain) NSString *id;
@property (nullable, nonatomic, retain) NSString *name;
@property (nullable, nonatomic, retain) NSString *installPath;
@property (nonatomic)                   BOOL hdrSupported;
@property (nonatomic)                   BOOL hidden;
// Review-30: weak — the host owns its apps via appList;
// a strong back-pointer made host<->app a retain cycle, so
// every replaced/removed host graph leaked for the life of
// the process. Readers must tolerate nil once the host is
// gone (ObjC messaging already does; Swift sees Optional).
// Review-32 snapshot semantics: assigning host snapshots
// its UUID at that moment, and hash/isEqual key on the
// snapshot + app id — NOT on the live host. Re-assigning
// re-keys identity to the new host (clearing it for a
// UUID-less/nil host); a host that gains a UUID after
// attachment is only picked up on re-assignment. Identity
// survives the weak host deallocating. Re-keying is safe
// while the app sits in a set (hash is id-only, so the
// bucket never moves), but equality does follow the
// latest assignment: an app re-attached to another host
// no longer equals its old-host twin.
@property (nullable, nonatomic, weak) TemporaryHost *host;

NS_ASSUME_NONNULL_BEGIN

- (id) initFromApp:(App*)app withTempHost:(TemporaryHost*)tempHost;

- (NSComparisonResult)compareName:(TemporaryApp *)other;

- (void) propagateChangesToParent:(App*)parent withHost:(Host*)host;

NS_ASSUME_NONNULL_END

@end
