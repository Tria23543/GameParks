//
//  RelativeTouchHandler.m
//  Moonlight
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "RelativeTouchHandler.h"

#include <Limelight.h>

static const int REFERENCE_WIDTH = 1280;
static const int REFERENCE_HEIGHT = 720;

// Review-13 A8: tap clicks run on ONE serial queue. The old
// concurrent global queue let two quick taps interleave
// press/release (press, press, release, release — a stuck or
// double click), and a click could overtake a drag release.
static dispatch_queue_t gpClickQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.gameparks.clicks",
                                      DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(queue,
            dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0));
    });
    return queue;
}

@implementation RelativeTouchHandler {
    CGPoint touchLocation, originalLocation;
    BOOL touchMoved;
    BOOL isDragging;
    NSTimer* dragTimer;
    NSUInteger peakTouchCount;
    // Review-4 A-M4: the mouse touches currently down, tracked
    // here because StreamView now forwards only the mouse
    // subset — [event allTouches] also counts OSC fingers, which
    // turned a mixed OSC+mouse tap into a right-click and a
    // mouse drag into a two-finger scroll.
    NSMutableSet* _gpActiveMouseTouches;
    NSUInteger _gpClickGeneration; // Review-14 A-F3
    // Review-28: button a queued click currently holds
    // across its 100 ms sleep (0 = none; BUTTON_LEFT is
    // nonzero), so teardown can release it instead of the
    // sleeping block waking into the next session.
    int _gpClickHeldButton;
    char _gpClickHeldModifierMask; // Review-30
    // Review-30: drag press is queued behind any tap click
    // (double-tap-drag keeps its first click); generation
    // cancels a queued press whose finger already lifted.
    NSUInteger _gpDragGeneration;
    BOOL _gpDragButtonHeld;
    // Review-31: drag press queued behind a tap click;
    // moves in that window accumulate here and flush
    // after the press lands instead of moving the cursor
    // button-up first.
    BOOL _gpDragPressPending;
    double _gpPendingDragDeltaX;
    double _gpPendingDragDeltaY;
    char _gpDragModifierMask;
    char _gpGestureModifierMask; // Review-30: at gesture start
    BOOL _gpInvalidated; // Review-28: teardown is terminal
    int _gpStreamWidth; // Audit IN-10 (0 = reference)
    int _gpStreamHeight;
    
#if TARGET_OS_TV
    UIGestureRecognizer* remotePressRecognizer;
    UIGestureRecognizer* remoteLongPressRecognizer;
#endif
    
    // Review-3 A1: StreamView retains this handler.
    __weak UIView* view;
}

// Review-14 A-F1/F7: every button through the gate, refcounted
// against GCMouse/indirect/X1/touch sources holding the same one.
- (void)gpMouseButton:(int)button pressed:(BOOL)pressed {
    [GPInputGate gpMouseButton:button pressed:pressed
                        source:[NSString stringWithFormat:@"relative:%p", self]];
}
// Review-30: tap clicks use their own gate source, so a
// click completing ahead of a queued drag press cannot
// release the drag's hold (same-source mask), and vice
// versa. Modifier snapshots likewise get their own source.
- (void)gpClickMouseButton:(int)button pressed:(BOOL)pressed {
    [GPInputGate gpMouseButton:button pressed:pressed
                        source:[NSString stringWithFormat:@"relative-click:%p", self]];
}
- (void)gpSetSnapshotModifiers:(char)mask pressed:(BOOL)pressed
                        source:(NSString *)source {
    struct { char bit; short keycode; } keys[] = {
        { MODIFIER_SHIFT, 0x10 }, { MODIFIER_CTRL, 0x11 },
        { MODIFIER_ALT, 0x12 }, { MODIFIER_META, 0x5B },
    };
    if (pressed) {
        for (int i = 0; i < 4; i++) {
            if (mask & keys[i].bit) {
                [GPInputGate gpKey:keys[i].keycode down:YES modifier:mask
                    nonNormalized:NO source:source];
            }
        }
    } else {
        for (int i = 3; i >= 0; i--) {
            if (mask & keys[i].bit) {
                [GPInputGate gpKey:keys[i].keycode down:NO modifier:mask
                    nonNormalized:NO source:source];
            }
        }
    }
}
// Audit IN-10: stream resolution for uniform scaling.
- (void)gpSetStreamWidth:(int)width height:(int)height {
    _gpStreamWidth = width;
    _gpStreamHeight = height;
}
- (id)initWithView:(StreamView*)view {
    self = [self init];
    self->view = view;
    
#if TARGET_OS_TV
    remotePressRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(remoteButtonPressed:)];
    remotePressRecognizer.allowedPressTypes = @[@(UIPressTypeSelect)];
    
    remoteLongPressRecognizer = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(remoteButtonLongPressed:)];
    remoteLongPressRecognizer.allowedPressTypes = @[@(UIPressTypeSelect)];
    
    [self->view addGestureRecognizer:remotePressRecognizer];
    [self->view addGestureRecognizer:remoteLongPressRecognizer];
#endif
    
    return self;
}

// Review-28: one queued tap click, generation-checked
// through its sleep, not just before it. The old blocks
// checked the generation, pressed, slept 100 ms and
// released unconditionally: teardown (or a drag start)
// during the sleep bumped the generation, but the button
// stayed recorded as held by this source — replayed as a
// phantom press into the next session at establishment,
// then released by the waking block. Now the held button
// is recorded before the press, under the same lock
// teardown/drag-start bump the generation under, so
// teardown releases exactly what the click holds; and
// the waking block rechecks the generation: changed
// means teardown already released it (or a drag owns
// left now, Review-19 A5) and it must not release again.
// A gate-generation change alone (a claim with no
// teardown of this handler) still releases, clearing the
// hold so it cannot replay.
- (void)gpQueueClickButton:(int)button {
    if (_gpInvalidated) {
        return;
    }
    NSUInteger gpGen = _gpClickGeneration;
    NSUInteger gpGateGen = [GPInputGate gpGeneration];
    // Review-30: snapshot held modifiers NOW. The click
    // can queue behind an in-flight click for 100 ms; a
    // modifier released in that gap used to un-modify a
    // click it was held for (Ctrl+tap landing plain).
    char gpModifierMask = [GPInputGate gpHeldModifierMask];
    NSString *gpModifierSource =
        [NSString stringWithFormat:@"relative-modifier:%p", self];
    dispatch_async(gpClickQueue(), ^{
        @synchronized (self) {
            if (gpGen != self->_gpClickGeneration
                || gpGateGen != [GPInputGate gpGeneration]) {
                return;
            }
            self->_gpClickHeldButton = button;
            self->_gpClickHeldModifierMask = gpModifierMask;
            [self gpSetSnapshotModifiers:gpModifierMask pressed:YES
                                  source:gpModifierSource];
            [self gpClickMouseButton:button pressed:YES];
        }
        // Wait 100 ms to simulate a real button press
        usleep(100 * 1000);
        @synchronized (self) {
            if (self->_gpClickHeldButton == button) {
                self->_gpClickHeldButton = 0;
                self->_gpClickHeldModifierMask = 0;
            }
            if (gpGen == self->_gpClickGeneration) {
                [self gpClickMouseButton:button pressed:NO];
                [self gpSetSnapshotModifiers:gpModifierMask pressed:NO
                                      source:gpModifierSource];
            }
        }
    });
}

// Review-30: begin a drag. The press is enqueued on the
// click queue BEHIND any tap click still queued/in flight
// instead of cancelling it (Review-19 A5): double-tap-drag
// now sends click down/up, then drag down — the host sees
// the double-click-drag. Distinct gate sources (above)
// keep the click's release from dropping the drag.
- (void)gpBeginDrag {
    @synchronized (self) {
        if (_gpInvalidated || isDragging) {
            return;
        }
        isDragging = true;
        _gpDragPressPending = YES; // Review-31
        _gpPendingDragDeltaX = 0;
        _gpPendingDragDeltaY = 0;
        // Union of gesture-start and current: a modifier
        // held for the tap that began a double-tap-drag
        // still modifies the drag if released in between.
        _gpDragModifierMask = _gpGestureModifierMask
            | [GPInputGate gpHeldModifierMask];
        NSUInteger gpDragGen = ++_gpDragGeneration;
        char gpModifierMask = _gpDragModifierMask;
        NSString *gpModifierSource =
            [NSString stringWithFormat:@"relative-drag-modifier:%p", self];
        dispatch_async(gpClickQueue(), ^{
            @synchronized (self) {
                if (gpDragGen != self->_gpDragGeneration
                    || self->_gpInvalidated || !self->isDragging) {
                    return; // lifted/cancelled before the press
                }
                [self gpSetSnapshotModifiers:gpModifierMask pressed:YES
                                      source:gpModifierSource];
                [self gpMouseButton:BUTTON_LEFT pressed:YES];
                self->_gpDragButtonHeld = YES;
                self->_gpDragPressPending = NO;
                // Review-31: flush moves accumulated while
                // the press queued, now button-down.
                int gpMoveX = (int)MAX(-32767.0, MIN(32767.0,
                    trunc(self->_gpPendingDragDeltaX)));
                int gpMoveY = (int)MAX(-32767.0, MIN(32767.0,
                    trunc(self->_gpPendingDragDeltaY)));
                self->_gpPendingDragDeltaX = 0;
                self->_gpPendingDragDeltaY = 0;
                if ((gpMoveX != 0 || gpMoveY != 0)
                    && [GPInputGate gpIsEstablished]
                    && ![GPInputGate gpIsInputSuspended]) {
                    LiSendMouseMoveEvent(gpMoveX, gpMoveY);
                    [GPInputGate gpNoteRelativeCursorMove];
                }
            }
        });
    }
}

- (void)gpEndDrag {
    @synchronized (self) {
        if (!isDragging) {
            return;
        }
        isDragging = false;
        _gpDragPressPending = NO; // Review-31
        _gpPendingDragDeltaX = 0;
        _gpPendingDragDeltaY = 0;
        _gpDragGeneration += 1; // cancel a still-queued press
        if (_gpDragButtonHeld) {
            _gpDragButtonHeld = NO;
            [self gpMouseButton:BUTTON_LEFT pressed:NO];
            [self gpSetSnapshotModifiers:_gpDragModifierMask pressed:NO
                source:[NSString stringWithFormat:
                    @"relative-drag-modifier:%p", self]];
            _gpDragModifierMask = 0;
        }
    }
}

- (BOOL)isConfirmedMove:(CGPoint)currentPoint from:(CGPoint)originalPoint {
    // Movements of greater than 5 pixels are considered confirmed
    return hypotf(originalPoint.x - currentPoint.x, originalPoint.y - currentPoint.y) >= 5;
}

- (void)onDragStart:(NSTimer*)timer {
    if (!_gpInvalidated && !touchMoved && !isDragging){
        [self gpBeginDrag]; // Review-30: queued behind tap clicks
    }
}

// Review-30: see the header.
- (void)gpCancelCurrentGesture {
    [dragTimer invalidate];
    dragTimer = nil;
    @synchronized (self) {
        _gpClickGeneration += 1; // retire queued tap clicks
        if (_gpClickHeldButton != 0) {
            [self gpClickMouseButton:_gpClickHeldButton pressed:NO];
            [self gpSetSnapshotModifiers:_gpClickHeldModifierMask
                pressed:NO source:[NSString stringWithFormat:
                    @"relative-modifier:%p", self]];
            _gpClickHeldButton = 0;
            _gpClickHeldModifierMask = 0;
        }
    }
    [self gpEndDrag];
    [_gpActiveMouseTouches removeAllObjects];
    peakTouchCount = 0;
    _gpGestureModifierMask = 0; // Review-31: no inheritance
    touchMoved = true; // this gesture can never tap
}

// Review-13 A6: teardown — kill the drag timer (it retains
// this handler and would press the left button after the
// stream ended) and release a live drag.
- (void)gpInvalidateTimers {
    // Review-28: terminal, like the absolute handler — a
    // touch after teardown re-armed the drag timer / queued
    // a click whose press the gate recorded for replay.
    _gpInvalidated = YES;
    [dragTimer invalidate];
    dragTimer = nil;
    // Review-28: under the click queue's lock (see
    // gpQueueClickButton:): retire queued clicks and
    // release a click still sleeping on its press, so it
    // neither sticks nor replays into the next session.
    @synchronized (self) {
        _gpClickGeneration += 1; // Review-14 A-F3
        if (_gpClickHeldButton != 0) {
            [self gpClickMouseButton:_gpClickHeldButton pressed:NO];
            [self gpSetSnapshotModifiers:_gpClickHeldModifierMask
                pressed:NO source:[NSString stringWithFormat:
                    @"relative-modifier:%p", self]];
            _gpClickHeldButton = 0;
            _gpClickHeldModifierMask = 0;
        }
    }
    [self gpEndDrag]; // Review-30
    [_gpActiveMouseTouches removeAllObjects];
    peakTouchCount = 0;
    _gpGestureModifierMask = 0; // Review-31
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    if (_gpInvalidated) return; // Review-28: after teardown
    if (_gpActiveMouseTouches == nil) {
        _gpActiveMouseTouches = [NSMutableSet set];
    }
    // Review-5: only a fresh gesture resets touchMoved. A
    // second finger landing after the first had already moved
    // used to erase that, turning the lift into a right-click;
    // and the drag timer kept running under two fingers, so a
    // stationary two-finger hold started a left-button drag.
    if ([_gpActiveMouseTouches count] == 0) {
        touchMoved = false;
        peakTouchCount = 0; // Review-9 A-L4: fresh gesture
        _gpGestureModifierMask = [GPInputGate gpHeldModifierMask];
    }
    [_gpActiveMouseTouches unionSet:touches];
    if ([_gpActiveMouseTouches count] >= 2) {
        [dragTimer invalidate];
        dragTimer = nil;
    }
    peakTouchCount = MAX(peakTouchCount, [_gpActiveMouseTouches count]);
    if ([_gpActiveMouseTouches count] == 1) {
        UITouch *touch = [_gpActiveMouseTouches anyObject];
        originalLocation = touchLocation = [touch locationInView:view];
        if (!isDragging) {
            dragTimer = [NSTimer scheduledTimerWithTimeInterval:0.450
                                                     target:self
                                                   selector:@selector(onDragStart:)
                                                   userInfo:nil
                                                    repeats:NO];
        }
    }
    else if ([_gpActiveMouseTouches count] == 2) {
        CGPoint firstLocation = [[[_gpActiveMouseTouches allObjects] objectAtIndex:0] locationInView:view];
        CGPoint secondLocation = [[[_gpActiveMouseTouches allObjects] objectAtIndex:1] locationInView:view];

        originalLocation = touchLocation = CGPointMake((firstLocation.x + secondLocation.x) / 2, (firstLocation.y + secondLocation.y) / 2);
    }
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    if (_gpInvalidated) return; // Review-28: after teardown
    // Review-4 A-M4: mouse touches only (see the ivar comment);
    // fall back to the forwarded set if no began was seen.
    NSSet *mouseTouches = [_gpActiveMouseTouches count] > 0
        ? _gpActiveMouseTouches : touches;
    if ([mouseTouches count] == 1) {
        UITouch *touch = [mouseTouches anyObject];
        CGPoint currentLocation = [touch locationInView:view];
        
        if (touchLocation.x != currentLocation.x ||
            touchLocation.y != currentLocation.y)
        {
            // Audit IN-10: ONE uniform scale (was anisotropic
            // 1280/w vs 720/h, distorting diagonals), based
            // on the actual stream width when known, times
            // the pointer-sensitivity setting (100 = the
            // horizontal feel shipped; vertical now matches
            // it instead of running ~35% hotter).
            CGFloat gpReference = _gpStreamWidth > 0
                ? _gpStreamWidth : REFERENCE_WIDTH;
            CGFloat gpUniform = view.bounds.size.width > 0
                ? gpReference / view.bounds.size.width : 1.0;
            gpUniform *= [ControllerSupport gpPointerSensitivityScale];
            CGFloat scaleX = gpUniform;
            CGFloat scaleY = gpUniform;
            // Review-30: clamp to the short the wire takes,
            // retaining the excess in touchLocation (only
            // the sent amount advances it, below) — a huge
            // jump (rotation/resize) wrapped direction.
            int deltaX = (int)MAX(-32767.0, MIN(32767.0,
                trunc((currentLocation.x - touchLocation.x) * scaleX)));
            int deltaY = (int)MAX(-32767.0, MIN(32767.0,
                trunc((currentLocation.y - touchLocation.y) * scaleY)));

            if (deltaX != 0 || deltaY != 0) {
                BOOL gpClamped =
                    fabs((currentLocation.x - touchLocation.x) * scaleX) > 32767.0
                    || fabs((currentLocation.y - touchLocation.y) * scaleY) > 32767.0;
                @synchronized (self) {
                    if (isDragging && _gpDragPressPending) {
                        // Review-31: press not landed yet —
                        // accumulate, do not move button-up.
                        _gpPendingDragDeltaX += deltaX;
                        _gpPendingDragDeltaY += deltaY;
                    } else if ([GPInputGate gpIsEstablished]) {
                        LiSendMouseMoveEvent(deltaX, deltaY); // Review-14 A-F1
                        [GPInputGate gpNoteRelativeCursorMove]; // Review-23 L1
                    }
                }
                if (gpClamped) {
                    // Review-31: drop clamped excess beyond
                    // the send instead of refiring it as a
                    // jump on the next move.
                    touchLocation = currentLocation;
                } else {
                    // Review-28: advance each axis only by what
                    // was actually sent. Snapping touchLocation
                    // to the finger discarded the sub-unit
                    // residual of the other axis on every
                    // diagonal move — a slow diagonal whose Y
                    // scaled to <1 per event while X reached 1
                    // never moved the cursor in Y at all.
                    touchLocation.x += deltaX / scaleX;
                    touchLocation.y += deltaY / scaleY;
                }
                
                // If we've moved far enough to confirm this wasn't just human/machine error,
                // mark it as such.
                if ([self isConfirmedMove:touchLocation from:originalLocation]) {
                    touchMoved = true;
                }
            }
        }
    } else if ([mouseTouches count] == 2) {
        CGPoint firstLocation = [[[mouseTouches allObjects] objectAtIndex:0] locationInView:view];
        CGPoint secondLocation = [[[mouseTouches allObjects] objectAtIndex:1] locationInView:view];
        
        CGPoint avgLocation = CGPointMake((firstLocation.x + secondLocation.x) / 2, (firstLocation.y + secondLocation.y) / 2);
        if ([GPInputGate gpIsEstablished]) {
            // Review-29: advance touchLocation.y only by
            // what was sent (whole high-res units / 10).
            // Snapping it to the midpoint below discarded
            // the sub-unit remainder every event, so a slow
            // two-finger scroll (<0.1 pt/event) never moved.
            double gpRawScroll = (avgLocation.y - touchLocation.y) * 10;
            double scrollUnits = MAX(-32767.0, MIN(32767.0,
                trunc(gpRawScroll)));
            if (scrollUnits != 0) {
                LiSendHighResScrollEvent((short)scrollUnits); // Review-14 A-F1
                // Review-31: clamped excess dropped, not
                // stranded to refire on the next move.
                touchLocation.y = fabs(gpRawScroll) > 32767.0
                    ? avgLocation.y
                    : touchLocation.y + scrollUnits / 10;
            }
            // Audit IN-28: horizontal two-finger scroll too
            // (midpoint X was discarded). Sign matches the
            // GCMouse/indirect paths in StreamView.
            double gpRawHScroll = (avgLocation.x - touchLocation.x) * 10;
            double hScrollUnits = MAX(-32767.0, MIN(32767.0,
                trunc(gpRawHScroll)));
            if (hScrollUnits != 0) {
                LiSendHighResHScrollEvent((short)-hScrollUnits);
                touchLocation.x = fabs(gpRawHScroll) > 32767.0
                    ? avgLocation.x
                    : touchLocation.x + hScrollUnits / 10;
            }
        } else {
            // Gated scroll is discarded, not replayed.
            touchLocation = avgLocation;
        }

        // If we've moved far enough to confirm this wasn't just human/machine error,
        // mark it as such.
        // Review-12 A-L1: compare the two-finger midpoint that
        // originalLocation holds, not whichever finger the set
        // happens to list first.
        if ([self isConfirmedMove:avgLocation from:originalLocation]) {
            touchMoved = true;
        }
        // touchLocation.y deliberately not snapped to
        // avgLocation.y: it holds the scroll residual.
    }
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    if (_gpInvalidated) return; // Review-28: after teardown
    // Review-9 A-L4: fingers still down after this lift mean
    // the gesture is not over. The old code released an
    // in-progress drag and fired the two-finger right-click
    // when the SECOND finger lifted, leaving the first finger
    // down with no drag and a stray click.
    NSMutableSet *remainingTouches = [NSMutableSet setWithSet:_gpActiveMouseTouches ?: [NSSet set]];
    [remainingTouches minusSet:touches];
    if ([remainingTouches count] > 0) {
        if ([remainingTouches count] == 2) {
            // Review-10 A-L3: 3->2 fingers — resync the scroll
            // midpoint to the survivors, or the next two-finger
            // move scrolls by the jump from the stale midpoint.
            NSArray *survivors = [remainingTouches allObjects];
            CGPoint first = [[survivors objectAtIndex:0] locationInView:view];
            CGPoint second = [[survivors objectAtIndex:1] locationInView:view];
            touchLocation = CGPointMake((first.x + second.x) / 2, (first.y + second.y) / 2);
        }
        if ([remainingTouches count] == 1) {
            touchLocation = [[remainingTouches anyObject] locationInView:view];
            if (isDragging) {
                // Drag continues under the survivor; its lift
                // releases the drag and must not click.
                touchMoved = true;
            } else if (!touchMoved) {
                // Lone survivor that never moved: re-arm the
                // drag timer the second finger cancelled, from
                // the survivor's position. If it lifts first,
                // the two-finger tap still right-clicks below.
                originalLocation = touchLocation;
                [dragTimer invalidate];
                dragTimer = [NSTimer scheduledTimerWithTimeInterval:0.450
                                                             target:self
                                                           selector:@selector(onDragStart:)
                                                           userInfo:nil
                                                            repeats:NO];
            } else {
                touchMoved = true;
            }
        }
        [_gpActiveMouseTouches minusSet:touches];
        return;
    }
    [dragTimer invalidate];
    dragTimer = nil;
    if (isDragging) {
        [self gpEndDrag]; // Review-30
    } else if (!touchMoved) {
        // Review-28: gpQueueClickButton: carries the
        // generation checks through the press sleep (and
        // the Review-19 A5 drag-owns-left rule).
        if (peakTouchCount == 2) {
            Log(LOG_D, @"Sending right mouse button press");
            [self gpQueueClickButton:BUTTON_RIGHT];
        } else if (peakTouchCount == 1) {
            Log(LOG_D, @"Sending left mouse button press");
            [self gpQueueClickButton:BUTTON_LEFT];
        }
    }
    
    // Review-9 A-L4: survivor resync moved to the top — this
    // point is only reached when no mouse touches remain.
    [_gpActiveMouseTouches minusSet:touches];
    peakTouchCount = 0;
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    if (_gpInvalidated) return; // Review-28: after teardown
    // Review-11 A-L7: a cancelled finger poisons the tap. One
    // of two fingers cancelling left the survivor unmoved with
    // peakTouchCount 2, so its lift fired the two-finger
    // right-click for a gesture the system had interrupted.
    // Suppress any tap from this gesture (also stops the
    // survivor drag-timer re-arm below, which keys off
    // !touchMoved); a live drag is unaffected — it already
    // has touchMoved set and releases on the survivor's lift.
    if (touches.count > 0) {
        touchMoved = true;
    }
    [_gpActiveMouseTouches minusSet:touches];
    if ([_gpActiveMouseTouches count] == 0) {
        // Review-9 A-L4: release the drag only when no mouse
        // touches remain (same rule as touchesEnded:).
        [dragTimer invalidate];
        dragTimer = nil;
        if (isDragging) {
            [self gpEndDrag]; // Review-30
        }
        peakTouchCount = 0;
    } else if ([_gpActiveMouseTouches count] == 2) {
        // Review-10 A-L3: same 3->2 midpoint resync as ended.
        NSArray *survivors = [_gpActiveMouseTouches allObjects];
        CGPoint first = [[survivors objectAtIndex:0] locationInView:view];
        CGPoint second = [[survivors objectAtIndex:1] locationInView:view];
        touchLocation = CGPointMake((first.x + second.x) / 2, (first.y + second.y) / 2);
    } else if ([_gpActiveMouseTouches count] == 1) {
        // Review-5: mirror touchesEnded:'s survivor resync, or
        // the next move jumps from the cancelled finger's
        // position and the survivor's lift can click.
        // Review-9 A-L4: an in-progress drag continues under
        // the survivor; an unmoved survivor with no drag gets
        // its drag timer re-armed.
        touchLocation = [[_gpActiveMouseTouches anyObject] locationInView:view];
        if (isDragging) {
            touchMoved = true;
        } else if (!touchMoved) {
            originalLocation = touchLocation;
            [dragTimer invalidate];
            dragTimer = [NSTimer scheduledTimerWithTimeInterval:0.450
                                                         target:self
                                                       selector:@selector(onDragStart:)
                                                       userInfo:nil
                                                        repeats:NO];
        } else {
            touchMoved = true;
        }
    }
}

#if TARGET_OS_TV
- (void)remoteButtonPressed:(id)sender {
    // Review-20 A3: a tap recognizer also fires on release
    // after a long-press drag (and for a second press during
    // one). Queueing a click then pressed/released the button
    // the drag owns, killing the drag mid-gesture. The drag's
    // own release ends it; no click is owed.
    if (_gpInvalidated || isDragging) {
        return;
    }
    // Mark this as touchMoved synchronously to avoid a
    // duplicate press on touch up — inside the queued block
    // it raced touchesEnded:'s check.
    touchMoved = true;
    Log(LOG_D, @"Sending left mouse button press");
    [self gpQueueClickButton:BUTTON_LEFT]; // Review-28
}
- (void)remoteButtonLongPressed:(UILongPressGestureRecognizer*)sender {
    // Review-20 A3: the recognizer reports Began/Changed/
    // Ended/Cancelled; pressing on every callback re-pressed
    // (gate-refcounted) and never released on Ended, so the
    // drag could stick or double-count. Began starts the
    // drag once; Ended/Cancelled/Failed release it (the
    // touch lift may beat it there — isDragging makes the
    // second release a no-op).
    switch (sender.state) {
        case UIGestureRecognizerStateBegan:
            if (_gpInvalidated || isDragging) {
                return;
            }
            Log(LOG_D, @"Holding left mouse button");
            [self gpBeginDrag]; // Review-30: behind queued taps
            break;
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            [self gpEndDrag]; // Review-30
            break;
        default:
            break;
    }
}
#endif

@end
