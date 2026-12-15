//
//  ConnectionHelper.m
//  Moonlight macOS
//
//  Created by Felix Kratz on 22.03.18.
//  Copyright © 2018 Felix Kratz. All rights reserved.
//

#import "ConnectionHelper.h"
#import "ServerInfoResponse.h"
#import "HttpManager.h"
#import "PairManager.h"
#import "DiscoveryManager.h"

@implementation ConnectionHelper

+(AppListResponse*) getAppListForHost:(TemporaryHost*)host {
    HttpManager* hMan = [[HttpManager alloc] initWithHost:host];

    // Review-31: total budget across retries. Each applist
    // attempt can burn HttpManager's 45 s overall deadline
    // (plus an HTTPS-port lookup), and discovery is paused
    // for the host while this runs — five deadline failures
    // held the pause for ~229 s. Quick transient failures
    // still retry up to 5 times, but no retry starts once
    // the budget is spent, and an attempt that itself ran
    // to the deadline is not retried at all: a host that
    // trickled for 45 s will trickle again, and the next
    // user-triggered fetch is the retry.
    // Review-32: the fit check reserved only the 45 s
    // transfer deadline, but an attempt's real worst case
    // is longer: the HTTPS-port lookup inside
    // newAppListRequest (normal-timeout serverinfo, 5 s
    // idle + 3 s overall = 8 s, repeated on every attempt
    // while it keeps failing) and the XML parse inside
    // executeRequestSynchronously after the transfer
    // deadline stops applying. A retry starting with 45 s
    // of budget left could therefore hold the pause ~13 s
    // past the budget. The reserve below is the full
    // attempt: lookup + transfer + parse allowance, and
    // the backoff sleep is charged against it too.
    static const NSTimeInterval GPAppListRetryBudgetSeconds = 90;
    static const NSTimeInterval GPAppListAttemptWorstSeconds =
        8 /* HTTPS-port lookup */ + 45 /* transfer deadline */
        + 5 /* XML parse allowance */;
    NSTimeInterval budgetStart =
        [NSProcessInfo processInfo].systemUptime;

    // Try up to 5 times to get the app list
    AppListResponse* appListResp = nil;
    for (int i = 0; i < 5; i++) {
        NSTimeInterval attemptStart =
            [NSProcessInfo processInfo].systemUptime;
        appListResp = [[AppListResponse alloc] init];
        [hMan executeRequestSynchronously:[HttpRequest requestForResponse:appListResp withUrlRequest:[hMan newAppListRequest]]];
        NSTimeInterval attemptSeconds =
            [NSProcessInfo processInfo].systemUptime - attemptStart;
        // Status-ok but EMPTY is not a usable list: applying
        // it wiped every stored app (and favourites/hidden
        // state). Retry it as transient; if it stays empty,
        // fail the fetch so callers keep the stored list.
        BOOL emptyAppList = NO;
        if ([appListResp isStatusOk] && [appListResp getAppList].count == 0) {
            Log(LOG_W, @"Empty applist on try %d; treating as failure", i);
            emptyAppList = YES;
            appListResp.statusCode = 502;
            appListResp.statusMessage = @"The PC returned an empty game list.";
        }
        if (![appListResp isStatusOk] || [appListResp getAppList] == nil) {
            Log(LOG_W, @"Failed to get applist on try %d: %@", i, appListResp.statusMessage);
            // Review-12 B-L11: retry only transient failures
            // (transport, 408/425/429, 5xx) — a definitive 4xx
            // will not change — and never sleep after the
            // final attempt. Negative codes are NSURLError
            // transport failures (-1001 timed out, -1003/-1004
            // cannot find/connect to host, -1005 connection
            // lost, ...) EXCEPT the definitive TLS/auth ones,
            // which retrying cannot fix: -1200..-1207 (secure
            // connection / server- and client-certificate
            // failures), -1013 authentication required, and
            // -1012 user-cancelled authentication (HttpManager
            // normally normalizes a pin failure to -1202, but
            // exclude -1012 too in case it surfaces raw).
            NSInteger status = appListResp.statusCode;
            BOOL definitiveTLSOrAuth = (status >= -1207 && status <= -1200)
                || status == NSURLErrorUserAuthenticationRequired
                || status == NSURLErrorUserCancelledAuthentication;
            BOOL transient = !definitiveTLSOrAuth
                && (status <= 0 || status == 408 || status == 425
                    || status == 429 || status >= 500);
            // Review-31: deadline failure (the attempt ran
            // ~the 45 s overall deadline): no further retry,
            // however transient the code. And no retry
            // STARTS unless a full worst-case attempt still
            // fits the budget — starting one at 59 s would
            // hold the discovery pause to ~104 s.
            // Review-32: attemptSeconds already includes
            // the lookup and parse (request creation and
            // populate both run inside its window), and
            // the fit reserve is the full attempt worst
            // case plus the backoff sleep, not 45 s flat.
            NSTimeInterval elapsed =
                [NSProcessInfo processInfo].systemUptime - budgetStart;
            // 429 (host busy/rate-limiting) and the empty-list
            // 502 (host still coming up) back off 1s, 2s, 3s,
            // 3s instead of hammering every second; every
            // other transient keeps the existing flat 1s.
            NSTimeInterval delay = (status == 429 || emptyAppList)
                ? MIN(i + 1, 3) : 1;
            if (!transient || i == 4
                || attemptSeconds >= 40
                || elapsed + delay + GPAppListAttemptWorstSeconds
                    >= GPAppListRetryBudgetSeconds) {
                break;
            }
            if (delay > 0) {
                [NSThread sleepForTimeInterval:delay];
            }
        }
        else {
            Log(LOG_I, @"App list successfully retreived - took %d tries", i);
            break;
        }
    }
    
    return appListResp;
}

@end

