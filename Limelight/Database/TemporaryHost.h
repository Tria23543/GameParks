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
// v2.60 group C: Apollo extensions from paired HTTPS
// serverinfo. Transient — never persisted (propagate
// ignores them), nil on stock Sunshine, which sends
// neither tag. gpApolloPermission is the PERM bitmask
// (clipboard_read 0x20000, server_cmd 0x100000);
// gpServerCommands is the advertised ServerCommand name
// list, index-addressed by the 0x3000 control message.
@property (atomic, nullable, retain) NSNumber *gpApolloPermission;
// Audit-net V4: YES while this record's identity/address
// fields come only from unauthenticated discovery
// (mDNS/scanner/manual HTTP serverinfo) and have not been
// confirmed by pairing or pinned HTTPS. Transient.
// propagateChangesToParent: persists only name/UUID/the
// sighting address for such a host — MAC and the
// local/external/IPv6 address sets stay in memory until
// pairing/pinned HTTPS confirms them.
@property (atomic) BOOL gpUnverifiedDiscovery;
// Audit-net V3: server major version last seen over
// pinned HTTPS (0 = never authenticated). Pairing refuses
// a SHA-1 downgrade claim below a known gen-7 host.
@property (atomic) NSInteger gpKnownServerMajorVersion;
@property (atomic, nullable, retain) NSArray<NSString*> *gpServerCommands;

NS_ASSUME_NONNULL_BEGIN

@property (atomic, retain) NSString *name;
@property (atomic, nullable, retain) NSString *uuid; // Review-10 B-L2: can be nil; Swift must not trap on it
@property (atomic, retain) NSSet *appList;

// Validate/repair an address value for one of the four
// address fields (@"address", @"externalAddress",
// @"localAddress", @"ipv6Address"): returns the usable
// form (trimmed, bare IPv6 bracketed, non-link-local zone
// stripped) or nil when the value is empty/junk or an IP
// literal outside the field's scope — an externalAddress
// must be a public/global IP (rank 3/7), an ipv6Address a
// usable IPv6 literal, address/localAddress a usable IP
// of either scope. Hostnames stay usable for
// address/local/external (their scope is unknowable
// without resolving). Shared by stored-record repair,
// duplicate merge and discovery merge so no path can
// resurrect an address another path would have pruned.
+ (nullable NSString*) gpValidatedAddress:(nullable NSString*)value
                                 forField:(NSString*)field;
// Drop cleared-field markers for fields that have since
// been repopulated with a non-empty value. A stale marker
// otherwise outlives the junk it cleared: it blocks
// duplicate merge-back of a valid address and, once the
// repopulated value later reads as unknown (nil), makes
// propagateChangesToParent: persist a clear over the
// stored valid address.
- (void) gpPruneClearedAddressFieldsForRepopulatedFields;

- (id) initFromHost:(Host*)host;

- (NSComparisonResult)compareName:(TemporaryHost *)other;

- (void) propagateChangesToParent:(Host*)host;

NS_ASSUME_NONNULL_END

@end
