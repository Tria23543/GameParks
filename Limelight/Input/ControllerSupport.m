//
//  ControllerSupport.m
//  Moonlight
//
//  Created by Cameron Gutman on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "ControllerSupport.h"
#import "Controller.h"

#import "OnScreenControls.h"
#import "KeyboardSupport.h"

#import "DataManager.h"
#import <objc/runtime.h>
#include "Limelight.h"

// Review-8: handler ownership tokens. A GCController/GCMouse has
// ONE handler slot; when a restart swap's new stream registers on
// the same pad/mouse before the old stream's cleanup runs, the
// old cleanup (even limited to pads it registered, review-7)
// nilled the NEW stream's handlers, killing physical input.
// Registering stamps the device with this instance; unregister
// only clears handlers this instance still owns.
static const void *GPControllerSupportOwnerKey = &GPControllerSupportOwnerKey;
// Review-9 A-L3: per-mouse pressed-button mask, so a mouse that
// disconnects (or is unregistered at cleanup) with a button held
// releases exactly the buttons it pressed instead of leaving
// them stuck down on the host.
static const void *GPMousePressedMaskKey = &GPMousePressedMaskKey;

@import GameController;
@import AudioToolbox;

static const double MOUSE_SPEED_DIVISOR = 1.25;

// Review-14 A-F1/F2/F7: see GPInputGate in the header.
@implementation GPInputGate
static __weak id gpGateOwner;
static BOOL gpGateEstablished;
static NSUInteger gpGateGeneration;
static NSMutableDictionary<NSString *, NSNumber *> *gpMouseMasksBySource;
static NSMutableDictionary<NSString *, NSMutableSet<NSNumber *> *> *gpKeysBySource;
static NSMutableDictionary<NSNumber *, NSDictionary *> *gpKeySpecs;
// Review-27: the aggregate spec above used to be the FIRST
// holder's, kept even after that holder released while
// another source still held the key — a later replay then
// sent the departed holder's modifier/nonNormalized spec
// (e.g. physical Shift+A released, toolbar A still held,
// replay sent Shift+A). Specs are now per source, the
// aggregate follows the earliest CURRENT holder, and the
// spec actually sent this session is kept separately so
// the eventual UP still pairs with the DOWN the host got.
static NSMutableDictionary<NSString *, NSMutableDictionary<NSNumber *, NSDictionary *> *>
    *gpKeySpecsBySource;
static NSMutableDictionary<NSNumber *, NSMutableArray<NSString *> *>
    *gpKeyHoldersByIdentity;
static NSMutableDictionary<NSNumber *, NSDictionary *> *gpSentKeySpecs;
// Review-15 A2: what the host has actually been sent down in
// this established period. Replay used to re-press everything
// held on every call (connectionEstablished replayed, then
// gpResendHeldMouseButtons replayed again, a keyboard connect
// replayed a third time) — duplicate presses / key repeats.
// Replay now sends only held input not already sent; a fresh
// establishment clears the sent set so the new host session
// gets the full held state exactly once.
static NSUInteger gpSentMouseMask;
static NSMutableSet<NSNumber *> *gpSentKeys;
// Review-22 A4: key press order (first holder wins the slot).
// Replay used identity order and bulk release used set order,
// so a chord could replay/release in any sequence.
static NSMutableArray<NSNumber *> *gpKeyOrder;
// Review-23 L2: toolbar source -> owning stream (pointer).
static NSMutableDictionary<NSString *, NSValue *> *gpToolbarOwnersBySource;
// Review-23 L1: see gpNoteRelativeCursorMove in the header.
static NSUInteger gpRelativeCursorMoveGeneration;
// Review-24: key sources whose release is parked until
// every mouse button is up (see
// gpReleaseKeySourceWhenMouseIdle: in the header).
// Review-25: source -> snapshot of the key identities held
// when parked (per-key, not per-source).
static NSMutableDictionary<NSString *, NSMutableSet<NSNumber *> *>
    *gpPendingKeyReleasesBySource;
// Review-30: modal suspension + typed-text modifier
// suspension + live-input generation (see the header).
static BOOL gpInputSuspended;
static int gpTypedModifierSuspensionDepth;
static NSMutableSet<NSNumber *> *gpSuppressedModifierIdentities;
static NSUInteger gpLiveInputGeneration;
// Review-31: teardown suppression + modal-refresh probe.
static BOOL gpTeardownSuppressed;
static void (^gpModalRefreshHandler)(void);
static __weak id gpModalRefreshOwner;

static BOOL gpIsModifierIdentity(NSNumber *identity) {
    switch ([identity intValue]) {
        case 0x10: case 0x11: case 0x12:       // generic Shift/Ctrl/Alt
        case 0x5B: case 0x5C:                  // L/R GUI
        case 0xA0: case 0xA1:                  // L/R Shift
        case 0xA2: case 0xA3:                  // L/R Ctrl
        case 0xA4: case 0xA5:                  // L/R Alt
            return YES;
        default:
            return NO;
    }
}
static BOOL gpIsTypedSource(NSString *source) {
    return [source isEqualToString:@"typed"]
        || [source isEqualToString:@"typed-modifier"]
        || [source hasPrefix:@"textfield:"];
}

+ (void)gpEnsureStorage {
    if (gpMouseMasksBySource == nil) {
        gpMouseMasksBySource = [NSMutableDictionary dictionary];
        gpKeysBySource = [NSMutableDictionary dictionary];
        gpKeySpecs = [NSMutableDictionary dictionary];
        gpKeySpecsBySource = [NSMutableDictionary dictionary]; // Review-27
        gpKeyHoldersByIdentity = [NSMutableDictionary dictionary];
        gpSentKeySpecs = [NSMutableDictionary dictionary];
        gpSentKeys = [NSMutableSet set];
        gpKeyOrder = [NSMutableArray array];
        gpToolbarOwnersBySource = [NSMutableDictionary dictionary];
        gpPendingKeyReleasesBySource = [NSMutableDictionary dictionary];
        gpSuppressedModifierIdentities = [NSMutableSet set]; // Review-30
    }
}
// Review-27: aggregate spec = earliest current holder's.
// Caller holds the gate lock.
+ (void)gpRefreshKeySpecLocked:(NSNumber *)identity {
    NSString *first = gpKeyHoldersByIdentity[identity].firstObject;
    NSDictionary *spec = first != nil
        ? gpKeySpecsBySource[first][identity] : nil;
    if (spec != nil) {
        gpKeySpecs[identity] = spec;
    } else {
        [gpKeySpecs removeObjectForKey:identity];
    }
}
// Review-27: forget one source's hold of one key (holder
// order + its spec), refreshing the aggregate. Caller
// holds the gate lock.
+ (void)gpForgetKeyHolderLocked:(NSNumber *)identity source:(NSString *)source {
    [gpKeyHoldersByIdentity[identity] removeObject:source];
    if (gpKeyHoldersByIdentity[identity].count == 0) {
        [gpKeyHoldersByIdentity removeObjectForKey:identity];
    }
    [gpKeySpecsBySource[source] removeObjectForKey:identity];
    if (gpKeySpecsBySource[source].count == 0) {
        [gpKeySpecsBySource removeObjectForKey:source];
    }
    [self gpRefreshKeySpecLocked:identity];
}
// Review-24: drop one key source's held keys without
// sending (superseded toolbar toggles at claim time, when
// the gate is between sessions). A key another source also
// holds keeps its spec/order — only this source's hold goes.
// Caller holds the gate lock.
+ (void)gpDropKeySourceLocked:(NSString *)source {
    [gpPendingKeyReleasesBySource removeObjectForKey:source];
    NSSet<NSNumber *> *held = [gpKeysBySource[source] copy];
    [gpKeysBySource removeObjectForKey:source];
    for (NSNumber *identity in held) {
        [self gpForgetKeyHolderLocked:identity source:source]; // Review-27
        if ([self gpKeyCountLocked:identity] == 0) {
            [gpKeySpecs removeObjectForKey:identity];
            [gpSentKeys removeObject:identity];
            [gpSentKeySpecs removeObjectForKey:identity]; // Review-27
            [gpKeyOrder removeObject:identity];
        }
    }
}
// Review-25: momentary typed/paste/textfield pairs belong
// to the session that queued them and must never replay
// into a later one. Caller holds the gate lock.
+ (void)gpDropMomentaryKeySourcesLocked {
    [self gpDropKeySourceLocked:@"typed"];
    [self gpDropKeySourceLocked:@"typed-modifier"];
    for (NSString *source in [gpKeysBySource allKeys]) {
        if ([source hasPrefix:@"textfield:"]) {
            [self gpDropKeySourceLocked:source];
        }
    }
}
+ (void)gpClaimOwner:(id)owner {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        // Review-24: toolbar toggles are view-bound UI state
        // (the new view's buttons start off), unlike the
        // device-stable indirect/X1/physical sources that
        // deliberately survive a restart swap. A superseded
        // stream's held toolbar modifiers used to replay
        // into the new session as phantom keys no visible
        // toggle could release, until the old cleanup (or
        // the old view's dealloc / editing-end) dropped
        // them mid-click. Drop them here, between sessions,
        // before anything can replay.
        for (NSString *source in [gpToolbarOwnersBySource allKeys]) {
            if ([gpToolbarOwnersBySource[source] pointerValue]
                    != (__bridge void *)owner) {
                [gpToolbarOwnersBySource removeObjectForKey:source];
                [self gpDropKeySourceLocked:source];
            }
        }
        // Review-25: typed/paste keystrokes are momentary
        // pairs belonging to the superseded session, unlike
        // the device-stable held sources above. One in
        // flight across the swap (down sent, 50 ms sleep,
        // up pending) used to stay recorded as held and
        // replay into the new session at establishment.
        // Drop them between sessions; the in-flight up
        // then no-ops (Review-15 A5).
        [self gpDropMomentaryKeySourcesLocked];
        gpGateOwner = owner;
        gpGateEstablished = NO;
        gpInputSuspended = NO; // Review-30: a new stream starts unsuspended
        gpTeardownSuppressed = NO; // Review-31: new stream, not dying
        gpModalRefreshHandler = nil;
        gpModalRefreshOwner = nil;
        gpTypedModifierSuspensionDepth = 0;
        [gpSuppressedModifierIdentities removeAllObjects];
        gpGateGeneration += 1;
        gpSentMouseMask = 0; // Review-15 A2: new owner, new session
        [gpSentKeys removeAllObjects];
        [gpSentKeySpecs removeAllObjects]; // Review-27
    }
}
+ (BOOL)gpIsOwner:(id)owner {
    @synchronized ([GPInputGate class]) {
        return owner != nil && gpGateOwner == owner;
    }
}
+ (BOOL)gpIsEstablished {
    @synchronized ([GPInputGate class]) {
        return gpGateEstablished;
    }
}
+ (NSUInteger)gpGeneration {
    @synchronized ([GPInputGate class]) {
        return gpGateGeneration;
    }
}
+ (void)gpSetEstablished:(BOOL)established owner:(id)owner {
    @synchronized ([GPInputGate class]) {
        if (owner == nil || gpGateOwner != owner) {
            return;
        }
        if (gpGateEstablished != established) {
            gpGateEstablished = established;
            gpGateGeneration += 1;
            // Review-15 A2: a new established period is a new
            // host session — nothing counts as sent to it yet.
            // Ending one likewise retires the sent set, so a
            // release suppressed while disconnected cannot
            // suppress the next session's replay.
            [self gpEnsureStorage];
            if (!established) {
                gpInputSuspended = NO; // Review-30: never carry it across sessions
            }
            gpSentMouseMask = 0;
            [gpSentKeys removeAllObjects];
            [gpSentKeySpecs removeAllObjects]; // Review-27
            if (established) {
                // Review-25: a typed/paste pair that recorded
                // its down between the claim and establishment
                // (in flight across the swap) must not replay
                // below — momentary keystrokes never replay.
                // Transition only: a repeat established:YES in
                // the same period must not drop a live pair
                // whose down this host was already sent.
                [self gpDropMomentaryKeySourcesLocked];
            }
        }
        if (established) {
            [self gpReplayHeldInputLocked]; // idempotent (A2)
        }
    }
}
+ (BOOL)gpAnyMouseHeldLocked {
    for (NSNumber *mask in [gpMouseMasksBySource allValues]) {
        if ([mask unsignedIntegerValue] != 0) {
            return YES;
        }
    }
    return NO;
}
// Review-24: parked key-source releases (toolbar toggles
// reset while a click was held) flush once the last mouse
// button is up — mouse-up first, then the modifier.
// Caller holds the gate lock; the releases re-enter it
// (@synchronized is recursive) exactly as the sends above.
+ (void)gpFlushPendingKeyReleasesLocked {
    if ([self gpAnyMouseHeldLocked]
        || gpPendingKeyReleasesBySource.count == 0) {
        return;
    }
    // Review-25: release only the parked snapshot, in
    // global reverse press order. Releasing the whole
    // source also dropped a toggle pressed after parking
    // (its visible button still on); keys pressed after
    // parking are not in the snapshot and stay held.
    NSDictionary<NSString *, NSSet<NSNumber *> *> *parked =
        [gpPendingKeyReleasesBySource copy];
    [gpPendingKeyReleasesBySource removeAllObjects];
    NSMutableArray<NSArray *> *plan = [NSMutableArray array];
    for (NSNumber *identity in [gpKeyOrder reverseObjectEnumerator]) {
        for (NSString *source in parked) {
            if ([parked[source] containsObject:identity]) {
                [plan addObject:@[identity, source]];
            }
        }
    }
    for (NSArray *pair in plan) {
        [self gpKey:(short)[pair[0] intValue] down:NO modifier:0
            nonNormalized:NO source:pair[1]];
    }
}
+ (NSUInteger)gpMouseCountLocked:(int)button {
    NSUInteger count = 0;
    for (NSNumber *mask in [gpMouseMasksBySource allValues]) {
        if ([mask unsignedIntegerValue] & (1u << button)) {
            count += 1;
        }
    }
    return count;
}
+ (void)gpMouseButton:(int)button pressed:(BOOL)pressed source:(NSString *)source {
    if (source.length == 0 || button < BUTTON_LEFT || button > BUTTON_X2) {
        return;
    }
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        NSUInteger before = [self gpMouseCountLocked:button];
        NSUInteger mask = [gpMouseMasksBySource[source] unsignedIntegerValue];
        // Review-30: a press that BEGINS behind a modal panel
        // is panel interaction, not host input — ignore it
        // entirely so it cannot replay when the panel closes.
        // A repeat of a pre-suspension hold, and every
        // release, still process below.
        if (gpInputSuspended && pressed && !(mask & (1u << button))) {
            return;
        }
        if (pressed && !(mask & (1u << button))) {
            gpLiveInputGeneration += 1; // Review-30: focus may move
        }
        // Review-15 A5: a release from a source that never
        // pressed is a no-op — it must not disturb another
        // source's hold or the sent set.
        if (!pressed && !(mask & (1u << button))) {
            return;
        }
        mask = pressed ? (mask | (1u << button)) : (mask & ~(1u << button));
        if (mask == 0) {
            [gpMouseMasksBySource removeObjectForKey:source];
        } else {
            gpMouseMasksBySource[source] = @(mask);
        }
        NSUInteger after = [self gpMouseCountLocked:button];
        if (!gpGateEstablished || gpInputSuspended) { // Review-30
            if (after == 0) {
                gpSentMouseMask &= ~(1u << button); // Review-15 A2
            }
            // Review-24: a parked toolbar release still
            // flushes (as a silent clear) when the last
            // button lifts between sessions.
            [self gpFlushPendingKeyReleasesLocked];
            return; // replayed on establishment if still held
        }
        if (before == 0 && after > 0) {
            LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, button);
            gpSentMouseMask |= (1u << button); // Review-15 A2
        } else if (before > 0 && after == 0) {
            if (gpSentMouseMask & (1u << button)) {
                LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, button);
            }
            gpSentMouseMask &= ~(1u << button);
        }
        [self gpFlushPendingKeyReleasesLocked]; // Review-24
    }
}
+ (NSUInteger)gpMouseMaskForSource:(NSString *)source {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        return [gpMouseMasksBySource[source ?: @""] unsignedIntegerValue];
    }
}
+ (void)gpReleaseMouseSource:(NSString *)source {
    NSUInteger mask = [self gpMouseMaskForSource:source];
    // Review-22 A4: reverse of the replay press order.
    for (int button = BUTTON_X2; button >= BUTTON_LEFT; button--) {
        if (mask & (1u << button)) {
            [self gpMouseButton:button pressed:NO source:source];
        }
    }
}
+ (void)gpReleaseMouseSourcesWithPrefix:(NSString *)prefix {
    NSArray<NSString *> *sources;
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        sources = [[gpMouseMasksBySource allKeys]
            filteredArrayUsingPredicate:
                [NSPredicate predicateWithFormat:@"SELF BEGINSWITH %@", prefix ?: @""]];
    }
    for (NSString *source in sources) {
        [self gpReleaseMouseSource:source];
    }
}
+ (NSNumber *)gpKeyIdentity:(short)keycode {
    return @((int)(keycode & 0x7FFF));
}
+ (NSUInteger)gpKeyCountLocked:(NSNumber *)identity {
    NSUInteger count = 0;
    for (NSMutableSet<NSNumber *> *keys in [gpKeysBySource allValues]) {
        if ([keys containsObject:identity]) {
            count += 1;
        }
    }
    return count;
}
+ (void)gpSendKeyLocked:(NSDictionary *)spec down:(BOOL)down {
    // Review-31: 0x2000/0x4000 are internal identity bits
    // (keypad Enter vs main Enter, Globe vs Escape — see
    // KeyboardSupport); they distinguish gate records but
    // must never reach the host keycode.
    short keycode = (short)([spec[@"keycode"] intValue] & ~0x6000);
    char modifier = (char)[spec[@"modifier"] intValue];
    if ([spec[@"nonNormalized"] boolValue]) {
        LiSendKeyboardEvent2(keycode, down ? KEY_ACTION_DOWN : KEY_ACTION_UP,
                             modifier, SS_KBE_FLAG_NON_NORMALIZED);
    } else {
        LiSendKeyboardEvent(keycode, down ? KEY_ACTION_DOWN : KEY_ACTION_UP, modifier);
    }
}
+ (BOOL)gpKeyHeldForSource:(NSString *)source keycode:(short)keycode {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        return [gpKeysBySource[source]
            containsObject:[self gpKeyIdentity:keycode]];
    }
}
+ (void)gpRepeatKey:(short)keycode source:(NSString *)source {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        NSNumber *identity = [self gpKeyIdentity:keycode];
        if (gpInputSuspended || !gpGateEstablished
            || ![gpKeysBySource[source] containsObject:identity]) {
            return;
        }
        NSDictionary *spec = gpKeySpecsBySource[source][identity];
        if (spec != nil) {
            [self gpSendKeyLocked:spec down:YES];
        }
    }
}
+ (void)gpKey:(short)keycode down:(BOOL)down modifier:(char)modifier
    nonNormalized:(BOOL)nonNormalized source:(NSString *)source {
    if (source.length == 0 || (keycode & 0x7FFF) == 0) {
        return;
    }
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        NSNumber *identity = [self gpKeyIdentity:keycode];
        NSUInteger before = [self gpKeyCountLocked:identity];
        // Review-30: as mouse above — a key press beginning
        // behind a modal panel is ignored, not recorded.
        // Momentary typed pairs are likewise dropped while
        // suspended (they must not replay on resume).
        if (gpInputSuspended && down
            && ![gpKeysBySource[source] containsObject:identity]) {
            return;
        }
        if (down && [source isEqualToString:@"physical"]
            && ![gpKeysBySource[source] containsObject:identity]) {
            gpLiveInputGeneration += 1; // Review-30
        }
        NSMutableSet<NSNumber *> *keys = gpKeysBySource[source];
        if (keys == nil) {
            keys = [NSMutableSet set];
            gpKeysBySource[source] = keys;
        }
        if (down) {
            // Review-24: pressing again (keyboard reopened,
            // toggle re-engaged) cancels a parked release, or
            // the mouse going idle would drop a key the
            // visible toggle shows held.
            // Review-25: per key — pressing a DIFFERENT
            // toggle while parked used to cancel the whole
            // source's park, leaving the parked modifier
            // held forever with its toggle reset.
            NSMutableSet<NSNumber *> *parked =
                gpPendingKeyReleasesBySource[source];
            [parked removeObject:identity];
            if (parked.count == 0) {
                [gpPendingKeyReleasesBySource removeObjectForKey:source];
            }
            if (before == 0) {
                [gpKeyOrder addObject:identity]; // Review-22 A4
            }
            // Review-27: record THIS source's spec (a repeat
            // down updates it — modifiers can change while
            // held) and its place in holder order.
            if (gpKeySpecsBySource[source] == nil) {
                gpKeySpecsBySource[source] = [NSMutableDictionary dictionary];
            }
            gpKeySpecsBySource[source][identity] =
                @{@"keycode": @(keycode),
                  @"modifier": @((int)modifier),
                  @"nonNormalized": @(nonNormalized)};
            if (gpKeyHoldersByIdentity[identity] == nil) {
                gpKeyHoldersByIdentity[identity] = [NSMutableArray array];
            }
            if (![gpKeyHoldersByIdentity[identity] containsObject:source]) {
                [gpKeyHoldersByIdentity[identity] addObject:source];
            }
            [self gpRefreshKeySpecLocked:identity];
            [keys addObject:identity];
        } else {
            // Review-15 A5: release without a press from this
            // source is a no-op (typed momentary pairs whose
            // press was gated out used to release a key another
            // source was holding, via the spec fallback below).
            if (![keys containsObject:identity]) {
                if (keys.count == 0) {
                    [gpKeysBySource removeObjectForKey:source];
                }
                return;
            }
            [keys removeObject:identity];
            if (keys.count == 0) {
                [gpKeysBySource removeObjectForKey:source];
            }
            // Review-27: aggregate spec follows the holders
            // that remain, not this departing one.
            [self gpForgetKeyHolderLocked:identity source:source];
            // Review-25: a manual release retires this key's
            // parked snapshot entry too.
            NSMutableSet<NSNumber *> *parked =
                gpPendingKeyReleasesBySource[source];
            [parked removeObject:identity];
            if (parked.count == 0) {
                [gpPendingKeyReleasesBySource removeObjectForKey:source];
            }
        }
        NSUInteger after = [self gpKeyCountLocked:identity];
        // Review-30: a non-typed modifier pressed during
        // typed-text suspension is recorded (above) but not
        // sent; End re-presses it if still held. Its release
        // likewise sends nothing (it was never sent down).
        BOOL gpModifierSuppressed = gpTypedModifierSuspensionDepth > 0
            && gpIsModifierIdentity(identity) && !gpIsTypedSource(source);
        if (gpModifierSuppressed && down) {
            [gpSuppressedModifierIdentities addObject:identity];
        }
        if (!gpGateEstablished || gpInputSuspended || gpModifierSuppressed) {
            if (after == 0) {
                [gpKeySpecs removeObjectForKey:identity];
                [gpSentKeys removeObject:identity]; // Review-15 A2
                [gpSentKeySpecs removeObjectForKey:identity]; // Review-27
                [gpKeyOrder removeObject:identity]; // Review-22 A4
            }
            return;
        }
        if (before == 0 && after > 0) {
            [self gpSendKeyLocked:gpKeySpecs[identity] down:YES];
            [gpSentKeys addObject:identity]; // Review-15 A2
            // Review-27: remember what the host was sent; the
            // aggregate may move to another holder's spec
            // before the UP, which must pair with this DOWN.
            if (gpKeySpecs[identity] != nil) {
                gpSentKeySpecs[identity] = gpKeySpecs[identity];
            }
        } else if (before > 0 && after == 0) {
            // Only release what this host session was sent.
            NSDictionary *sentSpec = gpSentKeySpecs[identity]
                ?: gpKeySpecs[identity]; // Review-27
            if ([gpSentKeys containsObject:identity]
                && sentSpec != nil) {
                [self gpSendKeyLocked:sentSpec down:NO];
            }
            [gpSentKeys removeObject:identity];
            [gpSentKeySpecs removeObjectForKey:identity]; // Review-27
            [gpKeySpecs removeObjectForKey:identity];
            [gpKeyOrder removeObject:identity]; // Review-22 A4
        }
    }
}
+ (BOOL)gpKey:(short)keycode down:(BOOL)down modifier:(char)modifier
    nonNormalized:(BOOL)nonNormalized source:(NSString *)source
    onlyIfGeneration:(NSUInteger)generation {
    // Review-25: see the header. The check and the send are
    // one locked step, so a claim/close cannot slip between
    // them; releases always go through (cleanup).
    @synchronized ([GPInputGate class]) {
        if (down && generation != gpGateGeneration) {
            return NO;
        }
        [self gpKey:keycode down:down modifier:modifier
            nonNormalized:nonNormalized source:source];
        return YES;
    }
}
+ (BOOL)gpSendUtf8Text:(NSData *)utf8 onlyIfGeneration:(NSUInteger)generation {
    @synchronized ([GPInputGate class]) {
        if (!gpGateEstablished || gpInputSuspended // Review-30
            || generation != gpGateGeneration
            || utf8.length == 0) {
            return NO;
        }
        LiSendUtf8TextEvent([utf8 bytes], (int)utf8.length);
        return YES;
    }
}
+ (void)gpReleaseKeySource:(NSString *)source {
    NSArray<NSNumber *> *keys;
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        [gpPendingKeyReleasesBySource removeObjectForKey:source ?: @""];
        // Review-22 A4: unwind in reverse press order (main
        // key up before its modifiers), not set order.
        NSSet<NSNumber *> *held = gpKeysBySource[source ?: @""];
        NSMutableArray<NSNumber *> *ordered = [NSMutableArray array];
        for (NSNumber *identity in [gpKeyOrder reverseObjectEnumerator]) {
            if ([held containsObject:identity]) {
                [ordered addObject:identity];
            }
        }
        keys = ordered;
    }
    for (NSNumber *identity in keys) {
        [self gpKey:(short)[identity intValue] down:NO modifier:0
            nonNormalized:NO source:source];
    }
}
+ (void)gpReleaseKeySources:(NSArray<NSString *> *)sources {
    // Review-24: one unwind across sources in global
    // reverse press order. Releasing source-by-source
    // (physical, then toolbar) dropped a modifier pressed
    // first before a key pressed second whenever the two
    // came from different sources.
    NSArray<NSArray *> *plan; // @[identity, source] pairs
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        NSSet<NSString *> *wanted = [NSSet setWithArray:sources ?: @[]];
        for (NSString *source in wanted) {
            [gpPendingKeyReleasesBySource removeObjectForKey:source];
        }
        NSMutableArray<NSArray *> *pairs = [NSMutableArray array];
        for (NSNumber *identity in [gpKeyOrder reverseObjectEnumerator]) {
            for (NSString *source in wanted) {
                if ([gpKeysBySource[source] containsObject:identity]) {
                    [pairs addObject:@[identity, source]];
                }
            }
        }
        plan = pairs;
    }
    for (NSArray *pair in plan) {
        [self gpKey:(short)[pair[0] intValue] down:NO modifier:0
            nonNormalized:NO source:pair[1]];
    }
}
+ (void)gpReleaseKeySourceWhenMouseIdle:(NSString *)source {
    if (source.length == 0) {
        return;
    }
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        if (![self gpAnyMouseHeldLocked]) {
            [self gpReleaseKeySource:source];
            return;
        }
        // Review-24: park it — gpMouseButton: flushes when
        // the last button lifts. The keys stay held (and
        // replayable) until then, exactly like a toggle
        // the user has not switched off yet.
        // Review-25: snapshot the keys held NOW (union with
        // any earlier park of this source still pending).
        NSSet<NSNumber *> *held = gpKeysBySource[source];
        if (held.count > 0) {
            NSMutableSet<NSNumber *> *parked =
                gpPendingKeyReleasesBySource[source];
            if (parked == nil) {
                parked = [NSMutableSet set];
                gpPendingKeyReleasesBySource[source] = parked;
            }
            [parked unionSet:held];
        }
    }
}
+ (void)gpClearPendingKeyReleasesForOwner:(id)owner {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        if (owner != nil && gpGateOwner == owner) {
            [gpPendingKeyReleasesBySource removeAllObjects];
        }
    }
}
+ (void)gpRegisterToolbarKeySource:(NSString *)source owner:(id)owner {
    if (source.length == 0 || owner == nil) {
        return;
    }
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        // Review-24: a superseded stream registering late
        // (its setup racing the new claim) must not
        // resurrect a toolbar source the claim just
        // dropped — its toggles are owner-guarded off.
        if (gpGateOwner != owner) {
            return;
        }
        gpToolbarOwnersBySource[source] =
            [NSValue valueWithPointer:(__bridge void *)owner];
    }
}
+ (NSArray<NSString *> *)gpToolbarKeySourcesForOwner:(id)owner {
    if (owner == nil) {
        return @[];
    }
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        NSMutableArray<NSString *> *owned = [NSMutableArray array];
        for (NSString *source in [gpToolbarOwnersBySource allKeys]) {
            if ([gpToolbarOwnersBySource[source] pointerValue]
                    == (__bridge void *)owner) {
                [owned addObject:source];
                [gpToolbarOwnersBySource removeObjectForKey:source];
            }
        }
        return owned;
    }
}
+ (void)gpReleaseToolbarKeysForOwner:(id)owner {
    [self gpReleaseKeySources:[self gpToolbarKeySourcesForOwner:owner]];
}
+ (void)gpNoteRelativeCursorMove {
    @synchronized ([GPInputGate class]) {
        gpRelativeCursorMoveGeneration += 1;
    }
}
+ (NSUInteger)gpRelativeCursorMoveGeneration {
    @synchronized ([GPInputGate class]) {
        return gpRelativeCursorMoveGeneration;
    }
}
+ (void)gpReplayHeldInputLocked {
    if (!gpGateEstablished || gpInputSuspended // Review-30
        || gpTeardownSuppressed) { // Review-31: dying stream
        return;
    }
    // Review-15 A2: idempotent — only held input this host
    // session has not already been sent goes out, however many
    // times replay is called.
    // Review-22 A4: keys before mouse buttons, in press
    // order — a held Ctrl+click replayed mouse-first landed
    // as a plain click before Ctrl arrived. Release unwinds
    // in reverse (mouse first, then keys reverse-press-order;
    // see gpReleaseMouseSource:/gpReleaseKeySource: and
    // cleanup's ordering).
    for (NSNumber *identity in [gpKeyOrder copy]) {
        // Review-31: a resume/establishment replay while a
        // typed/paste block still holds modifier suspension
        // must not re-press the suppressed modifiers — the
        // block's remaining characters would become
        // shortcuts. End-of-suspension re-presses them.
        if (gpTypedModifierSuspensionDepth > 0
            && [gpSuppressedModifierIdentities containsObject:identity]) {
            continue;
        }
        if ([self gpKeyCountLocked:identity] > 0
            && gpKeySpecs[identity] != nil
            && ![gpSentKeys containsObject:identity]) {
            [self gpSendKeyLocked:gpKeySpecs[identity] down:YES];
            [gpSentKeys addObject:identity];
            gpSentKeySpecs[identity] = gpKeySpecs[identity]; // Review-27
        }
    }
    for (int button = BUTTON_LEFT; button <= BUTTON_X2; button++) {
        if ([self gpMouseCountLocked:button] > 0
            && !(gpSentMouseMask & (1u << button))) {
            LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, button);
            gpSentMouseMask |= (1u << button);
        }
    }
}
+ (void)gpReplayHeldInput {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        [self gpReplayHeldInputLocked];
    }
}
// Review-30: see the header. Suspend sends the releases for
// everything this host session was sent (keys in reverse
// press order, then mouse — the usual unwind is mouse
// first; here both go before the panel is usable, and a
// modifier must not outlive the click it modified, so
// mouse first), clears the sent sets, and keeps the held
// records. Resume replays the still-held aggregate.
+ (void)gpSetInputSuspended:(BOOL)suspended owner:(id)owner {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        if (owner == nil || gpGateOwner != owner
            || gpInputSuspended == suspended) {
            return;
        }
        gpInputSuspended = suspended;
        if (suspended) {
            // Releases first: dropping momentary sources
            // first would erase the sent record of an
            // in-flight typed down and strand it on the host.
            if (gpGateEstablished) {
                for (int button = BUTTON_X2; button >= BUTTON_LEFT; button--) {
                    if (gpSentMouseMask & (1u << button)) {
                        LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, button);
                    }
                }
                for (NSNumber *identity in [gpKeyOrder reverseObjectEnumerator]) {
                    if ([gpSentKeys containsObject:identity]
                        && gpSentKeySpecs[identity] != nil) {
                        [self gpSendKeyLocked:gpSentKeySpecs[identity] down:NO];
                    }
                }
            }
            gpSentMouseMask = 0;
            [gpSentKeys removeAllObjects];
            [gpSentKeySpecs removeAllObjects];
            [self gpDropMomentaryKeySourcesLocked];
        } else {
            [self gpReplayHeldInputLocked];
        }
    }
}
+ (BOOL)gpIsInputSuspended {
    @synchronized ([GPInputGate class]) {
        return gpInputSuspended;
    }
}
+ (BOOL)gpAnyMouseButtonHeld {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        return [self gpAnyMouseHeldLocked];
    }
}
+ (void)gpBeginTypedTextModifierSuspension {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        gpTypedModifierSuspensionDepth += 1;
        if (gpTypedModifierSuspensionDepth > 1) {
            return;
        }
        // Release every held non-typed modifier to the host.
        // Records stay; gpKey: keeps new modifier presses
        // unsent while the depth is nonzero.
        for (NSNumber *identity in [gpKeyOrder copy]) {
            if (!gpIsModifierIdentity(identity)
                || [self gpKeyCountLocked:identity] == 0) {
                continue;
            }
            BOOL heldByNonTyped = NO;
            for (NSString *source in gpKeysBySource) {
                if (!gpIsTypedSource(source)
                    && [gpKeysBySource[source] containsObject:identity]) {
                    heldByNonTyped = YES;
                    break;
                }
            }
            if (!heldByNonTyped) {
                continue;
            }
            [gpSuppressedModifierIdentities addObject:identity];
            if (gpGateEstablished && !gpInputSuspended
                && [gpSentKeys containsObject:identity]
                && gpSentKeySpecs[identity] != nil) {
                [self gpSendKeyLocked:gpSentKeySpecs[identity] down:NO];
            }
            [gpSentKeys removeObject:identity];
            [gpSentKeySpecs removeObjectForKey:identity];
        }
    }
}
+ (void)gpEndTypedTextModifierSuspension {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        if (gpTypedModifierSuspensionDepth > 0) {
            gpTypedModifierSuspensionDepth -= 1;
        }
        if (gpTypedModifierSuspensionDepth > 0) {
            return;
        }
        NSSet<NSNumber *> *suppressed =
            [gpSuppressedModifierIdentities copy];
        [gpSuppressedModifierIdentities removeAllObjects];
        if (!gpGateEstablished || gpInputSuspended
            || gpTeardownSuppressed) { // Review-31
            return; // resume/establishment replay sends them
        }
        for (NSNumber *identity in gpKeyOrder) {
            if ([suppressed containsObject:identity]
                && [self gpKeyCountLocked:identity] > 0
                && gpKeySpecs[identity] != nil
                && ![gpSentKeys containsObject:identity]) {
                [self gpSendKeyLocked:gpKeySpecs[identity] down:YES];
                [gpSentKeys addObject:identity];
                gpSentKeySpecs[identity] = gpKeySpecs[identity];
            }
        }
    }
}
+ (NSUInteger)gpLiveInputGeneration {
    @synchronized ([GPInputGate class]) {
        return gpLiveInputGeneration;
    }
}
+ (char)gpHeldModifierMask {
    @synchronized ([GPInputGate class]) {
        [self gpEnsureStorage];
        char mask = 0;
        for (NSString *source in gpKeysBySource) {
            // Review-31: tap/drag modifier SNAPSHOTS are not
            // held modifiers — counting them let the next
            // tap inherit a modifier the user had already
            // released while the first click slept.
            if (gpIsTypedSource(source)
                || [source hasPrefix:@"relative-modifier:"]
                || [source hasPrefix:@"relative-drag-modifier:"]) {
                continue;
            }
            for (NSNumber *identity in gpKeysBySource[source]) {
                switch ([identity intValue]) {
                    case 0x10: case 0xA0: case 0xA1: mask |= MODIFIER_SHIFT; break;
                    case 0x11: case 0xA2: case 0xA3: mask |= MODIFIER_CTRL; break;
                    case 0x12: case 0xA4: case 0xA5: mask |= MODIFIER_ALT; break;
                    case 0x5B: case 0x5C: mask |= MODIFIER_META; break;
                    default: break;
                }
            }
        }
        return mask;
    }
}
+ (void)gpNoteLiveInput {
    @synchronized ([GPInputGate class]) {
        gpLiveInputGeneration += 1; // Review-31: cancels paste
    }
}
+ (void)gpSetTeardownSuppressed:(BOOL)suppressed owner:(id)owner {
    @synchronized ([GPInputGate class]) {
        if (owner == nil || gpGateOwner != owner) {
            return;
        }
        if (suppressed && !gpTeardownSuppressed) {
            gpLiveInputGeneration += 1; // abort in-flight paste
        }
        gpTeardownSuppressed = suppressed;
    }
}
+ (BOOL)gpIsTeardownSuppressed {
    @synchronized ([GPInputGate class]) {
        return gpTeardownSuppressed;
    }
}
+ (void)gpSetModalRefreshHandler:(void (^)(void))handler owner:(id)owner {
    @synchronized ([GPInputGate class]) {
        if (handler != nil) {
            if (owner == nil || gpGateOwner != owner) {
                return;
            }
        } else if (owner == nil || gpModalRefreshOwner != owner) {
            // Review-32: clearing is owner-checked too. A
            // superseded stream's teardown used to nil the
            // successor's modal-lag probe, so pad/mouse
            // input after the swap was classified against
            // whatever suspension state the timer last saw.
            return;
        }
        gpModalRefreshHandler = [handler copy];
        gpModalRefreshOwner = handler != nil ? owner : nil;
    }
}
+ (void)gpRefreshModalSuspension {
    void (^handler)(void);
    id owner;
    @synchronized ([GPInputGate class]) {
        handler = gpModalRefreshHandler;
        owner = gpModalRefreshOwner;
    }
    // Handler re-enters the gate (owner/suspend checks);
    // never call it under the lock.
    if (handler != nil && [self gpIsOwner:owner]) {
        handler();
    }
}
@end

@implementation ControllerSupport {
    id _controllerConnectObserver;
    id _controllerDisconnectObserver;
    id _mouseConnectObserver;
    id _mouseDisconnectObserver;
    id _keyboardConnectObserver;
    id _keyboardDisconnectObserver;
    
    NSLock *_controllerStreamLock;
    NSMutableDictionary *_controllers;
    // Review-7: pads/mice this instance registered handlers on,
    // so cleanup unregisters only its own (see cleanup). Pads
    // are tracked separately from _controllers because init
    // registers callbacks even when no player slot was free.
    NSMutableSet *_registeredGamepads;
    NSMutableSet *_registeredMice;
    // Review-3 A1: the delegate (stream VC) retains this object.
    __weak id<ControllerSupportDelegate> _delegate;
    
    // Review-30: per-mouse move/scroll accumulators, keyed
    // by the GCMouse pointer: @[dx, dy, scrollX, scrollY].
    // The shared ivars leaked one mouse's residual into
    // another's first event and survived disconnect.
    NSMutableDictionary<NSValue *, NSMutableArray<NSNumber *> *>
        *_gpMouseAccumulators;
    // Review-30: quit-combo hold state (emulated/split
    // variants) + disarm-until-break latch (modal/establish).
    NSUInteger _gpQuitHoldGeneration;
    Controller *_gpQuitHoldController;
    // Review-32: disarm latch per player slot, anchored
    // also to the source identities (GCController / OSC)
    // that held the combo. Slot -> @{lastCore, sources}.
    // The latch survives variant changes (classic <->
    // emulated/split), an extra button joining/leaving,
    // merge changes and disconnect/promotion/reconnect:
    // only an observed loss of a core combo bit outside
    // disconnect handling (a real combo break) clears it.
    NSMutableDictionary<NSNumber *, NSMutableDictionary *>
        *_gpQuitDisarmBySlot;
    BOOL _gpQuitDisconnectInProgress;
    // Review-31: controllers with a synthetic legacy
    // Start currently pressed, so suspension/cleanup can
    // clear exactly that press.
    NSMutableSet<Controller *> *_gpSyntheticStartControllers;
    
    // Review-3 A1: StreamView retains the OSC.
    __weak OnScreenControls *_osc;
    Controller *_oscController;
    
#define EMULATING_SELECT     0x1
#define EMULATING_SPECIAL    0x2
    
    bool _oscEnabled;
    NSInteger _gpOscLayout; // Audit IN-15 (0 PS, 1 Xbox)
    NSInteger _gpOscLevel; // resolved OnScreenControlsLevel
    // Review-4 A-M1: auto re-evaluation is live only while the
    // stored level is Auto (initAutoOnScreenControlMode: sets it,
    // a manual level clears it via gpSetOscAutoMode:).
    bool _gpOscAutoMode;
    // Review-4 A-M2: set by connectionEstablished; gates the
    // OSC-arrival suppression so pre-connection input still
    // fails arrival (and sends nothing) as before.
    bool _gpConnectionEstablished;
    char _controllerNumbers;
    bool _multiController;
    bool _swapABXYButtons;
    // Review-14 A-F4 / Review-15 A4: paused-press generation
    // is PER PAD (keyed by the GCController) plus a global
    // epoch cleanup bumps to retire every pad at once. One
    // shared counter meant pad B's pause (or disconnect)
    // cancelled pad A's in-flight synthetic press/release.
    NSMutableDictionary<NSValue *, NSNumber *> *_gpPausedGenerations;
    NSUInteger _gpPausedEpoch;
    // Review-15 A6: keyboards seen connect during the stream,
    // so a disconnect only releases
    // held physical keys when it was the LAST keyboard —
    // UIPress carries no device identity, so releasing on any
    // disconnect dropped keys still held on another keyboard.
    NSMutableSet *_gpConnectedKeyboards;
    // Safe-B: phone rumble for on-screen play (opt-in via
    // the vibration slider; see gpUpdatePhoneRumble).
    // id-typed: CHHapticEngine is iOS 13+ and this file
    // also builds for tvOS, where phone rumble is off.
    id _gpPhoneHapticEngine;
    id _gpPhoneHapticPlayer;
    BOOL _gpPhoneRumblePlaying;
    unsigned short _gpPhoneRumbleLow;
    unsigned short _gpPhoneRumbleHigh;
    unsigned short _gpPhoneRumbleLeftTrigger;
    unsigned short _gpPhoneRumbleRightTrigger;
    // Audit R-12: last RAW pad rumble per controller
    // number (@[low, high, leftTrigger, rightTrigger]),
    // so a vibration-slider change can re-apply the
    // steady rumble at the new scale immediately instead
    // of waiting for the host's next rumble packet.
    NSMutableDictionary<NSNumber*, NSMutableArray<NSNumber*>*>*
        _gpLastPadRumble;
}

// UPDATE_BUTTON_FLAG(controller, flag, pressed)
#define UPDATE_BUTTON_FLAG(controller, x, y) \
((y) ? [self setButtonFlag:controller flags:x] : [self clearButtonFlag:controller flags:x])

#define MAX_MAGNITUDE(x, y) (abs(x) > abs(y) ? (x) : (y))

// Safe-B: vibration intensity (Settings / stream menu
// slider, "GPVibrationIntensity", percent 0-100). Unset
// is the shipped behaviour exactly: pad rumble at full
// strength and no phone vibration. Moving the slider
// scales pad rumble and opts the phone into rumble for
// on-screen play at the same strength; 0% is off.
- (float) gpVibrationScale {
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:@"GPVibrationIntensity"] == nil) {
        return 1.0f;
    }
    double percent = [defaults doubleForKey:@"GPVibrationIntensity"];
    if (!isfinite(percent)) {
        return 1.0f;
    }
    return (float)(MIN(MAX(percent, 0.0), 100.0) / 100.0);
}

- (BOOL) gpPhoneRumbleOptedIn {
    return [[NSUserDefaults standardUserDefaults]
        objectForKey:@"GPVibrationIntensity"] != nil;
}

- (unsigned short) gpScaledRumbleAmplitude:(unsigned short)amplitude {
    float scale = [self gpVibrationScale];
    if (scale >= 1.0f) {
        return amplitude; // shipped strength, untouched
    }
    if (scale <= 0.0f || amplitude == 0) {
        return 0;
    }
    long scaled = lround((double)amplitude * (double)scale);
    return (unsigned short)MIN(MAX(scaled, 0L), 65535L);
}

// Safe-B: phone rumble for the on-screen controller.
// The host's player-0 rumble (main + trigger motors)
// drives one continuous CoreHaptics event at the
// strongest motor's scaled intensity. Main thread only
// (rumble: hops here; the panel and cleanup are main).
- (void) gpStopPhoneRumblePlayer {
    if (_gpPhoneHapticPlayer != nil && _gpPhoneRumblePlaying) {
#if !TARGET_OS_TV
        if (@available(iOS 13.0, *)) {
            [(id<CHHapticPatternPlayer>)_gpPhoneHapticPlayer
                stopAtTime:0 error:nil];
        }
#endif
    }
    _gpPhoneRumblePlaying = NO;
}

- (void) gpStopPhoneRumble {
    _gpPhoneRumbleLow = 0;
    _gpPhoneRumbleHigh = 0;
    _gpPhoneRumbleLeftTrigger = 0;
    _gpPhoneRumbleRightTrigger = 0;
    [self gpStopPhoneRumblePlayer];
#if !TARGET_OS_TV
    if (@available(iOS 13.0, *)) {
        [(CHHapticEngine*)_gpPhoneHapticEngine
            stopWithCompletionHandler:nil];
    }
#endif
    _gpPhoneHapticPlayer = nil;
    _gpPhoneHapticEngine = nil;
}

- (void) gpUpdatePhoneRumble {
#if TARGET_OS_TV
    return;
#else
    unsigned short raw = MAX(MAX(_gpPhoneRumbleLow, _gpPhoneRumbleHigh),
                             MAX(_gpPhoneRumbleLeftTrigger,
                                 _gpPhoneRumbleRightTrigger));
    float intensity = [self gpPhoneRumbleOptedIn]
        ? (raw / 65535.0f) * [self gpVibrationScale] : 0.0f;
    if (intensity <= 0.0f) {
        [self gpStopPhoneRumblePlayer];
        return;
    }
    if (@available(iOS 13.0, *)) {
        if (![CHHapticEngine capabilitiesForHardware].supportsHaptics) {
            return;
        }
        NSError* error = nil;
        if (_gpPhoneHapticEngine == nil) {
            CHHapticEngine* engine =
                [[CHHapticEngine alloc] initAndReturnError:&error];
            if (engine == nil) {
                return;
            }
            __weak ControllerSupport* weakSelf = self;
            __weak CHHapticEngine* weakEngine = engine;
            // Handlers are not documented as main-queue;
            // all phone-rumble state is main-thread state.
            // Identity-guarded: a late handler for a
            // retired engine must not nil its successor.
            engine.stoppedHandler =
                ^(CHHapticEngineStoppedReason stoppedReason) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    ControllerSupport* strongSelf = weakSelf;
                    if (strongSelf != nil
                        && strongSelf->_gpPhoneHapticEngine == weakEngine) {
                        strongSelf->_gpPhoneHapticPlayer = nil;
                        strongSelf->_gpPhoneHapticEngine = nil;
                        strongSelf->_gpPhoneRumblePlaying = NO;
                    }
                });
            };
            engine.resetHandler = ^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    ControllerSupport* strongSelf = weakSelf;
                    if (strongSelf != nil
                        && strongSelf->_gpPhoneHapticEngine == weakEngine) {
                        strongSelf->_gpPhoneHapticPlayer = nil;
                        strongSelf->_gpPhoneHapticEngine = nil;
                        strongSelf->_gpPhoneRumblePlaying = NO;
                        // Recreate for the rumble still held.
                        [strongSelf gpUpdatePhoneRumble];
                    }
                });
            };
            if (![engine startAndReturnError:&error]) {
                return;
            }
            _gpPhoneHapticEngine = engine;
        }
        if (_gpPhoneHapticPlayer == nil) {
            // Intensity 1.0 here; the dynamic parameter
            // below carries the real (scaled) value, as
            // HapticContext does for pad motors.
            CHHapticEventParameter* intensityParameter =
                [[CHHapticEventParameter alloc]
                    initWithParameterID:CHHapticEventParameterIDHapticIntensity
                                  value:1.0f];
            CHHapticEvent* event = [[CHHapticEvent alloc]
                initWithEventType:CHHapticEventTypeHapticContinuous
                       parameters:@[intensityParameter]
                     relativeTime:0
                         duration:3600];
            CHHapticPattern* pattern = [[CHHapticPattern alloc]
                initWithEvents:@[event] parameters:@[] error:&error];
            if (pattern == nil) {
                return;
            }
            _gpPhoneHapticPlayer = [(CHHapticEngine*)_gpPhoneHapticEngine
                createPlayerWithPattern:pattern error:&error];
            if (_gpPhoneHapticPlayer == nil) {
                return;
            }
        }
        CHHapticDynamicParameter* intensityParameter =
            [[CHHapticDynamicParameter alloc]
                initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                              value:intensity
                       relativeTime:0];
        [(id<CHHapticPatternPlayer>)_gpPhoneHapticPlayer
            sendParameters:@[intensityParameter]
                    atTime:CHHapticTimeImmediate
                     error:&error];
        if (error != nil) {
            [(id<CHHapticPatternPlayer>)_gpPhoneHapticPlayer
                cancelAndReturnError:nil];
            _gpPhoneHapticPlayer = nil;
            _gpPhoneRumblePlaying = NO;
            return;
        }
        if (!_gpPhoneRumblePlaying) {
            [(id<CHHapticPatternPlayer>)_gpPhoneHapticPlayer
                startAtTime:0 error:&error];
            if (error != nil) {
                _gpPhoneHapticPlayer = nil;
                return;
            }
            _gpPhoneRumblePlaying = YES;
        }
    }
#endif
}

-(void) gpRefreshVibrationIntensity {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self gpRefreshVibrationIntensity];
        });
        return;
    }
    [self gpUpdatePhoneRumble];
    // Audit R-12: re-apply each pad's steady rumble at
    // the new scale now; hosts often send rumble only on
    // change, so a held vibration otherwise kept the old
    // strength until the next packet.
    for (NSNumber* number in _gpLastPadRumble) {
        Controller* controller = _controllers[number];
        if (controller == nil) continue;
        NSArray<NSNumber*>* raw = _gpLastPadRumble[number];
        [controller.lowFreqMotor setMotorAmplitude:
            [self gpScaledRumbleAmplitude:raw[0].unsignedShortValue]];
        [controller.highFreqMotor setMotorAmplitude:
            [self gpScaledRumbleAmplitude:raw[1].unsignedShortValue]];
        [controller.leftTriggerMotor setMotorAmplitude:
            [self gpScaledRumbleAmplitude:raw[2].unsignedShortValue]];
        [controller.rightTriggerMotor setMotorAmplitude:
            [self gpScaledRumbleAmplitude:raw[3].unsignedShortValue]];
    }
}

// Audit R-12: remember raw amplitudes for refresh.
- (void) gpRecordPadRumble:(unsigned short)controllerNumber
                       low:(unsigned short)low
                      high:(unsigned short)high
               leftTrigger:(unsigned short)leftTrigger
              rightTrigger:(unsigned short)rightTrigger
                mainMotors:(BOOL)mainMotors {
    if (_gpLastPadRumble == nil) {
        _gpLastPadRumble = [NSMutableDictionary dictionary];
    }
    NSNumber* key = @(controllerNumber);
    NSMutableArray<NSNumber*>* raw = _gpLastPadRumble[key];
    if (raw == nil) {
        raw = [@[@0, @0, @0, @0] mutableCopy];
        _gpLastPadRumble[key] = raw;
    }
    if (mainMotors) {
        raw[0] = @(low);
        raw[1] = @(high);
    } else {
        raw[2] = @(leftTrigger);
        raw[3] = @(rightTrigger);
    }
}

-(void) rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor
{
    // Review-9 A-L8: host rumble/motion/LED callbacks arrive off
    // the main thread; _controllers and the haptic contexts are
    // main-thread state (connect/disconnect/cleanup), so hop.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
        });
        return;
    }
    // Review-27: owner only, as setMotionEventState: (Review-26)
    // — a superseded stream's host callback must not drive
    // rumble on a pad the new stream now owns.
    if (![GPInputGate gpIsOwner:self]) {
        return;
    }
    Controller* controller = [_controllers objectForKey:[NSNumber numberWithInteger:controllerNumber]];
    if (controller == nil && controllerNumber == 0 && _oscEnabled) {
        // Safe-B: rumble emulation for OSC — the phone
        // itself, scaled by the vibration slider and
        // only once the user has moved it (opt-in; the
        // shipped default is no phone vibration).
        _gpPhoneRumbleLow = lowFreqMotor;
        _gpPhoneRumbleHigh = highFreqMotor;
        [self gpUpdatePhoneRumble];
    }
    if (controller == nil) {
        // No connected controller for this player
        return;
    }
    if (controllerNumber == 0) {
        // A pad owns player 0 now; the phone stands down.
        [self gpStopPhoneRumble];
    }
    [self gpRecordPadRumble:controllerNumber
                        low:lowFreqMotor high:highFreqMotor
                leftTrigger:0 rightTrigger:0 mainMotors:YES];
    [controller.lowFreqMotor setMotorAmplitude:
        [self gpScaledRumbleAmplitude:lowFreqMotor]];
    [controller.highFreqMotor setMotorAmplitude:
        [self gpScaledRumbleAmplitude:highFreqMotor]];
}

-(void) rumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTrigger rightTrigger:(uint16_t)rightTrigger
{
    if (![NSThread isMainThread]) { // Review-9 A-L8: see rumble:
        dispatch_async(dispatch_get_main_queue(), ^{
            [self rumbleTriggers:controllerNumber leftTrigger:leftTrigger rightTrigger:rightTrigger];
        });
        return;
    }
    if (![GPInputGate gpIsOwner:self]) {
        return; // Review-27: see rumble:
    }
    Controller* controller = [_controllers objectForKey:[NSNumber numberWithInteger:controllerNumber]];
    if (controller == nil && controllerNumber == 0 && _oscEnabled) {
        // Safe-B: trigger rumble joins the phone rumble
        // (strongest motor wins; see gpUpdatePhoneRumble).
        _gpPhoneRumbleLeftTrigger = leftTrigger;
        _gpPhoneRumbleRightTrigger = rightTrigger;
        [self gpUpdatePhoneRumble];
    }
    if (controller == nil) {
        // No connected controller for this player
        return;
    }
    if (controllerNumber == 0) {
        [self gpStopPhoneRumble]; // pad owns player 0
    }
    [self gpRecordPadRumble:controllerNumber
                        low:0 high:0
                leftTrigger:leftTrigger rightTrigger:rightTrigger
                 mainMotors:NO];
    [controller.leftTriggerMotor setMotorAmplitude:
        [self gpScaledRumbleAmplitude:leftTrigger]];
    [controller.rightTriggerMotor setMotorAmplitude:
        [self gpScaledRumbleAmplitude:rightTrigger]];
}

- (void) setMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz
{
    if (![NSThread isMainThread]) { // Review-9 A-L8: see rumble:
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
        });
        return;
    }
    // Review-26: a superseded stream's host callback must not
    // start motion timers/sensors that send into the new
    // session (established alone is the new session's gate).
    if (![GPInputGate gpIsOwner:self]) {
        return;
    }
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        Controller* controller = [_controllers objectForKey:[NSNumber numberWithInteger:controllerNumber]];
        if (controller == nil) {
            // No connected controller for this player
            return;
        }
        
        if (controller.gamepad.motion == nil) {
            // No motion supported for this controller
            return;
        }
        
        // Review-26: timers check ownership weakly — a strong
        // capture would cycle self -> _controllers -> timer.
        __weak ControllerSupport *weakSelf = self;
        switch (motionType) {
            case LI_MOTION_TYPE_ACCEL:
                [controller.accelTimer invalidate];
                controller.accelTimer = nil;
                                                                
                if (reportRateHz && controller.gamepad.motion.hasGravityAndUserAcceleration) {
                    // Reset the last motion sample
                    GCAcceleration emptyAccelSample = {};
                    controller.lastAccelSample = emptyAccelSample;
                    
                    // Review-9 A-L8: already on main (entry hop);
                    // dispatch_sync to main from main deadlocks.
                    {
                        controller.accelTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / reportRateHz repeats:YES block:^(NSTimer *timer) {
                            // Review-26: superseded — stop, send nothing.
                            if (![GPInputGate gpIsOwner:weakSelf]) {
                                [timer invalidate];
                                return;
                            }
                            // Review-32: modal-lag refresh —
                            // motion must not send behind a
                            // just-presented panel, nor stay
                            // suppressed after a dismissal
                            // the timer has not seen yet.
                            [GPInputGate gpRefreshModalSuspension];
                            // Review-27: gate before recording —
                            // a sample consumed while not
                            // established compared duplicate on
                            // the first established tick and was
                            // never sent until it changed.
                            if (![GPInputGate gpIsEstablished] || [GPInputGate gpIsInputSuspended]) return; // Review-14/30
                            // Don't send duplicate samples
                            GCAcceleration lastAccelSample = controller.lastAccelSample;
                            GCAcceleration accelSample = controller.gamepad.motion.acceleration;
                            if (memcmp(&accelSample, &lastAccelSample, sizeof(accelSample)) == 0) {
                                return;
                            }
                            controller.lastAccelSample = accelSample;
                            // Convert g to m/s^2
                            LiSendControllerMotionEvent((uint8_t)controllerNumber,
                                                        LI_MOTION_TYPE_ACCEL,
                                                        accelSample.x * -9.80665f,
                                                        accelSample.y * -9.80665f,
                                                        accelSample.z * -9.80665f);
                        }];
                    }
                }
                break;
                
            case LI_MOTION_TYPE_GYRO:
                [controller.gyroTimer invalidate];
                controller.gyroTimer = nil;
                
                if (reportRateHz && controller.gamepad.motion.hasRotationRate) {
                    // Reset the last motion sample
                    GCRotationRate emptyGyroSample = {};
                    controller.lastGyroSample = emptyGyroSample;
                    
                    {
                        controller.gyroTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / reportRateHz repeats:YES block:^(NSTimer *timer) {
                            // Review-26: superseded — stop, send nothing.
                            if (![GPInputGate gpIsOwner:weakSelf]) {
                                [timer invalidate];
                                return;
                            }
                            [GPInputGate gpRefreshModalSuspension]; // Review-32: see accel
                            if (![GPInputGate gpIsEstablished] || [GPInputGate gpIsInputSuspended]) return; // Review-27/30: see accel
                            // Don't send duplicate samples
                            GCRotationRate lastGyroSample = controller.lastGyroSample;
                            GCRotationRate gyroSample = controller.gamepad.motion.rotationRate;
                            if (memcmp(&gyroSample, &lastGyroSample, sizeof(gyroSample)) == 0) {
                                return;
                            }
                            controller.lastGyroSample = gyroSample;
                            // Convert rad/s to deg/s
                            LiSendControllerMotionEvent((uint8_t)controllerNumber,
                                                        LI_MOTION_TYPE_GYRO,
                                                        gyroSample.x * 57.2957795f,
                                                        gyroSample.z * 57.2957795f,
                                                        gyroSample.y * -57.2957795f);
                        }];
                    }
                }
                break;
        }
        
        // Set the motion sensor state if they require manual activation
        if (controller.gamepad.motion.sensorsRequireManualActivation) {
            if (controller.gyroTimer || controller.accelTimer) {
                controller.gamepad.motion.sensorsActive = YES;
            }
            else {
                controller.gamepad.motion.sensorsActive = NO;
            }
        }
    }
}

-(void) setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b {
    if (![NSThread isMainThread]) { // Review-9 A-L8: see rumble:
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setControllerLed:controllerNumber r:r g:g b:b];
        });
        return;
    }
    if (![GPInputGate gpIsOwner:self]) {
        return; // Review-27: see rumble: — LED is the pad's, too
    }
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        Controller* controller = [_controllers objectForKey:[NSNumber numberWithInteger:controllerNumber]];
        if (controller == nil) {
            // No connected controller for this player
            return;
        }
        
        if (controller.gamepad.light == nil) {
            // No LED control supported for this controller
            return;
        }
        
        controller.gamepad.light.color = [[GCColor alloc] initWithRed:(r / 255.0f) green:(g / 255.0f) blue:(b / 255.0f)];
    }
}

// Safe-B: dead zone + sensitivity for physical pads.
// The on-screen sticks apply the same sliders in
// OnScreenControls (float domain, shipped 10% dead
// zone), so the OSC controller passes through here
// untouched — applying it twice would double the
// effect. Physical pads shipped with NO dead zone, so
// theirs stays 0 until the user moves the slider (the
// key's presence is the opt-in); sensitivity 100% is
// the shipped response. Both unset/neutral returns the
// values exactly as shipped.
// Audit IN-10/IN-30: GPPointerSensitivity percent, 100 =
// shipped feel everywhere it is applied.
+ (double)gpPointerSensitivityScale {
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:@"GPPointerSensitivity"] == nil) {
        return 1.0;
    }
    double percent = [defaults doubleForKey:@"GPPointerSensitivity"];
    if (!isfinite(percent)) return 1.0;
    return MIN(MAX(percent, 25.0), 300.0) / 100.0;
}

-(void) gpTransformPhysicalStickX:(short*)x y:(short*)y
{
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    double deadZonePercent = 0.0;
    if ([defaults objectForKey:@"GPControllerDeadZone"] != nil) {
        double stored = [defaults doubleForKey:@"GPControllerDeadZone"];
        if (isfinite(stored)) {
            deadZonePercent = MIN(MAX(stored, 0.0), 30.0);
        }
    }
    double sensitivityPercent = 100.0;
    if ([defaults objectForKey:@"GPControllerSensitivity"] != nil) {
        double stored = [defaults doubleForKey:@"GPControllerSensitivity"];
        if (isfinite(stored)) {
            sensitivityPercent = MIN(MAX(stored, 50.0), 150.0);
        }
    }
    // Audit IN-12/IN-04: radial dead zone with rescaling,
    // response curve, invert-Y — same feel as OSC. Still
    // opt-in: shipped bit-for-bit until a feel setting moves.
    NSInteger gpCurve = MIN(MAX([defaults integerForKey:@"GPStickCurve"], 0), 2);
    BOOL gpInvertY = [defaults boolForKey:@"GPInvertStickY"];
    if (deadZonePercent == 0.0 && sensitivityPercent == 100.0
        && gpCurve == 0 && !gpInvertY) {
        return; // shipped behaviour, bit for bit
    }
    double deadZone = deadZonePercent / 100.0;
    double scale = sensitivityPercent / 100.0;
    // Audit R-09/IN-12: radial rescale past the dead
    // zone, so output rises continuously from 0 at the
    // edge (no jump), diagonals keep their angle;
    // curve (IN-04) and sensitivity then apply.
    double exponent = gpCurve == 1 ? 1.35 : (gpCurve == 2 ? 0.75 : 1.0);
    double fx = *x / 32766.0, fy = *y / 32766.0;
    double magnitude = hypot(fx, fy);
    if (magnitude < deadZone || magnitude == 0) {
        fx = 0; fy = 0;
    } else {
        double scaled = (magnitude - deadZone) / MAX(1.0 - deadZone, 0.01);
        scaled = pow(MIN(scaled, 1.0), exponent) * scale;
        fx = fx / magnitude * scaled;
        fy = fy / magnitude * scaled;
    }
    if (gpInvertY) fy = -fy;
    double outMagnitude = hypot(fx, fy);
    if (outMagnitude > 1.0) { fx /= outMagnitude; fy /= outMagnitude; }
    *x = (short)lround(MIN(MAX(fx, -1.0), 1.0) * 0x7FFE);
    *y = (short)lround(MIN(MAX(fy, -1.0), 1.0) * 0x7FFE);
}

-(void) updateLeftStick:(Controller*)controller x:(short)x y:(short)y
{
    if (controller != _oscController) {
        [self gpTransformPhysicalStickX:&x y:&y];
    }
    @synchronized(controller) {
        controller.lastLeftStickX = x;
        controller.lastLeftStickY = y;
    }
}

-(void) updateRightStick:(Controller*)controller x:(short)x y:(short)y
{
    if (controller != _oscController) {
        [self gpTransformPhysicalStickX:&x y:&y];
    }
    @synchronized(controller) {
        controller.lastRightStickX = x;
        controller.lastRightStickY = y;
    }
}

-(void) updateLeftTrigger:(Controller*)controller left:(unsigned char)left
{
    @synchronized(controller) {
        controller.lastLeftTrigger = left;
    }
}

-(void) updateRightTrigger:(Controller*)controller right:(unsigned char)right
{
    @synchronized(controller) {
        controller.lastRightTrigger = right;
    }
}

-(void) updateTriggers:(Controller*) controller left:(unsigned char)left right:(unsigned char)right
{
    @synchronized(controller) {
        controller.lastLeftTrigger = left;
        controller.lastRightTrigger = right;
    }
}

// Review-11 A-L4: derive the reported flags from the
// physically held set every time it changes. The old
// press/release handlers cleared whichever combo partner was
// pressed second (and only that one), so the outcome depended
// on press order, and releasing one partner lost the other
// even though it was still physically held. Recomputing is
// order-independent: while a combo is held its partners are
// consumed, and the moment it breaks any partner still held
// is reasserted. Caller holds @synchronized(controller).
-(void) recomputeButtonFlags:(Controller*)controller
{
    int flags = controller.physicalButtonFlags;
    int emulating = 0;

    if ((controller.supportedEmulationFlags & EMULATING_SELECT)
        && (flags & PLAY_FLAG) && (flags & LB_FLAG)) {
        flags |= BACK_FLAG;
        flags &= ~(PLAY_FLAG | LB_FLAG);
        emulating |= EMULATING_SELECT;
    }

    if ((controller.supportedEmulationFlags & EMULATING_SPECIAL)
        && (controller.physicalButtonFlags & PLAY_FLAG)) {
        // If Select is emulated, we use RB+Start to emulate special, otherwise we use Start+Select.
        // The physical set decides: an emulated BACK (above)
        // must not itself feed the Start+Select combo.
        if (controller.supportedEmulationFlags & EMULATING_SELECT) {
            if (controller.physicalButtonFlags & RB_FLAG) {
                flags |= SPECIAL_FLAG;
                flags &= ~(PLAY_FLAG | RB_FLAG);
                emulating |= EMULATING_SPECIAL;
            }
        }
        else if (controller.physicalButtonFlags & BACK_FLAG) {
            flags |= SPECIAL_FLAG;
            flags &= ~(PLAY_FLAG | BACK_FLAG);
            emulating |= EMULATING_SPECIAL;
        }
    }

    controller.lastButtonFlags = flags;
    controller.emulatingButtonFlags = emulating;
}

// Review-4 A-L1: updateButtonFlags:flags: deleted — no callers,
// and its pressed/released diff was computed after overwriting
// lastButtonFlags, so both diffs were always zero.

-(void) setButtonFlag:(Controller*)controller flags:(int)flags
{
    @synchronized(controller) {
        controller.physicalButtonFlags |= flags;
        [self recomputeButtonFlags:controller];
    }
}

-(void) clearButtonFlag:(Controller*)controller flags:(int)flags
{
    @synchronized(controller) {
        controller.physicalButtonFlags &= ~flags;
        [self recomputeButtonFlags:controller];
    }
}

-(uint16_t) getActiveGamepadMask
{
    return (_multiController ? _controllerNumbers : 1) | (_oscEnabled ? 1 : 0);
}

// Review-30: quit-combo classification. 0 = not held,
// 1 = classic single-source physical Start+Select+LB+RB
// exactly (immediate, as upstream), 2 = emulated-Select
// (Start+LB is Select, so Start+LB+RB) or split across
// the merged OSC+pad pair (hold-to-exit, below). Any
// extra button flag blocks it — the old superset test
// exited with e.g. A also held. An emulated SPECIAL
// (Start+Select / Start+RB rewriting) is not "extra";
// a physical SPECIAL/home press is.
-(int) gpQuitCandidateVariantForController:(Controller*)controller
{
    Controller *merged = controller.mergedWithController;
    int physical = controller.physicalButtonFlags
        | (merged ? merged.physicalButtonFlags : 0);
    int reported = controller.lastButtonFlags
        | (merged ? merged.lastButtonFlags : 0);
    int emulating = controller.emulatingButtonFlags
        | (merged ? merged.emulatingButtonFlags : 0);
    BOOL start = (physical | reported) & PLAY_FLAG;
    BOOL select = ((physical | reported) & BACK_FLAG)
        || (emulating & EMULATING_SELECT);
    BOOL lb = (physical | reported) & LB_FLAG;
    BOOL rb = (physical | reported) & RB_FLAG;
    if (!start || !select || !lb || !rb) {
        return 0;
    }
    int extra = (physical | reported)
        & ~(PLAY_FLAG | BACK_FLAG | LB_FLAG | RB_FLAG);
    if (emulating & EMULATING_SPECIAL) {
        extra &= ~SPECIAL_FLAG;
    }
    if (extra != 0) {
        return 0;
    }
    const int quitCombo = PLAY_FLAG | BACK_FLAG | LB_FLAG | RB_FLAG;
    BOOL controllerEmpty = controller.physicalButtonFlags == 0
        && controller.lastButtonFlags == 0;
    BOOL mergedEmpty = merged == nil
        || (merged.physicalButtonFlags == 0
            && merged.lastButtonFlags == 0);
    if ((mergedEmpty && controller.physicalButtonFlags == quitCombo)
        || (controllerEmpty && merged != nil
            && merged.physicalButtonFlags == quitCombo)) {
        return 1;
    }
    return 2;
}

-(void) gpZeroController:(Controller*)controller
{
    controller.lastButtonFlags = 0;
    controller.physicalButtonFlags = 0;
    controller.emulatingButtonFlags = 0;
}

// Review-32: quit-disarm latch (see the ivar comment).
// Core combo bits currently held across the merged pair,
// regardless of variant or extra buttons: an emulated
// Select counts as BACK, and a combo held with e.g. A
// also down is still the combo for disarm purposes —
// releasing A must not re-arm it.
-(int) gpQuitCoreFlagsForController:(Controller*)controller
{
    Controller *merged = controller.mergedWithController;
    int flags = controller.physicalButtonFlags
        | controller.lastButtonFlags
        | (merged ? merged.physicalButtonFlags
                  | merged.lastButtonFlags : 0);
    int emulating = controller.emulatingButtonFlags
        | (merged ? merged.emulatingButtonFlags : 0);
    int core = flags & (PLAY_FLAG | BACK_FLAG | LB_FLAG | RB_FLAG);
    if (emulating & EMULATING_SELECT) {
        core |= BACK_FLAG;
    }
    return core;
}
// Source identities for latch anchoring: the GCController
// behind a pad (stable across disconnect/reconnect and
// slot changes), or the Controller itself for the OSC.
-(NSSet<NSValue *> *) gpQuitSourceIdentitiesForController:(Controller*)controller
{
    NSMutableSet<NSValue *> *identities = [NSMutableSet set];
    for (Controller *source in @[controller,
            controller.mergedWithController ?: (id)[NSNull null]]) {
        if (source == (id)[NSNull null]) continue;
        id identity = source.gamepad != nil
            ? (id)source.gamepad : (id)source;
        [identities addObject:
            [NSValue valueWithPointer:(__bridge const void *)identity]];
    }
    return identities;
}
-(BOOL) gpQuitLatch:(NSDictionary *)latch
    matchesController:(Controller*)controller slot:(NSNumber *)slot
{
    if (slot != nil && _gpQuitDisarmBySlot[slot] == latch) {
        return YES;
    }
    NSSet<NSValue *> *identities =
        [self gpQuitSourceIdentitiesForController:controller];
    return [latch[@"sources"] intersectsSet:identities];
}
-(void) gpQuitRecordDisarm:(Controller*)controller
{
    if (controller == nil || controller.playerIndex < 0) return;
    const int quitCombo = PLAY_FLAG | BACK_FLAG | LB_FLAG | RB_FLAG;
    if ([self gpQuitCoreFlagsForController:controller] != quitCombo) {
        return; // only a fully held combo disarms
    }
    NSNumber *slot = @(controller.playerIndex);
    NSSet<NSValue *> *identities =
        [self gpQuitSourceIdentitiesForController:controller];
    @synchronized (self) {
        if (_gpQuitDisarmBySlot == nil) {
            _gpQuitDisarmBySlot = [NSMutableDictionary dictionary];
        }
        NSMutableDictionary *latch = _gpQuitDisarmBySlot[slot];
        if (latch == nil) {
            // A latch anchored to one of these sources under
            // another slot (pad moved slots) is the same
            // episode — extend it, never fork a second one
            // a break of one copy would leave behind.
            for (NSMutableDictionary *candidate
                    in [_gpQuitDisarmBySlot allValues]) {
                if ([candidate[@"sources"] intersectsSet:identities]) {
                    latch = candidate;
                    break;
                }
            }
        }
        if (latch == nil) {
            latch = [NSMutableDictionary dictionary];
            latch[@"sources"] = [NSMutableSet set];
            _gpQuitDisarmBySlot[slot] = latch;
        }
        [latch[@"sources"] unionSet:identities];
        latch[@"lastCore"] = @(quitCombo);
    }
}
-(BOOL) gpQuitIsDisarmed:(Controller*)controller
{
    if (controller == nil) return NO;
    NSNumber *slot = controller.playerIndex >= 0
        ? @(controller.playerIndex) : nil;
    @synchronized (self) {
        for (NSMutableDictionary *latch
                in [_gpQuitDisarmBySlot allValues]) {
            if ([self gpQuitLatch:latch
                    matchesController:controller slot:slot]) {
                return YES;
            }
        }
        return NO;
    }
}
// Observe the current core state against every latch this
// controller belongs to. A core bit disappearing outside
// disconnect handling is a real combo break and clears
// the latch; anything else (variant change, extra button,
// merge change, core completing again after a disconnect
// left it partial) keeps it. During disconnect handling
// the baseline simply resets to what remains held, so a
// still-held partial combo must still be broken by the
// user before a re-completed combo can exit.
-(void) gpQuitEvaluateDisarmBreakForController:(Controller*)controller
{
    if (controller == nil || _gpQuitDisarmBySlot.count == 0) return;
    NSNumber *slot = controller.playerIndex >= 0
        ? @(controller.playerIndex) : nil;
    int core = [self gpQuitCoreFlagsForController:controller];
    NSSet<NSValue *> *identities =
        [self gpQuitSourceIdentitiesForController:controller];
    @synchronized (self) {
        for (NSNumber *key in [_gpQuitDisarmBySlot allKeys]) {
            NSMutableDictionary *latch = _gpQuitDisarmBySlot[key];
            if (![self gpQuitLatch:latch
                    matchesController:controller slot:slot]) {
                continue;
            }
            [latch[@"sources"] unionSet:identities];
            int lastCore = [latch[@"lastCore"] intValue];
            if (_gpQuitDisconnectInProgress) {
                latch[@"lastCore"] = @(core);
            } else if ((lastCore & ~core) != 0) {
                [_gpQuitDisarmBySlot removeObjectForKey:key];
            } else {
                latch[@"lastCore"] = @(lastCore | core);
            }
        }
    }
}

// Review-30: delayed exit for the hold variant. Re-checks
// everything at fire time; a break, a modal, a swap or a
// cleanup in the gap cancels it (generation bump).
-(void) gpScheduleQuitHoldForController:(Controller*)controller
{
    if (_gpQuitHoldController == controller
        || _gpQuitHoldController == controller.mergedWithController) {
        return; // already counting this hold (either source)
    }
    _gpQuitHoldController = controller;
    NSUInteger generation = ++_gpQuitHoldGeneration;
    __weak ControllerSupport *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.75 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        ControllerSupport *strongSelf = weakSelf;
        if (strongSelf == nil
            || generation != strongSelf->_gpQuitHoldGeneration
            || ![GPInputGate gpIsOwner:strongSelf]
            || [GPInputGate gpIsInputSuspended]
            || [GPInputGate gpIsTeardownSuppressed] // Review-31
            || [strongSelf gpQuitCandidateVariantForController:controller] == 0
            || [strongSelf gpQuitIsDisarmed:controller]) {
            if (strongSelf != nil
                && generation == strongSelf->_gpQuitHoldGeneration) {
                strongSelf->_gpQuitHoldController = nil;
            }
            return;
        }
        strongSelf->_gpQuitHoldGeneration += 1;
        strongSelf->_gpQuitHoldController = nil;
        [strongSelf gpZeroController:controller];
        if (controller.mergedWithController != nil) {
            [strongSelf gpZeroController:controller.mergedWithController];
        }
        [strongSelf updateFinished:controller]; // sends the zeroed state
        [strongSelf->_delegate streamExitRequested];
    });
}

// Review-30: modal suspension for pads/OSC (gate handles
// mouse/keys). Suspend zeroes what the host sees without
// forgetting physical state; resume resends live state.
// Review-31: sample every registered mouse's buttons
// (resume): a button pressed while modal-suspended was
// ignored by the gate and no pressedChanged fires for a
// button that simply stays held.
-(void) gpSampleMouseButtons
{
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        for (GCMouse *mouse in [_registeredMice copy]) {
            if (objc_getAssociatedObject(mouse,
                    GPControllerSupportOwnerKey) != self) {
                continue;
            }
            [self gpSendMouseButton:BUTTON_LEFT
                pressed:mouse.mouseInput.leftButton.pressed forMouse:mouse];
            [self gpSendMouseButton:BUTTON_MIDDLE
                pressed:mouse.mouseInput.middleButton.pressed forMouse:mouse];
            [self gpSendMouseButton:BUTTON_RIGHT
                pressed:mouse.mouseInput.rightButton.pressed forMouse:mouse];
            if (mouse.mouseInput.auxiliaryButtons.count >= 1) {
                [self gpSendMouseButton:BUTTON_X1
                    pressed:mouse.mouseInput.auxiliaryButtons[0].pressed
                    forMouse:mouse];
            }
            if (mouse.mouseInput.auxiliaryButtons.count >= 2) {
                [self gpSendMouseButton:BUTTON_X2
                    pressed:mouse.mouseInput.auxiliaryButtons[1].pressed
                    forMouse:mouse];
            }
        }
    }
}

-(void) gpSetTeardownImminent:(BOOL)imminent
{
    // Review-32: owner only — a superseded stream's late
    // teardown must not touch the successor's gate state
    // (the gate set was already owner-checked; the quit
    // hold cancel below is this instance's, but acting
    // at all for a dead stream only invites the next
    // global side effect to leak across the swap).
    if (![GPInputGate gpIsOwner:self]) {
        return;
    }
    [GPInputGate gpSetTeardownSuppressed:imminent owner:self];
    if (imminent) {
        _gpQuitHoldGeneration += 1;
        _gpQuitHoldController = nil;
    }
}

-(void) gpSetInputSuspended:(BOOL)suspended
{
    if (![GPInputGate gpIsOwner:self]) {
        return;
    }
    BOOL wasSuspended = [GPInputGate gpIsInputSuspended];
    if (wasSuspended == suspended) {
        return;
    }
    if (suspended) {
        _gpQuitHoldGeneration += 1; // cancel any counting hold
        _gpQuitHoldController = nil;
        // Review-31: a synthetic legacy Start must not land
        // (or re-land) after the panel closes: retire
        // queued presses and clear one already pressed.
        [self gpRetireAllPausedPresses];
        for (Controller *controller in [self gpSyntheticStartTakeAll]) {
            [self clearButtonFlag:controller flags:PLAY_FLAG];
        }
        // A combo held into/through the panel must break
        // before it can exit — closing the panel is not
        // the exit gesture.
        for (Controller *controller in [_controllers allValues]) {
            [self gpQuitRecordDisarm:controller];
            [self gpReleaseTouchpads:controller];
        }
        if (_oscController != nil) {
            [self gpQuitRecordDisarm:_oscController];
        }
        [GPInputGate gpSetInputSuspended:YES owner:self];
        if ([GPInputGate gpIsEstablished]) {
            BOOL sentPlayer0 = NO;
            for (Controller *controller in [_controllers allValues]) {
                if (!controller.reportedArrival) {
                    continue;
                }
                int player = _multiController ? controller.playerIndex : 0;
                if (player == 0) {
                    if (sentPlayer0) continue;
                    sentPlayer0 = YES;
                }
                LiSendMultiControllerEvent(player,
                    [self getActiveGamepadMask], 0, 0, 0, 0, 0, 0, 0);
            }
            if (!sentPlayer0 && _oscEnabled && _oscController.reportedArrival) {
                LiSendMultiControllerEvent(0,
                    [self getActiveGamepadMask], 0, 0, 0, 0, 0, 0, 0);
            }
        }
    } else {
        [GPInputGate gpSetInputSuspended:NO owner:self];
        // Review-31: resume flush/replay must not fire
        // into a dying stream (StreamFrame releases the
        // suspension before teardown; it now suppresses
        // first — see gpSetTeardownImminent:).
        if ([GPInputGate gpIsTeardownSuppressed]) {
            return;
        }
        // Review-31: a keyboard that joined (or keys held)
        // during suspension had no press events recorded;
        // sample it now. A mouse that joined likewise.
        [KeyboardSupport gpReconcileHeldKeys];
        [self gpSampleMouseButtons];
        BOOL sentPlayer0 = NO;
        for (Controller *controller in [_controllers allValues]) {
            if (!_multiController || controller.playerIndex == 0) {
                sentPlayer0 = YES;
            }
            [self updateFinished:controller];
            // Review-31: touchpad finger still down across
            // the panel resyncs (suspend released it and
            // zeroed its context; stationary = no event).
            [self gpSyncTouchpads:controller];
        }
        if (_oscEnabled && !sentPlayer0) {
            [self updateFinished:_oscController];
        }
    }
}

-(void) updateFinished:(Controller*)controller
{
    // Review-9 A-M1: an unassigned pad (no free player slot)
    // has no Controller; never send events for it.
    if (controller == nil) {
        return;
    }
    // Review-32: main confinement. Off-main callers (the
    // synthetic-Start global-queue block, any GC handler
    // delivered off-main) raced the quit latch, the
    // synthetic-Start set, _controllers and the arrival
    // timers against main-thread connect/disconnect/
    // suspend handling. State flags themselves are
    // @synchronized(controller); the queued re-entry
    // sends the then-current state on main.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateFinished:controller];
        });
        return;
    }
    // Review-26: a superseded stream (old OSC touches, a late
    // disconnect/promotion path) must not send its state — or
    // its quit combo — into the new session. Its arrival check
    // below reads this instance's own established flag, which
    // stays latched across the swap.
    if (![GPInputGate gpIsOwner:self]) {
        return;
    }
    // Review-30: behind a modal panel, pad/OSC state is
    // tracked (set/clearButtonFlag) but nothing is sent and
    // the quit combo cannot fire. Suspend already zeroed
    // the host; resume resends the live state.
    if ([GPInputGate gpIsInputSuspended]) {
        // Review-32: a break behind the panel clears the
        // latch; a combo assembled/held behind it (core
        // complete, extra button or not) records it.
        [self gpQuitEvaluateDisarmBreakForController:controller];
        [self gpQuitRecordDisarm:controller];
        return;
    }
    // Review-32: only a real core-bit loss clears the
    // disarm latch — candidate==0 from an extra button,
    // a variant change or a merge change must not.
    [self gpQuitEvaluateDisarmBreakForController:controller];
    BOOL exitRequested = NO;
    int quitVariant = [self gpQuitCandidateVariantForController:controller];
    if (quitVariant == 0) {
        if (_gpQuitHoldController == controller
            || _gpQuitHoldController == controller.mergedWithController) {
            _gpQuitHoldGeneration += 1; // hold broken
            _gpQuitHoldController = nil;
        }
    } else if ([self gpQuitIsDisarmed:controller]) {
        quitVariant = 0; // held through modal/establish: must break first
    } else if (quitVariant == 2) {
        // Emulated/split: Start+LB+RB is also Select+RB /
        // Special+LB in gameplay, and a split combo can
        // assemble accidentally — require a deliberate
        // 750 ms hold. State keeps sending meanwhile.
        [self gpScheduleQuitHoldForController:controller];
        quitVariant = 0;
    }
    
    [_controllerStreamLock lock];
    @synchronized(controller) {
        if (quitVariant == 1) {
            [self gpZeroController:controller];
            if (controller.mergedWithController != nil) {
                [self gpZeroController:controller.mergedWithController];
            }
            exitRequested = YES;
        }
        
        // Only send controller events if we successfully reported controller arrival
        if ([self reportControllerArrival:controller]) {
            uint32_t buttonFlags = controller.lastButtonFlags;
            uint8_t leftTrigger = controller.lastLeftTrigger;
            uint8_t rightTrigger = controller.lastRightTrigger;
            int16_t leftStickX = controller.lastLeftStickX;
            int16_t leftStickY = controller.lastLeftStickY;
            int16_t rightStickX = controller.lastRightStickX;
            int16_t rightStickY = controller.lastRightStickY;
            
            // If this is merged with another controller, combine the inputs
            if (controller.mergedWithController) {
                buttonFlags |= controller.mergedWithController.lastButtonFlags;
                leftTrigger = MAX(leftTrigger, controller.mergedWithController.lastLeftTrigger);
                rightTrigger = MAX(rightTrigger, controller.mergedWithController.lastRightTrigger);
                leftStickX = MAX_MAGNITUDE(leftStickX, controller.mergedWithController.lastLeftStickX);
                leftStickY = MAX_MAGNITUDE(leftStickY, controller.mergedWithController.lastLeftStickY);
                rightStickX = MAX_MAGNITUDE(rightStickX, controller.mergedWithController.lastRightStickX);
                rightStickY = MAX_MAGNITUDE(rightStickY, controller.mergedWithController.lastRightStickY);
            }
            
            // Player 1 is always present for OSC
            LiSendMultiControllerEvent(_multiController ? controller.playerIndex : 0, [self getActiveGamepadMask],
                                       buttonFlags, leftTrigger, rightTrigger,
                                       leftStickX, leftStickY, rightStickX, rightStickY);
        }
    }
    [_controllerStreamLock unlock];
    
    if (exitRequested) {
        // Invoke the delegate callback on the main thread
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_delegate streamExitRequested];
        });
    }
}

+(BOOL) hasKeyboardOrMouse {
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        return GCMouse.mice.count > 0 || GCKeyboard.coalescedKeyboard != nil;
    }
    else {
        return NO;
    }
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

-(void) unregisterControllerCallbacks:(GCController*) controller
{
    if (controller != NULL) {
        [_registeredGamepads removeObject:controller];
        // Review-8: a newer stream instance may have registered
        // its handlers on this same pad since (restart swap) —
        // those are not ours to clear.
        if (objc_getAssociatedObject(controller, GPControllerSupportOwnerKey) != self) {
            return;
        }
        objc_setAssociatedObject(controller, GPControllerSupportOwnerKey, nil,
                                 OBJC_ASSOCIATION_ASSIGN);
        controller.controllerPausedHandler = NULL;
        
        if (controller.extendedGamepad != NULL) {
            // Re-enable system gestures on the gamepad buttons now
            if (@available(iOS 14.0, tvOS 14.0, *)) {
                for (GCControllerElement* element in controller.physicalInputProfile.allElements) {
                    element.preferredSystemGestureState = GCSystemGestureStateEnabled;
                }
            }
            
            controller.extendedGamepad.valueChangedHandler = NULL;
        }
    }
}

-(void) initializeControllerHaptics:(Controller*) controller
{
    controller.lowFreqMotor = [HapticContext createContextForLowFreqMotor:controller.gamepad];
    controller.highFreqMotor = [HapticContext createContextForHighFreqMotor:controller.gamepad];
    controller.leftTriggerMotor = [HapticContext createContextForLeftTrigger:controller.gamepad];
    controller.rightTriggerMotor = [HapticContext createContextForRightTrigger:controller.gamepad];
}

-(void) cleanupControllerHaptics:(Controller*) controller
{
    [controller.lowFreqMotor cleanup];
    [controller.highFreqMotor cleanup];
    [controller.leftTriggerMotor cleanup];
    [controller.rightTriggerMotor cleanup];
}

-(void) cleanupControllerMotion:(Controller*) controller
{
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        // Stop sensor sampling timers (Review-13 A6: nil them
        // too, so no stale timer object outlives teardown).
        [controller.gyroTimer invalidate];
        controller.gyroTimer = nil;
        [controller.accelTimer invalidate];
        controller.accelTimer = nil;
        
        // Disable motion sensors if they require manual activation.
        // Review-26: owner only — the timers above are this
        // instance's to stop either way, but the physical
        // pad's sensors may be the new stream's now.
        if ([GPInputGate gpIsOwner:self]
            && controller.gamepad && controller.gamepad.motion && controller.gamepad.motion.sensorsRequireManualActivation) {
            controller.gamepad.motion.sensorsActive = NO;
        }
    }
}

-(void) initializeControllerBattery:(Controller*) controller
{
    // Review-26: owner only (cleanupControllerBattery: stays
    // unguarded — a superseded stream must still stop its own
    // timer).
    if (![GPInputGate gpIsOwner:self]) {
        return;
    }
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        if (controller.gamepad.battery) {
            // Review-9 A-M2: arrival can be re-reported to a new
            // connection (restart swap); replace any existing
            // timer instead of stacking a second poller, and
            // forget the last sample so the initial fire below
            // actually sends battery state to the new host.
            [controller.batteryTimer invalidate];
            controller.batteryTimer = nil;
            // Review-12 A-L5: -2 sentinel — a real unknown level
            // is -1 and must not compare equal to "no sample".
            controller.lastBatteryLevel = -2;
            // Poll for updated battery status every 30 seconds
            // Review-26: weak owner check in the timer (see
            // motion) — this poller outlives a restart swap
            // otherwise and reports into the new session.
            __weak ControllerSupport *weakSelf = self;
            controller.batteryTimer = [NSTimer scheduledTimerWithTimeInterval:30 repeats:YES block:^(NSTimer *timer) {
                if (![GPInputGate gpIsOwner:weakSelf]) {
                    [timer invalidate];
                    return;
                }
                if (controller.lastBatteryState != controller.gamepad.battery.batteryState ||
                    controller.lastBatteryLevel != controller.gamepad.battery.batteryLevel) {
                    uint8_t batteryState;
                    
                    switch (controller.gamepad.battery.batteryState) {
                        case GCDeviceBatteryStateFull:
                            batteryState = LI_BATTERY_STATE_FULL;
                            break;
                        case GCDeviceBatteryStateCharging:
                            batteryState = LI_BATTERY_STATE_CHARGING;
                            break;
                        case GCDeviceBatteryStateDischarging:
                            batteryState = LI_BATTERY_STATE_DISCHARGING;
                            break;
                        case GCDeviceBatteryStateUnknown:
                        default:
                            batteryState = LI_BATTERY_STATE_UNKNOWN;
                            break;
                    }
                    
                    // Review-12 A-L5: batteryLevel is -1 when
                    // unknown; (uint8_t)(-100) sent 156%.
                    float gpLevel = controller.gamepad.battery.batteryLevel;
                    gpLevel = gpLevel < 0 ? 0 : (gpLevel > 1 ? 1 : gpLevel);
                    if ([GPInputGate gpIsEstablished]) { // Review-14 A-F1
                        LiSendControllerBatteryEvent(controller.playerIndex, batteryState, (uint8_t)(gpLevel * 100));
                    }
                    
                    controller.lastBatteryState = controller.gamepad.battery.batteryState;
                    controller.lastBatteryLevel = controller.gamepad.battery.batteryLevel;
                }
            }];
            
            // Fire the timer immediately to send the initial battery state
            [controller.batteryTimer fire];
        }
    }
}

-(void) cleanupControllerBattery:(Controller*) controller
{
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        [controller.batteryTimer invalidate];
        controller.batteryTimer = nil;
        // Review-12 A-L5: reset the remembered sample so a
        // later arrival re-sends instead of comparing equal
        // to a stale pre-disconnect reading.
        controller.lastBatteryLevel = -2;
        controller.lastBatteryState = GCDeviceBatteryStateUnknown;
    }
}

-(BOOL) reportControllerArrival:(Controller*) limeController
{
    // Review-9 A-M1: no slot, no arrival.
    if (limeController == nil) {
        return NO;
    }
    // Review-26: owner only — a superseded stream announcing
    // here lands in the new host session (and starts its
    // battery poller there).
    if (![GPInputGate gpIsOwner:self]) {
        return NO;
    }
    // Review-9 A-M2: never announce against a connection that
    // is not this stream's established one. During a restart
    // swap the new screen is built while the OLD connection is
    // still live, so an announce here succeeded against the
    // dying host and reportedArrival then suppressed the real
    // announce to the new host. connectionEstablished: reports
    // every controller (and the OSC) once the new connection
    // is up.
    if (!_gpConnectionEstablished) {
        return NO;
    }
    // Review-28: a disabled OSC never (re-)announces. Disable
    // clears reportedArrival so re-enabling re-announces, but
    // the disable path's own zeroed updateFinished: then
    // re-reported arrival here immediately — the host kept a
    // gamepad the user had just turned off, and the later
    // re-enable early-returned below with no announcement.
    // The cleared state was already sent by setLevel:Off
    // while still enabled, so updateFinished: sending
    // nothing here loses nothing.
    if (limeController == _oscController && !_oscEnabled) {
        return NO;
    }
    // Only report arrival once
    if (limeController.reportedArrival) {
        return YES;
    }

    // Review-4 A-M2: while a physical pad owns player 0, the OSC
    // must not also announce arrival for player 0 (a second,
    // virtual pad confusing one-time-check games). Its input
    // still merges into the physical pad's events, so once the
    // connection is up this reports success WITHOUT setting
    // reportedArrival — when the pad disconnects, the OSC
    // announces then (disconnect path / next OSC input).
    if (limeController == _oscController
        && [_controllers objectForKey:@0] != nil) {
        return _gpConnectionEstablished;
    }

    uint8_t type = LI_CTYPE_UNKNOWN;
    uint16_t capabilities = 0;
    uint32_t supportedButtonFlags = 0;
    
    GCController *controller = limeController.gamepad;
    if (controller) {
        // This is a physical controller with a corresponding GCController object
        
        // Start is always present
        supportedButtonFlags |= PLAY_FLAG;
        
        // Detect buttons present in the GCExtendedGamepad profile
        if (controller.extendedGamepad.dpad) {
            supportedButtonFlags |= UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG;
        }
        if (controller.extendedGamepad.leftShoulder) {
            supportedButtonFlags |= LB_FLAG;
        }
        if (controller.extendedGamepad.rightShoulder) {
            supportedButtonFlags |= RB_FLAG;
        }
        if (@available(iOS 13.0, tvOS 13.0, *)) {
            if (controller.extendedGamepad.buttonOptions) {
                supportedButtonFlags |= BACK_FLAG;
            }
        }
        if (@available(iOS 14.0, tvOS 14.0, *)) {
            if (controller.extendedGamepad.buttonHome) {
                supportedButtonFlags |= SPECIAL_FLAG;
            }
        }
        if (controller.extendedGamepad.buttonA) {
            supportedButtonFlags |= A_FLAG;
        }
        if (controller.extendedGamepad.buttonB) {
            supportedButtonFlags |= B_FLAG;
        }
        if (controller.extendedGamepad.buttonX) {
            supportedButtonFlags |= X_FLAG;
        }
        if (controller.extendedGamepad.buttonY) {
            supportedButtonFlags |= Y_FLAG;
        }
        if (@available(iOS 12.1, tvOS 12.1, *)) {
            if (controller.extendedGamepad.leftThumbstickButton) {
                supportedButtonFlags |= LS_CLK_FLAG;
            }
            if (controller.extendedGamepad.rightThumbstickButton) {
                supportedButtonFlags |= RS_CLK_FLAG;
            }
        }
        
        if (@available(iOS 14.0, tvOS 14.0, *)) {
            // Xbox One/Series controller
            if (controller.physicalInputProfile.buttons[GCInputXboxPaddleOne]) {
                supportedButtonFlags |= PADDLE1_FLAG;
            }
            if (controller.physicalInputProfile.buttons[GCInputXboxPaddleTwo]) {
                supportedButtonFlags |= PADDLE2_FLAG;
            }
            if (controller.physicalInputProfile.buttons[GCInputXboxPaddleThree]) {
                supportedButtonFlags |= PADDLE3_FLAG;
            }
            if (controller.physicalInputProfile.buttons[GCInputXboxPaddleFour]) {
                supportedButtonFlags |= PADDLE4_FLAG;
            }
            if (@available(iOS 15.0, tvOS 15.0, *)) {
                if (controller.physicalInputProfile.buttons[GCInputButtonShare]) {
                    supportedButtonFlags |= MISC_FLAG;
                }
            }
            
            // DualShock/DualSense controller
            if (controller.physicalInputProfile.buttons[GCInputDualShockTouchpadButton]) {
                supportedButtonFlags |= TOUCHPAD_FLAG;
            }
            if (controller.physicalInputProfile.dpads[GCInputDualShockTouchpadOne]) {
                capabilities |= LI_CCAP_TOUCHPAD;
            }
            
            if ([controller.extendedGamepad isKindOfClass:[GCXboxGamepad class]]) {
                type = LI_CTYPE_XBOX;
            }
            else if ([controller.extendedGamepad isKindOfClass:[GCDualShockGamepad class]]) {
                type = LI_CTYPE_PS;
            }
            
            if (@available(iOS 14.5, tvOS 14.5, *)) {
                if ([controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]]) {
                    type = LI_CTYPE_PS;
                }
            }
            
            // Detect supported haptics localities
            if (controller.haptics) {
                if ([controller.haptics.supportedLocalities containsObject:GCHapticsLocalityHandles]) {
                    capabilities |= LI_CCAP_RUMBLE;
                }
                if ([controller.haptics.supportedLocalities containsObject:GCHapticsLocalityTriggers]) {
                    capabilities |= LI_CCAP_TRIGGER_RUMBLE;
                }
            }
            
            // Detect supported motion sensors
            if (controller.motion) {
                if (controller.motion.hasGravityAndUserAcceleration) {
                    capabilities |= LI_CCAP_ACCEL;
                }
                if (controller.motion.hasRotationRate) {
                    capabilities |= LI_CCAP_GYRO;
                }
            }
            
            // Detect RGB LED support
            if (controller.light) {
                capabilities |= LI_CCAP_RGB_LED;
            }
            
            // Detect battery support
            if (controller.battery) {
                capabilities |= LI_CCAP_BATTERY_STATE;
            }
        }
    }
    else {
        // This is a virtual controller corresponding to our OSC.
        // It has no GCController, so it must be identified here;
        // otherwise arrival goes out as type UNKNOWN with no
        // supported buttons and some hosts create no gamepad.

        // Audit IN-15: announce what is drawn. PS layout is
        // a PS pad; Simple has no shoulders/stick-clicks;
        // Auto complement levels carry only shown buttons.
        // Levels: 2 Simple, 3 Full, 4 AutoGCGamepad,
        // 5 AutoGCExtended, 6 AutoGCExtendedWithStickButtons.
        type = _gpOscLayout == 0 ? LI_CTYPE_PS : LI_CTYPE_XBOX;
        capabilities = 0;
        if (_gpOscLevel == 5) {
            supportedButtonFlags = BACK_FLAG | LS_CLK_FLAG | RS_CLK_FLAG;
        } else if (_gpOscLevel == 6) {
            supportedButtonFlags = BACK_FLAG;
        } else if (_gpOscLevel == 2) {
            supportedButtonFlags =
                PLAY_FLAG | BACK_FLAG | UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG |
                A_FLAG | B_FLAG | X_FLAG | Y_FLAG;
        } else {
            supportedButtonFlags =
                PLAY_FLAG | BACK_FLAG | UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG |
                LB_FLAG | RB_FLAG | LS_CLK_FLAG | RS_CLK_FLAG | A_FLAG | B_FLAG | X_FLAG | Y_FLAG;
        }
    }

    // Report the new controller to the host
    // NB: This will fail if the connection hasn't been fully established yet
    // and we will try again later.
    if (LiSendControllerArrivalEvent(limeController.playerIndex,
                                     [self getActiveGamepadMask],
                                     type,
                                     supportedButtonFlags,
                                     capabilities) != 0) {
        return NO;
    }
    
    // Begin polling for battery status
    [self initializeControllerBattery:limeController];

    // Remember that we've reported arrival already
    limeController.reportedArrival = YES;
    // Review-12 A-L2: held touchpad touches go out now.
    [self gpSyncTouchpads:limeController];
    return YES;
}

// Review-12 A-L2: replay both touchpad indices from the pad's
// current axes. A touch held before arrival (or held stationary
// across a reconnect) produced no valueChanged, so the host
// never saw its DOWN.
-(void) gpSyncTouchpads:(Controller*)controller
{
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        GCController* pad = controller.gamepad;
        if (pad == nil) {
            return;
        }
        GCControllerDirectionPad* one = pad.physicalInputProfile.dpads[GCInputDualShockTouchpadOne];
        GCControllerDirectionPad* two = pad.physicalInputProfile.dpads[GCInputDualShockTouchpadTwo];
        if (one != nil) {
            [self handleControllerTouchpad:controller touch:one index:0];
        }
        if (two != nil) {
            [self handleControllerTouchpad:controller touch:two index:1];
        }
    }
}

// Review-12 A-L2: a touchpad touch still down at disconnect /
// cleanup never generates its UP; send it and forget the context.
-(void) gpReleaseTouchpads:(Controller*)controller
{
    controller_touch_context_t contexts[2] = { controller.primaryTouch, controller.secondaryTouch };
    for (int index = 0; index < 2; index++) {
        // Review-14 A-F6: old cleanup must not UP a touch the
        // new stream re-announced; owner + established gate.
        if ([GPInputGate gpIsOwner:self] && [GPInputGate gpIsEstablished]
            && controller.reportedArrival && contexts[index].active) { // Review-27
            float normalizedX = (1.0f + contexts[index].lastX) * 0.5f;
            float normalizedY = 1.0f - (1.0f + contexts[index].lastY) * 0.5f;
            LiSendControllerTouchEvent(controller.playerIndex, LI_TOUCH_EVENT_UP, index, normalizedX, normalizedY, 1.0f);
        }
    }
    controller.primaryTouch = (controller_touch_context_t){0, 0, NO}; // Review-27
    controller.secondaryTouch = (controller_touch_context_t){0, 0, NO}; // Review-27
}

// Review-27/28: is THIS finger on the touchpad, per its
// own GCControllerTouchpad.touchState (up/down/moving)?
// That element/property postdates the deployment target
// and the dpad axes carry no presence, so it is read by
// runtime lookup: nil = unknown on this OS/pad (caller
// falls back to the axes), @YES/@NO = known for this
// index. Review-27 aggregated every touchpad element, so
// one finger down made the surface "present" for both
// indices and a claim rule had to guess the owner — a
// second finger landing exactly at centre while the
// first was down (or both at centre) was never claimed.
// Each index has its own touchpad element: find it by
// its input name, else by the touchSurface dpad it wraps
// (the very element handleControllerTouchpad: was given).
-(NSNumber*) gpTouchpadPresent:(Controller*)controller
                         touch:(GCControllerDirectionPad*)touch
                         index:(int)index
{
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        id profile = controller.gamepad.physicalInputProfile;
        if (![profile respondsToSelector:NSSelectorFromString(@"touchpads")]) {
            return nil;
        }
        id pads = [profile valueForKey:@"touchpads"];
        if (![pads isKindOfClass:[NSDictionary class]]
            || [pads count] == 0) {
            return nil;
        }
        id pad = pads[index == 0 ? GCInputDualShockTouchpadOne
                                 : GCInputDualShockTouchpadTwo];
        if (pad == nil) {
            for (id candidate in [pads allValues]) {
                if ([candidate respondsToSelector:
                        NSSelectorFromString(@"touchSurface")]
                    && [candidate valueForKey:@"touchSurface"] == touch) {
                    pad = candidate;
                    break;
                }
            }
        }
        if (pad == nil
            || ![pad respondsToSelector:NSSelectorFromString(@"touchState")]) {
            return nil;
        }
        NSNumber *state = [pad valueForKey:@"touchState"];
        if (state == nil) {
            return nil;
        }
        return @([state integerValue] != 0); // down/moving; up is 0
    }
    return nil;
}

-(void) handleControllerTouchpad:(Controller*)controller touch:(GCControllerDirectionPad*)touch index:(int)index
{
    // Review-11 A-L1: no slot / no touchpad element / arrival
    // not yet reported — sending touch events for a pad the
    // host does not know (or messaging a nil controller's
    // playerIndex 0) corrupts player 0. Returning before the
    // context update means a touch still held when arrival
    // lands generates its DOWN then.
    // Review-26: owner too — established is the new
    // session's gate after a swap, not this stream's.
    if (controller == nil || touch == nil || !controller.reportedArrival
        || ![GPInputGate gpIsOwner:self]
        || [GPInputGate gpIsInputSuspended] // Review-30
        || ![GPInputGate gpIsEstablished]) { // Review-14 A-F1
        return;
    }
    controller_touch_context_t context = index == 0 ? controller.primaryTouch : controller.secondaryTouch;

    // This magic is courtesy of SDL
    float normalizedX = (1.0f + touch.xAxis.value) * 0.5f;
    float normalizedY = 1.0f - (1.0f + touch.yAxis.value) * 0.5f;

    // Review-28: presence is per index (see
    // gpTouchpadPresent:touch:index:). A known touchState
    // decides outright — down at exact centre (0, 0) is a
    // touch the axes alone missed, and up with stale
    // nonzero axes is a lift the axes alone stuck down.
    // Unknown state keeps the old axes-only behaviour.
    NSNumber *known = [self gpTouchpadPresent:controller
                                        touch:touch index:index];
    BOOL present = known != nil ? [known boolValue]
        : (touch.xAxis.value || touch.yAxis.value);

    if (context.active && !present) {
        // If we went from a touch to no touch, generate a touch up event
        LiSendControllerTouchEvent(controller.playerIndex, LI_TOUCH_EVENT_UP, index, normalizedX, normalizedY, 1.0f);
    }
    else if (present && !context.active) {
        // If we went from no touch to a touch, generate a touch down event
        LiSendControllerTouchEvent(controller.playerIndex, LI_TOUCH_EVENT_DOWN, index, normalizedX, normalizedY, 1.0f);
    }
    else if (present
             && (context.lastX != touch.xAxis.value || context.lastY != touch.yAxis.value)) {
        // Otherwise it's just a move
        LiSendControllerTouchEvent(controller.playerIndex, LI_TOUCH_EVENT_MOVE, index, normalizedX, normalizedY, 1.0f);
    }

    // We have to assign the whole struct because this is a property rather than a standard
    // field that we could modify through a pointer.
    if (index == 0) {
        controller.primaryTouch = (controller_touch_context_t) {
            touch.xAxis.value,
            touch.yAxis.value,
            present // Review-27
        };
    }
    else {
        controller.secondaryTouch = (controller_touch_context_t) {
            touch.xAxis.value,
            touch.yAxis.value,
            present // Review-27
        };
    }
}

// Review-13 A1: sample a pad's CURRENT held state. Assign/connect
// only registered valueChanged, so a button/stick/trigger already
// held at that moment (and simply staying held) was never sent —
// arrival went out with a zeroed state. Sampling at assign, and
// again at connectionEstablished, makes the held state the state
// arrival reports.
-(void) gpSampleGamepadState:(Controller*)limeController
{
    GCController* controller = limeController.gamepad;
    if (controller == nil || controller.extendedGamepad == NULL) {
        return;
    }
    GCExtendedGamepad* gamepad = controller.extendedGamepad;
    @synchronized(limeController) {
        limeController.physicalButtonFlags = 0;
    }
    if (_swapABXYButtons) {
        UPDATE_BUTTON_FLAG(limeController, B_FLAG, gamepad.buttonA.pressed);
        UPDATE_BUTTON_FLAG(limeController, A_FLAG, gamepad.buttonB.pressed);
        UPDATE_BUTTON_FLAG(limeController, Y_FLAG, gamepad.buttonX.pressed);
        UPDATE_BUTTON_FLAG(limeController, X_FLAG, gamepad.buttonY.pressed);
    } else {
        UPDATE_BUTTON_FLAG(limeController, A_FLAG, gamepad.buttonA.pressed);
        UPDATE_BUTTON_FLAG(limeController, B_FLAG, gamepad.buttonB.pressed);
        UPDATE_BUTTON_FLAG(limeController, X_FLAG, gamepad.buttonX.pressed);
        UPDATE_BUTTON_FLAG(limeController, Y_FLAG, gamepad.buttonY.pressed);
    }
    UPDATE_BUTTON_FLAG(limeController, UP_FLAG, gamepad.dpad.up.pressed);
    UPDATE_BUTTON_FLAG(limeController, DOWN_FLAG, gamepad.dpad.down.pressed);
    UPDATE_BUTTON_FLAG(limeController, LEFT_FLAG, gamepad.dpad.left.pressed);
    UPDATE_BUTTON_FLAG(limeController, RIGHT_FLAG, gamepad.dpad.right.pressed);
    UPDATE_BUTTON_FLAG(limeController, LB_FLAG, gamepad.leftShoulder.pressed);
    UPDATE_BUTTON_FLAG(limeController, RB_FLAG, gamepad.rightShoulder.pressed);
    if (@available(iOS 12.1, tvOS 12.1, *)) {
        if (gamepad.leftThumbstickButton != nil) {
            UPDATE_BUTTON_FLAG(limeController, LS_CLK_FLAG, gamepad.leftThumbstickButton.pressed);
        }
        if (gamepad.rightThumbstickButton != nil) {
            UPDATE_BUTTON_FLAG(limeController, RS_CLK_FLAG, gamepad.rightThumbstickButton.pressed);
        }
    }
    if (@available(iOS 13.0, tvOS 13.0, *)) {
        // Audit IN-26 (accepted): pads with Menu but no
        // Options are legacy MFi whose Menu is an instant
        // down+up handled by controllerPausedHandler;
        // sampling buttonMenu here too would double-fire,
        // and no API reliably tells legacy from modern.
        if (gamepad.buttonOptions != nil) {
            UPDATE_BUTTON_FLAG(limeController, BACK_FLAG, gamepad.buttonOptions.pressed);
            UPDATE_BUTTON_FLAG(limeController, PLAY_FLAG, gamepad.buttonMenu.pressed);
        }
    }
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        if (gamepad.buttonHome != nil) {
            UPDATE_BUTTON_FLAG(limeController, SPECIAL_FLAG, gamepad.buttonHome.pressed);
        }
        if (controller.physicalInputProfile.buttons[GCInputXboxPaddleOne]) {
            UPDATE_BUTTON_FLAG(limeController, PADDLE1_FLAG, controller.physicalInputProfile.buttons[GCInputXboxPaddleOne].pressed);
        }
        if (controller.physicalInputProfile.buttons[GCInputXboxPaddleTwo]) {
            UPDATE_BUTTON_FLAG(limeController, PADDLE2_FLAG, controller.physicalInputProfile.buttons[GCInputXboxPaddleTwo].pressed);
        }
        if (controller.physicalInputProfile.buttons[GCInputXboxPaddleThree]) {
            UPDATE_BUTTON_FLAG(limeController, PADDLE3_FLAG, controller.physicalInputProfile.buttons[GCInputXboxPaddleThree].pressed);
        }
        if (controller.physicalInputProfile.buttons[GCInputXboxPaddleFour]) {
            UPDATE_BUTTON_FLAG(limeController, PADDLE4_FLAG, controller.physicalInputProfile.buttons[GCInputXboxPaddleFour].pressed);
        }
        if (@available(iOS 15.0, tvOS 15.0, *)) {
            if (controller.physicalInputProfile.buttons[GCInputButtonShare]) {
                UPDATE_BUTTON_FLAG(limeController, MISC_FLAG, controller.physicalInputProfile.buttons[GCInputButtonShare].pressed);
            }
        }
        if (controller.physicalInputProfile.buttons[GCInputDualShockTouchpadButton]) {
            UPDATE_BUTTON_FLAG(limeController, TOUCHPAD_FLAG, controller.physicalInputProfile.buttons[GCInputDualShockTouchpadButton].pressed);
        }
    }
    [self updateLeftStick:limeController
                        x:(short)lroundf(MIN(MAX(gamepad.leftThumbstick.xAxis.value, -1.0f), 1.0f) * 0x7FFE)
                        y:(short)lroundf(MIN(MAX(gamepad.leftThumbstick.yAxis.value, -1.0f), 1.0f) * 0x7FFE)];
    [self updateRightStick:limeController
                         x:(short)lroundf(MIN(MAX(gamepad.rightThumbstick.xAxis.value, -1.0f), 1.0f) * 0x7FFE)
                         y:(short)lroundf(MIN(MAX(gamepad.rightThumbstick.yAxis.value, -1.0f), 1.0f) * 0x7FFE)];
    [self updateTriggers:limeController
                    left:(unsigned char)lroundf(MIN(MAX(gamepad.leftTrigger.value, 0.0f), 1.0f) * 0xFF)
                   right:(unsigned char)lroundf(MIN(MAX(gamepad.rightTrigger.value, 0.0f), 1.0f) * 0xFF)];
}

// Review-15 A4: per-pad paused-press generation (see ivars).
// The stamp combines the global epoch with the pad's own
// counter; bumping one pad never retires another pad's press.
-(NSUInteger) gpBumpPausedGenerationForPad:(GCController*)pad {
    @synchronized (self) {
        if (_gpPausedGenerations == nil) {
            _gpPausedGenerations = [NSMutableDictionary dictionary];
        }
        NSValue *key = [NSValue valueWithPointer:(__bridge const void *)pad];
        NSUInteger next = [_gpPausedGenerations[key] unsignedIntegerValue] + 1;
        _gpPausedGenerations[key] = @(next);
        return (_gpPausedEpoch << 32) | (next & 0xFFFFFFFF);
    }
}
-(BOOL) gpPausedGeneration:(NSUInteger)generation isCurrentForPad:(GCController*)pad {
    @synchronized (self) {
        NSValue *key = [NSValue valueWithPointer:(__bridge const void *)pad];
        NSUInteger current = (_gpPausedEpoch << 32)
            | ([_gpPausedGenerations[key] unsignedIntegerValue] & 0xFFFFFFFF);
        return generation == current;
    }
}
-(void) gpRetireAllPausedPresses {
    @synchronized (self) {
        _gpPausedEpoch += 1;
        [_gpPausedGenerations removeAllObjects];
    }
}

// Review-32: synthetic-Start set under the common lock.
// The press/release sequence is main-confined (see the
// paused handler), but suspend/disconnect/cleanup can
// still interleave with a queued release; every mutation
// and snapshot of the set goes through here so no two
// threads ever mutate it concurrently.
-(void) gpSyntheticStartAdd:(Controller*)controller {
    @synchronized (self) {
        if (_gpSyntheticStartControllers == nil) {
            _gpSyntheticStartControllers = [NSMutableSet set];
        }
        [_gpSyntheticStartControllers addObject:controller];
    }
}
-(void) gpSyntheticStartRemove:(Controller*)controller {
    @synchronized (self) {
        [_gpSyntheticStartControllers removeObject:controller];
    }
}
-(NSSet<Controller *> *) gpSyntheticStartTakeAll {
    @synchronized (self) {
        NSSet<Controller *> *taken =
            [_gpSyntheticStartControllers copy] ?: [NSSet set];
        [_gpSyntheticStartControllers removeAllObjects];
        return taken;
    }
}

-(void) registerControllerCallbacks:(GCController*) controller
{
    if (controller != NULL) {
        if (_registeredGamepads == nil) {
            _registeredGamepads = [NSMutableSet set];
        }
        [_registeredGamepads addObject:controller];
        objc_setAssociatedObject(controller, GPControllerSupportOwnerKey, self,
                                 OBJC_ASSOCIATION_ASSIGN);
        // iOS 13 allows the Start button to behave like a normal button, however
        // older MFi controllers can send an instant down+up event for the start button
        // which means the button will not be down long enough to register on the PC.
        // To work around this issue, use the old controllerPausedHandler if the controller
        // doesn't have a Select button (which indicates it probably doesn't have a proper
        // Start button either).
        BOOL useLegacyPausedHandler = YES;
        if (@available(iOS 13.0, tvOS 13.0, *)) {
            if (controller.extendedGamepad != nil &&
                controller.extendedGamepad.buttonOptions != nil) {
                useLegacyPausedHandler = NO;
            }
        }
        
        if (useLegacyPausedHandler) {
            controller.controllerPausedHandler = ^(GCController *controller) {
                // Review-9 A-L8: snapshot the slot lookup on the
                // main thread like every other _controllers read.
                if (![NSThread isMainThread]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (controller.controllerPausedHandler) {
                            controller.controllerPausedHandler(controller);
                        }
                    });
                    return;
                }
                // Review-31: modal-lag refresh; a synthetic
                // Start begun behind a panel (or while
                // teardown is imminent) is dropped, never
                // landed after the panel closes.
                [GPInputGate gpRefreshModalSuspension];
                if ([GPInputGate gpIsInputSuspended]
                    || [GPInputGate gpIsTeardownSuppressed]) {
                    return;
                }
                Controller* limeController = [self->_controllers objectForKey:[NSNumber numberWithInteger:controller.playerIndex]];
                if (limeController == nil) {
                    return; // Review-9 A-M1: unassigned pad
                }
                // Review-14 A-F4: generation-stamp the synthetic
                // press. A second pause press during the 100 ms
                // hold, a disconnect, or cleanup/restart must not
                // let this block's release clear the newer press
                // (or fire into the next stream).
                // Review-15 A4: this pad's generation only.
                NSUInteger generation = [self gpBumpPausedGenerationForPad:controller];
                GCController *pad = controller;
                id owner = self;
                if (![GPInputGate gpIsOwner:owner]) {
                    return; // superseded stream's pad handler
                }
                // Review-32: main confinement. The press
                // used to run on a global queue (usleep
                // hold, updateFinished: off-main), racing
                // the synthetic-Start set against
                // suspend/disconnect/cleanup on main and
                // the quit latch against every main-thread
                // pad event. Press now, here on main;
                // release 100 ms later, also on main.
                [self gpSyntheticStartAdd:limeController];
                [GPInputGate gpNoteLiveInput]; // Review-31: cancels paste
                [self setButtonFlag:limeController flags:PLAY_FLAG];
                [self updateFinished:limeController];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.1 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    BOOL gpCurrent =
                        [self gpPausedGeneration:generation isCurrentForPad:pad]
                        && [GPInputGate gpIsOwner:owner];
                    [self gpSyntheticStartRemove:limeController];
                    if (!gpCurrent) {
                        // Suspension/cleanup/disconnect
                        // already cleared the synthetic
                        // press (Review-31).
                        return;
                    }
                    [self clearButtonFlag:limeController flags:PLAY_FLAG];
                    [self updateFinished:limeController];
                });
            };
        }
        
        if (controller.extendedGamepad != NULL) {
            // Disable system gestures on the gamepad to avoid interfering
            // with in-game controller actions
            if (@available(iOS 14.0, tvOS 14.0, *)) {
                for (GCControllerElement* element in controller.physicalInputProfile.allElements) {
                    element.preferredSystemGestureState = GCSystemGestureStateDisabled;
                }
            }
            
            controller.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *gamepad, GCControllerElement *element) {
                // Review-26: a handler the new stream did not
                // replace (pad unassigned there) must not drive
                // this instance's slots/mask into its session.
                if (![GPInputGate gpIsOwner:self]) {
                    return;
                }
                // Review-31: modal-lag refresh in both
                // directions before any state is sent; state
                // still tracks while suspended so resume
                // resends the live hold.
                [GPInputGate gpRefreshModalSuspension];
                Controller* limeController = [self->_controllers objectForKey:[NSNumber numberWithInteger:gamepad.controller.playerIndex]];
                int gpOldPhysicalFlags = limeController.physicalButtonFlags;
                short leftStickX, leftStickY;
                short rightStickX, rightStickY;
                unsigned char leftTrigger, rightTrigger;
                
                if (self->_swapABXYButtons) {
                    UPDATE_BUTTON_FLAG(limeController, B_FLAG, gamepad.buttonA.pressed);
                    UPDATE_BUTTON_FLAG(limeController, A_FLAG, gamepad.buttonB.pressed);
                    UPDATE_BUTTON_FLAG(limeController, Y_FLAG, gamepad.buttonX.pressed);
                    UPDATE_BUTTON_FLAG(limeController, X_FLAG, gamepad.buttonY.pressed);
                }
                else {
                    UPDATE_BUTTON_FLAG(limeController, A_FLAG, gamepad.buttonA.pressed);
                    UPDATE_BUTTON_FLAG(limeController, B_FLAG, gamepad.buttonB.pressed);
                    UPDATE_BUTTON_FLAG(limeController, X_FLAG, gamepad.buttonX.pressed);
                    UPDATE_BUTTON_FLAG(limeController, Y_FLAG, gamepad.buttonY.pressed);
                }
                
                UPDATE_BUTTON_FLAG(limeController, UP_FLAG, gamepad.dpad.up.pressed);
                UPDATE_BUTTON_FLAG(limeController, DOWN_FLAG, gamepad.dpad.down.pressed);
                UPDATE_BUTTON_FLAG(limeController, LEFT_FLAG, gamepad.dpad.left.pressed);
                UPDATE_BUTTON_FLAG(limeController, RIGHT_FLAG, gamepad.dpad.right.pressed);
                
                UPDATE_BUTTON_FLAG(limeController, LB_FLAG, gamepad.leftShoulder.pressed);
                UPDATE_BUTTON_FLAG(limeController, RB_FLAG, gamepad.rightShoulder.pressed);
                
                // Yay, iOS 12.1 now supports analog stick buttons
                if (@available(iOS 12.1, tvOS 12.1, *)) {
                    if (gamepad.leftThumbstickButton != nil) {
                        UPDATE_BUTTON_FLAG(limeController, LS_CLK_FLAG, gamepad.leftThumbstickButton.pressed);
                    }
                    if (gamepad.rightThumbstickButton != nil) {
                        UPDATE_BUTTON_FLAG(limeController, RS_CLK_FLAG, gamepad.rightThumbstickButton.pressed);
                    }
                }
                
                if (@available(iOS 13.0, tvOS 13.0, *)) {
                    // Options button is optional (only present on Xbox One S and PS4 gamepads)
                    if (gamepad.buttonOptions != nil) {
                        UPDATE_BUTTON_FLAG(limeController, BACK_FLAG, gamepad.buttonOptions.pressed);

                        // For older MFi gamepads, the menu button will already be handled by
                        // the controllerPausedHandler.
                        UPDATE_BUTTON_FLAG(limeController, PLAY_FLAG, gamepad.buttonMenu.pressed);
                    }
                }
                
                if (@available(iOS 14.0, tvOS 14.0, *)) {
                    // Home/Guide button is optional (only present on Xbox One S and PS4 gamepads)
                    if (gamepad.buttonHome != nil) {
                        UPDATE_BUTTON_FLAG(limeController, SPECIAL_FLAG, gamepad.buttonHome.pressed);
                    }
                    
                    // Xbox One/Series controllers
                    if (gamepad.controller.physicalInputProfile.buttons[GCInputXboxPaddleOne]) {
                        UPDATE_BUTTON_FLAG(limeController, PADDLE1_FLAG, gamepad.controller.physicalInputProfile.buttons[GCInputXboxPaddleOne].pressed);
                    }
                    if (gamepad.controller.physicalInputProfile.buttons[GCInputXboxPaddleTwo]) {
                        UPDATE_BUTTON_FLAG(limeController, PADDLE2_FLAG, gamepad.controller.physicalInputProfile.buttons[GCInputXboxPaddleTwo].pressed);
                    }
                    if (gamepad.controller.physicalInputProfile.buttons[GCInputXboxPaddleThree]) {
                        UPDATE_BUTTON_FLAG(limeController, PADDLE3_FLAG, gamepad.controller.physicalInputProfile.buttons[GCInputXboxPaddleThree].pressed);
                    }
                    if (gamepad.controller.physicalInputProfile.buttons[GCInputXboxPaddleFour]) {
                        UPDATE_BUTTON_FLAG(limeController, PADDLE4_FLAG, gamepad.controller.physicalInputProfile.buttons[GCInputXboxPaddleFour].pressed);
                    }
                    if (@available(iOS 15.0, tvOS 15.0, *)) {
                        if (gamepad.controller.physicalInputProfile.buttons[GCInputButtonShare]) {
                            UPDATE_BUTTON_FLAG(limeController, MISC_FLAG, gamepad.controller.physicalInputProfile.buttons[GCInputButtonShare].pressed);
                        }
                    }
                    
                    // DualShock/DualSense controllers
                    if (gamepad.controller.physicalInputProfile.buttons[GCInputDualShockTouchpadButton]) {
                        UPDATE_BUTTON_FLAG(limeController, TOUCHPAD_FLAG, gamepad.controller.physicalInputProfile.buttons[GCInputDualShockTouchpadButton].pressed);
                    }
                    if (gamepad.controller.physicalInputProfile.dpads[GCInputDualShockTouchpadOne]) {
                        [self handleControllerTouchpad:limeController
                                                 touch:gamepad.controller.physicalInputProfile.dpads[GCInputDualShockTouchpadOne]
                                                 index:0];
                    }
                    if (gamepad.controller.physicalInputProfile.dpads[GCInputDualShockTouchpadTwo]) {
                        [self handleControllerTouchpad:limeController
                                                 touch:gamepad.controller.physicalInputProfile.dpads[GCInputDualShockTouchpadTwo]
                                                 index:1];
                    }
                }
                
                leftStickX = lroundf(MIN(MAX(gamepad.leftThumbstick.xAxis.value, -1.0f), 1.0f) * 0x7FFE);
                leftStickY = lroundf(MIN(MAX(gamepad.leftThumbstick.yAxis.value, -1.0f), 1.0f) * 0x7FFE);
                
                rightStickX = lroundf(MIN(MAX(gamepad.rightThumbstick.xAxis.value, -1.0f), 1.0f) * 0x7FFE);
                rightStickY = lroundf(MIN(MAX(gamepad.rightThumbstick.yAxis.value, -1.0f), 1.0f) * 0x7FFE);
                
                leftTrigger = gamepad.leftTrigger.value * 0xFF;
                rightTrigger = gamepad.rightTrigger.value * 0xFF;
                
                [self updateLeftStick:limeController x:leftStickX y:leftStickY];
                [self updateRightStick:limeController x:rightStickX y:rightStickY];
                [self updateTriggers:limeController left:leftTrigger right:rightTrigger];
                // Review-31: a pad button press edge is live
                // input — it cancels an in-flight paste.
                if ((limeController.physicalButtonFlags
                        & ~gpOldPhysicalFlags) != 0
                    && ![GPInputGate gpIsInputSuspended]) {
                    [GPInputGate gpNoteLiveInput];
                }
                [self updateFinished:limeController];
            };
        }
    } else {
        Log(LOG_W, @"Tried to register controller callbacks on NULL controller");
    }
}

// Review-9 A-L3: send a mouse button event and remember what
// this mouse currently holds down.
-(void) gpSendMouseButton:(int)button pressed:(BOOL)pressed forMouse:(GCMouse*)mouse API_AVAILABLE(ios(14.0)) {
    // Review-28: owner only for presses — a superseded
    // stream's handler (not yet overwritten by the new
    // stream's registration, or on a mouse the new stream
    // never registered) pressed into the new session, and
    // the gate recorded it for replay. Releases still go
    // through: the gcmouse source is device-stable, so a
    // real release must clear a hold replayed across the
    // swap, and a release of a press blocked above is a
    // gate no-op.
    if (pressed && ![GPInputGate gpIsOwner:self]) {
        return;
    }
    // Review-31: modal-lag refresh (press behind a just-
    // presented panel must not send; press after a just-
    // dismissed panel must not be swallowed). Releases
    // refresh too: resume-replay then release is the
    // correct order, suspend-zero then clear likewise.
    // The resume mouse sample re-enters here with the
    // modal already applied — refresh is then a no-op.
    [GPInputGate gpRefreshModalSuspension];
    // Review-14 A-F1/F7: gate + refcount across every mouse
    // source; the associated mask stays as this mouse's record
    // for unregister, the gate source is device-stable.
    NSString *source = mouse != nil
        ? [NSString stringWithFormat:@"gcmouse:%p", mouse] : @"gcmouse:nil";
    if (mouse != nil) {
        NSUInteger mask = [objc_getAssociatedObject(mouse, GPMousePressedMaskKey) unsignedIntegerValue];
        mask = pressed ? (mask | (1u << button)) : (mask & ~(1u << button));
        objc_setAssociatedObject(mouse, GPMousePressedMaskKey, @(mask),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [GPInputGate gpMouseButton:button pressed:pressed source:source];
}

-(void) unregisterMouseCallbacks:(GCMouse*)mouse API_AVAILABLE(ios(14.0)) {
    [_registeredMice removeObject:mouse];
    // Review-30: this mouse's residuals die with it.
    [_gpMouseAccumulators removeObjectForKey:
        [NSValue valueWithPointer:(__bridge const void *)mouse]];
    // Review-8: see unregisterControllerCallbacks: — only clear
    // handlers this instance still owns.
    if (objc_getAssociatedObject(mouse, GPControllerSupportOwnerKey) != self) {
        return;
    }
    // Review-9 A-L3: a mouse disconnecting (or cleanup) with a
    // button held never sends the release; send it now. Only
    // when this instance still owns the handlers — in a restart
    // swap the new stream's handler will see the real release.
    [GPInputGate gpReleaseMouseSource:
        [NSString stringWithFormat:@"gcmouse:%p", mouse]]; // Review-14 A-F7
    objc_setAssociatedObject(mouse, GPMousePressedMaskKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(mouse, GPControllerSupportOwnerKey, nil,
                             OBJC_ASSOCIATION_ASSIGN);
    mouse.mouseInput.mouseMovedHandler = nil;
    
    mouse.mouseInput.leftButton.pressedChangedHandler = nil;
    mouse.mouseInput.middleButton.pressedChangedHandler = nil;
    mouse.mouseInput.rightButton.pressedChangedHandler = nil;
    
    for (GCControllerButtonInput* auxButton in mouse.mouseInput.auxiliaryButtons) {
        auxButton.pressedChangedHandler = nil;
    }
    
#if TARGET_OS_TV
    mouse.mouseInput.scroll.xAxis.valueChangedHandler = nil;
    mouse.mouseInput.scroll.yAxis.valueChangedHandler = nil;
#endif
}

-(void) registerMouseCallbacks:(GCMouse*) mouse API_AVAILABLE(ios(14.0)) {
    if (_registeredMice == nil) {
        _registeredMice = [NSMutableSet set];
    }
    [_registeredMice addObject:mouse];
    objc_setAssociatedObject(mouse, GPControllerSupportOwnerKey, self,
                             OBJC_ASSOCIATION_ASSIGN);
    // Review-9 A-L3: weak, so the button handlers below do not
    // retain the mouse that (transitively) retains them.
    __weak GCMouse* weakMouse = mouse;
    // Review-30: fresh per-mouse accumulator (see the ivar).
    if (_gpMouseAccumulators == nil) {
        _gpMouseAccumulators = [NSMutableDictionary dictionary];
    }
    NSMutableArray<NSNumber *> *gpAccumulator =
        [NSMutableArray arrayWithObjects:@0, @0, @0, @0, nil];
    _gpMouseAccumulators[[NSValue valueWithPointer:
        (__bridge const void *)mouse]] = gpAccumulator;
    mouse.mouseInput.mouseMovedHandler = ^(GCMouseInput * _Nonnull mouse, float deltaX, float deltaY) {
        // Review-28: owner too, like the tvOS scroll handlers
        // below — established alone is the new session's gate.
        if (![GPInputGate gpIsOwner:self]) return;
        [GPInputGate gpRefreshModalSuspension]; // Review-31
        if ([GPInputGate gpIsInputSuspended] // Review-30
            || ![GPInputGate gpIsEstablished]) {
            gpAccumulator[0] = @0; gpAccumulator[1] = @0;
            return; // Review-14 A-F1
        }
        // Review-30: clamp the send to short range and cap
        // the retained excess — the old (short) cast wrapped
        // a huge accumulated delta to the opposite direction.
        // Audit IN-30: pointer sensitivity (100 = shipped).
        double gpPointerScale = [ControllerSupport gpPointerSensitivityScale];
        float accX = MAX(-65534.0f, MIN(65534.0f,
            gpAccumulator[0].floatValue + deltaX / MOUSE_SPEED_DIVISOR * gpPointerScale));
        float accY = MAX(-65534.0f, MIN(65534.0f,
            gpAccumulator[1].floatValue - deltaY / MOUSE_SPEED_DIVISOR * gpPointerScale));
        short truncatedDeltaX = (short)MAX(-32767.0f,
            MIN(32767.0f, truncf(accX)));
        short truncatedDeltaY = (short)MAX(-32767.0f,
            MIN(32767.0f, truncf(accY)));
        // Review-31: drop clamped excess beyond the send,
        // keep only the sub-unit fraction — retained excess
        // refired as a jump on the next tiny move.
        gpAccumulator[0] = @((accX - truncatedDeltaX)
            - truncf(accX - truncatedDeltaX));
        gpAccumulator[1] = @((accY - truncatedDeltaY)
            - truncf(accY - truncatedDeltaY));
        if (truncatedDeltaX != 0 || truncatedDeltaY != 0) {
            LiSendMouseMoveEvent(truncatedDeltaX, truncatedDeltaY);
            [GPInputGate gpNoteRelativeCursorMove]; // Review-23 L1
        }
    };
    
    mouse.mouseInput.leftButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
        [self gpSendMouseButton:BUTTON_LEFT pressed:pressed forMouse:weakMouse];
    };
    mouse.mouseInput.middleButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
        [self gpSendMouseButton:BUTTON_MIDDLE pressed:pressed forMouse:weakMouse];
    };
    mouse.mouseInput.rightButton.pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
        [self gpSendMouseButton:BUTTON_RIGHT pressed:pressed forMouse:weakMouse];
    };
    
    if (mouse.mouseInput.auxiliaryButtons != nil) {
        if (mouse.mouseInput.auxiliaryButtons.count >= 1) {
            mouse.mouseInput.auxiliaryButtons[0].pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
                [self gpSendMouseButton:BUTTON_X1 pressed:pressed forMouse:weakMouse];
            };
        }
        if (mouse.mouseInput.auxiliaryButtons.count >= 2) {
            mouse.mouseInput.auxiliaryButtons[1].pressedChangedHandler = ^(GCControllerButtonInput * _Nonnull button, float value, BOOL pressed) {
                [self gpSendMouseButton:BUTTON_X2 pressed:pressed forMouse:weakMouse];
            };
        }
    }
    
    // Review-13 A1: sample buttons already held at connect/
    // register — pressedChanged only fires on a change, so a
    // held button was invisible until re-pressed. The mask is
    // recorded either way; the press itself is gated above
    // until the connection exists, then replayed.
    if (mouse.mouseInput.leftButton.pressed) {
        [self gpSendMouseButton:BUTTON_LEFT pressed:YES forMouse:mouse];
    }
    if (mouse.mouseInput.middleButton.pressed) {
        [self gpSendMouseButton:BUTTON_MIDDLE pressed:YES forMouse:mouse];
    }
    if (mouse.mouseInput.rightButton.pressed) {
        [self gpSendMouseButton:BUTTON_RIGHT pressed:YES forMouse:mouse];
    }
    if (mouse.mouseInput.auxiliaryButtons.count >= 1
        && mouse.mouseInput.auxiliaryButtons[0].pressed) {
        [self gpSendMouseButton:BUTTON_X1 pressed:YES forMouse:mouse];
    }
    if (mouse.mouseInput.auxiliaryButtons.count >= 2
        && mouse.mouseInput.auxiliaryButtons[1].pressed) {
        [self gpSendMouseButton:BUTTON_X2 pressed:YES forMouse:mouse];
    }
    // We use UIPanGestureRecognizer on iPadOS because it allows us to distinguish
    // between discrete and continuous scroll events and also works around a bug
    // in iPadOS 15 where discrete scroll events are dropped. tvOS only supports
    // GCMouse for mice, so we will have to just use it and hope for the best.
#if TARGET_OS_TV
    mouse.mouseInput.scroll.xAxis.valueChangedHandler = ^(GCControllerAxisInput * _Nonnull axis, float value) {
        if (![GPInputGate gpIsOwner:self]) return;
        [GPInputGate gpRefreshModalSuspension]; // Review-31
        if ([GPInputGate gpIsInputSuspended] // Review-30
            || ![GPInputGate gpIsEstablished]) {
            gpAccumulator[2] = @0;
            return; // Review-26/14
        }
        // Review-29/30: clamp the send (x20 must fit a
        // short), retain the excess in this mouse's own
        // accumulator, capped so a stranded excess cannot
        // grow without bound.
        float accX = MAX(-3276.0f, MIN(3276.0f,
            gpAccumulator[2].floatValue + value));
        int truncatedScrollX = (int)MAX(-1638.0f,
            MIN(1638.0f, truncf(accX)));
        gpAccumulator[2] = @((accX - truncatedScrollX)
            - truncf(accX - truncatedScrollX)); // Review-31: drop excess
        if (truncatedScrollX != 0) {
            // Direction is reversed from vertical scrolling
            LiSendHighResHScrollEvent(-truncatedScrollX * 20);
        }
    };
    mouse.mouseInput.scroll.yAxis.valueChangedHandler = ^(GCControllerAxisInput * _Nonnull axis, float value) {
        if (![GPInputGate gpIsOwner:self]) return;
        [GPInputGate gpRefreshModalSuspension]; // Review-31
        if ([GPInputGate gpIsInputSuspended] // Review-30
            || ![GPInputGate gpIsEstablished]) {
            gpAccumulator[3] = @0;
            return; // Review-26/14
        }
        float accY = MAX(-3276.0f, MIN(3276.0f,
            gpAccumulator[3].floatValue + value));
        int truncatedScrollY = (int)MAX(-1638.0f,
            MIN(1638.0f, truncf(accY)));
        gpAccumulator[3] = @((accY - truncatedScrollY)
            - truncf(accY - truncatedScrollY)); // Review-31: drop excess
        if (truncatedScrollY != 0) {
            LiSendHighResScrollEvent(truncatedScrollY * 20);
        }
    };
#endif
}

-(void) updateAutoOnScreenControlMode
{
    // Review-26: owner only — a superseded stream re-evaluating
    // Auto set its OSC level and re-announced/zeroed player 0
    // in the new session.
    if (![GPInputGate gpIsOwner:self]) {
        return;
    }
    // Auto on-screen control support may not be enabled.
    // Review-4 A-M1: nor may it resurrect the OSC after the
    // panel toggle left Auto for a manual level.
    if (_osc == NULL || !_gpOscAutoMode) {
        return;
    }
    
    OnScreenControlsLevel level = OnScreenControlsLevelFull;

    // Review-9 A-L6: the OSC complements player 0, so derive
    // the Auto level from the pad holding player 0 — not the
    // first pad in the system list, whose buttons (L3/R3/
    // Select) say nothing about what player 0 is missing. No
    // player-0 pad falls through to Full (or keyboard/mouse
    // Off below).
    GCController *controller = ((Controller*)[_controllers objectForKey:@0]).gamepad;
    if (controller != NULL && controller.extendedGamepad != NULL) {
        level = OnScreenControlsLevelAutoGCExtendedGamepad;
        if (@available(iOS 12.1, tvOS 12.1, *)) {
            if (controller.extendedGamepad.leftThumbstickButton != nil &&
                controller.extendedGamepad.rightThumbstickButton != nil) {
                level = OnScreenControlsLevelAutoGCExtendedGamepadWithStickButtons;
                if (@available(iOS 13.0, tvOS 13.0, *)) {
                    if (controller.extendedGamepad.buttonOptions != nil) {
                        // Has L3/R3 and Select, so we can show nothing :)
                        level = OnScreenControlsLevelOff;
                    }
                }
            }
        }
    }
    
    // If we didn't find a gamepad present and we have a keyboard or mouse, turn
    // the on-screen controls off to get the overlays out of the way.
    BOOL gpHideOscForKeyboardMouse = (level == OnScreenControlsLevelFull
                                      && [ControllerSupport hasKeyboardOrMouse]);
    if (gpHideOscForKeyboardMouse) {
        level = OnScreenControlsLevelOff;
    }

    // Review-9 A-L5: setLevel: rebuilds the controls and
    // resets every held OSC input, so only apply a real
    // change — a re-evaluation that resolves to the same
    // level (keyboard/mouse/pad churn) must not drop a
    // button or stick the user is holding.
    if (level != [_osc getLevel]) {
        [_osc setLevel:level];
    }

    // Review-4 A-M1: _oscEnabled follows the RESOLVED level —
    // Auto resolving to Off (keyboard/mouse, or a full-featured
    // pad) must not leave the OSC announced, and resolving back
    // to a visible level re-enables (and announces) it.
    // Review-24: hiding must also forget the announcement.
    // reportedArrival stayed latched, so when the keyboard/
    // mouse left (or the full pad disconnected) the OSC
    // "returned" through reportControllerArrival:'s
    // already-reported early return and no arrival ever
    // reached the host that had been told the gamepad was
    // gone — one-time-check games never saw it again.
    BOOL gpOscWasEnabled = _oscEnabled;
    _oscEnabled = level != OnScreenControlsLevelOff;
    if (gpOscWasEnabled && !_oscEnabled) {
        _oscController.reportedArrival = NO;
        [self gpStopPhoneRumble]; // Safe-B: OSC hidden, phone stands down
    }
    if (_oscEnabled && [_controllers objectForKey:@0] == nil) {
        // Review-11 A-L2: held OSC state after arrival.
        if ([self reportControllerArrival:_oscController]) {
            [self updateFinished:_oscController];
        }
    }

    if (gpHideOscForKeyboardMouse) {
        // Ensure the virtual gamepad disappears to avoid confusing some games.
        // If the mouse and keyboard disconnect later, it will reappear when the
        // first OSC input is received. Sent after setLevel: so the
        // controls' cleared-state event (A3) cannot resurrect it.
        // Review-10 A-L4: clear player 0's state but keep the
        // real active mask — mask 0 also wiped player 1+.
        if ([GPInputGate gpIsEstablished]) { // Review-14 A-F1
            LiSendMultiControllerEvent(0, [self getActiveGamepadMask], 0, 0, 0, 0, 0, 0, 0);
        }
    }
}

-(void) gpNoteOnScreenControls:(OnScreenControls*)osc
                        layout:(NSInteger)layout
                         level:(NSInteger)level
{
    _osc = osc;
    _gpOscLayout = MIN(MAX(layout, 0), 1);
    _gpOscLevel = level;
}

-(void) initAutoOnScreenControlMode:(OnScreenControls*)osc
{
    _osc = osc;
    _gpOscAutoMode = YES;

    [self updateAutoOnScreenControlMode];
}

-(void) gpSetOscAutoMode:(BOOL)autoMode
{
    _gpOscAutoMode = autoMode;
}

-(Controller*) assignController:(GCController*)controller {
    // Review-10 A-L1: a pad that already holds a slot must not
    // be assigned a second one (connect/promotion re-entry) —
    // return its existing Controller instead.
    for (Controller* assigned in [_controllers allValues]) {
        if (assigned.gamepad == controller) {
            return assigned;
        }
    }
    // Review-25: single-controller mode has exactly one
    // player slot. Extra pads used to take slots 1-3 while
    // the active mask stayed 0x1 and updateFinished: mapped
    // every pad to player 0 — arrival/touch/battery went
    // out under slots outside the mask, and each pad's
    // full-state event overwrote the other's held input on
    // player 0. Unassigned pads register no callbacks and
    // are promoted when the slot frees (disconnect path),
    // exactly like a fifth pad in multi-controller mode.
    int gpSlotLimit = _multiController ? 4 : 1;
    for (int i = 0; i < gpSlotLimit; i++) {
        if (!(_controllerNumbers & (1 << i))) {
            _controllerNumbers |= (1 << i);
            controller.playerIndex = i;
            
            Controller* limeController = [[Controller alloc] init];
            limeController.playerIndex = i;
            limeController.supportedEmulationFlags = EMULATING_SPECIAL | EMULATING_SELECT;
            limeController.gamepad = controller;

            // If this is player 0, it shares state with the OSC.
            // Review-3 A2: only player 0 — merging a later player
            // stole the OSC merge from player 0 (and broke the
            // disconnect assert).
            if (i == 0) {
                limeController.mergedWithController = _oscController;
                _oscController.mergedWithController = limeController;
            }
            
            if (@available(iOS 13.0, tvOS 13.0, *)) {
                if (controller.extendedGamepad != nil &&
                    controller.extendedGamepad.buttonOptions != nil) {
                    // Disable select button emulation since we have a physical select button
                    limeController.supportedEmulationFlags &= ~EMULATING_SELECT;
                }
            }
            
            if (@available(iOS 14.0, tvOS 14.0, *)) {
                if (controller.extendedGamepad != nil &&
                    controller.extendedGamepad.buttonHome != nil) {
                    // Disable special button emulation since we have a physical special button
                    limeController.supportedEmulationFlags &= ~EMULATING_SPECIAL;
                }
            }
            
            // Prepare controller haptics for use
            [self initializeControllerHaptics:limeController];

            [_controllers setObject:limeController forKey:[NSNumber numberWithInteger:controller.playerIndex]];
            [self gpSampleGamepadState:limeController]; // Review-13 A1
            
            Log(LOG_I, @"Assigning controller index: %d", i);
            return limeController;
        }
    }
    
    return nil;
}

-(Controller*) getOscController {
    return _oscController;
}

+(bool) isSupportedGamepad:(GCController*) controller {
    return controller.extendedGamepad != nil;
}

#pragma clang diagnostic pop

+(int) getGamepadCount {
    int count = 0;
    
    for (GCController* controller in [GCController controllers]) {
        if ([ControllerSupport isSupportedGamepad:controller]) {
            count++;
        }
    }
    
    return count;
}

+(int) getConnectedGamepadMask:(StreamConfiguration*)streamConfig {
    int mask = 0;
    
    if (streamConfig.multiController) {
        int i = 0;
        for (GCController* controller in [GCController controllers]) {
            // Review-4 A-L2: players are 0-3; a fifth pad must
            // not set a bit outside the gamepad mask.
            if ([ControllerSupport isSupportedGamepad:controller] && i < 4) {
                mask |= 1 << i++;
            }
        }
    }
    else {
        // Some games don't deal with having controller reconnected
        // properly so always report controller 1 if not in MC mode
        mask = 0x1;
    }
    
    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings* settings = [dataMan getSettings];
    OnScreenControlsLevel level = (OnScreenControlsLevel)[settings.onscreenControls integerValue];
    
    // Even if no gamepads are present, we will always count one if OSC is enabled,
    // or it's set to auto and no keyboard or mouse is present. Absolute touch mode
    // disables the OSC.
    if (level != OnScreenControlsLevelOff && (![ControllerSupport hasKeyboardOrMouse] || level != OnScreenControlsLevelAuto) && !settings.absoluteTouchMode) {
        mask |= 0x1;
    }

    return mask & 0xF; // Review-4 A-L2: players 0-3 only
}

-(NSUInteger) getConnectedGamepadCount
{
    return _controllers.count;
}

-(id) initWithConfig:(StreamConfiguration*)streamConfig delegate:(id<ControllerSupportDelegate>)delegate
{
    self = [super init];
    
    _controllerStreamLock = [[NSLock alloc] init];
    _controllers = [[NSMutableDictionary alloc] init];
    _controllerNumbers = 0;
    _multiController = streamConfig.multiController;
    _swapABXYButtons = streamConfig.swapABXYButtons;
    _delegate = delegate;

    _oscController = [[Controller alloc] init];
    _oscController.playerIndex = 0;
    // Review-13 A2: this stream owns the held-key set from
    // here; a previous stream's late cleanup must not release
    // keys this stream is about to replay (restart swap).
    [KeyboardSupport gpClaimHeldKeys:self];
    [GPInputGate gpClaimOwner:self]; // Review-14 A-F1/F2

    DataManager* dataMan = [[DataManager alloc] init];
    TemporarySettings* gpSettings = [dataMan getSettings];
    // Review-3 A10: absolute touch mode forces the OSC off, so it
    // must not count as enabled here either.
    _oscEnabled = (OnScreenControlsLevel)[gpSettings.onscreenControls integerValue] != OnScreenControlsLevelOff
        && !gpSettings.absoluteTouchMode;
    
    Log(LOG_I, @"Number of supported controllers connected: %d", [ControllerSupport getGamepadCount]);
    Log(LOG_I, @"Multi-controller: %d", _multiController);
    
    for (GCController* controller in [GCController controllers]) {
        if ([ControllerSupport isSupportedGamepad:controller]) {
            // Review-9 A-M1: only register callbacks when a
            // player slot was actually assigned (as the
            // connect observer already does). A fifth pad
            // registered without a slot sent events with no
            // Controller behind them. It is promoted when a
            // slot frees (disconnect path).
            if ([self assignController:controller] != nil) {
                [self registerControllerCallbacks:controller];
            }

            // Note: We cannot report controller arrival to the host here,
            // because the connection has not been established yet.
        }
    }
    
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        for (GCMouse* mouse in [GCMouse mice]) {
            [self registerMouseCallbacks:mouse];
        }
    }
    
    __weak typeof(self) gpWeakObserverSelf1 = self; // Audit M6
    _controllerConnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        __strong typeof(gpWeakObserverSelf1) self = gpWeakObserverSelf1;
        if (self == nil) { return; }
        Log(LOG_I, @"Controller connected!");
        // Review-24: a superseded stream's observers stay
        // registered until its cleanup, which can run after
        // the new stream claimed the gate. Acting here
        // re-registered handlers over the new stream's,
        // announced arrivals into its session and released
        // its held keys — the new owner's observer handles
        // the same notification.
        if (![GPInputGate gpIsOwner:self]) {
            return;
        }
        
        GCController* controller = note.object;
        
        if (![ControllerSupport isSupportedGamepad:controller]) {
            // Ignore micro gamepads and motion controllers
            return;
        }
        // Review-32: modal-lag refresh before sampling /
        // arrival / held-state send — a pad joining with
        // buttons held must not send them behind a
        // just-presented panel, nor have its held state
        // swallowed as suspended after a dismissal the
        // timer has not seen yet (no valueChanged fires
        // for a state that simply stays held).
        [GPInputGate gpRefreshModalSuspension];

        Controller* limeController = [self assignController:controller];
        if (limeController) {
            // Register callbacks on the new controller
            [self registerControllerCallbacks:controller];
            
            // Report the controller arrival to the host if we're connected
            // Review-11 A-L2: then send the held state — buttons/
            // sticks pressed before arrival were accumulated but
            // never sent, and no valueChanged fires for a state
            // that simply stays held.
            if ([self reportControllerArrival:limeController]) {
                [self updateFinished:limeController];
            }
            
            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];
            
            // Notify the delegate
            [self->_delegate gamepadPresenceChanged];
        }
    }];
    __weak typeof(self) gpWeakObserverSelf2 = self; // Audit M6
    _controllerDisconnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCControllerDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        __strong typeof(gpWeakObserverSelf2) self = gpWeakObserverSelf2;
        if (self == nil) { return; }
        Log(LOG_I, @"Controller disconnected!");
        // Review-24: a superseded stream's observers stay
        // registered until its cleanup, which can run after
        // the new stream claimed the gate. Acting here
        // re-registered handlers over the new stream's,
        // announced arrivals into its session and released
        // its held keys — the new owner's observer handles
        // the same notification.
        if (![GPInputGate gpIsOwner:self]) {
            return;
        }
        
        GCController* controller = note.object;
        
        if (![ControllerSupport isSupportedGamepad:controller]) {
            // Ignore micro gamepads and motion controllers
            return;
        }
        
        [self unregisterControllerCallbacks:controller];
        Log(LOG_I, @"Unassigning controller index: %ld", (long)controller.playerIndex);

        // Review-4 A-L2: only a verified slot may be torn down —
        // playerIndex is -1 for an unassigned pad, and a stale
        // disconnect must not evict (or free the slot of) the
        // different pad now holding that index.
        Controller* limeController = nil;
        if (controller.playerIndex >= 0 && controller.playerIndex < 4) {
            Controller* candidate = [self->_controllers objectForKey:[NSNumber numberWithInteger:controller.playerIndex]];
            if (candidate != nil && candidate.gamepad == controller) {
                limeController = candidate;
                self->_controllerNumbers &= ~(1 << controller.playerIndex);
            }
        }
        if (limeController) {
            [self gpBumpPausedGenerationForPad:controller]; // Review-15 A4: this pad only
            // Review-32: disconnect is not a combo break.
            // The disarm latch survives zeroing/unmerge/
            // promotion/OSC-announce below (its baseline
            // resets to whatever remains held); clearing
            // it here let a still-held merged OSC combo
            // exit on the zeroed event itself.
            self->_gpQuitDisconnectInProgress = YES;
            [self gpSyntheticStartRemove:limeController];
            // Stop haptics on this controller
            [self cleanupControllerHaptics:limeController];
            
            // Stop motion reports on this controller
            [self cleanupControllerMotion:limeController];
            
            // Stop battery reports on this controller
            [self cleanupControllerBattery:limeController];

            // Review-12 A-L2: touchpad UP before the zeroed event.
            [self gpReleaseTouchpads:limeController];

            // Review-3 A4: zero the disconnected pad's state so the
            // final event cannot leave a button/stick stuck. The
            // merge is dropped AFTER that event, so a merged OSC's
            // live state is still what player 1 reports.
            limeController.lastButtonFlags = 0;
            limeController.physicalButtonFlags = 0; // Review-11 A-L4
            limeController.emulatingButtonFlags = 0;
            [self updateTriggers:limeController left:0 right:0];
            [self updateLeftStick:limeController x:0 y:0];
            [self updateRightStick:limeController x:0 y:0];

            // Inform the server of the updated active gamepads before removing this controller
            [self updateFinished:limeController];

            // Disassociate this controller from any controllers merged with it
            if (limeController.mergedWithController) {
                assert(limeController.mergedWithController.mergedWithController == limeController);
                limeController.mergedWithController.mergedWithController = nil;
                limeController.mergedWithController = nil;
            }
            [self->_controllers removeObjectForKey:[NSNumber numberWithInteger:controller.playerIndex]];

            // Review-9 A-M1: a slot just freed — promote a
            // supported pad that had none (e.g. a fifth pad
            // present at init, never registered) into it.
            for (GCController* candidate in [GCController controllers]) {
                if (candidate == controller
                    || ![ControllerSupport isSupportedGamepad:candidate]) {
                    continue;
                }
                BOOL alreadyAssigned = NO;
                for (Controller* assigned in [self->_controllers allValues]) {
                    if (assigned.gamepad == candidate) {
                        alreadyAssigned = YES;
                        break;
                    }
                }
                if (alreadyAssigned) {
                    continue;
                }
                Controller* promoted = [self assignController:candidate];
                if (promoted != nil) {
                    [self registerControllerCallbacks:candidate];
                    // Review-11 A-L2: held state after arrival (see connect).
                    if ([self reportControllerArrival:promoted]) {
                        [self updateFinished:promoted];
                    }
                }
                break;
            }

            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];

            // Review-4 A-M2: player 0 is free now — if the OSC
            // is enabled but never announced (a physical pad held
            // the slot), announce it so the host keeps a gamepad.
            if (self->_oscEnabled
                && [self->_controllers objectForKey:@0] == nil) {
                // Review-11 A-L2: held OSC state after arrival.
                if ([self reportControllerArrival:self->_oscController]) {
                    [self updateFinished:self->_oscController];
                }
            }
            self->_gpQuitDisconnectInProgress = NO;

            // Notify the delegate
            [self->_delegate gamepadPresenceChanged];
        }
    }];

    if (@available(iOS 14.0, tvOS 14.0, *)) {
        __weak typeof(self) gpWeakObserverSelf3 = self; // Audit M6
        _mouseConnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCMouseDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            __strong typeof(gpWeakObserverSelf3) self = gpWeakObserverSelf3;
            if (self == nil) { return; }
            Log(LOG_I, @"Mouse connected!");
            // Review-24: superseded stream's observer — see
            // the controller-connect guard above.
            if (![GPInputGate gpIsOwner:self]) {
                return;
            }
            
            GCMouse* mouse = note.object;
            
            // Register for mouse events
            [self registerMouseCallbacks: mouse];

            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];
            // Review-30: settled-state re-evaluation, as the
            // keyboard disconnect path (Review-27) — inside
            // the notification the system's mouse list can
            // lag the change, leaving Auto OSC wrong.
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([GPInputGate gpIsOwner:self]) {
                    [self updateAutoOnScreenControlMode];
                    [self->_delegate mousePresenceChanged];
                }
            });
            
            // Notify the delegate
            [self->_delegate mousePresenceChanged];
        }];
        __weak typeof(self) gpWeakObserverSelf4 = self; // Audit M6
        _mouseDisconnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCMouseDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            __strong typeof(gpWeakObserverSelf4) self = gpWeakObserverSelf4;
            if (self == nil) { return; }
            Log(LOG_I, @"Mouse disconnected!");
            // Review-24: superseded stream's observer — see
            // the controller-connect guard above.
            if (![GPInputGate gpIsOwner:self]) {
                return;
            }
            
            GCMouse* mouse = note.object;
            
            // Unregister for mouse events
            [self unregisterMouseCallbacks: mouse];

            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];
            // Review-30: settled-state re-evaluation (see
            // mouse connect above) — GCMouse.mice can still
            // name the departing mouse here, so Auto OSC
            // stayed hidden with nothing re-running it.
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([GPInputGate gpIsOwner:self]) {
                    [self updateAutoOnScreenControlMode];
                    [self->_delegate mousePresenceChanged];
                }
            });
            
            // Notify the delegate
            [self->_delegate mousePresenceChanged];
        }];
        // Review-15 A6: keyboards that connect during this
        // stream (one already present at init is untracked —
        // the coalesced check on disconnect covers it).
        _gpConnectedKeyboards = [NSMutableSet set];
        __weak typeof(self) gpWeakObserverSelf5 = self; // Audit M6
        _keyboardConnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCKeyboardDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            __strong typeof(gpWeakObserverSelf5) self = gpWeakObserverSelf5;
            if (self == nil) { return; }
            Log(LOG_I, @"Keyboard connected!");
            // Review-24: superseded stream's observer — see
            // the controller-connect guard above.
            if (![GPInputGate gpIsOwner:self]) {
                return;
            }
            // Review-32: modal-lag refresh before the
            // held-key reconcile below — keys held on the
            // joining keyboard must not press behind a
            // just-presented panel, nor be dropped as
            // suspended after a dismissal the timer has
            // not seen yet.
            [GPInputGate gpRefreshModalSuspension];
            if (note.object != nil) {
                [self->_gpConnectedKeyboards addObject:note.object];
            }
            // Review-15 A2: no replay here. Replaying ALL
            // held input on a keyboard connect re-pressed
            // everything. Review-30: instead reconcile
            // against the coalesced keyboard's sampled state
            // a runloop later (settled): keys already held
            // on the joining keyboard press, tracked keys no
            // keyboard still holds release.
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([GPInputGate gpIsOwner:self]) {
                    // Review-32: refresh again in the
                    // runloop gap — the panel may have
                    // presented/dismissed since the
                    // notification itself.
                    [GPInputGate gpRefreshModalSuspension];
                    [KeyboardSupport gpReconcileHeldKeys];
                    [self updateAutoOnScreenControlMode];
                }
            });
            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];
        }];
        __weak typeof(self) gpWeakObserverSelf6 = self; // Audit M6
        _keyboardDisconnectObserver = [[NSNotificationCenter defaultCenter] addObserverForName:GCKeyboardDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            __strong typeof(gpWeakObserverSelf6) self = gpWeakObserverSelf6;
            if (self == nil) { return; }
            Log(LOG_I, @"Keyboard disconnected!");
            // Review-24: superseded stream's observer — see
            // the controller-connect guard above.
            if (![GPInputGate gpIsOwner:self]) {
                return;
            }
            // Review-15 A6: per-keyboard scope. UIPress events
            // carry no device identity, so held physical keys
            // cannot be attributed to one keyboard; releasing
            // them when ANY keyboard disconnects dropped keys
            // still held on another. Only the last keyboard
            // leaving releases (Review-13 A2: its held keys
            // would otherwise stick and replay next stream).
            if (note.object != nil) {
                [self->_gpConnectedKeyboards removeObject:note.object];
            }
            // Checked a runloop later, when the system's own
            // keyboard state has settled (coalescedKeyboard can
            // still name the departing keyboard inside its own
            // disconnect notification). A reconnect in between
            // re-populates the set and suppresses the release.
            dispatch_async(dispatch_get_main_queue(), ^{
                // Review-24: superseded in the runloop gap —
                // the held keys are the new stream's now.
                if (![GPInputGate gpIsOwner:self]) {
                    return;
                }
                if (self->_gpConnectedKeyboards.count == 0
                    && GCKeyboard.coalescedKeyboard == nil) {
                    [KeyboardSupport gpReleaseHeldKeys];
                } else {
                    // Review-30: another keyboard remains —
                    // keys held only on the departing one
                    // would stick (only the LAST disconnect
                    // released). Sample the remaining
                    // coalesced state and release the stale.
                    [KeyboardSupport gpReconcileHeldKeys];
                }
                // Review-27: re-evaluate Auto now the state has
                // settled. The synchronous call below ran while
                // coalescedKeyboard could still name the
                // departing keyboard, so hasKeyboardOrMouse
                // stayed true, the OSC stayed hidden, and
                // nothing ever re-ran the evaluation.
                [self updateAutoOnScreenControlMode];
            });
            // Re-evaluate the on-screen control mode
            [self updateAutoOnScreenControlMode];
        }];
    }
    
    return self;
}

-(void) connectionEstablished
{
    // Review-25: a superseded stream's late establishment
    // must not run against the new session — the gate's
    // own set was owner-guarded, but the arrival resets /
    // re-reports and held-state sends below were not, so
    // the old instance re-announced its pads (and OSC)
    // into the new host session.
    if (![GPInputGate gpIsOwner:self]
        || [GPInputGate gpIsTeardownSuppressed]) { // Review-31
        return;
    }
    _gpConnectionEstablished = YES;
    // Review-30: a quit combo already held as the stream
    // connects must break before it can exit; and sample
    // the coalesced keyboard so keys held through the
    // connect (no press event) are not lost.
    for (Controller* controller in [_controllers allValues]) {
        [self gpQuitRecordDisarm:controller];
    }
    if (_oscController != nil) {
        [self gpQuitRecordDisarm:_oscController];
    }
    [GPInputGate gpSetEstablished:YES owner:self]; // Review-14 A-F1: replays held mouse/keys
    [KeyboardSupport gpReconcileHeldKeys]; // Review-30
    // Review-9 A-M2: this connection is a new host session
    // (restart swap / reconnect), so every arrival must be
    // reported to it afresh — a reportedArrival latched
    // against the previous connection must not suppress it.
    // Battery polling restarts inside reportControllerArrival:
    // (initializeControllerBattery: replaces the old timer).
    _oscController.reportedArrival = NO;
    for (Controller* controller in [_controllers allValues]) {
        controller.reportedArrival = NO;
        // Review-13 A3: touchpad contexts must re-zero before
        // re-arrival. A touch held stationary across the
        // reconnect compared equal to the stale context and
        // synced as MOVE (no DOWN ever reached the new host);
        // one released while disconnected synced as UP with
        // no preceding DOWN.
        controller.primaryTouch = (controller_touch_context_t){0, 0, NO}; // Review-27
        controller.secondaryTouch = (controller_touch_context_t){0, 0, NO}; // Review-27
        [self gpSampleGamepadState:controller]; // Review-13 A1
        // Review-11 A-L2: state held across the (re)connect —
        // accumulated while arrival was gated — goes out now,
        // not whenever the user next moves something.
        if ([self reportControllerArrival:controller]) {
            [self updateFinished:controller];
        }
    }

    // GameParks: report the on-screen controller's arrival too, so the
    // host creates the virtual gamepad the moment the stream connects
    // instead of waiting for the user's first touch (the OSC is not in
    // _controllers, so the loop above never covers it). Games that look
    // for a controller only once at launch (GTA Vice City, Cricket 07)
    // otherwise start before the gamepad exists and never see it.
    // Review-4 A-M2: unless a physical pad already owns player 0 —
    // then the OSC stays unannounced (reportedArrival NO) and
    // announces if that pad disconnects.
    if (_oscEnabled && _oscController != nil
        && [_controllers objectForKey:@0] == nil) {
        // Review-11 A-L2: held OSC state after arrival.
        if ([self reportControllerArrival:_oscController]) {
            [self updateFinished:_oscController];
        }
    }

    // Review-14 A-F1/F2: held mouse buttons/keys (every source)
    // were replayed by the gate when it was set established.
}

// Review-3 A10: keep _oscEnabled in step with the level actually
// applied (panel toggle / settings re-apply), not just the level
// at init. Enabling reports the OSC's arrival; disabling sends a
// final zeroed event with the OSC out of the active mask (in
// multi-controller mode; single-controller mask is always 1).
-(void) gpSetOscEnabled:(BOOL)enabled
{
    // Review-26: owner only (see updateAutoOnScreenControlMode).
    if (![GPInputGate gpIsOwner:self]) {
        return;
    }
    if (enabled) {
        _oscEnabled = YES;
        // Review-4 A-M2: with a physical pad on player 0 the OSC
        // arrival is skipped (reportedArrival stays NO; the
        // central guard in reportControllerArrival: also covers
        // the updateFinished: below, whose merged event is still
        // wanted so OSC input reaches the host).
        if ([_controllers objectForKey:@0] == nil) {
            [self reportControllerArrival:_oscController];
        }
        [self updateFinished:_oscController];
    }
    else if (_oscEnabled) {
        _oscEnabled = NO;
        [self gpStopPhoneRumble]; // Safe-B
        // Review-24: as in updateAutoOnScreenControlMode —
        // re-enabling must re-announce, not early-return on
        // a latched reportedArrival.
        _oscController.reportedArrival = NO;
        _oscController.lastButtonFlags = 0;
        _oscController.physicalButtonFlags = 0; // Review-11 A-L4
        _oscController.emulatingButtonFlags = 0;
        [self updateTriggers:_oscController left:0 right:0];
        [self updateLeftStick:_oscController x:0 y:0];
        [self updateRightStick:_oscController x:0 y:0];
        [self updateFinished:_oscController];
    }
}

// Audit M6: backstop if cleanup never ran — observers
// are weak-capturing now, so dealloc is reachable.
- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:_controllerConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_controllerDisconnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_mouseConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_mouseDisconnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_keyboardConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_keyboardDisconnectObserver];
}

-(void) cleanup
{
    // Review-31: suppress replay/flush from here on
    // (backstop — StreamFrame suppresses before the
    // pre-teardown resume; releases below still send).
    [GPInputGate gpSetTeardownSuppressed:YES owner:self];
    _gpQuitHoldGeneration += 1; // Review-30: no exit after teardown
    _gpQuitHoldController = nil;
    @synchronized (self) {
        [_gpQuitDisarmBySlot removeAllObjects];
    }
    for (Controller *controller in [self gpSyntheticStartTakeAll]) {
        [self clearButtonFlag:controller flags:PLAY_FLAG];
    }
    [self gpRetireAllPausedPresses]; // Review-15 A4: retire every pad
    // Review-22 A4: held keys release AFTER the mouse
    // unregister below — reverse of the establishment replay
    // (keys down, then mouse down; mouse up, then keys up),
    // so a held Ctrl+click does not lose Ctrl first. Still
    // before the gate closes at the end of cleanup.
    // Review-17 A1: the gate is NOT closed here. Closing it
    // first suppressed the releases below — gpReleaseTouchpads:
    // requires the gate established, and the mouse release in
    // unregisterMouseCallbacks: sends only while established
    // (closing also clears the sent set) — so a touchpad touch
    // or mouse button held at cleanup stayed down on the host.
    // The gate closes at the end of cleanup, after both.
    [[NSNotificationCenter defaultCenter] removeObserver:_controllerConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_controllerDisconnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_mouseConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_mouseDisconnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_keyboardConnectObserver];
    [[NSNotificationCenter defaultCenter] removeObserver:_keyboardDisconnectObserver];
    
    _controllerConnectObserver = nil;
    _controllerDisconnectObserver = nil;
    _mouseConnectObserver = nil;
    _mouseDisconnectObserver = nil;
    _keyboardConnectObserver = nil;
    _keyboardDisconnectObserver = nil;
    
    _controllerNumbers = 0;
    _delegate = nil;
    _osc = nil;

    for (Controller* controller in [_controllers allValues]) {
        [self gpReleaseTouchpads:controller]; // Review-12 A-L2
        [self cleanupControllerHaptics:controller];
        [self cleanupControllerMotion:controller];
        [self cleanupControllerBattery:controller];
        // Review-4 A-M3: drop merges explicitly (weak now, but
        // no stale merge may outlive cleanup).
        controller.mergedWithController = nil;
    }
    _oscController.mergedWithController = nil;
    [self gpStopPhoneRumble]; // Safe-B: no vibration past teardown
    // Review-7: unregister only the pads/mice THIS instance
    // registered. The old cleanup walked every GCController and
    // GCMouse in the system; during a stream-restart swap the old
    // and new stream screens (and their ControllerSupports)
    // coexist briefly, so a late old cleanup could wipe the new
    // stream's physical pad/mouse handlers.
    [_controllers removeAllObjects];

    for (GCController* controller in [_registeredGamepads copy]) {
        [self unregisterControllerCallbacks:controller];
    }

    // Review-24: cleanup unwinds parked toolbar releases
    // itself below; do not let the mouse unregister flush
    // them ahead of the physical keys.
    [GPInputGate gpClearPendingKeyReleasesForOwner:self];
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        for (GCMouse* mouse in [_registeredMice copy]) {
            [self unregisterMouseCallbacks:mouse];
        }
    }

    // Review-13 A2 + Review-22 A4: release + clear held keys
    // this stream owns (ownership-guarded: a restart swap's
    // new stream has already claimed the set, and its keys
    // must not be released by this late cleanup), after the
    // mouse release above and before the gate closes.
    // Review-23 L2: toolbar keys release here — after the
    // mouse unregister above (and after StreamView's own
    // indirect/X1/relative/absolute mouse teardown, which
    // runs before cleanup) and before the gate closes
    // below, so a held Ctrl+click unwinds mouse-first.
    // StreamView's gpTeardown no longer releases them early.
    // Review-24: physical + toolbar unwind as ONE release
    // in global reverse press order — source-by-source
    // dropped whichever modifier happened to be in the
    // first-released source, press order be damned. (A
    // superseded stream finds both already gone: the new
    // claim took the physical set and dropped the toolbar
    // toggles.)
    NSMutableArray<NSString *> *gpKeySources = [NSMutableArray array];
    if ([KeyboardSupport gpClearHeldKeysIfOwnedBy:self]) {
        [gpKeySources addObject:@"physical"];
    }
    [gpKeySources addObjectsFromArray:
        [GPInputGate gpToolbarKeySourcesForOwner:self]];
    // Review-25: a typed/paste keystroke in flight at
    // cleanup (down sent, up sleeping on the key queue)
    // unwinds here too, in press order — otherwise it
    // stayed recorded as held and replayed into the next
    // session. Owner only: a superseded stream's cleanup
    // must not release the new stream's live keystroke
    // under the shared typed sources (its own were dropped
    // at the new claim).
    if ([GPInputGate gpIsOwner:self]) {
        [gpKeySources addObject:@"typed"];
        [gpKeySources addObject:@"typed-modifier"];
    }
    [GPInputGate gpReleaseKeySources:gpKeySources];

    // Review-17 A1: close the gate last, after the touchpad
    // release and mouse unregister above have sent their
    // releases. Restart-safe: a new stream claims the gate in
    // init (established NO) and re-registers every mouse
    // synchronously, so a late cleanup from the old stream
    // sends nothing — gpReleaseTouchpads: checks gate
    // ownership, unregisterMouseCallbacks: checks the mouse's
    // associated owner — and this owner-guarded close cannot
    // shut the new stream's gate.
    [GPInputGate gpSetEstablished:NO owner:self]; // Review-14 A-F1 (owner-guarded)
    _gpConnectionEstablished = NO;
}

@end
