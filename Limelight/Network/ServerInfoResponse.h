//
//  ServerInfoResponse.h
//  Moonlight
//
//  Created by Diego Waxemberg on 2/1/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "HttpResponse.h"
#import "TemporaryHost.h"

#define TAG_HOSTNAME @"hostname"
#define TAG_EXTERNAL_IP @"ExternalIP"
#define TAG_HTTPS_PORT @"HttpsPort"
#define TAG_LOCAL_IP @"LocalIP"
#define TAG_UNIQUE_ID @"uniqueid"
#define TAG_MAC_ADDRESS @"mac"
#define TAG_PAIR_STATUS @"PairStatus"
#define TAG_STATE @"state"
#define TAG_CURRENT_GAME @"currentgame"

// Sunshine extension
#define TAG_EXTERNAL_PORT @"ExternalPort"

// Apollo extensions (v2.60 group C), paired HTTPS only
#define TAG_APOLLO_PERMISSION @"Permission"
#define TAG_APOLLO_SERVER_COMMAND @"ServerCommand"

@interface ServerInfoResponse : HttpResponse <Response>

- (void) populateWithData:(NSData *)data;
- (void) populateHost:(TemporaryHost*)host;
// Review-26: identity guard for a response that will be
// applied to a known host (activation, post-quit refresh,
// HTTPS-port lookup). The address may now answer as a
// different PC (DHCP reuse, cloud IP reassignment): a
// missing UUID never proves this host, and a different
// UUID must not populate/pair/quit-verify the known one.
// A UUID-less known host is proved by any identified
// response (populateHost: then assigns the UUID).
- (BOOL) gpIsForHostUUID:(nullable NSString*)hostUUID;
// v2.60 group C / audit-net P8: set by HttpManager ONLY
// when the TLS challenge handler verified the leaf
// against the pinned cert for this request — never from
// the URL scheme alone. The Apollo fields below are only
// populated onto a host from such a response — an
// unauthenticated HTTP answer must not plant a permission
// bitmask or a server-command list whose indices later
// run against the real host.
@property (nonatomic) BOOL gpFromPinnedHttps;
// v2.60 group C: Apollo Permission bitmask, or nil when
// the tag is absent/junk (stock Sunshine sends none).
- (nullable NSNumber*) gpApolloPermission;
// v2.60 group C: every ServerCommand element in order
// (the tag repeats, so the first-duplicate-wins element
// map cannot hold it), or nil when none is present.
- (nullable NSArray<NSString*>*) gpServerCommands;

@end

