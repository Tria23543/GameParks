//
//  HapticContext.m
//  Moonlight
//
//  Created by Cameron Gutman on 9/17/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "HapticContext.h"

@import CoreHaptics;
@import GameController;

@implementation HapticContext {
    GCControllerPlayerIndex _playerIndex;
    CHHapticEngine* _hapticEngine API_AVAILABLE(ios(13.0), tvos(14.0));
    id<CHHapticPatternPlayer> _hapticPlayer API_AVAILABLE(ios(13.0), tvos(14.0));
    BOOL _playing;
    // Review-23 L7: what to recreate the engine from when
    // it dies (stopped handler / failed start). The old
    // context nil-ed the engine and setMotorAmplitude:
    // returned forever — rumble never came back for the
    // life of the controller assignment.
    __weak GCController* _gamepad;
    GCHapticsLocality _locality;
    BOOL _cleanedUp;
    NSTimeInterval _lastRecreateAttempt;
    // Review-24: deferred recreate. Review-23 recreated
    // only on the next nonzero amplitude, throttled to
    // 1 s — but a host holding a steady rumble may send
    // that amplitude exactly once, so an engine that died
    // (or a first start that failed) inside the throttle
    // window, or after the last amplitude arrived, stayed
    // dead until the rumble value happened to change.
    // Remember the last nonzero amplitude and retry on a
    // timer until it lands, is zeroed, or cleanup runs.
    unsigned short _lastAmplitude;
    dispatch_block_t _deferredRecreate;
    NSUInteger _deferredGeneration;
    NSUInteger _deferredRetries;
}

// Review-24: schedule the deferred recreate/retry of the
// remembered amplitude. Caller holds @synchronized (self).
// One pending retry at a time; the generation retires it
// on cleanup / amplitude 0 / a newer schedule. Retries are
// capped so a permanently broken engine does not wake
// every second for the life of the assignment — the next
// amplitude from the host re-arms the budget.
-(void)gpScheduleDeferredRecreateLocked API_AVAILABLE(ios(14.0), tvos(14.0)) {
    if (_cleanedUp || _lastAmplitude == 0
        || _deferredRecreate != nil || _deferredRetries >= 5) {
        return;
    }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval delay = MAX(0.05, 1.05 - (now - _lastRecreateAttempt));
    NSUInteger generation = ++_deferredGeneration;
    __weak typeof(self) weakSelf = self;
    // dispatch_block_create so cleanup/zero can cancel it.
    dispatch_block_t work = dispatch_block_create(0, ^{
        HapticContext* me = weakSelf;
        if (me == nil) {
            return;
        }
        unsigned short amplitude;
        @synchronized (me) {
            if (me->_deferredGeneration != generation) {
                return; // retired (cleanup / zero / newer)
            }
            me->_deferredRecreate = nil;
            me->_deferredRetries += 1;
            amplitude = me->_lastAmplitude;
        }
        if (amplitude != 0) {
            [me setMotorAmplitude:amplitude];
        }
    });
    _deferredRecreate = work;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), work);
}

// Review-23 L7: (re)create + start the engine and install
// its handlers. Caller holds @synchronized (self) (or is
// init, before the context is published). Returns YES
// when a live engine exists afterwards.
-(BOOL)gpCreateEngineLocked API_AVAILABLE(ios(14.0), tvos(14.0)) {
    if (_hapticEngine != nil) {
        return YES;
    }
    GCController* gamepad = _gamepad;
    if (_cleanedUp || gamepad.haptics == nil
        || ![[gamepad.haptics supportedLocalities]
                containsObject:_locality]) {
        return NO;
    }
    _playerIndex = gamepad.playerIndex;
    CHHapticEngine* engine =
        [gamepad.haptics createEngineWithLocality:_locality];
    if (engine == nil) {
        return NO;
    }
    NSError* error;
    if (![engine startAndReturnError:&error]) {
        Log(LOG_W, @"Controller %d: Haptic engine failed to start: %@",
            _playerIndex, error);
        return NO;
    }
    _hapticEngine = engine;
    __weak typeof(self) weakSelf = self;
    // Review-28: weak engine in its own handlers. The
    // blocks are retained by the engine and captured it
    // strongly (identity compare / restart below), a cycle
    // that leaked every engine ever created — cleanup
    // nil-ing _hapticEngine could never deallocate it.
    __weak CHHapticEngine* weakEngine = engine;
    engine.stoppedHandler = ^(CHHapticEngineStoppedReason stoppedReason) {
        HapticContext* me = weakSelf;
        if (me == nil) {
            return;
        }
        Log(LOG_W, @"Controller %d: Haptic engine stopped: %p",
            me->_playerIndex, stoppedReason);
        @synchronized (me) { // Review-9 A-L8
            // Only the current engine's stop clears state —
            // a recreated engine must not be nil-ed by its
            // predecessor's late handler. The next nonzero
            // amplitude recreates (L7).
            if (me->_hapticEngine == weakEngine) {
                me->_hapticPlayer = nil;
                me->_hapticEngine = nil;
                me->_playing = NO;
                // Review-24: rumble was live when the engine
                // died — recreate deferred, without waiting
                // for the host to change the amplitude.
                [me gpScheduleDeferredRecreateLocked];
            }
        }
    };
    engine.resetHandler = ^{
        HapticContext* me = weakSelf;
        if (me == nil) {
            return;
        }
        Log(LOG_W, @"Controller %d: Haptic engine reset", me->_playerIndex);
        @synchronized (me) { // Review-9 A-L8
            // Review-28: strong local for the restart; if
            // the engine already deallocated (cleanup won),
            // weakEngine is nil and this is not current.
            CHHapticEngine* currentEngine = weakEngine;
            if (currentEngine == nil
                || me->_hapticEngine != currentEngine) {
                return;
            }
            me->_hapticPlayer = nil;
            me->_playing = NO;
            NSError* resetError;
            if (![currentEngine startAndReturnError:&resetError]) {
                // Dead after reset: drop it so the next
                // nonzero amplitude recreates (L7) instead
                // of playing into a stopped engine forever.
                me->_hapticEngine = nil;
                [me gpScheduleDeferredRecreateLocked]; // Review-24
            } else {
                // Review-25: the engine restarted but the
                // player was dropped above, and a host
                // holding a steady rumble may never resend
                // that amplitude — replay the remembered
                // one (deferred, so zero/cleanup can still
                // retire it) instead of staying silent.
                // The engine is already up, so no recreate
                // throttle applies to this replay.
                me->_deferredRetries = 0;
                me->_lastRecreateAttempt = 0;
                [me gpScheduleDeferredRecreateLocked];
            }
        }
    };
    return YES;
}

-(void)cleanup API_AVAILABLE(ios(14.0), tvos(14.0)) {
    // Review-9 A-L8: engine stopped/reset handlers run on
    // arbitrary queues and mutate the same ivars; serialize
    // every access under one lock.
    @synchronized (self) {
    _cleanedUp = YES; // Review-23 L7: never recreate after cleanup
    // Review-24: retire any deferred recreate.
    _deferredGeneration += 1;
    if (_deferredRecreate != nil) {
        dispatch_block_cancel(_deferredRecreate);
        _deferredRecreate = nil;
    }
    _lastAmplitude = 0;
    if (_hapticPlayer != nil) {
        [_hapticPlayer cancelAndReturnError:nil];
        _hapticPlayer = nil;
    }
    if (_hapticEngine != nil) {
        [_hapticEngine stopWithCompletionHandler:nil];
        _hapticEngine = nil;
    }
    _playing = NO; // Review-14 A-F10: cleanup left _playing latched
    }
}

-(void)setMotorAmplitude:(unsigned short)amplitude API_AVAILABLE(ios(14.0), tvos(14.0)) {
    @synchronized (self) { // Review-9 A-L8: see cleanup
    NSError* error;

    // Review-24: remember what the host wants, so a
    // deferred retry can land it without a fresh callback.
    // A host amplitude also re-arms the retry budget.
    if (amplitude != 0 && amplitude != _lastAmplitude) {
        _deferredRetries = 0;
    }
    _lastAmplitude = amplitude;
    if (amplitude == 0) {
        _deferredGeneration += 1;
        if (_deferredRecreate != nil) {
            dispatch_block_cancel(_deferredRecreate);
            _deferredRecreate = nil;
        }
        _deferredRetries = 0;
    }

    // Review-23 L7: recreate a dead engine on the next
    // nonzero amplitude (throttled — rumble callbacks can
    // arrive far faster than engine creation should be
    // retried when it keeps failing). Amplitude 0 needs
    // no engine.
    // Review-24: throttled / failed recreates are deferred,
    // not dropped — see gpScheduleDeferredRecreateLocked.
    if (_hapticEngine == nil) {
        if (amplitude == 0 || _cleanedUp) {
            return;
        }
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        if (now - _lastRecreateAttempt < 1.0) {
            [self gpScheduleDeferredRecreateLocked];
            return;
        }
        _lastRecreateAttempt = now;
        if (![self gpCreateEngineLocked]) {
            [self gpScheduleDeferredRecreateLocked];
            return;
        }
    }
    
    // Stop the effect entirely if the amplitude is 0
    if (amplitude == 0) {
        if (_playing) {
            [_hapticPlayer stopAtTime:0 error:&error];
            // Review-14 A-F10: a failed stop leaves the player in
            // an unknown state; drop it so the next nonzero
            // amplitude recreates and actually starts.
            if (error != nil) {
                [_hapticPlayer cancelAndReturnError:nil];
                _hapticPlayer = nil;
            }
            _playing = NO;
        }
        
        return;
    }

    if (_hapticPlayer == nil) {
        // We must initialize the intensity to 1.0f because the dynamic parameters are multiplied by this value before being applied
        CHHapticEventParameter* intensityParameter = [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f];
        CHHapticEvent* hapticEvent = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous parameters:[NSArray arrayWithObject:intensityParameter] relativeTime:0 duration:GCHapticDurationInfinite];
        CHHapticPattern* hapticPattern = [[CHHapticPattern alloc] initWithEvents:[NSArray arrayWithObject:hapticEvent] parameters:[[NSArray alloc] init] error:&error];
        if (error != nil) {
            Log(LOG_W, @"Controller %d: Haptic pattern creation failed: %@", _playerIndex, error);
            _lastRecreateAttempt = [NSDate timeIntervalSinceReferenceDate];
            [self gpScheduleDeferredRecreateLocked]; // Review-24
            return;
        }
        
        _hapticPlayer = [_hapticEngine createPlayerWithPattern:hapticPattern error:&error];
        if (error != nil) {
            Log(LOG_W, @"Controller %d: Haptic player creation failed: %@", _playerIndex, error);
            _hapticPlayer = nil;
            _playing = NO;
            // Review-24: same one-shot-amplitude trap as a
            // dead engine — retry deferred (throttled).
            _lastRecreateAttempt = [NSDate timeIntervalSinceReferenceDate];
            [self gpScheduleDeferredRecreateLocked];
            return;
        }
    }

    CHHapticDynamicParameter* intensityParameter = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl value:amplitude / 65535.0f relativeTime:0];
    // Audit IN-40: sharpness follows the motor — the
    // high-frequency (right) motor feels sharp, the
    // low-frequency (left) motor dull, triggers midway.
    float gpSharpness = 0.5f;
    if ([_locality isEqualToString:GCHapticsLocalityRightHandle]) {
        gpSharpness = 0.8f;
    } else if ([_locality isEqualToString:GCHapticsLocalityLeftHandle]) {
        gpSharpness = 0.2f;
    }
    CHHapticDynamicParameter* sharpnessParameter = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticSharpnessControl value:gpSharpness relativeTime:0];
    [_hapticPlayer sendParameters:@[intensityParameter, sharpnessParameter] atTime:CHHapticTimeImmediate error:&error];
    if (error != nil) {
        Log(LOG_W, @"Controller %d: Haptic player parameter update failed: %@", _playerIndex, error);
        // Review-14 A-F10: _playing may claim playing on a dead
        // player, so no later amplitude ever restarted it.
        [_hapticPlayer cancelAndReturnError:nil];
        _hapticPlayer = nil;
        _playing = NO;
        _lastRecreateAttempt = [NSDate timeIntervalSinceReferenceDate];
        [self gpScheduleDeferredRecreateLocked]; // Review-24
        return;
    }

    if (!_playing) {
        [_hapticPlayer startAtTime:0 error:&error];
        if (error != nil) {
            _hapticPlayer = nil;
            _playing = NO;
            Log(LOG_W, @"Controller %d: Haptic playback start failed: %@", _playerIndex, error);
            _lastRecreateAttempt = [NSDate timeIntervalSinceReferenceDate];
            [self gpScheduleDeferredRecreateLocked]; // Review-24
            return;
        }
        
        _playing = YES;
    }
    _deferredRetries = 0; // Review-24: landed — fresh budget
    }
}

-(id) initWithGamepad:(GCController*)gamepad locality:(GCHapticsLocality)locality API_AVAILABLE(ios(14.0), tvos(14.0)) {
    // Review-29: super init first — the early nil returns
    // below previously skipped it entirely.
    self = [super init];
    if (self == nil) {
        return nil;
    }
    if (gamepad.haptics == nil) {
        Log(LOG_W, @"Controller %d does not support haptics", gamepad.playerIndex);
        return nil;
    }

    if (![[gamepad.haptics supportedLocalities] containsObject:locality]) {
        // Audit IN-40: fall back to the default locality
        // instead of no rumble at all for that motor; only
        // a pad with no usable locality returns nil (a
        // static capability — contexts are recreated on
        // every assignment/reconnect, so nothing to retry).
        if ([[gamepad.haptics supportedLocalities]
                containsObject:GCHapticsLocalityDefault]) {
            Log(LOG_W, @"Controller %d: haptic locality %@ unsupported, using default", gamepad.playerIndex, locality);
            locality = GCHapticsLocalityDefault;
        } else {
            Log(LOG_W, @"Controller %d does not support haptic locality: %@", gamepad.playerIndex, locality);
            return nil;
        }
    }

    _playerIndex = gamepad.playerIndex;
    _gamepad = gamepad; // Review-23 L7
    _locality = locality;
    // Review-23 L7: a failed first start no longer returns
    // nil (which ControllerSupport stored and never
    // retried) — the context lives engine-less and the
    // next nonzero amplitude recreates.
    _lastRecreateAttempt = [NSDate timeIntervalSinceReferenceDate];
    [self gpCreateEngineLocked];

    return self;
}

+(HapticContext*) createContextForHighFreqMotor:(GCController*)gamepad {
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        return [[HapticContext alloc] initWithGamepad:gamepad locality:GCHapticsLocalityRightHandle];
    }
    else {
        return nil;
    }
}

+(HapticContext*) createContextForLowFreqMotor:(GCController*)gamepad {
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        return [[HapticContext alloc] initWithGamepad:gamepad locality:GCHapticsLocalityLeftHandle];
    }
    else {
        return nil;
    }
}

+(HapticContext*) createContextForLeftTrigger:(GCController*)gamepad {
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        return [[HapticContext alloc] initWithGamepad:gamepad locality:GCHapticsLocalityLeftTrigger];
    }
    else {
        return nil;
    }
}

+(HapticContext*) createContextForRightTrigger:(GCController*)gamepad {
    if (@available(iOS 14.0, tvOS 14.0, *)) {
        return [[HapticContext alloc] initWithGamepad:gamepad locality:GCHapticsLocalityRightTrigger];
    }
    else {
        return nil;
    }
}

@end
