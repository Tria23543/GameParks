//
//  TemporaryHost.h
//  Moonlight
//
//  Created by Cameron Gutman on 12/1/15.
//  Copyright © 2015 Moonlight Stream. All rights reserved.
//

#import "Utils.h"
#import "Host+CoreDataClass.h"

@interface TemporaryHost : NSObject

@property (atomic) State state;
@property (atomic) PairState pairState;
@property (atomic, nullable, retain) NSString * activeAddress;
@property (atomic, nullable, retain) NSString * currentGame;
@property (atomic) unsigned short httpsPort;
@property (atomic) BOOL isNvidiaServerSoftware;

@property (atomic, nullable, retain) NSData *serverCert;
@property (atomic, nullable, retain) NSString *address;
@property (atomic, nullable, retain) NSString *externalAddress;
@property (atomic, nullable, retain) NSString *localAddress;
@property (atomic, nullable, retain) NSString *ipv6Address;
// Review-20 B1: ranked local-address candidates from mDNS
// (best first, localAddress is the first). Transient — not
// persisted; the worker tries them after localAddress so a
// host whose best-ranked address is unreachable (stale
// interface, wrong subnet) is still found via the next.
@property (atomic, nullable, retain) NSArray<NSString*> *gpLocalAddressCandidates;
// Transient: address fields explicitly cleared (pruned junk
// local address, scrubbed stored IPv6) as opposed to merely
// unknown (nil on a fresh sighting). propagateChangesToParent:
// persists a clear only for these fields (or an empty-string
// value); a plain nil never overwrites stored data.
@property (atomic, nullable, retain) NSSet<NSString*> *gpClearedAddressFields;
@property (atomic, nullable, retain) NSString *mac;
@property (atomic)                   int serverCodecModeSupport;

NS_ASSUME_NONNULL_BEGIN

@property (atomic, retain) NSString *name;
@property (atomic, nullable, retain) NSString *uuid; // Review-10 B-L2: can be nil; Swift must not trap on it
@property (atomic, retain) NSSet *appList;

- (id) initFromHost:(Host*)host;

- (NSComparisonResult)compareName:(TemporaryHost *)other;

- (void) propagateChangesToParent:(Host*)host;

NS_ASSUME_NONNULL_END

@end
