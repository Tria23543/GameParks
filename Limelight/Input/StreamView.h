//
//  StreamView.h
//  Moonlight
//
//  Created by Cameron Gutman on 10/19/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "ControllerSupport.h"
#import "OnScreenControls.h"
#import "Moonlight-Swift.h"
#import "StreamConfiguration.h"

@protocol UserInteractionDelegate <NSObject>

- (void) userInteractionBegan;
- (void) userInteractionEnded;

@end

@class VideoDecoderRenderer;

#if TARGET_OS_TV
@interface StreamView : UIView <X1KitMouseDelegate, UITextFieldDelegate>
#else
@interface StreamView : UIView <X1KitMouseDelegate, UITextFieldDelegate, UIPointerInteractionDelegate>
#endif

// GameParks: the video renderer that draws into this view. Weak: the
// renderer is owned by the stream's connection machinery, not the view.
// layoutSubviews calls its updateDisplayLayerGeometry whenever this
// view's size changes, so the video refits after rotation — the same
// hook that refreshes the on-screen controls.
@property (nonatomic, weak) VideoDecoderRenderer *videoRenderer;

- (void) setupStreamView:(ControllerSupport*)controllerSupport
     interactionDelegate:(id<UserInteractionDelegate>)interactionDelegate
                  config:(StreamConfiguration*)streamConfig;
- (void) showOnScreenControls;
// GameParks v2.18: open the iPhone keyboard over the stream — the
// same keyboard the three-finger tap toggles; typed text is sent
// to the PC. And the on-screen controller layout: 0 = PS5,
// 1 = Xbox, applied live.
- (void) showKeyboard;
// GameParks: type text into the host (clipboard paste). Short text
// the US-layout key table covers is sent as real keystrokes, symbols
// and shift states included; longer text, or characters with no key,
// goes as one UTF-8 text event — the on-screen keyboard's fallback.
- (void) pasteText:(NSString *)text;
// Audit-net V13: line breaks become spaces, no Enter typed.
- (void) pasteText:(NSString *)text withoutEnter:(BOOL)withoutEnter;
- (void) setOnScreenControllerLayout:(NSInteger)layout;
// GameParks v2.59: controller opacity percent (20-100, 70 =
// shipped look), applied live from the stream menu.
- (void) setOnScreenControlsOpacityPercent:(CGFloat)percent;
- (void) setOnScreenControlsSizePercent:(CGFloat)percent;
- (OnScreenControlsLevel) getCurrentOscState;

// GameParks: re-apply the on-screen-controls level from the current
// settings record, using exactly the branch setupStreamView used at
// stream start (absolute touch mode forces Off; Auto goes through
// ControllerSupport's auto mode; anything else is set directly).
// Lets the in-stream menu show/hide the virtual gamepad live, after
// the new level has been saved to the settings store.
- (void) gpApplyOnScreenControlsFromSettings:(ControllerSupport*)controllerSupport;
- (void) gpResendHeldMouseButtons; // Review-12 A-L3
- (void) gpSyncPendingPenDowns; // Review-19 A2
- (void) gpSyncPendingPositions; // Review-20 A1
- (void) gpSyncPendingCursorPosition; // Review-22 A1
// Review-13 A6: invalidate timers and release held input at
// stream teardown (the interaction/drag/long-press timers
// retain their targets, so dealloc alone never runs).
- (void) gpTeardown;
// Review-30: modal input suspension. StreamView detects a
// presented panel/alert itself (timer + input-path checks)
// and suspends pad/mouse/key/X1 input behind it; StreamFrame
// may also drive it explicitly around presenting/dismissing
// the stream panel for immediacy.
- (void) gpSetInputSuspended:(BOOL)suspended;
// Review-30: cancel an in-flight paste (new paste, live
// input, keyboard close and modal suspension also cancel).
- (void) gpCancelPaste;
// Review-31: teardown-imminent suppression (see
// GPInputGate). StreamFrame must call this with YES
// BEFORE gpReleaseMenuInputSuspension on teardown paths
// (willMoveToParent: parent==nil, returnToMainFrame),
// otherwise that resume replays/flushes held and
// momentary input into the dying stream. gpTeardown and
// ControllerSupport cleanup also set it as a backstop,
// but they run after the resume, so they cannot replace
// the early call.
- (void) gpSetTeardownImminent:(BOOL)imminent;
// GameParks v2.60: live touchpad mode switch (panel). Swaps
// the touch handler and re-applies the controls level from
// settings (absolute forces the pad off, relative restores
// it). The caller owns the absolute-mode zoom scroll view.
- (void) gpSetAbsoluteTouchMode:(BOOL)absolute
              controllerSupport:(ControllerSupport*)controllerSupport;
// GameParks v2.60: position-editor forwarding to the
// on-screen controls (see OnScreenControls.h). The editor
// overlay takes the touches; modal suspension + the
// controls' own editing guard keep game input out.
- (void) gpBeginPositionEditing;
- (void) gpEndPositionEditingSave:(BOOL)save;
- (void) gpResetPositionEditing;
- (void) gpApplyEditorLayout:(NSInteger)layout level:(NSInteger)level;
- (NSString* _Nullable) gpPositionGroupAtPoint:(CGPoint)point;
- (CGPoint) gpPositionGroupCenter:(NSString*)group;
- (CGPoint) gpMovePositionGroup:(NSString*)group byDelta:(CGPoint)delta;
- (NSInteger) gpOnScreenControlsLevelRaw;
// Review-31/32: consume the touch driving a PLAUSIBLE
// edge-exit swipe so it cannot also move/click the
// mouse. Only Began/Changed/Ended with a deliberate
// rightward translation, the swipe touch present near
// the recognizer location, no other finger, no
// keyboard/modal, and not OSC-claimed is consumed —
// guard-fail/OSC/gameplay touches and Failed/Cancelled
// (swipe touch already lifted; the nearest active
// touch would be the wrong finger) are left alone.
// StreamFrame may keep calling this on every recognizer
// state before/alongside its guard decision; the
// Failed/Cancelled calls are now no-ops here, so
// dropping those states at the call site is optional
// cleanup, not required wiring.
- (void) gpConsumeEdgeExitSwipeTouch:(id)recognizer;
// Review-30: left-edge exit-swipe guard for StreamFrame's
// recognizer (delegate shouldBegin / action state check):
// NO when the swipe touch began on an on-screen control,
// another finger is down, the keyboard is open, or input
// is modal-suspended; requires a deliberate rightward
// translation. Pass the UIScreenEdgePanGestureRecognizer.
- (BOOL) gpShouldAllowEdgeExitSwipe:(id)recognizer;
// Begin variant for gestureRecognizerShouldBegin: (no
// translation threshold yet at that point).
- (BOOL) gpShouldAllowEdgeExitSwipeBegin:(id)recognizer;

#if !TARGET_OS_TV
- (void) updateCursorLocation:(CGPoint)location isMouse:(BOOL)isMouse;
#endif

@end
