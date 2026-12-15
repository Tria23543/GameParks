//
//  HttpManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/16/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "HttpManager.h"
#import "HttpRequest.h"
#import "CryptoManager.h"
#import "TemporaryApp.h"
#import "ServerInfoResponse.h"
#import "AppAssetResponse.h"

#include <libxml2/libxml/xmlreader.h>
#include <string.h>

#include <Limelight.h>

#define SHORT_TIMEOUT_SEC 2
#define NORMAL_TIMEOUT_SEC 5
#define LONG_TIMEOUT_SEC 60
#define EXTRA_LONG_TIMEOUT_SEC 180

// Review-13 B-M2: per-request streaming delegate. The old
// completion-handler task buffered the WHOLE body before the
// 16 MB cap was checked (a hostile/broken server could exhaust
// memory first), and the semaphore wait was FOREVER — the
// request timeout is an idle timeout, so a trickling server
// reset it indefinitely and wedged the caller. This delegate
// accumulates with a hard cap (cancelling the moment it is
// exceeded, or on an over-cap Content-Length), and the caller
// waits against an overall deadline.
@interface GPHttpTaskDelegate : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableData *data;
@property (nonatomic, strong) NSError *error;
@property (nonatomic) NSInteger httpStatusCode;
@property (nonatomic, copy) NSString *httpStatusMessage;
@property (nonatomic, strong) dispatch_semaphore_t done;
@property (nonatomic, weak) HttpManager *manager;
@property (nonatomic) NSUInteger redirectCount;
@end

@implementation GPHttpTaskDelegate
- (instancetype)init {
    self = [super init];
    if (self) {
        _data = [NSMutableData data];
        _httpStatusCode = -1;
        _done = dispatch_semaphore_create(0);
    }
    return self;
}
// Redirects: same-origin only, capped. Default following
// sent the full request URL — pairing salt/secret, rikey —
// to whatever host a (compromised/misconfigured) server
// redirected to, and could downgrade HTTPS to HTTP or
// leave the pinned-cert origin entirely. A rejected
// redirect is an error, not a 3xx body parsed as success.
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    NSURL *original = task.originalRequest.URL;
    NSURL *target = request.URL;
    NSInteger originalPort = original.port != nil
        ? original.port.integerValue
        : ([original.scheme isEqualToString:@"https"] ? 443 : 80);
    NSInteger targetPort = target.port != nil
        ? target.port.integerValue
        : ([target.scheme isEqualToString:@"https"] ? 443 : 80);
    BOOL sameOrigin = original != nil && target != nil
        && original.host.length > 0 && target.host.length > 0
        && original.scheme.length > 0 && target.scheme.length > 0
        && [original.scheme caseInsensitiveCompare:target.scheme ?: @""]
               == NSOrderedSame
        && [original.host caseInsensitiveCompare:target.host ?: @""]
               == NSOrderedSame
        && originalPort == targetPort
        && target.user.length == 0 && target.password.length == 0;
    self.redirectCount += 1;
    if (!sameOrigin || self.redirectCount > 5) {
        Log(LOG_W, @"Rejecting %@ redirect to %@://%@",
            sameOrigin ? @"excess" : @"cross-origin",
            target.scheme, target.host);
        self.error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorBadServerResponse
                                     userInfo:nil];
        completionHandler(nil);
        return;
    }
    completionHandler(request);
}
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        self.httpStatusCode = [(NSHTTPURLResponse *)response statusCode];
        self.httpStatusMessage = [NSHTTPURLResponse localizedStringForStatusCode:self.httpStatusCode];
    }
    if (response.expectedContentLength > 16 * 1024 * 1024) {
        self.error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorDataLengthExceedsMaximum
                                     userInfo:nil];
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    if (self.data.length + data.length > 16 * 1024 * 1024) {
        self.error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorDataLengthExceedsMaximum
                                     userInfo:nil];
        [dataTask cancel];
        return;
    }
    [self.data appendData:data];
}
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (error != nil && self.error == nil) {
        self.error = error;
    }
    dispatch_semaphore_signal(self.done);
}
- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    HttpManager *manager = self.manager;
    if (manager != nil) {
        [manager URLSession:session didReceiveChallenge:challenge
          completionHandler:completionHandler];
    } else {
        completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
    }
}
@end

@implementation HttpManager {
    NSString* _urlSafeHostName;
    NSString* _baseHTTPURL;
    NSString* _uniqueId;
    NSString* _deviceName;
    NSData* _serverCert;
    
    TemporaryHost *_host; // May be nil
    NSString* _baseHTTPSURL;
}

+ (NSData*) fixXmlVersion:(NSData*) xmlData {
    NSString* dataString = [[NSString alloc] initWithData:xmlData encoding:NSUTF8StringEncoding];
    if (dataString == nil) {
        return xmlData;
    }
    // Review-16 L5: rewrite the encoding only inside the
    // XML declaration. The old whole-body replace corrupted
    // any payload text containing "UTF-16" (an app named
    // "UTF-16 Tools" came back as "UTF-8 Tools"). Sunshine
    // declares UTF-16 while sending UTF-8 bytes; only the
    // declaration lies. Residual: a body that is not valid
    // UTF-8 at all bypasses this fix and reaches the XML
    // parser as-is, which then honours its declared
    // encoding — correct for a genuinely UTF-16 body.
    NSUInteger length = [dataString length];
    NSUInteger start = 0;
    if (length > 0 && [dataString characterAtIndex:0] == 0xFEFF) {
        start = 1; // BOM
    }
    while (start < length) {
        unichar c = [dataString characterAtIndex:start];
        if (c != ' ' && c != '\t' && c != '\r' && c != '\n') {
            break;
        }
        start++;
    }
    if (length - start < 6
        || ![[dataString substringWithRange:NSMakeRange(start, 5)]
                isEqualToString:@"<?xml"]
        || ([dataString characterAtIndex:start + 5] != ' '
            && [dataString characterAtIndex:start + 5] != '\t'
            // Review-17 B1: newline/CR after <?xml is legal
            // whitespace in a declaration (<?xml\nversion=...);
            // rejecting it skipped the encoding fix entirely.
            && [dataString characterAtIndex:start + 5] != '\r'
            && [dataString characterAtIndex:start + 5] != '\n'
            && [dataString characterAtIndex:start + 5] != '?')) {
        return xmlData; // no declaration, nothing to fix
    }
    NSRange declarationEnd = [dataString rangeOfString:@"?>"
                                                options:0
                                                  range:NSMakeRange(start, MIN(length - start, 512))];
    if (declarationEnd.location == NSNotFound) {
        return xmlData;
    }
    NSRange declaration = NSMakeRange(start,
        declarationEnd.location + declarationEnd.length - start);
    NSString* declarationString = [dataString substringWithRange:declaration];
    NSRange encoding = [declarationString rangeOfString:@"encoding"
                                                 options:NSCaseInsensitiveSearch];
    if (encoding.location == NSNotFound) {
        return xmlData;
    }
    NSRange valueSearch = NSMakeRange(encoding.location + encoding.length,
        [declarationString length] - encoding.location - encoding.length);
    NSRange utf16 = [declarationString rangeOfString:@"UTF-16"
                                              options:NSCaseInsensitiveSearch
                                                range:valueSearch];
    if (utf16.location == NSNotFound) {
        return xmlData;
    }
    // Only the encoding attribute's value: between the
    // attribute name and the value there may be only
    // whitespace, '=' and a quote.
    NSString* between = [declarationString substringWithRange:
        NSMakeRange(valueSearch.location, utf16.location - valueSearch.location)];
    NSCharacterSet* allowed = [NSCharacterSet
        characterSetWithCharactersInString:@" \t\r\n='\""];
    if ([between rangeOfCharacterFromSet:[allowed invertedSet]].location
            != NSNotFound) {
        return xmlData;
    }
    // The value must end at the closing quote — "UTF-16LE"
    // is a different encoding, not a prefix to rewrite.
    NSUInteger valueEnd = utf16.location + utf16.length;
    if (valueEnd >= [declarationString length]
        || ([declarationString characterAtIndex:valueEnd] != '"'
            && [declarationString characterAtIndex:valueEnd] != '\'')) {
        return xmlData;
    }
    NSMutableString* fixed = [dataString mutableCopy];
    [fixed replaceCharactersInRange:NSMakeRange(declaration.location + utf16.location,
                                                utf16.length)
                         withString:@"UTF-8"];
    return [fixed dataUsingEncoding:NSUTF8StringEncoding] ?: xmlData;
}

- (void) setServerCert:(NSData*) serverCert {
    _serverCert = serverCert;
}

- (id) initWithHost:(TemporaryHost*) host {
    self = [self initWithAddress:host.activeAddress httpsPort:host.httpsPort serverCert:host.serverCert];
    _host = host;
    return self;
}

- (NSString*) gpHostUUID {
    return [_host.uuid copy];
}

- (id) initWithAddress:(NSString*) hostAddressPortString httpsPort:(unsigned short)httpsPort serverCert:(NSData*) serverCert {
    self = [super init];
    // Use the same UID for all Moonlight clients to allow them
    // quit games started on another Moonlight client.
    _uniqueId = @"0123456789ABCDEF";
    _deviceName = deviceName;
    _serverCert = serverCert;
    
    hostAddressPortString =
        [Utils gpAddressPortStringByStrippingNonLinkLocalZone:hostAddressPortString];
    NSString* address = [Utils addressPortStringToAddress:hostAddressPortString];
    unsigned short port = [Utils addressPortStringToPort:hostAddressPortString];

    // Review-12 B-L7: an unparseable address leaves the base
    // URLs nil, so every request is the handled nil-request
    // "Host is unreachable" — never "http://(null):47989".
    if (address.length == 0) {
        _urlSafeHostName = nil;
        _baseHTTPURL = nil;
        _baseHTTPSURL = nil;
        return self;
    }
    // If this is an IPv6 literal, we must properly enclose it in
    // brackets; a zone id's % must be percent-encoded in a URL.
    if ([address containsString:@":"]) {
        NSString *encoded = [address stringByReplacingOccurrencesOfString:@"%" withString:@"%25"];
        _urlSafeHostName = [NSString stringWithFormat:@"[%@]", encoded];
    } else {
        _urlSafeHostName = address;
    }
    
    _baseHTTPURL = [NSString stringWithFormat:@"http://%@:%u", _urlSafeHostName, port];
    
    if (httpsPort) {
        _baseHTTPSURL = [NSString stringWithFormat:@"https://%@:%u", _urlSafeHostName, httpsPort];
    }
    
    return self;
}

- (BOOL) ensureHttpsUrlPopulated:(bool)fastFail {
    if (_urlSafeHostName == nil) {
        return NO; // Review-12 B-L7
    }
    if (!_baseHTTPSURL) {
        // Use the caller's provided port if one was specified
        if (_host && _host.httpsPort != 0) {
            _baseHTTPSURL = [NSString stringWithFormat:@"https://%@:%u", _urlSafeHostName, _host.httpsPort];
        }
        else {
            // Query the host to retrieve the HTTPS port
            ServerInfoResponse* serverInfoResponse = [[ServerInfoResponse alloc] init];
            // Review-16 L7: pass the caller's fastFail
            // through — discovery's fast poll waited the
            // normal 5 s timeout for this port lookup.
            [self executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResponse withUrlRequest:[self newHttpServerInfoRequest:fastFail]]];
            TemporaryHost* dummyHost = [[TemporaryHost alloc] init];
            if (![serverInfoResponse isStatusOk]) {
                return NO;
            }
            // Review-26: when the caller named a known host,
            // the port must come from THAT host. A different
            // PC now answering at the address used to write
            // its HTTPS port onto the known host (and build
            // every later HTTPS URL on it). Address-only
            // callers (_host nil) have no identity to check.
            if (_host != nil
                && ![serverInfoResponse gpIsForHostUUID:_host.uuid]) {
                Log(LOG_W, @"HTTPS port lookup answered by a different host; ignoring");
                return NO;
            }
            [serverInfoResponse populateHost:dummyHost];
            
            // Pass the port back if the caller provided storage for it
            if (_host) {
                _host.httpsPort = dummyHost.httpsPort;
            }
            
            _baseHTTPSURL = [NSString stringWithFormat:@"https://%@:%u", _urlSafeHostName, dummyHost.httpsPort];
        }
    }
    
    return YES;
}

- (void) executeRequestSynchronously:(HttpRequest*)request {
    // This is a special case to handle failure of HTTPS port fetching
    if (!request.request) {
        if (request.response) {
            request.response.statusCode = EHOSTDOWN;
            request.response.statusMessage = @"Host is unreachable";
        }
        
        return;
    }

    NSData* requestResp = nil;
    NSError* respError = nil;
    NSInteger httpStatusCode = -1;
    NSString* httpStatusMessage = nil;
    
    // Review-12 B-L9: log only scheme/host/path — the full URL
    // carries salt, pairing secret and rikey.
    Log(LOG_D, @"Making Request: %@://%@%@",
        request.request.URL.scheme, request.request.URL.host, request.request.URL.path);
    GPHttpTaskDelegate *taskDelegate = [[GPHttpTaskDelegate alloc] init];
    taskDelegate.manager = self;
    NSURLSession* urlSession = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration] delegate:taskDelegate delegateQueue:nil];
    NSURLSessionDataTask *task = [urlSession dataTaskWithRequest:request.request];
    [task resume];

    // Review-13 B-M2: overall deadline — the request timeout
    // plus a small grace for connect/TLS, never forever.
    NSTimeInterval deadline = request.request.timeoutInterval + 5;
    if (deadline < 10) {
        deadline = 10;
    }
    long waitResult = dispatch_semaphore_wait(taskDelegate.done,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(deadline * NSEC_PER_SEC)));
    if (waitResult != 0) {
        Log(LOG_W, @"Request exceeded overall deadline of %.0fs", deadline);
        [task cancel];
        respError = [NSError errorWithDomain:NSURLErrorDomain
                                        code:NSURLErrorTimedOut
                                    userInfo:nil];
    } else if (taskDelegate.error != nil) {
        respError = taskDelegate.error;
        Log(LOG_D, @"Connection error: %@", respError);
    } else {
        httpStatusCode = taskDelegate.httpStatusCode;
        httpStatusMessage = taskDelegate.httpStatusMessage;
        NSData *data = taskDelegate.data;
        if ([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] != nil) {
            requestResp = [HttpManager fixXmlVersion:data];
        } else {
            requestResp = data;
        }
    }
    [urlSession invalidateAndCancel];

    if (!respError && request.response) {
        [request.response populateWithData:requestResp];

        // GP v2.5 (A-02): AppAssetResponse's body is binary, so its
        // status can only come from the HTTP response itself. Populate
        // it here so the retriever can refuse non-200 bodies instead of
        // caching an error page as box art.
        if ([request.response isKindOfClass:[AppAssetResponse class]] && httpStatusCode != -1) {
            request.response.statusCode = httpStatusCode;
            request.response.statusMessage = httpStatusMessage;
        }
        else if (httpStatusCode >= 400) {
            // Review-12 B-L11: an HTTP error is an error even
            // when the body is XML claiming status 200.
            request.response.statusCode = httpStatusCode;
            request.response.statusMessage = httpStatusMessage;
        }
        
        // If the fallback error code was detected, issue the fallback request
        if (request.response.statusCode == request.fallbackError && request.fallbackRequest != NULL) {
            Log(LOG_D, @"Request failed with fallback error code: %d", request.fallbackError);
            request.request = request.fallbackRequest;
            request.fallbackError = 0;
            request.fallbackRequest = NULL;
            [self executeRequestSynchronously:request];
        }
    }
    else if (respError && [respError code] == NSURLErrorServerCertificateUntrusted) {
        // Review-13 B-L6: no assert (an empty/missing pinned
        // cert is exactly how this happens), and the response
        // gets a real status — it used to stay 0 with no
        // message, so screens showed a blank failure.
        if (request.fallbackRequest) {
            // This will fall back to HTTP on serverinfo queries to allow us to pair again
            // and get the server cert updated.
            Log(LOG_D, @"Attempting fallback request after certificate trust failure");
            request.request = request.fallbackRequest;
            request.fallbackError = 0;
            request.fallbackRequest = NULL;
            [self executeRequestSynchronously:request];
        } else if (request.response) {
            request.response.statusCode = [respError code];
            request.response.statusMessage =
                @"The PC's certificate doesn't match the one saved when you paired. If you reinstalled Sunshine, remove this PC and pair again.";
        }
    }
    else if (respError && request.response) {
        request.response.statusCode = [respError code];
        request.response.statusMessage = [respError localizedDescription];
    }
}

// Review-12 B-L7: percent-encode a query value. Device name /
// app ID / pairing secret were interpolated raw, so a value
// containing &, =, # or a space broke (or injected) parameters.
- (NSString*) gpEncodedQueryValue:(NSString*)value {
    if (value == nil) {
        return @"";
    }
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

- (NSURLRequest*) createRequestFromString:(NSString*) urlString timeout:(int)timeout {
    if (urlString == nil || [urlString containsString:@"(null)"]) {
        return nil; // Review-12 B-L7: no base URL, no request
    }
    NSURL* url = [[NSURL alloc] initWithString:urlString];
    // Review-7: a user-typed address with a space (or a host field
    // the server filled with one) makes the URL nil, and
    // requestWithURL:nil raises. Return nil instead —
    // executeRequestSynchronously: already turns a nil request
    // into a "Host is unreachable" response.
    if (url == nil) {
        Log(LOG_W, @"Invalid request URL"); // Review-12 B-L9: may carry secrets
        return nil;
    }
    NSMutableURLRequest* request = [NSMutableURLRequest requestWithURL:url];
    [request setTimeoutInterval:timeout];
    return request;
}

- (NSURLRequest*) newPairRequest:(NSData*)salt clientCert:(NSData*)clientCert {
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&phrase=getservercert&salt=%@&clientcert=%@",
                           _baseHTTPURL, _uniqueId, [self gpEncodedQueryValue:_deviceName], [self bytesToHex:salt], [self bytesToHex:clientCert]];
    // This call blocks while waiting for the user to input the PIN on the PC
    return [self createRequestFromString:urlString timeout:EXTRA_LONG_TIMEOUT_SEC];
}

- (NSURLRequest*) newUnpairRequest {
    NSString* urlString = [NSString stringWithFormat:@"%@/unpair?uniqueid=%@", _baseHTTPURL, _uniqueId];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest*) newChallengeRequest:(NSData*)challenge {
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&clientchallenge=%@",
                           _baseHTTPURL, _uniqueId, [self gpEncodedQueryValue:_deviceName], [self bytesToHex:challenge]];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest*) newChallengeRespRequest:(NSData*)challengeResp {
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&serverchallengeresp=%@",
                           _baseHTTPURL, _uniqueId, [self gpEncodedQueryValue:_deviceName], [self bytesToHex:challengeResp]];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest*) newClientSecretRespRequest:(NSString*)clientPairSecret {
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&clientpairingsecret=%@", _baseHTTPURL, _uniqueId, [self gpEncodedQueryValue:_deviceName], [self gpEncodedQueryValue:clientPairSecret]];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest*) newPairChallenge {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/pair?uniqueid=%@&devicename=%@&updateState=1&phrase=pairchallenge", _baseHTTPSURL, _uniqueId, [self gpEncodedQueryValue:_deviceName]];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest *)newAppListRequest {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/applist?uniqueid=%@", _baseHTTPSURL, _uniqueId];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest *)newServerInfoRequest:(bool)fastFail {
    if (_serverCert.length == 0) { // Review-13 B-M1/L6
        // Use HTTP if the cert is not pinned yet
        return [self newHttpServerInfoRequest:fastFail];
    }
    
    if (![self ensureHttpsUrlPopulated:fastFail]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/serverinfo?uniqueid=%@", _baseHTTPSURL, _uniqueId];
    return [self createRequestFromString:urlString timeout:(fastFail ? SHORT_TIMEOUT_SEC : NORMAL_TIMEOUT_SEC)];
}

- (NSURLRequest *)newHttpServerInfoRequest:(bool)fastFail {
    NSString* urlString = [NSString stringWithFormat:@"%@/serverinfo", _baseHTTPURL];
    return [self createRequestFromString:urlString timeout:(fastFail ? SHORT_TIMEOUT_SEC : NORMAL_TIMEOUT_SEC)];
}

- (NSURLRequest *)newHttpServerInfoRequest {
    return [self newHttpServerInfoRequest:false];
}

- (NSURLRequest*) newLaunchOrResumeRequest:(NSString*)verb config:(StreamConfiguration*)config {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    // Using an FPS value over 60 causes SOPS to default to 720p60,
    // so force it to 0 to ensure the correct resolution is set. We
    // used to use 60 here but that locked the frame rate to 60 FPS
    // on GFE 3.20.3. We do not do this hack for Sunshine (which is
    // indicated by a negative version in the last field.
    int fps = (config.frameRate > 60 && ![config.appVersion containsString:@".-"]) ? 0 : config.frameRate;
    
    NSString* urlString = [NSString stringWithFormat:@"%@/%@?uniqueid=%@&appid=%@&mode=%dx%dx%d&additionalStates=1&sops=%d&rikey=%@&rikeyid=%d%@&localAudioPlayMode=%d&surroundAudioInfo=%d&remoteControllersBitmap=%d&gcmap=%d&gcpersist=%d%s",
                           _baseHTTPSURL, verb, _uniqueId,
                           [self gpEncodedQueryValue:config.appID],
                           config.width, config.height, fps,
                           config.optimizeGameSettings ? 1 : 0,
                           [Utils bytesToHex:config.riKey], config.riKeyId,
                           (config.supportedVideoFormats & VIDEO_FORMAT_MASK_10BIT) ? @"&hdrMode=1&clientHdrCapVersion=0&clientHdrCapSupportedFlagsInUint32=0&clientHdrCapMetaDataId=NV_STATIC_METADATA_TYPE_1&clientHdrCapDisplayData=0x0x0x0x0x0x0x0x0x0x0": @"",
                           config.playAudioOnPC ? 1 : 0,
                           SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION(config.audioConfiguration),
                           config.gamepadMask, config.gamepadMask,
                           !config.multiController ? 1 : 0,
                           LiGetLaunchUrlQueryParameters()];
    // Review-12 B-L9: urlString contains the rikey — do not log it.
    Log(LOG_I, @"Requesting launch/resume");
    // This blocks while the app is launching
    return [self createRequestFromString:urlString timeout:LONG_TIMEOUT_SEC];
}

- (NSURLRequest*) newQuitAppRequest {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/cancel?uniqueid=%@", _baseHTTPSURL, _uniqueId];
    return [self createRequestFromString:urlString timeout:LONG_TIMEOUT_SEC];
}

- (NSURLRequest*) newAppAssetRequestWithAppId:(NSString *)appId {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/appasset?uniqueid=%@&appid=%@&AssetType=2&AssetIdx=0", _baseHTTPSURL, _uniqueId, [self gpEncodedQueryValue:appId]];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSString*) bytesToHex:(NSData*)data {
    const unsigned char* bytes = [data bytes];
    NSMutableString *hex = [[NSMutableString alloc] init];
    for (int i = 0; i < [data length]; i++) {
        [hex appendFormat:@"%02X" , bytes[i]];
    }
    return hex;
}

// Returns an array containing the certificate
- (NSArray*)getCertificate:(SecIdentityRef) identity {
    SecCertificateRef certificate = nil;
    
    SecIdentityCopyCertificate(identity, &certificate);
    
    return [[NSArray alloc] initWithObjects:(__bridge_transfer id)certificate, nil];
}

// Returns the identity
- (SecIdentityRef)getClientCertificate {
    SecIdentityRef identityApp = nil;
    CFDataRef p12Data = (__bridge CFDataRef)[CryptoManager readP12FromFile];

    CFStringRef password = CFSTR("limelight");
    const void *keys[] = { kSecImportExportPassphrase };
    const void *values[] = { password };
    CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 1, NULL, NULL);
    CFArrayRef items = nil;
    OSStatus securityError = SecPKCS12Import(p12Data, options, &items);

    // Review-8: a corrupt/empty p12 can import "successfully"
    // with zero items — index 0 would raise. No identity is a
    // clean failure the challenge handler can decline.
    if (securityError == errSecSuccess && items != nil && CFArrayGetCount(items) > 0) {
        CFDictionaryRef identityDict = CFArrayGetValueAtIndex(items, 0);
        CFTypeRef identityValue = identityDict != nil
            ? CFDictionaryGetValue(identityDict, kSecImportItemIdentity) : nil;
        if (identityValue != nil) {
            identityApp = (SecIdentityRef)CFRetain(identityValue);
        }
        CFRelease(items);
    } else {
        Log(LOG_E, @"Error opening Certificate.");
        if (items != nil) {
            CFRelease(items);
        }
    }
    
    CFRelease(options);
    CFRelease(password);
    
    return identityApp;
}

- (void)URLSession:(NSURLSession *)session didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(nonnull void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential * __nullable))completionHandler {
    // Allow untrusted server certificates
    if([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust])
    {
        if (SecTrustGetCertificateCount(challenge.protectionSpace.serverTrust) != 1) {
            Log(LOG_E, @"Server certificate count mismatch");
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
            return;
        }
        
        SecCertificateRef actualCert = SecTrustGetCertificateAtIndex(challenge.protectionSpace.serverTrust, 0);
        if (actualCert == nil) {
            Log(LOG_E, @"Server certificate parsing error");
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
            return;
        }
        
        CFDataRef actualCertData = SecCertificateCopyData(actualCert);
        if (actualCertData == nil) {
            Log(LOG_E, @"Server certificate data parsing error");
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
            return;
        }
        
        // Review-8: CFEqual with a NULL pinned cert crashes; no
        // pinned cert is simply a mismatch.
        if (_serverCert.length == 0
            || !CFEqual(actualCertData, (__bridge CFDataRef)_serverCert)) {
            Log(LOG_E, @"Server certificate mismatch");
            CFRelease(actualCertData);
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
            return;
        }
        
        CFRelease(actualCertData);
        
        // Allow TLS handshake to proceed
        completionHandler(NSURLSessionAuthChallengeUseCredential,
                          [NSURLCredential credentialForTrust: challenge.protectionSpace.serverTrust]);
    }
    // Respond to client certificate challenge with our certificate
    else if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodClientCertificate])
    {
        SecIdentityRef identity = [self getClientCertificate];
        // Review-8: no identity (corrupt/missing p12) — decline
        // cleanly instead of CFRelease(NULL) / a nil-identity
        // credential.
        if (identity == nil) {
            completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
            return;
        }
        NSArray* certArray = [self getCertificate:identity];
        NSURLCredential* newCredential = [NSURLCredential credentialWithIdentity:identity certificates:certArray persistence:NSURLCredentialPersistencePermanent];
        CFRelease(identity);
        completionHandler(NSURLSessionAuthChallengeUseCredential, newCredential);
    }
    else
    {
        completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, NULL);
    }
}

@end
