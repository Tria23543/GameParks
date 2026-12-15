//
//  PairManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/19/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "HttpManager.h"

@protocol PairCallback <NSObject>

- (void) startPairing:(NSString*)PIN;
- (void) pairSuccessful:(NSData*)serverCert;
- (void) pairFailed:(NSString*)message;
- (void) alreadyPaired;

@end

@interface PairManager : NSOperation
// The expected host UUID is snapshotted from the
// HttpManager's host (initWithHost:) at init time and
// checked against the serverinfo reply before pairing:
// a different PC now answering at the selected host's
// address must not be paired (or reported already
// paired) as that host, pinning its cert onto the
// selected host's record.
- (id) initWithManager:(HttpManager*)httpManager clientCert:(NSData*)clientCert callback:(id<PairCallback>)callback;
// Explicit expected UUID, for an address-only
// HttpManager or a caller that already holds the
// identity it selected. A nil/empty expected UUID keeps
// the UUID-less-host semantics of
// -[ServerInfoResponse gpIsForHostUUID:]: any identified
// reply is accepted, an unidentified one is not.
- (id) initWithManager:(HttpManager*)httpManager clientCert:(NSData*)clientCert expectedHostUUID:(NSString*)expectedHostUUID callback:(id<PairCallback>)callback;
@end
