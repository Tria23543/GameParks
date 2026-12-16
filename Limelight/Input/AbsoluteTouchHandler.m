//
//  AbsoluteTouchHandler.m
//  Moonlight
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "AbsoluteTouchHandler.h"

#include <Limelight.h>

// How long the fingers must be stationary to start a right click
#define LONG_PRESS_ACTIVATION_DELAY 0.650f

// How far the finger can move before it cancels a right click
#define LONG_PRESS_ACTIVATION_DELTA 0.01f

// How long the double tap deadzone stays in effect between touch up and touch down
#define DOUBLE_TAP_DEAD_ZONE_DELAY 0.200f // Audit IN-27

// How far the finger can move before it can override the double tap deadzone
#define DOUBLE_TAP_DEAD_ZONE_DELTA 0.012f // Audit IN-27: precise clicks land

@implementation AbsoluteTouchHandler {
    // Review-3 A1: StreamView retains this handler.
    __weak StreamView* view;
    
    NSTimer* longPressTimer;
    // Review-10 A-L2: touches this handler actually owns (the
    // set StreamView forwards). A pencil the host cannot take
    // as a stylus arrives here as a normal touch, but the old
    // direct-touch count excluded it: its lift never matched
    // the ended count and the pressed button stuck. Pen-
    // supported pencils/indirect touches are partitioned out
    // by StreamView and never enter this set.
    NSMutableSet* _gpActiveTouches;
    // Review-25: the long-press already fired (right button
    // down) — returning to one finger must not rearm it.
    BOOL _gpLongPressFired;
    // Review-26/27: a finger that moved too far cancelled
    // its long-press (a drag) — returning to one finger
    // must not rearm it. Per finger (Review-27): the old
    // single flag was only ever set by a lone finger
    // (moves were ignored while two were down), so a
    // finger that dragged while a second was down rearmed
    // on the second's lift, and a stationary second finger
    // was blocked by the first finger's drag. Origins are
    // recorded for every finger, second included.
    NSMutableDictionary<NSValue *, NSValue *> *_gpTouchOrigins;
    NSMutableSet<NSValue *> *_gpMoveCancelledTouches;
    // Review-28: left is actually down from this handler.
    // A gesture that STARTED with two fingers never pressed
    // it, so the return-to-one-finger rearm below must press
    // it then (its old comment assumed it had been down
    // throughout) instead of arming a long-press over a
    // button that was never down.
    BOOL _gpLeftPressed;
    // Review-28: teardown is terminal (see gpInvalidateTimers).
    BOOL _gpInvalidated;
    UITouch* lastTouchDown;
    CGPoint lastTouchDownLocation;
    UITouch* lastTouchUp;
    CGPoint lastTouchUpLocation;
    // Audit IN-27: two-finger scroll / middle-click state.
    BOOL _gpTwoFingerActive;
    BOOL _gpTwoFingerMoved;
    CGPoint _gpTwoFingerMidpoint;
    CGPoint _gpTwoFingerStart;
    NSTimeInterval _gpTwoFingerStartTime;
}

- (void)gpMouseButton:(int)button pressed:(BOOL)pressed {
    [GPInputGate gpMouseButton:button pressed:pressed
                        source:[NSString stringWithFormat:@"absolute:%p", self]];
}
- (id)initWithView:(StreamView*)view {
    self = [self init];
    self->view = view;
    return self;
}

// Review-13 A6: teardown — kill the long-press timer (it
// retains this handler and would press the right button
// after the stream ended) and release held buttons.
// Review-28: and stay dead. The cleared active set meant
// a still-down finger's next move fell into the
// single-finger path and moved the cursor after teardown,
// and a fresh touch-down pressed left / armed the timer
// again — recorded by the gate and replayed into the
// next stream. Every entry point checks _gpInvalidated.
- (void)gpInvalidateTimers {
    _gpInvalidated = YES;
    [longPressTimer invalidate];
    longPressTimer = nil;
    _gpLongPressFired = NO;
    _gpLeftPressed = NO; // Review-28
    [_gpTouchOrigins removeAllObjects]; // Review-27
    [_gpMoveCancelledTouches removeAllObjects];
    if ([_gpActiveTouches count] > 0) {
        [self gpMouseButton:BUTTON_LEFT pressed:NO];
        [self gpMouseButton:BUTTON_RIGHT pressed:NO];
    }
    [_gpActiveTouches removeAllObjects];
    _gpTwoFingerActive = NO;
}

// Review-30: see the header.
- (void)gpCancelCurrentGesture {
    [longPressTimer invalidate];
    longPressTimer = nil;
    if ([_gpActiveTouches count] > 0 || _gpLeftPressed
        || _gpLongPressFired) {
        [self gpMouseButton:BUTTON_LEFT pressed:NO];
        [self gpMouseButton:BUTTON_RIGHT pressed:NO];
    }
    _gpLeftPressed = NO;
    _gpLongPressFired = NO;
    _gpTwoFingerActive = NO;
    [_gpActiveTouches removeAllObjects];
    [_gpTouchOrigins removeAllObjects];
    [_gpMoveCancelledTouches removeAllObjects];
    lastTouchUp = nil; // no double-tap deadzone from a cancelled gesture
}

// Review-25: one arming path for touch-down and for the
// return to a single finger (below).
- (void)gpArmLongPressTimer {
    [longPressTimer invalidate];
    longPressTimer = [NSTimer scheduledTimerWithTimeInterval:LONG_PRESS_ACTIVATION_DELAY
                                                      target:self
                                                    selector:@selector(onLongPressStart:)
                                                    userInfo:nil
                                                     repeats:NO];
}

- (void)onLongPressStart:(NSTimer*)timer {
    // Review-25: a timer that raced a second finger down
    // must not fire under two fingers; the return to one
    // finger rearms it.
    if (_gpInvalidated || [_gpActiveTouches count] != 1) {
        longPressTimer = nil;
        return;
    }
    _gpLongPressFired = YES;
    _gpLeftPressed = NO; // Review-28
    // Raise the left click and start a right click
    [self gpMouseButton:BUTTON_LEFT pressed:NO];
    [self gpMouseButton:BUTTON_RIGHT pressed:YES];
}

// Review-27: per-finger origin / move-cancel bookkeeping.
- (NSValue *)gpKeyForTouch:(UITouch *)touch {
    return [NSValue valueWithPointer:(__bridge const void *)touch];
}
- (void)gpNoteTouchMoved:(UITouch *)touch {
    NSValue *key = [self gpKeyForTouch:touch];
    NSValue *originValue = _gpTouchOrigins[key];
    if (originValue == nil) {
        // No recorded origin (should not happen — began
        // records every finger): start from here rather
        // than cancelling on an unknown distance.
        _gpTouchOrigins[key] =
            [NSValue valueWithCGPoint:[touch locationInView:view]];
        return;
    }
    CGPoint origin = [originValue CGPointValue];
    CGPoint location = [touch locationInView:view];
    if (sqrt(pow((location.x / view.bounds.size.width) - (origin.x / view.bounds.size.width), 2) +
             pow((location.y / view.bounds.size.height) - (origin.y / view.bounds.size.height), 2)) > LONG_PRESS_ACTIVATION_DELTA) {
        [_gpMoveCancelledTouches addObject:key];
    }
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    if (_gpInvalidated) return; // Review-28: after teardown
    if (_gpActiveTouches == nil) {
        _gpActiveTouches = [NSMutableSet set];
        _gpTouchOrigins = [NSMutableDictionary dictionary]; // Review-27
        _gpMoveCancelledTouches = [NSMutableSet set];
    }
    [_gpActiveTouches unionSet:touches];
    // Review-27: every finger's origin, the second included
    // — its drag while the first is down is what the
    // rearm check below needs to know about.
    for (UITouch *newTouch in touches) {
        NSValue *key = [self gpKeyForTouch:newTouch];
        _gpTouchOrigins[key] =
            [NSValue valueWithCGPoint:[newTouch locationInView:view]];
        [_gpMoveCancelledTouches removeObject:key];
    }
    // Ignore touch down events with more than one finger
    if ([_gpActiveTouches count] > 1) {
        // Review-5: a second finger cancels the pending
        // long-press right-click — it used to fire anyway
        // while both fingers were down.
        [longPressTimer invalidate];
        longPressTimer = nil;
        // Audit IN-27: exactly two fingers = scroll /
        // middle-tap gesture. Left releases so scrolling
        // does not drag; a fired long-press (right down)
        // is left alone.
        if ([_gpActiveTouches count] == 2 && !_gpLongPressFired) {
            if (_gpLeftPressed) {
                _gpLeftPressed = NO;
                [self gpMouseButton:BUTTON_LEFT pressed:NO];
            }
            NSArray* gpPair = [_gpActiveTouches allObjects];
            CGPoint gpFirst = [[gpPair objectAtIndex:0] locationInView:view];
            CGPoint gpSecond = [[gpPair objectAtIndex:1] locationInView:view];
            _gpTwoFingerMidpoint = CGPointMake(
                (gpFirst.x + gpSecond.x) / 2,
                (gpFirst.y + gpSecond.y) / 2);
            _gpTwoFingerStart = _gpTwoFingerMidpoint;
            _gpTwoFingerMoved = NO;
            _gpTwoFingerActive = YES;
            _gpTwoFingerStartTime =
                [NSDate timeIntervalSinceReferenceDate];
        }
        return;
    }
    
    UITouch* touch = [touches anyObject];
    CGPoint touchLocation = [touch locationInView:view];
    
    // Don't reposition for finger down events within the deadzone. This makes double-clicking easier.
    if (touch.timestamp - lastTouchUp.timestamp > DOUBLE_TAP_DEAD_ZONE_DELAY ||
        sqrt(pow((touchLocation.x / view.bounds.size.width) - (lastTouchUpLocation.x / view.bounds.size.width), 2) +
             pow((touchLocation.y / view.bounds.size.height) - (lastTouchUpLocation.y / view.bounds.size.height), 2)) > DOUBLE_TAP_DEAD_ZONE_DELTA) {
        [view updateCursorLocation:touchLocation isMouse:NO];
    }
    
    // Press the left button down
    _gpLongPressFired = NO;
    _gpLeftPressed = YES; // Review-28
    [self gpMouseButton:BUTTON_LEFT pressed:YES];

    // Start the long press timer
    [self gpArmLongPressTimer];
    
    lastTouchDown = touch;
    lastTouchDownLocation = touchLocation;
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    if (_gpInvalidated) return; // Review-28: after teardown
    // Review-27: track every finger's move-cancel even
    // while two are down (no cursor move then) — a drag
    // under a second finger must not rearm on its lift.
    for (UITouch *movedTouch in touches) {
        if ([_gpActiveTouches containsObject:movedTouch]) {
            [self gpNoteTouchMoved:movedTouch];
        }
    }
    // Ignore touch move events with more than one finger
    if ([_gpActiveTouches count] > 1) {
        // Audit IN-27: two-finger scroll (both axes).
        if (_gpTwoFingerActive && [_gpActiveTouches count] == 2
            && [GPInputGate gpIsEstablished]) {
            NSArray* gpPair = [_gpActiveTouches allObjects];
            CGPoint gpFirst = [[gpPair objectAtIndex:0] locationInView:view];
            CGPoint gpSecond = [[gpPair objectAtIndex:1] locationInView:view];
            CGPoint gpMid = CGPointMake((gpFirst.x + gpSecond.x) / 2,
                                        (gpFirst.y + gpSecond.y) / 2);
            if (hypot(gpMid.x - _gpTwoFingerStart.x,
                      gpMid.y - _gpTwoFingerStart.y) > 12.0) {
                _gpTwoFingerMoved = YES;
            }
            double gpRawV = (gpMid.y - _gpTwoFingerMidpoint.y) * 10;
            double gpUnitsV = MAX(-32767.0, MIN(32767.0, trunc(gpRawV)));
            if (gpUnitsV != 0) {
                LiSendHighResScrollEvent((short)gpUnitsV);
                _gpTwoFingerMidpoint.y = fabs(gpRawV) > 32767.0
                    ? gpMid.y : _gpTwoFingerMidpoint.y + gpUnitsV / 10;
            }
            double gpRawH = (gpMid.x - _gpTwoFingerMidpoint.x) * 10;
            double gpUnitsH = MAX(-32767.0, MIN(32767.0, trunc(gpRawH)));
            if (gpUnitsH != 0) {
                LiSendHighResHScrollEvent((short)-gpUnitsH);
                _gpTwoFingerMidpoint.x = fabs(gpRawH) > 32767.0
                    ? gpMid.x : _gpTwoFingerMidpoint.x + gpUnitsH / 10;
            }
        }
        return;
    }

    UITouch* touch = [touches anyObject];
    if ([_gpMoveCancelledTouches containsObject:[self gpKeyForTouch:touch]]) {
        // Moved too far since touch down. Cancel the long press timer.
        [longPressTimer invalidate];
        longPressTimer = nil;
    }

    [view updateCursorLocation:[touch locationInView:view] isMouse:NO];
}

- (void)gpTouchesEnded:(NSSet *)touches
             withEvent:(UIEvent *)event
             cancelled:(BOOL)cancelled {
    if (_gpInvalidated) return; // Review-28: teardown released already
    // Review-10 A-L2: release only when the handler's own
    // touches have all ended (cancelled forwards here too).
    BOOL ownedTouchEnded = [_gpActiveTouches intersectsSet:touches];
    [_gpActiveTouches minusSet:touches];
    for (UITouch *endedTouch in touches) { // Review-27
        NSValue *key = [self gpKeyForTouch:endedTouch];
        [_gpTouchOrigins removeObjectForKey:key];
        [_gpMoveCancelledTouches removeObject:key];
    }
    // Review-26/27: no rearm if the REMAINING finger itself
    // move-cancelled (it is mid-drag), or when the finger
    // that left was cancelled by the system rather than
    // lifted — neither is a fresh stationary hold. The
    // lifted finger's own drag no longer blocks a
    // stationary remaining finger.
    UITouch *gpRemaining = [_gpActiveTouches anyObject];
    // Review-28: left is down throughout only when the
    // gesture started with one finger. Two fingers landing
    // together never pressed it (touchesBegan: returns
    // above one finger), so the rearm below armed a
    // long-press over nothing: a quick lift clicked
    // nothing at all, and a hold raised a left that was
    // never down before pressing right at wherever the
    // cursor happened to sit. A sole remaining finger is
    // a left-button hold in absolute mode — press it now,
    // at that finger, exactly as its touch-down would
    // have. This is not gated on the rearm conditions
    // below: a remaining finger that already dragged (or
    // whose partner was cancelled) still drags with left
    // down, it just must not arm the right-click. A fired
    // long-press is the exception: right is down and left
    // was deliberately raised.
    if (ownedTouchEnded && [_gpActiveTouches count] == 1
        && !_gpTwoFingerActive
        && !_gpLongPressFired && !_gpLeftPressed) {
        [view updateCursorLocation:[gpRemaining locationInView:view]
                           isMouse:NO];
        _gpLeftPressed = YES;
        [self gpMouseButton:BUTTON_LEFT pressed:YES];
    }
    if (ownedTouchEnded && [_gpActiveTouches count] == 1
        && !_gpTwoFingerActive
        && !_gpLongPressFired
        && ![_gpMoveCancelledTouches containsObject:
                [self gpKeyForTouch:gpRemaining]]
        && !cancelled) {
        // Review-25: back to one finger — the second finger
        // cancelled the long-press timer (Review-5), and the
        // remaining finger holding still never got its
        // right-click. Rearm from the remaining finger's
        // current position (the move-delta origin follows
        // it, not the lifted finger). If the long-press
        // already fired, right is down and there is nothing
        // to arm. (Left itself is pressed above, Review-28.)
        UITouch* remaining = gpRemaining;
        lastTouchDown = remaining;
        // Review-27: the move-delta origin is the remaining
        // finger's own touch-down point, not wherever it
        // happens to be at rearm.
        NSValue *origin = _gpTouchOrigins[[self gpKeyForTouch:remaining]];
        lastTouchDownLocation = origin != nil
            ? [origin CGPointValue] : [remaining locationInView:view];
        [self gpArmLongPressTimer];
    }
    if (ownedTouchEnded && [_gpActiveTouches count] == 0) {
        // Audit IN-27: quick stationary two-finger tap =
        // middle click.
        if (_gpTwoFingerActive && !_gpTwoFingerMoved && !cancelled
            && [NSDate timeIntervalSinceReferenceDate]
                - _gpTwoFingerStartTime < 0.35) {
            [self gpMouseButton:BUTTON_MIDDLE pressed:YES];
            [self gpMouseButton:BUTTON_MIDDLE pressed:NO];
        }
        _gpTwoFingerActive = NO;
        // Cancel the long press timer
        [longPressTimer invalidate];
        longPressTimer = nil;
        _gpLongPressFired = NO;
        _gpLeftPressed = NO; // Review-28
        [_gpTouchOrigins removeAllObjects]; // Review-27
        [_gpMoveCancelledTouches removeAllObjects];

        // Left button up on finger up
        [self gpMouseButton:BUTTON_LEFT pressed:NO];

        // Raise right button too in case we triggered a long press gesture
        [self gpMouseButton:BUTTON_RIGHT pressed:NO];
        
        // Remember this last touch for touch-down deadzoning
        lastTouchUp = [touches anyObject];
        lastTouchUpLocation = [lastTouchUp locationInView:view];
    }
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    [self gpTouchesEnded:touches withEvent:event cancelled:NO];
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    // Like touchesEnded, except a cancellation must not
    // rearm the long-press (Review-26, see gpTouchesEnded:).
    [self gpTouchesEnded:touches withEvent:event cancelled:YES];
}

@end
