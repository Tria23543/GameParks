//
//  StreamManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamManager.h"
#import "CryptoManager.h"
#import "HttpManager.h"
#import "Utils.h"

#import "StreamView.h"
#import "ServerInfoResponse.h"
#import "HttpResponse.h"
#import "HttpRequest.h"
#import "IdManager.h"

#import <UIKit/UIKit.h>

#include <Limelight.h>

@interface StreamManager ()
- (void) gpQuitAppAfterStoppedLaunch:(HttpManager*)hMan; // Review-11 B-L10
- (void) gpMain;
- (void) gpBeginQuitBackgroundTaskIfNeeded; // Audit H2
- (void) gpEndQuitBackgroundTask; // Audit H2
@end

@implementation StreamManager {
    StreamConfiguration* _config;

    // Review-6: weak — the stream screen owns this manager, so
    // strong references back to it (and its view) leaked the
    // whole stream graph on every stream. The screen is retained
    // by the navigation stack while streaming; after it leaves,
    // the stopped flag below suppresses every callback anyway.
    __weak UIView* _renderView;
    __weak id<ConnectionCallbacks> _callbacks;
    Connection* _connection;
    // Review-5: stopStream can land while the launch HTTP is
    // still in flight, before _connection exists. Without this
    // flag the launch continued and started an invisible stream
    // after the user had already left.
    BOOL _gpStopped;
    // Review-11 B-L10: quit the app if a launch/resume that
    // was in flight at stop time then succeeds.
    BOOL _gpQuitOnLaunchSuccess;
    // Audit H2: background task asserted at End Stream
    // (stopStreamAndQuitApp) while a launch is still in
    // flight, so locking the phone cannot suspend the app
    // before the stopped-launch quit is sent. Ended when
    // that quit completes, when main finishes with no quit
    // still to come, on expiration, or in dealloc.
    UIBackgroundTaskIdentifier _gpQuitBgTask;
    BOOL _gpLaunchSucceeded;
    BOOL _gpMainFinished;
    BOOL _gpStoppedLaunchQuitDone;
}

- (BOOL)gpIsStopped {
    @synchronized (self) {
        return _gpStopped;
    }
}

- (void)gpLaunchFailed:(NSString*)message {
    if (![self gpIsStopped]) {
        [_callbacks launchFailed:message];
    }
}

- (id) initWithConfig:(StreamConfiguration*)config renderView:(UIView*)view connectionCallbacks:(id<ConnectionCallbacks>)callbacks {
    self = [super init];
    _config = config;
    _renderView = view;
    _callbacks = callbacks;
    _config.riKey = [Utils randomBytes:16];
    _config.riKeyId = arc4random();
    _gpQuitBgTask = UIBackgroundTaskInvalid;
    return self;
}

// Audit H2: see _gpQuitBgTask. The decision and the begin
// are atomic against the main-queue connection creation in
// gpMain (same @synchronized(self)): once a connection
// exists the stopped-launch quit will never run, so no
// task is asserted for an ordinary mid-stream End Stream
// (the end-session quit carries its own task). Likewise
// no task once the quit has run, or once main finished
// without a successful launch for it to quit.
- (void) gpBeginQuitBackgroundTaskIfNeeded
{
    @synchronized (self) {
        if (_gpQuitBgTask != UIBackgroundTaskInvalid
            || _connection != nil
            || _gpStoppedLaunchQuitDone
            || (_gpMainFinished && !_gpLaunchSucceeded)) {
            return;
        }
        __weak StreamManager *weakSelf = self;
        _gpQuitBgTask = [[UIApplication sharedApplication]
            beginBackgroundTaskWithName:@"Stopped-launch quit"
                      expirationHandler:^{
                          Log(LOG_W, @"GameParks: stopped-launch quit background time expired");
                          [weakSelf gpEndQuitBackgroundTask];
                      }];
    }
}

- (void) gpEndQuitBackgroundTask
{
    UIBackgroundTaskIdentifier task;
    @synchronized (self) {
        task = _gpQuitBgTask;
        _gpQuitBgTask = UIBackgroundTaskInvalid;
    }
    if (task != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:task];
    }
}

- (void) dealloc
{
    // Audit H2 backstop: never leave an asserted task
    // un-ended (iOS terminates the app at expiration).
    [self gpEndQuitBackgroundTask];
}

// Audit-net V20/P2: validate + normalise sessionUrl0.
// The launch/resume answer arrives over pinned HTTPS,
// but its RTSP URL was trusted verbatim: scheme, host
// and port were host-chosen, and a plain rtsp:// URL
// silently meant unencrypted video/audio/control.
// Rules: scheme must be rtsp/rtspenc (rtspru = legacy
// plain), port 1024-65535, returned host/path discarded
// in favour of the configured host (NAT/cloud hosts
// return internal addresses), and plain RTSP is refused
// for a non-local PC. Missing URL: local PCs keep the
// downstream default; remote PCs fail rather than
// silently streaming unencrypted.
- (NSString*)gpValidatedRtspSessionUrl:(NSString*)sessionUrl
                                failed:(BOOL*)failed {
    *failed = NO;
    NSString *configured = [Utils addressPortStringToAddress:_config.host]
        ?: _config.host;
    NSInteger rank = [Utils gpLocalRankForAddressPortString:_config.host];
    BOOL local = (rank >= 0 && rank != 3 && rank != 7)
        || [configured.lowercaseString hasSuffix:@".local"];
    if (sessionUrl.length == 0) {
        if (!local) {
            *failed = YES;
        }
        return nil;
    }
    NSString *scheme = nil;
    BOOL encrypted = NO;
    for (NSString *candidate in @[@"rtspenc", @"rtsp", @"rtspru"]) {
        if ([sessionUrl hasPrefix:[candidate stringByAppendingString:@"://"]]) {
            scheme = candidate;
            encrypted = [candidate isEqualToString:@"rtspenc"];
            break;
        }
    }
    if (scheme == nil || configured.length == 0) {
        *failed = YES;
        return nil;
    }
    if (!encrypted && !local) {
        *failed = YES;
        return nil;
    }
    // Port: digits after the last ':' before any '/'.
    NSString *authority = [sessionUrl substringFromIndex:scheme.length + 3];
    NSRange slash = [authority rangeOfString:@"/"];
    NSString *path = @"";
    if (slash.location != NSNotFound) {
        // Preserve the host's path (v2.63 passed the URL
        // through verbatim; dropping it could break hosts
        // that route on it). Reject whitespace/control.
        path = [authority substringFromIndex:slash.location];
        if ([path rangeOfCharacterFromSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound
            || [path rangeOfCharacterFromSet:
                [NSCharacterSet controlCharacterSet]].location != NSNotFound) {
            *failed = YES;
            return nil;
        }
        authority = [authority substringToIndex:slash.location];
    }
    NSRange at = [authority rangeOfString:@"@" options:NSBackwardsSearch];
    if (at.location != NSNotFound) {
        authority = [authority substringFromIndex:at.location + 1];
    }
    NSInteger port = 48010;
    NSRange colon = [authority rangeOfString:@":" options:NSBackwardsSearch];
    // IPv6 literal without port ends in ']'; a colon
    // inside brackets is not a port separator.
    if (colon.location != NSNotFound
        && ![authority hasSuffix:@"]"]) {
        NSString *portText = [authority substringFromIndex:colon.location + 1];
        if (portText.length == 0 || portText.length > 5) {
            *failed = YES;
            return nil;
        }
        for (NSUInteger i = 0; i < portText.length; i++) {
            unichar c = [portText characterAtIndex:i];
            if (c < '0' || c > '9') {
                *failed = YES;
                return nil;
            }
        }
        port = portText.integerValue;
        if (port < 1024 || port > 65535) {
            *failed = YES;
            return nil;
        }
    }
    NSString *hostForUrl = [configured containsString:@":"]
        && ![configured hasPrefix:@"["]
        ? [NSString stringWithFormat:@"[%@]", configured]
        : configured;
    if (!encrypted) {
        Log(LOG_W, @"Plain RTSP session URL accepted for local PC only");
    }
    return [NSString stringWithFormat:@"%@://%@:%ld%@",
        scheme, hostForUrl, (long)port, path];
}

- (void)main {
    [self gpMain];
    BOOL gpEndTask;
    @synchronized (self) {
        _gpMainFinished = YES;
        // Keep the task only while a stopped-launch quit is
        // still to come: launch succeeded, no connection was
        // created, and End Stream already landed — the
        // main-queue block gpMain dispatched will send the
        // quit and end the task. If End Stream has not
        // landed yet, stopStreamAndQuitApp asserts a task
        // then; every other finish (failure, stopped before
        // launch, connection created) releases it here.
        gpEndTask = !(_gpStopped && _gpQuitOnLaunchSuccess
                      && _gpLaunchSucceeded && _connection == nil
                      && !_gpStoppedLaunchQuitDone);
    }
    if (gpEndTask) {
        [self gpEndQuitBackgroundTask];
    }
}

- (void)gpMain {
    if ([self gpIsStopped]) {
        return;
    }
    [CryptoManager generateKeyPairUsingSSL];
    
    // Review-31: launch trusts PairStatus/appversion/state
    // from this serverinfo answer, so the answer must be
    // authenticated. The request used to carry an HTTP
    // fallback (401 / cert-trust): an impersonator at the
    // host address — or the real host after it unpaired
    // this client — answered over plain HTTP with
    // PairStatus=1 and a chosen appversion/state, and the
    // launch proceeded on unauthenticated data with no
    // UUID check (StreamConfiguration carries no host UUID
    // to check against; the pinned cert is the identity).
    // The fallback's only legitimate use was re-pair
    // signalling, which launch never does — activation and
    // the discovery worker own that, with tagging. So:
    // no pinned cert, no launch; no HTTP fallback. A 401 /
    // cert-trust failure is simply "not paired".
    if (_config.serverCert.length == 0) {
        [self gpLaunchFailed:@"Device not paired to PC"];
        return;
    }
    // Audit-net P10: randomBytes can now fail cleanly.
    if (_config.riKey.length != 16) {
        [self gpLaunchFailed:@"Failed to connect to PC"];
        return;
    }
    HttpManager* hMan = [[HttpManager alloc] initWithAddress:_config.host httpsPort:_config.httpsPort
                                                     serverCert:_config.serverCert];

    ServerInfoResponse* serverInfoResp = [[ServerInfoResponse alloc] init];
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:serverInfoResp withUrlRequest:[hMan newServerInfoRequest:false]]];
    NSString* pairStatus = [serverInfoResp getStringTag:@"PairStatus"];
    NSString* appversion = [serverInfoResp getStringTag:@"appversion"];
    NSString* gfeVersion = [serverInfoResp getStringTag:@"GfeVersion"];
    NSString* serverState = [serverInfoResp getStringTag:@"state"];
    if (![serverInfoResp isStatusOk]) {
        if (serverInfoResp.statusCode == 401
            || serverInfoResp.statusCode
                == NSURLErrorServerCertificateUntrusted) {
            [self gpLaunchFailed:@"Device not paired to PC"];
        } else {
            [self gpLaunchFailed:serverInfoResp.statusMessage];
        }
        return;
    }
    // Review-13 B-L14: empty strings are as unusable as NULL.
    else if (pairStatus.length == 0 || appversion.length == 0
             || serverState.length == 0) {
        [self gpLaunchFailed:@"Failed to connect to PC"];
        return;
    }
    
    if (![pairStatus isEqualToString:@"1"]) {
        // Not paired
        [self gpLaunchFailed:@"Device not paired to PC"];
        return;
    }
    
    // Only perform this check on GFE (as indicated by MJOLNIR in state value)
    if ((_config.width > 4096 || _config.height > 4096) && [serverState containsString:@"MJOLNIR"]) {
        // Pascal added support for 8K HEVC encoding support. Maxwell 2 could encode HEVC but only up to 4K.
        // We can't directly identify Pascal, but we can look for HEVC Main10 which was added in the same generation.
        NSInteger codecSupportValue = 0;
        BOOL codecOk = [serverInfoResp getIntTag:@"ServerCodecModeSupport"
                                           value:&codecSupportValue];
        if (!codecOk || !(codecSupportValue & 0x200)) {
            [self gpLaunchFailed:@"Your host PC's GPU doesn't support streaming video resolutions over 4K."];
            return;
        }
    }
    
    // Populate the config's version fields from serverinfo
    _config.appVersion = appversion;
    _config.gfeVersion = gfeVersion;
    
    // Review-5: the user may have left during the server-info
    // round trip — do not launch/resume on the host for a
    // stream nobody is watching.
    if ([self gpIsStopped]) {
        return;
    }

    // resumeApp and launchApp handle calling launchFailed
    NSString* sessionUrl;
    if ([serverState hasSuffix:@"_SERVER_BUSY"]) {
        // App already running, resume it
        if (![self resumeApp:hMan receiveSessionUrl:&sessionUrl]) {
            return;
        }
    } else {
        // Start app
        if (![self launchApp:hMan receiveSessionUrl:&sessionUrl]) {
            return;
        }
    }
    
    // Populate RTSP session URL from launch/resume
    // response — validated/normalised (audit-net V20/P2).
    BOOL gpRtspFailed = NO;
    _config.rtspSessionUrl =
        [self gpValidatedRtspSessionUrl:sessionUrl failed:&gpRtspFailed];
    if (gpRtspFailed) {
        [self gpLaunchFailed:@"This PC didn't offer an encrypted stream, so GameParks won't stream to it over the internet. Update Sunshine/Apollo on the PC, or connect on the same local network."];
        return;
    }
    @synchronized (self) {
        _gpLaunchSucceeded = YES; // Audit H2
    }

    // Review-11 B-L10: End Stream landed while the launch/
    // resume HTTP was in flight and it has now succeeded —
    // the game is running on the host for a stream nobody is
    // watching, and the delayed end-session quit already
    // fired (too early) or will find this same session.
    // Quit it here, where success is known, unless a relaunch
    // superseded this exit (guard block).
    BOOL gpShouldQuit;
    @synchronized (self) {
        gpShouldQuit = _gpStopped && _gpQuitOnLaunchSuccess;
    }
    if (gpShouldQuit) {
        [self gpQuitAppAfterStoppedLaunch:hMan];
        return;
    }
    if ([self gpIsStopped]) {
        return;
    }

    // Initializing the renderer must be done on the main thread
    dispatch_async(dispatch_get_main_queue(), ^{
        // Review-5: stopped while the launch HTTP ran — never
        // create the connection (stopStream had nothing to
        // terminate at the time).
        // Review-6: the check, creation and assignment are atomic
        // against stopStream (which can land on a connection
        // thread, not just the main queue): check-then-create
        // left a window where stopStream saw no connection to
        // terminate and this block then started an invisible
        // stream.
        // Review-11 B-L10: the same atomic check decides the
        // stopped-launch quit, so an End Stream landing at any
        // point before connection creation still quits the
        // game the launch started (off the main queue —
        // synchronous HTTP).
        BOOL gpQuitAfterStop = NO;
        @synchronized (self) {
            if (self->_gpStopped) {
                gpQuitAfterStop = self->_gpQuitOnLaunchSuccess;
            }
            else {
                VideoDecoderRenderer* renderer = [[VideoDecoderRenderer alloc] initWithView:self->_renderView callbacks:self->_callbacks streamAspectRatio:(float)self->_config.width / (float)self->_config.height useFramePacing:self->_config.useFramePacing];
                self->_connection = [[Connection alloc] initWithConfig:self->_config renderer:renderer connectionCallbacks:self->_callbacks];
                NSOperationQueue* opQueue = [[NSOperationQueue alloc] init];
                [opQueue addOperation:self->_connection];
            }
        }
        if (gpQuitAfterStop) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                [self gpQuitAppAfterStoppedLaunch:hMan];
            });
        }
    });
}

- (void) stopStream
{
    Connection* connection;
    @synchronized (self) {
        _gpStopped = YES;
        connection = _connection;
    }
    [connection terminate];
}

// Review-11 B-L10: see the header.
- (void) stopStreamAndQuitApp
{
    @synchronized (self) {
        _gpQuitOnLaunchSuccess = YES;
        // Audit H2: mark stopped in the same atomic step,
        // so the main-queue connection creation cannot slip
        // between the quit flag and the task assertion
        // below; stopStream then terminates as before.
        _gpStopped = YES;
    }
    // Audit H2: assert background-task protection now, at
    // End Stream time, while the launch may still be in
    // flight — beginning it only when the quit is reached
    // leaves a window where locking the phone suspends
    // the app before the quit is ever sent.
    [self gpBeginQuitBackgroundTaskIfNeeded];
    [self stopStream];
}

// Review-11 B-L10: send the quit for a launch/resume that
// succeeded after End Stream. Runs on a background thread
// (the manager's operation thread or a global queue).
- (void) gpQuitAppAfterStoppedLaunch:(HttpManager*)hMan
{
    // Audit H2: normally already asserted at End Stream;
    // begin here too in case that assertion was released
    // by main finishing first. Released in @finally on
    // every exit, including the superseded return.
    [self gpBeginQuitBackgroundTaskIfNeeded];
    @try {
        if (_gpQuitGuardBlock != nil && !_gpQuitGuardBlock()) {
            Log(LOG_I, @"GameParks: stopped-launch quit superseded by a relaunch; not quitting");
            return;
        }
        Log(LOG_I, @"GameParks: launch succeeded after End Stream; quitting the app on the host");
        HttpResponse* quitResp = [[HttpResponse alloc] init];
        [hMan executeRequestSynchronously:[HttpRequest requestForResponse:quitResp
                                                           withUrlRequest:[hMan newQuitAppRequest]]];
        Log(LOG_I, @"GameParks: stopped-launch quit %@", [quitResp isStatusOk] ? @"succeeded" : @"did not complete");
    } @finally {
        @synchronized (self) {
            _gpStoppedLaunchQuitDone = YES;
        }
        [self gpEndQuitBackgroundTask];
    }
}

- (BOOL) launchApp:(HttpManager*)hMan receiveSessionUrl:(NSString**)sessionUrl {
    HttpResponse* launchResp = [[HttpResponse alloc] init];
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:launchResp withUrlRequest:[hMan newLaunchOrResumeRequest:@"launch" config:_config]]];
    NSString *gameSession = [launchResp getStringTag:@"gamesession"];
    if (![launchResp isStatusOk]) {
        [self gpLaunchFailed:launchResp.statusMessage];
        Log(LOG_E, @"Failed Launch Response: %@", launchResp.statusMessage);
        return FALSE;
    } else if (gameSession == NULL || [gameSession isEqualToString:@"0"]) {
        [self gpLaunchFailed:@"Failed to launch app"];
        Log(LOG_E, @"Failed to parse game session");
        return FALSE;
    }
    
    *sessionUrl = [launchResp getStringTag:@"sessionUrl0"];
    return TRUE;
}

- (BOOL) resumeApp:(HttpManager*)hMan receiveSessionUrl:(NSString**)sessionUrl {
    HttpResponse* resumeResp = [[HttpResponse alloc] init];
    [hMan executeRequestSynchronously:[HttpRequest requestForResponse:resumeResp withUrlRequest:[hMan newLaunchOrResumeRequest:@"resume" config:_config]]];
    NSString* resume = [resumeResp getStringTag:@"resume"];
    if (![resumeResp isStatusOk]) {
        [self gpLaunchFailed:resumeResp.statusMessage];
        Log(LOG_E, @"Failed Resume Response: %@", resumeResp.statusMessage);
        return FALSE;
    } else if (resume == NULL || [resume isEqualToString:@"0"]) {
        [self gpLaunchFailed:@"Failed to resume app"];
        Log(LOG_E, @"Failed to parse resume response");
        return FALSE;
    }
    
    *sessionUrl = [resumeResp getStringTag:@"sessionUrl0"];
    return TRUE;
}

- (NSString*) getStatsOverlayText {
    video_stats_t stats;
    
    if (!_connection) {
        return nil;
    }
    
    if (![_connection getVideoStats:&stats]) {
        return nil;
    }
    
    // GameParks v2.12: this text is now the single-line stats row
    // in XStreaming's PerfPanel horizontal style — items joined by
    // " | ", in its order, from the same engine sources this method
    // has always used. See gameparks-feature-v2.12.
    // GameParks safe-a: the row also carries jitter, packet
    // loss, live bitrate and decode/render latency, every
    // one engine-measured or shown as — when the engine
    // does not expose it (never estimated or faked):
    // jitter is LiGetEstimatedRttInfo's RTT variance;
    // packet loss is — because moonlight-common-c exposes
    // no received/lost packet counts for video (its RTP
    // stats count expected packets only; FD above is the
    // dropped-FRAME share and is not relabelled as packet
    // loss); live bitrate is received encoded bytes over
    // the window; Dec/Ren are the decode-submit and
    // render-queue segments Connection measures, the only
    // decode/render time AVSampleBufferDisplayLayer lets
    // this client observe (the stream menu's Live stats
    // card spells the definitions out).
    float interval = stats.endTime - stats.startTime;
    if (interval <= 0) {
        return nil;
    }
    
    NSMutableArray<NSString*>* items = [NSMutableArray array];
    
    // Resolution — the stream's size, no label (as in XStreaming).
    [items addObject:[NSString stringWithFormat:@"%d X %d", _config.width, _config.height]];
    
    // RTT — the engine's estimated round trip. XStreaming renders
    // an unavailable value as -1; do the same. The variance
    // half of the same answer is the jitter figure below.
    uint32_t rtt, variance;
    BOOL haveRtt = LiGetEstimatedRttInfo(&rtt, &variance);
    if (haveRtt) {
        [items addObject:[NSString stringWithFormat:@"RTT: %ums", rtt]];
    }
    else {
        [items addObject:@"RTT: -1"];
    }
    
    // FPS — the frames-per-second figure this overlay has always
    // shown; integral values render without a fraction.
    // Audit M16: fps is frames received, not received+dropped.
    float fps = stats.receivedFrames / interval;
    if (fabsf(fps - roundf(fps)) < 0.05f) {
        [items addObject:[NSString stringWithFormat:@"FPS: %.0f", fps]];
    }
    else {
        [items addObject:[NSString stringWithFormat:@"FPS: %.1f", fps]];
    }
    
    // FD — frames dropped by the network in this window: the real
    // count, and its true share of the window's frames. (The old
    // multi-line text divided the count by the window's length and
    // labelled it %; the row shows the actual percentage.)
    float droppedPercent = stats.totalFrames > 0
        ? (float)stats.networkDroppedFrames / stats.totalFrames * 100.f
        : 0.f;
    [items addObject:[NSString stringWithFormat:@"FD: %d (%.2f%%)", stats.networkDroppedFrames, droppedPercent]];
    
    // Host — average host processing latency when the host
    // reports per-frame latency; — when it does not, so
    // the row's shape never changes under the reader.
    if (stats.framesWithHostProcessingLatency != 0) {
        float avgHostLatency = (float)stats.totalHostProcessingLatency / stats.framesWithHostProcessingLatency / 10.f;
        [items addObject:[NSString stringWithFormat:@"Host: %.1fms", avgHostLatency]];
    }
    else {
        [items addObject:@"Host: —"];
    }

    // Jitter — the RTT variance from the same engine answer
    // as RTT above; — when that answer is unavailable.
    if (haveRtt) {
        [items addObject:[NSString stringWithFormat:@"Jitter: %ums", variance]];
    }
    else {
        [items addObject:@"Jitter: —"];
    }

    // Packet loss — not exposed by the engine (see the
    // note at the top of this method). FD above is the
    // dropped-frame share; this stays — rather than
    // dressing that figure up as packet loss.
    [items addObject:@"Loss: —"];

    // Live bitrate — received encoded video bytes over
    // this window (payload only; RTP/FEC/audio overhead
    // excluded), not the configured rate. — until a
    // window actually received frames.
    if (stats.totalReceivedBytes > 0) {
        double mbps = (double)stats.totalReceivedBytes * 8.0
            / (double)interval / 1000000.0;
        [items addObject:[NSString stringWithFormat:@"Bitrate: %.1f Mb/s", mbps]];
    }
    else {
        [items addObject:@"Bitrate: —"];
    }

    // Dec / Ren — average decode-submit and render-queue
    // time over this window (definitions at the top of
    // this method); — when no frame produced a sample.
    if (stats.framesWithDecodeSubmit > 0) {
        double avgMs = (double)stats.totalDecodeSubmitUs
            / stats.framesWithDecodeSubmit / 1000.0;
        [items addObject:[NSString stringWithFormat:@"Dec: %.1fms", avgMs]];
    }
    else {
        [items addObject:@"Dec: —"];
    }
    if (stats.framesWithRenderQueue > 0) {
        double avgMs = (double)stats.totalRenderQueueUs
            / stats.framesWithRenderQueue / 1000.0;
        [items addObject:[NSString stringWithFormat:@"Ren: %.1fms", avgMs]];
    }
    else {
        [items addObject:@"Ren: —"];
    }

    return [items componentsJoinedByString:@" | "];
}

// GameParks v2.60: numeric twin of getStatsOverlayText's
// RTT/FPS items, from the identical engine sources, for
// GPStats' session-history averages. -1 = unavailable.
- (BOOL) gpGetStreamSampleRttMs:(double*)rttMs fps:(double*)fps {
    if (rttMs != NULL) {
        *rttMs = -1;
    }
    if (fps != NULL) {
        *fps = -1;
    }
    if (!_connection) {
        return NO;
    }
    BOOL haveSample = NO;
    uint32_t rtt, variance;
    if (LiGetEstimatedRttInfo(&rtt, &variance)) {
        if (rttMs != NULL) {
            *rttMs = rtt;
        }
        haveSample = YES;
    }
    video_stats_t stats;
    if ([_connection getVideoStats:&stats]) {
        float interval = stats.endTime - stats.startTime;
        if (interval > 0 && stats.totalFrames > 0) {
            if (fps != NULL) {
                *fps = stats.receivedFrames / interval; // Audit M16
            }
            haveSample = YES;
        }
    }
    return haveSample;
}

@end
