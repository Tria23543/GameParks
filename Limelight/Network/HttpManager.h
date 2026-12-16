//
//  HttpManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/16/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "HttpResponse.h"
#import "HttpRequest.h"
#import "StreamConfiguration.h"
#import "TemporaryHost.h"

// v2.60 group C: Apollo clipboard body — raw text, never
// XML. populateWithData: stores the bytes verbatim; the
// HTTP status is filled in by HttpManager (like box art).
@interface GPClipboardResponse : HttpResponse
@end

@interface HttpManager : NSObject <NSURLSessionDelegate>

- (id) initWithHost:(TemporaryHost*) host;
- (id) initWithAddress:(NSString*) hostAddressPortString httpsPort:(unsigned short) httpsPort serverCert:(NSData*) serverCert;
// The UUID of the host this manager was built for
// (initWithHost:), copied at call time; nil for an
// address-only manager. Lets PairManager snapshot the
// expected identity before it starts.
- (NSString*) gpHostUUID;
// Audit-net V3: authenticated server major version of the
// host this manager was built for (0 = never authenticated).
- (NSInteger) gpHostKnownServerMajorVersion;
- (void) setServerCert:(NSData*) serverCert;
- (NSURLRequest*) newPairRequest:(NSData*)salt clientCert:(NSData*)clientCert;
- (NSURLRequest*) newUnpairRequest;
- (NSURLRequest*) newChallengeRequest:(NSData*)challenge;
- (NSURLRequest*) newChallengeRespRequest:(NSData*)challengeResp;
- (NSURLRequest*) newClientSecretRespRequest:(NSString*)clientPairSecret;
- (NSURLRequest*) newPairChallenge;
- (NSURLRequest*) newAppListRequest;
- (NSURLRequest*) newServerInfoRequest:(bool)fastFail;
- (NSURLRequest*) newHttpServerInfoRequest:(bool)fastFail;
- (NSURLRequest*) newHttpServerInfoRequest;
- (NSURLRequest*) newLaunchOrResumeRequest:(NSString*)verb config:(StreamConfiguration*)config;
- (NSURLRequest*) newQuitAppRequest;
// v2.60 group C: Apollo GET /actions/clipboard?type=text
// over paired HTTPS (nil without an HTTPS URL).
- (NSURLRequest*) newClipboardRequest;
- (NSURLRequest*) newAppAssetRequestWithAppId:(NSString*)appId;
- (void) executeRequestSynchronously:(HttpRequest*)request;

@end


