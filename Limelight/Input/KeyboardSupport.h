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

@end
