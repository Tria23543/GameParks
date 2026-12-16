//
//  KeyboardSupport.m
//  Moonlight
//
//  Created by Diego Waxemberg on 8/25/18.
//  Copyright © 2018 Moonlight Game Streaming Project. All rights reserved.
//

#import "KeyboardSupport.h"
#import "ControllerSupport.h" // Review-14 A-F1/F7 gate
#include <Limelight.h>
@import GameController; // Review-30: coalesced-keyboard sampling

@implementation KeyboardSupport

// Review-12 A-L3: keys currently held on a physical keyboard,
// keyCode -> modifier flags, so a press that landed before the
// connection existed can be replayed on connectionEstablished.
static NSMutableDictionary<NSNumber*, NSNumber*>* gpHeldKeys;
// Review-13 A2: press order. Replay used to iterate the
// dictionary, so a chord could replay its main key before
// its modifiers; release now unwinds in reverse press order.
static NSMutableArray<NSNumber*>* gpHeldKeyOrder;
static __weak id gpHeldKeysOwner;
// Review-30: last physical press-down time per keycode,
// for the keyCommand/text-field dedupe (see the header).
static NSMutableDictionary<NSNumber*, NSNumber*>* gpLastPhysicalDownTime;

+ (void) gpTrackKey:(short)keyCode down:(BOOL)down modifiers:(char)modifiers {
    @synchronized ([KeyboardSupport class]) {
        if (gpHeldKeys == nil) {
            gpHeldKeys = [NSMutableDictionary dictionary];
            gpHeldKeyOrder = [NSMutableArray array];
            gpLastPhysicalDownTime = [NSMutableDictionary dictionary];
        }
        if (down) {
            gpLastPhysicalDownTime[@(keyCode)] =
                @([NSDate timeIntervalSinceReferenceDate]);
            if (gpHeldKeys[@(keyCode)] == nil) {
                [gpHeldKeyOrder addObject:@(keyCode)];
            }
            gpHeldKeys[@(keyCode)] = @(modifiers);
        } else {
            [gpHeldKeys removeObjectForKey:@(keyCode)];
            [gpHeldKeyOrder removeObject:@(keyCode)];
        }
    }
}

+ (void) gpClaimHeldKeys:(id)owner {
    @synchronized ([KeyboardSupport class]) {
        gpHeldKeysOwner = owner;
    }
}

+ (void) gpResendHeldKeys {
    // Review-14 A-F1/F7: held keys live in the gate (source
    // "physical"); replay is the gate's, refcounted against
    // toolbar/typed sources holding the same key.
    [GPInputGate gpReplayHeldInput];
}

// Review-13 A2: send every held key's release (reverse press
// order) and clear the set. Cleanup / keyboard disconnect
// previously left the set intact: keys stuck down on the
// host, then replayed as phantom presses next stream.
+ (void) gpReleaseHeldKeys {
    NSArray<NSNumber*>* order;
    NSDictionary<NSNumber*, NSNumber*>* held;
    @synchronized ([KeyboardSupport class]) {
        order = [gpHeldKeyOrder copy];
        held = [gpHeldKeys copy];
        [gpHeldKeys removeAllObjects];
        [gpHeldKeyOrder removeAllObjects];
    }
    (void)order; (void)held;
    [GPInputGate gpReleaseKeySource:@"physical"]; // Review-14 A-F7
}

+ (BOOL) gpClearHeldKeysIfOwnedBy:(id)owner {
    @synchronized ([KeyboardSupport class]) {
        if (gpHeldKeysOwner != owner) {
            return NO;
        }
        gpHeldKeysOwner = nil;
        [gpHeldKeys removeAllObjects];
        [gpHeldKeyOrder removeAllObjects];
        return YES;
    }
}

+ (void) gpReleaseHeldKeysIfOwnedBy:(id)owner {
    if ([self gpClearHeldKeysIfOwnedBy:owner]) {
        [GPInputGate gpReleaseKeySource:@"physical"];
    }
}

+ (BOOL) gpPhysicalKeyRecentlyPressed:(short)keycode atTime:(NSTimeInterval)time {
    @synchronized ([KeyboardSupport class]) {
        // Review-31: keypad Enter / Globe carry internal
        // identity bits (below) but dedupe as Return/Escape.
        NSArray<NSNumber *> *identities = @[@(keycode)];
        if (keycode == 0x0D) identities = @[@0x0D, @0x200D];
        else if (keycode == 0x1B) identities = @[@0x1B, @0x401B];
        for (NSNumber *identity in identities) {
            if (gpHeldKeys[identity] != nil) {
                return YES; // held right now via presses
            }
            NSNumber *lastDown = gpLastPhysicalDownTime[identity];
            if (lastDown != nil
                && fabs(time - lastDown.doubleValue) < 0.150) {
                return YES;
            }
        }
        return NO;
    }
}

// Review-30/31: VK -> GCKeyCode (HID usage) for every key
// sendKeyEvent: can produce. Toggle keys are excluded
// entirely — Caps Lock, Num Lock, Scroll Lock and Insert:
// their sampled pressed state is a toggle state, not a
// physical hold, so sample-pressing toggles the host
// blind and sample-releasing drops a real hold (the Caps
// rule, applied to all four). Keypad Enter (0x200D) and
// Globe (0x401B) carry internal identity bits so they do
// not conflate with main Enter / Escape in held tracking
// or the gate; GPInputGate strips the bits on send.
+ (NSDictionary<NSNumber*, NSNumber*>*) gpVkToGcKeyCode {
    static NSDictionary<NSNumber*, NSNumber*>* map;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableDictionary<NSNumber*, NSNumber*>* m =
            [NSMutableDictionary dictionary];
        for (int i = 0; i < 26; i++) { // A-Z
            m[@(0x41 + i)] = @(0x04 + i);
        }
        for (int i = 0; i < 9; i++) { // 1-9
            m[@(0x31 + i)] = @(0x1E + i);
        }
        m[@0x30] = @0x27; // 0
        for (int i = 0; i < 12; i++) { // F1-F12
            m[@(0x70 + i)] = @(0x3A + i);
        }
        for (int i = 0; i < 12; i++) { // F13-F24 (Review-31)
            m[@(0x7C + i)] = @(0x68 + i);
        }
        for (int i = 0; i < 9; i++) { // keypad 1-9
            m[@(0x61 + i)] = @(0x59 + i);
        }
        m[@0x60] = @0x62; // keypad 0
        NSDictionary<NSNumber*, NSNumber*>* specials = @{
            @0x0D: @0x28, @0x1B: @0x29, @0x08: @0x2A, @0x09: @0x2B,
            @0x20: @0x2C, @0xBD: @0x2D, @0xBB: @0x2E, @0xDB: @0x2F,
            @0xDD: @0x30, @0xDC: @0x31, @0xBA: @0x33, @0xDE: @0x34,
            @0xC0: @0x35, @0xBC: @0x36, @0xBE: @0x37, @0xBF: @0x38,
            @0x2C: @0x46, @0x13: @0x48,
            @0x24: @0x4A, @0x21: @0x4B, @0x2E: @0x4C, @0x23: @0x4D,
            @0x22: @0x4E, @0x27: @0x4F, @0x25: @0x50, @0x28: @0x51,
            @0x26: @0x52,
            // Review-31: keypad operators, NonUS, misc —
            // all producible by sendKeyEvent: but missing
            // here, so a joining keyboard holding one was
            // lost and a departed one stuck.
            @0x6F: @0x54, @0x6A: @0x55, @0x6D: @0x56,
            @0x6B: @0x57, @0x200D: @0x58, @0x6E: @0x63,
            @0xE2: @0x64, @0x6C: @0x85, @0x03: @0x9B,
            @0x0C: @0x9C, @0xF7: @0xA3, @0xF8: @0xA4,
            @0x401B: @669, // Globe (not Escape's HID)
            // Audit IN-39: keyboard-page volume keys.
            @0xAD: @0x7F, @0xAF: @0x80, @0xAE: @0x81,
            @0xA0: @0xE1, @0xA1: @0xE5, @0xA2: @0xE0, @0xA3: @0xE4,
            @0xA4: @0xE2, @0xA5: @0xE6, @0x5B: @0xE3, @0x5C: @0xE7,
        };
        [m addEntriesFromDictionary:specials];
        map = [m copy];
    });
    return map;
}

+ (void) gpReconcileHeldKeys {
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        if ([GPInputGate gpIsTeardownSuppressed]) {
            return; // Review-31: no replay into a dying stream
        }
        GCKeyboardInput *input = GCKeyboard.coalescedKeyboard.keyboardInput;
        if (input == nil) {
            return; // no keyboard to sample; disconnect path releases
        }
        NSDictionary<NSNumber*, NSNumber*>* map = [self gpVkToGcKeyCode];
        BOOL suspended = [GPInputGate gpIsInputSuspended];
        // Review-31: modifier order + mask. Dictionary order
        // could press a main key before its modifier (or
        // release the modifier first), and sampled presses
        // carried modifier 0 even with Shift/Ctrl held.
        // Press modifiers first, then the rest with the
        // sampled mask; release in the reverse grouping.
        NSSet<NSNumber *> *modifiers = [NSSet setWithArray:
            @[@0xA0, @0xA1, @0xA2, @0xA3, @0xA4, @0xA5, @0x5B, @0x5C]];
        char sampledMask = 0;
        for (NSNumber *vk in modifiers) {
            GCControllerButtonInput *button =
                [input buttonForKeyCode:(GCKeyCode)map[vk].integerValue];
            if (button != nil && button.pressed) {
                switch (vk.intValue) {
                    case 0xA0: case 0xA1: sampledMask |= MODIFIER_SHIFT; break;
                    case 0xA2: case 0xA3: sampledMask |= MODIFIER_CTRL; break;
                    case 0xA4: case 0xA5: sampledMask |= MODIFIER_ALT; break;
                    default: sampledMask |= MODIFIER_META; break;
                }
            }
        }
        NSMutableArray<NSNumber *> *pressOrder = [NSMutableArray array];
        NSMutableArray<NSNumber *> *releaseOrder = [NSMutableArray array];
        for (NSNumber *vk in map) {
            if ([modifiers containsObject:vk]) {
                [pressOrder insertObject:vk atIndex:0];
                [releaseOrder addObject:vk];
            } else {
                [pressOrder addObject:vk];
                [releaseOrder insertObject:vk atIndex:0];
            }
        }
        // Releases first (stale holds), then presses.
        for (NSNumber *vk in releaseOrder) {
            GCControllerButtonInput *button =
                [input buttonForKeyCode:(GCKeyCode)map[vk].integerValue];
            if (button == nil) {
                continue; // layout has no such key: cannot tell
            }
            BOOL tracked;
            @synchronized ([KeyboardSupport class]) {
                tracked = gpHeldKeys[vk] != nil;
            }
            if (!button.pressed && tracked) {
                // Held only on a departed keyboard: stuck.
                [self gpTrackKey:(short)vk.integerValue down:NO modifiers:0];
                [GPInputGate gpKey:(short)(0x8000 | vk.integerValue)
                    down:NO modifier:0 nonNormalized:NO source:@"physical"];
            }
        }
        if (suspended) {
            // Review-31: presses behind a panel are not
            // recorded here; resume re-reconciles and
            // presses whatever is still held then.
            return;
        }
        for (NSNumber *vk in pressOrder) {
            GCControllerButtonInput *button =
                [input buttonForKeyCode:(GCKeyCode)map[vk].integerValue];
            if (button == nil) {
                continue;
            }
            BOOL tracked;
            @synchronized ([KeyboardSupport class]) {
                tracked = gpHeldKeys[vk] != nil;
            }
            if (button.pressed && !tracked) {
                // Held on a joining keyboard, no press event
                // ever fired for it in this stream.
                char mask = sampledMask;
                if (vk.intValue == 0x200D) {
                    mask |= MODIFIER_EXTENDED; // keypad Enter
                }
                [self gpTrackKey:(short)vk.integerValue down:YES modifiers:mask];
                [GPInputGate gpKey:(short)(0x8000 | vk.integerValue)
                    down:YES modifier:mask nonNormalized:NO source:@"physical"];
            }
        }
    }
}

+ (BOOL)sendKeyEventForPress:(UIPress*)press down:(BOOL)down API_AVAILABLE(ios(13.4)) {
    if (press.key != nil) {
        return [KeyboardSupport sendKeyEvent:press.key down:down];
    }
    else {
        short keyCode;

        switch (press.type) {
            case UIPressTypeUpArrow:
                keyCode = 0x26;
                break;
            case UIPressTypeDownArrow:
                keyCode = 0x28;
                break;
            case UIPressTypeLeftArrow:
                keyCode = 0x25;
                break;
            case UIPressTypeRightArrow:
                keyCode = 0x27;
                break;
            default:
                // Unhandled press type
                return NO;
        }
        
        [KeyboardSupport gpTrackKey:keyCode down:down modifiers:0];
        [GPInputGate gpKey:(short)(0x8000 | keyCode) down:down modifier:0
            nonNormalized:NO source:@"physical"]; // Review-14 A-F1/F7
        
        return YES;
    }
}

+ (BOOL)sendKeyEvent:(UIKey*)key down:(BOOL)down API_AVAILABLE(ios(13.4)) {
    char modifierFlags = 0;
    short keyCode = 0;
    
    if (key.modifierFlags & UIKeyModifierShift) {
        modifierFlags |= MODIFIER_SHIFT;
    }
    if (key.modifierFlags & UIKeyModifierAlternate) {
        modifierFlags |= MODIFIER_ALT;
    }
    if (key.modifierFlags & UIKeyModifierControl) {
        modifierFlags |= MODIFIER_CTRL;
    }
    if (key.modifierFlags & UIKeyModifierCommand) {
        modifierFlags |= MODIFIER_META;
    }
    
    // This converts UIKeyboardHIDUsage values to Win32 VK_* values
    // https://docs.microsoft.com/en-us/windows/win32/inputdev/virtual-key-codes
    if (key.keyCode >= UIKeyboardHIDUsageKeyboardA &&
        key.keyCode <= UIKeyboardHIDUsageKeyboardZ) {
        keyCode = (key.keyCode - UIKeyboardHIDUsageKeyboardA) + 0x41;
    }
    else if (key.keyCode == UIKeyboardHIDUsageKeyboard0) {
        // This key is at the beginning of the VK_ range but the end
        // of the UIKeyboardHIDUsageKeyboard range.
        keyCode = 0x30;
    }
    else if (key.keyCode >= UIKeyboardHIDUsageKeyboard1 &&
             key.keyCode <= UIKeyboardHIDUsageKeyboard9) {
        keyCode = (key.keyCode - UIKeyboardHIDUsageKeyboard1) + 0x31;
    }
    else if (key.keyCode == UIKeyboardHIDUsageKeypad0) {
        // This key is at the beginning of the VK_ range but the end
        // of the UIKeyboardHIDUsageKeypad range.
        keyCode = 0x60;
    }
    else if (key.keyCode >= UIKeyboardHIDUsageKeypad1 &&
             key.keyCode <= UIKeyboardHIDUsageKeypad9) {
        keyCode = (key.keyCode - UIKeyboardHIDUsageKeypad1) + 0x61;
    }
    else if (key.keyCode >= UIKeyboardHIDUsageKeyboardF1 &&
             key.keyCode <= UIKeyboardHIDUsageKeyboardF12) {
        keyCode = (key.keyCode - UIKeyboardHIDUsageKeyboardF1) + 0x70;
    }
    else if (key.keyCode >= UIKeyboardHIDUsageKeyboardF13 &&
             key.keyCode <= UIKeyboardHIDUsageKeyboardF24) {
        keyCode = (key.keyCode - UIKeyboardHIDUsageKeyboardF13) + 0x7C;
    }
    else {
        switch (key.keyCode) {
            case UIKeyboardHIDUsageKeyboardReturnOrEnter:
                keyCode = 0x0D;
                break;
            case UIKeyboardHIDUsageKeyboardEscape:
                keyCode = 0x1B;
                break;
            case UIKeyboardHIDUsageKeyboardDeleteOrBackspace:
                keyCode = 0x08;
                break;
            case UIKeyboardHIDUsageKeyboardTab:
                keyCode = 0x09;
                break;
            case UIKeyboardHIDUsageKeyboardSpacebar:
                keyCode = 0x20;
                break;
            case UIKeyboardHIDUsageKeyboardHyphen:
                keyCode = 0xBD;
                break;
            case UIKeyboardHIDUsageKeyboardEqualSign:
                keyCode = 0xBB;
                break;
            case UIKeyboardHIDUsageKeyboardOpenBracket:
                keyCode = 0xDB;
                break;
            case UIKeyboardHIDUsageKeyboardCloseBracket:
                keyCode = 0xDD;
                break;
            case UIKeyboardHIDUsageKeyboardBackslash:
                keyCode = 0xDC;
                break;
            case UIKeyboardHIDUsageKeyboardSemicolon:
                keyCode = 0xBA;
                break;
            case UIKeyboardHIDUsageKeyboardQuote:
                keyCode = 0xDE;
                break;
            case UIKeyboardHIDUsageKeyboardGraveAccentAndTilde:
                keyCode = 0xC0;
                break;
            case UIKeyboardHIDUsageKeyboardComma:
                keyCode = 0xBC;
                break;
            case UIKeyboardHIDUsageKeyboardPeriod:
                keyCode = 0xBE;
                break;
            case UIKeyboardHIDUsageKeyboardSlash:
                keyCode = 0xBF;
                break;
            case UIKeyboardHIDUsageKeyboardCapsLock:
                keyCode = 0x14;
                break;
            case UIKeyboardHIDUsageKeyboardPrintScreen:
                keyCode = 0x2C; // Review-27: VK_SNAPSHOT (0x2A is VK_EXECUTE)
                break;
            case UIKeyboardHIDUsageKeyboardScrollLock:
                keyCode = 0x91;
                break;
            case UIKeyboardHIDUsageKeyboardPause:
                keyCode = 0x13;
                break;
            case UIKeyboardHIDUsageKeyboardInsert:
                keyCode = 0x2D;
                break;
            case UIKeyboardHIDUsageKeyboardHome:
                keyCode = 0x24;
                break;
            case UIKeyboardHIDUsageKeyboardPageUp:
                keyCode = 0x21;
                break;
            case UIKeyboardHIDUsageKeyboardDeleteForward:
                keyCode = 0x2E;
                break;
            case UIKeyboardHIDUsageKeyboardEnd:
                keyCode = 0x23;
                break;
            case UIKeyboardHIDUsageKeyboardPageDown:
                keyCode = 0x22;
                break;
            case UIKeyboardHIDUsageKeyboardRightArrow:
                keyCode = 0x27;
                break;
            case UIKeyboardHIDUsageKeyboardLeftArrow:
                keyCode = 0x25;
                break;
            case UIKeyboardHIDUsageKeyboardDownArrow:
                keyCode = 0x28;
                break;
            case UIKeyboardHIDUsageKeyboardUpArrow:
                keyCode = 0x26;
                break;
            case UIKeyboardHIDUsageKeypadNumLock:
                keyCode = 0x90;
                break;
            case UIKeyboardHIDUsageKeypadSlash:
                keyCode = 0x6F;
                break;
            case UIKeyboardHIDUsageKeypadAsterisk:
                keyCode = 0x6A;
                break;
            case UIKeyboardHIDUsageKeypadHyphen:
                keyCode = 0x6D;
                break;
            case UIKeyboardHIDUsageKeypadPlus:
                keyCode = 0x6B;
                break;
            case UIKeyboardHIDUsageKeypadEnter:
                // Review-31: internal identity bit (see map).
                keyCode = 0x200D;
                modifierFlags |= MODIFIER_EXTENDED;
                break;
            case UIKeyboardHIDUsageKeypadPeriod:
                keyCode = 0x6E;
                break;
            case UIKeyboardHIDUsageKeyboardNonUSBackslash:
                keyCode = 0xE2;
                break;
            case UIKeyboardHIDUsageKeypadComma:
                keyCode = 0x6C;
                break;
            case UIKeyboardHIDUsageKeyboardCancel:
                keyCode = 0x03;
                break;
            case UIKeyboardHIDUsageKeyboardClear:
                keyCode = 0x0C;
                break;
            case UIKeyboardHIDUsageKeyboardCrSelOrProps:
                keyCode = 0xF7;
                break;
            case UIKeyboardHIDUsageKeyboardExSel:
                keyCode = 0xF8;
                break;
            case UIKeyboardHIDUsageKeyboardLeftGUI:
                keyCode = 0x5B;
                break;
            case UIKeyboardHIDUsageKeyboardLeftControl:
                keyCode = 0xA2;
                break;
            case UIKeyboardHIDUsageKeyboardLeftShift:
                keyCode = 0xA0;
                break;
            case UIKeyboardHIDUsageKeyboardLeftAlt:
                keyCode = 0xA4;
                break;
            case UIKeyboardHIDUsageKeyboardRightGUI:
                keyCode = 0x5C;
                break;
            case UIKeyboardHIDUsageKeyboardRightControl:
                keyCode = 0xA3;
                break;
            case UIKeyboardHIDUsageKeyboardRightShift:
                keyCode = 0xA1;
                break;
            case UIKeyboardHIDUsageKeyboardRightAlt:
                keyCode = 0xA5;
                break;
            // Audit IN-39: mute / volume (VK_VOLUME_*).
            // Media-transport and vendor keys are consumer-
            // page usages with no certain GCKeyCode route;
            // they stay dropped+logged below (documented).
            case UIKeyboardHIDUsageKeyboardMute:
                keyCode = 0xAD;
                break;
            case UIKeyboardHIDUsageKeyboardVolumeUp:
                keyCode = 0xAF;
                break;
            case UIKeyboardHIDUsageKeyboardVolumeDown:
                keyCode = 0xAE;
                break;
            case 669: // This value corresponds to the "Globe" or "Language" key on most Apple branded iPad keyboards.
                // Review-31: Escape on the host, but a
                // distinct internal identity from a real
                // Escape key (see map).
                keyCode = 0x401B;
                break;
            default:
                // Review-25: an unhandled usage (media /
                // vendor keys on a physical keyboard) is
                // routine input, not a programming error —
                // log and drop it instead of asserting.
                NSLog(@"Unhandled HID usage: %lu", (unsigned long)key.keyCode);
                return false;
        }
    }
    
    [KeyboardSupport gpTrackKey:keyCode down:down modifiers:modifierFlags];
    [GPInputGate gpKey:(short)(0x8000 | keyCode) down:down modifier:modifierFlags
        nonNormalized:NO source:@"physical"]; // Review-14 A-F1/F7
    return true;
}

+ (struct KeyEvent)translateKeyEvent:(unichar)inputChar withModifierFlags:(UIKeyModifierFlags)modifierFlags {
    struct KeyEvent event;
    event.keycode = 0;
    event.modifier = 0;
    event.modifierKeycode = 0;
    
    // Review-5: combined flags (the special-key commands use
    // Shift|Control etc.) matched no case of the old exact
    // switch and lost every modifier.
    if (modifierFlags & (UIKeyModifierAlphaShift | UIKeyModifierShift)) {
        [KeyboardSupport addShiftModifier:&event];
    }
    if (modifierFlags & UIKeyModifierControl) {
        [KeyboardSupport addControlModifier:&event];
    }
    if (modifierFlags & UIKeyModifierCommand) {
        [KeyboardSupport addMetaModifier:&event];
    }
    if (modifierFlags & UIKeyModifierAlternate) {
        [KeyboardSupport addAltModifier:&event];
    }
    if (inputChar >= 0x30 && inputChar <= 0x39) {
        // Numbers 0-9
        event.keycode = inputChar;
    } else if (inputChar >= 0x41 && inputChar <= 0x5A) {
        // Capital letters
        event.keycode = inputChar;
        [KeyboardSupport addShiftModifier:&event];
    } else if (inputChar >= 0x61 && inputChar <= 0x7A) {
        // Lower case letters
        event.keycode = inputChar - (0x61 - 0x41);
    } switch (inputChar) {
        case ' ': // Spacebar
            event.keycode = 0x20;
            break;
        case '-': // Hyphen '-'
            event.keycode = 0xBD;
            break;
        case '/': // Forward slash '/'
            event.keycode = 0xBF;
            break;
        case ':': // Colon ':'
            event.keycode = 0xBA;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case ';': // Semi-colon ';'
            event.keycode = 0xBA;
            break;
        case '(': // Open parenthesis '('
            event.keycode = 0x39; // '9'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case ')': // Close parenthesis ')'
            event.keycode = 0x30; // '0'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '$': // Dollar sign '$'
            event.keycode = 0x34; // '4'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '&': // Ampresand '&'
            event.keycode = 0x37; // '7'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '@': // At-sign '@'
            event.keycode = 0x32; // '2'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '"':
            event.keycode = 0xDE;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '\'':
            event.keycode = 0xDE;
            break;
        case '!':
            event.keycode = 0x31; // '1'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '?':
            event.keycode = 0xBF; // '/'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case ',':
            event.keycode = 0xBC;
            break;
        case '<':
            event.keycode = 0xBC;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '.':
            event.keycode = 0xBE;
            break;
        case '>':
            event.keycode = 0xBE;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '[':
            event.keycode = 0xDB;
            break;
        case ']':
            event.keycode = 0xDD;
            break;
        case '{':
            event.keycode = 0xDB;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '}':
            event.keycode = 0xDD;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '#':
            event.keycode = 0x33; // '3'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '%':
            event.keycode = 0x35; // '5'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '^':
            event.keycode = 0x36; // '6'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '*':
            event.keycode = 0x38; // '8'
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '+':
            event.keycode = 0xBB;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '=':
            event.keycode = 0xBB;
            break;
        case '_':
            event.keycode = 0xBD;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '\\':
            event.keycode = 0xDC;
            break;
        case '|':
            event.keycode = 0xDC;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '~':
            event.keycode = 0xC0;
            [KeyboardSupport addShiftModifier:&event];
            break;
        case '`':
            event.keycode = 0xC0;
            break;
        case '\t':
            event.keycode = 0x09;
            break;
        default:
            break;
    }
 
    return event;
}

+ (void) addShiftModifier:(struct KeyEvent*)event {
    event->modifier |= MODIFIER_SHIFT; // Review-5: accumulate, don't overwrite
    event->modifierKeycode = 0x10;
}

+ (void) addControlModifier:(struct KeyEvent*)event {
    event->modifier |= MODIFIER_CTRL; // Review-5: accumulate, don't overwrite
    event->modifierKeycode = 0x11;
}

+ (void) addMetaModifier:(struct KeyEvent*)event {
    event->modifier |= MODIFIER_META; // Review-5: accumulate, don't overwrite
    event->modifierKeycode = 0x5B;
}

+ (void) addAltModifier:(struct KeyEvent*)event {
    event->modifier |= MODIFIER_ALT; // Review-5: accumulate, don't overwrite
    event->modifierKeycode = 0x12;
}

@end
