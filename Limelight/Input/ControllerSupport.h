//
//  ControllerSupport.h
//  Moonlight
//
//  Created by Cameron Gutman on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamConfiguration.h"
#import "Controller.h"

@class OnScreenControls;

@protocol ControllerSupportDelegate <NSObject>

- (void) gamepadPresenceChanged;
- (void) mousePresenceChanged;
- (void) streamExitRequested;

@end

// Review-14 A-F1/F2/F7: one process-wide input gate. LiSend*
// is global, so input produced before this stream's connection
// is established (or by the dying stream during a restart swap)
// otherwise lands on the wrong host or in the void, and a held
// button/key shared by several sources was released by whichever
// source lifted first. The gate tracks mouse buttons and keys
// per source, reference-counts the aggregate, suppresses sends
// until established, and replays the aggregate on establishment
// — which is also how indirect/X1/physical held state survives a
// restart swap (the source names are device-stable, not per-view).
@interface GPInputGate : NSObject
+ (void)gpClaimOwner:(id)owner;
+ (BOOL)gpIsOwner:(id)owner;
+ (void)gpSetEstablished:(BOOL)established owner:(id)owner;
+ (BOOL)gpIsEstablished;
+ (NSUInteger)gpGeneration;
+ (void)gpMouseButton:(int)button pressed:(BOOL)pressed source:(NSString *)source;
+ (NSUInteger)gpMouseMaskForSource:(NSString *)source;
+ (void)gpReleaseMouseSource:(NSString *)source;
+ (void)gpReleaseMouseSourcesWithPrefix:(NSString *)prefix;
+ (void)gpKey:(short)keycode down:(BOOL)down modifier:(char)modifier
    nonNormalized:(BOOL)nonNormalized source:(NSString *)source;
// Review-25: a typed/paste key-down bound to the gate
// generation it was queued in. A restart swap (or a
// close/re-establish) in the queue/in-flight gap bumps the
// generation, and the stale down is rejected atomically
// under the gate lock instead of landing in the new
// session. Releases are unconditional cleanup. Returns NO
// when the down was rejected as stale.
+ (BOOL)gpKey:(short)keycode down:(BOOL)down modifier:(char)modifier
    nonNormalized:(BOOL)nonNormalized source:(NSString *)source
    onlyIfGeneration:(NSUInteger)generation;
// Review-25: UTF-8 text (typed/paste fallback) under the
// same generation binding — the direct LiSendUtf8TextEvent
// bypassed the gate, so a swap in the gap sent the whole
// string into the new session.
+ (BOOL)gpSendUtf8Text:(NSData *)utf8 onlyIfGeneration:(NSUInteger)generation;
+ (void)gpReleaseKeySource:(NSString *)source;
// Audit IN-34: is this source holding this key right now?
// (toolbar visuals initialise from the gate, not from NO.)
+ (BOOL)gpKeyHeldForSource:(NSString *)source keycode:(short)keycode;
// Audit IN-32: re-send KEY_DOWN for a key this source still
// holds (PC-keyboard auto-repeat). No-op unless held,
// established and not suspended; held state is unchanged.
+ (void)gpRepeatKey:(short)keycode source:(NSString *)source;
// Review-24: release several key sources as one unwind in
// global reverse press order (cleanup: physical + toolbar),
// and defer a key-source release until every mouse button
// is up (toolbar toggles reset on keyboard close must not
// drop Ctrl before the mouse-up it is modifying).
// Review-25: the deferral snapshots the keys held at park
// time, per key — a different toggle pressed while parked
// neither cancels the parked keys nor is dropped by their
// flush, and re-pressing a parked key cancels only it.
+ (void)gpReleaseKeySources:(NSArray<NSString *> *)sources;
+ (void)gpReleaseKeySourceWhenMouseIdle:(NSString *)source;
// Review-24: teardown takes over a parked release (cleanup
// unwinds the source itself, in press order) — clearing
// the park first stops the teardown mouse release from
// flushing it early, ahead of the physical keys.
+ (void)gpClearPendingKeyReleasesForOwner:(id)owner;
// Review-23 L2: toolbar key sources are registered to the
// stream (ControllerSupport) that owns them, so cleanup can
// release them AFTER every mouse source is torn down and
// before the gate closes — and a superseded stream's cleanup
// cannot release the new stream's toolbar keys.
+ (void)gpRegisterToolbarKeySource:(NSString *)source owner:(id)owner;
+ (void)gpReleaseToolbarKeysForOwner:(id)owner;
// Review-24: unregister + return an owner's toolbar sources
// so cleanup can unwind them together with the physical
// keys in global reverse press order.
+ (NSArray<NSString *> *)gpToolbarKeySourcesForOwner:(id)owner;
// Review-23 L1: relative cursor motion (relative touch,
// GCMouse, X1) moves the host cursor without an absolute
// position, so StreamView's indirect-pointer dedupe state
// is stale afterwards. Relative senders bump this
// generation; StreamView re-sends its next absolute
// position when the generation has moved.
+ (void)gpNoteRelativeCursorMove;
+ (NSUInteger)gpRelativeCursorMoveGeneration;
+ (void)gpReplayHeldInput;
// Review-30: modal (stream menu / alert) input suspension.
// While suspended, held mouse/key state is released to the
// host but remembered; NEW presses that begin behind the
// panel are ignored (not recorded, so they cannot replay
// when it closes); releases of pre-suspension holds still
// clear their records. Resuming replays what is still held.
+ (void)gpSetInputSuspended:(BOOL)suspended owner:(id)owner;
+ (BOOL)gpIsInputSuspended;
+ (BOOL)gpAnyMouseButtonHeld;
// Review-30: plain-text typing/paste must not become a
// shortcut under a held physical/toolbar modifier. Begin
// releases held modifiers to the host (records kept, new
// modifier presses recorded but unsent); End re-presses
// those still held. Nesting is counted; the serial key
// queue is the only caller, so begin/end always pair.
+ (void)gpBeginTypedTextModifierSuspension;
+ (void)gpEndTypedTextModifierSuspension;
// Review-30: generation bumped by live input that changes
// focus/intent (physical key down, any mouse-button press).
// A paste in flight checks it between characters and
// aborts instead of typing into wherever focus moved.
+ (NSUInteger)gpLiveInputGeneration;
// Review-30: modifier mask (MODIFIER_* bits) currently held
// by physical/toolbar sources — a queued tap-click
// snapshots it so a modifier released in the queue gap
// still modifies the click it was held for.
+ (char)gpHeldModifierMask;
// Review-31: live input that is not a gate mouse/key press
// (pad button edge, OSC touch-down) also cancels an
// in-flight paste — focus/intent may have moved.
+ (void)gpNoteLiveInput;
// Review-31: teardown-imminent suppression. StreamFrame
// sets this BEFORE releasing a modal suspension on a
// teardown path (willMoveToParent:/returnToMainFrame),
// so the resume that follows cannot replay held input,
// flush momentary input, resync touchpads/pen, or
// re-seed indirect buttons into a dying stream.
// Releases and suspend-zeroing still send. A new claim
// (next stream) clears it.
+ (void)gpSetTeardownSuppressed:(BOOL)suppressed owner:(id)owner;
+ (BOOL)gpIsTeardownSuppressed;
// Review-31: modal-lag refresh. StreamView registers a
// probe that re-checks modal presentation and applies
// suspension/resume immediately; pad/mouse entry points
// in ControllerSupport call gpRefreshModalSuspension
// before sending, so input in the timer-lag window in
// either direction (panel just presented / just
// dismissed) is classified against the real modal state.
// Review-32: registering AND clearing (handler nil) are
// both owner-checked — a superseded stream's teardown
// cannot nil the successor's probe.
+ (void)gpSetModalRefreshHandler:(void (^ _Nullable)(void))handler
                           owner:(id)owner;
+ (void)gpRefreshModalSuspension;
@end

@interface ControllerSupport : NSObject
+ (double)gpPointerSensitivityScale; // Audit IN-10/IN-30

-(id) initWithConfig:(StreamConfiguration*)streamConfig delegate:(id<ControllerSupportDelegate>)delegate;
-(void) connectionEstablished;
// Review-30: modal suspension (see GPInputGate): zeroes
// pad/OSC state to the host on suspend, resends the live
// held state on resume. StreamView drives it from modal
// detection; StreamFrame may also call it directly around
// presenting/dismissing the stream panel.
-(void) gpSetInputSuspended:(BOOL)suspended;
// Review-31: see GPInputGate teardown suppression.
-(void) gpSetTeardownImminent:(BOOL)imminent;

-(void) initAutoOnScreenControlMode:(OnScreenControls*)osc;
// Audit IN-15: what the OSC actually shows (layout 0 PS /
// 1 Xbox, resolved level) so host arrival matches the drawn
// controls. Mid-stream changes apply at next arrival (the
// protocol has no re-announce).
-(void) gpNoteOnScreenControls:(OnScreenControls*)osc
                        layout:(NSInteger)layout
                         level:(NSInteger)level;
// Review-3 A10: update OSC-enabled state when a level is applied.
-(void) gpSetOscEnabled:(BOOL)enabled;
// Review-4 A-M1: leaving Auto (panel toggle / absolute touch)
// stops auto re-evaluation resurrecting the OSC.
-(void) gpSetOscAutoMode:(BOOL)autoMode;
-(void) cleanup;
-(Controller*) getOscController;

-(void) updateLeftStick:(Controller*)controller x:(short)x y:(short)y;
-(void) updateRightStick:(Controller*)controller x:(short)x y:(short)y;

-(void) updateLeftTrigger:(Controller*)controller left:(unsigned char)left;
-(void) updateRightTrigger:(Controller*)controller right:(unsigned char)right;
-(void) updateTriggers:(Controller*)controller left:(unsigned char)left right:(unsigned char)right;

-(void) setButtonFlag:(Controller*)controller flags:(int)flags;
-(void) clearButtonFlag:(Controller*)controller flags:(int)flags;

-(void) updateFinished:(Controller*)controller;

-(void) rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor;
-(void) rumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTrigger rightTrigger:(uint16_t)rightTrigger;
// Safe-B: the vibration slider moved mid-stream; re-apply
// the last host rumble at the new intensity (a host
// holding a steady rumble may never resend it), stopping
// the phone rumble at 0%. Pad motors follow on the next
// host callback, as before.
-(void) gpRefreshVibrationIntensity;
-(void) setMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz;
-(void) setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b;

+(int) getConnectedGamepadMask:(StreamConfiguration*)streamConfig;

-(NSUInteger) getConnectedGamepadCount;

@end
