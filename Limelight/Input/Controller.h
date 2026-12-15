//
//  Controller.h
//  Moonlight
//
//  Created by Cameron Gutman on 2/11/19.
//  Copyright © 2019 Moonlight Game Streaming Project. All rights reserved.
//

#import "HapticContext.h"

@import GameController;
@import CoreHaptics;

@interface Controller : NSObject

typedef struct {
    float lastX;
    float lastY;
    // Review-27: presence is explicit — a touch at the exact
    // centre is (0, 0), indistinguishable from no touch in
    // the axes alone, so (lastX || lastY) could neither
    // report its DOWN nor release it at teardown.
    BOOL active;
} controller_touch_context_t;

@property (nullable, nonatomic, retain) GCController* gamepad;
@property (nonatomic)                   int playerIndex;
@property (nonatomic)                   int lastButtonFlags;
// Review-11 A-L4: buttons physically held, before combo
// emulation rewrites lastButtonFlags. Recomputing the
// emulated state from this on every change makes combo
// formation/release order-independent and reasserts a
// partner still held when the combo breaks.
@property (nonatomic)                   int physicalButtonFlags;
@property (nonatomic)                   int emulatingButtonFlags;
@property (nonatomic)                   int supportedEmulationFlags;
@property (nonatomic)                   unsigned char lastLeftTrigger;
@property (nonatomic)                   unsigned char lastRightTrigger;
@property (nonatomic)                   short lastLeftStickX;
@property (nonatomic)                   short lastLeftStickY;
@property (nonatomic)                   short lastRightStickX;
@property (nonatomic)                   short lastRightStickY;

@property (nonatomic)                   controller_touch_context_t primaryTouch;
@property (nonatomic)                   controller_touch_context_t secondaryTouch;

@property (nonatomic)                   HapticContext* _Nullable lowFreqMotor;
@property (nonatomic)                   HapticContext* _Nullable highFreqMotor;
@property (nonatomic)                   HapticContext* _Nullable leftTriggerMotor;
@property (nonatomic)                   HapticContext* _Nullable rightTriggerMotor;

@property (nonatomic)                   NSTimer* _Nullable accelTimer;
@property (nonatomic)                   GCAcceleration lastAccelSample;
@property (nonatomic)                   NSTimer* _Nullable gyroTimer;
@property (nonatomic)                   GCRotationRate lastGyroSample;

@property (nonatomic)                   NSTimer* _Nullable batteryTimer;
@property (nonatomic)                   GCDeviceBatteryState lastBatteryState;
@property (nonatomic)                   float lastBatteryLevel;

@property (nonatomic)                   BOOL reportedArrival;
// Review-4 A-M3: weak — the owners are ControllerSupport's
// _controllers dictionary and its _oscController; a strong merge
// both ways was a retain cycle leaking both controllers.
@property (nonatomic, weak)             Controller* _Nullable mergedWithController;

@end
