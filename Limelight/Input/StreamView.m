//
//  StreamView.m
//  Moonlight
//
//  Created by Cameron Gutman on 10/19/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamView.h"
#include <Limelight.h>
#import "DataManager.h"
#import "VideoDecoderRenderer.h"
#import "ControllerSupport.h"
#import "KeyboardSupport.h"
#import "RelativeTouchHandler.h"
#import "AbsoluteTouchHandler.h"
#import "KeyboardInputField.h"
#include <stdatomic.h>
#import <objc/runtime.h>

static const double X1_MOUSE_SPEED_DIVISOR = 2.5;

@interface StreamView ()
// Review-30: private helpers used before their definitions.
- (void)sendLowLevelEvent:(struct KeyEvent)event;
- (void)gpDispatchToolbarMomentary:(short)keyCode;
- (void)gpDispatchToolbarMomentary:(short)keyCode cancelPaste:(BOOL)cancelPaste;
- (void)gpDispatchToolbarMomentary:(short)keyCode modifier:(char)modifier cancelPaste:(BOOL)cancelPaste;
- (void)gpDispatchTypedText:(NSString *)inputText;
- (void)gpDispatchTypedText:(NSString *)inputText cancelPaste:(BOOL)cancelPaste;
- (void)sendLowLevelEvent:(struct KeyEvent)event
               generation:(NSUInteger)gpGeneration
              arrivalTime:(NSTimeInterval)arrivalTime
              cancelPaste:(BOOL)cancelPaste;
- (void)gpReseedIndirectShadowIfNeeded;
- (void)gpFlushPendingMomentary;
- (void)gpCheckModalPresentation;
// v2.60 PC keyboard (defined below, used in showKeyboard).
- (UIView*)gpPcKeyboardView;
- (void)gpKeyboardTypeChanged:(UISegmentedControl*)sender;
- (void)gpPcKeyboardResetState;
@end

// Review-4 A-L4: keystroke dispatch runs on one serial queue
// shared by every StreamView, stamped with a session generation
// bumped at each setupStreamView:. The old concurrent global
// queue could reorder paste/typing, and queued keystrokes (the
// blocks do not retain the view) could bleed into the next
// session after this one ended.
static dispatch_queue_t gpKeyQueueStorage;
static _Atomic NSUInteger gpKeyGenerationStorage;
// Review-30: paste cancellation + keyboard-focus generation.
static _Atomic NSUInteger gpPasteGenerationStorage;
static _Atomic NSUInteger gpKeyboardGenerationStorage;
// Review-31: momentary key-queue work (typed/toolbar/
// key-command/Return) queued before a modal suspension
// must not land after the panel closes; suspension bumps
// this and queued blocks abort. Live work after resume
// captures the new value.
static _Atomic NSUInteger gpMomentaryGenerationStorage;


// Review-6: press/release EVERY modifier keycode the mask names.
// A KeyEvent carries one modifierKeycode, so a combined chord
// (Shift+Control+arrow from the special-key commands) physically
// pressed only the last modifier; the mask reached the host but
// games polling the other modifier's key state never saw it.
// Review-25: downs are bound to the gate generation the
// keystroke was queued in (see GPInputGate); NO when a
// swap/close in the gap rejected one, so the caller does
// not press the main key into the new session either.
// Releases are unconditional cleanup.
static BOOL gpSendModifierKeys(char modifier, int action, NSUInteger gpGateGeneration) {
    struct { char bit; short keycode; } keys[] = {
        { MODIFIER_SHIFT, 0x10 },
        { MODIFIER_CTRL, 0x11 },
        { MODIFIER_ALT, 0x12 },
        { MODIFIER_META, 0x5B },
    };
    if (action == KEY_ACTION_DOWN) {
        for (int i = 0; i < 4; i++) {
            if (modifier & keys[i].bit) {
                if (![GPInputGate gpKey:keys[i].keycode down:YES modifier:modifier
                    nonNormalized:NO source:@"typed-modifier"
                    onlyIfGeneration:gpGateGeneration]) { // Review-14 A-F1/F7
                    return NO;
                }
            }
        }
    } else {
        for (int i = 3; i >= 0; i--) {
            if (modifier & keys[i].bit) {
                [GPInputGate gpKey:keys[i].keycode down:NO modifier:modifier
                    nonNormalized:NO source:@"typed-modifier"]; // Review-14 A-F1/F7
            }
        }
    }
    return YES;
}

@implementation StreamView {
    OnScreenControls* onScreenControls;
    
    KeyboardInputField* keyInputField;
    // Phone/PC toolbar item sets, swapped on toggle so the
    // shortcut row (Win/Esc/Tab/Shift/Ctrl/Alt/Del) returns
    // when switching back to Phone.
    NSArray* _gpPhoneToolbarItems;
    NSArray* _gpPcToolbarItems;
    BOOL isInputingText;
    NSMutableSet* keysDown;
    
    float streamAspectRatio;
    
    // iOS 13.4 mouse support
    NSInteger lastMouseButtonMask;
    float lastMouseX;
    float lastMouseY;
    // Review-29: discrete and continuous recognizers each
    // own a baseline + unsent residual. The shared baseline
    // let one recognizer's gesture corrupt the other's
    // delta, and resetting it at gesture end discarded
    // sub-click / sub-unit slow-scroll residuals (and any
    // amount over the per-event clamp). Baselines reset
    // per gesture; residuals carry across gestures.
    CGPoint _gpDiscreteScrollBaseline;
    CGPoint _gpDiscreteScrollResidual; // points
    CGPoint _gpContinuousScrollBaseline;
    CGPoint _gpContinuousScrollResidual; // high-res units
    id _gpMouseConnectObserver;
    id _gpMouseDisconnectObserver; // Review-30
    // Review-30: last indirect-pointer button mask seen
    // while a GCMouse owned input, so a still-held indirect
    // button re-seeds when the GCMouse disconnects.
    NSInteger _gpIndirectShadowMask;
    NSTimeInterval _gpLastScrollGestureEnd; // Review-30
    // Review-31: pen DOWN actually sent to the host (vs
    // parked in _gpStylusDownPending), hover actually
    // sent, scroll rebaseline after suspension/owner
    // change, teardown-imminent local latch.
    NSMutableSet* _gpStylusDownSent;
    BOOL _gpHoverActive;
    BOOL _gpDiscreteScrollNeedsRebaseline;
    BOOL _gpContinuousScrollNeedsRebaseline;
    BOOL _gpTeardownImminent;
    
    // Citrix X1 mouse support
    X1Mouse* x1mouse;
    // Review-30: per-device X1 accumulators (UUID -> @[dx, dy]);
    // the shared pair leaked residual across devices.
    NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *>
        *_gpX1Accumulators;
    // Review-30: touches consumed by the three-finger
    // keyboard gesture / palm rejection / modal suspension:
    // claimed here, never forwarded to OSC/mouse handlers,
    // so their lift cannot click/scroll/press.
    NSMutableSet* _gpConsumedTouches;
    // Review-30: subset consumed by the three-finger
    // gesture; still-down members count toward a repeat
    // three-finger toggle (lift one, tap a third again).
    NSMutableSet* _gpKeyboardGestureTouches;
    // Review-30: modal suspension state (detected + explicit).
    NSTimer* _gpModalCheckTimer;
    BOOL _gpModalSuspended;
    BOOL _gpExplicitSuspended;
    BOOL _gpInputSuspendedApplied;
    // Review-30: momentary input queued while the connection
    // establishes (key commands, toolbar taps, Return,
    // paste, typed text), flushed at establishment.
    NSMutableArray<NSDictionary *> *_gpPendingMomentary;
    // Review-13 A7: touches currently down on this view, so
    // the interaction timer cannot expire under a stationary
    // held finger (hasUserInteracted alone only covered the
    // first timer period).
    NSMutableSet* _gpActiveTouches;
    
    UIResponder* touchHandler;

    // Review-11 A-L5: pencil touches classified at Began.
    // Classification used to be re-derived every phase from
    // the host pen flag / send result, so a flag flip (or a
    // transient unsupported result) mid-touch moved the touch
    // between the stylus path and the mouse/absolute handler:
    // the handler that saw Began never saw Ended and its
    // button wedged. A touch keeps its Began classification
    // for its whole life.
    NSMutableSet* _gpStylusTouches;
    NSMutableSet* _gpNormalPencilTouches;
    // Review-15 A3: stylus touches whose DOWN has not reached
    // the host yet (Began before the connection established).
    // Their next phase must send DOWN first — MOVE/UP alone
    // left the host pen state wedged/desynced.
    NSMutableSet* _gpStylusDownPending;
    // Review-20 A1: positions seen while the gate was closed
    // (pen hover / absolute touch / indirect pointer) were
    // dropped, and a stationary pointer/pen/finger never
    // re-sent them after establishment — the indirect path
    // even recorded lastMouseX/Y, so its dedupe suppressed
    // the first post-establishment report at the same spot.
    // Retain the latest of each and sync at establishment.
    // Review-22 A3: explicit validity for lastMouseX/Y. The
    // old (0,0) sentinel swallowed the FIRST indirect-pointer
    // position (it only seeded lastMouseX/Y, never sent or
    // retained), so a stationary pointer's first click landed
    // wherever the host cursor already was.
    BOOL _gpLastMouseValid;
    // Review-23 L1: relative-move generation at the last
    // absolute position sent/retained (see GPInputGate).
    NSUInteger _gpLastMouseRelativeGeneration;
    BOOL _gpPendingCursorValid;
    CGPoint _gpPendingCursorLocation; // raw view coords
    BOOL _gpPendingHoverValid;
    CGPoint _gpPendingHoverLocation; // raw view coords
    float _gpPendingHoverDistance;
    uint16_t _gpPendingHoverRotation;
    uint8_t _gpPendingHoverTilt;

    // GameParks: last size seen by layoutSubviews, used to detect the
    // portrait -> landscape resize after this view is created.
    CGSize _lastLayoutSize;

    // Review-4 A-H1: weak — the stream VC owns this view and is
    // the delegate; strong here was a cycle leaking the whole
    // stream graph (and its session) every stream.
    __weak id<UserInteractionDelegate> interactionDelegate;
    __weak ControllerSupport* _gpControllerSupport; // Review-14 A-F2 owner checks
    NSTimer* interactionTimer;
    BOOL hasUserInteracted;
    
    NSDictionary<NSString *, NSNumber *> *dictCodes;

    // GameParks v2.60: full PC keyboard state (inputView).
    UIView* _gpPcKeyboardView;
    NSMutableArray<UIButton*>* _gpPcKeyButtons;
    NSMutableSet<NSNumber*>* _gpPcLatchedMods; // one-shot
    NSMutableSet<NSNumber*>* _gpPcLockedMods; // double-tap lock
    NSMutableSet<NSNumber*>* _gpPcHeldMods; // finger down now
    NSMutableSet<NSNumber*>* _gpPcModUsed; // chorded while held
    NSMutableDictionary<NSNumber*, NSString*>* _gpPcModTapAction;
    NSMutableDictionary<NSNumber*, NSNumber*>* _gpPcModLatchTime;
    NSMutableDictionary<NSNumber*, NSNumber*>* _gpPcKeyDownMask;
    BOOL _gpPcCapsOn;
    // Audit R-18/IN-32: key-repeat for a held normal key.
    NSTimer* _gpPcRepeatTimer;
    int _gpPcRepeatVk;
    BOOL _gpSetupDone; // Audit IN-20
    UIEdgeInsets _gpLastSafeAreaInsets; // Audit IN-21
    NSMutableDictionary<NSNumber*, NSNumber*>* _gpPcKeyRefCounts; // IN-32
    int _gpStreamWidth; // Audit IN-10
    int _gpStreamHeight;
}

// Audit IN-29: palm-rejection radius is tunable
// (GPPalmRadius, default 45 shipped). The three-finger
// keyboard gesture still counts mouse touches only:
// counting OSC-claimed fingers reintroduces the mixed
// OSC+mouse phantom gestures that rule exists to prevent
// (accepted, documented in the audit notes).
+ (CGFloat)gpPalmRadiusThreshold {
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:@"GPPalmRadius"] == nil) {
        return 45.0;
    }
    double value = [defaults doubleForKey:@"GPPalmRadius"];
    if (!isfinite(value)) return 45.0;
    return MIN(MAX(value, 20.0), 90.0);
}

+ (dispatch_queue_t)gpKeyQueue {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gpKeyQueueStorage = dispatch_queue_create("com.gameparks.keystrokes",
                                                  DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(gpKeyQueueStorage,
                                  dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0));
    });
    return gpKeyQueueStorage;
}

+ (NSUInteger)gpCurrentKeyGeneration {
    return atomic_load(&gpKeyGenerationStorage);
}

// Review-30: modal detection. A presented panel/alert whose
// view does not contain this stream view means input behind
// it must suspend. Checked on a timer (presentation has no
// notification and the panel is presented by StreamFrame,
// which this layer must not depend on) and at input entry
// points for immediacy.
- (BOOL)gpModalPresented {
#if TARGET_OS_TV
    return NO;
#else
    if (self.window == nil) {
        return NO;
    }
    NSMutableArray<UIViewController *> *candidates =
        [NSMutableArray array];
    UIResponder *responder = self;
    while (responder != nil) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            [candidates addObject:(UIViewController *)responder];
        }
        responder = responder.nextResponder;
    }
    if (self.window.rootViewController != nil) {
        [candidates addObject:self.window.rootViewController];
    }
    for (UIViewController *candidate in candidates) {
        UIViewController *presented = candidate.presentedViewController;
        while (presented != nil) {
            if (presented.view == nil
                || ![self isDescendantOfView:presented.view]) {
                return YES;
            }
            presented = presented.presentedViewController;
        }
    }
    return NO;
#endif
}

- (void)gpApplyInputSuspended {
    BOOL suspended = _gpModalSuspended || _gpExplicitSuspended;
    if (suspended == _gpInputSuspendedApplied) {
        return;
    }
    _gpInputSuspendedApplied = suspended;
    Log(LOG_I, @"GPInput: suspended=%d modal=%d explicit=%d", suspended, _gpModalSuspended, _gpExplicitSuspended);
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return;
    }
    if (suspended) {
        [self gpCancelPaste];
        // Review-31: momentary input queued before the
        // panel (pending entries and key-queue blocks)
        // must not resurrect/land after it closes.
        [_gpPendingMomentary removeAllObjects];
        atomic_fetch_add(&gpMomentaryGenerationStorage, 1);
        _gpDiscreteScrollNeedsRebaseline = YES;
        _gpContinuousScrollNeedsRebaseline = YES;
        // Release a live mouse drag / absolute hold and any
        // pen contact; OSC fingers keep their flags (resume
        // resends them), mouse/keys are gate-held records.
        if ([touchHandler respondsToSelector:
                @selector(gpCancelCurrentGesture)]) {
            [(id)touchHandler gpCancelCurrentGesture];
        }
        _gpPendingCursorValid = NO;
        _gpPendingHoverValid = NO;
        // Review-31: pen contact/hover release behind the
        // panel like every other source; a still-down pen
        // parks as pending and re-DOWNs on resume (exactly
        // once — the UP below is what prevents a duplicate).
        if ([GPInputGate gpIsEstablished]
            && (LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS)) {
            CGSize gpVideoSize = [self getVideoAreaSize];
            if (_gpHoverActive) {
                LiSendPenEvent(LI_TOUCH_EVENT_HOVER_LEAVE,
                               LI_TOOL_TYPE_PEN, 0, 0.0f, 0.0f,
                               0.0f, 0.0f, 0.0f,
                               LI_ROT_UNKNOWN, LI_TILT_UNKNOWN);
                _gpHoverActive = NO;
            }
            if (_gpStylusDownPending == nil) {
                _gpStylusDownPending = [NSMutableSet set];
            }
            for (UITouch *gpPenTouch in [_gpStylusDownSent copy]) {
                CGPoint gpLoc = [self adjustCoordinatesForVideoArea:
                    [gpPenTouch locationInView:self]];
                LiSendPenEvent(LI_TOUCH_EVENT_UP, LI_TOOL_TYPE_PEN, 0,
                               gpLoc.x / gpVideoSize.width,
                               gpLoc.y / gpVideoSize.height,
                               0.0f, 0.0f, 0.0f,
                               LI_ROT_UNKNOWN, LI_TILT_UNKNOWN);
                [_gpStylusDownSent removeObject:gpPenTouch];
                if (gpPenTouch.phase != UITouchPhaseEnded
                    && gpPenTouch.phase != UITouchPhaseCancelled) {
                    [_gpStylusDownPending addObject:gpPenTouch];
                }
            }
        }
        // Review-31: an LS/RS pulse spanning the panel
        // must not re-land on resume.
        [onScreenControls gpInvalidatePulseTimers];
        [_gpControllerSupport gpSetInputSuspended:YES];
    } else {
        [_gpControllerSupport gpSetInputSuspended:NO];
        if (_gpTeardownImminent
            || [GPInputGate gpIsTeardownSuppressed]) {
            // Review-31: resume into teardown replays and
            // flushes nothing (see gpSetTeardownImminent:).
            return;
        }
        // Review-31: OSC fingers consumed by a move behind
        // the panel are live again — un-consume the ones
        // still claimed, or their moves stay swallowed
        // and only the lift (as a cancel) ever lands.
        if (_gpConsumedTouches.count > 0) {
            [_gpConsumedTouches minusSet:
                [onScreenControls gpClaimedTouches]];
        }
        [self gpReseedIndirectShadowIfNeeded];
        [self gpSyncPendingPenDowns];
        [self gpFlushPendingMomentary];
    }
}

- (void)gpCheckModalPresentation {
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return;
    }
    BOOL modal = [self gpModalPresented];
    if (modal != _gpModalSuspended) {
        _gpModalSuspended = modal;
        [self gpApplyInputSuspended];
    }
    // v2.71 fail-safe: no modal on screen means no panel
    // suspension may linger. The explicit flag was only
    // cleared by the presenter's dismissal hooks; any
    // dismissal path that bypassed them (panel self-
    // dismiss, backdrop tap) left _gpExplicitSuspended
    // set forever and every controller touch was
    // consumed whole after closing the menu — exactly
    // the "dead after adjusting opacity/size" report,
    // since adjusting is why the panel was opened.
    // The 0.25s modal timer + every touchesBegan run
    // this, so resume is now guaranteed within a frame
    // of the panel actually being gone.
    if (!modal && _gpExplicitSuspended) {
        Log(LOG_I, @"GPInput: clearing lingering explicit suspension (no modal presented)");
        _gpExplicitSuspended = NO;
        [self gpApplyInputSuspended];
    }
}

- (void)gpSetInputSuspended:(BOOL)suspended {
    _gpExplicitSuspended = suspended;
    [self gpApplyInputSuspended];
}

- (void)gpCancelPaste {
    if ([GPInputGate gpIsOwner:_gpControllerSupport]) {
        atomic_fetch_add(&gpPasteGenerationStorage, 1);
    }
    // Review-31: a cancelled paste queued for
    // establishment must not resurrect on flush (modal
    // suspension and keyboard close both land here).
    for (NSDictionary *item in [_gpPendingMomentary copy]) {
        if ([item[@"type"] isEqualToString:@"paste"]) {
            [_gpPendingMomentary removeObject:item];
        }
    }
}

- (void)gpSetTeardownImminent:(BOOL)imminent {
    _gpTeardownImminent = imminent;
    // Review-32: owner only for every global side effect.
    // A superseded view's late teardown used to bump the
    // process-wide momentary generation, aborting the
    // successor stream's queued typed/toolbar/Return
    // work, and cancel its paste. Local state above and
    // the pending list below are this view's own.
    BOOL gpIsOwner = [GPInputGate gpIsOwner:_gpControllerSupport];
    if (imminent) {
        if (gpIsOwner) {
            [self gpCancelPaste];
            atomic_fetch_add(&gpMomentaryGenerationStorage, 1);
        }
        [_gpPendingMomentary removeAllObjects];
    }
    if (gpIsOwner) {
        [_gpControllerSupport gpSetTeardownImminent:imminent];
    }
    if (!imminent && gpIsOwner) {
        // A successor stream claims the gate fresh; only
        // clear suppression this view still owns.
        [GPInputGate gpSetTeardownSuppressed:NO
                                       owner:_gpControllerSupport];
    }
}

// Review-32: see the header. Consumes ONLY a plausible
// exit swipe: Began/Changed/Ended (never Failed/
// Cancelled — by then the swipe touch has lifted and
// the nearest active touch is somebody else's gameplay
// finger), no modal/keyboard/other finger (the guard
// would fail, so exit is impossible and the touch is
// gameplay), a deliberate rightward translation, the
// swipe touch itself present within a tight distance
// of the recognizer location, and not OSC-claimed
// (an OSC finger at the left edge is gameplay; the
// guard already blocks exit for it). Anything else is
// left alone instead of cancelling gameplay input.
- (void)gpConsumeEdgeExitSwipeTouch:(id)recognizer {
#if !TARGET_OS_TV
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return;
    }
    UIScreenEdgePanGestureRecognizer *edge = recognizer;
    UIGestureRecognizerState state = edge.state;
    if (state != UIGestureRecognizerStateBegan
        && state != UIGestureRecognizerStateChanged
        && state != UIGestureRecognizerStateEnded) {
        return; // Failed/Cancelled/Possible: never consume
    }
    [self gpCheckModalPresentation]; // modal lag, both ways
    if (_gpInputSuspendedApplied || isInputingText
        || edge.numberOfTouches > 1) {
        return; // exit impossible: gameplay, not a swipe
    }
    CGPoint translation = [edge translationInView:self];
    CGPoint velocity = [edge velocityInView:self];
    BOOL gpPlausible;
    if (state == UIGestureRecognizerStateEnded) {
        // A fast flick can jump Began -> Ended with no
        // Changed in between; only the full guard
        // translation makes an Ended consume plausible
        // (velocity at lift is unreliable).
        gpPlausible = translation.x >= 60
            && fabs(translation.y) <= translation.x * 0.5;
    } else {
        gpPlausible = translation.x >= 24
            && fabs(translation.y) <= translation.x * 0.5
            && velocity.x > 0;
    }
    if (!gpPlausible) {
        return; // not (yet) a deliberate rightward exit
    }
    // The swipe touch is the active direct touch nearest
    // the recognizer location — within a tight distance.
    // The recognizer location IS that touch's location,
    // so anything farther is a different finger (the
    // swipe touch already lifted, or never landed here)
    // and must not be consumed in its place.
    CGPoint location = [edge locationInView:self];
    UITouch *swipeTouch = nil;
    CGFloat bestDistance = CGFLOAT_MAX;
    for (UITouch *touch in _gpActiveTouches) {
        if (touch.type != UITouchTypeDirect) {
            continue;
        }
        CGPoint touchLocation = [touch locationInView:self];
        CGFloat distance = hypot(touchLocation.x - location.x,
                                 touchLocation.y - location.y);
        if (distance < bestDistance) {
            bestDistance = distance;
            swipeTouch = touch;
        }
    }
    if (swipeTouch == nil || bestDistance > 32.0) {
        return;
    }
    for (UITouch *touch in _gpActiveTouches) {
        if (touch != swipeTouch) {
            return; // another finger down: guard fails
        }
    }
    if ([[onScreenControls gpClaimedTouches]
            containsObject:swipeTouch]) {
        return; // OSC-claimed: gameplay, exit blocked
    }
    if (_gpConsumedTouches == nil) {
        _gpConsumedTouches = [NSMutableSet set];
    }
    // v2.71: purge consumed touches that already lifted
    // (their ended event went to the panel/keyboard), so
    // the set can never grow stale entries.
    for (UITouch *gpStale in [_gpConsumedTouches copy]) {
        if (gpStale.phase == UITouchPhaseEnded
            || gpStale.phase == UITouchPhaseCancelled) {
            [_gpConsumedTouches removeObject:gpStale];
        }
    }
    if ([_gpConsumedTouches containsObject:swipeTouch]) {
        return;
    }
    [_gpConsumedTouches addObject:swipeTouch];
    NSSet *one = [NSSet setWithObject:swipeTouch];
    if ([self gpMouseTouches:one].count > 0) {
        [touchHandler touchesCancelled:one withEvent:nil];
    }
#endif
}

// Review-30: queue momentary input for establishment.
- (void)gpQueuePendingMomentary:(NSDictionary *)item {
    if (_gpPendingMomentary == nil) {
        _gpPendingMomentary = [NSMutableArray array];
    }
    NSMutableDictionary *entry = [item mutableCopy];
    entry[@"time"] = @([NSDate timeIntervalSinceReferenceDate]);
    entry[@"session"] = @([StreamView gpCurrentKeyGeneration]);
    [_gpPendingMomentary addObject:entry];
    while (_gpPendingMomentary.count > 32) {
        [_gpPendingMomentary removeObjectAtIndex:0];
    }
}

- (void)gpFlushPendingMomentary {
    if (_gpPendingMomentary.count == 0
        || ![GPInputGate gpIsOwner:_gpControllerSupport]
        || ![GPInputGate gpIsEstablished]
        || _gpInputSuspendedApplied
        || _gpTeardownImminent // Review-31
        || [GPInputGate gpIsTeardownSuppressed]) {
        return;
    }
    NSArray<NSDictionary *> *items = [_gpPendingMomentary copy];
    [_gpPendingMomentary removeAllObjects];
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    for (NSDictionary *item in items) {
        if (now - [item[@"time"] doubleValue] > 5.0
            || [item[@"session"] unsignedIntegerValue]
                != [StreamView gpCurrentKeyGeneration]) {
            continue; // stale: a press from before connecting
        }
        NSString *type = item[@"type"];
        if ([type isEqualToString:@"key"]) {
            struct KeyEvent event;
            event.keycode = [item[@"keycode"] unsignedShortValue];
            event.modifier = [item[@"modifier"] unsignedCharValue];
            event.modifierKeycode = 0;
            // Review-31: dedupe binds to the entry's
            // arrival time, and a flush replay does not
            // cancel a paste queued ahead of it.
            [self sendLowLevelEvent:event
                         generation:[StreamView gpCurrentKeyGeneration]
                        arrivalTime:[item[@"time"] doubleValue]
                        cancelPaste:NO];
        } else if ([type isEqualToString:@"toolbar"]) {
            [self gpDispatchToolbarMomentary:
                [item[@"keycode"] shortValue]
                modifier:(char)[item[@"modifier"] intValue]
                cancelPaste:NO];
        } else if ([type isEqualToString:@"paste"]) {
            [self pasteText:item[@"text"]
               withoutEnter:[item[@"withoutEnter"] boolValue]];
        } else if ([type isEqualToString:@"typed"]) {
            [self gpDispatchTypedText:item[@"text"] cancelPaste:NO];
        }
    }
}

// Review-30: left-edge exit guard (see the header).
- (BOOL)gpShouldAllowEdgeExitSwipe:(id)recognizer
                     requireTranslation:(BOOL)requireTranslation {
#if TARGET_OS_TV
    return NO;
#else
    if (![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpInputSuspendedApplied || isInputingText) {
        return NO;
    }
    UIScreenEdgePanGestureRecognizer *edge = recognizer;
    if (edge.numberOfTouches != 1) {
        return NO;
    }
    if (requireTranslation) {
        CGPoint translation = [edge translationInView:self];
        CGPoint velocity = [edge velocityInView:self];
        if (translation.x < 60
            || fabs(translation.y) > translation.x * 0.5
            || velocity.x <= 0) {
            return NO; // not a deliberate rightward exit swipe
        }
    }
    // The swipe touch is the active direct touch nearest
    // the recognizer location, within a tight distance
    // (Review-32: the recognizer location IS that touch's
    // location; a farther nearest touch is a different
    // finger and must not stand in for the swipe in the
    // OSC/other-finger checks below). Any OTHER finger
    // down (gameplay) or a swipe that began on an OSC
    // control blocks exit.
    CGPoint location = [edge locationInView:self];
    UITouch *swipeTouch = nil;
    CGFloat bestDistance = CGFLOAT_MAX;
    for (UITouch *touch in _gpActiveTouches) {
        if (touch.type != UITouchTypeDirect) {
            continue;
        }
        CGPoint touchLocation = [touch locationInView:self];
        CGFloat distance = hypot(touchLocation.x - location.x,
                                 touchLocation.y - location.y);
        if (distance < bestDistance) {
            bestDistance = distance;
            swipeTouch = touch;
        }
    }
    if (swipeTouch == nil || bestDistance > 32.0) {
        return NO;
    }
    for (UITouch *touch in _gpActiveTouches) {
        if (touch != swipeTouch) {
            return NO;
        }
    }
    if (swipeTouch != nil
        && [[onScreenControls gpClaimedTouches]
               containsObject:swipeTouch]) {
        return NO;
    }
    return YES;
#endif
}

- (BOOL)gpShouldAllowEdgeExitSwipe:(id)recognizer {
    return [self gpShouldAllowEdgeExitSwipe:recognizer
                       requireTranslation:YES];
}

- (BOOL)gpShouldAllowEdgeExitSwipeBegin:(id)recognizer {
    return [self gpShouldAllowEdgeExitSwipe:recognizer
                       requireTranslation:NO];
}

// Review-29: GCMouse takeover — release the indirect
// source and forget its diff mask / cursor dedupe /
// retained position (owner only: the source is
// device-stable across a restart swap).
// Review-31: re-seed a still-held indirect button from
// the shadow mask (GCMouse disconnect, or resume after a
// disconnect during modal suspension — the shadow used
// to be discarded in that case). No-op while suspended,
// teardown-imminent, or a GCMouse owns input.
- (void)gpReseedIndirectShadowIfNeeded {
#if !TARGET_OS_TV
    if (_gpIndirectShadowMask == 0
        || _gpInputSuspendedApplied || _gpTeardownImminent
        || [GPInputGate gpIsTeardownSuppressed]
        || ![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return; // shadow retained for resume
    }
    if (@available(iOS 14.0, *)) {
        if ([GCMouse current] != nil) {
            return; // another GCMouse still owns input
        }
    }
    NSInteger shadow = _gpIndirectShadowMask;
    _gpIndirectShadowMask = 0;
    lastMouseButtonMask = shadow;
    struct { int button; NSInteger number; } buttons[] = {
        { BUTTON_LEFT, 1 }, { BUTTON_RIGHT, 2 },
        { BUTTON_MIDDLE, 3 }, { BUTTON_X1, 4 },
        { BUTTON_X2, 5 },
    };
    for (int i = 0; i < 5; i++) {
        if (shadow & UIEventButtonMaskForButtonNumber(buttons[i].number)) {
            [GPInputGate gpMouseButton:buttons[i].button
                pressed:YES source:@"indirect"];
        }
    }
#endif
}

- (void)gpRetireIndirectPointerForGCMouse {
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return;
    }
    // Review-30: remember a still-held indirect button for
    // re-seed on GCMouse disconnect; repeated retire calls
    // (pointer region) must not overwrite it with zero.
    if (lastMouseButtonMask != 0) {
        _gpIndirectShadowMask = lastMouseButtonMask;
    }
    [GPInputGate gpReleaseMouseSource:@"indirect"];
    lastMouseButtonMask = 0;
    _gpLastMouseValid = NO;
    _gpPendingCursorValid = NO;
}

- (void) setupStreamView:(ControllerSupport*)controllerSupport
     interactionDelegate:(id<UserInteractionDelegate>)interactionDelegate
                  config:(StreamConfiguration*)streamConfig {
    // Audit IN-20: setup is once per view. A second call
    // would stack ghost OSC layers/recognizers/interactions
    // on top of the first; the restart swap always builds a
    // fresh view, so re-entry here is a caller bug — keep
    // the working first setup instead of duplicating it.
    if (_gpSetupDone) {
        Log(LOG_W, @"setupStreamView re-entry ignored");
        return;
    }
    _gpSetupDone = YES;
    // Review-4 A-L4: a new stream session retires any keystrokes
    // still queued from the previous one.
    atomic_fetch_add(&gpKeyGenerationStorage, 1);
    _gpControllerSupport = controllerSupport;
    _gpDiscreteScrollBaseline = CGPointZero;
    _gpDiscreteScrollResidual = CGPointZero;
    _gpContinuousScrollBaseline = CGPointZero;
    _gpContinuousScrollResidual = CGPointZero;
    _gpIndirectShadowMask = 0; // Review-30
    _gpLastScrollGestureEnd = 0;
    [_gpConsumedTouches removeAllObjects];
    [_gpKeyboardGestureTouches removeAllObjects];
    [_gpPendingMomentary removeAllObjects];
    [_gpX1Accumulators removeAllObjects];
    _gpModalSuspended = NO;
    _gpExplicitSuspended = NO;
    _gpInputSuspendedApplied = NO;
    _gpTeardownImminent = NO; // Review-31
    _gpHoverActive = NO;
    [_gpStylusDownSent removeAllObjects];
    // Review-31: a scroll gesture spanning an owner
    // change rebaselines on its next event.
    _gpDiscreteScrollNeedsRebaseline = YES;
    _gpContinuousScrollNeedsRebaseline = YES;
    // Review-31: modal-lag probe for pad/mouse entry
    // points in ControllerSupport (see GPInputGate).
    {
        __weak typeof(self) gpProbeSelf = self;
        [GPInputGate gpSetModalRefreshHandler:^{
            [gpProbeSelf gpCheckModalPresentation];
        } owner:controllerSupport];
    }
    // Review-30: modal presentation has no notification;
    // poll cheaply while this stream is set up.
    [_gpModalCheckTimer invalidate];
    __weak typeof(self) gpWeakSelf = self;
    _gpModalCheckTimer = [NSTimer
        scheduledTimerWithTimeInterval:0.25 repeats:YES
        block:^(NSTimer *timer) {
            [gpWeakSelf gpCheckModalPresentation];
        }];
    _gpModalCheckTimer.tolerance = 0.05; // Audit L1
    // Review-23 L2: cleanup releases this view's toolbar
    // keys after mouse teardown (see ControllerSupport).
    [GPInputGate gpRegisterToolbarKeySource:
        [NSString stringWithFormat:@"toolbar:%p", self]
        owner:controllerSupport];
    // Review-14 A-F2: indirect buttons held across a restart swap
    // live in the gate; seed the UIKit diff mask from them so the
    // eventual release is seen (host mask -> UIEvent mask).
    {
        NSUInteger held = [GPInputGate gpMouseMaskForSource:@"indirect"];
        lastMouseButtonMask = 0;
        if (held & (1u << BUTTON_LEFT)) lastMouseButtonMask |= UIEventButtonMaskForButtonNumber(1);
        if (held & (1u << BUTTON_RIGHT)) lastMouseButtonMask |= UIEventButtonMaskForButtonNumber(2);
        if (held & (1u << BUTTON_MIDDLE)) lastMouseButtonMask |= UIEventButtonMaskForButtonNumber(3);
        if (held & (1u << BUTTON_X1)) lastMouseButtonMask |= UIEventButtonMaskForButtonNumber(4);
        if (held & (1u << BUTTON_X2)) lastMouseButtonMask |= UIEventButtonMaskForButtonNumber(5);
    }
#if !TARGET_OS_TV
    // Review-29: a GCMouse already present owns buttons/
    // position — retire any indirect hold replayed across
    // the swap instead of seeding the diff mask from it.
    // Same on a mid-stream connect: the UIKit path is
    // ignored from then on, so a held indirect button
    // would never see its release and the mask/dedupe
    // stayed stale until some later pointer event.
    if (@available(iOS 14.0, *)) {
        if ([GCMouse current] != nil) {
            [self gpRetireIndirectPointerForGCMouse];
        }
        if (_gpMouseConnectObserver == nil) {
            __weak typeof(self) weakSelf = self;
            _gpMouseConnectObserver = [[NSNotificationCenter defaultCenter]
                addObserverForName:GCMouseDidConnectNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                StreamView *strongSelf = weakSelf;
                if (strongSelf == nil) {
                    return;
                }
                [strongSelf gpRetireIndirectPointerForGCMouse];
                // Review-30: scroll residuals are per-device.
                strongSelf->_gpDiscreteScrollResidual = CGPointZero;
                strongSelf->_gpContinuousScrollResidual = CGPointZero;
            }];
        }
        // Review-30: GCMouse disconnect re-seeds a still-held
        // indirect button (shadow mask) and clears scroll
        // residuals from the departing device.
        if (_gpMouseDisconnectObserver == nil) {
            __weak typeof(self) weakSelf = self;
            _gpMouseDisconnectObserver = [[NSNotificationCenter defaultCenter]
                addObserverForName:GCMouseDidDisconnectNotification
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                StreamView *strongSelf = weakSelf;
                if (strongSelf == nil
                    || ![GPInputGate gpIsOwner:strongSelf->_gpControllerSupport]) {
                    return;
                }
                strongSelf->_gpDiscreteScrollResidual = CGPointZero;
                strongSelf->_gpContinuousScrollResidual = CGPointZero;
                // Review-31: shadow retained while modal-
                // suspended; resume re-seeds it.
                [strongSelf gpReseedIndirectShadowIfNeeded];
            }];
        }
    }
#endif
    self->interactionDelegate = interactionDelegate;
    self->streamAspectRatio = (float)streamConfig.width / (float)streamConfig.height;
    
    TemporarySettings* settings = [[[DataManager alloc] init] getSettings];
    
    keysDown = [[NSMutableSet alloc] init];
    keyInputField = [[KeyboardInputField alloc] initWithFrame:CGRectZero];
    [keyInputField setKeyboardType:UIKeyboardTypeDefault];
    [keyInputField setAutocorrectionType:UITextAutocorrectionTypeNo];
    [keyInputField setAutocapitalizationType:UITextAutocapitalizationTypeNone];
    [keyInputField setSpellCheckingType:UITextSpellCheckingTypeNo];
    [self addSubview:keyInputField];
    
#if TARGET_OS_TV
    // tvOS requires RelativeTouchHandler to manage Apple Remote input
    self->touchHandler = [[RelativeTouchHandler alloc] initWithView:self];
#else
    // iOS uses RelativeTouchHandler or AbsoluteTouchHandler depending on user preference
    // Audit IN-23: per-game touch/OSC overrides published at
    // stream build win over globals for this stream only.
    BOOL gpAbsoluteTouch = settings.absoluteTouchMode;
    NSNumber* gpPerGameTouch = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"GPActiveStreamTouchAbsolute"];
    if ([gpPerGameTouch isKindOfClass:[NSNumber class]]) {
        gpAbsoluteTouch = gpPerGameTouch.boolValue;
    }
    if (gpAbsoluteTouch) {
        self->touchHandler = [[AbsoluteTouchHandler alloc] initWithView:self];
    }
    else {
        self->touchHandler = [[RelativeTouchHandler alloc] initWithView:self];
    }
    
    onScreenControls = [[OnScreenControls alloc] initWithView:self controllerSup:controllerSupport streamConfig:streamConfig];
    // GameParks v2.18: start from the controller layout the user
    // picked (Settings or the stream menu write the same key);
    // the menu can change it live via setOnScreenControllerLayout:.
    // Review-3 B8: clamp the stored layout to the known values.
    // v2.60 group C: a per-game layout override published
    // at stream build wins over the global for this stream
    // only; absent, the global rules exactly as before.
    NSUserDefaults *gpLayoutDefaults = [NSUserDefaults standardUserDefaults];
    NSNumber *gpPerGameLayout =
        [gpLayoutDefaults objectForKey:@"GPActiveStreamLayout"];
    NSInteger gpLayout = [gpPerGameLayout isKindOfClass:[NSNumber class]]
        ? gpPerGameLayout.integerValue
        : [gpLayoutDefaults integerForKey:@"GPControllerLayout"];
    [onScreenControls setControllerLayout:MIN(MAX(gpLayout, 0), 1)];
    // GameParks v2.59: controller opacity (70 = shipped look
    // when unset); the stream menu changes it live via
    // setOnScreenControlsOpacityPercent:.
    NSUserDefaults* gpDefaults = [NSUserDefaults standardUserDefaults];
    // Safe-B: a per-game opacity/size published at stream
    // build wins over the global for this stream only
    // (the layout rule above); absent, the global rules
    // exactly as before. Opacity and size are applied
    // through their own setters, separately — v2.62:
    // opacity must never touch geometry.
    NSNumber* gpPerGameOpacity =
        [gpDefaults objectForKey:@"GPActiveStreamOpacity"];
    CGFloat gpOpacity = [gpPerGameOpacity isKindOfClass:[NSNumber class]]
        ? gpPerGameOpacity.doubleValue
        : ([gpDefaults objectForKey:@"GPControllerOpacity"] != nil
            ? [gpDefaults doubleForKey:@"GPControllerOpacity"] : 70.0);
    [onScreenControls setControlsOpacityPercent:MIN(MAX(gpOpacity, 20.0), 100.0)];
    NSNumber* gpPerGameSize =
        [gpDefaults objectForKey:@"GPActiveStreamSize"];
    CGFloat gpSize = [gpPerGameSize isKindOfClass:[NSNumber class]]
        ? gpPerGameSize.doubleValue
        : ([gpDefaults objectForKey:@"GPControllerSize"] != nil
            ? [gpDefaults doubleForKey:@"GPControllerSize"] : 100.0);
    [onScreenControls setControlsSizePercent:MIN(MAX(gpSize, 70.0), 130.0)];
    OnScreenControlsLevel level = (OnScreenControlsLevel)[settings.onscreenControls integerValue];
    NSNumber* gpPerGameOsc = [[NSUserDefaults standardUserDefaults]
        objectForKey:@"GPActiveStreamOscLevel"];
    if ([gpPerGameOsc isKindOfClass:[NSNumber class]]) {
        level = (OnScreenControlsLevel)gpPerGameOsc.integerValue;
    }
    if (gpAbsoluteTouch) {
        Log(LOG_I, @"On-screen controls disabled in absolute touch mode");
        [controllerSupport gpSetOscAutoMode:NO];
        [onScreenControls setLevel:OnScreenControlsLevelOff];
    }
    else if (level == OnScreenControlsLevelAuto) {
        [controllerSupport initAutoOnScreenControlMode:onScreenControls];
    }
    else {
        Log(LOG_I, @"Setting manual on-screen controls level: %d", (int)level);
        [controllerSupport gpSetOscAutoMode:NO];
        [onScreenControls setLevel:level];
    }
    // Review-4 A-M1: pass the RESOLVED level, not the stored
    // setting — Auto with a keyboard/mouse resolves to Off and
    // must not announce the OSC gamepad.
    [controllerSupport gpSetOscEnabled:(!gpAbsoluteTouch
                                        && [onScreenControls getLevel] != OnScreenControlsLevelOff)];
    // Audit IN-15: arrival announcement matches drawn OSC.
    [controllerSupport gpNoteOnScreenControls:onScreenControls
                                       layout:gpLayout
                                        level:[onScreenControls getLevel]];
    // Audit IN-10: relative handler scales to stream size.
    _gpStreamWidth = streamConfig.width;
    _gpStreamHeight = streamConfig.height;
    if ([touchHandler respondsToSelector:@selector(gpSetStreamWidth:height:)]) {
        [(id)touchHandler gpSetStreamWidth:_gpStreamWidth
                                    height:_gpStreamHeight];
    }

    // It would be nice to just use GCMouse on iOS 14+ and the older API on iOS 13
    // but unfortunately that isn't possible today. GCMouse doesn't recognize many
    // mice correctly, but UIKit does. We will register for both and ignore UIKit
    // events if a GCMouse is connected.
    if (@available(iOS 13.4, *)) {
        [self addInteraction:[[UIPointerInteraction alloc] initWithDelegate:self]];
        
        UIPanGestureRecognizer *discreteMouseWheelRecognizer = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(mouseWheelMovedDiscrete:)];
        discreteMouseWheelRecognizer.maximumNumberOfTouches = 0;
        discreteMouseWheelRecognizer.allowedScrollTypesMask = UIScrollTypeMaskDiscrete;
        discreteMouseWheelRecognizer.allowedTouchTypes = @[@(UITouchTypeIndirectPointer)];
        [self addGestureRecognizer:discreteMouseWheelRecognizer];
        
        UIPanGestureRecognizer *continuousMouseWheelRecognizer = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(mouseWheelMovedContinuous:)];
        continuousMouseWheelRecognizer.maximumNumberOfTouches = 0;
        continuousMouseWheelRecognizer.allowedScrollTypesMask = UIScrollTypeMaskContinuous;
        continuousMouseWheelRecognizer.allowedTouchTypes = @[@(UITouchTypeIndirectPointer)];
        [self addGestureRecognizer:continuousMouseWheelRecognizer];
    }
    
#if defined(__IPHONE_16_1) || defined(__TVOS_16_1)
    if (@available(iOS 16.1, *)) {
        UIHoverGestureRecognizer *stylusHoverRecognizer = [[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(sendStylusHoverEvent:)];
        stylusHoverRecognizer.allowedTouchTypes = @[@(UITouchTypePencil)];
        [self addGestureRecognizer:stylusHoverRecognizer];
    }
#endif
#endif
    
    x1mouse = [[X1Mouse alloc] init];
    x1mouse.delegate = self;
    
    if (settings.btMouseSupport) {
        [x1mouse start];
    }
    
    // This is critical to ensure keyboard events are delivered to this
    // StreamView and not our parent UIView, especially on tvOS.
    [self becomeFirstResponder];
}

- (void)startInteractionTimer {
    // Restart user interaction tracking
    hasUserInteracted = NO;
    
    BOOL timerAlreadyRunning = interactionTimer != nil;
    
    // Start/restart the timer
    [interactionTimer invalidate];
    interactionTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                        target:self
                        selector:@selector(interactionTimerExpired:)
                        userInfo:nil
                        repeats:NO];
    
    // Notify the delegate if this was a new user interaction
    if (!timerAlreadyRunning) {
        [interactionDelegate userInteractionBegan];
    }
}

- (void)interactionTimerExpired:(NSTimer *)timer {
    // Review-13 A7: a finger still down is interaction, however
    // long it has been stationary.
    if (_gpActiveTouches.count > 0) {
        hasUserInteracted = YES;
    }
    if (!hasUserInteracted) {
        // User has finished touching the screen
        interactionTimer = nil;
        [interactionDelegate userInteractionEnded];
    }
    else {
        // User is still touching the screen. Restart the timer.
        [self startInteractionTimer];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];

    // GameParks: this view is created with the frame the stream screen
    // has before the interface rotates into landscape, and both the
    // on-screen controls and the video display layer are laid out from
    // that frame. When the size changes, refit both against the real
    // size. This hook is the one place that provably fires with the
    // final bounds after rotation (the controls visibly refit on
    // device in v2.1); the video refit lives here too so it shares
    // that fate, rather than relying on KVO of "bounds", which UIKit
    // does not deliver for this view's layer-backed geometry.
    // A-98: before the on-screen controls and video renderer exist,
    // there is nothing to refit — and the size must NOT be recorded
    // as fitted, or the first real layout at the same size would
    // skip the refit.
    if (onScreenControls == nil && self.videoRenderer == nil) {
        return;
    }
    // Audit IN-21: refresh on safe-area change too (notch
    // side flips on 180-degree rotation at the same bounds
    // size). Geometry stays full-view by design: saved
    // moved positions are fractions of the full view, and
    // insetting to the safe area would shift every saved
    // layout; the refresh recomputes against current bounds.
    if (!CGSizeEqualToSize(self.bounds.size, _lastLayoutSize)
        || !UIEdgeInsetsEqualToEdgeInsets(self.safeAreaInsets,
                                          _gpLastSafeAreaInsets)) {
        _lastLayoutSize = self.bounds.size;
        _gpLastSafeAreaInsets = self.safeAreaInsets;
        [onScreenControls refreshLayout];
        [self.videoRenderer updateDisplayLayerGeometry];
    }
}

- (void) showOnScreenControls {
#if !TARGET_OS_TV
    [onScreenControls show];
#endif
}

// GameParks v2.18: forward the layout choice to the on-screen
// controls, which redraw in place when they are showing.
- (void) setOnScreenControllerLayout:(NSInteger)layout {
#if !TARGET_OS_TV
    layout = MIN(MAX(layout, 0), 1); // Audit IN-19
    [onScreenControls setControllerLayout:layout];
    [_gpControllerSupport gpNoteOnScreenControls:onScreenControls
                                          layout:layout
                                           level:[onScreenControls getLevel]];
#endif
}

// GameParks v2.59: forward the opacity choice to the
// on-screen controls, which re-apply it in place.
- (void) setOnScreenControlsOpacityPercent:(CGFloat)percent {
#if !TARGET_OS_TV
    [onScreenControls setControlsOpacityPercent:percent];
#endif
}

- (void) setOnScreenControlsSizePercent:(CGFloat)percent {
#if !TARGET_OS_TV
    [onScreenControls setControlsSizePercent:percent];
#endif
}

- (OnScreenControlsLevel) getCurrentOscState {
    if (onScreenControls == nil) {
        return OnScreenControlsLevelOff;
    }
    else {
        return [onScreenControls getLevel];
    }
}

- (void) gpApplyOnScreenControlsFromSettings:(ControllerSupport*)controllerSupport {
    if (onScreenControls == nil) {
        return;
    }
    TemporarySettings* settings = [[[DataManager alloc] init] getSettings];
    OnScreenControlsLevel level = (OnScreenControlsLevel)[settings.onscreenControls integerValue];
    // Audit IN-23: per-game overrides win for this stream.
    NSUserDefaults* gpApplyDefaults = [NSUserDefaults standardUserDefaults];
    NSNumber* gpPerGameOsc = [gpApplyDefaults objectForKey:@"GPActiveStreamOscLevel"];
    if ([gpPerGameOsc isKindOfClass:[NSNumber class]]) {
        level = (OnScreenControlsLevel)gpPerGameOsc.integerValue;
    }
    BOOL gpAbsoluteTouch = settings.absoluteTouchMode;
    NSNumber* gpPerGameTouch = [gpApplyDefaults objectForKey:@"GPActiveStreamTouchAbsolute"];
    if ([gpPerGameTouch isKindOfClass:[NSNumber class]]) {
        gpAbsoluteTouch = gpPerGameTouch.boolValue;
    }
    if (gpAbsoluteTouch) {
        [controllerSupport gpSetOscAutoMode:NO];
        [onScreenControls setLevel:OnScreenControlsLevelOff];
    }
    else if (level == OnScreenControlsLevelAuto) {
        [controllerSupport initAutoOnScreenControlMode:onScreenControls];
    }
    else {
        // Review-4 A-M1: leaving Auto (panel toggle to Off/Full)
        // must stop the auto re-evaluation resurrecting the OSC
        // on the next keyboard/mouse/controller change.
        [controllerSupport gpSetOscAutoMode:NO];
        [onScreenControls setLevel:level];
    }
    // Review-3 A10: the panel toggle path keeps _oscEnabled current.
    // Review-4 A-M1: resolved level, not the stored setting.
    [controllerSupport gpSetOscEnabled:(!gpAbsoluteTouch
                                        && [onScreenControls getLevel] != OnScreenControlsLevelOff)];
    NSNumber* gpLayoutNum = [gpApplyDefaults objectForKey:@"GPActiveStreamLayout"];
    NSInteger gpLayout = [gpLayoutNum isKindOfClass:[NSNumber class]]
        ? gpLayoutNum.integerValue
        : [gpApplyDefaults integerForKey:@"GPControllerLayout"];
    [controllerSupport gpNoteOnScreenControls:onScreenControls
                                       layout:gpLayout
                                        level:[onScreenControls getLevel]];
}

// GameParks v2.60: live touchpad mode switch. The old
// handler is cancelled + invalidated first so a drag/click
// in flight cannot stick a mouse button across the swap;
// then the controls level re-applies from settings exactly
// as at stream start (absolute hides the pad, relative
// restores the saved level).
- (void) gpSetAbsoluteTouchMode:(BOOL)absolute
              controllerSupport:(ControllerSupport*)controllerSupport {
#if !TARGET_OS_TV
    BOOL currentlyAbsolute =
        [touchHandler isKindOfClass:[AbsoluteTouchHandler class]];
    if (currentlyAbsolute != absolute) {
        if ([touchHandler respondsToSelector:@selector(gpCancelCurrentGesture)]) {
            [(id)touchHandler gpCancelCurrentGesture];
        }
        if ([touchHandler respondsToSelector:@selector(gpInvalidateTimers)]) {
            [(id)touchHandler gpInvalidateTimers];
        }
        touchHandler = absolute
            ? [[AbsoluteTouchHandler alloc] initWithView:self]
            : [[RelativeTouchHandler alloc] initWithView:self];
        if ([touchHandler respondsToSelector:@selector(gpSetStreamWidth:height:)]) {
            [(id)touchHandler gpSetStreamWidth:_gpStreamWidth
                                        height:_gpStreamHeight];
        }
    }
    [self gpApplyOnScreenControlsFromSettings:controllerSupport];
#endif
}

// GameParks v2.60: position-editor forwarding. Layout/level
// apply directly to the live controls for preview; the
// presenter restores both from settings when the editor
// closes (layout persists only on Save, by the presenter).
- (void) gpBeginPositionEditing {
#if !TARGET_OS_TV
    [onScreenControls gpBeginPositionEditing];
#endif
}
- (void) gpEndPositionEditingSave:(BOOL)save {
#if !TARGET_OS_TV
    [onScreenControls gpEndPositionEditingSave:save];
#endif
}
- (void) gpResetPositionEditing {
#if !TARGET_OS_TV
    [onScreenControls gpResetPositionEditing];
#endif
}
- (void) gpApplyEditorLayout:(NSInteger)layout level:(NSInteger)level {
#if !TARGET_OS_TV
    [onScreenControls setControllerLayout:MIN(MAX(layout, 0), 1)];
    [onScreenControls gpSetLevelRaw:(level == 2 ? 2 : 3)];
#endif
}
- (NSString*) gpPositionGroupAtPoint:(CGPoint)point {
#if !TARGET_OS_TV
    return [onScreenControls gpPositionGroupAtPoint:point];
#else
    return nil;
#endif
}
- (CGPoint) gpPositionGroupCenter:(NSString*)group {
#if !TARGET_OS_TV
    return [onScreenControls gpPositionGroupCenter:group];
#else
    return CGPointZero;
#endif
}
- (CGPoint) gpMovePositionGroup:(NSString*)group byDelta:(CGPoint)delta {
#if !TARGET_OS_TV
    return [onScreenControls gpMovePositionGroup:group byDelta:delta];
#else
    return CGPointZero;
#endif
}
- (NSInteger) gpOnScreenControlsLevelRaw {
#if !TARGET_OS_TV
    return [onScreenControls gpLevelRaw];
#else
    return 0;
#endif
}

- (CGSize) getVideoAreaSize {
    if (self.bounds.size.width > self.bounds.size.height * streamAspectRatio) {
        return CGSizeMake(self.bounds.size.height * streamAspectRatio, self.bounds.size.height);
    } else {
        return CGSizeMake(self.bounds.size.width, self.bounds.size.width / streamAspectRatio);
    }
}

- (CGPoint) adjustCoordinatesForVideoArea:(CGPoint)point {
    // These are now relative to the StreamView, however we need to scale them
    // further to make them relative to the actual video portion.
    float x = point.x - self.bounds.origin.x;
    float y = point.y - self.bounds.origin.y;
    
    // For some reason, we don't seem to always get to the bounds of the window
    // so we'll subtract 1 pixel if we're to the left/below of the origin and
    // and add 1 pixel if we're to the right/above. It should be imperceptible
    // to the user but it will allow activation of gestures that require contact
    // with the edge of the screen (like Aero Snap).
    if (x < self.bounds.size.width / 2) {
        x--;
    }
    else {
        x++;
    }
    if (y < self.bounds.size.height / 2) {
        y--;
    }
    else {
        y++;
    }
    
    // This logic mimics what iOS does with AVLayerVideoGravityResizeAspect
    CGSize videoSize = [self getVideoAreaSize];
    CGPoint videoOrigin = CGPointMake(self.bounds.size.width / 2 - videoSize.width / 2,
                                      self.bounds.size.height / 2 - videoSize.height / 2);
    
    // Confine the cursor to the video region. We don't just discard events outside
    // the region because we won't always get one exactly when the mouse leaves the region.
    return CGPointMake(MIN(MAX(x, videoOrigin.x), videoOrigin.x + videoSize.width) - videoOrigin.x,
                       MIN(MAX(y, videoOrigin.y), videoOrigin.y + videoSize.height) - videoOrigin.y);
}

#if !TARGET_OS_TV

- (uint16_t)getRotationFromAzimuthAngle:(float)azimuthAngle {
    // iOS reports azimuth of 0 when the stylus is pointing west, but Moonlight expects
    // rotation of 0 to mean the stylus is pointing north. Rotate the azimuth angle
    // clockwise by 90 degrees to convert from iOS to Moonlight rotation conventions.
    int32_t rotationAngle = (azimuthAngle - M_PI_2) * (180.f / M_PI);
    if (rotationAngle < 0) {
        rotationAngle += 360;
    }
    return (uint16_t)rotationAngle;
}

- (uint8_t)getTiltFromAltitudeAngle:(float)altitudeAngle {
    // iOS reports an altitude of 0 when the stylus is parallel to the touch surface,
    // while Moonlight expects a tilt of 0 when the stylus is perpendicular to the surface.
    // Subtract the tilt angle from 90 to convert from iOS to Moonlight tilt conventions.
    uint8_t altitudeDegs = abs((int16_t)(altitudeAngle * (180.f / M_PI)));
    return 90 - MIN(90, altitudeDegs);
}

// Review-23 L6: pen pressure, clamped to the documented
// 0.0-1.0 range. The raw (force/max)/sin(altitude) blew
// past 1.0 as the pen flattened (sin -> 0) and divided by
// zero at altitude 0, sending inf/NaN pressure.
- (float)gpPenPressure:(UITouch*)event {
    if (!(event.maximumPossibleForce > 0) || !(event.force > 0)) {
        return 0.0f;
    }
    double sine = sin(event.altitudeAngle);
    if (!isfinite(sine)) {
        return 0.0f;
    }
    double pressure = (event.force / event.maximumPossibleForce)
        / MAX(sine, 0.01);
    if (!isfinite(pressure)) {
        return 1.0f;
    }
    return (float)MIN(MAX(pressure, 0.0), 1.0);
}

// Review-24: a pen position moves the host cursor just as
// surely as a relative move does (Review-23 L1), but the
// indirect-pointer dedupe still compared against the spot
// it last sent — returning the pointer to that exact spot
// after pen work was suppressed and the click landed
// wherever the pen left the cursor. Every pen event sent
// with a position invalidates the dedupe.
- (void)gpInvalidateIndirectDedupeForPenPosition {
    _gpLastMouseValid = NO;
}

// Review-11 A-L5: force sends even if the host pen flag has
// since cleared — used for phases after Began of a touch
// already classified as stylus, so its UP/CANCEL always lands.
- (BOOL)sendStylusEvent:(UITouch*)event force:(BOOL)force {
    uint8_t type;
    
    // Review-26: owner only, like hover — a superseded view's
    // pen phases (incl. the UP of a DOWN the old host took)
    // must not land in the new session, nor park a pending
    // DOWN/hover for a sync it no longer owns. Consumed as
    // stylus so it cannot fall through to this view's
    // OSC/mouse handlers either.
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        _gpPendingHoverValid = NO;
        [_gpStylusDownPending removeObject:event];
        return YES;
    }

    // Don't touch stylus events if the host doesn't support them. We want to pass
    // them as normal touches for legacy hosts that don't understand pen events.
    if (!force && !(LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS)) {
        return NO;
    }
    // Review-30: pen contact behind a modal panel sends
    // nothing; a DOWN that began suspended is parked like
    // the pre-establishment case and syncs on resume if
    // still down, or vanishes if it lifts first. An UP for
    // a DOWN the host already has still sends.
    if (_gpStylusDownSent == nil) {
        _gpStylusDownSent = [NSMutableSet set];
    }
    if (_gpInputSuspendedApplied) {
        if (_gpStylusDownPending == nil) {
            _gpStylusDownPending = [NSMutableSet set];
        }
        if (event.phase == UITouchPhaseBegan
            || event.phase == UITouchPhaseMoved) {
            _gpPendingHoverValid = NO;
            // Review-31: a contact whose DOWN the host
            // already has must not park as pending — resume
            // re-sent a duplicate DOWN, and a lift behind
            // the panel was swallowed as "never sent",
            // leaving the host pen down forever.
            if (![_gpStylusDownSent containsObject:event]) {
                [_gpStylusDownPending addObject:event];
            }
            return YES;
        }
        if ([_gpStylusDownPending containsObject:event]
            && ![_gpStylusDownSent containsObject:event]) {
            [_gpStylusDownPending removeObject:event];
            return YES; // never sent down: nothing to release
        }
        // fall through: release a pre-suspension DOWN
    }
    if (_gpStylusDownPending == nil) {
        _gpStylusDownPending = [NSMutableSet set];
    }
    if (![GPInputGate gpIsEstablished]) {
        // Review-14 A-F1: classify as stylus, send nothing yet.
        // Review-15 A3: remember the unsent DOWN so the first
        // phase after establishment syncs it (see below); a
        // touch that ends/cancels while still gated needs no
        // sync at all.
        if (event.phase == UITouchPhaseBegan
            || event.phase == UITouchPhaseMoved) {
            // Review-22 A2: pen is down — a retained hover is
            // stale and must not sync after the DOWN.
            _gpPendingHoverValid = NO;
            [_gpStylusDownPending addObject:event];
        } else {
            [_gpStylusDownPending removeObject:event];
            [_gpStylusDownSent removeObject:event]; // Review-31
        }
        return YES;
    }

    switch (event.phase) {
        case UITouchPhaseBegan:
            type = LI_TOUCH_EVENT_DOWN;
            break;
        case UITouchPhaseMoved:
            type = LI_TOUCH_EVENT_MOVE;
            break;
        case UITouchPhaseEnded:
            type = LI_TOUCH_EVENT_UP;
            break;
        case UITouchPhaseCancelled:
            type = LI_TOUCH_EVENT_CANCEL;
            break;
        default:
            return YES;
    }

    CGPoint location = [self adjustCoordinatesForVideoArea:[event locationInView:self]];
    CGSize videoSize = [self getVideoAreaSize];

    // Review-15 A3: DOWN sync. A pen already down when the
    // connection established sent MOVE/UP with no preceding
    // DOWN. Send DOWN at the current location first (for an
    // Ended phase that makes a clean DOWN+UP pair); a cancel
    // of a never-sent DOWN sends nothing.
    if (type != LI_TOUCH_EVENT_DOWN
        && [_gpStylusDownPending containsObject:event]) {
        [_gpStylusDownPending removeObject:event];
        if (type == LI_TOUCH_EVENT_CANCEL) {
            return YES;
        }
        LiSendPenEvent(LI_TOUCH_EVENT_DOWN, LI_TOOL_TYPE_PEN, 0,
                       location.x / videoSize.width, location.y / videoSize.height,
                       [self gpPenPressure:event],
                       0.0f, 0.0f,
                       [self getRotationFromAzimuthAngle:[event azimuthAngleInView:self]],
                       [self getTiltFromAltitudeAngle:event.altitudeAngle]);
        [_gpStylusDownSent addObject:event]; // Review-31
        _gpHoverActive = NO;
        [self gpInvalidateIndirectDedupeForPenPosition]; // Review-24
    } else if (type == LI_TOUCH_EVENT_DOWN) {
        [_gpStylusDownPending removeObject:event];
        _gpPendingHoverValid = NO; // Review-22 A2
    }
    if (type == LI_TOUCH_EVENT_DOWN
        || type == LI_TOUCH_EVENT_MOVE) {
        // Review-22 A2: any live pen contact (DOWN, or the
        // DOWN-sync preceding a MOVE) supersedes a retained
        // hover captured before establishment.
        _gpPendingHoverValid = NO;
    }

    int gpPenResult = LiSendPenEvent(type, LI_TOOL_TYPE_PEN, 0, location.x / videoSize.width, location.y / videoSize.height,
                          [self gpPenPressure:event],
                          0.0f, 0.0f,
                          [self getRotationFromAzimuthAngle:[event azimuthAngleInView:self]],
                          [self getTiltFromAltitudeAngle:event.altitudeAngle]);
    if (gpPenResult != LI_ERR_UNSUPPORTED) {
        [self gpInvalidateIndirectDedupeForPenPosition]; // Review-24
        // Review-31: track host-side contact state.
        if (type == LI_TOUCH_EVENT_DOWN) {
            [_gpStylusDownSent addObject:event];
            _gpHoverActive = NO;
        } else if (type == LI_TOUCH_EVENT_UP
                   || type == LI_TOUCH_EVENT_CANCEL) {
            [_gpStylusDownSent removeObject:event];
        }
    }
    // Review-11 A-L5: a forced (post-Began) phase stays stylus
    // whatever the host now says — reclassifying it here is
    // exactly the wedge this prevents.
    return force || gpPenResult != LI_ERR_UNSUPPORTED;
}

- (BOOL)sendStylusEvent:(UITouch*)event {
    return [self sendStylusEvent:event force:NO];
}

// Review-19 A2: sync pending pen DOWNs at establishment. A pen
// held stationary across connection establishment had its DOWN
// parked in _gpStylusDownPending and only synced on its next
// phase — a still pen never registered on the host until it
// moved or lifted. Called right after connectionEstablished,
// alongside the gate's held mouse/key replay.
- (void)gpSyncPendingPenDowns {
    if (_gpStylusDownPending.count == 0
        || _gpInputSuspendedApplied // Review-30: syncs on resume
        || _gpTeardownImminent // Review-31
        || [GPInputGate gpIsTeardownSuppressed]
        || ![GPInputGate gpIsEstablished]
        || ![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return; // Review-21 A1: superseded view sends nothing
    }
    if (_gpStylusDownSent == nil) {
        _gpStylusDownSent = [NSMutableSet set];
    }
    // Review-22 A2: draining the pending set below used to
    // defeat gpSyncPendingPositions' hover guard (it checked
    // _gpStylusDownPending.count AFTER this drained it), so a
    // stale retained hover synced right after the pen DOWN.
    _gpPendingHoverValid = NO;
    CGSize videoSize = [self getVideoAreaSize];
    for (UITouch* event in [_gpStylusDownPending copy]) {
        [_gpStylusDownPending removeObject:event];
        if (event.phase == UITouchPhaseEnded
            || event.phase == UITouchPhaseCancelled
            || [_gpStylusDownSent containsObject:event]) {
            continue; // never sent / already sent (Review-31)
        }
        CGPoint location = [self adjustCoordinatesForVideoArea:[event locationInView:self]];
        LiSendPenEvent(LI_TOUCH_EVENT_DOWN, LI_TOOL_TYPE_PEN, 0,
                       location.x / videoSize.width, location.y / videoSize.height,
                       [self gpPenPressure:event],
                       0.0f, 0.0f,
                       [self getRotationFromAzimuthAngle:[event azimuthAngleInView:self]],
                       [self getTiltFromAltitudeAngle:event.altitudeAngle]);
        [_gpStylusDownSent addObject:event]; // Review-31
        _gpHoverActive = NO;
        // Review-24: after the pre-replay cursor sync, so
        // the dedupe it seeded is already stale.
        [self gpInvalidateIndirectDedupeForPenPosition];
    }
}

- (void)sendStylusHoverEvent:(UIHoverGestureRecognizer*)gesture API_AVAILABLE(ios(13.0)) {
    uint8_t type;
    
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            type = LI_TOUCH_EVENT_HOVER;
            break;

        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            // Review-21 A1: cancelled/failed hover is a leave,
            // exactly like Ended. Returning here left the host
            // pen hovering forever (established) or synced a
            // stale retained hover at establishment (gated).
            type = LI_TOUCH_EVENT_HOVER_LEAVE;
            break;

        default:
            return;
    }

    [self gpCheckModalPresentation]; // Review-31: modal lag
    // Review-21 A1: a superseded view must neither send hover
    // into the new stream nor capture a retained hover for a
    // sync it no longer owns.
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        _gpPendingHoverValid = NO;
        return;
    }
    // Review-30: hover is a pen event — a host without pen
    // support must not receive it (contact already falls
    // back to normal touches there), and nothing hovers
    // behind a modal panel.
    // Review-31: hover-LEAVE is release-like (as pen UP):
    // dropping it while suspended/dragging left the host
    // pen hovering forever. Send it whenever a hover was
    // actually sent; a merely retained hover just clears.
    if (type == LI_TOUCH_EVENT_HOVER_LEAVE) {
        _gpPendingHoverValid = NO;
        if (_gpHoverActive
            && [GPInputGate gpIsEstablished]
            && (LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS)) {
            CGPoint gpLeaveLocation =
                [self adjustCoordinatesForVideoArea:[gesture locationInView:self]];
            CGSize gpLeaveSize = [self getVideoAreaSize];
            LiSendPenEvent(LI_TOUCH_EVENT_HOVER_LEAVE, LI_TOOL_TYPE_PEN, 0,
                           gpLeaveLocation.x / gpLeaveSize.width,
                           gpLeaveLocation.y / gpLeaveSize.height,
                           0.0f, 0.0f, 0.0f,
                           LI_ROT_UNKNOWN, LI_TILT_UNKNOWN);
            [self gpInvalidateIndirectDedupeForPenPosition];
        }
        _gpHoverActive = NO;
        return;
    }
    if (_gpInputSuspendedApplied
        || !(LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS)) {
        _gpPendingHoverValid = NO;
        return;
    }
    // Review-30: hover must not teleport the cursor out of
    // another source's drag, nor fire while the pencil is
    // down as a normal touch (classification the old
    // suppression missed).
    if ([GPInputGate gpAnyMouseButtonHeld]
        || _gpNormalPencilTouches.count > 0) {
        _gpPendingHoverValid = NO;
        return;
    }

    CGPoint location = [self adjustCoordinatesForVideoArea:[gesture locationInView:self]];
    CGSize videoSize = [self getVideoAreaSize];
    
    float distance = 0.0f;
#if defined(__IPHONE_16_1) || defined(__TVOS_16_1)
    if (@available(iOS 16.1, *)) {
        distance = gesture.zOffset;
    }
#endif
    
    uint16_t rotationAngle = LI_ROT_UNKNOWN;
    uint8_t tiltAngle = LI_TILT_UNKNOWN;
#if defined(__IPHONE_16_4) || defined(__TVOS_16_4)
    if (@available(iOS 16.4, *)) {
        rotationAngle = [self getRotationFromAzimuthAngle:[gesture azimuthAngleInView:self]];
        tiltAngle = [self getTiltFromAltitudeAngle:gesture.altitudeAngle];
    }
#endif
    
    if ([GPInputGate gpIsEstablished]) { // Review-14 A-F1
        // Review-20 A1: a live hover/leave supersedes any
        // retained pre-establishment hover.
        _gpPendingHoverValid = NO;
        // Review-23 L5: live hover (and hover-leave) while
        // the pen is down is not hover — sending it told
        // the host the pen lifted into hover mid-contact.
        // Review-22 A2 only suppressed the retained
        // pre-establishment capture.
        if (_gpStylusTouches.count > 0
            || _gpStylusDownPending.count > 0
            || _gpNormalPencilTouches.count > 0) { // Review-30
            return;
        }
        LiSendPenEvent(type, LI_TOOL_TYPE_PEN, 0, location.x / videoSize.width, location.y / videoSize.height,
                       distance, 0.0f, 0.0f, rotationAngle, tiltAngle);
        _gpHoverActive = type == LI_TOUCH_EVENT_HOVER; // Review-31
        [self gpInvalidateIndirectDedupeForPenPosition]; // Review-24
    } else if (type == LI_TOUCH_EVENT_HOVER
               && _gpStylusDownPending.count == 0
               && _gpStylusTouches.count == 0
               && _gpNormalPencilTouches.count == 0) { // Review-30
        // Review-20 A1: retain for the establishment sync.
        // Review-22 A2: never capture a hover while the pen
        // is down — it is not hovering, and the retained
        // hover would sync after the DOWN.
        _gpPendingHoverValid = YES;
        _gpPendingHoverLocation = [gesture locationInView:self];
        _gpPendingHoverDistance = distance;
        _gpPendingHoverRotation = rotationAngle;
        _gpPendingHoverTilt = tiltAngle;
    } else {
        // Hover-leave while gated: the pen is gone, so the
        // retained hover must not sync after establishment.
        _gpPendingHoverValid = NO;
    }
}

// Review-20 A1: sync retained positions at establishment,
// alongside gpSyncPendingPenDowns. A pen DOWN synced above
// supersedes a retained hover (the pen is touching, not
// hovering); the cursor position (absolute finger or
// indirect pointer, whichever reported last while gated)
// syncs regardless — a held button replayed by the gate
// must land at the retained spot, not wherever the host
// cursor happened to be.
// Review-22 A1: cursor-only sync, callable BEFORE the gate
// replays held mouse/keys at establishment. The retained
// position used to sync after the replay, so a held button
// pressed at the host cursor's old spot and only then moved.
// Owner-guarded like the rest; deliberately not established-
// guarded — connectionStarted (the caller) means the input
// channel is up, and establishment/replay follows immediately
// on the same main-queue block.
- (void)gpSyncPendingCursorPosition {
    if (![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpTeardownImminent // Review-31
        || [GPInputGate gpIsTeardownSuppressed]) {
        _gpPendingCursorValid = NO;
        return; // superseded view: the new stream owns input
    }
    if (!_gpPendingCursorValid) {
        return;
    }
    _gpPendingCursorValid = NO;
    CGSize videoSize = [self getVideoAreaSize];
    CGPoint normalized = [self adjustCoordinatesForVideoArea:_gpPendingCursorLocation];
    LiSendMousePositionEvent(normalized.x, normalized.y,
                             videoSize.width, videoSize.height);
    lastMouseX = normalized.x;
    lastMouseY = normalized.y;
    _gpLastMouseValid = YES; // Review-22 A3
    _gpLastMouseRelativeGeneration =
        [GPInputGate gpRelativeCursorMoveGeneration]; // Review-23 L1
}

- (void)gpSyncPendingPositions {
    if (![GPInputGate gpIsEstablished]
        || _gpInputSuspendedApplied // Review-30: flushes on resume
        || _gpTeardownImminent // Review-31
        || [GPInputGate gpIsTeardownSuppressed]
        || ![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return; // superseded view: the new stream owns input
    }
    CGSize videoSize = [self getVideoAreaSize];
    // Cursor normally already synced pre-replay (A1); this
    // catches a position retained in between.
    [self gpSyncPendingCursorPosition];
    if (_gpPendingHoverValid) {
        _gpPendingHoverValid = NO;
        // Review-30: retained hover must not sync after the
        // held-input replay moved/pressed at the retained
        // cursor spot, nor to a host without pen support.
        if (_gpStylusDownPending.count == 0
            && _gpStylusTouches.count == 0
            && _gpNormalPencilTouches.count == 0
            && ![GPInputGate gpAnyMouseButtonHeld]
            && (LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS)) {
            CGPoint location = [self adjustCoordinatesForVideoArea:_gpPendingHoverLocation];
            LiSendPenEvent(LI_TOUCH_EVENT_HOVER, LI_TOOL_TYPE_PEN, 0,
                           location.x / videoSize.width,
                           location.y / videoSize.height,
                           _gpPendingHoverDistance, 0.0f, 0.0f,
                           _gpPendingHoverRotation, _gpPendingHoverTilt);
            _gpHoverActive = YES; // Review-31
            [self gpInvalidateIndirectDedupeForPenPosition]; // Review-24
        }
    }
    [self gpFlushPendingMomentary]; // Review-30
}

#endif

// Review-4 A-M4/A-L5: the touches the mouse handler owns —
// everything the on-screen controls have not claimed. (No OSC on
// tvOS, and the OSC is forced Off in absolute-touch mode, whose
// handler needs the full set for its all-touches-ended check:
// every touch is the mouse handler's there.)
- (NSSet *)gpMouseTouches:(NSSet *)touches {
    if (onScreenControls == nil
        || [touchHandler isKindOfClass:[AbsoluteTouchHandler class]]) {
        return touches;
    }
    return [onScreenControls gpUnclaimedTouches:touches];
}

#if !TARGET_OS_TV
// Review-4 A-L5: send the pencil touches in the set as stylus
// events and return what remains, instead of returning early and
// dropping the OSC/mouse touches that shared the set. A pencil
// the host cannot take as a stylus stays in the set and is
// handled as a normal touch, as before.
- (NSSet *)gpTouchesAfterStylus:(NSSet *)touches {
    if (@available(iOS 13.4, *)) {
        if (_gpStylusTouches == nil) {
            _gpStylusTouches = [NSMutableSet set];
            _gpNormalPencilTouches = [NSMutableSet set];
        }
        NSMutableSet *remaining = [touches mutableCopy];
        for (UITouch* touch in touches) {
            if (touch.type != UITouchTypePencil) {
                continue;
            }
            // Review-11 A-L5: classify once, at Began, and
            // remember it (see the ivar comment). Later phases
            // follow the remembered class, never a fresh read
            // of the host flag.
            if (touch.phase == UITouchPhaseBegan) {
                if ([self sendStylusEvent:touch]) {
                    [_gpStylusTouches addObject:touch];
                    [_gpNormalPencilTouches removeObject:touch];
                    [remaining removeObject:touch];
                }
                else {
                    [_gpNormalPencilTouches addObject:touch];
                    [_gpStylusTouches removeObject:touch];
                }
            }
            else if ([_gpStylusTouches containsObject:touch]) {
                [self sendStylusEvent:touch force:YES];
                [remaining removeObject:touch];
                if (touch.phase == UITouchPhaseEnded
                    || touch.phase == UITouchPhaseCancelled) {
                    [_gpStylusTouches removeObject:touch];
                }
            }
            else if ([_gpNormalPencilTouches containsObject:touch]) {
                if (touch.phase == UITouchPhaseEnded
                    || touch.phase == UITouchPhaseCancelled) {
                    [_gpNormalPencilTouches removeObject:touch];
                }
                // Stays in remaining: the mouse/absolute handler
                // that saw its Began sees every later phase.
            }
            else {
                // No Began was seen for this touch (e.g. it began
                // before this view took over): classify now and
                // remember it for any remaining phases.
                if ([self sendStylusEvent:touch]) {
                    [remaining removeObject:touch];
                    if (touch.phase != UITouchPhaseEnded
                        && touch.phase != UITouchPhaseCancelled) {
                        [_gpStylusTouches addObject:touch];
                    }
                }
                else if (touch.phase != UITouchPhaseEnded
                         && touch.phase != UITouchPhaseCancelled) {
                    [_gpNormalPencilTouches addObject:touch];
                }
            }
        }
        return remaining;
    }
    return touches;
}

// Review-4 A-L5: split indirect-pointer (mouse) touches out of
// a set; the caller handles them as mouse-button events and
// continues with the direct touches that remain.
- (NSSet *)gpDirectTouches:(NSSet *)touches indirect:(NSMutableSet *)indirect {
    if (@available(iOS 13.4, *)) {
        NSMutableSet *direct = [touches mutableCopy];
        for (UITouch* touch in touches) {
            if (touch.type == UITouchTypeIndirectPointer) {
                [indirect addObject:touch];
                [direct removeObject:touch];
            }
        }
        return direct;
    }
    return touches;
}
#endif

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    // Review-28: owner only for touch forwarding. A
    // superseded view forwarded began/moved to its OSC and
    // mouse handler, whose gate sources (absolute:/relative:
    // <handler>) pressed/moved into the new session and
    // replayed at establishment; the three-finger keyboard
    // toggle fired too. Invalidate the handler instead, so
    // a hold begun before the swap releases now rather
    // than replaying. Ended/cancelled below still clear
    // the OSC, but release via invalidation, never via a
    // forwarded tap/rearm.
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        if ([touchHandler respondsToSelector:@selector(gpInvalidateTimers)]) {
            [(id)touchHandler gpInvalidateTimers];
        }
        return;
    }
    if (_gpActiveTouches == nil) {
        _gpActiveTouches = [NSMutableSet set];
    }
    [_gpActiveTouches unionSet:touches]; // Review-13 A7
    // Review-31: modal check BEFORE indirect-pointer
    // handling — a press in the presentation-lag window
    // used to send before suspension was applied.
    [self gpCheckModalPresentation];
    NSSet *remaining = touches;
#if !TARGET_OS_TV
    NSMutableSet *indirect = [NSMutableSet set];
    remaining = [self gpDirectTouches:touches indirect:indirect];
    if (indirect.count > 0) {
        [self handleMouseButtonEvent:BUTTON_ACTION_PRESS
                          forTouches:indirect
                           withEvent:event];
    }
    if (remaining.count == 0) {
        return;
    }
#else
    if ([self handleMouseButtonEvent:BUTTON_ACTION_PRESS
                          forTouches:touches
                           withEvent:event]) {
        return;
    }
#endif

    Log(LOG_D, @"Touch down");

    // Notify of user interaction and start expiration timer
    [self startInteractionTimer];
    // Review-12 A-L6: a stationary held touch is still user
    // interaction — without this the 2s timer expired under a
    // finger that never moved and interaction "ended".
    hasUserInteracted = YES;

    if (_gpConsumedTouches == nil) {
        _gpConsumedTouches = [NSMutableSet set];
    }
    for (UITouch *gpStale in [_gpConsumedTouches copy]) {
        if (gpStale.phase == UITouchPhaseEnded
            || gpStale.phase == UITouchPhaseCancelled) {
            [_gpConsumedTouches removeObject:gpStale];
        }
    }
    // Review-30: modal-suspended touches are consumed whole
    // (indirect releases/shadow were handled above); palm
    // touches (huge contact radius) are consumed so a palm
    // edge cannot click, scroll or press an OSC button.
    {
        NSMutableSet *gpConsumedNow = [NSMutableSet set];
        for (UITouch *touch in remaining) {
            BOOL gpPalm = NO;
#if !TARGET_OS_TV
            gpPalm = touch.type == UITouchTypeDirect
                && touch.majorRadius > [StreamView gpPalmRadiusThreshold];
#endif
            // Review-31: a fourth finger landing while the
            // three-finger gesture fingers are still down
            // is part of that gesture — consume it, or it
            // clicked / pressed OSC under the keyboard the
            // gesture just opened.
            BOOL gpGestureExtra = _gpKeyboardGestureTouches.count > 0
                && ![_gpKeyboardGestureTouches containsObject:touch];
            if (_gpInputSuspendedApplied || gpPalm || gpGestureExtra) {
                [gpConsumedNow addObject:touch];
            }
        }
        if (gpConsumedNow.count > 0) {
            [_gpConsumedTouches unionSet:gpConsumedNow];
            NSMutableSet *gpRest = [remaining mutableCopy];
            [gpRest minusSet:gpConsumedNow];
            remaining = gpRest;
            if (remaining.count == 0) {
                return;
            }
        }
    }

#if !TARGET_OS_TV
    remaining = [self gpTouchesAfterStylus:remaining];
#endif

    // Review-4 A-M4: partition instead of aggregate — the OSC
    // claims its fingers, the mouse handler gets only its own,
    // so a mixed OSC+mouse gesture is counted by mouse fingers
    // alone (no phantom right-click / scroll).
    [onScreenControls handleTouchDownEvent:remaining];
    // Review-32: a left-edge touch is NOT consumed here.
    // The old block consumed it whenever exit was
    // impossible (keyboard open, another finger down),
    // killing ordinary gameplay mouse drags that happened
    // to start at the left edge. Only a plausible exit
    // swipe is consumed, by gpConsumeEdgeExitSwipeTouch:
    // once the recognizer actually moves rightward.
    NSSet *mouseTouches = [self gpMouseTouches:remaining];
    if (mouseTouches.count > 0) {
        // Review-30: three-finger keyboard gesture, counted
        // coherently — mouse fingers only (OSC-claimed and
        // consumed/palm excluded), a normal-touch pencil
        // counts (it IS a mouse finger), a stylus pencil and
        // indirect pointer do not. On toggle the gesture's
        // fingers are consumed and the mouse handler's
        // in-progress gesture cancelled, so the same touches
        // cannot also click/right-click/scroll under the
        // keyboard they just toggled. The handler is NOT
        // forwarded this began at all.
        // Review-31: only THIS view's touches count toward
        // the gesture — allTouches also carries touches in
        // other views (keyboard/panel), which inflated the
        // count and leaked foreign touches into the
        // consumed sets, where their lift never arrives.
        NSMutableSet *gpOwnTouches = [NSMutableSet set];
        for (UITouch *touch in [event allTouches]) {
            if (touch.view == self) {
                [gpOwnTouches addObject:touch];
            }
        }
        NSMutableSet *allMouseTouches = [[self gpMouseTouches:gpOwnTouches] mutableCopy];
        NSMutableSet *gpNonGestureConsumed =
            [_gpConsumedTouches mutableCopy];
        [gpNonGestureConsumed minusSet:_gpKeyboardGestureTouches];
        [allMouseTouches minusSet:gpNonGestureConsumed];
#if !TARGET_OS_TV
        if (@available(iOS 13.4, *)) {
            for (UITouch *touch in [allMouseTouches copy]) {
                if (touch.type == UITouchTypeIndirectPointer
                    || [_gpStylusTouches containsObject:touch]) {
                    [allMouseTouches removeObject:touch];
                }
            }
        }
#endif
        BOOL gpCurrentIsMouse = NO;
        for (UITouch *touch in mouseTouches) {
            if ([allMouseTouches containsObject:touch]) {
                gpCurrentIsMouse = YES;
                break;
            }
        }
        if (allMouseTouches.count == 3 && gpCurrentIsMouse) {
            if (_gpKeyboardGestureTouches == nil) {
                _gpKeyboardGestureTouches = [NSMutableSet set];
            }
            [_gpConsumedTouches unionSet:allMouseTouches];
            [_gpKeyboardGestureTouches unionSet:allMouseTouches];
            if ([touchHandler respondsToSelector:
                    @selector(gpCancelCurrentGesture)]) {
                [(id)touchHandler gpCancelCurrentGesture];
            }
            [self toggleKeyboard];
            return;
        }
        [touchHandler touchesBegan:mouseTouches withEvent:event];
    }
}

// GameParks v2.18: the keyboard the three-finger tap toggles, as
// callable methods, so the stream screen's keyboard button and
// the stream menu's Open Keyboard go through exactly the same
// setup as the gesture.
- (void)toggleKeyboard {
    [self gpCheckModalPresentation]; // Review-30
    if (isInputingText) {
        Log(LOG_D, @"Closing the keyboard");
        [keyInputField resignFirstResponder];
        isInputingText = false;
        atomic_fetch_add(&gpKeyboardGenerationStorage, 1); // Review-30
        [self gpCancelPaste]; // Review-30: focus is leaving
    } else {
        [self showKeyboard];
    }
}

- (void)showKeyboard {
    [self gpCheckModalPresentation]; // Review-30: panel just dismissed
    if (isInputingText || _gpInputSuspendedApplied) {
        return;
    }
    atomic_fetch_add(&gpKeyboardGenerationStorage, 1); // Review-30
    Log(LOG_D, @"Opening the keyboard");
    // Prepare the textbox used to capture keyboard events.
    keyInputField.delegate = self;
    keyInputField.text = @"0";
#if !TARGET_OS_TV
                // Prepare the toolbar above the keyboard for more options
                UIToolbar *customToolbarView = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, self.bounds.size.width, 44)];
                
                UIBarButtonItem *doneBarButton = [self createButtonWithImageNamed:@"DoneIcon.png" backgroundColor:[UIColor clearColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x00 isToggleable:NO];
                UIBarButtonItem *windowsBarButton = [self createButtonWithImageNamed:@"WindowsIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x5B isToggleable:YES];
                UIBarButtonItem *tabBarButton = [self createButtonWithImageNamed:@"TabIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x09 isToggleable:NO];
                UIBarButtonItem *shiftBarButton = [self createButtonWithImageNamed:@"ShiftIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0xA0 isToggleable:YES];
                UIBarButtonItem *escapeBarButton = [self createButtonWithImageNamed:@"EscapeIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x1B isToggleable:NO];
                UIBarButtonItem *controlBarButton = [self createButtonWithImageNamed:@"ControlIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0xA2 isToggleable:YES];
                UIBarButtonItem *altBarButton = [self createButtonWithImageNamed:@"AltIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0xA4 isToggleable:YES];
                UIBarButtonItem *deleteBarButton = [self createButtonWithImageNamed:@"DeleteIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x2E isToggleable:NO];
                UIBarButtonItem *flexibleSpace = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];

                // v2.60: Phone/PC keyboard toggle, same
                // persisted choice as the stream menu. PC mode
                // swaps in the full keyboard inputView and
                // drops the now-redundant toolbar key buttons.
                NSInteger gpKeyboardMode = MIN(MAX([[NSUserDefaults standardUserDefaults]
                    integerForKey:@"GPKeyboardMode"], 0), 1);
                UISegmentedControl *keyboardType = [[UISegmentedControl alloc]
                    initWithItems:@[@"Phone", @"PC"]];
                keyboardType.selectedSegmentIndex = gpKeyboardMode;
                keyboardType.selectedSegmentTintColor =
                    [UIColor colorWithRed:63.0/255 green:216.0/255 blue:242.0/255 alpha:1];
                [keyboardType addTarget:self
                                 action:@selector(gpKeyboardTypeChanged:)
                       forControlEvents:UIControlEventValueChanged];
                UIBarButtonItem *keyboardTypeItem = [[UIBarButtonItem alloc]
                    initWithCustomView:keyboardType];
                keyInputField.inputView = (gpKeyboardMode == 1)
                    ? [self gpPcKeyboardView] : nil;

                _gpPcToolbarItems = @[doneBarButton, keyboardTypeItem, flexibleSpace];
                _gpPhoneToolbarItems = [NSArray arrayWithObjects:doneBarButton, keyboardTypeItem, windowsBarButton, escapeBarButton, tabBarButton, shiftBarButton, controlBarButton, altBarButton, deleteBarButton, flexibleSpace, nil];
                [customToolbarView setItems:(gpKeyboardMode == 1)
                    ? _gpPcToolbarItems : _gpPhoneToolbarItems];
                keyInputField.inputAccessoryView = customToolbarView;
#endif
                [keyInputField becomeFirstResponder];
                [keyInputField addTarget:self action:@selector(onKeyboardPressed:) forControlEvents:UIControlEventEditingChanged];
                
                // Undo causes issues for our state management, so turn it off
                [keyInputField.undoManager disableUndoRegistration];
                
                isInputingText = true;
}

- (UIBarButtonItem *)createButtonWithImageNamed:(NSString *)imageName backgroundColor:(UIColor *)backgroundColor target:(id)target action:(SEL)action keyCode:(NSInteger)keyCode isToggleable:(BOOL)isToggleable {
    UIImage *image = [UIImage imageNamed:imageName];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    [button setImage:image forState:UIControlStateNormal];
    button.frame = CGRectMake(0, 0, 30, 30);
    button.imageView.contentMode = UIViewContentModeScaleAspectFit;
    button.imageView.backgroundColor = backgroundColor;
    button.imageView.layer.cornerRadius = 10.0;
    button.imageEdgeInsets = UIEdgeInsetsMake(6, 6, 6, 6);
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    objc_setAssociatedObject(button, "keyCode", @(keyCode), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(button, "isToggleable", @(isToggleable), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Audit IN-34: a toggle the gate still holds (keyboard
    // reopened mid-chord) must look on, not off.
    BOOL gpHeld = isToggleable && keyCode != 0
        && [GPInputGate gpKeyHeldForSource:
                [NSString stringWithFormat:@"toolbar:%p", self]
                                   keycode:(short)(0x8000 | keyCode)];
    objc_setAssociatedObject(button, "isOn", @(gpHeld), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (gpHeld) {
        button.imageView.backgroundColor = [UIColor lightGrayColor];
    }
    UIBarButtonItem *barButton = [[UIBarButtonItem alloc] initWithCustomView:button];
    return barButton;
}

- (void)gpDispatchToolbarMomentary:(short)keyCode {
    [self gpDispatchToolbarMomentary:keyCode cancelPaste:YES];
}
- (void)gpDispatchToolbarMomentary:(short)keyCode
                       cancelPaste:(BOOL)cancelPaste {
    [self gpDispatchToolbarMomentary:keyCode modifier:0
                         cancelPaste:cancelPaste];
}
// v2.60: modifier-carrying variant for the PC keyboard's
// pre-establishment chords — the queued momentary must
// replay WITH its modifier mask, or Ctrl+C queued before
// connection lands as a plain C (the latched modifier's
// gate record is released on the key's lift, before
// establishment ever replays it).
- (void)gpDispatchToolbarMomentary:(short)keyCode
                          modifier:(char)modifier
                       cancelPaste:(BOOL)cancelPaste {
    [self gpCheckModalPresentation]; // Review-31: modal lag
    if (![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpInputSuspendedApplied) {
        return;
    }
    // Review-31: a live toolbar tap (Esc included) cancels
    // an in-flight paste instead of queueing behind it.
    if (cancelPaste) {
        [self gpCancelPaste];
    }
    if (![GPInputGate gpIsEstablished]) {
        [self gpQueuePendingMomentary:
            @{@"type": @"toolbar", @"keycode": @(keyCode),
              @"modifier": @((int)modifier)}];
        return;
    }
    NSUInteger gpGeneration = [StreamView gpCurrentKeyGeneration];
    NSUInteger gpGateGeneration = [GPInputGate gpGeneration];
    NSUInteger gpMomentaryGeneration =
        atomic_load(&gpMomentaryGenerationStorage); // Review-31
    NSString *source = [NSString stringWithFormat:@"toolbar:%p", self];
    dispatch_async([StreamView gpKeyQueue], ^{
        if (gpGeneration != [StreamView gpCurrentKeyGeneration]
            || gpMomentaryGeneration
                != atomic_load(&gpMomentaryGenerationStorage)
            || [GPInputGate gpIsInputSuspended]
            || ![GPInputGate gpIsEstablished]) {
            return; // queued before a panel: never lands after
        }
        if (![GPInputGate gpKey:keyCode down:YES modifier:modifier
            nonNormalized:NO source:source
            onlyIfGeneration:gpGateGeneration]) {
            return;
        }
        usleep(50 * 1000);
        [GPInputGate gpKey:keyCode down:NO modifier:modifier
            nonNormalized:NO source:source];
    });
}

// GameParks v2.60: full PC keyboard as the key field's
// inputView (the phone keyboard stays the default; the
// toolbar segmented control and the stream menu switch, and
// the choice persists in "GPKeyboardMode"). Keys send Win32
// VK codes through the same GPInputGate "toolbar:<view>"
// source as the phone keyboard's toolbar toggles, so held
// state replays across establishment/restart and cleanup
// releases it exactly like a toolbar modifier. Modifiers
// latch one-shot (tap Ctrl, tap C), double-tap locks, and
// holding a modifier while tapping another key chords
// without latching. Shift/Caps relabel the keys.
- (UIColor*) gpPcKeyColor {
    return [UIColor colorWithRed:23.0/255 green:27.0/255 blue:41.0/255 alpha:1];
}
- (UIColor*) gpPcAccentColor {
    return [UIColor colorWithRed:63.0/255 green:216.0/255 blue:242.0/255 alpha:1];
}

- (NSDictionary*) gpPcKeySpec:(NSString*)label shifted:(NSString*)shifted
                           vk:(int)vk weight:(float)weight
                          mod:(int)mod extended:(BOOL)extended {
    return @{@"label": label, @"shifted": shifted ?: label,
             @"vk": @(vk), @"weight": @(weight),
             @"mod": @(mod), @"ext": @(extended)};
}

- (NSArray<NSArray<NSDictionary*>*>*) gpPcKeyboardRows {
    NSMutableArray* functionRow = [NSMutableArray array];
    [functionRow addObject:[self gpPcKeySpec:@"Esc" shifted:nil vk:0x1B weight:1 mod:0 extended:NO]];
    for (int i = 0; i < 12; i++) {
        [functionRow addObject:[self gpPcKeySpec:
            [NSString stringWithFormat:@"F%d", i + 1]
            shifted:nil vk:0x70 + i weight:1 mod:0 extended:NO]];
    }
    [functionRow addObject:[self gpPcKeySpec:@"Del" shifted:nil vk:0x2E weight:1 mod:0 extended:YES]];
    [functionRow addObject:[self gpPcKeySpec:@"Home" shifted:nil vk:0x24 weight:1 mod:0 extended:YES]];
    [functionRow addObject:[self gpPcKeySpec:@"End" shifted:nil vk:0x23 weight:1 mod:0 extended:YES]];
    [functionRow addObject:[self gpPcKeySpec:@"PgUp" shifted:nil vk:0x21 weight:1 mod:0 extended:YES]];
    [functionRow addObject:[self gpPcKeySpec:@"PgDn" shifted:nil vk:0x22 weight:1 mod:0 extended:YES]];
    // Audit IN-32: previously missing keys.
    [functionRow addObject:[self gpPcKeySpec:@"Ins" shifted:nil vk:0x2D weight:1 mod:0 extended:YES]];
    [functionRow addObject:[self gpPcKeySpec:@"PrtSc" shifted:nil vk:0x2C weight:1 mod:0 extended:YES]];
    [functionRow addObject:[self gpPcKeySpec:@"ScrLk" shifted:nil vk:0x91 weight:1 mod:0 extended:NO]];
    [functionRow addObject:[self gpPcKeySpec:@"Pause" shifted:nil vk:0x13 weight:1 mod:0 extended:NO]];
    [functionRow addObject:[self gpPcKeySpec:@"NumLk" shifted:nil vk:0x90 weight:1 mod:0 extended:NO]];

    NSArray* numberRow = @[
        [self gpPcKeySpec:@"`" shifted:@"~" vk:0xC0 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"1" shifted:@"!" vk:0x31 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"2" shifted:@"@" vk:0x32 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"3" shifted:@"#" vk:0x33 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"4" shifted:@"$" vk:0x34 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"5" shifted:@"%" vk:0x35 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"6" shifted:@"^" vk:0x36 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"7" shifted:@"&" vk:0x37 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"8" shifted:@"*" vk:0x38 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"9" shifted:@"(" vk:0x39 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"0" shifted:@")" vk:0x30 weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"-" shifted:@"_" vk:0xBD weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"=" shifted:@"+" vk:0xBB weight:1 mod:0 extended:NO],
        [self gpPcKeySpec:@"⌫" shifted:nil vk:0x08 weight:2 mod:0 extended:NO],
    ];

    NSMutableArray* topRow = [NSMutableArray array];
    [topRow addObject:[self gpPcKeySpec:@"Tab" shifted:nil vk:0x09 weight:1.5 mod:0 extended:NO]];
    for (NSString* letter in @[@"Q",@"W",@"E",@"R",@"T",@"Y",@"U",@"I",@"O",@"P"]) {
        [topRow addObject:[self gpPcKeySpec:letter.lowercaseString
            shifted:letter vk:[letter characterAtIndex:0]
            weight:1 mod:0 extended:NO]];
    }
    [topRow addObject:[self gpPcKeySpec:@"[" shifted:@"{" vk:0xDB weight:1 mod:0 extended:NO]];
    [topRow addObject:[self gpPcKeySpec:@"]" shifted:@"}" vk:0xDD weight:1 mod:0 extended:NO]];
    [topRow addObject:[self gpPcKeySpec:@"\\" shifted:@"|" vk:0xDC weight:1.5 mod:0 extended:NO]];

    NSMutableArray* homeRow = [NSMutableArray array];
    [homeRow addObject:[self gpPcKeySpec:@"Caps" shifted:nil vk:0x14 weight:1.75 mod:0 extended:NO]];
    for (NSString* letter in @[@"A",@"S",@"D",@"F",@"G",@"H",@"J",@"K",@"L"]) {
        [homeRow addObject:[self gpPcKeySpec:letter.lowercaseString
            shifted:letter vk:[letter characterAtIndex:0]
            weight:1 mod:0 extended:NO]];
    }
    [homeRow addObject:[self gpPcKeySpec:@";" shifted:@":" vk:0xBA weight:1 mod:0 extended:NO]];
    [homeRow addObject:[self gpPcKeySpec:@"'" shifted:@"\"" vk:0xDE weight:1 mod:0 extended:NO]];
    [homeRow addObject:[self gpPcKeySpec:@"Enter" shifted:nil vk:0x0D weight:2.25 mod:0 extended:NO]];

    NSMutableArray* bottomRow = [NSMutableArray array];
    [bottomRow addObject:[self gpPcKeySpec:@"Shift" shifted:nil vk:0xA0 weight:2.25 mod:MODIFIER_SHIFT extended:NO]];
    for (NSString* letter in @[@"Z",@"X",@"C",@"V",@"B",@"N",@"M"]) {
        [bottomRow addObject:[self gpPcKeySpec:letter.lowercaseString
            shifted:letter vk:[letter characterAtIndex:0]
            weight:1 mod:0 extended:NO]];
    }
    [bottomRow addObject:[self gpPcKeySpec:@"," shifted:@"<" vk:0xBC weight:1 mod:0 extended:NO]];
    [bottomRow addObject:[self gpPcKeySpec:@"." shifted:@">" vk:0xBE weight:1 mod:0 extended:NO]];
    [bottomRow addObject:[self gpPcKeySpec:@"/" shifted:@"?" vk:0xBF weight:1 mod:0 extended:NO]];
    [bottomRow addObject:[self gpPcKeySpec:@"Shift" shifted:nil vk:0xA1 weight:1.75 mod:MODIFIER_SHIFT extended:YES]];
    [bottomRow addObject:[self gpPcKeySpec:@"↑" shifted:nil vk:0x26 weight:1 mod:0 extended:YES]];

    NSArray* spaceRow = @[
        [self gpPcKeySpec:@"Ctrl" shifted:nil vk:0xA2 weight:1.25 mod:MODIFIER_CTRL extended:NO],
        [self gpPcKeySpec:@"Win" shifted:nil vk:0x5B weight:1.25 mod:MODIFIER_META extended:YES],
        [self gpPcKeySpec:@"Alt" shifted:nil vk:0xA4 weight:1.25 mod:MODIFIER_ALT extended:NO],
        [self gpPcKeySpec:@"Space" shifted:nil vk:0x20 weight:5 mod:0 extended:NO],
        [self gpPcKeySpec:@"Alt" shifted:nil vk:0xA5 weight:1 mod:MODIFIER_ALT extended:YES],
        [self gpPcKeySpec:@"Win" shifted:nil vk:0x5C weight:1 mod:MODIFIER_META extended:YES],
        [self gpPcKeySpec:@"Menu" shifted:nil vk:0x5D weight:1 mod:0 extended:YES],
        [self gpPcKeySpec:@"Ctrl" shifted:nil vk:0xA3 weight:1.25 mod:MODIFIER_CTRL extended:YES],
        [self gpPcKeySpec:@"←" shifted:nil vk:0x25 weight:1 mod:0 extended:YES],
        [self gpPcKeySpec:@"↓" shifted:nil vk:0x28 weight:1 mod:0 extended:YES],
        [self gpPcKeySpec:@"→" shifted:nil vk:0x27 weight:1 mod:0 extended:YES],
    ];

    // Audit IN-32: numpad row (VK_NUMPAD0-9, operators).
    NSMutableArray* numpadRow = [NSMutableArray array];
    for (int i = 0; i <= 9; i++) {
        [numpadRow addObject:[self gpPcKeySpec:
            [NSString stringWithFormat:@"N%d", i]
            shifted:nil vk:0x60 + i weight:1 mod:0 extended:NO]];
    }
    [numpadRow addObject:[self gpPcKeySpec:@"N*" shifted:nil vk:0x6A weight:1 mod:0 extended:NO]];
    [numpadRow addObject:[self gpPcKeySpec:@"N+" shifted:nil vk:0x6B weight:1 mod:0 extended:NO]];
    [numpadRow addObject:[self gpPcKeySpec:@"N-" shifted:nil vk:0x6D weight:1 mod:0 extended:NO]];
    [numpadRow addObject:[self gpPcKeySpec:@"N." shifted:nil vk:0x6E weight:1 mod:0 extended:NO]];
    [numpadRow addObject:[self gpPcKeySpec:@"N/" shifted:nil vk:0x6F weight:1 mod:0 extended:YES]];
    [numpadRow addObject:[self gpPcKeySpec:@"NEnter" shifted:nil vk:0x0D weight:1.5 mod:0 extended:YES]];

    return @[functionRow, numberRow, topRow, homeRow, bottomRow, spaceRow, numpadRow];
}

- (UIView*) gpPcKeyboardView {
    if (_gpPcKeyboardView != nil) {
        return _gpPcKeyboardView;
    }
    _gpPcLatchedMods = [NSMutableSet set];
    _gpPcLockedMods = [NSMutableSet set];
    _gpPcHeldMods = [NSMutableSet set];
    _gpPcModUsed = [NSMutableSet set];
    _gpPcModTapAction = [NSMutableDictionary dictionary];
    _gpPcModLatchTime = [NSMutableDictionary dictionary];
    _gpPcKeyDownMask = [NSMutableDictionary dictionary];
    _gpPcKeyRefCounts = [NSMutableDictionary dictionary];
    _gpPcKeyButtons = [NSMutableArray array];

    UIView* keyboard = [[UIView alloc] initWithFrame:
        CGRectMake(0, 0, self.bounds.size.width, 288)]; // IN-32 numpad row
    keyboard.backgroundColor =
        [UIColor colorWithRed:5.0/255 green:6.0/255 blue:10.0/255 alpha:1];
    keyboard.autoresizingMask = UIViewAutoresizingFlexibleWidth;

    UIStackView* rowsStack = [[UIStackView alloc] init];
    rowsStack.axis = UILayoutConstraintAxisVertical;
    rowsStack.spacing = 4;
    rowsStack.distribution = UIStackViewDistributionFill;
    rowsStack.alignment = UIStackViewAlignmentFill;
    rowsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [keyboard addSubview:rowsStack];
    [NSLayoutConstraint activateConstraints:@[
        [rowsStack.topAnchor constraintEqualToAnchor:keyboard.topAnchor constant:6],
        [rowsStack.bottomAnchor constraintEqualToAnchor:keyboard.safeAreaLayoutGuide.bottomAnchor constant:-6],
        [rowsStack.leadingAnchor constraintEqualToAnchor:keyboard.safeAreaLayoutGuide.leadingAnchor constant:6],
        [rowsStack.trailingAnchor constraintEqualToAnchor:keyboard.safeAreaLayoutGuide.trailingAnchor constant:-6],
    ]];

    NSArray<NSArray<NSDictionary*>*>* rows = [self gpPcKeyboardRows];
    NSArray<NSNumber*>* rowWeights = @[@0.8, @1, @1, @1, @1, @1, @0.8];
    float totalRowWeight = 6.6f;
    for (NSUInteger r = 0; r < rows.count; r++) {
        UIStackView* rowStack = [[UIStackView alloc] init];
        rowStack.axis = UILayoutConstraintAxisHorizontal;
        rowStack.spacing = 4;
        rowStack.distribution = UIStackViewDistributionFill;
        rowStack.alignment = UIStackViewAlignmentFill;
        [rowsStack addArrangedSubview:rowStack];
        NSLayoutConstraint* rowHeight = [rowStack.heightAnchor
            constraintEqualToAnchor:rowsStack.heightAnchor
            multiplier:[rowWeights[r] floatValue] / totalRowWeight
            constant:-4];
        rowHeight.priority = UILayoutPriorityDefaultHigh;
        rowHeight.active = YES;

        float totalWeight = 0;
        for (NSDictionary* spec in rows[r]) {
            totalWeight += [spec[@"weight"] floatValue];
        }
        for (NSDictionary* spec in rows[r]) {
            UIButton* key = [UIButton buttonWithType:UIButtonTypeCustom];
            [key setTitle:spec[@"label"] forState:UIControlStateNormal];
            [key setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            key.titleLabel.font = [UIFont systemFontOfSize:15
                weight:UIFontWeightSemibold];
            key.titleLabel.adjustsFontSizeToFitWidth = YES;
            key.titleLabel.minimumScaleFactor = 0.55;
            key.titleLabel.numberOfLines = 1;
            key.backgroundColor = [self gpPcKeyColor];
            key.layer.cornerRadius = 6;
            key.accessibilityLabel = spec[@"label"];
            objc_setAssociatedObject(key, "gpPcSpec", spec,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [key addTarget:self action:@selector(gpPcKeyDown:)
                forControlEvents:UIControlEventTouchDown];
            [key addTarget:self action:@selector(gpPcKeyUp:)
                forControlEvents:UIControlEventTouchUpInside
                    | UIControlEventTouchUpOutside
                    | UIControlEventTouchCancel];
            [rowStack addArrangedSubview:key];
            NSLayoutConstraint* keyWidth = [key.widthAnchor
                constraintEqualToAnchor:rowStack.widthAnchor
                multiplier:[spec[@"weight"] floatValue] / totalWeight
                constant:-4];
            keyWidth.priority = UILayoutPriorityDefaultHigh;
            keyWidth.active = YES;
            [_gpPcKeyButtons addObject:key];
        }
    }
    _gpPcKeyboardView = keyboard;
    [self gpPcRefreshKeyVisuals];
    return keyboard;
}

- (char) gpPcModifierMask {
    char mask = 0;
    NSMutableSet<NSNumber*>* active = [NSMutableSet set];
    [active unionSet:_gpPcLatchedMods];
    [active unionSet:_gpPcLockedMods];
    [active unionSet:_gpPcHeldMods];
    for (UIButton* key in _gpPcKeyButtons) {
        NSDictionary* spec = objc_getAssociatedObject(key, "gpPcSpec");
        if ([active containsObject:spec[@"vk"]]) {
            mask |= (char)[spec[@"mod"] intValue];
        }
    }
    return mask;
}

- (void) gpPcRefreshKeyVisuals {
    BOOL shiftActive = ([self gpPcModifierMask] & MODIFIER_SHIFT) != 0;
    for (UIButton* key in _gpPcKeyButtons) {
        NSDictionary* spec = objc_getAssociatedObject(key, "gpPcSpec");
        int vk = [spec[@"vk"] intValue];
        BOOL isLetter = vk >= 0x41 && vk <= 0x5A;
        BOOL shifted = isLetter ? (shiftActive != _gpPcCapsOn) : shiftActive;
        [key setTitle:(shifted ? spec[@"shifted"] : spec[@"label"])
             forState:UIControlStateNormal];
        BOOL latched = [_gpPcLatchedMods containsObject:@(vk)]
            || [_gpPcLockedMods containsObject:@(vk)]
            || (vk == 0x14 && _gpPcCapsOn);
        BOOL held = [_gpPcHeldMods containsObject:@(vk)]
            || _gpPcKeyDownMask[@(vk)] != nil;
        if (latched) {
            key.backgroundColor = [self gpPcAccentColor];
            [key setTitleColor:
                [UIColor colorWithRed:4.0/255 green:34.0/255 blue:43.0/255 alpha:1]
                forState:UIControlStateNormal];
        } else if (held) {
            key.backgroundColor =
                [UIColor colorWithRed:35.0/255 green:42.0/255 blue:61.0/255 alpha:1];
            [key setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        } else {
            key.backgroundColor = [self gpPcKeyColor];
            [key setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        }
    }
}

- (NSString*) gpPcKeySource {
    return [NSString stringWithFormat:@"toolbar:%p", self];
}

- (void) gpPcSendKey:(int)vk down:(BOOL)down modifier:(char)modifier {
    [GPInputGate gpKey:(short)(0x8000 | vk) down:down modifier:modifier
        nonNormalized:NO source:[self gpPcKeySource]];
    if (down) {
        [keysDown addObject:@(vk)];
    } else {
        [keysDown removeObject:@(vk)];
    }
}

// Release one-shot latched modifiers after a normal key
// completes; locked modifiers stay until tapped off.
- (void) gpPcReleaseLatchedMods {
    for (NSNumber* vkNum in [_gpPcLatchedMods copy]) {
        int vk = [vkNum intValue];
        char mask = 0;
        for (UIButton* key in _gpPcKeyButtons) {
            NSDictionary* spec = objc_getAssociatedObject(key, "gpPcSpec");
            if ([spec[@"vk"] intValue] == vk) {
                mask = (char)[spec[@"mod"] intValue]
                    | ([spec[@"ext"] boolValue] ? MODIFIER_EXTENDED : 0);
                break;
            }
        }
        [self gpPcSendKey:vk down:NO modifier:mask];
    }
    [_gpPcLatchedMods removeAllObjects];
}

- (void) gpPcStopKeyRepeat {
    [_gpPcRepeatTimer invalidate];
    _gpPcRepeatTimer = nil;
    _gpPcRepeatVk = 0;
}

- (void) gpPcKeyboardResetState {
    [self gpPcStopKeyRepeat];
    [_gpPcKeyRefCounts removeAllObjects]; // Audit IN-32
    // Audit R-18/IN-31: Caps state must not desync from
    // the host — if this keyboard turned Caps on, turn it
    // back off on reset instead of leaving the host in
    // Caps with the next keyboard showing it off.
    if (_gpPcCapsOn) {
        _gpPcCapsOn = NO;
        if ([GPInputGate gpIsEstablished]
            && [GPInputGate gpIsOwner:_gpControllerSupport]) {
            [self gpPcSendKey:0x14 down:YES modifier:0];
            [self gpPcSendKey:0x14 down:NO modifier:0];
        }
    }
    [_gpPcLatchedMods removeAllObjects];
    [_gpPcLockedMods removeAllObjects];
    [_gpPcHeldMods removeAllObjects];
    [_gpPcModUsed removeAllObjects];
    [_gpPcModTapAction removeAllObjects];
    [_gpPcKeyDownMask removeAllObjects];
    [self gpPcRefreshKeyVisuals];
}

// Audit IN-32: auto-repeat for a held normal key (450 ms
// delay, then ~20/s), re-sending KEY_DOWN through the gate
// so held state/replay/cleanup are untouched.
- (void) gpPcStartRepeatForVk:(int)vk {
    [_gpPcRepeatTimer invalidate];
    _gpPcRepeatVk = vk;
    __weak typeof(self) weakSelf = self;
    _gpPcRepeatTimer = [NSTimer
        scheduledTimerWithTimeInterval:0.45 repeats:NO
        block:^(NSTimer *timer) {
            StreamView *strongSelf = weakSelf;
            if (strongSelf == nil
                || strongSelf->_gpPcKeyDownMask[@(vk)] == nil) {
                return;
            }
            strongSelf->_gpPcRepeatTimer = [NSTimer
                scheduledTimerWithTimeInterval:0.05 repeats:YES
                block:^(NSTimer *repeatTimer) {
                    StreamView *innerSelf = weakSelf;
                    if (innerSelf == nil
                        || innerSelf->_gpPcKeyDownMask[@(vk)] == nil
                        || ![GPInputGate gpIsOwner:innerSelf->_gpControllerSupport]) {
                        [repeatTimer invalidate];
                        return;
                    }
                    [GPInputGate gpRepeatKey:(short)(0x8000 | vk)
                                      source:[innerSelf gpPcKeySource]];
                }];
            strongSelf->_gpPcRepeatTimer.tolerance = 0.01;
        }];
    _gpPcRepeatTimer.tolerance = 0.05;
}
- (void) gpPcStopRepeatForVk:(int)vk {
    if (_gpPcRepeatVk == vk) {
        [_gpPcRepeatTimer invalidate];
        _gpPcRepeatTimer = nil;
        _gpPcRepeatVk = 0;
    }
}

- (void) gpPcKeyDown:(UIButton*)sender {
    [self gpCheckModalPresentation]; // Review-31: modal lag
    if (![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpInputSuspendedApplied) {
        return;
    }
    [self gpCancelPaste]; // live input cancels a paste
    NSDictionary* spec = objc_getAssociatedObject(sender, "gpPcSpec");
    int vk = [spec[@"vk"] intValue];
    int mod = [spec[@"mod"] intValue];
    char extBit = [spec[@"ext"] boolValue] ? MODIFIER_EXTENDED : 0;

    if (vk == 0x14) { // Caps Lock toggles on the host
        _gpPcCapsOn = !_gpPcCapsOn;
        if ([GPInputGate gpIsEstablished]) {
            [self gpPcSendKey:vk down:YES modifier:0];
            [self gpPcSendKey:vk down:NO modifier:0];
        } else {
            [self gpDispatchToolbarMomentary:(short)(0x8000 | vk)];
        }
        [self gpPcRefreshKeyVisuals];
        return;
    }
    if (mod != 0) {
        NSNumber* vkNum = @(vk);
        if ([_gpPcLockedMods containsObject:vkNum]
            || [_gpPcLatchedMods containsObject:vkNum]) {
            // Second tap: a quick one locks a one-shot latch;
            // any other second tap clears latch/lock on lift.
            NSTimeInterval latchedAt =
                [_gpPcModLatchTime[vkNum] doubleValue];
            BOOL quickRelatch = [_gpPcLatchedMods containsObject:vkNum]
                && latchedAt > 0
                && [NSDate timeIntervalSinceReferenceDate] - latchedAt < 0.35;
            _gpPcModTapAction[vkNum] = quickRelatch ? @"lock" : @"clear";
            [_gpPcHeldMods addObject:vkNum];
            [self gpPcRefreshKeyVisuals];
            return;
        }
        [_gpPcHeldMods addObject:vkNum];
        [_gpPcModUsed removeObject:vkNum];
        [self gpPcSendKey:vk down:YES modifier:(char)mod | extBit];
        [self gpPcRefreshKeyVisuals];
        return;
    }
    // Normal key: held modifiers chord with it.
    // Audit IN-32: two fingers on the same key refcount —
    // the first lift no longer releases under the second.
    if (_gpPcKeyRefCounts == nil) {
        _gpPcKeyRefCounts = [NSMutableDictionary dictionary];
    }
    _gpPcKeyRefCounts[@(vk)] = @([_gpPcKeyRefCounts[@(vk)] intValue] + 1);
    if ([_gpPcKeyRefCounts[@(vk)] intValue] > 1) {
        [self gpPcRefreshKeyVisuals];
        return;
    }
    [_gpPcModUsed unionSet:_gpPcHeldMods];
    char mask = [self gpPcModifierMask] | extBit;
    if ([GPInputGate gpIsEstablished]) {
        _gpPcKeyDownMask[@(vk)] = @(mask);
        [self gpPcSendKey:vk down:YES modifier:mask];
        // Audit R-18/IN-32: hold-to-repeat like a real
        // keyboard (450 ms, then ~20/s), replaying the
        // gate's recorded spec so modifiers ride along.
        [self gpPcStartRepeatForVk:vk];
    } else {
        // Pre-establishment tap: on lift, queue the
        // momentary pair like a toolbar tap instead of
        // losing it. The 0x100 bit marks "not yet sent"
        // and the low byte keeps the chord mask, so the
        // queued pair replays with its modifiers even
        // though the latched modifiers' gate records are
        // released on lift, before establishment.
        _gpPcKeyDownMask[@(vk)] = @(0x100 | (unsigned char)mask);
    }
    [self gpPcRefreshKeyVisuals];
}

- (void) gpPcKeyUp:(UIButton*)sender {
    NSDictionary* spec = objc_getAssociatedObject(sender, "gpPcSpec");
    int vk = [spec[@"vk"] intValue];
    int mod = [spec[@"mod"] intValue];
    char extBit = [spec[@"ext"] boolValue] ? MODIFIER_EXTENDED : 0;
    NSNumber* vkNum = @(vk);

    if (vk == 0x14) {
        return; // Caps acted on touch-down
    }
    if (mod != 0) {
        // A lift whose press never registered (refused
        // down, keyboard reset under a held finger) must
        // not latch a modifier that was never sent down.
        if (![_gpPcHeldMods containsObject:vkNum]
            && _gpPcModTapAction[vkNum] == nil) {
            return;
        }
        [_gpPcHeldMods removeObject:vkNum];
        NSString* action = _gpPcModTapAction[vkNum];
        [_gpPcModTapAction removeObjectForKey:vkNum];
        if ([action isEqualToString:@"lock"]) {
            [_gpPcLatchedMods removeObject:vkNum];
            [_gpPcLockedMods addObject:vkNum];
        } else if ([action isEqualToString:@"clear"]) {
            [_gpPcLatchedMods removeObject:vkNum];
            [_gpPcLockedMods removeObject:vkNum];
            [self gpPcSendKey:vk down:NO modifier:(char)mod | extBit];
        } else if ([_gpPcModUsed containsObject:vkNum]) {
            // Chorded while held: release, do not latch.
            [_gpPcModUsed removeObject:vkNum];
            [self gpPcSendKey:vk down:NO modifier:(char)mod | extBit];
        } else {
            // Plain tap: latch one-shot, key stays down.
            [_gpPcLatchedMods addObject:vkNum];
            _gpPcModLatchTime[vkNum] =
                @([NSDate timeIntervalSinceReferenceDate]);
        }
        [self gpPcRefreshKeyVisuals];
        return;
    }
    // Audit IN-32: only the last finger lifts the key.
    int gpRefCount = [_gpPcKeyRefCounts[vkNum] intValue];
    if (gpRefCount > 1) {
        _gpPcKeyRefCounts[vkNum] = @(gpRefCount - 1);
        [self gpPcRefreshKeyVisuals];
        return;
    }
    [_gpPcKeyRefCounts removeObjectForKey:vkNum];
    [self gpPcStopRepeatForVk:vk];
    NSNumber* downMask = _gpPcKeyDownMask[vkNum];
    [_gpPcKeyDownMask removeObjectForKey:vkNum];
    if (downMask == nil) {
        return; // down was refused (modal/owner); nothing held
    }
    if ([downMask intValue] & 0x100) {
        // Pressed before establishment: dispatch the
        // momentary pair with the chord mask captured at
        // press time (queues if still unestablished).
        [self gpDispatchToolbarMomentary:(short)(0x8000 | vk)
                                modifier:(char)([downMask intValue] & 0xFF)
                             cancelPaste:NO];
    } else {
        [self gpPcSendKey:vk down:NO modifier:(char)[downMask intValue]];
    }
    [self gpPcReleaseLatchedMods];
    [self gpPcRefreshKeyVisuals];
}

- (void) gpKeyboardTypeChanged:(UISegmentedControl*)sender {
    NSInteger mode = sender.selectedSegmentIndex == 1 ? 1 : 0;
    [[NSUserDefaults standardUserDefaults] setInteger:mode
                                               forKey:@"GPKeyboardMode"];
    if (mode == 1) {
        keyInputField.inputView = [self gpPcKeyboardView];
    } else {
        // No invisible held/latched keys in phone mode:
        // release everything the PC keyboard sent down
        // (a finger can hold a key while another taps
        // this toggle), then reset the latch state.
        for (NSNumber* vkNum in [_gpPcKeyDownMask copy]) {
            int downMask = [_gpPcKeyDownMask[vkNum] intValue];
            if (!(downMask & 0x100)) {
                [self gpPcSendKey:[vkNum intValue] down:NO
                         modifier:(char)downMask];
            }
        }
        [self gpPcReleaseLatchedMods];
        for (NSNumber* vkNum in [_gpPcLockedMods copy]) {
            [self gpPcSendKey:[vkNum intValue] down:NO modifier:0];
        }
        for (NSNumber* vkNum in [_gpPcHeldMods copy]) {
            [self gpPcSendKey:[vkNum intValue] down:NO modifier:0];
        }
        [self gpPcKeyboardResetState];
        keyInputField.inputView = nil;
    }
    // Restore the matching toolbar row: Phone gets the
    // shortcut buttons back, PC drops them (its keyboard
    // has those keys). Without this, opening in PC mode
    // then switching to Phone left only X + Phone/PC.
    UIToolbar* toolbar = (UIToolbar*)keyInputField.inputAccessoryView;
    if ([toolbar isKindOfClass:[UIToolbar class]]) {
        NSArray* items = (mode == 1)
            ? _gpPcToolbarItems : _gpPhoneToolbarItems;
        if (items != nil) {
            [toolbar setItems:items animated:NO];
        }
    }
    [keyInputField reloadInputViews];
}

- (void)toolbarButtonClicked:(UIButton *)sender {
    // Review-24: a superseded view's toolbar must not press
    // (or release) toggles into the new stream's session —
    // its held toggles were already dropped at the new
    // claim, and a late tap here re-created them as phantom
    // keys under a source no visible button owns.
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return;
    }
    // Review-32: refresh BEFORE the suspended drop. The
    // old order dropped a toolbar tap in the dismissal-lag
    // window (panel gone, suspension not yet lifted by
    // the timer) even though the refresh below would
    // have resumed first.
    [self gpCheckModalPresentation]; // Review-31: modal lag
    if (_gpInputSuspendedApplied) { // Review-30: behind panel
        return;
    }
    [self gpCancelPaste]; // Review-31: toolbar is live input
    BOOL isToggleable = [objc_getAssociatedObject(sender, "isToggleable") boolValue];
    BOOL isOn = [objc_getAssociatedObject(sender, "isOn") boolValue];
    if (isToggleable){
        isOn = !isOn;
        // Update the button's appearance based on its new state
        if (isOn) {
            sender.imageView.backgroundColor = [UIColor lightGrayColor];
        } else {
            sender.imageView.backgroundColor = [UIColor blackColor];
        }
    }
    // Update the new on/off state of the button
    objc_setAssociatedObject(sender, "isOn", @(isOn), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Get the keyCode parameter and convert to short for key press event
    short keyCode = [objc_getAssociatedObject(sender, "keyCode") shortValue];
    // Close keyboard if done button clicked
    if (!keyCode) {
        [keyInputField resignFirstResponder];
        isInputingText = false;
        atomic_fetch_add(&gpKeyboardGenerationStorage, 1); // Review-30
        [self gpCancelPaste];
    }
    else {
        // Send key press event using keyCode parameter, toggle if necessary
        if (isToggleable){
            NSString *source = [NSString stringWithFormat:@"toolbar:%p", self];
            if (isOn){
                [GPInputGate gpKey:keyCode down:YES modifier:0 nonNormalized:NO source:source];
                [keysDown addObject:@(keyCode)];
            } else {
                [GPInputGate gpKey:keyCode down:NO modifier:0 nonNormalized:NO source:source];
                [keysDown removeObject:@(keyCode)];
            }
        }
        else {
            // Review-30: momentary pair on the serial key
            // queue — the old usleep(50ms) blocked the main
            // thread on every toolbar tap. Pre-establishment
            // taps queue for establishment instead of
            // vanishing (toggleable keys above ARE held
            // state and stay gate-recorded for replay).
            [self gpDispatchToolbarMomentary:keyCode];
        }
    }
}

- (BOOL)handleMouseButtonEvent:(int)buttonAction forTouches:(NSSet *)touches withEvent:(UIEvent *)event {
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        UITouch* touch = [touches anyObject];
        if (touch.type == UITouchTypeIndirectPointer) {
            // Review-19 A4: "indirect" is a device-stable gate
            // source shared across a restart swap. A superseded
            // view still receiving indirect touches must not
            // press/release (or GCMouse-release) the new
            // stream's held buttons.
            if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
                return YES;
            }
            // Review-30: shadow the physical indirect mask
            // even while a GCMouse owns input / input is
            // suspended, for re-seed on GCMouse disconnect.
            if (buttonAction == BUTTON_ACTION_PRESS) {
                _gpIndirectShadowMask = event.buttonMask;
            } else if (@available(iOS 14.0, *)) {
                _gpIndirectShadowMask &= ~event.buttonMask;
            } else {
                _gpIndirectShadowMask = event.buttonMask;
            }
            if (@available(iOS 14.0, *)) {
                if ([GCMouse current] != nil) {
                    // We'll handle this with GCMouse. Do nothing here.
                    // Review-13 A4: GCMouse has taken over — forget
                    // the indirect mask, or its stale bits made
                    // the next indirect press/release diff wrong
                    // (and replayed a phantom held button).
                    [self gpRetireIndirectPointerForGCMouse];
                    return YES;
                }
            }
            
            UIEventButtonMask normalizedButtonMask;
            
            // iOS 14 includes the released button in the buttonMask for the release
            // event, while iOS 13 does not. Normalize that behavior here.
            if (@available(iOS 14.0, *)) {
                if (buttonAction == BUTTON_ACTION_RELEASE) {
                    normalizedButtonMask = lastMouseButtonMask & ~event.buttonMask;
                }
                else {
                    normalizedButtonMask = event.buttonMask;
                }
            }
            else {
                normalizedButtonMask = event.buttonMask;
            }
            
            UIEventButtonMask changedButtons = lastMouseButtonMask ^ normalizedButtonMask;
                        
            for (int i = BUTTON_LEFT; i <= BUTTON_X2; i++) {
                UIEventButtonMask buttonFlag;
                
                switch (i) {
                    // Right and Middle are reversed from what iOS uses
                    case BUTTON_RIGHT:
                        buttonFlag = UIEventButtonMaskForButtonNumber(2);
                        break;
                    case BUTTON_MIDDLE:
                        buttonFlag = UIEventButtonMaskForButtonNumber(3);
                        break;
                        
                    default:
                        buttonFlag = UIEventButtonMaskForButtonNumber(i);
                        break;
                }
                
                if (changedButtons & buttonFlag) {
                    // Review-19 A4: direction is per-bit, from
                    // the normalized mask — one event can carry
                    // a press of one button and a release of
                    // another, and buttonAction described both
                    // the same (wrong) way.
                    [GPInputGate gpMouseButton:i pressed:((normalizedButtonMask & buttonFlag) != 0) source:@"indirect"]; // Review-14 A-F1/F2/F7
                }
            }
            
            lastMouseButtonMask = normalizedButtonMask;
            return YES;
        }
    }
#endif
    
    return NO;
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    [self gpCheckModalPresentation]; // Review-31: modal lag
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        // Review-28: see touchesBegan: — no forwarding, and
        // release any pre-swap hold instead of moving it.
        if ([touchHandler respondsToSelector:@selector(gpInvalidateTimers)]) {
            [(id)touchHandler gpInvalidateTimers];
        }
        return;
    }
    // Review-30: consumed touches (keyboard gesture/palm/
    // modal) move nowhere.
    NSMutableSet *gpRemaining = [touches mutableCopy];
    [gpRemaining minusSet:_gpConsumedTouches];
    if (_gpInputSuspendedApplied) {
        // Direct touches beginning/moving behind the panel
        // join the consumed set; stylus phases still route
        // (their UP releases a pre-modal DOWN), indirect
        // shadow/release handling below still runs.
        // Review-31: a normal-touch pencil is a direct
        // touch for this purpose — it leaked relative
        // moves and OSC slide-transfers through suspension
        // because only UITouchTypeDirect was consumed.
        for (UITouch *touch in [gpRemaining copy]) {
#if !TARGET_OS_TV
            if (touch.type == UITouchTypeDirect
                || (touch.type == UITouchTypePencil
                    && ![_gpStylusTouches containsObject:touch])) {
                [_gpConsumedTouches addObject:touch];
                [gpRemaining removeObject:touch];
            }
#endif
        }
    }
#if !TARGET_OS_TV
    // Review-31: palm rejection rechecked on move — a
    // finger whose contact grows past the palm threshold
    // mid-gesture is consumed and its OSC/mouse state
    // released as a cancel, instead of clicking/scrolling
    // with the palm edge.
    {
        NSMutableSet *gpPalms = [NSMutableSet set];
        for (UITouch *touch in gpRemaining) {
            if (touch.type == UITouchTypeDirect
                && touch.majorRadius > [StreamView gpPalmRadiusThreshold]) {
                [gpPalms addObject:touch];
            }
        }
        if (gpPalms.count > 0) {
            [_gpConsumedTouches unionSet:gpPalms];
            NSSet *gpClaimed = [onScreenControls gpClaimedTouches];
            NSMutableSet *gpOscPalms = [gpPalms mutableCopy];
            [gpOscPalms intersectSet:gpClaimed];
            NSMutableSet *gpMousePalms = [gpPalms mutableCopy];
            [gpMousePalms minusSet:gpClaimed];
            if (gpOscPalms.count > 0) {
                [onScreenControls handleTouchCancelledEvent:gpOscPalms];
            }
            if (gpMousePalms.count > 0
                && [self gpMouseTouches:gpMousePalms].count > 0) {
                [touchHandler touchesCancelled:gpMousePalms
                                     withEvent:event];
            }
            [gpRemaining minusSet:gpPalms];
        }
    }
#endif
    NSSet *remaining = gpRemaining;
#if !TARGET_OS_TV
    remaining = [self gpTouchesAfterStylus:remaining];
    if (@available(iOS 13.4, *)) {
        // Review-4 A-L5: indirect-pointer touches are partitioned
        // out, not allowed to swallow the rest of the set.
        NSMutableSet *direct = [remaining mutableCopy];
        for (UITouch* touch in remaining) {
            if (touch.type == UITouchTypeIndirectPointer) {
                [direct removeObject:touch];
                _gpIndirectShadowMask = event.buttonMask; // Review-30
                if (_gpInputSuspendedApplied) {
                    continue; // Review-30: no cursor behind panel
                }
                if (@available(iOS 14.0, *)) {
                    if ([GCMouse current] != nil) {
                        // We'll handle this with GCMouse.
                        // Review-19 A4: owner-guarded (see
                        // handleMouseButtonEvent:).
                        [self gpRetireIndirectPointerForGCMouse];
                        continue;
                    }
                }
                // We must handle this event to properly support
                // drags while the middle, X1, or X2 mouse buttons
                // are held down. For some reason, left and right
                // buttons don't require this, but we do it anyway
                // for them too. Cursor movement without a button
                // held down is handled in
                // pointerInteraction:regionForRequest:defaultRegion.
                [self updateCursorLocation:[touch locationInView:self] isMouse:YES];
            }
        }
        remaining = direct;
    }
#endif

    hasUserInteracted = YES;

    // Review-4 A-M4: OSC fingers and mouse fingers each get
    // their own moved events (see touchesBegan:).
    [onScreenControls handleTouchMovedEvent:remaining];
    NSSet *mouseTouches = [self gpMouseTouches:remaining];
    if (mouseTouches.count > 0) {
        [touchHandler touchesMoved:mouseTouches withEvent:event];
    }
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    // Review-28: owner only — a superseded view still in
    // the responder chain pressed physical keys into the
    // new session (recorded by the gate for replay). The
    // ended/cancelled paths below stay unguarded: they are
    // releases of the device-stable physical source, and
    // blocking one would stick a key replayed across the
    // swap; a release of a press blocked here is a no-op.
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        [super pressesBegan:presses withEvent:event];
        return;
    }
    [self gpCheckModalPresentation]; // Review-30
    if (_gpInputSuspendedApplied) {
        [super pressesBegan:presses withEvent:event];
        return; // Review-30: panel keys are not host keys
    }
    BOOL handled = NO;
    
    if (@available(iOS 13.4, tvOS 13.4, *)) {
        for (UIPress* press in presses) {
            // For now, we'll treated it as handled if we handle at least one of the
            // UIPress events inside the set.
            if ([KeyboardSupport sendKeyEventForPress:press down:YES]) {
                // This will prevent the legacy UITextField from receiving the event
                handled = YES;
            }
        }
    }
    
    if (!handled) {
        [super pressesBegan:presses withEvent:event];
    }
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;
    
    if (@available(iOS 13.4, tvOS 13.4, *)) {
        for (UIPress* press in presses) {
            // For now, we'll treated it as handled if we handle at least one of the
            // UIPress events inside the set.
            if ([KeyboardSupport sendKeyEventForPress:press down:NO]) {
                // This will prevent the legacy UITextField from receiving the event
                handled = YES;
            }
        }
    }
    
    if (!handled) {
        [super pressesEnded:presses withEvent:event];
    }
}

// Review-4 A-M6: a cancelled press (system gesture, focus loss)
// must release the key exactly like an ended one, or it sticks
// down on the host.
- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;

    if (@available(iOS 13.4, tvOS 13.4, *)) {
        for (UIPress* press in presses) {
            if ([KeyboardSupport sendKeyEventForPress:press down:NO]) {
                handled = YES;
            }
        }
    }

    if (!handled) {
        [super pressesCancelled:presses withEvent:event];
    }
}

// Review-31: consumed touches ending/cancelling. Their
// lift must still release state created before they were
// consumed — an OSC finger that moved behind a panel was
// consumed, its lift swallowed, and resume re-sent its
// button/stick forever. Release OSC-claimed consumed
// touches as cancels (no tap pulse), clear pencil
// classification, and return the unconsumed remainder.
// Mouse-handler state was already cancelled when the
// touch was consumed, so nothing forwards there.
- (NSSet *)gpTouchesAfterConsumedEnded:(NSSet *)touches {
    NSMutableSet *gpConsumed = [touches mutableCopy];
    [gpConsumed intersectSet:_gpConsumedTouches ?: [NSSet set]];
    if (gpConsumed.count > 0) {
        NSSet *gpClaimed = [onScreenControls gpClaimedTouches];
        NSMutableSet *gpOsc = [gpConsumed mutableCopy];
        [gpOsc intersectSet:gpClaimed];
        if (gpOsc.count > 0) {
            [onScreenControls handleTouchCancelledEvent:gpOsc];
        }
#if !TARGET_OS_TV
        for (UITouch *touch in gpConsumed) {
            [_gpNormalPencilTouches removeObject:touch];
            if ([_gpStylusTouches containsObject:touch]) {
                // Should not happen (stylus routes), but a
                // consumed stylus lift must release its DOWN.
                [self sendStylusEvent:touch force:YES];
                [_gpStylusTouches removeObject:touch];
            }
        }
#endif
    }
    [_gpConsumedTouches minusSet:touches];
    [_gpKeyboardGestureTouches minusSet:touches];
    NSMutableSet *gpRest = [touches mutableCopy];
    [gpRest minusSet:gpConsumed];
    return gpRest;
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    [self gpCheckModalPresentation]; // Review-31: modal lag
    [_gpActiveTouches minusSet:touches]; // Review-13 A7
    touches = [self gpTouchesAfterConsumedEnded:touches];
    if (touches.count == 0) {
        return;
    }
    Log(LOG_D, @"Touch up");

    hasUserInteracted = YES;

    // Review-4 A-L5: partition the set by kind instead of the old
    // early returns — a pencil or indirect-pointer touch ending
    // in the same set as OSC touches used to drop the OSC
    // releases, leaving buttons stuck on the host.
    NSSet *remaining = touches;
#if !TARGET_OS_TV
    NSMutableSet *indirect = [NSMutableSet set];
    remaining = [self gpDirectTouches:touches indirect:indirect];
    if (indirect.count > 0) {
        [self handleMouseButtonEvent:BUTTON_ACTION_RELEASE
                          forTouches:indirect
                           withEvent:event];
    }
    remaining = [self gpTouchesAfterStylus:remaining];
#endif
    // Review-29: no early return on remaining==0 — an
    // indirect/stylus-only end on a superseded view skipped
    // the handler invalidation below, leaving a pre-swap
    // drag/click hold to replay into the new session.
    // Review-3 A11: forward the touches the OSC did not claim, even
    // when it claimed others in the same set — otherwise a mouse
    // touch ending alongside an OSC touch never reaches the mouse
    // handler and its drag timer / drag state sticks. OSC-only
    // endings forward nothing, so a still-held mouse touch is
    // undisturbed.
    NSSet* gpMouseTouches = [self gpMouseTouches:remaining];
    if (remaining.count > 0) {
        [onScreenControls handleTouchUpEvent:remaining];
    }
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        // Review-28: release-only (see touchesBegan:) — a
        // forwarded end could tap-click or rearm/press
        // into the new session; invalidation just releases.
        if ([touchHandler respondsToSelector:@selector(gpInvalidateTimers)]) {
            [(id)touchHandler gpInvalidateTimers];
        }
    } else if (gpMouseTouches.count > 0) {
        [touchHandler touchesEnded:gpMouseTouches withEvent:event];
    }
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    [self gpCheckModalPresentation]; // Review-31: modal lag
    [_gpActiveTouches minusSet:touches]; // Review-13 A7
    touches = [self gpTouchesAfterConsumedEnded:touches];
    if (touches.count == 0) {
        return;
    }
    NSSet *remaining = touches;
#if !TARGET_OS_TV
    NSMutableSet *indirect = [NSMutableSet set];
    remaining = [self gpDirectTouches:touches indirect:indirect];
    if (indirect.count > 0) {
        [self handleMouseButtonEvent:BUTTON_ACTION_RELEASE
                          forTouches:indirect
                           withEvent:event];
    }
    // Review-5: partition pencil touches out first, exactly as
    // touchesEnded: does (gpTouchesAfterStylus sends the stylus
    // cancel itself). Forwarding a cancelled pencil to the
    // mouse handler — which never saw it begin — invalidated
    // its drag timer and released a held mouse drag.
    remaining = [self gpTouchesAfterStylus:remaining];
#endif
    NSSet* gpMouseTouches = [self gpMouseTouches:remaining];
    [onScreenControls handleTouchCancelledEvent:remaining];
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        // Review-28: release-only, as touchesEnded: above.
        if ([touchHandler respondsToSelector:@selector(gpInvalidateTimers)]) {
            [(id)touchHandler gpInvalidateTimers];
        }
    } else if (gpMouseTouches.count > 0) {
        [touchHandler touchesCancelled:gpMouseTouches withEvent:event];
    }
}

#if !TARGET_OS_TV
- (void) updateCursorLocation:(CGPoint)location isMouse:(BOOL)isMouse {
    [self gpCheckModalPresentation]; // Review-31: modal lag
    // Review-21 A1: superseded view — do not send its cursor
    // position into the new stream or capture a retained one.
    if (![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpInputSuspendedApplied) { // Review-30
        _gpPendingCursorValid = NO;
        return;
    }
    CGPoint normalizedLocation = [self adjustCoordinatesForVideoArea:location];
    CGSize videoSize = [self getVideoAreaSize];
    
    // Send the mouse position relative to the video region if it has changed
    // if we're receiving coordinates from a real mouse.
    //
    // NB: It is important for functionality (not just optimization) to only
    // send it if the value has changed. We will receive one of these events
    // any time the user presses a modifier key, which can result in errant
    // mouse motion when using a Citrix X1 mouse.
    // Review-23 L1: a relative source (relative touch,
    // GCMouse, X1) or a GCMouse takeover moved the host
    // cursor since the last absolute position, so the
    // dedupe comparison below is against a spot the host
    // cursor no longer occupies — invalidate it, or the
    // indirect pointer returning to that exact spot was
    // suppressed and clicks landed where the relative
    // source left the cursor.
    if ([GPInputGate gpRelativeCursorMoveGeneration]
            != _gpLastMouseRelativeGeneration) {
        _gpLastMouseValid = NO;
    }
    if (!_gpLastMouseValid
        || normalizedLocation.x != lastMouseX || normalizedLocation.y != lastMouseY || !isMouse) {
        // Review-22 A3: the first indirect position is a real
        // position — send/retain it instead of only seeding
        // the dedupe state (see _gpLastMouseValid).
        if ([GPInputGate gpIsEstablished]) {
            LiSendMousePositionEvent(normalizedLocation.x, normalizedLocation.y, videoSize.width, videoSize.height); // Review-14 A-F1
            _gpPendingCursorValid = NO; // Review-20 A1: live position supersedes retained
        } else {
            // Review-20 A1: retain (absolute finger and
            // indirect pointer share this path; latest
            // report wins) for the establishment sync.
            _gpPendingCursorValid = YES;
            _gpPendingCursorLocation = location;
        }
        
        // Review-23 L1: an absolute finger position is an
        // absolute position too — record it either way, or
        // the indirect pointer's dedupe stayed pointed at
        // wherever it was before the finger moved the
        // host cursor.
        lastMouseX = normalizedLocation.x;
        lastMouseY = normalizedLocation.y;
        _gpLastMouseValid = YES; // Review-22 A3
        _gpLastMouseRelativeGeneration =
            [GPInputGate gpRelativeCursorMoveGeneration];
    }
}

- (UIPointerRegion *)pointerInteraction:(UIPointerInteraction *)interaction
                       regionForRequest:(UIPointerRegionRequest *)request
                          defaultRegion:(UIPointerRegion *)defaultRegion API_AVAILABLE(ios(13.4)) {
    [self gpCheckModalPresentation]; // Review-31: modal lag
    if (_gpInputSuspendedApplied) {
        return nil; // Review-30: no hidden pointer over the panel
    }
    if (@available(iOS 14.0, *)) {
        if ([GCMouse current] != nil) {
            // We'll handle this with GCMouse. Do nothing here.
            // Review-19 A4: owner-guarded (see
            // handleMouseButtonEvent:).
            [self gpRetireIndirectPointerForGCMouse];
            return nil;
        }
    }
    
    // This logic mimics what iOS does with AVLayerVideoGravityResizeAspect
    CGSize videoSize;
    CGPoint videoOrigin;
    if (self.bounds.size.width > self.bounds.size.height * streamAspectRatio) {
        videoSize = CGSizeMake(self.bounds.size.height * streamAspectRatio, self.bounds.size.height);
    } else {
        videoSize = CGSizeMake(self.bounds.size.width, self.bounds.size.width / streamAspectRatio);
    }
    videoOrigin = CGPointMake(self.bounds.size.width / 2 - videoSize.width / 2,
                              self.bounds.size.height / 2 - videoSize.height / 2);
    
    // Move the cursor on the host if no buttons are pressed.
    // Motion with buttons pressed in handled in touchesMoved:
    if (lastMouseButtonMask == 0) {
        [self updateCursorLocation:request.location isMouse:YES];
    }
    
    // The pointer interaction should cover the video region only
    return [UIPointerRegion regionWithRect:CGRectMake(videoOrigin.x, videoOrigin.y, videoSize.width, videoSize.height) identifier:nil];
}

- (UIPointerStyle *)pointerInteraction:(UIPointerInteraction *)interaction styleForRegion:(UIPointerRegion *)region  API_AVAILABLE(ios(13.4)) {
    // Always hide the mouse cursor over our stream view
    return [UIPointerStyle hiddenPointerStyle];
}

- (void)mouseWheelMovedContinuous:(UIPanGestureRecognizer *)gesture {
    // Review-26: owner only — established is the new
    // session's gate after a swap, not this view's.
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return;
    }
    [self gpCheckModalPresentation]; // Review-31: modal lag
    if (_gpInputSuspendedApplied) { // Review-30
        // Review-31: rebaseline to the live translation —
        // zeroing it made the first post-resume event jump
        // by the whole suspended travel.
        _gpContinuousScrollBaseline = [gesture translationInView:self];
        _gpContinuousScrollResidual = CGPointZero;
        _gpContinuousScrollNeedsRebaseline = YES;
        return;
    }
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            _gpContinuousScrollBaseline =
                [gesture translationInView:self]; // Review-31
            _gpContinuousScrollNeedsRebaseline = NO;
            // Review-30: a residual from a gesture long past
            // (or another device) must not leak into this one.
            if ([NSDate timeIntervalSinceReferenceDate]
                    - _gpLastScrollGestureEnd > 2.0) {
                _gpContinuousScrollResidual = CGPointZero;
            }
            break;
        case UIGestureRecognizerStateChanged:
            break;

        case UIGestureRecognizerStateEnded:
        default:
            // Review-30: keep only the sub-unit fraction.
            // Clamped excess stranded at gesture end used
            // to fire as a jump on the next tiny scroll.
            _gpContinuousScrollBaseline = CGPointZero;
            _gpContinuousScrollResidual = CGPointMake(
                _gpContinuousScrollResidual.x
                    - trunc(_gpContinuousScrollResidual.x),
                _gpContinuousScrollResidual.y
                    - trunc(_gpContinuousScrollResidual.y));
            _gpLastScrollGestureEnd =
                [NSDate timeIntervalSinceReferenceDate];
            return;
    }

    CGPoint currentScrollTranslation = [gesture translationInView:self];
    if (_gpContinuousScrollNeedsRebaseline) {
        // Review-31: gesture spanned suspension/owner
        // change with no event in between — rebaseline,
        // send nothing for the covered travel.
        _gpContinuousScrollNeedsRebaseline = NO;
        _gpContinuousScrollBaseline = currentScrollTranslation;
        return;
    }
    const double translationMultiplier = 120 * 20; // WHEEL_DELTA * 20
    CGPoint delta = CGPointMake(
        currentScrollTranslation.x - _gpContinuousScrollBaseline.x,
        currentScrollTranslation.y - _gpContinuousScrollBaseline.y);
    _gpContinuousScrollBaseline = currentScrollTranslation;

    if (![GPInputGate gpIsEstablished]) {
        // Pre-establishment scroll is discarded, not
        // replayed (as before); drop any stale residual.
        _gpContinuousScrollResidual = CGPointZero;
        return;
    }

    // Review-29: accumulate in high-res units and send
    // only whole units, keeping the fraction. The old
    // short cast + baseline=current discarded the
    // sub-unit remainder on every event, so a slow
    // trackpad scroll lost most of its travel; the cast
    // also overflowed on a huge delta. Clamping the send
    // leaves the excess in the residual for the next
    // event instead of dropping it.
    if (self.bounds.size.height > 0) {
        _gpContinuousScrollResidual.y +=
            (delta.y / self.bounds.size.height) * translationMultiplier;
        double sendY = MAX(-32767.0, MIN(32767.0,
            trunc(_gpContinuousScrollResidual.y)));
        if (sendY != 0) {
            LiSendHighResScrollEvent((short)sendY);
            _gpContinuousScrollResidual.y -= sendY;
            // Review-31: drop clamped excess beyond the
            // send; keep only the sub-unit fraction.
            _gpContinuousScrollResidual.y -=
                trunc(_gpContinuousScrollResidual.y);
        }
    }
    if (self.bounds.size.width > 0) {
        _gpContinuousScrollResidual.x +=
            (delta.x / self.bounds.size.width) * translationMultiplier;
        double sendX = MAX(-32767.0, MIN(32767.0,
            trunc(_gpContinuousScrollResidual.x)));
        if (sendX != 0) {
            // Direction is reversed from vertical scrolling
            LiSendHighResHScrollEvent((short)-sendX);
            _gpContinuousScrollResidual.x -= sendX;
            _gpContinuousScrollResidual.x -=
                trunc(_gpContinuousScrollResidual.x); // Review-31
        }
    }
}

- (void)mouseWheelMovedDiscrete:(UIPanGestureRecognizer *)gesture {
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return; // Review-26: see mouseWheelMovedContinuous:
    }
    [self gpCheckModalPresentation]; // Review-31: modal lag
    if (_gpInputSuspendedApplied) { // Review-30
        _gpDiscreteScrollBaseline = [gesture translationInView:self];
        _gpDiscreteScrollResidual = CGPointZero;
        _gpDiscreteScrollNeedsRebaseline = YES; // Review-31
        return;
    }
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            _gpDiscreteScrollBaseline =
                [gesture translationInView:self]; // Review-31
            _gpDiscreteScrollNeedsRebaseline = NO;
            if ([NSDate timeIntervalSinceReferenceDate]
                    - _gpLastScrollGestureEnd > 2.0) {
                _gpDiscreteScrollResidual = CGPointZero; // Review-30
            }
            break;
        case UIGestureRecognizerStateChanged:
            break;

        case UIGestureRecognizerStateEnded:
        default:
            // Review-30: keep only the sub-click remainder
            // (<10 pt); stranded clamped excess is dropped.
            _gpDiscreteScrollBaseline = CGPointZero;
            _gpDiscreteScrollResidual = CGPointMake(
                fmod(_gpDiscreteScrollResidual.x, 10.0),
                fmod(_gpDiscreteScrollResidual.y, 10.0));
            _gpLastScrollGestureEnd =
                [NSDate timeIntervalSinceReferenceDate];
            return;
    }

    // Using velocityInView is 0 for discrete scroll events
    // when scrolling very slowly, but translationInView does work.
    CGPoint currentScrollTranslation = [gesture translationInView:self];
    if (_gpDiscreteScrollNeedsRebaseline) {
        _gpDiscreteScrollNeedsRebaseline = NO; // Review-31
        _gpDiscreteScrollBaseline = currentScrollTranslation;
        return;
    }
    CGPoint delta = CGPointMake(
        currentScrollTranslation.x - _gpDiscreteScrollBaseline.x,
        currentScrollTranslation.y - _gpDiscreteScrollBaseline.y);
    _gpDiscreteScrollBaseline = currentScrollTranslation;

    if (![GPInputGate gpIsEstablished]) {
        _gpDiscreteScrollResidual = CGPointZero;
        return;
    }

    // Review-29: points per click. UIKit does not document
    // how many translation points one wheel notch is —
    // translation is in points (content movement), and
    // upstream Moonlight sent only the sign, so Review-28's
    // 1 pt = 1 click could turn one notch into many clicks.
    // 10 pt/click is the conservative line-sized calibration
    // other UIKit wheel code assumes; with the residual
    // below, a smaller real notch still accumulates into a
    // click instead of being lost, and a larger one no
    // longer explodes. A fast spin coalescing several
    // notches still sends its magnitude, clamped per event
    // with the excess kept in the residual.
    const double pointsPerClick = 10.0;
    _gpDiscreteScrollResidual.y += delta.y;
    {
        double clicksY = MAX(-127.0, MIN(127.0,
            trunc(_gpDiscreteScrollResidual.y / pointsPerClick)));
        if (clicksY != 0) {
            LiSendScrollEvent((signed char)clicksY);
            _gpDiscreteScrollResidual.y -= clicksY * pointsPerClick;
            // Review-31: drop clamped excess, keep sub-click.
            _gpDiscreteScrollResidual.y =
                fmod(_gpDiscreteScrollResidual.y, pointsPerClick);
        }
    }

    _gpDiscreteScrollResidual.x += delta.x;
    {
        double clicksX = MAX(-127.0, MIN(127.0,
            trunc(_gpDiscreteScrollResidual.x / pointsPerClick)));
        if (clicksX != 0) {
            // Direction is reversed from vertical scrolling
            LiSendHScrollEvent((signed char)-clicksX);
            _gpDiscreteScrollResidual.x -= clicksX * pointsPerClick;
            _gpDiscreteScrollResidual.x =
                fmod(_gpDiscreteScrollResidual.x, pointsPerClick); // Review-31
        }
    }
}

#endif

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (@available(iOS 13.0, *)) {
        // Disable the 3 finger tap gestures that trigger the copy/paste/undo toolbar on iOS 13+
        return gestureRecognizer.name == nil || ![gestureRecognizer.name hasPrefix:@"kbProductivity."];
    }
    else {
        return YES;
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    // This method is called when the "Return" key is pressed.
    // Review-25: owner only — a superseded view's Return
    // landed in the new session (established alone is the
    // new session's gate, not this view's).
    // Review-30: physical Enter already sent held via
    // presses; a text-field Return for the same press is a
    // duplicate. Momentary pair runs on the key queue (no
    // main-thread usleep), plain (modifiers neutralized),
    // and queues for establishment instead of vanishing.
    // Review-32: refresh before the suspended drop (see
    // toolbarButtonClicked:) — Return in the
    // dismissal-lag window was swallowed whole.
    [self gpCheckModalPresentation];
    if (![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpInputSuspendedApplied
        || [KeyboardSupport gpPhysicalKeyRecentlyPressed:0x0D
            atTime:[NSDate timeIntervalSinceReferenceDate]]) {
        return NO;
    }
    struct KeyEvent event;
    event.keycode = 0x0D;
    event.modifier = 0;
    event.modifierKeycode = 0;
    if (![GPInputGate gpIsEstablished]) {
        [self gpQueuePendingMomentary:@{@"type": @"key",
            @"keycode": @(event.keycode), @"modifier": @0}];
        return NO;
    }
    [self gpCancelPaste]; // Review-31: Return is live input
    NSUInteger gpGeneration = [StreamView gpCurrentKeyGeneration];
    NSUInteger gpGateGeneration = [GPInputGate gpGeneration];
    NSUInteger gpMomentaryGeneration =
        atomic_load(&gpMomentaryGenerationStorage);
    dispatch_async([StreamView gpKeyQueue], ^{
        if (gpGeneration != [StreamView gpCurrentKeyGeneration]
            || gpMomentaryGeneration
                != atomic_load(&gpMomentaryGenerationStorage)
            || [GPInputGate gpIsInputSuspended]) {
            return;
        }
        [GPInputGate gpBeginTypedTextModifierSuspension];
        [self gpSendKeyEventInline:event gateGeneration:gpGateGeneration];
        [GPInputGate gpEndTypedTextModifierSuspension];
    });
    return NO;
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    // Review-4 A-L3: editing can end without toggleKeyboard /
    // the toolbar Done path (focus loss, dismissal) — the flag
    // must not stay set or the next keyboard open is swallowed.
    isInputingText = false;
    atomic_fetch_add(&gpKeyboardGenerationStorage, 1); // Review-30
    [self gpCancelPaste]; // Review-31: keyboard close drops pending paste
    // Review-24: owner only (a superseded view ending
    // editing dropped modifiers the new stream was using),
    // and deferred until every mouse button is up —
    // closing the keyboard mid-Ctrl+click used to drop
    // Ctrl before the mouse-up it was modifying. The gate
    // flushes the parked release on the last mouse-up; a
    // toggle re-engaged first cancels it.
    if ([GPInputGate gpIsOwner:_gpControllerSupport]) {
        [GPInputGate gpReleaseKeySourceWhenMouseIdle:
            [NSString stringWithFormat:@"toolbar:%p", self]];
    }
    [keysDown removeAllObjects];
    [self gpPcKeyboardResetState]; // v2.60: latch visuals die with the keyboard
}

// Review-11 A-L3: the actual keystroke, callable inline by a
// caller already running on the serial key queue.
// Review-25: bound to the gate generation captured when the
// keystroke was queued — a swap/close while it waited (or
// between the modifier and main downs) rejects the downs
// instead of landing them in the new session. The ups
// always run; after a swap they no-op against the typed
// sources the claim/establishment/cleanup dropped.
- (void)gpSendKeyEventInline:(struct KeyEvent)event
              gateGeneration:(NSUInteger)gpGateGeneration {
    // Review-11 A-L6: keycode 0 is "no mapping" (several
    // keyCommands charset characters translate to it, as does
    // a specialCharPressed: dict miss) — never send it, and
    // don't press modifiers around nothing either.
    if (event.keycode == 0) {
        return;
    }
    // Review-15 A5: a typed press/release pair is momentary,
    // not held state. Pressing into the gate while
    // unestablished recorded it as held (replayed as a stuck
    // key if establishment landed before the release, or the
    // release landed without its press ever reaching a host).
    // The pair only starts when established; sendLowLevelEvent
    // (key commands) had no such gate at all.
    if (![GPInputGate gpIsEstablished]) {
        return;
    }
    // When we want to send a modified key (like uppercase letters) we need to send the
    // modifier ("shift") seperately from the key itself.
    if (!gpSendModifierKeys(event.modifier, KEY_ACTION_DOWN, gpGateGeneration)) {
        gpSendModifierKeys(event.modifier, KEY_ACTION_UP, gpGateGeneration);
        return; // Review-25: stale generation, see above
    }
    if (![GPInputGate gpKey:(short)event.keycode down:YES modifier:event.modifier
        nonNormalized:YES source:@"typed"
        onlyIfGeneration:gpGateGeneration]) { // Review-14 A-F1/F7
        gpSendModifierKeys(event.modifier, KEY_ACTION_UP, gpGateGeneration);
        return;
    }
    usleep(50 * 1000);
    [GPInputGate gpKey:(short)event.keycode down:NO modifier:event.modifier
        nonNormalized:YES source:@"typed"];
    gpSendModifierKeys(event.modifier, KEY_ACTION_UP, gpGateGeneration);
}

- (void)onKeyboardPressed:(UITextField *)textField {
    // Review-32: refresh before the suspended drop (see
    // toolbarButtonClicked:) — typed text in the
    // dismissal-lag window was dropped and the field
    // reset, losing the character.
    [self gpCheckModalPresentation];
    // Review-25: owner only.
    if (![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpInputSuspendedApplied) { // Review-30
        textField.text = @"0";
        return;
    }
    NSString* inputText = textField.text;
    // Review-30: a physical key that inserted this character
    // already sent it held via pressesBegan — the text-field
    // copy is a duplicate. (When presses do not reach this
    // view, no physical record exists and typed sends.)
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if ([inputText isEqual:@""]
        && [KeyboardSupport gpPhysicalKeyRecentlyPressed:0x08 atTime:now]) {
        textField.text = @"0";
        return;
    }
    if (inputText.length == 2) {
        struct KeyEvent event = [KeyboardSupport
            translateKeyEvent:[inputText characterAtIndex:1]
            withModifierFlags:0];
        if (event.keycode != 0
            && [KeyboardSupport gpPhysicalKeyRecentlyPressed:
                    (short)event.keycode atTime:now]) {
            textField.text = @"0";
            return;
        }
    }
    [self gpDispatchTypedText:inputText];

    // Reset text field back to known state
    textField.text = @"0";

    // Move the insertion point back to the end of the text box
    UITextRange *textRange = [textField textRangeFromPosition:textField.endOfDocument toPosition:textField.endOfDocument];
    [textField setSelectedTextRange:textRange];
}

// Review-30: typed text dispatch, shared by the text field
// and the pending-momentary flush. Plain text: held
// physical/toolbar modifiers are neutralized around it so
// it cannot become Ctrl+chars shortcuts.
- (void)gpDispatchTypedText:(NSString *)inputText {
    [self gpDispatchTypedText:inputText cancelPaste:YES];
}
- (void)gpDispatchTypedText:(NSString *)inputText
                cancelPaste:(BOOL)cancelPaste {
    // Review-32: refresh before the suspended drop (see
    // toolbarButtonClicked:).
    [self gpCheckModalPresentation];
    if (![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpInputSuspendedApplied) {
        return;
    }
    // Review-31: live typing cancels an in-flight paste
    // instead of queueing behind it (flush replays pass
    // cancelPaste:NO to keep arrival order).
    if (cancelPaste) {
        [self gpCancelPaste];
    }
    if (![GPInputGate gpIsEstablished]) {
        [self gpQueuePendingMomentary:
            @{@"type": @"typed", @"text": inputText ?: @""}];
        return;
    }
    // Review-25: capture generations at queue time.
    NSUInteger gpGeneration = [StreamView gpCurrentKeyGeneration];
    NSUInteger gpGateGeneration = [GPInputGate gpGeneration];
    NSUInteger gpMomentaryGeneration =
        atomic_load(&gpMomentaryGenerationStorage); // Review-31
    dispatch_async([StreamView gpKeyQueue], ^{
        if (gpGeneration != [StreamView gpCurrentKeyGeneration]
            || gpMomentaryGeneration
                != atomic_load(&gpMomentaryGenerationStorage)
            || [GPInputGate gpIsInputSuspended]
            || ![GPInputGate gpIsEstablished]) {
            return;
        }
        [GPInputGate gpBeginTypedTextModifierSuspension];
        // If the text became empty, we know the user pressed the backspace key.
        if ([inputText isEqual:@""]) {
            if ([GPInputGate gpKey:0x08 down:YES modifier:0 nonNormalized:NO
                             source:@"typed" onlyIfGeneration:gpGateGeneration]) {
                usleep(50 * 1000);
                [GPInputGate gpKey:0x08 down:NO modifier:0 nonNormalized:NO source:@"typed"];
            }
        } else {
            // Character 0 will be our known sentinel value
            for (int i = 1; i < [inputText length]; i++) {
                struct KeyEvent event = [KeyboardSupport translateKeyEvent:[inputText characterAtIndex:i] withModifierFlags:0];
                if (event.keycode == 0) {
                    NSString *clean = [[inputText substringFromIndex:1]
                        stringByReplacingOccurrencesOfString:@"\0" withString:@""];
                    NSData *utf8 = [clean dataUsingEncoding:NSUTF8StringEncoding];
                    [GPInputGate gpSendUtf8Text:utf8
                             onlyIfGeneration:gpGateGeneration];
                    [GPInputGate gpEndTypedTextModifierSuspension];
                    return;
                }
            }
            for (int i = 1; i < [inputText length]; i++) {
                // Review-31: typed text spanning a modal
                // aborts instead of resuming as shortcuts
                // under modifiers replayed on resume (the
                // gate also withholds suppressed modifiers
                // from replay while this block runs).
                if (gpGeneration != [StreamView gpCurrentKeyGeneration]
                    || gpMomentaryGeneration
                        != atomic_load(&gpMomentaryGenerationStorage)
                    || [GPInputGate gpIsInputSuspended]
                    || [GPInputGate gpIsTeardownSuppressed]) {
                    break;
                }
                struct KeyEvent event = [KeyboardSupport translateKeyEvent:[inputText characterAtIndex:i] withModifierFlags:0];
                assert(event.keycode != 0);
                [self gpSendKeyEventInline:event gateGeneration:gpGateGeneration];
            }
        }
        [GPInputGate gpEndTypedTextModifierSuspension];
    });
}

// GameParks: clipboard paste as typed input. Moonlight has no
// clipboard sync, so the clipboard text is sent through the input
// channel instead. Short text that the key table covers goes as
// real keystrokes — that works everywhere, including games'
// password fields, which ignore text events. Longer text, or any
// character with no key on a US layout, goes as one UTF-8 text
// event: the same fallback onKeyboardPressed uses, instant and
// exact for desktop apps. Sending happens inline in one block on
// the serial keystroke queue (Review-4 A-L4) so characters can
// never arrive out of order or bleed into the next session.
// Review-30: plain text (held modifiers neutralized for the
// whole paste) and cancellable — a new paste, live physical
// key/mouse input (focus may have moved), keyboard close,
// modal suspension, disconnect or session swap aborts the
// remainder between characters instead of typing into
// wherever focus went. The >64 UTF-8 path is unchanged.
- (void)pasteText:(NSString *)text {
    [self pasteText:text withoutEnter:NO];
}

- (void)pasteText:(NSString *)text withoutEnter:(BOOL)withoutEnter {
    [self gpCheckModalPresentation]; // Review-30: panel just dismissed
    if (text.length == 0
        || ![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpInputSuspendedApplied) {
        return;
    }
    // Review-31: a new paste supersedes a queued one.
    for (NSDictionary *item in [_gpPendingMomentary copy]) {
        if ([item[@"type"] isEqualToString:@"paste"]) {
            [_gpPendingMomentary removeObject:item];
        }
    }
    NSString *normalized = [[[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                            stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"]
                            stringByReplacingOccurrencesOfString:@"\0" withString:@""];
    if (withoutEnter) {
        // Audit-net V13: no Enter keystroke / newline in
        // the UTF-8 event either.
        normalized = [normalized
            stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    }
    // Audit IN-11: truncation is announced, never silent.
    // The 4096 cap stays (host text-event practicality);
    // the user is told exactly how much was dropped.
    if (normalized.length > 4096) {
        NSUInteger gpOriginalLength = normalized.length;
        NSRange gpLastSeq = [normalized rangeOfComposedCharacterSequenceAtIndex:4095];
        NSUInteger gpCut = NSMaxRange(gpLastSeq) > 4096 ? gpLastSeq.location : 4096;
        normalized = [normalized substringToIndex:gpCut];
        UIAlertController* gpAlert = [UIAlertController
            alertControllerWithTitle:@"Paste trimmed"
            message:[NSString stringWithFormat:
                @"Only the first %lu of %lu characters were pasted.",
                (unsigned long)normalized.length,
                (unsigned long)gpOriginalLength]
            preferredStyle:UIAlertControllerStyleAlert];
        [gpAlert addAction:[UIAlertAction actionWithTitle:@"OK"
            style:UIAlertActionStyleDefault handler:nil]];
        UIViewController* gpPresenter =
            self.window.rootViewController;
        while (gpPresenter.presentedViewController != nil) {
            gpPresenter = gpPresenter.presentedViewController;
        }
        [gpPresenter presentViewController:gpAlert animated:YES completion:nil];
    }
    if (![GPInputGate gpIsEstablished]) {
        [self gpQueuePendingMomentary:
            @{@"type": @"paste", @"text": normalized,
              @"withoutEnter": @(withoutEnter)}];
        return;
    }
    NSUInteger gpGeneration = [StreamView gpCurrentKeyGeneration];
    NSUInteger gpGateGeneration = [GPInputGate gpGeneration];
    NSUInteger gpPasteGeneration =
        atomic_fetch_add(&gpPasteGenerationStorage, 1) + 1;
    NSUInteger gpLiveGeneration = [GPInputGate gpLiveInputGeneration];
    NSUInteger gpKeyboardGeneration =
        atomic_load(&gpKeyboardGenerationStorage);
    BOOL gpFocusWasInputing = isInputingText;
    dispatch_async([StreamView gpKeyQueue], ^{
        if (gpGeneration != [StreamView gpCurrentKeyGeneration]
            || ![GPInputGate gpIsEstablished]) {
            return;
        }
        // Audit IN-11: keystroke paste up to 256 mappable
        // chars (was 64, then one UTF-8 event many apps
        // ignore); still cancellable between chars below.
        // Audit IN-33: GPPreferExactText sends UTF-8 chunks
        // instead, for non-US host layouts.
        BOOL gpExactText = [[NSUserDefaults standardUserDefaults]
            boolForKey:@"GPPreferExactText"];
        BOOL sendAsKeys = !gpExactText && normalized.length <= 256;
        if (sendAsKeys) {
            for (NSUInteger i = 0; i < normalized.length; i++) {
                unichar c = [normalized characterAtIndex:i];
                if (c == '\n') {
                    continue;
                }
                if ([KeyboardSupport translateKeyEvent:c withModifierFlags:0].keycode == 0) {
                    sendAsKeys = NO;
                    break;
                }
            }
        }
        [GPInputGate gpBeginTypedTextModifierSuspension];
        if (!sendAsKeys) {
            // Audit IN-11: chunked UTF-8 (512 chars per event,
            // composed-sequence safe), cancellable between
            // chunks like the keystroke path.
            NSUInteger gpOffset = 0;
            while (gpOffset < normalized.length) {
                if (gpPasteGeneration != atomic_load(&gpPasteGenerationStorage)
                    || gpLiveGeneration != [GPInputGate gpLiveInputGeneration]
                    || ![GPInputGate gpIsEstablished]
                    || [GPInputGate gpIsInputSuspended]) {
                    break;
                }
                NSUInteger gpChunk = MIN((NSUInteger)512,
                                         normalized.length - gpOffset);
                if (gpOffset + gpChunk < normalized.length) {
                    NSRange gpSeq = [normalized
                        rangeOfComposedCharacterSequenceAtIndex:gpOffset + gpChunk - 1];
                    if (NSMaxRange(gpSeq) > gpOffset + gpChunk) {
                        gpChunk = gpSeq.location - gpOffset;
                        if (gpChunk == 0) gpChunk = NSMaxRange(gpSeq) - gpOffset;
                    }
                }
                NSString* gpPiece = [normalized
                    substringWithRange:NSMakeRange(gpOffset, gpChunk)];
                [GPInputGate gpSendUtf8Text:
                    [gpPiece dataUsingEncoding:NSUTF8StringEncoding]
                         onlyIfGeneration:gpGateGeneration];
                gpOffset += gpChunk;
                usleep(10 * 1000);
            }
            [GPInputGate gpEndTypedTextModifierSuspension];
            return;
        }
        for (NSUInteger i = 0; i < normalized.length; i++) {
            if (gpGeneration != [StreamView gpCurrentKeyGeneration]
                || gpPasteGeneration != atomic_load(&gpPasteGenerationStorage)
                || gpLiveGeneration != [GPInputGate gpLiveInputGeneration]
                || (gpFocusWasInputing
                    && gpKeyboardGeneration
                        != atomic_load(&gpKeyboardGenerationStorage))
                || ![GPInputGate gpIsEstablished]
                || [GPInputGate gpIsInputSuspended]) {
                break; // cancelled: remainder never types
            }
            unichar c = [normalized characterAtIndex:i];
            struct KeyEvent event;
            if (c == '\n') {
                event.keycode = 0x0D;
                event.modifier = 0;
                event.modifierKeycode = 0;
            }
            else {
                event = [KeyboardSupport translateKeyEvent:c withModifierFlags:0];
            }
            [self gpSendKeyEventInline:event gateGeneration:gpGateGeneration];
        }
        [GPInputGate gpEndTypedTextModifierSuspension];
    });
}

// Review-30: UIKeyCommands are the fallback path for a
// physical key whose presses do not reach this view (text
// field focused). When presses DO reach it, the held path
// is authoritative and the momentary keyCommand pair is a
// duplicate — holding pulsed/repeated, a quick tap could
// double after release. Dedupe by keycode + press time,
// here and again at queue execution (order can flip).
- (BOOL)gpKeyCommandIsPhysicalDuplicate:(struct KeyEvent)event {
    return [self gpKeyCommandIsPhysicalDuplicate:event
        atTime:[NSDate timeIntervalSinceReferenceDate]];
}
// Review-31: dedupe binds to the command's ARRIVAL time,
// not queue-execution time — queued behind a long paste
// block, the 150 ms window expired and the duplicate
// sent anyway. A physical press recorded slightly after
// arrival still matches (fabs window in KeyboardSupport).
- (BOOL)gpKeyCommandIsPhysicalDuplicate:(struct KeyEvent)event
                                 atTime:(NSTimeInterval)time {
    return event.keycode != 0
        && [KeyboardSupport gpPhysicalKeyRecentlyPressed:
                (short)event.keycode atTime:time];
}

- (void)specialCharPressed:(UIKeyCommand *)cmd {
    struct KeyEvent event = [KeyboardSupport translateKeyEvent:0x20 withModifierFlags:[cmd modifierFlags]];
    event.keycode = [[dictCodes valueForKey:[cmd input]] intValue];
    if ([self gpKeyCommandIsPhysicalDuplicate:event]) {
        return;
    }
    [self sendLowLevelEvent:event];
}

- (void)keyPressed:(UIKeyCommand *)cmd {
    if ([cmd input].length == 0) {
        return; // Review-11 A-L6
    }
    struct KeyEvent event = [KeyboardSupport translateKeyEvent:[[cmd input] characterAtIndex:0] withModifierFlags:[cmd modifierFlags]];
    if ([self gpKeyCommandIsPhysicalDuplicate:event]) {
        return;
    }
    [self sendLowLevelEvent:event];
}

- (void)sendLowLevelEvent:(struct KeyEvent)event {
    [self sendLowLevelEvent:event
                 generation:[StreamView gpCurrentKeyGeneration]
                arrivalTime:[NSDate timeIntervalSinceReferenceDate]
                cancelPaste:YES];
}

- (void)sendLowLevelEvent:(struct KeyEvent)event
               generation:(NSUInteger)gpGeneration
              arrivalTime:(NSTimeInterval)arrivalTime
              cancelPaste:(BOOL)cancelPaste {
    [self gpCheckModalPresentation]; // Review-31: modal lag
    // Review-11 A-L6: skip unmapped keys before queueing.
    // Review-25: owner only, gate generation captured at
    // queue time (see onKeyboardPressed:).
    if (event.keycode == 0
        || ![GPInputGate gpIsOwner:_gpControllerSupport]
        || _gpInputSuspendedApplied) { // Review-30
        return;
    }
    // Review-31: a live key command (Esc included) cancels
    // an in-flight paste instead of queueing behind it.
    if (cancelPaste) {
        [self gpCancelPaste];
    }
    if (![GPInputGate gpIsEstablished]) {
        // Review-30: queue for establishment (5 s expiry in
        // the flush) instead of losing the press.
        [self gpQueuePendingMomentary:@{@"type": @"key",
            @"keycode": @(event.keycode),
            @"modifier": @(event.modifier)}];
        return;
    }
    NSUInteger gpGateGeneration = [GPInputGate gpGeneration];
    NSUInteger gpMomentaryGeneration =
        atomic_load(&gpMomentaryGenerationStorage); // Review-31
    dispatch_async([StreamView gpKeyQueue], ^{
        if (gpGeneration != [StreamView gpCurrentKeyGeneration]
            || gpMomentaryGeneration
                != atomic_load(&gpMomentaryGenerationStorage)
            || [GPInputGate gpIsInputSuspended]
            || [self gpKeyCommandIsPhysicalDuplicate:event
                                               atTime:arrivalTime]) {
            return; // Review-30: held presses path owns it
        }
        [self gpSendKeyEventInline:event gateGeneration:gpGateGeneration];
    });
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (NSArray<UIKeyCommand *> *)keyCommands
{
    // Review-25: only characters translateKeyEvent: maps
    // to a keycode. The old charset also registered
    // § ´ ç ¡ º ñ, which translated to keycode 0 and were
    // dropped in sendLowLevelEvent: — dead key commands
    // intercepting those keys for nothing.
    // Review-26: each character once — ` and ' were listed
    // twice, registering duplicate key commands for both.
    NSString *charset = @"qwertyuiopasdfghjklzxcvbnm1234567890\t[]\\'\"/.,`<>-+;= ";
    
    NSMutableArray<UIKeyCommand *> * commands = [NSMutableArray<UIKeyCommand *> array];
    dictCodes = [[NSDictionary alloc] initWithObjectsAndKeys: [NSNumber numberWithInt: 0x0d], @"\r", [NSNumber numberWithInt: 0x08], @"\b", [NSNumber numberWithInt: 0x1b], UIKeyInputEscape, [NSNumber numberWithInt: 0x28], UIKeyInputDownArrow, [NSNumber numberWithInt: 0x26], UIKeyInputUpArrow, [NSNumber numberWithInt: 0x25], UIKeyInputLeftArrow, [NSNumber numberWithInt: 0x27], UIKeyInputRightArrow, nil];
    
    [charset enumerateSubstringsInRange:NSMakeRange(0, charset.length)
                                options:NSStringEnumerationByComposedCharacterSequences
                             usingBlock:^(NSString *substring, NSRange substringRange, NSRange enclosingRange, BOOL *stop) {
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:0 action:@selector(keyPressed:)]];
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:UIKeyModifierShift action:@selector(keyPressed:)]];
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:UIKeyModifierControl action:@selector(keyPressed:)]];
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:UIKeyModifierAlternate action:@selector(keyPressed:)]];
                             }];
    
    for (NSString *c in [dictCodes keyEnumerator]) {
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:0
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierShift
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierShift | UIKeyModifierAlternate
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierShift | UIKeyModifierControl
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierControl
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierControl | UIKeyModifierAlternate
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierAlternate
                                                       action:@selector(specialCharPressed:)]];
    }
    
    return commands;
}

- (void)connectedStateDidChangeWithIdentifier:(NSUUID * _Nonnull)identifier isConnected:(BOOL)isConnected {
    // Review-24: superseded view — its X1Mouse is still
    // scanning until teardown, but the device-stable x1:
    // gate sources belong to the new stream now. Seeding
    // from them or releasing them here stole the new
    // stream's held buttons. (Teardown nils the delegate;
    // this covers the gap before it runs.)
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return;
    }
    NSLog(@"Citrix X1 mouse state change: %@ -> %s",
          identifier, isConnected ? "connected" : "disconnected");
    if (isConnected) {
        // Review-18 A: mirror the indirect-pointer seeding in
        // setupStreamView. A button held across a restart swap
        // lives on in the gate under x1:<uuid>, but this stream's
        // new X1Mouse starts its per-peripheral diff state at 0 —
        // if the button is released before any report arrives
        // with it still down, the first report (0) diffs against
        // 0, no mouseUp is ever sent, and the gate replays the
        // press into every later session. Seed the diff state
        // from the gate so the eventual release is seen. This
        // runs from didConnect, before service discovery, so no
        // button report can precede it.
        NSUInteger held = [GPInputGate gpMouseMaskForSource:
            [NSString stringWithFormat:@"x1:%@", identifier.UUIDString]];
        uint8_t state = 0;
        if (held & (1u << BUTTON_LEFT)) state |= (1u << X1MouseButtonLeft);
        if (held & (1u << BUTTON_RIGHT)) state |= (1u << X1MouseButtonRight);
        if (held & (1u << BUTTON_MIDDLE)) state |= (1u << X1MouseButtonMiddle);
        [x1mouse gpSeedButtonsState:state identifier:identifier];
    } else {
        [_gpX1Accumulators removeObjectForKey:identifier.UUIDString];
        [self gpReleaseX1ButtonsForIdentifier:identifier]; // Review-13 A5
    }
}

// Review-12 A-L3: X1 buttons held before the connection
// existed were pressed into the void; replay the mask.
// Review-13 A4: the indirect-pointer (UIKit mouse) mask too —
// a button held across (re)connect was never re-sent.
- (void)gpResendHeldMouseButtons {
    // Review-14 A-F1/F2: the gate replays every held source.
    [GPInputGate gpReplayHeldInput];
}

- (void)gpReleaseX1ButtonsForIdentifier:(NSUUID*)identifier {
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return; // Review-24: see connectedStateDidChange
    }
    [GPInputGate gpReleaseMouseSource:
        [NSString stringWithFormat:@"x1:%@", identifier.UUIDString]];
}

- (void)gpReleaseX1Buttons {
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) {
        return; // Review-24: see connectedStateDidChange
    }
    [GPInputGate gpReleaseMouseSourcesWithPrefix:@"x1:"];
}

- (void)gpTeardown {
    // Review-31: suppress replay/flush first (backstop;
    // StreamFrame suppresses before its pre-teardown
    // resume — see the header).
    [self gpSetTeardownImminent:YES];
    [GPInputGate gpSetModalRefreshHandler:nil
                                    owner:_gpControllerSupport];
    // Review-31: a sent hover leaves with the stream.
    if (_gpHoverActive
        && [GPInputGate gpIsOwner:_gpControllerSupport]
        && [GPInputGate gpIsEstablished]
        && (LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS)) {
        LiSendPenEvent(LI_TOUCH_EVENT_HOVER_LEAVE, LI_TOOL_TYPE_PEN, 0,
                       0.0f, 0.0f, 0.0f, 0.0f, 0.0f,
                       LI_ROT_UNKNOWN, LI_TILT_UNKNOWN);
    }
    _gpHoverActive = NO;
    if (_gpStylusDownSent.count > 0
        && [GPInputGate gpIsOwner:_gpControllerSupport]
        && [GPInputGate gpIsEstablished]
        && (LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS)) {
        for (UITouch *gpPenTouch in [_gpStylusDownSent copy]) {
            LiSendPenEvent(LI_TOUCH_EVENT_UP, LI_TOOL_TYPE_PEN, 0,
                           0.0f, 0.0f, 0.0f, 0.0f, 0.0f,
                           LI_ROT_UNKNOWN, LI_TILT_UNKNOWN);
        }
    }
    [_gpStylusDownSent removeAllObjects];
    [self gpCancelPaste]; // Review-30
    [_gpModalCheckTimer invalidate];
    _gpModalCheckTimer = nil;
    if (_gpMouseConnectObserver != nil) {
        [[NSNotificationCenter defaultCenter]
            removeObserver:_gpMouseConnectObserver];
        _gpMouseConnectObserver = nil;
    }
    if (_gpMouseDisconnectObserver != nil) {
        [[NSNotificationCenter defaultCenter]
            removeObserver:_gpMouseDisconnectObserver];
        _gpMouseDisconnectObserver = nil;
    }
    [_gpConsumedTouches removeAllObjects];
    [_gpKeyboardGestureTouches removeAllObjects];
    [_gpPendingMomentary removeAllObjects];
    [_gpX1Accumulators removeAllObjects];
    [interactionTimer invalidate];
    interactionTimer = nil;
    if ([touchHandler respondsToSelector:@selector(gpInvalidateTimers)]) {
        [(id)touchHandler gpInvalidateTimers];
    }
#if !TARGET_OS_TV
    [onScreenControls gpInvalidatePulseTimers];
#endif
    // Review-14 A-F2: device-stable sources (indirect/X1) belong
    // to the newest stream. A superseded view's teardown must not
    // release buttons the new stream is about to replay; it only
    // detaches its own X1 delegate (stop then releases to nil).
    BOOL gpIsCurrentOwner = [GPInputGate gpIsOwner:_gpControllerSupport];
    if (gpIsCurrentOwner) {
        // Review-24: cleanup unwinds a parked toolbar
        // release in press order; the mouse releases here
        // must not flush it early.
        [GPInputGate gpClearPendingKeyReleasesForOwner:_gpControllerSupport];
        [GPInputGate gpReleaseMouseSource:@"indirect"];
        lastMouseButtonMask = 0;
        [self gpReleaseX1Buttons];
    } else {
        x1mouse.delegate = nil;
    }
    if ([x1mouse respondsToSelector:@selector(stop)]) {
        [x1mouse stop];
    }
    // Review-23 L2: toolbar keys are NOT released here.
    // gpTeardown runs before ControllerSupport cleanup,
    // which tears down the GCMouse buttons; releasing
    // toolbar modifiers first dropped Ctrl before the
    // mouse-up it was modifying. Cleanup releases them
    // (gpReleaseToolbarKeysForOwner:) after mouse
    // teardown, before the gate closes. keysDown is
    // cleared in dealloc / textFieldDidEndEditing.
    [_gpActiveTouches removeAllObjects];
    [_gpStylusTouches removeAllObjects];
    [_gpNormalPencilTouches removeAllObjects];
    [_gpStylusDownPending removeAllObjects]; // Review-15 A3
    [_gpStylusDownSent removeAllObjects]; // Review-31
    _gpIndirectShadowMask = 0;
    _gpPendingCursorValid = NO; // Review-20 A1
    _gpPendingHoverValid = NO;
}

- (void)dealloc {
    [_gpModalCheckTimer invalidate];
    if (_gpMouseConnectObserver != nil) {
        [[NSNotificationCenter defaultCenter]
            removeObserver:_gpMouseConnectObserver];
        _gpMouseConnectObserver = nil;
    }
    if (_gpMouseDisconnectObserver != nil) {
        [[NSNotificationCenter defaultCenter]
            removeObserver:_gpMouseDisconnectObserver];
        _gpMouseDisconnectObserver = nil;
    }
    [interactionTimer invalidate]; // Review-13 A6
    // Review-24: mouse before keys, as everywhere else —
    // this fallback released the toolbar modifiers first
    // and the X1 buttons they were modifying second.
    if ([GPInputGate gpIsOwner:_gpControllerSupport]) {
        [self gpReleaseX1Buttons]; // Review-14 A-F2
    }
    // Review-23 L2 fallback: if cleanup never ran, do not
    // leave this view's toolbar keys held in the gate to
    // replay into the next stream. After a normal
    // teardown+cleanup (or a superseding claim, Review-24)
    // the source is already empty.
    [GPInputGate gpReleaseKeySource:
        [NSString stringWithFormat:@"toolbar:%p", self]];
    [keysDown removeAllObjects];
}

- (void)mouseDidMoveWithIdentifier:(NSUUID * _Nonnull)identifier deltaX:(int16_t)deltaX deltaY:(int16_t)deltaY {
    // Review-24: superseded view's X1 must not move the
    // new stream's cursor (established alone is the new
    // session's gate, not this view's).
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) return;
    [self gpCheckModalPresentation]; // Review-31: modal lag
    if (![GPInputGate gpIsEstablished]
        || _gpInputSuspendedApplied) {
        [_gpX1Accumulators removeObjectForKey:identifier.UUIDString];
        return; // Review-14/30
    }
    // Review-30: per-device accumulator, clamped send with
    // capped retained excess (the (short) cast wrapped).
    if (_gpX1Accumulators == nil) {
        _gpX1Accumulators = [NSMutableDictionary dictionary];
    }
    NSMutableArray<NSNumber *> *accumulator =
        _gpX1Accumulators[identifier.UUIDString];
    if (accumulator == nil) {
        accumulator = [NSMutableArray arrayWithObjects:@0, @0, nil];
        _gpX1Accumulators[identifier.UUIDString] = accumulator;
    }
    double gpPointerScale = [ControllerSupport gpPointerSensitivityScale]; // IN-30
    double accX = MAX(-65534.0, MIN(65534.0,
        accumulator[0].doubleValue + deltaX / X1_MOUSE_SPEED_DIVISOR * gpPointerScale));
    double accY = MAX(-65534.0, MIN(65534.0,
        accumulator[1].doubleValue + deltaY / X1_MOUSE_SPEED_DIVISOR * gpPointerScale));
    short shortX = (short)MAX(-32767.0, MIN(32767.0, trunc(accX)));
    short shortY = (short)MAX(-32767.0, MIN(32767.0, trunc(accY)));
    // Review-31: drop clamped excess, keep sub-unit only.
    accumulator[0] = @((accX - shortX) - trunc(accX - shortX));
    accumulator[1] = @((accY - shortY) - trunc(accY - shortY));
    if (shortX == 0 && shortY == 0) {
        return;
    }
    LiSendMouseMoveEvent(shortX, shortY);
    [GPInputGate gpNoteRelativeCursorMove]; // Review-23 L1
}

- (int) buttonFromX1ButtonCode:(enum X1MouseButton)button {
    switch (button) {
        case X1MouseButtonLeft:
            return BUTTON_LEFT;
        case X1MouseButtonRight:
            return BUTTON_RIGHT;
        case X1MouseButtonMiddle:
            return BUTTON_MIDDLE;
        default:
            return -1;
    }
}

- (void)mouseDownWithIdentifier:(NSUUID * _Nonnull)identifier button:(enum X1MouseButton)button {
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) return; // Review-24
    [self gpCheckModalPresentation]; // Review-31: modal lag
    int hostButton = [self buttonFromX1ButtonCode:button];
    if (hostButton < 0) {
        return; // Review-13 A5: never send button -1
    }
    [GPInputGate gpMouseButton:hostButton pressed:YES
        source:[NSString stringWithFormat:@"x1:%@", identifier.UUIDString]]; // Review-14 A-F1/F2/F7
}

- (void)mouseUpWithIdentifier:(NSUUID * _Nonnull)identifier button:(enum X1MouseButton)button {
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) return; // Review-24
    [self gpCheckModalPresentation]; // Review-31: modal lag
    int hostButton = [self buttonFromX1ButtonCode:button];
    if (hostButton < 0) {
        return; // Review-13 A5
    }
    [GPInputGate gpMouseButton:hostButton pressed:NO
        source:[NSString stringWithFormat:@"x1:%@", identifier.UUIDString]];
}

- (void)wheelDidScrollWithIdentifier:(NSUUID * _Nonnull)identifier deltaZ:(int8_t)deltaZ {
    if (![GPInputGate gpIsOwner:_gpControllerSupport]) return; // Review-24
    [self gpCheckModalPresentation]; // Review-31: modal lag
    if ([GPInputGate gpIsEstablished]
        && !_gpInputSuspendedApplied) LiSendScrollEvent(deltaZ); // Review-14/30
}

#if !TARGET_OS_TV
- (BOOL)isMultipleTouchEnabled {
    return YES;
}
#endif

@end
