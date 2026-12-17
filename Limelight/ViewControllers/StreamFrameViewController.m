//
//  StreamFrameViewController.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/18/14.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "StreamFrameViewController.h"
#import "MainFrameViewController.h"
#import "VideoDecoderRenderer.h"
#import "StreamManager.h"
#import "ControllerSupport.h"
#import "DataManager.h"
#import "GPSessionController.h"
#import "Moonlight-Swift.h"

#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <Limelight.h>

#if TARGET_OS_TV
#import <AVFoundation/AVDisplayCriteria.h>
#import <AVKit/AVDisplayManager.h>
#import <AVKit/UIWindow.h>
#endif

@interface AVDisplayCriteria()
@property(readonly) int videoDynamicRange;
@property(readonly, nonatomic) float refreshRate;
- (id)initWithRefreshRate:(float)arg1 videoDynamicRange:(int)arg2;
@end

@interface StreamFrameViewController ()
- (void)gpInvalidateStreamTimers; // Audit M12
- (BOOL)gpCanAutoReconnect; // Audit M4
- (void)gpScheduleAutoReconnect;
@end

#if !TARGET_OS_TV
// GameParks v2.11: the in-stream menu (GPStreamPanelViewController,
// Swift) reports its live effects through this delegate.
@interface StreamFrameViewController () <GPStreamPanelDelegate, UIGestureRecognizerDelegate>
- (void)gpSizeMenuButton;
- (void)gpReleaseMenuInputSuspension;
@end
#endif

NSNotificationName const GPStreamMenuWillPresentNotification = @"GPStreamMenuWillPresent";
NSNotificationName const GPStreamMenuDidDismissNotification = @"GPStreamMenuDidDismiss";

// Review-30: process-global UIKit state (idle timer, nav
// pop gesture) gets exactly one owner. On a restart swap
// the new stream screen claims it before the old one
// disappears/tears down; without an owner the old screen
// restored idleTimerDisabled=NO / pop-gesture=YES over
// the new stream. The pre-stream pop-gesture value is
// captured only when no stream screen owns it.
static __weak StreamFrameViewController *gpStreamChromeOwner;
static BOOL gpPreStreamPopGestureEnabled = YES;

@implementation StreamFrameViewController {
    ControllerSupport *_controllerSupport;
    StreamManager *_streamMan;
    TemporarySettings *_settings;
    NSTimer *_inactivityTimer;
    NSTimer *_statsUpdateTimer;
    // GameParks v2.60: session-history quality sampling
    // (RTT/FPS every 5 s into GPStats) has started on this
    // screen. The timer itself is block-based with a weak
    // self and invalidates itself once this screen is torn
    // down, so it needs no teardown-site invalidation.
    BOOL _gpHistorySamplingStarted;
    NSTimer *_gpHistoryTimer; // Audit M12: stored, invalidated
    NSOperationQueue *_gpStreamQueue; // Audit L5: retained
    BOOL _gpConnectionStartedOnce; // Audit M4
    BOOL _gpReconnectScheduled; // Audit M4
    UITapGestureRecognizer *_menuTapGestureRecognizer;
    UITapGestureRecognizer *_menuDoubleTapGestureRecognizer;
    UITapGestureRecognizer *_playPauseTapGestureRecognizer;
    UITextView *_overlayView;
    UILabel *_stageLabel;
    UILabel *_tipLabel;
    UIActivityIndicatorView *_spinner;
    StreamView *_streamView;
    UIScrollView *_scrollView;
    // GameParks: visible in-stream exit affordance (upstream's only
    // exits are an edge swipe and a gamepad combo — undiscoverable).
    UIButton *_exitButton;
    // GameParks v2.11: the in-stream menu button, a sibling pill
    // next to the exit pill. It is view chrome, not part of the
    // on-screen controls, so it stays reachable when the virtual
    // gamepad is hidden.
    UIButton *_menuButton;
    // GameParks v2.18: the keyboard pill, third in the top row —
    // same chrome family as the menu pill; opens the iPhone
    // keyboard over the stream.
    UIButton *_keyboardButton;
    // GameParks v2.59: small arrow tab that hides/shows the
    // three top pills for a clean screen. Always visible, so
    // End Stream is never more than one tap away.
    UIButton *_gpTopToggleButton;
    BOOL _gpTopButtonsHidden;
    BOOL _gpTopButtonsAnimating;
    // GameParks v2.12: the XStreaming-style stats strip — a
    // full-width bar pinned to the top of the screen carrying one
    // horizontal row of stats. It replaces the v2.11 top-left
    // stats chip; the connection warnings keep their own overlay
    // view. Created with the other stream chrome (iOS only).
    UIView *_statsStrip;
    UILabel *_statsLabel;
    BOOL _userIsInteracting;
    // Review-4 A-M7: set when this screen is being torn down
    // (removed from its parent / returning to the main frame),
    // so a queued connectionStarted block cannot restart the
    // repeating stats timer after exit and leak this screen.
    BOOL _gpTornDown;
    CGSize _keyboardSize;
    // GameParks: last size seen by viewWillLayoutSubviews, used to
    // refit the absolute-mode scroll view only when the size changes.
    CGSize _gpLastLayoutSize;
    // A-33: the pop gesture's enabled value before this screen
    // disabled it, restored verbatim on disappear.
    BOOL _gpSavedPopGestureEnabled;
    // Review-30: set when a terminal callback released the
    // idle timer, so a later viewDidAppear (menu/alert
    // dismissal) does not re-disable it over a dead stream.
    BOOL _gpIdleTimerReleased;
    // Review-31: one-at-a-time pending-alert queue (the
    // GPComponents pattern, ObjC side). Clipboard/restart
    // alerts presented directly were silently dropped by
    // UIKit whenever anything was already up or
    // dismissing, and the failure presenter dismissed
    // whatever alert was showing to make room. Entries
    // are @{alert, failure}; they present in order once
    // this screen is free.
    NSMutableArray<NSDictionary *> *_gpPendingStreamAlerts;
    BOOL _gpAlertDrainScheduled;
    // v2.60 group C: a deliberate power action is ending
    // this session (quit-then-launch power entry, or an
    // Apollo power command). The termination that follows
    // is expected — no failure alert, no pop to root; the
    // power flow itself moves the stack.
    BOOL _gpPowerActionInFlight;
    // Review-31: a failure alert has been queued — the
    // session is dead and only its OK (exit) remains, so
    // the menu suspension must never be released again
    // (releasing replays held input into the dead stream).
    BOOL _gpStreamFailed;
    
#if !TARGET_OS_TV
    UIScreenEdgePanGestureRecognizer *_exitSwipeRecognizer;
#endif
}

// Review-30: claim/re-assert the global stream chrome.
// Idempotent for the owner; a successor claiming it is
// what makes the predecessor's release a no-op.
- (void)gpClaimStreamChrome {
    if (_gpTornDown) {
        return;
    }
    if (gpStreamChromeOwner == nil) {
#if !TARGET_OS_TV
        gpPreStreamPopGestureEnabled =
            self.navigationController.interactivePopGestureRecognizer.enabled;
#endif
    }
    gpStreamChromeOwner = self;
    if (!_gpIdleTimerReleased) {
        [UIApplication sharedApplication].idleTimerDisabled = YES;
    }
#if !TARGET_OS_TV
    self.navigationController.interactivePopGestureRecognizer.enabled = NO;
#endif
}

// Another stream screen in the stack that should inherit
// the chrome instead of it being restored (restart swap).
- (StreamFrameViewController *)gpSuccessorStreamScreen {
    for (UIViewController *vc in self.navigationController.viewControllers) {
        if (vc != self && [vc isKindOfClass:[StreamFrameViewController class]]) {
            return (StreamFrameViewController *)vc;
        }
    }
    return nil;
}

// Restore the global chrome — only by its owner, and only
// when no successor stream screen is taking over.
- (void)gpReleaseStreamChrome {
    if (gpStreamChromeOwner != self) {
        return; // a successor owns it now; touch nothing
    }
    StreamFrameViewController *successor = [self gpSuccessorStreamScreen];
    if (successor != nil) {
        gpStreamChromeOwner = successor;
        return;
    }
    gpStreamChromeOwner = nil;
    [UIApplication sharedApplication].idleTimerDisabled = NO;
#if !TARGET_OS_TV
    self.navigationController.interactivePopGestureRecognizer.enabled =
        gpPreStreamPopGestureEnabled;
#endif
}

// Terminal-callback idle release: same ownership rule,
// but the pop gesture stays disabled until the screen
// actually leaves (failure alert is still over it).
- (void)gpReleaseIdleTimer {
    _gpIdleTimerReleased = YES;
    if (gpStreamChromeOwner == self
        && [self gpSuccessorStreamScreen] == nil) {
        [UIApplication sharedApplication].idleTimerDisabled = NO;
    }
}

// Review-30: release the explicit menu input suspension
// (see menuButtonPressed) and re-ask for pointer lock.
// Idempotent — StreamView ignores an unchanged suspension
// — so every dismissal path can call it unconditionally.
// Review-31: except teardown/failure. Releasing is a
// resume: it flushes pending momentary input and replays
// held mouse/keys/pads. On the teardown/return path that
// replay landed in the dying session (cleanup had not run
// yet), and after a failure it lands in a dead one. Once
// torn down or failed this is a no-op — cleanup closes
// the gate (clearing its suspension without replaying)
// and a successor's claim resets it, so nothing is left
// suspended for the next stream; the per-view flags die
// with this screen.
- (void)gpReleaseMenuInputSuspension {
#if !TARGET_OS_TV
    if (_gpTornDown || _gpStreamFailed) {
        return;
    }
    [_streamView gpSetInputSuspended:NO];
    if (@available(iOS 14.0, *)) {
        [self setNeedsUpdateOfPrefersPointerLocked];
    }
#endif
}

// Review-31: pending-alert queue (see the ivars). A
// failure alert may dismiss the stream panel to present
// (its OK is the exit from a dead stream), but it never
// dismisses another alert — it waits its turn like the
// rest. Draining is driven by enqueue, by the dismissal
// override and viewDidAppear, with a bounded retry for
// transition/dismissal windows; exhausting the retry
// never drops the queue.
- (void)gpEnqueueStreamAlert:(UIAlertController *)alert
                     failure:(BOOL)failure {
    if (_gpTornDown || alert == nil) {
        return;
    }
    // Review-32: coalesce on _gpStreamFailed. Failure
    // callbacks are not mutually exclusive — stageFailed,
    // connectionTerminated and launchFailed can all fire
    // for one dead session — and the bound below never
    // drops a failure alert, so each extra failure grew
    // the queue past its cap without limit, every queued
    // alert's OK handler retaining this screen through
    // the queue (a retain cycle until teardown happened
    // to clear it). The session is already dead and the
    // first failure alert's OK is the exit; later failure
    // alerts say nothing new, and non-failure alerts
    // (clipboard/restart) are moot over a dead stream and
    // would only present after that exit. Drop both once
    // failed — with at most one failure ever queued, the
    // cap below is a hard bound again.
    if (_gpStreamFailed) {
        return;
    }
    if (failure) {
        _gpStreamFailed = YES;
    }
    if (_gpPendingStreamAlerts == nil) {
        _gpPendingStreamAlerts = [NSMutableArray array];
    }
    [_gpPendingStreamAlerts addObject:@{@"alert": alert,
                                         @"failure": @(failure)}];
    // Bound the queue, dropping the oldest non-failure
    // first — a failure alert is never dropped, its OK
    // is the way out.
    while (_gpPendingStreamAlerts.count > 4) {
        NSUInteger dropIndex = NSNotFound;
        for (NSUInteger i = 0; i < _gpPendingStreamAlerts.count; i++) {
            if (![_gpPendingStreamAlerts[i][@"failure"] boolValue]) {
                dropIndex = i;
                break;
            }
        }
        if (dropIndex == NSNotFound) {
            break;
        }
        [_gpPendingStreamAlerts removeObjectAtIndex:dropIndex];
    }
    [self gpDrainPendingStreamAlerts];
}

- (void)gpDrainPendingStreamAlerts {
    [self gpAttemptPendingStreamAlertWithAttempts:90];
}

- (void)gpScheduleAlertDrainRetryWithAttempts:(NSInteger)attempts {
    if (attempts <= 0 || _gpAlertDrainScheduled) {
        return;
    }
    _gpAlertDrainScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self->_gpAlertDrainScheduled = NO;
        [self gpAttemptPendingStreamAlertWithAttempts:attempts - 1];
    });
}

- (void)gpAttemptPendingStreamAlertWithAttempts:(NSInteger)attempts {
    if (_gpTornDown) {
        [_gpPendingStreamAlerts removeAllObjects];
        return;
    }
    if (_gpPendingStreamAlerts.count == 0) {
        return;
    }
    NSDictionary *next = _gpPendingStreamAlerts.firstObject;
    UIAlertController *alert = next[@"alert"];
    BOOL failure = [next[@"failure"] boolValue];
    UIViewController *presented = self.presentedViewController;
    if (presented != nil) {
#if !TARGET_OS_TV
        if (failure
            && [presented isKindOfClass:[GPPositionEditorViewController class]]) {
            // v2.60: the editor leaves through its own cancel
            // (restores layout/level, drops the working copy);
            // its dismissal drains this queue for the alert.
            [(GPPositionEditorViewController *)presented gpCancelFromPresenter];
            return;
        }
        if (failure
            && [presented isKindOfClass:[GPStreamPanelViewController class]]) {
            // The panel leaves for the failure alert (the
            // dismissal override's suspension release is
            // suppressed by _gpStreamFailed); the alert
            // itself presents from the completion, once
            // the panel is actually gone.
            [self dismissViewControllerAnimated:NO completion:^{
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:GPStreamMenuDidDismissNotification
                                  object:self];
                [self gpDrainPendingStreamAlerts];
            }];
            return;
        }
#endif
        // Another alert (or a modal we must not dismiss)
        // is up: wait for its dismissal to drain us.
        [self gpScheduleAlertDrainRetryWithAttempts:attempts];
        return;
    }
    BOOL presenterFree = self.view.window != nil
        && !self.isBeingDismissed && !self.isBeingPresented
        && self.transitionCoordinator == nil;
    if (!presenterFree) {
        [self gpScheduleAlertDrainRetryWithAttempts:attempts];
        return;
    }
    [_gpPendingStreamAlerts removeObjectAtIndex:0];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];

    // Review-30: re-assert after modal dismissal and on
    // becoming top again — a predecessor's teardown (or a
    // menu presentation) must not leave the idle timer /
    // pop gesture restored under a live stream.
    [self gpClaimStreamChrome];

#if !TARGET_OS_TV
    // Review-30: back on top with nothing presented means
    // no menu is up, so no explicit suspension may linger
    // (covers any dismissal path that bypassed the hooks
    // below). No-op when nothing was suspended.
    if (self.presentedViewController == nil && !_gpTornDown) {
        [self gpReleaseMenuInputSuspension];
    }
    [[self revealViewController] setPrimaryViewController:self];
#endif
    // Review-31: back on top — present any alert that was
    // queued behind a modal (no-op when the queue is empty
    // or this screen is torn down).
    [self gpDrainPendingStreamAlerts];
}

// GameParks: the stream is landscape-only. Every other screen in the
// app is portrait; the app delegate resolves the top view controller's
// mask, so these two methods are what switch the app to landscape for
// the duration of a stream.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations
{
    return UIInterfaceOrientationMaskLandscape;
}

- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation
{
    return UIInterfaceOrientationLandscapeRight;
}

#if TARGET_OS_TV
- (void)controllerPauseButtonPressed:(id)sender { }
- (void)controllerPauseButtonDoublePressed:(id)sender {
    Log(LOG_I, @"Menu double-pressed -- backing out of stream");
    [self returnToMainFrame];
}
- (void)controllerPlayPauseButtonPressed:(id)sender {
    Log(LOG_I, @"Play/Pause button pressed -- backing out of stream");
    [self returnToMainFrame];
}
#endif


- (void)viewDidLoad
{
    [super viewDidLoad];
    
    [self.navigationController setNavigationBarHidden:YES animated:YES];
    // Audit M6: idle timer is claimed in viewWillAppear/
    // viewDidAppear via the chrome owner token — a loaded
    // but never-pushed screen no longer disables it.

    _settings = [[[DataManager alloc] init] getSettings];
    // Audit D-25: per-game touch mode for this stream
    // only (transient launch key; in-memory settings
    // copy, the global record is untouched).
    NSNumber *gpActiveTouch = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"GPActiveStreamTouchAbsolute"];
    if ([gpActiveTouch isKindOfClass:[NSNumber class]]) {
        _settings.absoluteTouchMode = gpActiveTouch.intValue == 1;
    }
    
    _stageLabel = [[UILabel alloc] init];
    [_stageLabel setUserInteractionEnabled:NO];
    [_stageLabel setText:[NSString stringWithFormat:@"Starting %@...", self.streamConfig.appName]];
    [_stageLabel sizeToFit];
    _stageLabel.textAlignment = NSTextAlignmentCenter;
    _stageLabel.textColor = [UIColor whiteColor];
    _stageLabel.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2);
    
    _spinner = [[UIActivityIndicatorView alloc] init];
    [_spinner setUserInteractionEnabled:NO];
#if TARGET_OS_TV
    [_spinner setActivityIndicatorViewStyle:UIActivityIndicatorViewStyleWhiteLarge];
#else
    [_spinner setActivityIndicatorViewStyle:UIActivityIndicatorViewStyleWhite];
#endif
    [_spinner sizeToFit];
    [_spinner startAnimating];
    _spinner.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2 - _stageLabel.frame.size.height - _spinner.frame.size.height);
    
    _controllerSupport = [[ControllerSupport alloc] initWithConfig:self.streamConfig delegate:self];
    _inactivityTimer = nil;
    
    _streamView = [[StreamView alloc] initWithFrame:self.view.frame];
    [_streamView setupStreamView:_controllerSupport interactionDelegate:self config:self.streamConfig];
    
#if TARGET_OS_TV
    if (!_menuTapGestureRecognizer || !_menuDoubleTapGestureRecognizer || !_playPauseTapGestureRecognizer) {
        _menuTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPauseButtonPressed:)];
        _menuTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypeMenu)];

        _playPauseTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPlayPauseButtonPressed:)];
        _playPauseTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypePlayPause)];
        
        _menuDoubleTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPauseButtonDoublePressed:)];
        _menuDoubleTapGestureRecognizer.numberOfTapsRequired = 2;
        [_menuTapGestureRecognizer requireGestureRecognizerToFail:_menuDoubleTapGestureRecognizer];
        _menuDoubleTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypeMenu)];
    }
    
    [self.view addGestureRecognizer:_menuTapGestureRecognizer];
    [self.view addGestureRecognizer:_menuDoubleTapGestureRecognizer];
    [self.view addGestureRecognizer:_playPauseTapGestureRecognizer];

#else
    _exitSwipeRecognizer = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(edgeSwiped:)];
    // Review-30: StreamView vets the swipe (OSC-claimed
    // touch, extra finger, keyboard, modal suspension).
    _exitSwipeRecognizer.delegate = self;
    _exitSwipeRecognizer.edges = UIRectEdgeLeft;
    _exitSwipeRecognizer.delaysTouchesBegan = NO;
    _exitSwipeRecognizer.delaysTouchesEnded = NO;
    
    [self.view addGestureRecognizer:_exitSwipeRecognizer];
#endif
    
    _tipLabel = [[UILabel alloc] init];
    [_tipLabel setUserInteractionEnabled:NO];
    
#if TARGET_OS_TV
    [_tipLabel setText:@"Tip: Tap the Play/Pause button on the Apple TV Remote to disconnect from your PC"];
#else
    [_tipLabel setText:@"Tip: Swipe from the left edge to disconnect from your PC"];
#endif
    
    [_tipLabel sizeToFit];
    _tipLabel.textColor = [UIColor whiteColor];
    _tipLabel.textAlignment = NSTextAlignmentCenter;
    _tipLabel.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height * 0.9);
    
    _streamMan = [[StreamManager alloc] initWithConfig:self.streamConfig
                                            renderView:_streamView
                                   connectionCallbacks:self];
    _gpStreamQueue = [[NSOperationQueue alloc] init];
    _gpStreamQueue.maxConcurrentOperationCount = 1;
    [_gpStreamQueue addOperation:_streamMan];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationWillResignActive:)
                                                 name:UIApplicationWillResignActiveNotification
                                               object:nil];
    
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(applicationDidBecomeActive:)
                                                 name: UIApplicationDidBecomeActiveNotification
                                               object: nil];
    
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(applicationDidEnterBackground:)
                                                 name: UIApplicationDidEnterBackgroundNotification
                                               object: nil];

#if 0
    // FIXME: This doesn't work reliably on iPad for some reason. Showing and hiding the keyboard
    // several times in a row will not correctly restore the state of the UIScrollView.
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(keyboardWillShow:)
                                                 name: UIKeyboardWillShowNotification
                                               object: nil];
    
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(keyboardWillHide:)
                                                 name: UIKeyboardWillHideNotification
                                               object: nil];
#endif
    
    // Only enable scroll and zoom in absolute touch mode
    if (_settings.absoluteTouchMode) {
        _scrollView = [[UIScrollView alloc] initWithFrame:self.view.frame];
#if !TARGET_OS_TV
        [_scrollView.panGestureRecognizer setMinimumNumberOfTouches:2];
#endif
        [_scrollView setShowsHorizontalScrollIndicator:NO];
        [_scrollView setShowsVerticalScrollIndicator:NO];
        [_scrollView setDelegate:self];
        [_scrollView setMaximumZoomScale:10.0f];
        
        // Add StreamView inside a UIScrollView for absolute mode
        [_scrollView addSubview:_streamView];
        [self.view addSubview:_scrollView];
    }
    else {
        // Add StreamView directly in relative mode
        [self.view addSubview:_streamView];
    }
    
    [self.view addSubview:_stageLabel];
    [self.view addSubview:_spinner];
    [self.view addSubview:_tipLabel];

#if !TARGET_OS_TV
    // GameParks: a visible, always-present way out of the stream.
    // Upstream's exits are a left-edge swipe (whose tip label hides
    // as soon as the stream connects) and a gamepad button combo —
    // neither is discoverable for a first-time user. This button is
    // the obvious one-tap exit; it performs the same return as the
    // edge swipe. Positioned in viewWillLayoutSubviews.
    _exitButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_exitButton setTitle:@"✕ End Stream" forState:UIControlStateNormal];
    [_exitButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _exitButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    _exitButton.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    // A-32: pad to at least the 44 pt touch-target height.
    _exitButton.layer.cornerRadius = 22;
    _exitButton.contentEdgeInsets = UIEdgeInsetsMake(14, 16, 14, 16);
    [_exitButton addTarget:self action:@selector(exitButtonPressed) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_exitButton];

    // GameParks v2.11: the in-stream menu button — same pill chrome
    // as the exit button, added to this view (never to the stream
    // view), so it is not part of the virtual gamepad and stays
    // visible and tappable when the gamepad is hidden. Its touches
    // are handled by the button itself; nothing reaches the stream
    // view's input handlers. Positioned with the exit pill as a
    // centred pair in viewWillLayoutSubviews.
    _menuButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_menuButton setTitle:@"☰" forState:UIControlStateNormal];
    [_menuButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _menuButton.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _menuButton.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    _menuButton.layer.cornerRadius = 22;
    _menuButton.accessibilityLabel = @"Stream menu";
    [_menuButton addTarget:self action:@selector(menuButtonPressed) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_menuButton];

    // GameParks v2.18: the keyboard button — same pill chrome as
    // the menu button, third in the centred top row. One tap opens
    // the iPhone keyboard over the stream; typed text goes to the
    // PC. Like the menu pill it lives on this view, never on the
    // stream view, so it stays tappable with the gamepad hidden.
    _keyboardButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_keyboardButton setTitle:@"⌨" forState:UIControlStateNormal];
    [_keyboardButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _keyboardButton.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _keyboardButton.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    _keyboardButton.layer.cornerRadius = 22;
    _keyboardButton.accessibilityLabel = @"Open keyboard";
    [_keyboardButton addTarget:self action:@selector(keyboardButtonPressed) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_keyboardButton];

    // GameParks v2.59: the arrow tab — small and subtle at the
    // top-right, clear of the centred pills, the stats strip
    // text and the BACK/X/START row. Tap hides the three pills
    // (clean screen); tap again brings them back. The choice
    // persists across streams.
    _gpTopButtonsHidden = [[NSUserDefaults standardUserDefaults]
        boolForKey:@"GPTopButtonsHidden"];
    _gpTopToggleButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_gpTopToggleButton setTitle:(_gpTopButtonsHidden ? @"⌄" : @"⌃")
                        forState:UIControlStateNormal];
    [_gpTopToggleButton setTitleColor:[UIColor whiteColor]
                             forState:UIControlStateNormal];
    _gpTopToggleButton.titleLabel.font =
        [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    _gpTopToggleButton.backgroundColor =
        [[UIColor blackColor] colorWithAlphaComponent:0.45];
    _gpTopToggleButton.layer.cornerRadius = 13;
    _gpTopToggleButton.accessibilityLabel = _gpTopButtonsHidden
        ? @"Show stream buttons" : @"Hide stream buttons";
    [_gpTopToggleButton addTarget:self
                           action:@selector(gpTopTogglePressed)
                 forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_gpTopToggleButton];
    if (_gpTopButtonsHidden) {
        _menuButton.hidden = YES;
        _keyboardButton.hidden = YES;
        _exitButton.hidden = YES;
    }

    // GameParks v2.12: the stats strip — XStreaming's PerfPanel
    // horizontal style: translucent black at 0.7 panel opacity,
    // square corners, 10 pt white text, the row centred, 2 pt
    // padding. Hidden unless the stats overlay is on; its frame
    // is set in viewWillLayoutSubviews. It never takes touches.
    _statsStrip = [[UIView alloc] init];
    _statsStrip.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.5];
    _statsStrip.alpha = 0.7;
    _statsStrip.userInteractionEnabled = NO;
    _statsStrip.hidden = YES;
    _statsLabel = [[UILabel alloc] init];
    _statsLabel.font = [UIFont systemFontOfSize:10];
    _statsLabel.textColor = [UIColor whiteColor];
    _statsLabel.textAlignment = NSTextAlignmentCenter;
    // GameParks safe-a: the full-stats row (jitter, loss,
    // live bitrate, Dec/Ren added) is longer than the old
    // row — shrink to fit one line instead of truncating
    // the new figures away in portrait/narrow widths.
    _statsLabel.adjustsFontSizeToFitWidth = YES;
    _statsLabel.minimumScaleFactor = 0.55;
    _statsLabel.userInteractionEnabled = NO;
    [_statsStrip addSubview:_statsLabel];
    [self.view addSubview:_statsStrip];
#endif
}

- (void)exitButtonPressed {
    Log(LOG_I, @"User tapped End Stream button");

    // GameParks v2.16: End Stream means the session ends completely,
    // not just this phone's connection — so also end it on the host.
    // Only the deliberate exits (this button, the edge swipe and
    // the gamepad combo below) do this; backgrounding, the
    // inactivity timer and connection failures still disconnect
    // only, leaving the session resumable.
    [[GPSessionController sharedController] endSessionForConfig:self.streamConfig];
    // Review-11 B-L10: if the launch HTTP is still in flight,
    // the quit above can fire before the game starts; make
    // the manager quit it if the launch then succeeds.
    [self gpStopStreamAndQuitApp];

    [self returnToMainFrame];
}

// Review-11 B-L10: capture the launch generation now; the
// manager's stopped-launch quit runs only while no relaunch
// has bumped it.
- (void)gpStopStreamAndQuitApp {
    GPSessionController *session = [GPSessionController sharedController];
    NSUInteger generation = session.currentLaunchGeneration;
    _streamMan.gpQuitGuardBlock = ^BOOL{
        return session.currentLaunchGeneration == generation;
    };
    [_streamMan stopStreamAndQuitApp];
}

#if !TARGET_OS_TV
// GameParks v2.11: size the menu pill to the exit pill's 44 pt
// height with the same 16 pt side padding, by frame — reusing the
// exit pill's contentEdgeInsets would add a second instance of
// that property's deprecation warning to the build.
- (void)gpSizeMenuButton {
    [_menuButton sizeToFit];
    CGRect frame = _menuButton.frame;
    frame.size.height = 44;
    frame.size.width += 32;
    _menuButton.frame = frame;
    // GameParks v2.18: the keyboard pill is sized identically.
    [_keyboardButton sizeToFit];
    CGRect keyboardFrame = _keyboardButton.frame;
    keyboardFrame.size.height = 44;
    keyboardFrame.size.width += 32;
    _keyboardButton.frame = keyboardFrame;
}

// GameParks v2.18: the keyboard pill and the stream menu's Open
// Keyboard both land here in effect — show the iPhone keyboard
// over the stream (the same one the three-finger tap toggles).
- (void)keyboardButtonPressed {
    [_streamView showKeyboard];
}

// GameParks v2.59: hide/show the three top pills with a
// slide+fade. The arrow stays put and flips direction; the
// choice persists. Layout passes respect the hidden state
// (and never fight the animation — see viewWillLayoutSubviews).
- (void)gpTopTogglePressed {
    _gpTopButtonsHidden = !_gpTopButtonsHidden;
    [[NSUserDefaults standardUserDefaults] setBool:_gpTopButtonsHidden
                                            forKey:@"GPTopButtonsHidden"];
    [_gpTopToggleButton setTitle:(_gpTopButtonsHidden ? @"⌄" : @"⌃")
                        forState:UIControlStateNormal];
    _gpTopToggleButton.accessibilityLabel = _gpTopButtonsHidden
        ? @"Show stream buttons" : @"Hide stream buttons";
    NSArray<UIButton*>* pills = @[_menuButton, _keyboardButton, _exitButton];
    _gpTopButtonsAnimating = YES;
    if (_gpTopButtonsHidden) {
        [UIView animateWithDuration:0.25 delay:0
                            options:UIViewAnimationOptionCurveEaseIn
                         animations:^{
            for (UIButton* pill in pills) {
                pill.alpha = 0;
                pill.transform = CGAffineTransformMakeTranslation(0, -56);
            }
        } completion:^(BOOL finished) {
            self->_gpTopButtonsAnimating = NO;
            if (self->_gpTopButtonsHidden) {
                for (UIButton* pill in pills) {
                    pill.hidden = YES;
                }
            }
        }];
    } else {
        for (UIButton* pill in pills) {
            pill.hidden = NO;
            pill.alpha = 0;
            pill.transform = CGAffineTransformMakeTranslation(0, -56);
        }
        [UIView animateWithDuration:0.25 delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            for (UIButton* pill in pills) {
                pill.alpha = 1;
                pill.transform = CGAffineTransformIdentity;
            }
        } completion:^(BOOL finished) {
            self->_gpTopButtonsAnimating = NO;
            if (!self->_gpTopButtonsHidden) {
                for (UIButton* pill in pills) {
                    pill.hidden = NO;
                    pill.alpha = 1;
                    pill.transform = CGAffineTransformIdentity;
                }
            }
        }];
    }
}

- (void)menuButtonPressed {
    // Tapping the hamburger with the menu already open closes it.
    // Review-5: only the panel — dismissing whatever is presented
    // also dismissed a connection-failure alert, whose OK was
    // the exit from a dead stream.
    if ([self.presentedViewController isKindOfClass:[GPStreamPanelViewController class]]) {
        [self dismissViewControllerAnimated:YES completion:^{
            [self gpReleaseMenuInputSuspension];
            [[NSNotificationCenter defaultCenter]
                postNotificationName:GPStreamMenuDidDismissNotification
                              object:self];
        }];
        return;
    }
    if (self.presentedViewController != nil) {
        return;
    }
    GPStreamPanelViewController *panel = [[GPStreamPanelViewController alloc] init];
    panel.delegate = self;
    // Review-13 B-L17: the panel stages from the running
    // stream's config, not whatever settings say now.
    panel.runningWidth = self.streamConfig.width;
    panel.runningHeight = self.streamConfig.height;
    panel.runningBitrateKbps = self.streamConfig.bitRate;
    panel.runningFps = self.streamConfig.frameRate; // safe-a
    panel.modalPresentationStyle = UIModalPresentationOverFullScreen;
    panel.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    // Review-30: input-layer hook (see header).
    [[NSNotificationCenter defaultCenter]
        postNotificationName:GPStreamMenuWillPresentNotification
                      object:self];
    // Review-30: suspend stream input behind the modal
    // immediately (StreamView's own modal detection is
    // the backstop) and drop pointer lock so the mouse
    // can drive the panel.
    [_streamView gpSetInputSuspended:YES];
    if (@available(iOS 14.0, *)) {
        [self setNeedsUpdateOfPrefersPointerLocked];
    }
    [self presentViewController:panel animated:YES completion:nil];
}

// Review-30: the panel also dismisses itself (close
// button, Open Keyboard, Paste, Apply & restart) — those
// dismissals forward to the presenter, i.e. here, so this
// override is what releases the explicit suspension on
// those paths, before the dismissal completion runs
// (paste/keyboard/restart must land unsuspended). The
// explicit releases at the toggle-close / teardown /
// failure-alert sites stay as belt-and-braces; all are
// idempotent.
- (void)dismissViewControllerAnimated:(BOOL)flag
                           completion:(void (^)(void))completion {
    BOOL wasStreamMenu = [self.presentedViewController
        isKindOfClass:[GPStreamPanelViewController class]];
    [super dismissViewControllerAnimated:flag completion:^{
        if (wasStreamMenu) {
            [self gpReleaseMenuInputSuspension];
        }
        if (completion != nil) {
            completion();
        }
        // Review-31: whatever was up is gone — a queued
        // alert (clipboard/restart behind the panel, a
        // failure behind another alert) presents now.
        // After completion, so a paste/restart delegate
        // call that enqueues its own alert is included.
        [self gpDrainPendingStreamAlerts];
    }];
}

#pragma mark - GPStreamPanelDelegate (GameParks v2.11)

- (void)streamPanelDidChangeAspectMode:(NSInteger)mode {
    // The mode is already persisted by the panel (GPSettingsStore).
    // Apply it to the live renderer; updateDisplayLayerGeometry
    // stays the only writer of the layer's geometry. Before the
    // connection starts there is no renderer yet — the persisted
    // value is applied in connectionStarted instead.
    VideoDecoderRenderer *renderer = _streamView.videoRenderer;
    if (renderer != nil) {
        renderer.gpDisplayMode = (GPDisplayMode)mode;
        [renderer updateDisplayLayerGeometry];
    }
}

- (void)streamPanelDidChangeStatsOverlay:(BOOL)on {
    // The setting is already persisted by the panel. Drive the same
    // timer upstream's connectionStarted starts, live.
    if (on) {
        if (_statsUpdateTimer == nil) {
            _statsUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0f
                                                                 target:self
                                                               selector:@selector(updateStatsOverlay)
                                                               userInfo:nil
                                                                repeats:YES];
            [self updateStatsOverlay];
        }
        // GameParks v2.12: show the stats strip; the layout pass
        // moves the pill pair below it.
        _statsStrip.hidden = NO;
        [self.view setNeedsLayout];
    }
    else {
        [_statsUpdateTimer invalidate];
        _statsUpdateTimer = nil;
        [self updateOverlayText:nil];
        // GameParks v2.12: hide the stats strip; the layout pass
        // returns the pill pair to the top.
        _statsStrip.hidden = YES;
        [self.view setNeedsLayout];
    }
}

// GameParks safe-a: the panel's Live stats card reads the
// identical overlay text the strip shows — one source, so
// panel and strip can never disagree. Nil until the first
// complete stats window exists.
- (NSString *)streamPanelCurrentStatsText {
    return [_streamMan getStatsOverlayText];
}

- (void)streamPanelDidChangeOnScreenControls {
    // The new level is already persisted by the panel; re-apply it
    // to the live controls exactly as stream setup did.
    [_streamView gpApplyOnScreenControlsFromSettings:_controllerSupport];
}

- (void)streamPanelDidChangeControllerLayout:(NSInteger)layout {
    // The choice is already persisted by the panel; apply it to
    // the live on-screen controls, which redraw in place.
    [_streamView setOnScreenControllerLayout:layout];
}

- (void)streamPanelDidChangeControllerOpacity:(double)percent {
    // v2.59: already persisted by the panel; apply live so the
    // slider's effect is visible behind/after the panel.
    [_streamView setOnScreenControlsOpacityPercent:percent];
}

- (void)streamPanelDidChangeControllerSize:(double)percent {
    [_streamView setOnScreenControlsSizePercent:percent];
}

- (void)streamPanelDidChangeVibrationIntensity:(double)percent {
    // Safe-B: already persisted by the panel; re-apply
    // any held rumble at the new intensity.
    [_controllerSupport gpRefreshVibrationIntensity];
}

- (void)streamPanelRequestsKeyboard {
    // The panel has dismissed itself; open the keyboard over the
    // stream — the same one the ⌨ pill and the three-finger tap
    // bring up.
    [_streamView showKeyboard];
}

- (void)streamPanelRequestsPaste {
    // GameParks v2.25: type the iPhone clipboard into the host.
    // Reading the pasteboard may show iOS's paste-permission banner
    // the first time; that is the system asking, not an error.
    NSString *text = [UIPasteboard generalPasteboard].string;
    if (text.length == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Clipboard is empty"
                                                                       message:@"Copy something first, then tap Paste clipboard again."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        // Review-31: queued, not presented directly — a
        // direct present was dropped whenever anything
        // was already up or still dismissing.
        [self gpEnqueueStreamAlert:alert failure:NO];
        return;
    }
    // Audit-net V13: multiline/long clipboard confirms
    // first — newlines type Enter on the PC, which can
    // submit a form or run a command. No content preview
    // (it may be a secret); length/lines only.
    NSUInteger gpLines = [[text componentsSeparatedByString:@"\n"] count];
    if (gpLines <= 1 && text.length <= 200) {
        [_streamView pasteText:text];
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Paste clipboard to PC?"
        message:[NSString stringWithFormat:
            @"%lu characters, %lu lines. Pasting types Enter at each line break on the PC, which can submit forms or run commands. Choose \u201cPaste without Enter\u201d to send line breaks as spaces instead.",
            (unsigned long)text.length, (unsigned long)gpLines]
        preferredStyle:UIAlertControllerStyleAlert];
    StreamView *gpStreamView = _streamView;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Paste without Enter"
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            [gpStreamView pasteText:text withoutEnter:YES];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Paste"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            [gpStreamView pasteText:text];
        }]];
    [self gpEnqueueStreamAlert:alert failure:NO];
}

// v2.60 group C: Copy from PC — Apollo clipboard read
// over paired HTTPS, manual tap only. Stock Sunshine
// and missing permission are distinct, honest answers.
- (void)streamPanelRequestsCopyFromPC {
    TemporaryHost *host = [[GPSessionController sharedController]
        hostForConfig:self.streamConfig];
    if (host == nil) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"Couldn't copy from the PC"
            message:@"GameParks couldn't tell which PC this stream belongs to, so nothing was copied."
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK"
            style:UIAlertActionStyleDefault handler:nil]];
        [self gpEnqueueStreamAlert:alert failure:NO];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [[GPSessionController sharedController]
        fetchClipboardTextFromHost:host
        completion:^(GPClipboardResult result, NSString *text,
                     NSString *message) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf->_gpTornDown) {
            return;
        }
        UIAlertController *alert;
        if (result == GPClipboardResultSuccess && text.length > 0) {
            // Audit-net V5: local-only + 2-minute expiry,
            // not Universal-Clipboard-synced forever.
            [[UIPasteboard generalPasteboard]
                setItems:@[@{@"public.utf8-plain-text": text}]
                 options:@{
                    UIPasteboardOptionLocalOnly: @YES,
                    UIPasteboardOptionExpirationDate:
                        [NSDate dateWithTimeIntervalSinceNow:120],
                 }];
            alert = [UIAlertController
                alertControllerWithTitle:@"Copied from PC"
                message:[NSString stringWithFormat:
                    @"%lu characters are now on this phone's clipboard (this device only, expires in 2 minutes) — paste them anywhere.",
                    (unsigned long)text.length]
                preferredStyle:UIAlertControllerStyleAlert];
        } else {
            NSString *title = result == GPClipboardResultNotSupported
                ? @"Copy from PC isn't available"
                : result == GPClipboardResultNoPermission
                    ? @"Clipboard permission needed"
                    : result == GPClipboardResultEmpty
                        ? @"PC clipboard is empty"
                        : @"Couldn't copy from the PC";
            alert = [UIAlertController alertControllerWithTitle:title
                message:message ?: @"Nothing was copied."
                preferredStyle:UIAlertControllerStyleAlert];
        }
        [alert addAction:[UIAlertAction actionWithTitle:@"OK"
            style:UIAlertActionStyleDefault handler:nil]];
        [strongSelf gpEnqueueStreamAlert:alert failure:NO];
    }];
}

// v2.60 group C: the in-stream Power menu. Sleep /
// shutdown / restart run through the PC's own Sunshine
// power entries (detached apps the user created) or
// Apollo server commands the host advertised; stock
// Sunshine with neither gets setup steps, not a fake
// button. Every action confirms first and says the
// session ends.
- (void)streamPanelRequestsPower {
    if (_gpTornDown || _gpStreamFailed || _gpPowerActionInFlight) {
        return;
    }
    TemporaryHost *host = [[GPSessionController sharedController]
        hostForConfig:self.streamConfig];
    NSArray<NSString *> *kinds = host != nil
        ? [GPGroupCBridge powerAppKindsWithHost:host] : @[];
    NSArray<TemporaryApp *> *apps = host != nil
        ? [GPGroupCBridge powerAppsWithHost:host] : @[];
    NSArray<NSString *> *commands = host.gpServerCommands ?: @[];
    BOOL canServerCmd = host.gpApolloPermission != nil
        && (host.gpApolloPermission.unsignedIntValue & 0x100000) != 0;

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"Power"
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSUInteger i = 0; i < kinds.count && i < apps.count; i++) {
        NSString *kind = kinds[i];
        TemporaryApp *app = apps[i];
        [sheet addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"%@ PC", kind]
            style:[kind isEqualToString:@"Shut down"]
                ? UIAlertActionStyleDestructive
                : UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                [weakSelf gpConfirmPowerApp:app kind:kind host:host];
            }]];
    }
    if (canServerCmd) {
        for (NSUInteger i = 0; i < commands.count && i <= 255; i++) {
            NSString *name = commands[i];
            if (name.length == 0) {
                continue; // index alignment kept; nothing to label
            }
            [sheet addAction:[UIAlertAction
                actionWithTitle:name
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    [weakSelf gpConfirmServerCommand:name
                                                 index:(uint8_t)i];
                }]];
        }
    }
    if (sheet.actions.count == 0) {
        sheet.message = commands.count > 0 && !canServerCmd
            ? @"This Apollo PC advertises server commands, but hasn't given this phone server-command permission. Grant it in Apollo's web UI on the PC, under this device's permissions."
            : @"Sunshine has no built-in sleep, shutdown or restart button. To add one: in Sunshine's web UI on the PC, add an application named e.g. “Sleep PC” (or “Shutdown PC” / “Restart PC”), set it to run detached, with the PC's sleep/shutdown/restart command. It then appears here by itself.";
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect =
        CGRectMake(CGRectGetMidX(self.view.bounds),
                   CGRectGetMidY(self.view.bounds), 1, 1);
    [self gpEnqueueStreamAlert:sheet failure:NO];
}

- (void)gpConfirmPowerApp:(TemporaryApp *)app
                     kind:(NSString *)kind
                     host:(TemporaryHost *)host {
    if (_gpTornDown || _gpPowerActionInFlight || host == nil) {
        return;
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:
            [NSString stringWithFormat:@"%@ the PC?", kind]
        message:[NSString stringWithFormat:
            @"This ends this stream and your game session, then runs the “%@” entry in Sunshine on the PC. Unsaved work on the PC may be lost.",
            app.name.length > 0 ? app.name : kind]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:kind
        style:[kind isEqualToString:@"Shut down"]
            ? UIAlertActionStyleDestructive
            : UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            // Audit-net P3: entry must still be the same
            // power entry (id + name + kind) at execute.
            NSArray<NSString *> *gpKinds =
                [GPGroupCBridge powerAppKindsWithHost:host];
            NSArray<TemporaryApp *> *gpApps =
                [GPGroupCBridge powerAppsWithHost:host];
            BOOL gpStillSame = NO;
            for (NSUInteger i = 0; i < gpKinds.count && i < gpApps.count; i++) {
                if ([gpApps[i].id isEqualToString:app.id]
                    && [gpApps[i].name isEqualToString:app.name]
                    && [gpKinds[i] isEqualToString:kind]) {
                    gpStillSame = YES;
                    break;
                }
            }
            if (!gpStillSame) {
                UIAlertController *changed = [UIAlertController
                    alertControllerWithTitle:@"Power entry changed"
                    message:@"The power entry changed since you confirmed, so nothing was run. Open Power again and check."
                    preferredStyle:UIAlertControllerStyleAlert];
                [changed addAction:[UIAlertAction actionWithTitle:@"OK"
                    style:UIAlertActionStyleDefault handler:nil]];
                [weakSelf gpEnqueueStreamAlert:changed failure:NO];
                return;
            }
            [weakSelf gpRunPowerApp:app host:host];
        }]];
    [self gpEnqueueStreamAlert:alert failure:NO];
}

// Quit the running session first (launching a different
// app over a live session is refused by the host), then
// swap this screen for the Connecting screen launching
// the power entry — the restart swap's shape.
- (void)gpRunPowerApp:(TemporaryApp *)powerApp
                 host:(TemporaryHost *)host {
    if (_gpTornDown || _gpPowerActionInFlight) {
        return;
    }
    _gpPowerActionInFlight = YES;
    GPSessionController *session = [GPSessionController sharedController];
    TemporaryApp *running = [session runningAppForHost:host];
    __weak typeof(self) weakSelf = self;
    void (^launch)(void) = ^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        UINavigationController *nav = strongSelf.navigationController;
        NSMutableArray *stack = [nav.viewControllers mutableCopy];
        NSUInteger index = [stack indexOfObject:strongSelf];
        if (index == NSNotFound) {
            strongSelf->_gpPowerActionInFlight = NO;
            return;
        }
        powerApp.host = host;
        UIViewController *connecting = [GPGroupCBridge
            connectingViewControllerWithHost:host app:powerApp];
        [strongSelf->_statsUpdateTimer invalidate];
        strongSelf->_statsUpdateTimer = nil;
        if (strongSelf->_inactivityTimer != nil) {
            [strongSelf->_inactivityTimer invalidate];
            strongSelf->_inactivityTimer = nil;
        }
        stack[index] = connecting;
        [nav setViewControllers:stack animated:NO];
    };
    if (running != nil && ![running.id isEqualToString:powerApp.id]) {
        running.host = host;
        [session quitApp:running onHost:host
              completion:^(BOOL success) {
            StreamFrameViewController *strongSelf = weakSelf;
            if (strongSelf == nil) {
                return;
            }
            if (success) {
                launch();
            } else {
                strongSelf->_gpPowerActionInFlight = NO;
                UIAlertController *alert = [UIAlertController
                    alertControllerWithTitle:@"Couldn't end the session"
                    message:@"The running game couldn't be quit, so the power action wasn't sent. End the stream first, then use Power on the PC page."
                    preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                    style:UIAlertActionStyleDefault handler:nil]];
                [strongSelf gpEnqueueStreamAlert:alert failure:NO];
            }
        }];
    } else {
        launch();
    }
}

- (void)gpConfirmServerCommand:(NSString *)name index:(uint8_t)index {
    if (_gpTornDown || _gpPowerActionInFlight) {
        return;
    }
    BOOL powerLike = [GPGroupCBridge isPowerCommandName:name];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:
            [NSString stringWithFormat:@"Run “%@” on the PC?", name]
        message:powerLike
            ? @"This sends the command to the PC and ends this stream session. Unsaved work on the PC may be lost."
            : @"This sends the command to the PC. Apollo gives no confirmation back, so GameParks can only tell you it was sent."
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Run"
        style:powerLike ? UIAlertActionStyleDestructive
                        : UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) {
            [weakSelf gpRunServerCommand:name index:index
                                powerLike:powerLike];
        }]];
    [self gpEnqueueStreamAlert:alert failure:NO];
}

- (void)gpRunServerCommand:(NSString *)name
                     index:(uint8_t)index
                 powerLike:(BOOL)powerLike {
    if (_gpTornDown || _gpPowerActionInFlight) {
        return;
    }
    // Audit-net P3: permission must still hold at execute
    // time; audit R-21: the index was captured when the
    // sheet was built and the advertised list may have
    // refreshed since, so the confirmed command is
    // re-resolved by name against the live list and
    // refused unless it matches unambiguously. The
    // command that runs is always the confirmed name
    // under a still-valid permission.
    TemporaryHost *liveHost = [[GPSessionController sharedController]
        hostForConfig:self.streamConfig];
    NSArray<NSString *> *liveCommands = liveHost.gpServerCommands ?: @[];
    BOOL gpPermitted = liveHost.gpApolloPermission != nil
        && (liveHost.gpApolloPermission.unsignedIntValue & 0x100000) != 0;
    if (!gpPermitted) {
        UIAlertController *changed = [UIAlertController
            alertControllerWithTitle:@"Command changed"
            message:@"The command or its permission changed since you confirmed, so nothing was sent. Open Power again and check."
            preferredStyle:UIAlertControllerStyleAlert];
        [changed addAction:[UIAlertAction actionWithTitle:@"OK"
            style:UIAlertActionStyleDefault handler:nil]];
        [self gpEnqueueStreamAlert:changed failure:NO];
        return;
    }
    if (index >= liveCommands.count
        || ![liveCommands[index] isEqualToString:name]) {
        NSUInteger found = NSNotFound;
        NSUInteger matches = 0;
        for (NSUInteger i = 0; i < liveCommands.count && i <= 255; i++) {
            if ([liveCommands[i] isEqualToString:name]) {
                found = i;
                matches++;
            }
        }
        if (matches != 1) {
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"Command list changed"
                message:@"The PC's server-command list changed since this menu opened, so nothing was run. Open the Power menu again to see the current commands."
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                style:UIAlertActionStyleDefault handler:nil]];
            [self gpEnqueueStreamAlert:alert failure:NO];
            return;
        }
        index = (uint8_t)found;
    }
    if (powerLike) {
        _gpPowerActionInFlight = YES;
    }
    int result = LiSendExecServerCmd(index);
    if (result != 0) {
        _gpPowerActionInFlight = NO;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"Couldn't send the command"
            message:result == LI_ERR_UNSUPPORTED
                ? @"This PC's server software doesn't accept server commands."
                : @"The command couldn't be sent — the stream connection may have dropped. Nothing was run on the PC."
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK"
            style:UIAlertActionStyleDefault handler:nil]];
        [self gpEnqueueStreamAlert:alert failure:NO];
        return;
    }
    if (powerLike) {
        // Give the reliable control message a beat to
        // land, then leave — the PC is going away and
        // the termination is expected (flag above).
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            StreamFrameViewController *strongSelf = weakSelf;
            if (strongSelf != nil && !strongSelf->_gpTornDown
                && strongSelf.navigationController.topViewController
                    == strongSelf) {
                [strongSelf returnToMainFrame];
            }
        });
    } else {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"Command sent"
            message:[NSString stringWithFormat:
                @"“%@” was sent to the PC. Apollo doesn't report back whether it ran.", name]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK"
            style:UIAlertActionStyleDefault handler:nil]];
        [self gpEnqueueStreamAlert:alert failure:NO];
    }
}

// Review-9 B-L4: YES only when the swap actually happened, so
// the panel moves the stats bitrate after a confirmed restart.
// GameParks v2.60: touchpad mode applies live. The setting
// is already persisted by the panel; swap the handler +
// controls in the stream view and move the stream view in
// or out of the absolute-mode zoom scroll view to match.
- (void)streamPanelDidChangeTouchMode:(BOOL)absolute {
    _settings.absoluteTouchMode = absolute;
    [_streamView gpSetAbsoluteTouchMode:absolute
                      controllerSupport:_controllerSupport];
    if (absolute && _scrollView == nil) {
        _scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
        [_scrollView.panGestureRecognizer setMinimumNumberOfTouches:2];
        [_scrollView setShowsHorizontalScrollIndicator:NO];
        [_scrollView setShowsVerticalScrollIndicator:NO];
        [_scrollView setDelegate:self];
        [_scrollView setMaximumZoomScale:10.0f];
        _scrollView.contentSize = self.view.bounds.size;
        [self.view insertSubview:_scrollView belowSubview:_stageLabel];
        [_scrollView addSubview:_streamView];
        _streamView.frame = self.view.bounds;
    } else if (!absolute && _scrollView != nil) {
        _scrollView.zoomScale = 1.0;
        [self.view insertSubview:_streamView belowSubview:_stageLabel];
        _streamView.frame = self.view.bounds;
        [_scrollView removeFromSuperview];
        _scrollView = nil;
    }
    [self.view setNeedsLayout];
}

// GameParks v2.60: position editor over the live stream.
// The editor overlay takes every touch and input suspends
// behind it (explicitly here, modal detection as backstop),
// so dragging sends no game input. Save persists positions
// (in OnScreenControls) and makes the shown layout current;
// Cancel restores layout + level from settings. The level
// segment only chooses which arrangement is edited — it
// never rewrites the controls-level setting.
- (void)streamPanelRequestsPositionEditor {
    if (_gpTornDown || _gpStreamFailed
        || self.presentedViewController != nil) {
        return;
    }
    if (_scrollView != nil) {
        // Editor coords are screen coords: unzoom AND
        // unpan, or a panned absolute-mode view offsets
        // every drag from the artwork under the finger.
        _scrollView.zoomScale = 1.0;
        _scrollView.contentOffset = CGPointZero;
    }
    [self.view endEditing:YES]; // keyboard must not cover the editor
    GPPositionEditorViewController *editor =
        [[GPPositionEditorViewController alloc] init];
    editor.standalonePreview = NO;
    // v2.60 group C: edit the layout this stream is
    // actually using (per-game override when present).
    NSNumber *perGameLayout = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"GPActiveStreamLayout"];
    NSInteger layout = [perGameLayout isKindOfClass:[NSNumber class]]
        ? perGameLayout.integerValue
        : [[NSUserDefaults standardUserDefaults]
            integerForKey:@"GPControllerLayout"];
    editor.initialLayout = MIN(MAX(layout, 0), 1);
    // Audit R-04: the effective layout at editor open —
    // Save only writes a layout the user actually
    // changed, instead of pinning the unchanged
    // (possibly global) layout into a per-game override.
    NSInteger initialEditorLayout = editor.initialLayout;
    NSInteger level = [_streamView gpOnScreenControlsLevelRaw];
    editor.initialLevel = (level == 2 || level == 3) ? level : 3;
    __weak StreamFrameViewController *weakSelf = self;
    editor.gpBeginEditing = ^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        [strongSelf->_streamView gpBeginPositionEditing];
    };
    editor.gpEndEditing = ^(BOOL save) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        [strongSelf->_streamView gpEndPositionEditingSave:save];
    };
    editor.gpResetEditing = ^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        [strongSelf->_streamView gpResetPositionEditing];
    };
    editor.gpApplyLayoutLevel = ^(NSInteger editorLayout, NSInteger editorLevel) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        [strongSelf->_streamView gpApplyEditorLayout:editorLayout level:editorLevel];
    };
    editor.gpHitGroup = ^NSString *(CGPoint point) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return nil;
        return [strongSelf->_streamView gpPositionGroupAtPoint:point];
    };
    editor.gpMoveGroup = ^CGPoint(NSString *group, CGPoint delta) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return CGPointZero;
        return [strongSelf->_streamView gpMovePositionGroup:group byDelta:delta];
    };
    editor.gpGroupCenter = ^CGPoint(NSString *group) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) return CGPointZero;
        return [strongSelf->_streamView gpPositionGroupCenter:group];
    };
    editor.gpFinished = ^(BOOL saved, NSInteger editorLayout) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if (saved) {
            // v2.60 group C: per-game layout absorbs the
            // choice; otherwise the global, as before.
            // Audit R-04: only when the layout segment
            // actually changed — moving controls alone
            // must not pin the effective layout.
            if (MIN(MAX(editorLayout, 0), 1) != initialEditorLayout
                && ![GPGroupCBridge updateActivePerGameLayout:
                    MIN(MAX(editorLayout, 0), 1)]) {
                [[NSUserDefaults standardUserDefaults]
                    setInteger:MIN(MAX(editorLayout, 0), 1)
                        forKey:@"GPControllerLayout"];
            }
            [strongSelf->_streamView
                setOnScreenControllerLayout:MIN(MAX(editorLayout, 0), 1)];
        } else {
            NSNumber *perGameLayout = [[NSUserDefaults standardUserDefaults]
                objectForKey:@"GPActiveStreamLayout"];
            NSInteger stored = [perGameLayout isKindOfClass:[NSNumber class]]
                ? perGameLayout.integerValue
                : [[NSUserDefaults standardUserDefaults]
                    integerForKey:@"GPControllerLayout"];
            [strongSelf->_streamView
                setOnScreenControllerLayout:MIN(MAX(stored, 0), 1)];
        }
        // Restore the stream's real level (absolute/Auto/Off
        // included); the rebuild applies saved positions or
        // drops the cancelled working copy.
        [strongSelf->_streamView
            gpApplyOnScreenControlsFromSettings:strongSelf->_controllerSupport];
        [strongSelf gpReleaseMenuInputSuspension];
        [[NSNotificationCenter defaultCenter]
            postNotificationName:GPStreamMenuDidDismissNotification
                          object:strongSelf];
    };
    editor.modalPresentationStyle = UIModalPresentationOverFullScreen;
    editor.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [[NSNotificationCenter defaultCenter]
        postNotificationName:GPStreamMenuWillPresentNotification
                      object:self];
    [_streamView gpSetInputSuspended:YES];
    if (@available(iOS 14.0, *)) {
        [self setNeedsUpdateOfPrefersPointerLocked];
    }
    [self presentViewController:editor animated:YES completion:nil];
}

- (BOOL)streamPanelRequestsStreamRestart {
    // The panel has already saved the new resolution/bitrate to the
    // settings store. Rebuild a stream screen for the same host/app
    // through the session's launch path (its configuration is built
    // from the current settings), then swap it into this screen's
    // place in the stack. Being removed from the stack stops this
    // stream (willMoveToParentViewController:), the game keeps
    // running on the host, and the new stream manager resumes it at
    // the new settings. The stats session and the session's
    // stream-active flag belong to the navigation flow, which only
    // closes them when the stack pops to the root — a swap does not.
    UIViewController *newStream = [[GPSessionController sharedController] streamViewControllerForRestartOfConfig:self.streamConfig];
    if (newStream == nil) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn't restart the stream"
                                                                       message:@"Your new settings are saved and will apply next time you launch. To use them now, end the stream and launch the game again."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        // Review-31: queued (see streamPanelRequestsPaste).
        [self gpEnqueueStreamAlert:alert failure:NO];
        return NO;
    }
    UINavigationController *nav = self.navigationController;
    NSMutableArray<UIViewController *> *stack = [nav.viewControllers mutableCopy];
    NSUInteger index = [stack indexOfObject:self];
    // Review-4 A-L8: bail BEFORE invalidating the timers — if
    // this screen is not in the stack, the restart cannot
    // proceed and the live stream must keep its stats timer.
    if (index == NSNotFound) {
        return NO; // Review-9 B-L4
    }
    // The repeating stats timer retains this controller; the normal
    // exit path invalidates it in returnToMainFrame, so do the same
    // here before being removed from the stack.
    [self gpInvalidateStreamTimers]; // Audit M12
    stack[index] = newStream;
    [nav setViewControllers:stack animated:NO];
    return YES; // Review-9 B-L4
}
#endif

#if !TARGET_OS_TV
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];

    // GameParks: the navigation controller's interactive pop gesture
    // also claims the left edge and would pop back to the connecting
    // screen instead of ending the stream. Disable it while the
    // stream screen is on top so upstream's left-edge exit swipe is
    // the only edge gesture in play.
    // A-33: save the prior value; another screen may have disabled
    // the gesture for its own reasons.
    _gpSavedPopGestureEnabled = self.navigationController.interactivePopGestureRecognizer.enabled;
    // Review-30: claim through the owner token (captures
    // the pre-stream value only when unowned, so a restart
    // successor doesn't record the predecessor's NO as the
    // value to restore).
    [self gpClaimStreamChrome];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];

    // Review-30: only an actual departure (pop / stack
    // swap) releases the chrome, and only via the owner
    // token — a modal (stream menu) covering this screen
    // must not restore the pop gesture or idle timer, and
    // a predecessor disappearing after its successor
    // claimed the chrome must not restore anything.
    // A-33's saved value lives in gpPreStreamPopGestureEnabled.
    if (self.isMovingFromParentViewController || self.isBeingDismissed) {
        [self gpReleaseStreamChrome];
    }
}

// GameParks: this screen is pushed from a portrait app, so the view
// (and everything sized from it in viewDidLoad — the stream view, the
// centred labels) starts out with a portrait frame and only gets its
// landscape bounds when the interface rotates. Upstream never sees
// this because it is landscape-only from launch. Re-assert every
// frame against the current bounds on each layout pass so the stream
// fills the screen after rotation.
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];

    CGRect bounds = self.view.bounds;
    BOOL sizeChanged = !CGSizeEqualToSize(bounds.size, _gpLastLayoutSize);
    // A-97: the zoom/contentSize reset below was written for the
    // portrait->landscape transition; detect that orientation-class
    // change specifically, not any size change.
    BOOL orientationClassChanged = sizeChanged && !CGSizeEqualToSize(_gpLastLayoutSize, CGSizeZero)
        && ((_gpLastLayoutSize.width > _gpLastLayoutSize.height) != (bounds.size.width > bounds.size.height));
    _gpLastLayoutSize = bounds.size;
    if (_streamView != nil) {
        // A-97: don't fight a user's pinch-zoom with a frame write.
        if (!(_scrollView != nil && _scrollView.zoomScale != 1.0)) {
            _streamView.frame = bounds;
        }
    }
    if (_scrollView != nil) {
        _scrollView.frame = bounds;
        if (orientationClassChanged) {
            // GameParks: in absolute-touch mode the stream view lives
            // inside this scroll view, which was also created with the
            // pre-rotation portrait frame. Refit its content to the
            // real bounds on a size change so the (now full-size)
            // stream view isn't rendered small through a stale
            // content size or zoom. (GameParks seeds absolute touch
            // mode off, so this branch is defensive.)
            _scrollView.contentSize = bounds.size;
            _scrollView.zoomScale = 1.0;
        }
    }
    _stageLabel.center = CGPointMake(bounds.size.width / 2, bounds.size.height / 2);
    _spinner.center = CGPointMake(bounds.size.width / 2, bounds.size.height / 2 - _stageLabel.frame.size.height - _spinner.frame.size.height);
    _tipLabel.center = CGPointMake(bounds.size.width / 2, bounds.size.height * 0.9);
    if (_exitButton != nil) {
        // A-32: re-size only when the bounds size actually changed.
        if (sizeChanged) {
            [_exitButton sizeToFit];
            [self gpSizeMenuButton];
        }
        // GameParks v2.12: while the stats overlay is on, the
        // stats strip owns the top of the screen and the pill pair
        // sits directly below it; with stats off the pair returns
        // to the top. Strip visibility follows the stats timer —
        // the same condition connectionStatusUpdate uses to give
        // the stats precedence over the connection warnings.
        CGFloat pairY = self.view.safeAreaInsets.top + 6;
        if (_statsStrip != nil) {
            BOOL statsOn = (_statsUpdateTimer != nil);
            _statsStrip.hidden = !statsOn;
            if (statsOn) {
                CGFloat stripHeight = ceilf(_statsLabel.font.lineHeight) + 4;
                _statsStrip.frame = CGRectMake(0, 0, bounds.size.width, stripHeight);
                _statsLabel.frame = CGRectInset(_statsStrip.bounds, 2, 2);
                // Pills below the strip AND the safe area,
                // never overlapping the stats text.
                pairY = MAX(stripHeight + 6,
                            self.view.safeAreaInsets.top + 6);
            }
        }
        // GameParks v2.11: the exit and menu pills sit as one
        // centred row, menu on the left. v2.18 adds the keyboard
        // pill between them.
        CGFloat pairGap = 8;
        // Audit R-16: sizes from bounds, positions via
        // center — frame reads/writes under the hide
        // animation's transform corrupted pill geometry
        // when a layout pass landed mid-animation. While
        // animating, leave the pills to the animation;
        // the completion + next layout settle them.
        CGFloat menuW = _menuButton.bounds.size.width;
        CGFloat keyboardW = _keyboardButton.bounds.size.width;
        CGFloat exitW = _exitButton.bounds.size.width;
        CGFloat pairWidth = menuW + pairGap + keyboardW + pairGap + exitW;
        if (!_gpTopButtonsAnimating) {
            CGFloat startX = (bounds.size.width - pairWidth) / 2;
            CGFloat centerY = pairY + 22;
            _menuButton.center = CGPointMake(
                startX + menuW / 2, centerY);
            _keyboardButton.center = CGPointMake(
                startX + menuW + pairGap + keyboardW / 2, centerY);
            _exitButton.center = CGPointMake(
                startX + menuW + pairGap + keyboardW + pairGap
                    + exitW / 2, centerY);
        }
        // v2.59: arrow tab on the pills' row, top-right, clear
        // of the centred pills and the stats text. Only its
        // own small frame takes touches.
        if (_gpTopToggleButton != nil) {
            CGFloat arrowWidth = 48;
            CGFloat arrowHeight = 26;
            CGFloat rightInset = MAX(self.view.safeAreaInsets.right, 12);
            _gpTopToggleButton.frame = CGRectMake(
                bounds.size.width - rightInset - arrowWidth,
                pairY + (44 - arrowHeight) / 2,
                arrowWidth, arrowHeight);
            // Respect the persisted hidden state across layout
            // passes/rotation, without fighting the toggle
            // animation's alpha/transform.
            if (!_gpTopButtonsAnimating) {
                _menuButton.hidden = _gpTopButtonsHidden;
                _keyboardButton.hidden = _gpTopButtonsHidden;
                _exitButton.hidden = _gpTopButtonsHidden;
                if (!_gpTopButtonsHidden) {
                    _menuButton.alpha = 1;
                    _keyboardButton.alpha = 1;
                    _exitButton.alpha = 1;
                }
            }
        }
    }
}
#endif

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return _streamView;
}

- (void)willMoveToParentViewController:(UIViewController *)parent {
    // Only cleanup when we're being destroyed
    if (parent == nil) {
        _gpTornDown = YES; // Review-4 A-M7
        // Review-31: teardown-imminent FIRST — before any
        // gpReleaseMenuInputSuspension a late dismissal
        // completion could still attempt (itself suppressed
        // by _gpTornDown) and before gpTeardown/cleanup, so
        // no resume can replay/flush held or momentary input
        // into the dying stream.
        [_streamView gpSetTeardownImminent:YES];
        [_gpPendingStreamAlerts removeAllObjects]; // Review-31
        // Review-31: cleanup FIRST, and no suspension
        // release at all on this path. The old order
        // released the menu suspension before teardown —
        // a resume, flushing pending momentary input and
        // replaying held mouse/keys/pads into the session
        // that was being torn down. The successor cannot
        // inherit a suspended gate either way: cleanup
        // closes the gate (clearing its suspension without
        // replaying) and a successor's claim resets it.
        // gpReleaseMenuInputSuspension is also suppressed
        // once _gpTornDown is set, so a late dismissal
        // completion cannot replay either.
        [_streamView gpTeardown]; // Review-13 A6
        [_controllerSupport cleanup];
        // Review-30: resign the keyboard field with the
        // stream. After cleanup, so textFieldDidEndEditing
        // cannot flush toolbar-key releases ahead of the
        // mouse teardown (Review-23 ordering); it still
        // resets isInputingText and clears keysDown.
        // Scoped to this view — never the window, whose
        // first responder may already be the successor's.
        [self.view endEditing:YES];
        // Review-30: owner-token release (restart swap:
        // the successor keeps the idle timer disabled).
        [self gpReleaseStreamChrome];
        [_streamMan stopStream];
        [self gpInvalidateStreamTimers]; // Audit M12
        [[NSNotificationCenter defaultCenter] removeObserver:self];
    }
}

#if 0
- (void)keyboardWillShow:(NSNotification *)notification {
    _keyboardSize = [[[notification userInfo] objectForKey:UIKeyboardFrameBeginUserInfoKey] CGRectValue].size;

    [UIView animateWithDuration:0.3 animations:^{
        CGRect frame = self->_scrollView.frame;
        frame.size.height -= self->_keyboardSize.height;
        self->_scrollView.frame = frame;
    }];
}

-(void)keyboardWillHide:(NSNotification *)notification {
    // NOTE: UIKeyboardFrameEndUserInfoKey returns a different keyboard size
    // than UIKeyboardFrameBeginUserInfoKey, so it's unsuitable for use here
    // to undo the changes made by keyboardWillShow.
    
    [UIView animateWithDuration:0.3 animations:^{
        CGRect frame = self->_scrollView.frame;
        frame.size.height += self->_keyboardSize.height;
        self->_scrollView.frame = frame;
    }];
}
#endif

- (void)updateStatsOverlay {
    NSString* overlayText = [self->_streamMan getStatsOverlayText];
    
    dispatch_async(dispatch_get_main_queue(), ^{
#if TARGET_OS_TV
        [self updateOverlayText:overlayText];
#else
        // GameParks v2.12: the stats row renders in the top stats
        // strip, not the connection-warning overlay.
        // Audit R-13: nil after a row was shown means the
        // window went stale (stall) — say so instead of
        // leaving healthy figures frozen on screen.
        if (overlayText != nil) {
            self->_statsLabel.text = overlayText;
        } else if (self->_statsLabel.text.length > 0) {
            self->_statsLabel.text = @"FPS: 0 · no frames arriving";
        }
#endif
    });
}

- (void)updateOverlayText:(NSString*)text {
    if (_overlayView == nil) {
        _overlayView = [[UITextView alloc] init];
#if !TARGET_OS_TV
        [_overlayView setEditable:NO];
#endif
        [_overlayView setUserInteractionEnabled:NO];
        [_overlayView setSelectable:NO];
        [_overlayView setScrollEnabled:NO];
        
        // HACK: If not using stats overlay, center the text
        if (_statsUpdateTimer == nil) {
            [_overlayView setTextAlignment:NSTextAlignmentCenter];
        }
        
        [_overlayView setTextColor:[UIColor lightGrayColor]];
        [_overlayView setBackgroundColor:[UIColor blackColor]];
#if TARGET_OS_TV
        [_overlayView setFont:[UIFont systemFontOfSize:24]];
#else
        // GameParks v2.11: the overlay is a small chip in the
        // design's tokens — panel-toned, Manrope, rounded — instead
        // of upstream's centred grey block. It also carries the
        // connection warnings, which read fine in the same chip.
        [_overlayView setFont:[UIFont fontWithName:@"Manrope-SemiBold" size:12] ?: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]];
        [_overlayView setTextColor:[UIColor whiteColor]];
        [_overlayView setBackgroundColor:[[UIColor colorWithRed:16.0/255 green:19.0/255 blue:29.0/255 alpha:1.0] colorWithAlphaComponent:0.78]];
        _overlayView.layer.cornerRadius = 8;
        _overlayView.clipsToBounds = YES;
        [_overlayView setTextContainerInset:UIEdgeInsetsMake(6, 8, 6, 8)];
        if (_statsUpdateTimer != nil) {
            [_overlayView setTextAlignment:NSTextAlignmentLeft];
        }
#endif
#if TARGET_OS_TV
        [_overlayView setAlpha:0.5];
#else
        // GameParks v2.11: the chip's translucency lives in its
        // background colour; the text stays fully legible.
        [_overlayView setAlpha:1.0];
#endif
        [self.view addSubview:_overlayView];
    }
    
    if (text != nil) {
        // We set our bounds to the maximum width in order to work around a bug where
        // sizeToFit interacts badly with the UITextView's line breaks, causing the
        // width to get smaller and smaller each time as more line breaks are inserted.
        [_overlayView setBounds:CGRectMake(self.view.frame.origin.x,
                                           _overlayView.frame.origin.y,
                                           self.view.frame.size.width,
                                           _overlayView.frame.size.height)];
        [_overlayView setText:text];
        [_overlayView sizeToFit];
#if TARGET_OS_TV
        [_overlayView setCenter:CGPointMake(self.view.frame.size.width / 2, _overlayView.frame.size.height / 2)];
#else
        // GameParks v2.11: top-left corner, below the centred
        // chrome pills, instead of upstream's top-centre.
        [_overlayView setFrame:CGRectMake(self.view.safeAreaInsets.left + 8,
                                          self.view.safeAreaInsets.top + 56,
                                          _overlayView.frame.size.width,
                                          _overlayView.frame.size.height)];
#endif
        [_overlayView setHidden:NO];
    }
    else {
        [_overlayView setHidden:YES];
    }
}

// Audit M12: one invalidation point for every stream timer.
- (void)gpInvalidateStreamTimers {
    [_statsUpdateTimer invalidate];
    _statsUpdateTimer = nil;
    [_gpHistoryTimer invalidate];
    _gpHistoryTimer = nil;
    _gpHistorySamplingStarted = NO;
    if (_inactivityTimer != nil) {
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }
}

// Audit M4: bounded auto-reconnect. A transient drop
// after a connection that had started retries up to 3
// times (1.5 s / 3 s / 6 s) by swapping in a fresh stream
// screen through the same restart path the panel uses —
// the host session resumes, stats/idle state carry over
// like a restart, and a 30 s stable connection resets
// the budget so a flapping link cannot loop forever.
// Graceful/protected/frame-conversion endings, power
// actions, modals, background and launch failures stay
// manual, exactly as before.
- (BOOL)gpCanAutoReconnect {
    return !_gpTornDown && !_gpStreamFailed
        && !_gpPowerActionInFlight && !_gpReconnectScheduled
        && self.gpReconnectAttempt < 3
        && [UIApplication sharedApplication].applicationState
            == UIApplicationStateActive
        && self.presentedViewController == nil
        && self.navigationController != nil;
}

- (void)gpScheduleAutoReconnect {
    _gpReconnectScheduled = YES;
    NSInteger attempt = self.gpReconnectAttempt + 1;
    [self gpInvalidateStreamTimers];
    _stageLabel.text = [NSString stringWithFormat:
        @"Connection lost — reconnecting (%ld/3)…", (long)attempt];
    [_stageLabel sizeToFit];
    _stageLabel.center = CGPointMake(self.view.frame.size.width / 2,
                                     _stageLabel.center.y);
    _stageLabel.hidden = NO;
    [_spinner startAnimating];
    NSTimeInterval delay = attempt == 1 ? 1.5 : (attempt == 2 ? 3.0 : 6.0);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf->_gpTornDown
            || strongSelf->_gpPowerActionInFlight
            || strongSelf->_gpStreamFailed
            || [UIApplication sharedApplication].applicationState
                != UIApplicationStateActive
            || strongSelf.presentedViewController != nil) {
            return;
        }
        UIViewController *newStream = [[GPSessionController sharedController]
            streamViewControllerForRestartOfConfig:strongSelf.streamConfig];
        UINavigationController *nav = strongSelf.navigationController;
        NSMutableArray<UIViewController *> *stack =
            [nav.viewControllers mutableCopy];
        NSUInteger index = [stack indexOfObject:strongSelf];
        if (newStream == nil || index == NSNotFound) {
            // Fall back to the manual failure path.
            [[GPStats shared] endSession];
            [strongSelf gpReleaseIdleTimer];
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"Connection Error"
                message:@"The connection was lost and couldn't be restarted automatically. Launch the game again to reconnect."
                preferredStyle:UIAlertControllerStyleAlert];
            __weak typeof(strongSelf) alertSelf = strongSelf;
            [alert addAction:[UIAlertAction
                actionWithTitle:@"OK" style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    [alertSelf returnToMainFrame];
                }]];
            [strongSelf gpPresentFailureAlert:alert];
            return;
        }
        if ([newStream isKindOfClass:[StreamFrameViewController class]]) {
            ((StreamFrameViewController *)newStream).gpReconnectAttempt =
                attempt;
        }
        stack[index] = newStream;
        [nav setViewControllers:stack animated:NO];
    });
}

- (void) returnToMainFrame {
    _gpTornDown = YES; // Review-4 A-M7
    // Review-31: teardown-imminent FIRST — before the modal
    // dismissal below, whose completion calls
    // gpReleaseMenuInputSuspension (itself suppressed by
    // _gpTornDown), so no resume can replay/flush held or
    // momentary input into the session being left.
    [_streamView gpSetTeardownImminent:YES];
    [_gpPendingStreamAlerts removeAllObjects]; // Review-31
    // Review-31: no menu-suspension release here. It used
    // to run first, before the modal dismissal and pop —
    // a resume replaying held/pending input into the
    // session being left, whose cleanup only runs when
    // the pop removes this screen. _gpTornDown now
    // suppresses the release in the dismissal completion
    // below as well; cleanup/claim clears the gate's
    // suspension without replaying (see willMove).
#if !TARGET_OS_TV
    // GameParks v2.11: if the in-stream menu is open, it leaves
    // with the stream — popping while a modal is still presented
    // would strand the panel over the root screens.
    if (self.presentedViewController != nil) {
        BOOL wasStreamMenu = [self.presentedViewController
            isKindOfClass:[GPStreamPanelViewController class]];
        [self dismissViewControllerAnimated:NO completion:nil];
        if (wasStreamMenu) {
            [[NSNotificationCenter defaultCenter]
                postNotificationName:GPStreamMenuDidDismissNotification
                              object:self];
        }
    }
#endif
    // Reset display mode back to default
    [self updatePreferredDisplayMode:NO];

    [self gpInvalidateStreamTimers]; // Audit M12

    [self.navigationController popToRootViewControllerAnimated:YES];
}

// This will fire if the user opens control center or gets a low battery message
- (void)applicationWillResignActive:(NSNotification *)notification {
    if (_inactivityTimer != nil) {
        [_inactivityTimer invalidate];
    }
    
#if !TARGET_OS_TV
    // Terminate the stream if the app is inactive for 60 seconds
    Log(LOG_I, @"Starting inactivity termination timer");
    _inactivityTimer = [NSTimer scheduledTimerWithTimeInterval:60
                                                      target:self
                                                    selector:@selector(inactiveTimerExpired:)
                                                    userInfo:nil
                                                     repeats:NO];
    _inactivityTimer.tolerance = 5.0; // Audit L1
#endif
}

- (void)inactiveTimerExpired:(NSTimer*)timer {
    Log(LOG_I, @"Terminating stream after inactivity");

    [self returnToMainFrame];
    
    _inactivityTimer = nil;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    // Stop the background timer, since we're foregrounded again
    if (_inactivityTimer != nil) {
        Log(LOG_I, @"Stopping inactivity timer after becoming active again");
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }
}

// Audit L9 (accepted): backgrounding disconnects
// immediately — iOS suspends the app, the host session
// stays resumable, and holding a stream alive in the
// background would burn host/battery for nothing.
// Foreground return relaunches manually; transient
// foreground drops are M4's auto-reconnect.
// This fires when the home button is pressed
- (void)applicationDidEnterBackground:(UIApplication *)application {
    Log(LOG_I, @"Terminating stream immediately for backgrounding");

    if (_inactivityTimer != nil) {
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }
    
    [self returnToMainFrame];
}

#if !TARGET_OS_TV
// Review-30: begin-vet the exit swipe (no translation
// threshold yet — that is the action's full check).
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == _exitSwipeRecognizer) {
        return [_streamView gpShouldAllowEdgeExitSwipeBegin:gestureRecognizer];
    }
    return YES;
}
#endif

- (void)edgeSwiped:(UIScreenEdgePanGestureRecognizer *)recognizer {
    // Review-31: consume the swipe's touch on every active
    // recognizer state, BEFORE the guard/exit decision
    // below — whether the guard passes (leaving, not
    // gameplay) or fails on translation/velocity, the
    // touch must not also move/click the mouse or press
    // an OSC control.
    if (recognizer.state == UIGestureRecognizerStateBegan
        || recognizer.state == UIGestureRecognizerStateChanged
        || recognizer.state == UIGestureRecognizerStateEnded
        || recognizer.state == UIGestureRecognizerStateFailed
        || recognizer.state == UIGestureRecognizerStateCancelled) {
        [_streamView gpConsumeEdgeExitSwipeTouch:recognizer];
    }
    // Review-30: exit only mid-swipe, once the full guard
    // passes (deliberate rightward translation included);
    // a swipe that fails it keeps streaming, and the
    // recognizer is disabled first so Changed cannot
    // re-fire the exit.
    if (recognizer.state != UIGestureRecognizerStateChanged
        || ![_streamView gpShouldAllowEdgeExitSwipe:recognizer]) {
        return;
    }
    recognizer.enabled = NO;
    Log(LOG_I, @"User swiped to end stream");

    // GameParks v2.16: the edge swipe is the same deliberate exit as
    // the End Stream button, so it ends the host session too.
    [[GPSessionController sharedController] endSessionForConfig:self.streamConfig];
    [self gpStopStreamAndQuitApp]; // Review-11 B-L10

    [self returnToMainFrame];
}

// Review-3 B5: failure alerts must not present on a controller
// that already presents the stream panel (UIKit drops the alert).
// Review-31: they go through the pending-alert queue instead
// of dismissing whatever is up — dismissing an existing
// alert threw away its message (and a clipboard/restart
// alert queued behind it). The queue still dismisses the
// stream panel for a failure alert, and waits behind any
// other alert; enqueueing also sets _gpStreamFailed, so the
// panel dismissal no longer releases the input suspension
// into the dead stream.
- (void)gpPresentFailureAlert:(UIAlertController *)alert {
    [self gpEnqueueStreamAlert:alert failure:YES];
}

- (void) connectionStarted {
    Log(LOG_I, @"Connection started");
    dispatch_async(dispatch_get_main_queue(), ^{
        // Review-4 A-M7: the user may have left while this block
        // queued — restarting the stats timer (or announcing
        // controllers) for a dead screen leaks it.
        if (self->_gpTornDown || self.parentViewController == nil) {
            return;
        }
        // Round-30: the stream actually connected, so the
        // pending stats session starts counting now (a
        // restart swap reconnecting is a no-op in GPStats).
        [[GPStats shared] confirmPendingSession];
        // GameParks v2.60: sample stream quality for the
        // Stats session history, whether or not the stats
        // overlay is showing. Weak self: the timer never
        // retains this screen and stops itself after
        // teardown (a restart swap's new screen starts its
        // own). GPStats drops samples with no session live.
        self->_gpConnectionStartedOnce = YES; // Audit M4
        if (self.gpReconnectAttempt > 0) {
            // 30 s stable = budget reset (Audit M4).
            __weak typeof(self) stableSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         30 * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                StreamFrameViewController *strongStable = stableSelf;
                if (strongStable != nil && !strongStable->_gpTornDown) {
                    strongStable.gpReconnectAttempt = 0;
                }
            });
        }
        if (!self->_gpHistorySamplingStarted) {
            self->_gpHistorySamplingStarted = YES;
            __weak typeof(self) weakSelf = self;
            self->_gpHistoryTimer = [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES block:^(NSTimer *timer) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf == nil || strongSelf->_gpTornDown) {
                    [timer invalidate];
                    return;
                }
                double rttMs = -1, fps = -1;
                if ([strongSelf->_streamMan gpGetStreamSampleRttMs:&rttMs fps:&fps]) {
                    [[GPStats shared] recordStreamSampleRttMs:rttMs fps:fps];
                }
            }];
            self->_gpHistoryTimer.tolerance = 1.0; // Audit L1
        }
        // Leave the spinner spinning until it's obscured by
        // the first frame of video.
        self->_stageLabel.hidden = YES;
        self->_tipLabel.hidden = YES;
        
        [self->_streamView showOnScreenControls];

        // Review-15 A2: connectionEstablished already replays
        // held mouse/keys through the gate; the extra
        // gpResendHeldMouseButtons here replayed them a second
        // time. (Replay is idempotent now, but the duplicate
        // call is gone rather than relying on that.)
#if !TARGET_OS_TV
        // Review-22 A1: retained cursor position first, so the
        // held mouse/keys connectionEstablished replays land
        // at the retained spot, not the host's old cursor spot.
        [self->_streamView gpSyncPendingCursorPosition];
#endif
        [self->_controllerSupport connectionEstablished];
#if !TARGET_OS_TV
        [self->_streamView gpSyncPendingPenDowns]; // Review-19 A2
        [self->_streamView gpSyncPendingPositions]; // Review-20 A1
#endif

#if !TARGET_OS_TV
        // GameParks v2.11: apply the persisted display aspect mode
        // to the renderer that now exists. The mode's only other
        // writer is the in-stream menu, live.
        VideoDecoderRenderer *renderer = self->_streamView.videoRenderer;
        if (renderer != nil) {
            // Review-3 B8: clamp to the known GPDisplayMode range.
            // v2.70: same one-time Fit correction as
            // GPSettingsStore.displayAspectMode (this
            // direct key read bypasses the Swift getter).
            // Fit (0) is the default; only a 21:9 left
            // by the v2.69 forced restore is reset.
            NSUserDefaults *gpAspectDefaults =
                [NSUserDefaults standardUserDefaults];
            if (![gpAspectDefaults boolForKey:@"GPAspectFitCorrectionV270"]) {
                [gpAspectDefaults setBool:YES
                                   forKey:@"GPAspectFitCorrectionV270"];
                if ([gpAspectDefaults boolForKey:@"GPAspectRestoreV268"] &&
                    ![gpAspectDefaults boolForKey:@"GPAspectExplicitChoiceV270"] &&
                    [gpAspectDefaults integerForKey:@"GPDisplayAspectMode"] == 5) {
                    [gpAspectDefaults setInteger:0
                                          forKey:@"GPDisplayAspectMode"];
                }
            }
            NSInteger gpAspect = [gpAspectDefaults integerForKey:@"GPDisplayAspectMode"];
            renderer.gpDisplayMode = (GPDisplayMode)MIN(MAX(gpAspect, 0), 5);
            [renderer updateDisplayLayerGeometry];
        }
#endif

        // GameParks v2.11: read the stats setting fresh rather than
        // from the viewDidLoad snapshot — the in-stream menu can
        // change it before the connection finishes starting, and the
        // snapshot would override the user's choice.
        if ([[[DataManager alloc] init] getSettings].statsOverlay) {
            // Review-3 B1: the panel may already have started the
            // timer; a second one would orphan the first (repeating,
            // retaining this controller) with no way to invalidate it.
            if (self->_statsUpdateTimer == nil) {
            self->_statsUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0f
                                                                       target:self
                                                                     selector:@selector(updateStatsOverlay)
                                                                     userInfo:nil
                                                                      repeats:YES];
            self->_statsUpdateTimer.tolerance = 0.2; // Audit L1
            }
            // GameParks v2.12: show the stats strip; the layout
            // pass moves the pill pair below it. (The strip is
            // iOS-only chrome; on tvOS it is nil and this is a
            // no-op.)
            self->_statsStrip.hidden = NO;
            [self.view setNeedsLayout];
        }
    });
}

- (void)connectionTerminated:(int)errorCode {
    Log(LOG_I, @"Connection terminated: %d", errorCode);
    unsigned int portFlags = LiGetPortFlagsFromTerminationErrorCode(errorCode);

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_gpTornDown) {
            return;
        }
        // Audit M4: transient drop after a started
        // connection retries bounded, before any failure
        // state is recorded. Graceful/protected/frame-
        // conversion endings are not transient.
        if (self->_gpConnectionStartedOnce
            && errorCode != ML_ERROR_GRACEFUL_TERMINATION
            && errorCode != ML_ERROR_PROTECTED_CONTENT
            && errorCode != ML_ERROR_FRAME_CONVERSION
            && [self gpCanAutoReconnect]) {
            [self gpScheduleAutoReconnect];
            return;
        }
        [self gpInvalidateStreamTimers]; // Audit M12
        [[GPStats shared] endSession];
        if (self->_gpPowerActionInFlight) {
            return;
        }
        [self gpReleaseIdleTimer];
        if (errorCode == ML_ERROR_GRACEFUL_TERMINATION) {
            [self returnToMainFrame];
            return;
        }
        // Audit L2: connectivity test off the failure path
        // (it blocked this callback synchronously, and ran
        // even for graceful/power endings).
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(
                           DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            unsigned int portTestResults =
                LiTestClientConnectivity(CONN_TEST_SERVER, 443, portFlags);
            dispatch_async(dispatch_get_main_queue(), ^{
                StreamFrameViewController *strongSelf = weakSelf;
                if (strongSelf == nil || strongSelf->_gpTornDown
                    || strongSelf->_gpStreamFailed) {
                    return;
                }
                [strongSelf gpPresentTerminationAlertForError:errorCode
                                                    portFlags:portFlags
                                              portTestResults:portTestResults];
            });
        });
    });

    [_streamMan stopStream];
}

// Audit L2: the alert half of connectionTerminated:,
// presented once the async connectivity test answers.
- (void)gpPresentTerminationAlertForError:(int)errorCode
                                portFlags:(unsigned int)portFlags
                          portTestResults:(unsigned int)portTestResults {
        NSString* title;
        NSString* message;
        
        if (portTestResults != ML_TEST_RESULT_INCONCLUSIVE && portTestResults != 0) {
            title = @"Connection Error";
            message = @"Your device's network connection is blocking GameParks. Streaming may not work while connected to this network.";
        }
        else {
            switch (errorCode) {
                case ML_ERROR_GRACEFUL_TERMINATION:
                    [self returnToMainFrame];
                    return;
                    
                case ML_ERROR_NO_VIDEO_TRAFFIC:
                    title = @"Connection Error";
                    message = @"No video received from host.";
                    if (portFlags != 0) {
                        char failingPorts[256];
                        LiStringifyPortFlags(portFlags, "\n", failingPorts, sizeof(failingPorts));
                        message = [message stringByAppendingString:[NSString stringWithFormat:@"\n\nCheck your firewall and port forwarding rules for port(s):\n%s", failingPorts]];
                    }
                    break;
                    
                case ML_ERROR_NO_VIDEO_FRAME:
                    title = @"Connection Error";
                    message = @"Your network connection isn't performing well. Reduce your video bitrate setting or try a faster connection.";
                    break;
                    
                case ML_ERROR_UNEXPECTED_EARLY_TERMINATION:
                case ML_ERROR_PROTECTED_CONTENT:
                    title = @"Connection Error";
                    message = @"Something went wrong on your host PC when starting the stream.\n\nMake sure you don't have any DRM-protected content open on your host PC. You can also try restarting your host PC.\n\nIf the issue persists, try reinstalling your GPU drivers and GeForce Experience.";
                    break;
                    
                case ML_ERROR_FRAME_CONVERSION:
                    title = @"Connection Error";
                    message = @"The host PC reported a fatal video encoding error.\n\nTry disabling HDR mode, changing the streaming resolution, or changing your host PC's display resolution.";
                    break;
                    
                default:
                {
                    NSString* errorString;
                    if (abs(errorCode) > 1000) {
                        // We'll assume large errors are hex values
                        errorString = [NSString stringWithFormat:@"%08X", (uint32_t)errorCode];
                    }
                    else {
                        // Smaller values will just be printed as decimal (probably errno.h values)
                        errorString = [NSString stringWithFormat:@"%d", errorCode];
                    }
                    
                    title = @"Connection Terminated";
                    message = [NSString stringWithFormat: @"The connection was terminated\n\nError code: %@", errorString];
                    break;
                }
            }
        }
        
        UIAlertController* conTermAlert = [UIAlertController alertControllerWithTitle:title
                                                                              message:message
                                                                       preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:conTermAlert];
        // Review-32: weak capture — the pending-alert queue
        // (an ivar of this screen) retains the alert, so a
        // handler retaining self closed a retain cycle for
        // as long as the alert sat queued. If this screen
        // is already gone when OK is tapped there is
        // nothing left to return from.
        __weak typeof(self) weakSelf = self;
        [conTermAlert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [weakSelf returnToMainFrame];
        }]];
        [self gpPresentFailureAlert:conTermAlert];
}

- (void) stageStarting:(const char*)stageName {
    Log(LOG_I, @"Starting %s", stageName);
    // Review-30: copy the name now — the caller's buffer
    // is not guaranteed to outlive the async block — and
    // drop the update entirely after teardown.
    NSString *stage = stageName != NULL
        ? [NSString stringWithUTF8String:stageName] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_gpTornDown) {
            return;
        }
        NSString* lowerCase = [NSString stringWithFormat:@"%@ in progress...", stage];
        NSString* titleCase = [[[lowerCase substringToIndex:1] uppercaseString] stringByAppendingString:[lowerCase substringFromIndex:1]];
        [self->_stageLabel setText:titleCase];
        [self->_stageLabel sizeToFit];
        self->_stageLabel.center = CGPointMake(self.view.frame.size.width / 2, self->_stageLabel.center.y);
    });
}

- (void) stageComplete:(const char*)stageName {
}

- (void) stageFailed:(const char*)stageName withError:(int)errorCode portTestFlags:(int)portTestFlags {
    Log(LOG_I, @"Stage %s failed: %d", stageName != NULL ? stageName : "", errorCode);
    // Review-32: copy the name now, as stageStarting
    // already does — the caller's buffer is not
    // guaranteed to outlive the async block below, which
    // read stageName after the hop (use-after-free if
    // the connection machinery freed/reused it meanwhile).
    NSString *stage = stageName != NULL
        ? [NSString stringWithUTF8String:stageName] : @"";

    // Audit L2: test runs async below, not blocking here.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_gpTornDown) {
            return; // Review-5: see connectionTerminated:
        }
        // Audit M4: a stage failure DURING a reconnect
        // attempt (not a first launch, no port flags =
        // not a firewall/auth-shaped failure) retries
        // within the same bound.
        if (self.gpReconnectAttempt > 0 && portTestFlags == 0
            && [self gpCanAutoReconnect]) {
            [self gpScheduleAutoReconnect];
            return;
        }
        [self gpInvalidateStreamTimers]; // Audit M12
        // Review-31: end the stats session at the failure,
        // not after the alert dwell (see
        // connectionTerminated:). A merely pending session
        // records nothing.
        [[GPStats shared] endSession];
        if (self->_gpPowerActionInFlight) {
            return; // v2.60 group C: see connectionTerminated:
        }
        // Allow the display to go to sleep now (Review-30:
        // only if this screen still owns the chrome).
        [self gpReleaseIdleTimer];

        NSString* baseMessage = [NSString stringWithFormat:@"%@ failed with error %d", stage, errorCode];
        if (portTestFlags != 0) {
            char failingPorts[256];
            LiStringifyPortFlags(portTestFlags, "\n", failingPorts, sizeof(failingPorts));
            baseMessage = [baseMessage stringByAppendingString:[NSString stringWithFormat:@"\n\nCheck your firewall and port forwarding rules for port(s):\n%s", failingPorts]];
        }
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(
                           DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            unsigned int portTestResults =
                LiTestClientConnectivity(CONN_TEST_SERVER, 443, portTestFlags);
            dispatch_async(dispatch_get_main_queue(), ^{
                StreamFrameViewController *strongSelf = weakSelf;
                if (strongSelf == nil || strongSelf->_gpTornDown
                    || strongSelf->_gpStreamFailed) {
                    return;
                }
                NSString* message = baseMessage;
                if (portTestResults != ML_TEST_RESULT_INCONCLUSIVE && portTestResults != 0) {
                    message = [message stringByAppendingString:@"\n\nYour device's network connection is blocking GameParks. Streaming may not work while connected to this network."];
                }
        
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Connection Failed"
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:alert];
        __weak typeof(strongSelf) alertSelf = strongSelf;
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [alertSelf returnToMainFrame];
        }]];
        [strongSelf gpPresentFailureAlert:alert];
            });
        });
    });

    [_streamMan stopStream];
}

- (void) launchFailed:(NSString*)message {
    Log(LOG_I, @"Launch failed: %@", message);

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_gpTornDown) {
            return; // Review-5: see connectionTerminated:
        }
        [self gpInvalidateStreamTimers]; // Audit M12
        [[GPStats shared] endSession];
        // Allow the display to go to sleep now (Review-30:
        // only if this screen still owns the chrome).
        [self gpReleaseIdleTimer];

        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Connection Error"
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:alert];
        __weak typeof(self) weakSelf = self; // Review-32: see connectionTerminated:
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [weakSelf returnToMainFrame];
        }]];
        [self gpPresentFailureAlert:alert];
    });
}

- (void)rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor {
    Log(LOG_D, @"Rumble on gamepad %d: %04x %04x", controllerNumber, lowFreqMotor, highFreqMotor); // Audit L3
    
    [_controllerSupport rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
}

- (void) rumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTrigger rightTrigger:(uint16_t)rightTrigger {
    Log(LOG_D, @"Trigger rumble on gamepad %d: %04x %04x", controllerNumber, leftTrigger, rightTrigger); // Audit L3
    
    [_controllerSupport rumbleTriggers:controllerNumber leftTrigger:leftTrigger rightTrigger:rightTrigger];
}

- (void) setMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz {
    Log(LOG_I, @"Set motion state on gamepad %d: %02x %u Hz", controllerNumber, motionType, reportRateHz);
    
    [_controllerSupport setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
}

- (void) setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b {
    Log(LOG_I, @"Set controller LED on gamepad %d: l%02x%02x%02x", controllerNumber, r, g, b);
    
    [_controllerSupport setControllerLed:controllerNumber r:r g:g b:b];
}

- (void)connectionStatusUpdate:(int)status {
    Log(LOG_W, @"Connection status update: %d", status);

    dispatch_async(dispatch_get_main_queue(), ^{
        // Review-30: read the stats timer on the main
        // thread that owns/invalidates it (this callback
        // arrives off-main), and drop late updates after
        // teardown. The stats overlay takes precedence
        // over these warnings.
        if (self->_gpTornDown || self->_statsUpdateTimer != nil) {
            return;
        }
        switch (status) {
            case CONN_STATUS_OKAY:
                [self updateOverlayText:nil];
                break;
                
            case CONN_STATUS_POOR:
                if (self->_streamConfig.bitRate > 5000) {
                    [self updateOverlayText:@"Slow connection to PC\nReduce your bitrate"];
                }
                else {
                    [self updateOverlayText:@"Poor connection to PC"];
                }
                break;
        }
    });
}

- (void) updatePreferredDisplayMode:(BOOL)streamActive {
#if TARGET_OS_TV
    if (@available(tvOS 11.2, *)) {
        UIWindow* window = [[[UIApplication sharedApplication] delegate] window];
        AVDisplayManager* displayManager = [window avDisplayManager];
        
        // This logic comes from Kodi and MrMC
        if (streamActive) {
            int dynamicRange;
            
            if (LiGetCurrentHostDisplayHdrMode()) {
                dynamicRange = 2; // HDR10
            }
            else {
                dynamicRange = 0; // SDR
            }
            
            AVDisplayCriteria* displayCriteria = [[AVDisplayCriteria alloc] initWithRefreshRate:[_settings.framerate floatValue]
                                                                              videoDynamicRange:dynamicRange];
            displayManager.preferredDisplayCriteria = displayCriteria;
        }
        else {
            // Switch back to the default display mode
            displayManager.preferredDisplayCriteria = nil;
        }
    }
#endif
}

- (void) setHdrMode:(bool)enabled {
    Log(LOG_I, @"HDR is now: %s", enabled ? "active" : "inactive");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_gpTornDown) {
            return; // Review-30: late callback, dead screen
        }
        [self updatePreferredDisplayMode:YES];
    });
}

- (void) videoContentShown {
    // Review-30: UIKit work on main, dropped after teardown.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_gpTornDown) {
            return;
        }
        [self->_spinner stopAnimating];
        [self.view setBackgroundColor:[UIColor blackColor]];
    });
}

- (void)didReceiveMemoryWarning
{
    [super didReceiveMemoryWarning];
    // Audit M8: shed the decoded box-art cache under
    // memory pressure instead of holding ~24 MB through
    // the stream.
    [GPGroupCBridge shedBoxArtCache];
}

- (void)gamepadPresenceChanged {
#if !TARGET_OS_TV
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

- (void)mousePresenceChanged {
#if !TARGET_OS_TV
    if (@available(iOS 14.0, *)) {
        [self setNeedsUpdateOfPrefersPointerLocked];
    }
#endif
}

- (void) streamExitRequested {
    Log(LOG_I, @"Gamepad combo requested stream exit");

    // The gamepad combo is the same deliberate exit as the
    // End Stream button and the edge swipe, so it ends the
    // host session too (not the game process itself).
    [[GPSessionController sharedController] endSessionForConfig:self.streamConfig];
    [self gpStopStreamAndQuitApp]; // Review-11 B-L10

    [self returnToMainFrame];
}

- (void)userInteractionBegan {
    // Disable hiding home bar when user is interacting.
    // iOS will force it to be shown anyway, but it will
    // also discard our edges deferring system gestures unless
    // we willingly give up home bar hiding preference.
    _userIsInteracting = YES;
#if !TARGET_OS_TV
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

- (void)userInteractionEnded {
    // Enable home bar hiding again if conditions allow
    _userIsInteracting = NO;
#if !TARGET_OS_TV
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

#if !TARGET_OS_TV
// Require a confirmation when streaming to activate a system gesture
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    return UIRectEdgeAll;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    if ([_controllerSupport getConnectedGamepadCount] > 0 &&
        [_streamView getCurrentOscState] == OnScreenControlsLevelOff &&
        _userIsInteracting == NO) {
        // Autohide the home bar when a gamepad is connected
        // and the on-screen controls are disabled. We can't
        // do this all the time because any touch on the display
        // will cause the home indicator to reappear, and our
        // preferredScreenEdgesDeferringSystemGestures will also
        // be suppressed (leading to possible errant exits of the
        // stream).
        return YES;
    }
    
    return NO;
}

- (BOOL)shouldAutorotate {
    return YES;
}

// Audit M6: dealloc backstop — timers/observers/chrome
// released even if willMove never ran.
- (void)dealloc {
    [_statsUpdateTimer invalidate];
    [_gpHistoryTimer invalidate];
    [_inactivityTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (gpStreamChromeOwner == self) {
        gpStreamChromeOwner = nil;
        [UIApplication sharedApplication].idleTimerDisabled = NO;
    }
}

- (BOOL)prefersPointerLocked {
    // Pointer lock breaks the UIKit mouse APIs, which is a problem because
    // GCMouse is horribly broken on iOS 14.0 for certain mice. Only lock
    // the cursor if there is a GCMouse present.
    // Review-30: never while a modal (stream menu, alert)
    // is up — the mouse must drive the panel instead.
    return [GCMouse mice].count > 0
        && self.presentedViewController == nil;
}
#endif

@end
