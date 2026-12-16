//
//  OnScreenControls.h
//  Moonlight
//
//  Created by Diego Waxemberg on 12/28/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class ControllerSupport;
@class StreamConfiguration;

@interface OnScreenControls : NSObject

typedef NS_ENUM(NSInteger, OnScreenControlsLevel) {
    OnScreenControlsLevelOff,
    OnScreenControlsLevelAuto,
    OnScreenControlsLevelSimple,
    OnScreenControlsLevelFull,
    
    // Internal levels selected by ControllerSupport
    OnScreenControlsLevelAutoGCGamepad,
    OnScreenControlsLevelAutoGCExtendedGamepad,
    OnScreenControlsLevelAutoGCExtendedGamepadWithStickButtons
};

- (id) initWithView:(UIView*)view controllerSup:(ControllerSupport*)controllerSupport streamConfig:(StreamConfiguration*)streamConfig;
- (BOOL) handleTouchDownEvent:(NSSet*)touches;
- (BOOL) handleTouchUpEvent:(NSSet*)touches;
// GameParks v2.28: release path for cancelled touches (no tap pulse).
- (BOOL) handleTouchCancelledEvent:(NSSet*)touches;
- (BOOL) handleTouchMovedEvent:(NSSet*)touches;
// Review-3 A11: touches in the set not claimed by the controls.
- (NSSet*) gpUnclaimedTouches:(NSSet*)touches;
// Review-4 A-M4: every touch the controls currently claim
// (button/stick slots plus parked dead touches).
- (NSSet*) gpClaimedTouches;
- (void) setLevel:(OnScreenControlsLevel)level;
- (OnScreenControlsLevel) getLevel;
// GameParks: recompute the control layout from the view's current
// frame (the frame captured at init may predate a rotation).
- (void) refreshLayout;
// GameParks v2.18: the Full layout's arrangement — 0 = the layout
// GameParks has always shipped (called PS5 in the app), 1 = the
// Xbox arrangement (left stick high, D-pad below it, the ABXY
// cluster high on the right). Only the centres move; the same
// centres drive the touch handling.
- (void) setControllerLayout:(NSInteger)layout;
// GameParks v2.59: controller opacity percent (20-100).
// 70 = the shipped look; below fades, above strengthens the
// translucent artwork by compositing a second copy under it.
- (void) setControlsOpacityPercent:(CGFloat)percent;
// GameParks v2.59: controller size percent (70-130, 100 =
// shipped layout), scaled around each control's centre.
- (void) setControlsSizePercent:(CGFloat)percent;
- (void) show;
// Review-13 A6: retire pending LS/RS pulse timers (teardown).
// Review-32: also restores the stick pulse visual
// (artwork/ring/scale) the retired timer would have.
- (void) gpInvalidatePulseTimers;

// GameParks v2.60: controller position editor. Saved offsets
// are fractions of the control area, per arrangement bucket
// (Full/Simple x PS5/Xbox), in UserDefaults under
// "GPControllerPositions.v1.<bucket>". They shift the same
// centres + layer frames the draw and touch code read, so
// hit-testing follows the moved artwork exactly, at any
// opacity/size slider value. Editing works on a working
// copy: Save persists every bucket touched, Cancel drops
// it and the caller reloads (gpReloadPositions) to restore.
+ (nonnull instancetype) gpPreviewControlsWithView:(nonnull UIView*)view swapABXY:(BOOL)swapABXY NS_SWIFT_NAME(gpPreviewControls(view:swapABXY:));
// Safe-B: per-game touch controls. When set (the per-game
// sheet's position editor), position offsets read/write
// that game's entry in "GPPerGameTouchPositionsV1"
// instead of the global buckets. In-stream (nil here),
// the transient "GPActiveStreamPositions" the launch
// published wins per bucket over the global positions,
// and an editor Save with a per-game override running
// ("GPActiveStreamAppKey") writes that game's positions
// — never the globals. Absent all of that, positions
// behave exactly as v2.60/v2.62 shipped.
- (void) gpSetPositionsAppKey:(NSString* _Nullable)appKey;
- (void) gpSetLevelRaw:(NSInteger)level;
- (NSInteger) gpLevelRaw;
- (void) gpBeginPositionEditing;
- (void) gpEndPositionEditingSave:(BOOL)save NS_SWIFT_NAME(gpEndPositionEditing(save:));
- (void) gpResetPositionEditing;
- (void) gpReloadPositions;
- (NSString* _Nullable) gpPositionGroupAtPoint:(CGPoint)point NS_SWIFT_NAME(gpPositionGroup(at:));
- (CGPoint) gpPositionGroupCenter:(NSString*)group NS_SWIFT_NAME(gpPositionGroupCenter(_:));
- (CGPoint) gpMovePositionGroup:(NSString*)group byDelta:(CGPoint)delta NS_SWIFT_NAME(gpMovePositionGroup(_:byDelta:));
@end
