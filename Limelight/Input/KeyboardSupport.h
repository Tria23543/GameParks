//
//  KeyboardSupport.h
//  Moonlight
//
//  Created by Diego Waxemberg on 8/25/18.
//  Copyright © 2018 Moonlight Game Streaming Project. All rights reserved.
//

#import <Foundation/Foundation.h>

@interface KeyboardSupport : NSObject

struct KeyEvent {
    u_short keycode;
    u_short modifierKeycode;
    u_char modifier;
};

+ (BOOL)sendKeyEventForPress:(UIPress*)press down:(BOOL)down API_AVAILABLE(ios(13.4));
+ (BOOL)sendKeyEvent:(UIKey*)key down:(BOOL)down API_AVAILABLE(ios(13.4));
+ (struct KeyEvent) translateKeyEvent:(unichar) inputChar withModifierFlags:(UIKeyModifierFlags)modifierFlags;
// Review-12 A-L3: replay physically-held keys after (re)connect.
+ (void) gpResendHeldKeys;
// Review-13 A2: held-key ownership + release/clear. The set is
// process-global; the newest stream claims it, and only the
// owner's cleanup (or a keyboard disconnect) releases it.
+ (void) gpClaimHeldKeys:(id)owner;
+ (void) gpReleaseHeldKeys;
+ (void) gpReleaseHeldKeysIfOwnedBy:(id)owner;
// Review-24: ownership check + tracking clear WITHOUT the
// gate release, so cleanup can unwind the physical source
// together with the toolbar sources in press order.
// Returns YES when this owner held the set.
+ (BOOL) gpClearHeldKeysIfOwnedBy:(id)owner;
// Review-30: physical-press dedupe. A physical key can
// reach the host through pressesBegan (held), a UIKeyCommand
// (momentary pair) and/or text-field insertion — all three
// for one press. The held presses path is authoritative;
// the other paths ask here whether this keycode's physical
// press is held or began within 150 ms of `time`
// (NSDate timeIntervalSinceReferenceDate), and skip.
+ (BOOL) gpPhysicalKeyRecentlyPressed:(short)keycode atTime:(NSTimeInterval)time;
// Review-30: reconcile tracked held keys against the
// coalesced keyboard's sampled state (connect/disconnect/
// establishment): press keys already held on a joining
// keyboard, release tracked keys no keyboard still holds.
// No-op with no coalesced keyboard. Caps Lock is never
// sample-pressed (its pressed state is a toggle state and
// the host's caps state is unknown — toggling blind would
// desync as often as sync).
+ (void) gpReconcileHeldKeys;

@end
