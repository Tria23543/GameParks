//
//  PairManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/19/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "PairManager.h"
#import "CryptoManager.h"
#import "Utils.h"
#import "HttpResponse.h"
#import "HttpRequest.h"
#import "ServerInfoResponse.h"

#include <dispatch/dispatch.h>

@implementation PairManager {
    HttpManager* _httpManager;
    NSData* _clientCert;
    NSString* _expectedHostUUID;
    id<PairCallback> _callback;
    // Review-12 B-L8: the background task id, ended exactly
    // once — by finishPairing, by a cancelled stage, or by the
    // expiration handler itself (which previously only logged,
    // so iOS killed the app for not ending it).
    UIBackgroundTaskIdentifier _bgTaskId;
}

- (void) gpEndBackgroundTask {
    UIBackgroundTaskIdentifier bgId;
    @synchronized (self) {
        bgId = _bgTaskId;
        _bgTaskId = UIBackgroundTaskInvalid;
    }
    if (bgId != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:bgId];
    }
}

- (id) initWithManager:(HttpManager*)httpManager clientCert:(NSData*)clientCert callback:(id<PairCallback>)callback {
    // Snapshot the selected host's UUID now, before the
    // operation runs: the live host object can be
    // repopulated (or its UUID rewritten) while pairing
    // waits, and the check in main must be against the
    // identity the user selected, not whatever answered
    // most recently.
    return [self initWithManager:httpManager
                      clientCert:clientCert
                expectedHostUUID:[httpManager gpHostUUID]
                        callback:callback];
}

- (id) initWithManager:(HttpManager*)httpManager clientCert:(NSData*)clientCert expectedHostUUID:(NSString*)expectedHostUUID callback:(id<PairCallback>)callback {
    self = [super init];
    _httpManager = httpManager;
    _clientCert = clientCert;
    _expectedHostUUID = [expectedHostUUID copy];
    _callback = callback;
    _bgTaskId = UIBackgroundTaskInvalid;
    return self;
}

// Cancellation gate checked IMMEDIATELY before every
// request send, not only after the previous stage returns:
// a cancel landing during the crypto/parse work between
// stages used to let the next stage — including the final
// pairchallenge that completes pairing server-side — go out
// anyway. Ends the background task (idempotent; invalid
// before initiatePairWithPin: starts one).
- (BOOL) gpCancelledBeforeSend {
    if (![self isCancelled]) {
        return NO;
    }
    [self gpEndBackgroundTask];
    return YES;
}

- (void) main {
    // Review-9 B-M1: a cancelled pairing must not run at all —
    // its failure path used to send /unpair unconditionally,
    // which could unpair a LATER successful pairing.
    if ([self isCancelled]) {
        return;
    }
    // We have to call startPairing before calling any other _callback functions
    NSString* PIN = [self generatePIN];
    [_callback startPairing:PIN];

    // Tag the serverinfo answer by how it was obtained.
    // With a pinned cert, newServerInfoRequest: is HTTPS
    // and a status-OK answer is authenticated; with no
    // cert it IS the plain-HTTP request. The two are sent
    // as separate explicit requests (no HttpManager
    // fallback) so an unauthenticated HTTP answer can
    // never be mistaken for a pinned-HTTPS one: HTTP may
    // only signal "pair (again)", it must not produce an
    // alreadyPaired verdict for a known host.
    NSURLRequest* primaryRequest = [_httpManager newServerInfoRequest:false];
    BOOL authenticated = [primaryRequest.URL.scheme isEqualToString:@"https"];
    ServerInfoResponse* serverInfoResp = [[ServerInfoResponse alloc] init];
    if ([self gpCancelledBeforeSend]) {
        return;
    }
    [_httpManager executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp withUrlRequest:primaryRequest]];
    if ([self isCancelled]) {
        return; // Review-9 B-M1: superseded while in flight
    }
    if (authenticated && ![serverInfoResp isStatusOk]
        && (serverInfoResp.statusCode == 401
            || serverInfoResp.statusCode == NSURLErrorServerCertificateUntrusted)) {
        // Pinned HTTPS refused us (server unpaired this
        // client, or its cert changed): one explicit HTTP
        // probe, tagged unauthenticated. It can only lead
        // to a fresh PIN pairing below — never to
        // alreadyPaired, and nothing from it is populated
        // or persisted onto the known host here.
        authenticated = NO;
        serverInfoResp = [[ServerInfoResponse alloc] init];
        if ([self gpCancelledBeforeSend]) {
            return;
        }
        [_httpManager executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp withUrlRequest:[_httpManager newHttpServerInfoRequest]]];
        if ([self isCancelled]) {
            return;
        }
    }
    if ([serverInfoResp isStatusOk]) {
        // Identity before everything: PairStatus, the
        // already-paired verdict and the PIN stages below
        // all belong to whoever answered at this address.
        // A different PC there now (DHCP/cloud IP reuse)
        // must not be paired as the selected host — its
        // cert would be pinned onto the selected host's
        // record — nor reported already paired for it. An
        // unidentified reply proves nothing either.
        if (![serverInfoResp gpIsForHostUUID:_expectedHostUUID]) {
            Log(LOG_W, @"Pairing aborted: serverinfo answered by a different host than expected");
            [_callback pairFailed:@"A different PC answered at this address, so pairing was stopped to protect the PC you selected. Check the address, then try again."];
            return;
        }
        BOOL serverClaimsPaired =
            [[serverInfoResp getStringTag:@"PairStatus"] isEqual:@"1"];
        if (serverClaimsPaired && authenticated) {
            // Only a pinned-HTTPS answer can prove the
            // existing pairing is still usable.
            [_callback alreadyPaired];
        } else {
            // Not paired, or "paired" claimed over
            // unauthenticated HTTP — the already-paired-
            // but-no-usable-cert case (cert lost/reinstalled
            // server, or an impersonator reporting the known
            // UUID). Reporting alreadyPaired there looped:
            // the caller fetched the app list over pinned
            // HTTPS, failed, and offered pairing again
            // forever. Fall through to a fresh PIN pairing;
            // the /unpair below first clears the server's
            // stale pairing so the pair stages are accepted.
            NSString* appversion = [serverInfoResp getStringTag:@"appversion"];
            // Review-7: an empty <appversion/> element parses as
            // @"" (not nil) and substringToIndex:1 below raised.
            if (appversion.length == 0) {
                [_callback pairFailed:@"Your PC sent an unexpected reply. Make sure Sunshine is running and up to date on the PC, then try pairing again."];
                return;
            }            
            // Review-12 B-L8: parse the whole major number —
            // substringToIndex:1 read version "10.x" as 1 and
            // picked the wrong hash for pairing.
            // Review-13 B-L14: major must be digits then '.'
            // or end, in range — "7junk" parsed as 7 and a
            // huge value truncated in the (int) cast.
            NSScanner *versionScanner = [NSScanner scannerWithString:appversion];
            NSInteger majorVersion = 0;
            BOOL versionOk = [versionScanner scanInteger:&majorVersion]
                && majorVersion >= 0 && majorVersion <= 999
                && ([versionScanner isAtEnd]
                    || [[appversion substringFromIndex:[versionScanner scanLocation]]
                        hasPrefix:@"."]);
            if (!versionOk) {
                [_callback pairFailed:@"Your PC sent an unexpected reply. Make sure Sunshine is running and up to date on the PC, then try pairing again."];
                return;
            }
            // Audit-net V3: the version claim is
            // unauthenticated and selects SHA-1 vs SHA-256
            // pairing. A host previously authenticated as
            // gen-7+ must never be downgraded to SHA-1 by
            // whoever answered this time.
            NSInteger knownMajor = [_httpManager gpHostKnownServerMajorVersion];
            if (knownMajor >= 7 && majorVersion < 7) {
                Log(LOG_W, @"Pairing refused: server version downgrade claim");
                [_callback pairFailed:@"This PC previously paired as a modern Sunshine server, but now claims to be an old version. Pairing was stopped to protect your saved pairing. Check Sunshine on the PC, then try again."];
                return;
            }
            if (serverClaimsPaired && !authenticated) {
                // Clear the stale server-side pairing, then
                // pair fresh with the PIN. Version was
                // validated above first, so a malformed reply
                // never triggers an /unpair. A failed /unpair
                // is not fatal here: the pair stages below
                // surface the real error if the server still
                // refuses.
                Log(LOG_I, @"Server claims paired without a usable pinned cert; unpairing before fresh PIN pairing");
                if ([self gpCancelledBeforeSend]) {
                    return;
                }
                [_httpManager executeRequestSynchronously:[HttpRequest requestWithUrlRequest:[_httpManager newUnpairRequest]]];
                if ([self isCancelled]) {
                    return;
                }
            }
            [self initiatePairWithPin:PIN forServerMajorVersion:(int)majorVersion withState:[serverInfoResp getStringTag:@"state"]];
        }
    }
    else {
        [_callback pairFailed:serverInfoResp.statusMessage];
    }
}

- (void) finishPairing:(UIBackgroundTaskIdentifier)bgId
           forResponse:(HttpResponse*)resp
     withFallbackError:(NSString*)errorMsg {
    // Review-9 B-M1: never /unpair from a cancelled attempt —
    // by the time it lands, a newer pairing may have succeeded
    // and this would tear that pairing down. No failure
    // callback either: cancellation already reset the UI.
    // Checked immediately before the send.
    if ([self gpCancelledBeforeSend]) {
        return;
    }
    [_httpManager executeRequestSynchronously:[HttpRequest requestWithUrlRequest:[_httpManager newUnpairRequest]]];
    
    [self gpEndBackgroundTask];
    
    if (![resp isStatusOk]) {
        // Use the response error if the request failed
        errorMsg = resp.statusMessage;
    }
    
    [_callback pairFailed:errorMsg];
}

- (void) finishPairing:(UIBackgroundTaskIdentifier)bgId withSuccess:(NSData*)derCertBytes {
    if ([self isCancelled]) { // Review-9 B-M1: see above
        [self gpEndBackgroundTask];
        return;
    }
    [self gpEndBackgroundTask];
    
    [_callback pairSuccessful:derCertBytes];
}

// All codepaths must call finishPairing exactly once before returning!
- (void) initiatePairWithPin:(NSString*)PIN forServerMajorVersion:(int)serverMajorVersion withState:(NSString*)state {
    Log(LOG_I, @"Pairing with generation %d server in state %@", serverMajorVersion, state);
    
    // Start a background task to help prevent the app from being killed
    // while pairing is in progress.
    __weak PairManager *weakSelf = self;
    UIBackgroundTaskIdentifier bgId = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"Pairing PC" expirationHandler:^{
        Log(LOG_W, @"Background pairing time has expired!");
        // Review-12 B-L8: must end the task here or iOS
        // terminates the app.
        [weakSelf gpEndBackgroundTask];
    }];
    @synchronized (self) {
        _bgTaskId = bgId;
    }
    
    NSData* salt = [Utils randomBytes:16];
    if (salt.length != 16) {
        [self finishPairing:bgId forResponse:[[HttpResponse alloc] init] withFallbackError:@"Pairing didn't finish — try again."];
        return;
    }
    NSData* saltedPIN = [self concatData:salt with:[PIN dataUsingEncoding:NSUTF8StringEncoding]];

    // Review-12 B-L9: never log the PIN or salt.
    
    HttpResponse* pairResp = [[HttpResponse alloc] init];
    if ([self gpCancelledBeforeSend]) {
        return; // cancelled between stages: do not send the next stage
    }
    [_httpManager executeRequestSynchronously:[HttpRequest requestForResponse:pairResp withUrlRequest:[_httpManager newPairRequest:salt clientCert:_clientCert]]];
    if ([self isCancelled]) {
        // Review-9 B-M1: stop between stages; finishPairing:
        // would skip the /unpair, but do not advance a
        // superseded attempt any further either.
        [self gpEndBackgroundTask];
        return;
    }
    if (![self verifyResponseStatus:pairResp]) {
        // GFE does not allow pairing while a server is busy, but Sunshine does. We give it a try and display the busy error if it fails.
        if ([state hasSuffix:@"_SERVER_BUSY"]) {
            [self finishPairing:bgId forResponse:pairResp withFallbackError:@"A game or stream is still running on your PC. Quit it (or restart the PC), then try pairing again."];
        }
        else {
            [self finishPairing:bgId forResponse:pairResp withFallbackError:@"Pairing was declined on the PC. Tap Pair and enter the new PIN in Sunshine."];
        }
        return;
    }
    
    NSString* plainCert = [pairResp getStringTag:@"plaincert"];
    if ([plainCert length] == 0) {
        [self finishPairing:bgId forResponse:pairResp withFallbackError:@"Another pairing attempt is already in progress."];
        return;
    }
    
    // Pin the cert for TLS usage on this host
    NSData* derCertBytes = [CryptoManager pemToDer:[Utils hexToBytes:plainCert]];
    // Review-8: a malformed plaincert yields no DER cert — fail
    // the stage instead of pinning nil (the TLS challenge then
    // compared against NULL) and crashing later on a nil
    // signature concat.
    if (derCertBytes.length == 0
        || ![CryptoManager gpServerCertIsAcceptable:[Utils hexToBytes:plainCert]]
        || [CryptoManager getSignatureFromCert:[Utils hexToBytes:plainCert]] == nil
        || [CryptoManager getSignatureFromCert:_clientCert] == nil) {
        [self finishPairing:bgId forResponse:pairResp withFallbackError:@"The PC's certificate couldn't be verified. If you reinstalled Sunshine, remove this PC in GameParks and pair again."];
        return;
    }
    [_httpManager setServerCert:derCertBytes];
    
    CryptoManager* cryptoMan = [[CryptoManager alloc] init];
    NSData* aesKey;
    
    // Gen 7 servers use SHA256 to get the key
    int hashLength;
    if (serverMajorVersion >= 7) {
        aesKey = [cryptoMan createAESKeyFromSaltSHA256:saltedPIN];
        hashLength = 32;
    }
    else {
        aesKey = [cryptoMan createAESKeyFromSaltSHA1:saltedPIN];
        hashLength = 20;
    }
    
    NSData* randomChallenge = [Utils randomBytes:16];
    if (randomChallenge.length != 16) {
        [self finishPairing:bgId forResponse:pairResp withFallbackError:@"Pairing didn't finish — try again."];
        return;
    }
    NSData* encryptedChallenge = [cryptoMan aesEncrypt:randomChallenge withKey:aesKey];
    
    HttpResponse* challengeResp = [[HttpResponse alloc] init];
    if ([self gpCancelledBeforeSend]) {
        return; // cancelled between stages: do not send the next stage
    }
    [_httpManager executeRequestSynchronously:[HttpRequest requestForResponse:challengeResp withUrlRequest:[_httpManager newChallengeRequest:encryptedChallenge]]];
    if ([self isCancelled]) {
        // Review-9 B-M1: stop between stages; finishPairing:
        // would skip the /unpair, but do not advance a
        // superseded attempt any further either.
        [self gpEndBackgroundTask];
        return;
    }
    if (![self verifyResponseStatus:challengeResp]) {
        [self finishPairing:bgId forResponse:challengeResp withFallbackError:@"Pairing didn't finish — the PC stopped answering. Check Sunshine is running, then try again."];
        return;
    }
    
    NSData* encServerChallengeResp = [Utils hexToBytes:[challengeResp getStringTag:@"challengeresponse"]];
    NSData* decServerChallengeResp = [cryptoMan aesDecrypt:encServerChallengeResp withKey:aesKey];
    // Review-7: a short/malformed challenge response must fail
    // the stage, not raise in subdataWithRange: below.
    if (decServerChallengeResp.length < (NSUInteger)(hashLength + 16)) {
        [self finishPairing:bgId forResponse:challengeResp withFallbackError:@"Pairing didn't finish — the PC stopped answering. Check Sunshine is running, then try again."];
        return;
    }

    NSData* serverResponse = [decServerChallengeResp subdataWithRange:NSMakeRange(0, hashLength)];
    NSData* serverChallenge = [decServerChallengeResp subdataWithRange:NSMakeRange(hashLength, 16)];
    
    NSData* clientSecret = [Utils randomBytes:16];
    if (clientSecret.length != 16) {
        [self finishPairing:bgId forResponse:challengeResp withFallbackError:@"Pairing didn't finish — try again."];
        return;
    }
    NSData* challengeRespHashInput = [self concatData:[self concatData:serverChallenge with:[CryptoManager getSignatureFromCert:_clientCert]] with:clientSecret];
    NSData* challengeRespHash;
    if (serverMajorVersion >= 7) {
        challengeRespHash = [cryptoMan SHA256HashData: challengeRespHashInput];
    }
    else {
        challengeRespHash = [cryptoMan SHA1HashData: challengeRespHashInput];
    }
    
    assert([challengeRespHash length] <= 32);
    NSMutableData* paddedHash = [NSMutableData dataWithData:challengeRespHash];
    [paddedHash setLength:32];
    
    NSData* challengeRespEncrypted = [cryptoMan aesEncrypt:paddedHash withKey:aesKey];
    
    HttpResponse* secretResp = [[HttpResponse alloc] init];
    if ([self gpCancelledBeforeSend]) {
        return; // cancelled between stages: do not send the next stage
    }
    [_httpManager executeRequestSynchronously:[HttpRequest requestForResponse:secretResp withUrlRequest:[_httpManager newChallengeRespRequest:challengeRespEncrypted]]];
    if ([self isCancelled]) {
        // Review-9 B-M1: stop between stages; finishPairing:
        // would skip the /unpair, but do not advance a
        // superseded attempt any further either.
        [self gpEndBackgroundTask];
        return;
    }
    if (![self verifyResponseStatus:secretResp]) {
        [self finishPairing:bgId forResponse:secretResp withFallbackError:@"Pairing didn't finish — the PC stopped answering. Check Sunshine is running, then try again."];
        return;
    }
    
    NSData* serverSecretResp = [Utils hexToBytes:[secretResp getStringTag:@"pairingsecret"]];
    // Review-7: same guard as stage #2 — a short pairingsecret
    // must fail the stage, not raise in subdataWithRange:.
    if (serverSecretResp.length < 16) {
        [self finishPairing:bgId forResponse:secretResp withFallbackError:@"Pairing didn't finish — the PC stopped answering. Check Sunshine is running, then try again."];
        return;
    }
    NSData* serverSecret = [serverSecretResp subdataWithRange:NSMakeRange(0, 16)];
    NSData* serverSignature = [serverSecretResp subdataWithRange:NSMakeRange(16, serverSecretResp.length - 16)];
    
    if (![cryptoMan verifySignature:serverSecret withSignature:serverSignature andCert:[Utils hexToBytes:plainCert]]) {
        [self finishPairing:bgId forResponse:secretResp withFallbackError:@"The PC's certificate couldn't be verified. If you reinstalled Sunshine, remove this PC in GameParks and pair again."];
        return;
    }
    
    NSData* serverChallengeRespHashInput = [self concatData:[self concatData:randomChallenge with:[CryptoManager getSignatureFromCert:[Utils hexToBytes:plainCert]]] with:serverSecret];
    NSData* serverChallengeRespHash;
    if (serverMajorVersion >= 7) {
        serverChallengeRespHash = [cryptoMan SHA256HashData: serverChallengeRespHashInput];
    }
    else {
        serverChallengeRespHash = [cryptoMan SHA1HashData: serverChallengeRespHashInput];
    }
    // Audit-net P10: constant-time hash comparison.
    if (![Utils gpConstantTimeEqualData:serverChallengeRespHash toData:serverResponse]) {
        [self finishPairing:bgId forResponse:secretResp withFallbackError:@"The PIN entered on the PC didn't match. Tap Pair and enter the new PIN exactly as shown."];
        return;
    }
    
    // Review-8: signData: returns nil on a corrupt/missing key
    // file; appendData:nil would raise.
    NSData* clientSignature = [cryptoMan signData:clientSecret withKey:[CryptoManager readKeyFromFile]];
    if (clientSignature == nil) {
        [self finishPairing:bgId forResponse:secretResp withFallbackError:@"Pairing didn't finish — the PC stopped answering. Check Sunshine is running, then try again."];
        return;
    }
    NSData* clientPairingSecret = [self concatData:clientSecret with:clientSignature];
    HttpResponse* clientSecretResp = [[HttpResponse alloc] init];
    if ([self gpCancelledBeforeSend]) {
        return; // cancelled between stages: do not send the next stage
    }
    [_httpManager executeRequestSynchronously:[HttpRequest requestForResponse:clientSecretResp withUrlRequest:[_httpManager newClientSecretRespRequest:[Utils bytesToHex:clientPairingSecret]]]];
    if ([self isCancelled]) {
        // Review-9 B-M1: stop between stages; finishPairing:
        // would skip the /unpair, but do not advance a
        // superseded attempt any further either.
        [self gpEndBackgroundTask];
        return;
    }
    if (![self verifyResponseStatus:clientSecretResp]) {
        [self finishPairing:bgId forResponse:clientSecretResp withFallbackError:@"Pairing didn't finish — the PC stopped answering. Check Sunshine is running, then try again."];
        return;
    }
    
    HttpResponse* clientPairChallengeResp = [[HttpResponse alloc] init];
    // The pairchallenge send is what completes pairing
    // server-side — a cancel that landed during the
    // client-secret stage must stop it here, not be
    // noticed only after it has already gone out.
    if ([self gpCancelledBeforeSend]) {
        return; // cancelled between stages: do not send the next stage
    }
    [_httpManager executeRequestSynchronously:[HttpRequest requestForResponse:clientPairChallengeResp withUrlRequest:[_httpManager newPairChallenge]]];
    if ([self isCancelled]) {
        // Review-9 B-M1: stop between stages; finishPairing:
        // would skip the /unpair, but do not advance a
        // superseded attempt any further either.
        [self gpEndBackgroundTask];
        return;
    }
    if (![self verifyResponseStatus:clientPairChallengeResp]) {
        [self finishPairing:bgId forResponse:clientPairChallengeResp withFallbackError:@"Pairing didn't finish — the PC stopped answering. Check Sunshine is running, then try again."];
        return;
    }
    
    [self finishPairing:bgId withSuccess:derCertBytes];
}

// Caller calls finishPairing for us on failure
- (BOOL) verifyResponseStatus:(HttpResponse*)resp {
    if (![resp isStatusOk]) {
        return false;
    } else {
        NSInteger pairedStatus;
        
        if (![resp getIntTag:@"paired" value:&pairedStatus]) {
            return false;
        }
        
        return pairedStatus == 1;
    }
}

- (NSData*) concatData:(NSData*)data with:(NSData*)moreData {
    NSMutableData* concatData = [[NSMutableData alloc] initWithData:data];
    [concatData appendData:moreData];
    return concatData;
}

- (NSString*) generatePIN {
    NSString* PIN = [NSString stringWithFormat:@"%d%d%d%d",
                     arc4random_uniform(10), arc4random_uniform(10),
                     arc4random_uniform(10), arc4random_uniform(10)];
    return PIN;
}

@end
