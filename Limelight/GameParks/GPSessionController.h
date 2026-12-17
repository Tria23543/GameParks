//
//  GPSessionController.h
//  GameParks
//
//  The single owner of everything the GameParks screens need from the
//  streaming engine: discovery, host selection, pairing, the app list,
//  Wake-on-LAN, quitting, and stream configuration/launch.
//
//  This class deliberately mirrors MainFrameViewController's non-UI
//  logic — the upstream front-end whose identical call patterns run
//  the standalone app — instead of re-inventing it. Wherever a method
//  corresponds to an upstream method, the upstream name is noted.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import "TemporaryHost.h"
#import "TemporaryApp.h"

@class DiscoveryManager;
@class StreamConfiguration;

NS_ASSUME_NONNULL_BEGIN

// Notification names posted (on the main queue) for the screens.
// The userInfo of GPHostInfoErrorNotification carries the message
// under GPHostInfoErrorMessageKey; its object is the host.
extern NSNotificationName const GPHostsChangedNotification;
extern NSNotificationName const GPAppListChangedNotification;
extern NSNotificationName const GPHostInfoErrorNotification;
extern NSString * const GPHostInfoErrorMessageKey;

/// v2.60 group C: Copy from PC outcomes. NotSupported
/// (stock Sunshine) and NoPermission (Apollo without
/// clipboard-read granted) are distinct answers.
typedef NS_ENUM(NSInteger, GPClipboardResult) {
    GPClipboardResultSuccess,
    GPClipboardResultNotSupported,
    GPClipboardResultNoPermission,
    GPClipboardResultEmpty,
    GPClipboardResultFailed,
};

@interface GPSessionController : NSObject

+ (instancetype)sharedController;

/// All known hosts, sorted by name. Replaced (never mutated) when
/// discovery reports a real change.
@property (nonatomic, readonly) NSArray<TemporaryHost *> *hosts;

/// The host the screens are focused on. Re-resolved by UUID whenever
/// the host list is replaced, so it always points at a live instance.
/// GP v2.7 (C-22): readonly publicly — the synthesized setter used
/// to bypass the A-55 generation bump in setSelectedHostInternal:,
/// so external callers must go through selectHost:/activateHost:.
@property (nonatomic, readonly, nullable) TemporaryHost *selectedHost;

@property (nonatomic, readonly, nullable) DiscoveryManager *discoveryManager;

/// YES while a pairing operation is in flight.
@property (nonatomic, readonly) BOOL pairingInProgress;

// Pairing callbacks — the only single-consumer events, used by the
// pairing overlay. Always invoked on the main queue. The PIN callback
// is delivered with dispatch_sync (upstream's startPairing does the
// same) so the PIN UI exists before any failure can arrive.
@property (nonatomic, copy, nullable) void (^onPairingPIN)(NSString *pin);
@property (nonatomic, copy, nullable) void (^onPairingResult)(BOOL success, NSString *_Nullable message);

/// GP v2.6 (B-14): ownership token for the two callback slots
/// above. Whoever installs callbacks sets this to a token only it
/// holds; on teardown it restores the previous callbacks ONLY if
/// the token is still its own — otherwise a newer owner has taken
/// the slots over and must not be clobbered by a stale restore.
@property (nonatomic, strong, nullable) NSObject *pairingCallbackOwner;

/// One-time setup: crypto, saved hosts, discovery, subnet scan.
/// Mirrors MainFrameViewController's viewDidLoad.
- (void)start;

/// Sets the selection without touching the network.
/// Review-16 L6: nil is a valid rollback target (no prior
/// selection) when a shortcut push fails.
- (void)selectHost:(nullable TemporaryHost *)host;

/// Upstream hostClicked:view: minus the UI. Fast path when the host
/// is online, paired and has a cached app list; otherwise a
/// background server-info fetch, then the app list (paired) or
/// pairing (only when userInitiated, exactly like upstream).
/// skipFastPath forces the server-info round trip — used after a
/// stream ends, like upstream's post-stream refresh.
- (void)activateHost:(TemporaryHost *)host userInitiated:(BOOL)userInitiated skipFastPath:(BOOL)skipFastPath;

/// Review-3 B3: as above, but mayPair:NO surfaces errors without
/// ever starting pairing (Reconnect). Pairing only starts where a
/// sheet is up to show the PIN.
- (void)activateHost:(TemporaryHost *)host userInitiated:(BOOL)userInitiated skipFastPath:(BOOL)skipFastPath mayPair:(BOOL)mayPair;

/// Starts pairing with the selected host (activate, user-initiated).
- (void)pairSelectedHost;

/// Upstream's pairing-alert Cancel: dismiss is the UI's job; here we
/// just restart discovery, which aborts the attempt in practice.
- (void)cancelPairing;

/// Upstream alreadyPaired: serve the cached list immediately, then
/// fetch the fresh list on a background queue. Failures are recorded
/// (see appListErrorForHost:) and posted, never silent.
- (void)fetchAppListForHost:(TemporaryHost *)host;

/// The last app-list error for this host, or nil. Cleared on success.
- (nullable NSString *)appListErrorForHost:(TemporaryHost *)host;

/// Upstream's Wake-on-LAN action from the host long-press menu.
/// Review-11 B-L5: returns NO when the host's MAC is unusable
/// (nothing was sent) — callers must not report success then.
- (BOOL)wakeHost:(TemporaryHost *)host;
/// Review-11 B-L5: whether Wake can be offered for this host.
- (BOOL)canWakeHost:(TemporaryHost *)host;

/// Upstream's Remove Host action: stops discovery for the host and
/// deletes it from the database.
- (void)removeHost:(TemporaryHost *)host;

/// Upstream addHostClicked's engine half: background discoverHost,
/// persist + merge on success. Completion runs on the main queue.
- (void)addHostAtAddress:(NSString *)address
              completion:(void (^)(BOOL success, NSString *_Nullable error))completion;

/// Explicit user refresh (Search again / pull-to-refresh):
/// forces the subnet sweep past its throttle, restarts
/// discovery, and reactivates/refetches the selected host.
/// The selection itself is persisted by UUID across launches.
- (void)rescanLocalNetwork;
/// Round-32: as above, with a completion invoked exactly
/// once on the main queue when the whole refresh chain
/// (subnet sweep + forced server-info probe + app-list
/// fetch) has finished — pull-to-refresh ties its spinner
/// to this, not to an unrelated notification or a timer.
/// The forced probe runs even when the host state is still
/// unknown; a refresh never ends without probing/fetching.
- (void)rescanLocalNetworkWithCompletion:(nullable void (^)(void))completion;

/// Upstream findRunningApp:.
- (nullable TemporaryApp *)runningAppForHost:(TemporaryHost *)host;

/// Upstream's quit flow from the app long-press menu, including the
/// post-quit server-info verification. Completion on the main queue.
- (void)quitApp:(TemporaryApp *)app
         onHost:(TemporaryHost *)host
     completion:(void (^)(BOOL success))completion;

/// Builds the stream configuration exactly as upstream's
/// prepareToStreamApp: does, creates upstream's own
/// StreamFrameViewController from the iPhone/iPad storyboard
/// (identifier "streamFrame"), and sets its streamConfig — the one
/// assignment upstream's prepareForSegue: performs. The caller
/// pushes the returned controller onto the navigation stack,
/// exactly like upstream's push segue "createStreamFrame".
/// Returns nil if the app has no host, or if the settings record
/// is missing (GP v2.6, B-28). Call on the main queue.
- (nullable UIViewController *)streamViewControllerForApp:(TemporaryApp *)app;

/// GameParks v2.11: a fresh stream view controller for the SAME
/// host/app a live stream configuration names, built by the exact
/// launch path above (so the configuration is rebuilt from the
/// current settings record). Used by the in-stream menu's
/// restart-to-apply: the stream screen swaps itself for the returned
/// controller, the old connection ends, and the new stream manager
/// resumes the still-running app on the host at the new settings.
/// The host is matched by its server certificate and the app by its
/// id AND name within that host's app list (Round-32: an id
/// Sunshine reused for a different game must not restart as
/// that game) — never by either alone. Returns nil
/// when no match exists. Call on the main queue.
- (nullable UIViewController *)streamViewControllerForRestartOfConfig:(StreamConfiguration *)config;

/// GameParks v2.16: end the host-side session a live configuration
/// names, resolving the host and app exactly like the restart
/// lookup above, then sending the host the quit-app request — the
/// only client-side way to truly end a session (a plain disconnect
/// leaves the session resumable and the app marked as running).
/// What the host terminates is only the process it manages for the
/// entry: the Desktop entry has no commands, and detached entries
/// (the Steam games) are run and forgotten by the host, so ending
/// their session closes nothing the user is playing. Fire-and-
/// forget: the caller is leaving the stream either way.
- (void)endSessionForConfig:(StreamConfiguration *)config;

/// Review-11 B-L10: the current launch generation, for the
/// stopped-launch quit guard (a relaunch bumps it).
@property (nonatomic, readonly) NSUInteger currentLaunchGeneration;

/// v2.60 group C: the known host a live stream
/// configuration names (certificate match, like the
/// restart lookup), or nil.
- (nullable TemporaryHost *)hostForConfig:(StreamConfiguration *)config;

/// v2.60 group C: Copy from PC. Apollo hosts serve their
/// clipboard over paired HTTPS; stock Sunshine has no
/// such endpoint and reports NotSupported. Manual-tap
/// only — nothing here polls. Completion on main queue;
/// text is non-nil only for Success.
- (void)fetchClipboardTextFromHost:(TemporaryHost *)host
                        completion:(void (^)(GPClipboardResult result,
                                             NSString *_Nullable text,
                                             NSString *_Nullable message))completion;

/// The stream view controller was pushed / popped. Discovery pauses
/// during a stream (upstream's viewDidDisappear does this) and a
/// full refresh runs when it ends (upstream's beginForegroundRefresh).
- (void)noteStreamStarted;
- (void)noteStreamEnded;

/// Review-3 B4: a launch began (Connecting screen shown). Cancels
/// any delayed end-session quit still pending from the last stream.
/// v2.68: also stands background network work down for the
/// launch — the subnet sweep is cancelled, box-art retrieval
/// suspends, and app-list/asset/diagnostic work defers until
/// the stream ends (or the launch is abandoned, below), so
/// bulk cover downloads and sweep bursts cannot saturate
/// Wi-Fi under Connecting or the stream that follows.
- (void)noteLaunchBegan;
/// v2.68: the Connecting screen went away without launching
/// (cancel, failure Back, pairing sheet). Clears the launch
/// stand-down and runs the deferred refresh. No-op while a
/// stream is active (the stream-end path owns the drain).
- (void)noteLaunchEnded;

/// Last measured server-info round trip for the host, in ms
/// (-1 when unknown). A relative indicator, like upstream's timing.
/// Round-31: -1 unless the host is online and a sample was
/// measured within the last 120 seconds — pings expire.
- (NSInteger)lastPingMsForHost:(TemporaryHost *)host;

/// GameParks safe-a: connection diagnostics for one host.
/// Repeated server-info round trips (the same request
/// activation/ping use, identity-checked, no unauthenticated
/// fallback for a protected host) measure reply time,
/// jitter (mean absolute change between consecutive
/// replies) and failed-reply share; one app-list fetch on
/// a paired host gives a rough reply-speed estimate.
/// Nothing is populated or persisted from the answers and
/// no setting is changed — the screen shows the figures
/// and any suggestion is applied only by an explicit tap
/// there. Completion runs on the main queue exactly once:
/// results (NSNumber values) with keys attempts,
/// successes, avgMs, minMs, maxMs, jitterMs (absent with
/// fewer than two replies), lossPercent and
/// speedMbpsEstimate (absent when not measurable), or nil
/// results with a plain-language error when the host did
/// not answer at all.
- (void)runConnectionDiagnosticsForHost:(TemporaryHost *)host
                             completion:(void (^)(NSDictionary<NSString *, NSNumber *> * _Nullable results,
                                                  NSString * _Nullable errorMessage))completion;

@end

NS_ASSUME_NONNULL_END
