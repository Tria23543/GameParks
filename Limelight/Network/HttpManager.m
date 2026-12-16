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
// Applist/box-art bodies can be large (16 MB cap) and slow to
// generate/transfer over a WAN link; a 5 s idle timeout killed
// them mid-transfer. Their overall deadline is set per request
// type in GPOverallDeadline below.
#define LARGE_TIMEOUT_SEC 15
#define LONG_TIMEOUT_SEC 60
#define EXTRA_LONG_TIMEOUT_SEC 180

// Overall (wall-clock) deadline per request type. The request
// timeoutInterval is only an idle timeout — a trickling server
// resets it forever — so the caller also waits against this
// bound. It must not be one-size-fits-all: the old
// timeout+5 with a 10 s floor defeated fast-fail discovery
// (2 s polls could wedge for 10 s on a trickling address) and
// cut off large applist/box-art transfers at 10 s.
static NSTimeInterval GPOverallDeadline(NSURLRequest *request) {
    NSTimeInterval idle = request.timeoutInterval;
    if (idle <= 0) {
        idle = 60; // NSURLRequest default
    }
    NSString *path = request.URL.path.lowercaseString ?: @"";
    if ([path hasSuffix:@"/serverinfo"]) {
        // Fast-fail discovery poll vs normal query: small body,
        // deadline just past the idle timeout.
        return idle <= SHORT_TIMEOUT_SEC ? idle + 1.5 : idle + 3;
    }
    if ([path hasSuffix:@"/applist"] || [path hasSuffix:@"/appasset"]) {
        return 45;
    }
    if ([path hasSuffix:@"/pair"] && idle >= 120) {
        // getservercert holds the response while the user types
        // the PIN on the PC; the deadline must stay past the
        // idle timeout or it eats the PIN-entry window.
        return idle + 15;
    }
    if ([path hasSuffix:@"/launch"] || [path hasSuffix:@"/resume"]
        || [path hasSuffix:@"/cancel"]) {
        return idle + 15;
    }
    // Pair steps, unpair, anything else: small request/response.
    return idle + 5;
}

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
// Audit-net P7/V19: per-endpoint body cap (serverinfo/
// pairing/clipboard are small; only applist/box-art may
// be large) instead of 16 MiB for everything.
@property (nonatomic) NSUInteger gpMaxBodyBytes;
// Audit-net P8: YES only when the TLS handler verified
// the leaf against the pin for this request.
@property (nonatomic) BOOL gpPinVerified;
@property (nonatomic, strong) NSError *error;
@property (nonatomic) NSInteger httpStatusCode;
@property (nonatomic, copy) NSString *httpStatusMessage;
@property (nonatomic, strong) dispatch_semaphore_t done;
@property (nonatomic, weak) HttpManager *manager;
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
// Redirects: rejected outright. The Sunshine/GameStream API
// never redirects, so any 3xx is a hostile or broken service
// on the probed LAN address. Even a same-origin redirect let
// it drive state-changing GETs (/launch, /cancel, /unpair,
// /pair?...) to arbitrary paths on the real host with our
// uniqueid — and a cross-origin one sent the full request URL
// (pairing salt/secret, rikey) to another host or downgraded
// HTTPS to HTTP, leaving the pinned-cert origin entirely. A
// rejected redirect is an error, not a 3xx body parsed as
// success: completionHandler(nil) makes the task finish with
// the 3xx response, so the recorded error is what the caller
// checks (didCompleteWithError: preserves it).
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    Log(LOG_W, @"Rejecting redirect to %@://%@%@",
        request.URL.scheme, request.URL.host, request.URL.path);
    self.error = [NSError errorWithDomain:NSURLErrorDomain
                                     code:NSURLErrorBadServerResponse
                                 userInfo:nil];
    completionHandler(nil);
}
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        self.httpStatusCode = [(NSHTTPURLResponse *)response statusCode];
        self.httpStatusMessage = [NSHTTPURLResponse localizedStringForStatusCode:self.httpStatusCode];
    }
    NSUInteger gpCap = self.gpMaxBodyBytes > 0 ? self.gpMaxBodyBytes : 16 * 1024 * 1024;
    if (response.expectedContentLength > (long long)gpCap) {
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
    NSUInteger gpCap = self.gpMaxBodyBytes > 0 ? self.gpMaxBodyBytes : 16 * 1024 * 1024;
    if (self.data.length + data.length > gpCap) {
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
// Audit M9: task-level challenge (shared session +
// per-task delegate); same fail-closed forwarding.
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    HttpManager *manager = self.manager;
    if (manager != nil) {
        [manager URLSession:session didReceiveChallenge:challenge
          completionHandler:completionHandler];
    } else {
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
    }
}
- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    HttpManager *manager = self.manager;
    if (manager != nil) {
        [manager URLSession:session didReceiveChallenge:challenge
          completionHandler:completionHandler];
    } else {
        // No manager means no pinned cert to verify against.
        // Default handling would trust whatever certificate
        // the host presented — fail closed instead.
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
    }
}
@end

@implementation GPClipboardResponse
@synthesize data, statusCode, statusMessage;
- (void) populateWithData:(NSData *)data {
    // Raw clipboard text: no XML parse, no transcoding.
    // HttpManager sets statusCode from the HTTP response.
    self.data = data;
}
@end

// Audit-net P7: global in-flight HTTP body budget.
// Each request reserves its endpoint cap; the total
// reserved across discovery/scanner/box-art/clipboard
// can never exceed 32 MiB, so concurrent hostile/broken
// servers cannot each buffer a maximal body at once.
// Waiters are bounded by their own request deadline.
static NSCondition *GPHttpBudgetCondition(void) {
    static NSCondition *condition;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ condition = [[NSCondition alloc] init]; });
    return condition;
}
static NSUInteger GPHttpBudgetReserved = 0;
static BOOL GPHttpBudgetAcquire(NSUInteger bytes, NSTimeInterval timeout) {
    const NSUInteger budget = 32 * 1024 * 1024;
    if (bytes > budget) return NO;
    NSCondition *condition = GPHttpBudgetCondition();
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [condition lock];
    while (GPHttpBudgetReserved + bytes > budget) {
        if (![condition waitUntilDate:deadline]) {
            [condition unlock];
            return NO;
        }
    }
    GPHttpBudgetReserved += bytes;
    [condition unlock];
    return YES;
}
static void GPHttpBudgetRelease(NSUInteger bytes) {
    NSCondition *condition = GPHttpBudgetCondition();
    [condition lock];
    GPHttpBudgetReserved = bytes >= GPHttpBudgetReserved
        ? 0 : GPHttpBudgetReserved - bytes;
    [condition broadcast];
    [condition unlock];
}
static NSUInteger GPHttpBodyCapForRequest(NSURLRequest *request, id response) {
    NSString *path = request.URL.path.lowercaseString ?: @"";
    if ([path hasSuffix:@"/applist"] || [path hasSuffix:@"/appasset"]) {
        return 16 * 1024 * 1024;
    }
    if ([response isKindOfClass:[GPClipboardResponse class]]) {
        return 256 * 1024; // clipboard cap applies at the wire now
    }
    // serverinfo/pair/unpair/launch/resume/cancel/clipboard
    // metadata: plaincert + XML is a few KiB; 256 KiB is
    // generous and bounds scanner validation memory.
    return 256 * 1024;
}

@implementation HttpManager {
    NSString* _urlSafeHostName;
    NSString* _baseHTTPURL;
    NSString* _uniqueId;
    NSString* _deviceName;
    NSData* _serverCert;
    
    TemporaryHost *_host; // May be nil
    NSString* _baseHTTPSURL;
    // Audit-net P8/V9: delegate of the in-flight request
    // (executeRequestSynchronously: is synchronous, and a
    // manager serves one request at a time per caller).
    __weak GPHttpTaskDelegate *_gpCurrentDelegate;
}

+ (NSData*) fixXmlVersion:(NSData*) xmlData {
    // A genuinely UTF-16 body (BOM, or the NUL pattern of a
    // leading '<' with no BOM — the XML spec's autodetect
    // cases) is transcoded to UTF-8 first: the byte-wise
    // prolog check in HttpResponse.h and the declaration
    // rewrite below both work on UTF-8, and a UTF-16 body
    // used to be rejected outright before the parser — which
    // could have read it — ever saw it. UTF-32 BOMs are not
    // transcoded (FF FE 00 00 is not UTF-16LE).
    NSString* dataString = nil;
    NSData* utf8Data = xmlData;
    const unsigned char* raw = [xmlData bytes];
    NSUInteger rawLength = [xmlData length];
    NSStringEncoding utf16Encoding = 0;
    if (rawLength >= 2 && raw[0] == 0xFF && raw[1] == 0xFE
        && !(rawLength >= 4 && raw[2] == 0x00 && raw[3] == 0x00)) {
        utf16Encoding = NSUTF16LittleEndianStringEncoding;
    } else if (rawLength >= 2 && raw[0] == 0xFE && raw[1] == 0xFF) {
        utf16Encoding = NSUTF16BigEndianStringEncoding;
    } else if (rawLength >= 4 && raw[0] == '<' && raw[1] == 0x00
               && raw[2] != 0x00 && raw[3] == 0x00) {
        utf16Encoding = NSUTF16LittleEndianStringEncoding;
    } else if (rawLength >= 4 && raw[0] == 0x00 && raw[1] == '<'
               && raw[2] == 0x00 && raw[3] != 0x00) {
        utf16Encoding = NSUTF16BigEndianStringEncoding;
    }
    if (utf16Encoding != 0) {
        dataString = [[NSString alloc] initWithData:xmlData
                                           encoding:utf16Encoding];
        // Only transcode XML-looking text; anything else that
        // happens to start with a UTF-16 BOM pattern is left
        // byte-for-byte alone.
        NSString* trimmed = [dataString
            stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![trimmed hasPrefix:@"<"]
            && ![trimmed hasPrefix:@"\uFEFF<"]) {
            return xmlData;
        }
        utf8Data = [dataString dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8Data == nil) {
            return xmlData;
        }
    } else {
        dataString = [[NSString alloc] initWithData:xmlData
                                           encoding:NSUTF8StringEncoding];
        if (dataString == nil) {
            return xmlData;
        }
    }
    // Review-16 L5: rewrite the encoding only inside the
    // XML declaration. The old whole-body replace corrupted
    // any payload text containing "UTF-16" (an app named
    // "UTF-16 Tools" came back as "UTF-8 Tools"). Sunshine
    // declares UTF-16 while sending UTF-8 bytes; only the
    // declaration lies. After the transcode above the bytes
    // really are UTF-8, so a UTF-16 declaration must be
    // rewritten the same way. Early returns below hand back
    // utf8Data (the transcoded body), never the UTF-16
    // original.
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
        return utf8Data; // no declaration, nothing to fix
    }
    NSRange declarationEnd = [dataString rangeOfString:@"?>"
                                                options:0
                                                  range:NSMakeRange(start, MIN(length - start, 512))];
    if (declarationEnd.location == NSNotFound) {
        return utf8Data;
    }
    NSRange declaration = NSMakeRange(start,
        declarationEnd.location + declarationEnd.length - start);
    NSString* declarationString = [dataString substringWithRange:declaration];
    NSRange encoding = [declarationString rangeOfString:@"encoding"
                                                 options:NSCaseInsensitiveSearch];
    if (encoding.location == NSNotFound) {
        return utf8Data;
    }
    NSRange valueSearch = NSMakeRange(encoding.location + encoding.length,
        [declarationString length] - encoding.location - encoding.length);
    NSRange utf16 = [declarationString rangeOfString:@"UTF-16"
                                              options:NSCaseInsensitiveSearch
                                                range:valueSearch];
    if (utf16.location == NSNotFound) {
        return utf8Data;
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
        return utf8Data;
    }
    // The value must be exactly UTF-16, UTF-16LE or UTF-16BE
    // ending at the closing quote — the whole value is
    // rewritten, so a transcoded body never keeps a
    // declaration naming an encoding its bytes no longer use.
    NSUInteger valueEnd = utf16.location + utf16.length;
    if (valueEnd + 2 <= [declarationString length]) {
        NSString* suffix = [declarationString substringWithRange:
            NSMakeRange(valueEnd, 2)];
        if ([suffix caseInsensitiveCompare:@"LE"] == NSOrderedSame
            || [suffix caseInsensitiveCompare:@"BE"] == NSOrderedSame) {
            valueEnd += 2;
        }
    }
    if (valueEnd >= [declarationString length]
        || ([declarationString characterAtIndex:valueEnd] != '"'
            && [declarationString characterAtIndex:valueEnd] != '\'')) {
        return utf8Data;
    }
    NSMutableString* fixed = [dataString mutableCopy];
    [fixed replaceCharactersInRange:NSMakeRange(declaration.location + utf16.location,
                                                valueEnd - utf16.location)
                         withString:@"UTF-8"];
    return [fixed dataUsingEncoding:NSUTF8StringEncoding] ?: utf8Data;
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

- (NSInteger) gpHostKnownServerMajorVersion {
    return _host.gpKnownServerMajorVersion;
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

            // Pass the port back if the caller provided
            // storage for it — but never onto a known
            // paired/pinned host. This lookup is
            // unauthenticated HTTP: an impersonator at the
            // address reporting the known UUID (checked
            // above) used to write its chosen httpsPort
            // onto the known host, where the next save
            // persisted it and every later pinned-HTTPS
            // URL was built on the attacker's port. For a
            // protected host the looked-up port is used
            // in memory only, for the immediate
            // authenticated attempt below; a successful
            // pinned-HTTPS answer populates (and persists)
            // the real port. Certless/unpaired hosts keep
            // the write-back: first pairing has nothing
            // pinned to protect yet.
            BOOL protectedHost = _host != nil
                && (_host.serverCert.length > 0
                    || _serverCert.length > 0
                    || _host.pairState == PairStatePaired);
            if (_host && !protectedHost) {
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
    _gpCurrentDelegate = taskDelegate;
    taskDelegate.gpMaxBodyBytes =
        GPHttpBodyCapForRequest(request.request, request.response);
    // Review-13 B-M2: overall deadline per request type (see
    // GPOverallDeadline) — never forever, and no 10 s floor
    // defeating fast-fail polls or capping large transfers.
    // Enforced twice: as the session's resource timeout, and
    // as the semaphore wait below (which also bounds a task
    // stuck before the resource clock starts).
    NSTimeInterval deadline = GPOverallDeadline(request.request);
    // Audit-net P7: reserve this request's body cap from
    // the global budget (bounded wait; see above). The
    // pairing getservercert wait reserves only 256 KiB.
    if (!GPHttpBudgetAcquire(taskDelegate.gpMaxBodyBytes, deadline)) {
        if (request.response) {
            request.response.statusCode = NSURLErrorTimedOut;
            request.response.statusMessage = @"Host is unreachable";
        }
        return;
    }
    // Audit M9: one shared ephemeral session (connection
    // reuse across polls) with a per-task delegate; the
    // semaphore deadline below still bounds every request
    // and cancels on expiry, redirect rejection, the
    // 16 MB cap and cert pinning are unchanged. Resource
    // timeout is the longest deadline any request type
    // uses (pair PIN window); per-request bounds are the
    // semaphore's job now.
    static NSURLSession *gpSharedSession;
    static dispatch_once_t gpSharedOnce;
    dispatch_once(&gpSharedOnce, ^{
        NSURLSessionConfiguration *config =
            [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForResource = EXTRA_LONG_TIMEOUT_SEC + 15;
        config.HTTPMaximumConnectionsPerHost = 4;
        gpSharedSession = [NSURLSession sessionWithConfiguration:config];
    });
    NSURLSessionDataTask *task = [gpSharedSession dataTaskWithRequest:request.request];
    task.delegate = taskDelegate;
    [task resume];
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
        if ([request.response isKindOfClass:[AppAssetResponse class]]
            || [request.response isKindOfClass:[GPClipboardResponse class]]) {
            requestResp = data; // binary box art / raw clipboard text, never XML-fixed
        } else {
            // Unconditional: fixXmlVersion: itself decides —
            // genuine UTF-16 is transcoded, the lying UTF-16
            // declaration on UTF-8 bytes is rewritten, and a
            // non-XML/non-UTF-8 body passes through unchanged.
            // Gating on "is valid UTF-8" here used to send
            // genuine UTF-16 to the prolog check raw, where it
            // was rejected.
            requestResp = [HttpManager fixXmlVersion:data];
        }
    }
    // Shared session stays alive for reuse (Audit M9);
    // a timed-out task was cancelled above.
    GPHttpBudgetRelease(taskDelegate.gpMaxBodyBytes);

    if (!respError && request.response) {
        // v2.60 group C: Apollo fields are trusted only
        // from cert-pinned HTTPS (see ServerInfoResponse).
        if ([request.response isKindOfClass:[ServerInfoResponse class]]) {
            // Audit-net P8: proof is the TLS handler's pin
            // verification for THIS request, not the scheme.
            ((ServerInfoResponse*)request.response).gpFromPinnedHttps =
                taskDelegate.gpPinVerified;
        }
        [request.response populateWithData:requestResp];

        // GP v2.5 (A-02): AppAssetResponse's body is binary, so its
        // status can only come from the HTTP response itself. Populate
        // it here so the retriever can refuse non-200 bodies instead of
        // caching an error page as box art.
        if (([request.response isKindOfClass:[AppAssetResponse class]]
             || [request.response isKindOfClass:[GPClipboardResponse class]])
            && httpStatusCode != -1) {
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
            // Audit-net P8: pin proof never carries into a
            // fallback answer.
            if ([request.response isKindOfClass:[ServerInfoResponse class]]) {
                ((ServerInfoResponse*)request.response).gpFromPinnedHttps = NO;
            }
            [self executeRequestSynchronously:request];
        }
    }
    else if (respError && ([respError code] == NSURLErrorServerCertificateUntrusted
             // A pin mismatch/empty pin now cancels the auth
             // challenge (never default handling), which the
             // session reports as user-cancelled authentication.
             // It is the same certificate-trust failure: same
             // HTTP fallback for re-pairing, same message.
             || [respError code] == NSURLErrorUserCancelledAuthentication)) {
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
            // Audit-net P8: pin proof never carries into a
            // fallback answer.
            if ([request.response isKindOfClass:[ServerInfoResponse class]]) {
                ((ServerInfoResponse*)request.response).gpFromPinnedHttps = NO;
            }
            [self executeRequestSynchronously:request];
        } else if (request.response) {
            // Normalized: pin failures surface as the
            // certificate error they are, not -1012.
            request.response.statusCode = NSURLErrorServerCertificateUntrusted;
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
    // This call blocks while waiting for the user to input
    // the PIN on the PC. Audit-net V17: aligned with the
    // pairing sheet's 120 s PIN window (was 180 s, so the
    // attempt outlived the displayed PIN).
    return [self createRequestFromString:urlString timeout:120];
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
    // Large body: longer idle timeout, 45 s overall deadline.
    return [self createRequestFromString:urlString timeout:LARGE_TIMEOUT_SEC];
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

- (NSURLRequest*) newClipboardRequest {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }

    NSString* urlString = [NSString stringWithFormat:@"%@/actions/clipboard?uniqueid=%@&type=text", _baseHTTPSURL, _uniqueId];
    return [self createRequestFromString:urlString timeout:NORMAL_TIMEOUT_SEC];
}

- (NSURLRequest*) newAppAssetRequestWithAppId:(NSString *)appId {
    if (![self ensureHttpsUrlPopulated:NO]) {
        return nil;
    }
    
    NSString* urlString = [NSString stringWithFormat:@"%@/appasset?uniqueid=%@&appid=%@&AssetType=2&AssetIdx=0", _baseHTTPSURL, _uniqueId, [self gpEncodedQueryValue:appId]];
    // Box art can be megabytes: longer idle timeout, 45 s overall.
    return [self createRequestFromString:urlString timeout:LARGE_TIMEOUT_SEC];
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

    if (identity == nil
        || SecIdentityCopyCertificate(identity, &certificate) != errSecSuccess
        || certificate == nil) {
        return @[];
    }

    return [[NSArray alloc] initWithObjects:(__bridge_transfer id)certificate, nil];
}

// Returns the identity
- (SecIdentityRef)getClientCertificate {
    SecIdentityRef identityApp = nil;
    CFDataRef p12Data = (__bridge CFDataRef)[CryptoManager readP12FromFile];
    if (p12Data == nil || CFDataGetLength(p12Data) == 0) {
        Log(LOG_E, @"Error opening Certificate.");
        return nil;
    }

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
    // Pinned-certificate verification. The pin is the leaf
    // certificate saved at pairing; it is compared regardless
    // of chain length (a server presenting intermediates must
    // not bypass — or break — the check). EVERY failure
    // cancels the challenge: no leaf, unparseable leaf, empty
    // pin, or mismatch. Default handling here trusted any
    // publicly-valid certificate, so a different service on
    // the probed address (or a MITM with a real cert for a
    // name it controls) passed verification for a paired host.
    if([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust])
    {
        SecTrustRef serverTrust = challenge.protectionSpace.serverTrust;
        SecCertificateRef actualCert = nil;
        if (serverTrust != nil
            && SecTrustGetCertificateCount(serverTrust) > 0) {
            actualCert = SecTrustGetCertificateAtIndex(serverTrust, 0);
        }
        CFDataRef actualCertData = actualCert != nil
            ? SecCertificateCopyData(actualCert) : nil;

        // Review-8: CFEqual with a NULL pinned cert crashes; no
        // pinned cert is simply a mismatch.
        // Audit-net P10: constant-time pin comparison.
        BOOL pinMatches = actualCertData != nil
            && _serverCert.length > 0
            && [Utils gpConstantTimeEqualData:(__bridge NSData*)actualCertData
                                       toData:_serverCert];
        if (actualCertData != nil) {
            CFRelease(actualCertData);
        }
        if (!pinMatches) {
            Log(LOG_E, @"Server certificate pin verification failed");
            completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, NULL);
            return;
        }

        // Leaf matches the pin: allow the TLS handshake.
        _gpCurrentDelegate.gpPinVerified = YES; // P8 proof
        completionHandler(NSURLSessionAuthChallengeUseCredential,
                          [NSURLCredential credentialForTrust: serverTrust]);
    }
    // Respond to client certificate challenge with our certificate
    else if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodClientCertificate])
    {
        // Audit-net V9: present the phone identity only to
        // the intended pinned host:port. (Not gated on
        // gpPinVerified: challenge ordering between server
        // trust and client cert is not guaranteed, and the
        // pin check still gates the connection itself.)
        // Any other server asking learns nothing.
        NSString *expectedHost = _urlSafeHostName;
        if ([expectedHost hasPrefix:@"["] && [expectedHost hasSuffix:@"]"]) {
            expectedHost = [expectedHost substringWithRange:
                NSMakeRange(1, expectedHost.length - 2)];
        }
        expectedHost = [expectedHost stringByReplacingOccurrencesOfString:@"%25"
                                                               withString:@"%"];
        NSURL *httpsURL = [NSURL URLWithString:_baseHTTPSURL ?: @""];
        BOOL expectedPeer = _serverCert.length > 0
            && expectedHost.length > 0
            && [challenge.protectionSpace.host caseInsensitiveCompare:expectedHost] == NSOrderedSame
            && challenge.protectionSpace.port == httpsURL.port.integerValue;
        if (!expectedPeer) {
            Log(LOG_W, @"Refusing client-certificate challenge from unexpected peer");
            completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, NULL);
            return;
        }
        SecIdentityRef identity = [self getClientCertificate];
        // Review-8: no identity (corrupt/missing p12) — decline
        // cleanly instead of CFRelease(NULL) / a nil-identity
        // credential.
        if (identity == nil) {
            completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, NULL);
            return;
        }
        NSArray* certArray = [self getCertificate:identity];
        NSURLCredential* newCredential = [NSURLCredential credentialWithIdentity:identity certificates:certArray persistence:NSURLCredentialPersistenceNone];
        CFRelease(identity);
        completionHandler(NSURLSessionAuthChallengeUseCredential, newCredential);
    }
    else
    {
        // Audit-net V9: never answer unknown auth methods
        // (e.g. HTTP Basic from stored credentials).
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, NULL);
    }
}

@end
