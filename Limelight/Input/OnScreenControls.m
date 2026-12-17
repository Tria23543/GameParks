//
//  OnScreenControls.m
//  Moonlight
//
//  Created by Diego Waxemberg on 12/28/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "OnScreenControls.h"
#import "StreamView.h"
#import "ControllerSupport.h"
#import "Controller.h"
#include "Limelight.h"

@interface OnScreenControls ()
- (BOOL)handleTouchUpEvent:(NSSet*)touches cancelled:(BOOL)cancelled;
- (void)gpClaimSlot:(UITouch* __strong *)slot touch:(UITouch*)touch;
// v2.59 forward declarations (defined below, used above).
- (float)gpBaseOpacity;
- (float)gpEffectiveSizeScale;
- (void)gpApplyOpacity;
- (void)gpApplySizeTransforms;
- (NSArray<CALayer*>*)gpAllControlLayers;
- (BOOL)gpFrosted;
- (BOOL)gpLayer:(CALayer*)layer containsPoint:(CGPoint)point;
- (CGPoint)gpVisualCenterOfLayer:(CALayer*)layer;
- (void)gpClampGroupsToControlArea;
- (void)gpApplyPositionOffsets; // v2.60 position editor
- (void)gpTouchTrigger:(UITouch*)touch side:(int)side value:(int)value; // Audit IN-14
- (void)gpClearTouchTrigger:(UITouch*)touch;
- (int)gpAnalogTriggerValueForTouch:(UITouch*)touch layer:(CALayer*)layer;
@end

#define UPDATE_BUTTON(x, y) (buttonFlags = \
(y) ? (buttonFlags | (x)) : (buttonFlags & ~(x)))

@implementation OnScreenControls {
    CALayer* _aButton;
    CALayer* _bButton;
    CALayer* _xButton;
    CALayer* _yButton;
    CALayer* _upButton;
    CALayer* _downButton;
    CALayer* _leftButton;
    CALayer* _rightButton;
    CALayer* _leftStickBackground;
    CALayer* _leftStick;
    CALayer* _rightStickBackground;
    CALayer* _rightStick;
    CALayer* _startButton;
    CALayer* _selectButton;
    CALayer* _r1Button;
    CALayer* _r2Button;
    CALayer* _r3Button;
    CALayer* _l1Button;
    CALayer* _l2Button;
    CALayer* _l3Button;
    
    UITouch* _aTouch;
    UITouch* _bTouch;
    UITouch* _xTouch;
    UITouch* _yTouch;
    UITouch* _dpadTouch;
    UITouch* _lsTouch;
    UITouch* _rsTouch;
    UITouch* _startTouch;
    UITouch* _selectTouch;
    UITouch* _r1Touch;
    UITouch* _r2Touch;
    UITouch* _r3Touch;
    UITouch* _l1Touch;
    UITouch* _l2Touch;
    UITouch* _l3Touch;
    
    NSDate* l3TouchStart;
    NSDate* r3TouchStart;
    
    BOOL l3Set;
    BOOL r3Set;
    
    BOOL _iPad;
    CGRect _controlArea;
    // Review-3 A1: StreamView retains this object; retaining it back
    // (and ControllerSupport, retained by the stream VC) was a cycle.
    __weak UIView* _view;
    OnScreenControlsLevel _level;
    BOOL _visible;
    
    __weak ControllerSupport *_controllerSupport;
    Controller *_controller;
    NSMutableArray* _deadTouches;
    BOOL _swapABXY;
    // GameParks v2.18: 0 = PS5 arrangement, 1 = Xbox arrangement.
    NSInteger _controllerLayout;
    // GameParks v2.28 frosted Xbox design: decorative layers and
    // stick-centre tap tracking (quick tap = LS/RS press).
    CALayer* _frostDpadBg;
    CALayer* _frostAbxyBg;
    CALayer* _frostGuide;
    CGPoint _lsTapStartPoint;
    CGPoint _rsTapStartPoint;
    NSDate* _lsTapStartDate;
    NSDate* _rsTapStartDate;
    BOOL _lsTapDragged;
    BOOL _rsTapDragged;
    NSUInteger _gpPulseGenerationL;
    NSUInteger _gpPulseGenerationR;
    // Review-14 A-F5/F7: per-touch button/trigger ownership.
    // Two fingers on one button: lifting either used to clear
    // it while the other still held. Flags are recomputed from
    // every live touch (+ L3/R3 latch + pulse) on each change.
    NSMutableDictionary<NSValue *, NSNumber *> *_gpTouchFlags;
    NSMutableDictionary<NSValue *, NSNumber *> *_gpTouchTriggers;
    // Review-25: fingers displaced from a stick/d-pad slot
    // by a second finger, per control, most recent last.
    // They are also in _deadTouches (claimed, inert) while
    // parked; when the displacing finger lifts, the newest
    // still-down parked finger resumes the control from
    // its current position instead of staying dead until
    // it lifts. Buttons/triggers need no stack — their
    // per-touch flags already aggregate (Review-14 A-F5).
    NSMutableArray* _gpParkedLsTouches;
    NSMutableArray* _gpParkedRsTouches;
    NSMutableArray* _gpParkedDpadTouches;
    // Review-32: ABXY fingers parked by a slot takeover.
    // Their eligibility for slide-transfer must survive
    // sliding OFF the cluster (flag -> 0, entry removed
    // from _gpTouchFlags) so sliding back on re-engages;
    // keying re-evaluation off the current flag alone
    // made slide-off permanent until lift.
    NSMutableSet* _gpParkedAbxyTouches;
    int _gpPulseFlags;
    // Review-32: sides whose stick visual is currently
    // in the pulse state (LS/RS label, green ring, sink),
    // so invalidation restores exactly those visuals
    // even after the level/layout changed under them.
    int _gpPulseVisualFlags;
    BOOL _gpClearedSendOwed; // Review-19 A1
    // GameParks v2.59: controller opacity percent + the
    // strength-composite twin layers (sublayers of each
    // control layer, keyed by the control layer itself).
    float _gpOpacityPercent;
    NSMutableDictionary<NSValue *, CALayer *> *_gpOpacityTwins;
    float _gpSizePercent; // v2.59, 100 = shipped layout
    float _gpStickOuterBase; // unscaled stick outer size
    // v2.60 position editor working copy (bucket -> group ->
    // [dx, dy] fractions); nil unless editing.
    NSMutableDictionary* _gpEditOffsets;
    BOOL _gpEditingPositions;
    // Safe-B: per-game positions owner (see header); nil
    // in-stream / standalone-global editing.
    NSString* _gpPositionsAppKey;
}

static const float EDGE_WIDTH = .05;

//static const float BUTTON_SIZE = 50;
static const float BUTTON_DIST = 20;
static float BUTTON_CENTER_X;
static float BUTTON_CENTER_Y;

static const float D_PAD_DIST = 10;
static float D_PAD_CENTER_X;
static float D_PAD_CENTER_Y;

static const float DEAD_ZONE_PADDING = 15;

// Audit IN-03 (accepted, documented): centres/sizes below are
// file-static, shared by the live controls and the standalone
// editor preview. The two are never on screen together (the
// preview is a modal/settings surface; the in-stream editor
// drives the live instance), and every show/refresh/layout
// change recomputes all geometry in updateControls before any
// hit-test reads it, so a stale preview geometry cannot reach
// live input. Moving ~30 globals to ivars would touch every
// draw/hit-test path for no reachable gain; gpApplySizeTransforms
// additionally re-derives the stick size from artwork when the
// sticks have not been drawn yet (Simple/Off size change).
// Audit IN-13: 250 ms double-tap window (was 100 ms, too tight
// to hit deliberately); arming is tap-only, see handleTouchUp.
static const double STICK_CLICK_RATE = 250;
static const float STICK_DEAD_ZONE = .1;
static float STICK_INNER_SIZE;
static float STICK_OUTER_SIZE;
static float LS_CENTER_X;
static float LS_CENTER_Y;
static float RS_CENTER_X;
static float RS_CENTER_Y;

static float START_X;
static float START_Y;

static float SELECT_X;
static float SELECT_Y;

static float R1_X;
static float R1_Y;
static float R2_X;
static float R2_Y;
static float R3_X;
static float R3_Y;
static float L1_X;
static float L1_Y;
static float L2_X;
static float L2_Y;
static float L3_X;
static float L3_Y;

- (id) initWithView:(UIView*)view controllerSup:(ControllerSupport*)controllerSupport streamConfig:(StreamConfiguration*)streamConfig {
    self = [self init];
    _view = view;
    _controllerSupport = controllerSupport;
    _controller = [controllerSupport getOscController];
    _deadTouches = [[NSMutableArray alloc] init];
    _gpTouchFlags = [NSMutableDictionary dictionary];
    _gpTouchTriggers = [NSMutableDictionary dictionary];
    _gpParkedLsTouches = [NSMutableArray array];
    _gpParkedRsTouches = [NSMutableArray array];
    _gpParkedDpadTouches = [NSMutableArray array];
    _gpParkedAbxyTouches = [NSMutableSet set];
    _swapABXY = streamConfig.swapABXYButtons;
    _gpOpacityPercent = 70.0f; // v2.59: shipped look
    _gpSizePercent = 100.0f;
    _gpOpacityTwins = [NSMutableDictionary dictionary];
    
    _iPad = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad);
    [self computeControlArea];
    
    _aButton = [CALayer layer];
    _bButton = [CALayer layer];
    _xButton = [CALayer layer];
    _yButton = [CALayer layer];
    _upButton = [CALayer layer];
    _downButton = [CALayer layer];
    _leftButton = [CALayer layer];
    _rightButton = [CALayer layer];
    _l1Button = [CALayer layer];
    _r1Button = [CALayer layer];
    _l2Button = [CALayer layer];
    _r2Button = [CALayer layer];
    _l3Button = [CALayer layer];
    _r3Button = [CALayer layer];
    _startButton = [CALayer layer];
    _selectButton = [CALayer layer];
    _leftStickBackground = [CALayer layer];
    _rightStickBackground = [CALayer layer];
    _leftStick = [CALayer layer];
    _rightStick = [CALayer layer];
    _frostDpadBg = [CALayer layer];
    _frostAbxyBg = [CALayer layer];
    _frostGuide = [CALayer layer];
    
    return self;
}

- (void) show {
    _visible = YES;

    [self updateControls];
}

// GameParks: the control area is derived from the view's frame, which
// is captured at init. When the stream view is created before the
// interface rotates into landscape (GameParks pushes it from a
// portrait app), that captured frame is stale. Recompute the area
// from the view's current frame and lay the controls out again.
- (void) computeControlArea {
    _controlArea = CGRectMake(0, 0, _view.frame.size.width, _view.frame.size.height);
    if (_iPad)
    {
        // Cut down the control area on an iPad so the controls are more reachable
        _controlArea.size.height = _view.frame.size.height / 2.0;
        _controlArea.origin.y = _view.frame.size.height - _controlArea.size.height;
    }
    else
    {
        _controlArea.origin.x = _controlArea.size.width * EDGE_WIDTH;
        _controlArea.size.width -= _controlArea.origin.x * 2;
    }
}

- (void) refreshLayout {
    [self computeControlArea];

    // Only update controls if we're showing, otherwise
    // show will do it for us.
    if (_visible) {
        [self updateControls];
    }
}

- (void) setLevel:(OnScreenControlsLevel)level {
    // Audit IN-19: an unknown/corrupt level is Off, never a
    // stale visible layout. Auto variants 4-6 are internal
    // and valid here.
    if (level < OnScreenControlsLevelOff
        || level > OnScreenControlsLevelAutoGCExtendedGamepadWithStickButtons) {
        level = OnScreenControlsLevelOff;
    }
    // Review-9 A-L5: re-applying the current level rebuilt the
    // controls and reset held input for no change.
    if (level == _level) {
        return;
    }
    _level = level;

    // Review-13 A6: disabling must retire pulse timers and
    // clear held input even when the controls are not visible
    // (updateControls below is visibility-gated) — a pending
    // LS/RS pulse otherwise fired after disable and sent a
    // cleared-state event that could resurrect the gamepad.
    if (level == OnScreenControlsLevelOff) {
        // Review-19 A1: capture held input BEFORE invalidating
        // the pulse. gpInvalidatePulseTimers recomputes (and
        // clears) the button flags, so updateControls' own
        // gpHadInput capture below then saw an all-clear pad
        // and never sent the cleared state — an LS/RS pulse
        // active when Auto resolved to Off (or Off was picked)
        // stayed down on the host forever.
        BOOL gpHadInput = _gpPulseFlags != 0
            || _controller.lastButtonFlags != 0
            || _controller.lastLeftTrigger != 0 || _controller.lastRightTrigger != 0
            || _controller.lastLeftStickX != 0 || _controller.lastLeftStickY != 0
            || _controller.lastRightStickX != 0 || _controller.lastRightStickY != 0;
        [self gpInvalidatePulseTimers];
        [_gpTouchFlags removeAllObjects];
        [_gpTouchTriggers removeAllObjects];
        // Review-25: no parked-finger resume after disable
        // (the visible path also clears via updateControls).
        [_gpParkedLsTouches removeAllObjects];
        [_gpParkedRsTouches removeAllObjects];
        [_gpParkedDpadTouches removeAllObjects];
        [_gpParkedAbxyTouches removeAllObjects]; // Review-32
        _gpPulseFlags = 0;
        // Review-31: latch dies with Off even when the
        // rebuild below is visibility-gated.
        l3Set = NO; r3Set = NO;
        _l3Button.borderWidth = 0.0f;
        _r3Button.borderWidth = 0.0f;
        if (!_visible) {
            [_controllerSupport clearButtonFlag:_controller
                                          flags:A_FLAG | B_FLAG | X_FLAG | Y_FLAG
                                              | UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG
                                              | LB_FLAG | RB_FLAG | PLAY_FLAG | BACK_FLAG
                                              | LS_CLK_FLAG | RS_CLK_FLAG];
            [_controllerSupport updateTriggers:_controller left:0 right:0];
            [_controllerSupport updateLeftStick:_controller x:0 y:0];
            [_controllerSupport updateRightStick:_controller x:0 y:0];
            // Review-19 A1: send the cleared state (visible
            // path sends it from updateControls below).
            if (gpHadInput) {
                [_controllerSupport updateFinished:_controller];
            }
        } else if (gpHadInput) {
            // Review-19 A1: updateControls would capture
            // gpHadInput after the pulse clear above and skip
            // its send; mark the cleared state owed so it
            // sends exactly once, after the rebuild.
            _gpClearedSendOwed = YES;
        }
    }
    // Only update controls if we're showing, otherwise
    // show will do it for us.
    if (_visible) {
        [self updateControls];
    }
}

// Review-32: restore one stick's pulse visual (normal
// L/R artwork, no ring, no sink) if that side is
// actually showing it. Invalidation used to clear only
// the flag and bump the generation, so the stale timer
// no-opped and the LS/RS label + green ring + scale
// stayed stuck after suspension/teardown/disable.
- (void) gpRestorePulseVisual:(BOOL)left {
    int flag = left ? LS_CLK_FLAG : RS_CLK_FLAG;
    if (!(_gpPulseVisualFlags & flag)) {
        return;
    }
    _gpPulseVisualFlags &= ~flag;
    CALayer* stick = left ? _leftStick : _rightStick;
    stick.contents = (id) [UIImage imageNamed:(left ? @"GpFrostStickL" : @"GpFrostStickR")].CGImage;
    stick.borderWidth = 0.0f;
    stick.transform = CATransform3DIdentity;
    [self gpApplyOpacity]; // v2.59: twin follows restored artwork
    [self gpApplySizeTransforms]; // v2.62: restore size scale (opacity no longer does)
}

// Review-13 A6: bump both pulse generations so any pending
// dispatch_after pulse no-ops instead of clearing/sending
// after teardown or disable.
- (void) gpInvalidatePulseTimers {
    _gpPulseGenerationL++;
    _gpPulseGenerationR++;
    [self gpRestorePulseVisual:YES]; // Review-32
    [self gpRestorePulseVisual:NO];
    if (_gpPulseFlags != 0) {
        _gpPulseFlags = 0;
        [self gpRecomputeButtonFlags];
    }
}

- (OnScreenControlsLevel) getLevel {
    return _level;
}

// GameParks v2.18: switch the Full layout between the PS5
// arrangement (0, the default) and the Xbox arrangement (1).
// Redraws in place when the controls are on screen.
- (void) setControllerLayout:(NSInteger)layout {
    _controllerLayout = MIN(MAX(layout, 0), 1); // Audit IN-19

    // Only update controls if we're showing, otherwise
    // show will do it for us.
    if (_visible) {
        [self updateControls];
    }
}

// v2.67: geometric hit-test, opacity/size-proof. The old
// presentationLayer hitTest: path went dead after an
// opacity or size change on device (buttons drawn, taps
// ignored) — presentation copies, twin sublayers and
// layer opacity must never decide whether a drawn button
// is tappable. Test the point against the artwork's real
// visual rect instead: model position + the transform's
// translation component, bounds scaled by the transform's
// scale component. Matches the drawn artwork at every
// opacity (20-100) and size (70-130), PS5/Xbox, Full/Simple.
- (CGPoint) gpVisualCenterOfLayer:(CALayer*)layer {
    return CGPointMake(layer.position.x + layer.transform.m41,
                       layer.position.y + layer.transform.m42);
}

- (BOOL) gpLayer:(CALayer*)layer containsPoint:(CGPoint)point {
    if (layer == nil || layer.superlayer == nil
        || layer.bounds.size.width <= 0
        || layer.bounds.size.height <= 0) {
        return NO;
    }
    float scaleX = hypotf(layer.transform.m11, layer.transform.m12);
    float scaleY = hypotf(layer.transform.m21, layer.transform.m22);
    if (!(scaleX > 0) || !(scaleY > 0)) {
        scaleX = scaleY = 1.0f;
    }
    CGPoint centre = [self gpVisualCenterOfLayer:layer];
    float halfW = (float)layer.bounds.size.width * scaleX / 2.0f;
    float halfH = (float)layer.bounds.size.height * scaleY / 2.0f;
    return fabsf((float)point.x - (float)centre.x) <= halfW
        && fabsf((float)point.y - (float)centre.y) <= halfH;
}

// GameParks v2.59: controller opacity. The frosted artwork is
// translucent by design and every layer already sits at
// opacity 1, so a plain opacity slider could only fade it —
// never strengthen it, which is what she asked for. Mapping:
// 70% = shipped look (layer opacity 1, no twin); below 70 the
// layers fade proportionally; above 70 a twin sublayer inside
// each control layer composites a second copy of the same
// artwork, genuinely strengthening it (alpha a becomes
// 1-(1-a)(1-extra*a)). The twin is a sublayer, so it follows
// the control's frame, transform, hiding and removal for
// free, and pressed dimming stays relative because the
// twin's effective opacity multiplies the control's.
// Hit-testing is untouched: touches resolve against the
// control layers exactly as before.
- (float) gpBaseOpacity {
    return MIN(1.0f, _gpOpacityPercent / 70.0f);
}

- (float) gpExtraStrength {
    return MAX(0.0f, (_gpOpacityPercent - 70.0f) / 30.0f);
}

- (NSArray<CALayer*>*) gpAllControlLayers {
    return @[_aButton, _bButton, _xButton, _yButton,
             _upButton, _downButton, _leftButton, _rightButton,
             _startButton, _selectButton, _l1Button, _r1Button,
             _l2Button, _r2Button, _l3Button, _r3Button,
             _leftStickBackground, _leftStick,
             _rightStickBackground, _rightStick,
             _frostDpadBg, _frostAbxyBg, _frostGuide];
}

- (void) gpApplyOpacity {
    float base = [self gpBaseOpacity];
    float extra = [self gpExtraStrength];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer* layer in [self gpAllControlLayers]) {
        layer.opacity = base;
        NSValue* key = [NSValue valueWithPointer:(__bridge const void*)layer];
        CALayer* twin = _gpOpacityTwins[key];
        if (extra <= 0.0f) {
            [twin removeFromSuperlayer];
            [_gpOpacityTwins removeObjectForKey:key];
            continue;
        }
        if (twin == nil) {
            twin = [CALayer layer];
            // No autoresizingMask on iOS CALayer; the twin's
            // frame is re-synced to the control's bounds on
            // every gpApplyOpacity (draw/layout/opacity/size).
            _gpOpacityTwins[key] = twin;
        }
        twin.frame = layer.bounds;
        twin.contents = layer.contents;
        twin.contentsGravity = layer.contentsGravity;
        twin.cornerRadius = layer.cornerRadius;
        twin.borderWidth = layer.borderWidth;
        twin.borderColor = layer.borderColor;
        twin.opacity = extra;
        if (twin.superlayer != layer) {
            [layer insertSublayer:twin atIndex:0];
        }
    }
    [CATransaction commit];
    // Frosted pressed dimming derives from the flag aggregate;
    // re-apply it at the new base so a held button stays dimmed
    // relative to the new opacity. Visual only — no flag sends
    // (gpRecomputeButtonFlags would re-send state on paths like
    // pulse-restore during teardown).
    if ([self gpFrosted]) {
        int aggregate = _gpPulseFlags;
        for (NSNumber* flag in [_gpTouchFlags allValues]) {
            aggregate |= [flag intValue];
        }
        if (l3Set) aggregate |= LS_CLK_FLAG;
        if (r3Set) aggregate |= RS_CLK_FLAG;
        BOOL leftTrigger = NO, rightTrigger = NO;
        for (NSNumber* side in [_gpTouchTriggers allValues]) {
            // Audit IN-14: value encodes side*256+value.
            if ([side intValue] / 256 == 0) leftTrigger = YES; else rightTrigger = YES;
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _aButton.opacity = base * ((aggregate & A_FLAG) ? 0.55f : 1.0f);
        _bButton.opacity = base * ((aggregate & B_FLAG) ? 0.55f : 1.0f);
        _xButton.opacity = base * ((aggregate & X_FLAG) ? 0.55f : 1.0f);
        _yButton.opacity = base * ((aggregate & Y_FLAG) ? 0.55f : 1.0f);
        _upButton.opacity = base * ((aggregate & UP_FLAG) ? 0.55f : 1.0f);
        _downButton.opacity = base * ((aggregate & DOWN_FLAG) ? 0.55f : 1.0f);
        _leftButton.opacity = base * ((aggregate & LEFT_FLAG) ? 0.55f : 1.0f);
        _rightButton.opacity = base * ((aggregate & RIGHT_FLAG) ? 0.55f : 1.0f);
        _startButton.opacity = base * ((aggregate & PLAY_FLAG) ? 0.55f : 1.0f);
        _selectButton.opacity = base * ((aggregate & BACK_FLAG) ? 0.55f : 1.0f);
        _l1Button.opacity = base * ((aggregate & LB_FLAG) ? 0.55f : 1.0f);
        _r1Button.opacity = base * ((aggregate & RB_FLAG) ? 0.55f : 1.0f);
        _l2Button.opacity = base * (leftTrigger ? 0.55f : 1.0f);
        _r2Button.opacity = base * (rightTrigger ? 0.55f : 1.0f);
        [CATransaction commit];
    }
    // v2.62 guard: opacity NEVER touches geometry. It used to
    // re-apply the size transforms on every slider tick, and
    // those read the already-transformed layer frames, so each
    // tick drifted the clusters further from their rings and
    // hit-testing/dead-zones no longer matched the artwork —
    // screen and buttons stopped working after an opacity
    // change. Size is applied only by setControlsSizePercent:,
    // updateControls and the position editor.
}

- (void) setControlsOpacityPercent:(CGFloat)percent {
    _gpOpacityPercent = MIN(MAX((float)percent, 20.0f), 100.0f);
    [self gpApplyOpacity];
}

// GameParks v2.59: controller size. Each control layer scales
// around its own centre (anchor 0.5,0.5) via transform, so
// centres/positions never move; cluster members (ABXY,
// D-pad, BACK/X/START) also translate away from their cluster
// centre by (scale-1) so the cluster grows as a unit instead
// of its buttons merely overlapping more. Hit-testing matches
// the visuals: presentationLayer hit-tests include the
// transform, nearest-centre logic is centre-based (centres
// unchanged), cluster radii and the stick drag radius scale
// explicitly. On narrow screens the effective scale is
// clamped so the shoulder pills/clusters cannot clip off the
// edges into unreachable traps at 130%.
- (float) gpEffectiveSizeScale {
    float scale = MIN(MAX(_gpSizePercent, 70.0f), 130.0f) / 100.0f;
    CGFloat width = _view.bounds.size.width;
    if (width > 0 && width < 700) {
        scale = MIN(scale, 1.15f);
    } else if (width > 0 && width < 800) {
        scale = MIN(scale, 1.22f);
    }
    return scale;
}

// Audit R-05: the intra-cluster offset a layer spreads by
// when the size scale grows the cluster. Derived from the
// fixed layout geometry, NEVER from current positions:
// BACK and START are separate position-editor groups, so
// position-derived spread treated an editor move of one
// pill as cluster geometry and drifted it (and the guide)
// further on every size change. ABXY/D-pad centres cancel
// their group offset, but geometry is exact there too and
// stays right for hidden/stale layers.
- (CGPoint) gpClusterSpreadOffsetForLayer:(CALayer*)layer {
    BOOL frosted = [self gpFrosted];
    float w = layer.bounds.size.width;
    float h = layer.bounds.size.height;
    // ABXY diamond (swap exchanges the frames, so the
    // offset follows the frame the layer actually sits in).
    CALayer* aSlot = _swapABXY ? _bButton : _aButton;
    CALayer* bSlot = _swapABXY ? _aButton : _bButton;
    CALayer* xSlot = _swapABXY ? _yButton : _xButton;
    CALayer* ySlot = _swapABXY ? _xButton : _yButton;
    if (layer == aSlot) {
        return frosted ? CGPointMake(0, 38)
            : CGPointMake(0, BUTTON_DIST + h / 2);
    }
    if (layer == bSlot) {
        return frosted ? CGPointMake(38, 0)
            : CGPointMake(BUTTON_DIST + w / 2, 0);
    }
    if (layer == xSlot) {
        return frosted ? CGPointMake(-38, 0)
            : CGPointMake(-(BUTTON_DIST + w / 2), 0);
    }
    if (layer == ySlot) {
        return frosted ? CGPointMake(0, -38)
            : CGPointMake(0, -(BUTTON_DIST + h / 2));
    }
    if (layer == _upButton) {
        return frosted ? CGPointMake(0, -38)
            : CGPointMake(0, -(D_PAD_DIST + h / 2));
    }
    if (layer == _downButton) {
        return frosted ? CGPointMake(0, 38)
            : CGPointMake(0, D_PAD_DIST + h / 2);
    }
    if (layer == _leftButton) {
        return frosted ? CGPointMake(-38, 0)
            : CGPointMake(-(D_PAD_DIST + w / 2), 0);
    }
    if (layer == _rightButton) {
        return frosted ? CGPointMake(38, 0)
            : CGPointMake(D_PAD_DIST + w / 2, 0);
    }
    if (frosted && (layer == _selectButton || layer == _startButton
                    || layer == _frostGuide)) {
        // setupXboxControls: BACK at 42% width, START at
        // 58%, guide at the midpoint 4pt above their line.
        float half = _controlArea.size.width * 0.08f;
        if (layer == _selectButton) return CGPointMake(-half, 0);
        if (layer == _startButton) return CGPointMake(half, 0);
        return CGPointMake(0, -4);
    }
    return CGPointZero;
}

- (void) gpApplySizeTransforms {
    float scale = [self gpEffectiveSizeScale];
    if (_gpStickOuterBase <= 0) {
        // Audit IN-03: size changed while sticks were hidden
        // (Simple/Off) before any drawSticks set the base —
        // derive it from the artwork instead of leaving a
        // stale radius from another instance/layout.
        UIImage* gpOuter = [UIImage imageNamed:
            [self gpFrosted] ? @"GpFrostStickOuter" : @"StickOuter"];
        if (gpOuter != nil) {
            _gpStickOuterBase = gpOuter.size.width;
        }
    }
    if (_gpStickOuterBase > 0) {
        STICK_OUTER_SIZE = _gpStickOuterBase * scale;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer* layer in [self gpAllControlLayers]) {
        CGPoint spread = [self gpClusterSpreadOffsetForLayer:layer];
        float dx = spread.x * (scale - 1.0f);
        float dy = spread.y * (scale - 1.0f);
        float layerScale = scale;
        // LS/RS pulse sink composes with size, never replaces it.
        if (layer == _leftStick && (_gpPulseVisualFlags & LS_CLK_FLAG)) {
            layerScale = scale * 0.92f;
        } else if (layer == _rightStick && (_gpPulseVisualFlags & RS_CLK_FLAG)) {
            layerScale = scale * 0.92f;
        }
        layer.transform = CATransform3DConcat(
            CATransform3DMakeScale(layerScale, layerScale, 1.0f),
            CATransform3DMakeTranslation(dx, dy, 0.0f));
    }
    [CATransaction commit];
}

- (void) setControlsSizePercent:(CGFloat)percent {
    _gpSizePercent = MIN(MAX((float)percent, 70.0f), 130.0f);
    // v2.67: full redraw when visible so centres reset,
    // saved offsets re-apply and the control-area clamp
    // re-runs at the new scale — a transform-only change
    // left LB/LT clipped at >100% and hit targets stale.
    // The stream menu suspends input while it is open, so
    // the redraw's held-input reset cannot drop a press.
    if (_visible) {
        [self updateControls];
    } else {
        [self gpApplySizeTransforms];
    }
}

// GameParks v2.19: the Xbox arrangement, reorganised to the
// XStreaming / real-Xbox-controller design she approved (v2.18's
// first arrangement crowded the ABXY cluster into R1 and left
// the D-pad floating mid-screen). Starts from the complex layout
// so every size stays identical — only the centres move:
// shoulders stacked at the top corners (drawBumpers and
// drawTriggers also swap in the LT/LB/RB/RT artwork for this
// layout), left stick mid-left with the D-pad tucked into the
// bottom-left corner below it, the ABXY diamond on the right
// with the right stick low, and View/Menu (Select/Start)
// together at the bottom centre. Touch-down hit-tests the drawn
// layers in button-before-stick order and the stick tracking
// reads these same centres, so input follows on its own.
// GameParks v2.28: the frosted-glass design applies to the Xbox
// Full layout only; PS5 and the Auto/Simple levels are untouched.
- (BOOL) gpFrosted {
    return _controllerLayout == 1 && _level == OnScreenControlsLevelFull;
}

- (void) setupXboxControls
{
    [self setupComplexControls];

    // v2.28 frosted design (approved mockup): LB above LT and RB
    // above RT as wide angled pills in the top corners.
    L1_X = _controlArea.size.width * .07 + _controlArea.origin.x;
    L1_Y = _controlArea.size.height * .17 + _controlArea.origin.y;
    L2_X = L1_X;
    L2_Y = _controlArea.size.height * .30 + _controlArea.origin.y;
    R1_X = _controlArea.size.width * .93 + _controlArea.origin.x;
    R1_Y = L1_Y;
    R2_X = R1_X;
    R2_Y = L2_Y;

    // Large L stick left-middle, frosted D-pad pad below-right.
    LS_CENTER_X = _controlArea.size.width * .16 + _controlArea.origin.x;
    LS_CENTER_Y = _controlArea.size.height * .56 + _controlArea.origin.y;
    D_PAD_CENTER_X = _controlArea.size.width * .285 + _controlArea.origin.x;
    D_PAD_CENTER_Y = _controlArea.size.height * .78 + _controlArea.origin.y;

    // ABXY inside one frosted circle right-middle, R stick
    // below-left of it.
    BUTTON_CENTER_X = _controlArea.size.width * .845 + _controlArea.origin.x;
    BUTTON_CENTER_Y = _controlArea.size.height * .53 + _controlArea.origin.y;
    RS_CENTER_X = _controlArea.size.width * .715 + _controlArea.origin.x;
    RS_CENTER_Y = _controlArea.size.height * .78 + _controlArea.origin.y;

    // BACK / guide / START across the top centre, below the
    // stats strip.
    SELECT_X = _controlArea.size.width * .42 + _controlArea.origin.x;
    SELECT_Y = _controlArea.size.height * .25 + _controlArea.origin.y;
    START_X = _controlArea.size.width * .58 + _controlArea.origin.x;
    START_Y = SELECT_Y;
}

- (void) updateControls {
    _gpPulseGenerationL++;
    _gpPulseGenerationR++;
    [_gpTouchFlags removeAllObjects]; // Review-14 A-F7
    [_gpTouchTriggers removeAllObjects];
    _gpPulseFlags = 0;
    // Review-3 A3: a layout/level change resets ALL input state, so a
    // button/stick/trigger held across it cannot stick on the host.
    // The cleared state is sent once below — but only when something
    // was actually held: sending unconditionally would report the
    // OSC gamepad's arrival even when it is Off / absolute-touch.
    BOOL gpHadInput = _controller.lastButtonFlags != 0
        || _controller.lastLeftTrigger != 0 || _controller.lastRightTrigger != 0
        || _controller.lastLeftStickX != 0 || _controller.lastLeftStickY != 0
        || _controller.lastRightStickX != 0 || _controller.lastRightStickY != 0;
    [_controllerSupport clearButtonFlag:_controller
                                  flags:A_FLAG | B_FLAG | X_FLAG | Y_FLAG
                                      | UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG
                                      | LB_FLAG | RB_FLAG | PLAY_FLAG | BACK_FLAG
                                      | LS_CLK_FLAG | RS_CLK_FLAG];
    [_controllerSupport updateTriggers:_controller left:0 right:0];
    [_controllerSupport updateLeftStick:_controller x:0 y:0];
    [_controllerSupport updateRightStick:_controller x:0 y:0];
    // Fingers still down are parked as dead touches until they
    // lift, so their moved/ended events stay claimed here instead
    // of leaking into mouse handling mid-gesture. Dead touches
    // that already lifted are dropped.
    NSMutableArray* gpStillDown = [NSMutableArray array];
    for (UITouch* gpTouch in @[_aTouch ?: [NSNull null], _bTouch ?: [NSNull null],
                               _xTouch ?: [NSNull null], _yTouch ?: [NSNull null],
                               _dpadTouch ?: [NSNull null], _lsTouch ?: [NSNull null],
                               _rsTouch ?: [NSNull null], _startTouch ?: [NSNull null],
                               _selectTouch ?: [NSNull null], _r1Touch ?: [NSNull null],
                               _r2Touch ?: [NSNull null], _r3Touch ?: [NSNull null],
                               _l1Touch ?: [NSNull null], _l2Touch ?: [NSNull null],
                               _l3Touch ?: [NSNull null]]) {
        if (gpTouch != (id)[NSNull null]
            && gpTouch.phase != UITouchPhaseEnded
            && gpTouch.phase != UITouchPhaseCancelled
            && ![gpStillDown containsObject:gpTouch]) {
            [gpStillDown addObject:gpTouch];
        }
    }
    // Review-30: fingers dead-parked by an earlier rebuild
    // (Auto hide, rotation) are resume candidates too —
    // they were excluded before, so a finger held through
    // hide->show never resumed even after the level came
    // back. Ended/cancelled dead touches are dropped.
    for (UITouch* gpTouch in [_deadTouches copy]) {
        if (gpTouch.phase == UITouchPhaseEnded
            || gpTouch.phase == UITouchPhaseCancelled) {
            [_deadTouches removeObject:gpTouch];
        } else if (![gpStillDown containsObject:gpTouch]) {
            [gpStillDown addObject:gpTouch];
        }
    }
    for (UITouch* gpTouch in gpStillDown) {
        if (![_deadTouches containsObject:gpTouch]) {
            [_deadTouches addObject:gpTouch];
        }
    }
    _aTouch = _bTouch = _xTouch = _yTouch = _dpadTouch = nil;
    _lsTouch = _rsTouch = _startTouch = _selectTouch = nil;
    // Review-25/30: displacement stacks reset across a
    // rebuild; the fingers themselves resume below by
    // re-hit-testing their current positions.
    [_gpParkedLsTouches removeAllObjects];
    [_gpParkedRsTouches removeAllObjects];
    [_gpParkedDpadTouches removeAllObjects];
    _r1Touch = _r2Touch = _r3Touch = _l1Touch = _l2Touch = _l3Touch = nil;
    l3TouchStart = nil;
    r3TouchStart = nil;
    _lsTapStartDate = nil;
    _rsTapStartDate = nil;
    _lsTapDragged = NO;
    _rsTapDragged = NO;
    // Review-31: an L3/R3 latch survives a rebuild
    // (rotation/layout/level re-apply) when the new
    // layout still has latch buttons to unlatch it with;
    // it clears only where they are absent (Off, Simple,
    // frosted Xbox centre-tap, Auto variants without
    // them), or it would stick with no way off.
    BOOL gpLatchUiPresent =
        (_level == OnScreenControlsLevelFull && _controllerLayout != 1)
        || _level == OnScreenControlsLevelAutoGCExtendedGamepad;
    if (!gpLatchUiPresent) {
        l3Set = NO;
        r3Set = NO;
    }
    _l3Button.borderWidth = 0.0f;
    _r3Button.borderWidth = 0.0f;
    _leftStick.borderWidth = 0.0f;
    _rightStick.borderWidth = 0.0f;
    // v2.62: every layer back to identity before the redraw
    // below sets frames — frame-under-transform corruption
    // (see gpPlaceLayer) hit ABXY/PS5/stick layers that set
    // frame directly. Size transforms re-apply at the end.
    for (CALayer* gpLayer in [self gpAllControlLayers]) {
        gpLayer.transform = CATransform3DIdentity;
    }
    // Review-32: pulse artwork dies with the rebuild too
    // (drawSticks below repaints for the new layout; a
    // level that hides the sticks must not keep LS/RS
    // artwork for the next show).
    [self gpRestorePulseVisual:YES];
    [self gpRestorePulseVisual:NO];
    // Audit R-06: gpRestorePulseVisual re-applies the size
    // transforms, so without this the draw* calls below
    // would set frames under a live scale transform again
    // (the exact corruption the identity reset above
    // prevents) whenever a pulse was showing. Back to
    // identity for the redraw; size re-applies at the end.
    for (CALayer* gpLayer in [self gpAllControlLayers]) {
        gpLayer.transform = CATransform3DIdentity;
    }
    [_gpParkedAbxyTouches removeAllObjects];
    // v2.28: pressed-state dimming never carries across a layout
    // or level change.
    for (CALayer* layer in @[_aButton, _bButton, _xButton, _yButton,
                             _upButton, _downButton, _leftButton, _rightButton,
                             _startButton, _selectButton, _l1Button, _r1Button,
                             _l2Button, _r2Button]) {
        layer.opacity = [self gpBaseOpacity];
    }
    if (![self gpFrosted]) {
        [_frostDpadBg removeFromSuperlayer];
        [_frostAbxyBg removeFromSuperlayer];
        [_frostGuide removeFromSuperlayer];
    }
    switch (_level) {
        case OnScreenControlsLevelOff:
            [self hideButtons];
            [self hideBumpers];
            [self hideTriggers];
            [self hideStartSelect];
            [self hideSticks];
            [self hideL3R3];
            break;
        case OnScreenControlsLevelAutoGCGamepad:
            // GCGamepad is missing triggers, both analog sticks,
            // and the select button
            [self setupGamepadControls];
            
            [self hideButtons];
            [self hideBumpers];
            [self hideL3R3];
            [self drawTriggers];
            [self drawStartSelect];
            [self drawSticks];
            break;
        case OnScreenControlsLevelAutoGCExtendedGamepad:
            // GCExtendedGamepad is missing R3, L3, and select
            [self setupExtendedGamepadControls];
            
            [self hideButtons];
            [self hideBumpers];
            [self hideTriggers];
            [self drawStartSelect];
            [self hideSticks];
            [self drawL3R3];
            break;
        case OnScreenControlsLevelAutoGCExtendedGamepadWithStickButtons:
            // This variant of GCExtendedGamepad has L3 and R3 but
            // is still missing Select
            [self setupExtendedGamepadControls];
            
            [self hideButtons];
            [self hideBumpers];
            [self hideTriggers];
            [self hideL3R3];
            [self drawStartSelect];
            [self hideSticks];
            break;
        case OnScreenControlsLevelSimple:
            [self setupSimpleControls];
            
            [self hideTriggers];
            [self hideL3R3];
            [self hideBumpers];
            [self hideSticks];
            [self drawStartSelect];
            [self drawButtons];
            break;
        case OnScreenControlsLevelFull:
            // GameParks v2.18: the Full layout is the one the
            // layout choice steers — PS5 (0) is the arrangement
            // GameParks has always shipped; Xbox (1) moves the
            // centres. The Auto levels above complement a physical
            // controller and keep their own layouts.
            if (_controllerLayout == 1) {
                [self setupXboxControls];
            } else {
                [self setupComplexControls];
            }
            
            [self drawButtons];
            [self drawStartSelect];
            [self drawBumpers];
            [self drawTriggers];
            [self drawSticks];
            // GameParks v2.22: real stick-press buttons in the Full
            // layout (before this, the only way was double-tapping a
            // stick). They sit low, under and outside the sticks —
            // clear of the sticks themselves, the D-pad, and the
            // Select/Start (PS5) or View/Menu (Xbox) pills.
            if (_controllerLayout == 1) {
                // v2.28: no separate LS/RS buttons in the frosted
                // design — a quick tap on a stick centre presses
                // LS/RS instead. Clear any latched state carried
                // over from the PS5 layout.
                [self hideL3R3];
                if (l3Set) {
                    [_controllerSupport clearButtonFlag:_controller flags:LS_CLK_FLAG];
                    l3Set = NO;
                    _l3Button.borderWidth = 0.0f;
                }
                if (r3Set) {
                    [_controllerSupport clearButtonFlag:_controller flags:RS_CLK_FLAG];
                    r3Set = NO;
                    _r3Button.borderWidth = 0.0f;
                }
            } else {
                L3_X = _controlArea.size.width * .24 + _controlArea.origin.x;
                R3_X = _controlArea.size.width * .76 + _controlArea.origin.x;
                L3_Y = _controlArea.size.height * .92 + _controlArea.origin.y;
                R3_Y = L3_Y;
            }
            if (_controllerLayout != 1) {
                [self drawStickPressButtons];
            }
            break;
        default:
            // Audit IN-19: unknown level hides everything
            // rather than leaving the previous layers up.
            Log(LOG_W, @"Unknown on-screen controls level: %d", (int)_level);
            [self hideButtons];
            [self hideBumpers];
            [self hideTriggers];
            [self hideStartSelect];
            [self hideSticks];
            [self hideL3R3];
            break;
    }
    // v2.60: saved/editor position offsets shift centres +
    // frames before the latch/resume logic below re-hit-tests
    // still-down fingers, so resumed input lands on the moved
    // controls. gpApplyOpacity at the end recomputes the
    // size transforms from the shifted geometry.
    [self gpApplyPositionOffsets];
    [self gpClampGroupsToControlArea]; // v2.67: LB/LT/RB/RT never clip
    // Audit R-15: size transforms BEFORE the resume
    // hit-test below, so a still-down finger is tested
    // against the scaled artwork it sees, not the
    // unscaled frames. (Re-applied at the end as before;
    // idempotent now that spread is geometry-derived.)
    [self gpApplySizeTransforms];
    if (gpLatchUiPresent && (l3Set || r3Set)) {
        _l3Button.borderWidth = l3Set ? 2.0f : 0.0f;
        _r3Button.borderWidth = r3Set ? 2.0f : 0.0f;
        [self gpRecomputeButtonFlags]; // Review-31: latch back in aggregate
    }
    // Review-30: resume still-down fingers into the new
    // layout/level by re-running touch-down hit-testing at
    // their current positions. Before, every rebuild
    // (Auto hide/show, rotation, layout/level change)
    // dead-parked them until lift — a held stick/button
    // silently died mid-game. Level Off keeps them parked
    // (claimed, inert) for a later show. L3/R3 latch
    // buttons are excluded: resuming onto one would flip
    // the latch. A resumed stick finger is marked dragged
    // so its lift cannot fire the centre-tap pulse.
    if (_level != OnScreenControlsLevelOff && gpStillDown.count > 0) {
        NSMutableSet *gpResume = [NSMutableSet set];
        for (UITouch *gpTouch in gpStillDown) {
            CGPoint gpLoc = [gpTouch locationInView:_view];
            BOOL gpOnLatch = (_l3Button.superlayer != nil
                    && [self gpLayer:_l3Button containsPoint:gpLoc])
                || (_r3Button.superlayer != nil
                    && [self gpLayer:_r3Button containsPoint:gpLoc]);
            if (!gpOnLatch) {
                [gpResume addObject:gpTouch];
                [_deadTouches removeObject:gpTouch];
            }
        }
        if (gpResume.count > 0) {
            [self handleTouchDownEvent:gpResume];
            // A finger that resumed onto nothing (empty
            // area in the new layout) stays claimed/inert
            // until lift — unclaimed, its moves would leak
            // into the mouse handler, which never saw it
            // begin and would jump the cursor.
            NSSet *gpClaimed = [self gpClaimedTouches];
            for (UITouch *gpTouch in gpResume) {
                if (![gpClaimed containsObject:gpTouch]
                    && ![_deadTouches containsObject:gpTouch]) {
                    [_deadTouches addObject:gpTouch];
                }
            }
            if (_lsTouch != nil && [gpResume containsObject:_lsTouch]) {
                _lsTapDragged = YES;
                _lsTapStartDate = nil;
            }
            if (_rsTouch != nil && [gpResume containsObject:_rsTouch]) {
                _rsTapDragged = YES;
                _rsTapStartDate = nil;
            }
        }
    }
    // v2.59: redraws reset some layers' opacity/contents;
    // re-apply the chosen opacity (and twin artwork) last.
    // v2.62: size transforms re-apply here explicitly now
    // that opacity no longer does it as a side effect.
    [self gpApplyOpacity];
    [self gpApplySizeTransforms];
    if (gpHadInput || _gpClearedSendOwed) {
        _gpClearedSendOwed = NO; // Review-19 A1
        [_controllerSupport updateFinished:_controller];
    }
}


// For GCExtendedGamepad controls we move start, select, L3, and R3 to the button
- (void) setupExtendedGamepadControls {
    // Start with the default complex layout
    [self setupComplexControls];
    
    START_X = _controlArea.size.width * .95 + _controlArea.origin.x;
    START_Y = _controlArea.size.height * .9 + _controlArea.origin.y;
    SELECT_X = _controlArea.size.width * .05 + _controlArea.origin.x;
    SELECT_Y = _controlArea.size.height * .9 + _controlArea.origin.y;
    
    L3_Y = _controlArea.size.height * .85 + _controlArea.origin.y;
    R3_Y = _controlArea.size.height * .85 + _controlArea.origin.y;
    
    if (_iPad) {
        L3_X = _controlArea.size.width * .15 + _controlArea.origin.x;
        R3_X = _controlArea.size.width * .85 + _controlArea.origin.x;
    }
    else {
        L3_X = _controlArea.size.width * .25 + _controlArea.origin.x;
        R3_X = _controlArea.size.width * .75 + _controlArea.origin.x;
    }
}

// For GCGamepad controls we move triggers, start, and select
// to sit right above the analog sticks
- (void) setupGamepadControls {
    // Start with the default complex layout
    [self setupComplexControls];
    
    L2_Y = _controlArea.size.height * .75 + _controlArea.origin.y;
    L2_X = _controlArea.size.width * .05 + _controlArea.origin.x;
    
    R2_Y = _controlArea.size.height * .75 + _controlArea.origin.y;
    R2_X = _controlArea.size.width * .95 + _controlArea.origin.x;
    
    START_X = _controlArea.size.width * .95 + _controlArea.origin.x;
    START_Y = _controlArea.size.height * .95 + _controlArea.origin.y;
    SELECT_X = _controlArea.size.width * .05 + _controlArea.origin.x;
    SELECT_Y = _controlArea.size.height * .95 + _controlArea.origin.y;
    
    if (_iPad) {
        // The analog sticks are kept closer to the sides on iPad
        LS_CENTER_X = _controlArea.size.width * .15 + _controlArea.origin.x;
        RS_CENTER_X = _controlArea.size.width * .85 + _controlArea.origin.x;
    }
}

// For simple controls we move the triggers and buttons to the bottom
- (void) setupSimpleControls {
    // Start with the default complex layout
    [self setupComplexControls];
    
    START_Y = _controlArea.size.height * .9 + _controlArea.origin.y;
    SELECT_Y = _controlArea.size.height * .9 + _controlArea.origin.y;
    
    L2_Y = _controlArea.size.height * .9 + _controlArea.origin.y;
    L2_X = _controlArea.size.width * .1 + _controlArea.origin.x;

    R2_Y = _controlArea.size.height * .9 + _controlArea.origin.y;
    R2_X = _controlArea.size.width * .9 + _controlArea.origin.x;
    
    if (_iPad) {
        // Lower the D-pad and buttons on iPad
        D_PAD_CENTER_Y = _controlArea.size.height * .75 + _controlArea.origin.y;
        BUTTON_CENTER_Y = _controlArea.size.height * .75 + _controlArea.origin.y;
        
        // Move Start and Select closer to sides
        SELECT_X = _controlArea.size.width * .2 + _controlArea.origin.x;
        START_X = _controlArea.size.width * .8 + _controlArea.origin.x;
    }
    else {
        SELECT_X = _controlArea.size.width * .4 + _controlArea.origin.x;
        START_X = _controlArea.size.width * .6 + _controlArea.origin.x;
    }
}

- (void) setupComplexControls
{
    D_PAD_CENTER_X = _controlArea.size.width * .1 + _controlArea.origin.x;
    D_PAD_CENTER_Y = _controlArea.size.height * .60 + _controlArea.origin.y;
    BUTTON_CENTER_X = _controlArea.size.width * .9 + _controlArea.origin.x;
    BUTTON_CENTER_Y = _controlArea.size.height * .60 + _controlArea.origin.y;
    
    if (_iPad)
    {
        // The analog sticks are kept closer to the sides on iPad
        LS_CENTER_X = _controlArea.size.width * .22 + _controlArea.origin.x;
        LS_CENTER_Y = _controlArea.size.height * .80 + _controlArea.origin.y;
        RS_CENTER_X = _controlArea.size.width * .77 + _controlArea.origin.x;
        RS_CENTER_Y = _controlArea.size.height * .80 + _controlArea.origin.y;
    }
    else
    {
        LS_CENTER_X = _controlArea.size.width * .35 + _controlArea.origin.x;
        LS_CENTER_Y = _controlArea.size.height * .75 + _controlArea.origin.y;
        RS_CENTER_X = _controlArea.size.width * .65 + _controlArea.origin.x;
        RS_CENTER_Y = _controlArea.size.height * .75 + _controlArea.origin.y;
    }
    
    START_X = _controlArea.size.width * .9 + _controlArea.origin.x;
    START_Y = _controlArea.size.height * .9 + _controlArea.origin.y;
    SELECT_X = _controlArea.size.width * .1 + _controlArea.origin.x;
    SELECT_Y = _controlArea.size.height * .9 + _controlArea.origin.y;
    
    L1_Y = _controlArea.size.height * .27 + _controlArea.origin.y;
    L2_Y = _controlArea.size.height * .1 + _controlArea.origin.y;
    R1_Y = _controlArea.size.height * .27 + _controlArea.origin.y;
    R2_Y = _controlArea.size.height * .1 + _controlArea.origin.y;
    
    if (_iPad) {
        // Move L/R buttons closer to the side on iPad
        L1_X = _controlArea.size.width * .05 + _controlArea.origin.x;
        L2_X = _controlArea.size.width * .05 + _controlArea.origin.x;
        R1_X = _controlArea.size.width * .95 + _controlArea.origin.x;
        R2_X = _controlArea.size.width * .95 + _controlArea.origin.x;
    }
    else {
        L1_X = _controlArea.size.width * .1 + _controlArea.origin.x;
        L2_X = _controlArea.size.width * .1 + _controlArea.origin.x;
        R1_X = _controlArea.size.width * .9 + _controlArea.origin.x;
        R2_X = _controlArea.size.width * .9 + _controlArea.origin.x;
    }
}

- (void) drawButtons {
    if ([self gpFrosted]) {
        [self drawFrostedButtons];
        return;
    }
    // GameParks v2.20 colour artwork: the Xbox layout uses the
    // coloured ABXY set; the PS5 layout uses the coloured PlayStation
    // symbols (Cross in the A position, Circle for B, Square for X,
    // Triangle for Y). Same sizes as the buttons they replace, so the
    // cluster geometry is unchanged.
    BOOL xboxLayout = (_controllerLayout == 1);
    UIImage* aButtonImage = [UIImage imageNamed:(xboxLayout ? @"XboxA" : @"PsCross")];
    UIImage* bButtonImage = [UIImage imageNamed:(xboxLayout ? @"XboxB" : @"PsCircle")];
    UIImage* xButtonImage = [UIImage imageNamed:(xboxLayout ? @"XboxX" : @"PsSquare")];
    UIImage* yButtonImage = [UIImage imageNamed:(xboxLayout ? @"XboxY" : @"PsTriangle")];
    
    CGRect aButtonFrame = CGRectMake(BUTTON_CENTER_X - aButtonImage.size.width / 2, BUTTON_CENTER_Y + BUTTON_DIST, aButtonImage.size.width, aButtonImage.size.height);
    CGRect bButtonFrame = CGRectMake(BUTTON_CENTER_X + BUTTON_DIST, BUTTON_CENTER_Y - bButtonImage.size.height / 2, bButtonImage.size.width, bButtonImage.size.height);
    CGRect xButtonFrame = CGRectMake(BUTTON_CENTER_X - BUTTON_DIST - xButtonImage.size.width, BUTTON_CENTER_Y - xButtonImage.size.height/ 2, xButtonImage.size.width, xButtonImage.size.height);
    CGRect yButtonFrame = CGRectMake(BUTTON_CENTER_X - yButtonImage.size.width / 2, BUTTON_CENTER_Y - BUTTON_DIST - yButtonImage.size.height, yButtonImage.size.width, yButtonImage.size.height);
    
    // create A button
    _aButton.contents = (id) aButtonImage.CGImage;
    _aButton.frame = _swapABXY ? bButtonFrame : aButtonFrame;
    [_view.layer addSublayer:_aButton];
    
    // create B button
    _bButton.frame = _swapABXY ? aButtonFrame : bButtonFrame;
    _bButton.contents = (id) bButtonImage.CGImage;
    [_view.layer addSublayer:_bButton];
    
    // create X Button
    _xButton.frame = _swapABXY ? yButtonFrame : xButtonFrame;
    _xButton.contents = (id) xButtonImage.CGImage;
    [_view.layer addSublayer:_xButton];
    
    // create Y Button
    _yButton.frame = _swapABXY ? xButtonFrame : yButtonFrame;
    _yButton.contents = (id) yButtonImage.CGImage;
    [_view.layer addSublayer:_yButton];
    
    // create Down button
    UIImage* downButtonImage = [UIImage imageNamed:@"DownButton"];
    _downButton.frame = CGRectMake(D_PAD_CENTER_X - downButtonImage.size.width / 2, D_PAD_CENTER_Y + D_PAD_DIST, downButtonImage.size.width, downButtonImage.size.height);
    _downButton.contents = (id) downButtonImage.CGImage;
    [_view.layer addSublayer:_downButton];
    
    // create Right button
    UIImage* rightButtonImage = [UIImage imageNamed:@"RightButton"];
    _rightButton.frame = CGRectMake(D_PAD_CENTER_X + D_PAD_DIST, D_PAD_CENTER_Y - rightButtonImage.size.height / 2, rightButtonImage.size.width, rightButtonImage.size.height);
    _rightButton.contents = (id) rightButtonImage.CGImage;
    [_view.layer addSublayer:_rightButton];
    
    // create Up button
    UIImage* upButtonImage = [UIImage imageNamed:@"UpButton"];
    _upButton.frame = CGRectMake(D_PAD_CENTER_X - upButtonImage.size.width / 2, D_PAD_CENTER_Y - D_PAD_DIST - upButtonImage.size.height, upButtonImage.size.width, upButtonImage.size.height);
    _upButton.contents = (id) upButtonImage.CGImage;
    [_view.layer addSublayer:_upButton];
    
    // create Left button
    UIImage* leftButtonImage = [UIImage imageNamed:@"LeftButton"];
    _leftButton.frame = CGRectMake(D_PAD_CENTER_X - D_PAD_DIST - leftButtonImage.size.width, D_PAD_CENTER_Y - leftButtonImage.size.height / 2, leftButtonImage.size.width, leftButtonImage.size.height);
    _leftButton.contents = (id) leftButtonImage.CGImage;
    [_view.layer addSublayer:_leftButton];
}

// GameParks v2.28 frosted Xbox artwork. Same layers and flags as
// the stock layout — only frames and images change, so touch
// handling follows on its own. Decorative background circles are
// added first so the buttons draw and hit-test above them.
- (void) gpPlaceLayer:(CALayer*)layer image:(UIImage*)image centerX:(float)cx centerY:(float)cy {
    // v2.62: identity BEFORE frame — setting frame under a
    // scale transform corrupts bounds/position (undefined
    // per CALayer docs), which broke the layout on redraw
    // (rotation/stream restart) whenever size != 100%.
    layer.transform = CATransform3DIdentity;
    layer.frame = CGRectMake(cx - image.size.width / 2, cy - image.size.height / 2,
                             image.size.width, image.size.height);
    layer.contents = (id) image.CGImage;
    layer.opacity = [self gpBaseOpacity];
    [_view.layer addSublayer:layer];
}

- (void) drawFrostedButtons {
    [self gpPlaceLayer:_frostDpadBg image:[UIImage imageNamed:@"GpFrostDpadBg"]
               centerX:D_PAD_CENTER_X centerY:D_PAD_CENTER_Y];
    [self gpPlaceLayer:_frostAbxyBg image:[UIImage imageNamed:@"GpFrostAbxyBg"]
               centerX:BUTTON_CENTER_X centerY:BUTTON_CENTER_Y];

    // ABXY diamond inside the frosted circle (swap honoured the
    // same way as the stock layout).
    float dist = 38;
    CGRect aFrame = CGRectMake(BUTTON_CENTER_X - 25, BUTTON_CENTER_Y + dist - 25, 50, 50);
    CGRect bFrame = CGRectMake(BUTTON_CENTER_X + dist - 25, BUTTON_CENTER_Y - 25, 50, 50);
    CGRect xFrame = CGRectMake(BUTTON_CENTER_X - dist - 25, BUTTON_CENTER_Y - 25, 50, 50);
    CGRect yFrame = CGRectMake(BUTTON_CENTER_X - 25, BUTTON_CENTER_Y - dist - 25, 50, 50);
    _aButton.frame = _swapABXY ? bFrame : aFrame;
    _aButton.contents = (id) [UIImage imageNamed:@"GpFrostA"].CGImage;
    _aButton.opacity = [self gpBaseOpacity];
    [_view.layer addSublayer:_aButton];
    _bButton.frame = _swapABXY ? aFrame : bFrame;
    _bButton.contents = (id) [UIImage imageNamed:@"GpFrostB"].CGImage;
    _bButton.opacity = [self gpBaseOpacity];
    [_view.layer addSublayer:_bButton];
    _xButton.frame = _swapABXY ? yFrame : xFrame;
    _xButton.contents = (id) [UIImage imageNamed:@"GpFrostX"].CGImage;
    _xButton.opacity = [self gpBaseOpacity];
    [_view.layer addSublayer:_xButton];
    _yButton.frame = _swapABXY ? xFrame : yFrame;
    _yButton.contents = (id) [UIImage imageNamed:@"GpFrostY"].CGImage;
    _yButton.opacity = [self gpBaseOpacity];
    [_view.layer addSublayer:_yButton];

    // D-pad arrows on the frosted cross.
    [self gpPlaceLayer:_upButton image:[UIImage imageNamed:@"GpFrostUp"]
               centerX:D_PAD_CENTER_X centerY:D_PAD_CENTER_Y - 38];
    [self gpPlaceLayer:_downButton image:[UIImage imageNamed:@"GpFrostDown"]
               centerX:D_PAD_CENTER_X centerY:D_PAD_CENTER_Y + 38];
    [self gpPlaceLayer:_leftButton image:[UIImage imageNamed:@"GpFrostLeft"]
               centerX:D_PAD_CENTER_X - 38 centerY:D_PAD_CENTER_Y];
    [self gpPlaceLayer:_rightButton image:[UIImage imageNamed:@"GpFrostRight"]
               centerX:D_PAD_CENTER_X + 38 centerY:D_PAD_CENTER_Y];
}

- (void) drawStartSelect {
    if ([self gpFrosted]) {
        [self gpPlaceLayer:_selectButton image:[UIImage imageNamed:@"GpFrostBack"]
                   centerX:SELECT_X centerY:SELECT_Y];
        [self gpPlaceLayer:_frostGuide image:[UIImage imageNamed:@"GpFrostGuide"]
                   centerX:(SELECT_X + START_X) / 2 centerY:SELECT_Y - 4];
        [self gpPlaceLayer:_startButton image:[UIImage imageNamed:@"GpFrostStart"]
                   centerX:START_X centerY:START_Y];
        return;
    }
    // GameParks v2.20: in the Xbox layout these are View and Menu,
    // like a real Xbox controller; the PS5 layout keeps Start/Select.
    BOOL xboxLayout = (_controllerLayout == 1);
    // create Start button
    UIImage* startButtonImage = [UIImage imageNamed:(xboxLayout ? @"MenuButton" : @"StartButton")];
    _startButton.frame = CGRectMake(START_X - startButtonImage.size.width / 2, START_Y - startButtonImage.size.height / 2, startButtonImage.size.width, startButtonImage.size.height);
    _startButton.contents = (id) startButtonImage.CGImage;
    [_view.layer addSublayer:_startButton];
    
    // create Select button
    UIImage* selectButtonImage = [UIImage imageNamed:(xboxLayout ? @"ViewButton" : @"SelectButton")];
    _selectButton.frame = CGRectMake(SELECT_X - selectButtonImage.size.width / 2, SELECT_Y - selectButtonImage.size.height / 2, selectButtonImage.size.width, selectButtonImage.size.height);
    _selectButton.contents = (id) selectButtonImage.CGImage;
    [_view.layer addSublayer:_selectButton];
}

- (void) drawBumpers {
    if ([self gpFrosted]) {
        [self gpPlaceLayer:_l1Button image:[UIImage imageNamed:@"GpFrostLB"] centerX:L1_X centerY:L1_Y];
        [self gpPlaceLayer:_r1Button image:[UIImage imageNamed:@"GpFrostRB"] centerX:R1_X centerY:R1_Y];
        return;
    }
    // GameParks v2.19: the Xbox layout names its shoulders the
    // Xbox way — same circle artwork, same sizes, LT/LB/RB/RT
    // imagesets alongside the originals.
    // create L1 button
    UIImage* l1ButtonImage = [UIImage imageNamed:(_controllerLayout == 1 ? @"LB" : @"L1")];
    _l1Button.frame = CGRectMake(L1_X - l1ButtonImage.size.width / 2, L1_Y - l1ButtonImage.size.height / 2, l1ButtonImage.size.width, l1ButtonImage.size.height);
    _l1Button.contents = (id) l1ButtonImage.CGImage;
    [_view.layer addSublayer:_l1Button];
    
    // create R1 button
    UIImage* r1ButtonImage = [UIImage imageNamed:(_controllerLayout == 1 ? @"RB" : @"R1")];
    _r1Button.frame = CGRectMake(R1_X - r1ButtonImage.size.width / 2, R1_Y - r1ButtonImage.size.height / 2, r1ButtonImage.size.width, r1ButtonImage.size.height);
    _r1Button.contents = (id) r1ButtonImage.CGImage;
    [_view.layer addSublayer:_r1Button];
}

- (void) drawTriggers {
    if ([self gpFrosted]) {
        [self gpPlaceLayer:_l2Button image:[UIImage imageNamed:@"GpFrostLT"] centerX:L2_X centerY:L2_Y];
        [self gpPlaceLayer:_r2Button image:[UIImage imageNamed:@"GpFrostRT"] centerX:R2_X centerY:R2_Y];
        return;
    }
    // create L2 button (LT in the Xbox layout, as in drawBumpers)
    UIImage* l2ButtonImage = [UIImage imageNamed:(_controllerLayout == 1 ? @"LT" : @"L2")];
    _l2Button.frame = CGRectMake(L2_X - l2ButtonImage.size.width / 2, L2_Y - l2ButtonImage.size.height / 2, l2ButtonImage.size.width, l2ButtonImage.size.height);
    _l2Button.contents = (id) l2ButtonImage.CGImage;
    [_view.layer addSublayer:_l2Button];
    
    // create R2 button
    UIImage* r2ButtonImage = [UIImage imageNamed:(_controllerLayout == 1 ? @"RT" : @"R2")];
    _r2Button.frame = CGRectMake(R2_X - r2ButtonImage.size.width / 2, R2_Y - r2ButtonImage.size.height / 2, r2ButtonImage.size.width, r2ButtonImage.size.height);
    _r2Button.contents = (id) r2ButtonImage.CGImage;
    [_view.layer addSublayer:_r2Button];
}

- (void) drawSticks {
    if ([self gpFrosted]) {
        UIImage* outer = [UIImage imageNamed:@"GpFrostStickOuter"];
        [self gpPlaceLayer:_leftStickBackground image:outer centerX:LS_CENTER_X centerY:LS_CENTER_Y];
        [self gpPlaceLayer:_rightStickBackground image:outer centerX:RS_CENTER_X centerY:RS_CENTER_Y];
        UIImage* leftInner = [UIImage imageNamed:@"GpFrostStickL"];
        [self gpPlaceLayer:_leftStick image:leftInner centerX:LS_CENTER_X centerY:LS_CENTER_Y];
        UIImage* rightInner = [UIImage imageNamed:@"GpFrostStickR"];
        [self gpPlaceLayer:_rightStick image:rightInner centerX:RS_CENTER_X centerY:RS_CENTER_Y];
        _leftStick.cornerRadius = leftInner.size.width / 2;
        _rightStick.cornerRadius = rightInner.size.width / 2;
        _leftStick.borderWidth = 0.0f;
        _rightStick.borderWidth = 0.0f;
        STICK_INNER_SIZE = rightInner.size.width;
        _gpStickOuterBase = outer.size.width;
        STICK_OUTER_SIZE = _gpStickOuterBase * [self gpEffectiveSizeScale];
        return;
    }
    _leftStick.cornerRadius = 0.0f;
    _rightStick.cornerRadius = 0.0f;
    _leftStick.borderWidth = 0.0f;
    _rightStick.borderWidth = 0.0f;
    // create left analog stick
    UIImage* leftStickBgImage = [UIImage imageNamed:@"StickOuter"];
    _leftStickBackground.frame = CGRectMake(LS_CENTER_X - leftStickBgImage.size.width / 2, LS_CENTER_Y - leftStickBgImage.size.height / 2, leftStickBgImage.size.width, leftStickBgImage.size.height);
    _leftStickBackground.contents = (id) leftStickBgImage.CGImage;
    [_view.layer addSublayer:_leftStickBackground];
    
    UIImage* leftStickImage = [UIImage imageNamed:@"StickInner"];
    _leftStick.frame = CGRectMake(LS_CENTER_X - leftStickImage.size.width / 2, LS_CENTER_Y - leftStickImage.size.height / 2, leftStickImage.size.width, leftStickImage.size.height);
    _leftStick.contents = (id) leftStickImage.CGImage;
    [_view.layer addSublayer:_leftStick];
    
    // create right analog stick
    UIImage* rightStickBgImage = [UIImage imageNamed:@"StickOuter"];
    _rightStickBackground.frame = CGRectMake(RS_CENTER_X - rightStickBgImage.size.width / 2, RS_CENTER_Y - rightStickBgImage.size.height / 2, rightStickBgImage.size.width, rightStickBgImage.size.height);
    _rightStickBackground.contents = (id) rightStickBgImage.CGImage;
    [_view.layer addSublayer:_rightStickBackground];
    
    UIImage* rightStickImage = [UIImage imageNamed:@"StickInner"];
    _rightStick.frame = CGRectMake(RS_CENTER_X - rightStickImage.size.width / 2, RS_CENTER_Y - rightStickImage.size.height / 2, rightStickImage.size.width, rightStickImage.size.height);
    _rightStick.contents = (id) rightStickImage.CGImage;
    [_view.layer addSublayer:_rightStick];
    
    STICK_INNER_SIZE = rightStickImage.size.width;
    _gpStickOuterBase = rightStickBgImage.size.width;
    STICK_OUTER_SIZE = _gpStickOuterBase * [self gpEffectiveSizeScale];
}

- (void) drawL3R3 {
    UIImage* l3ButtonImage = [UIImage imageNamed:@"L3"];
    _l3Button.frame = CGRectMake(L3_X - l3ButtonImage.size.width / 2, L3_Y - l3ButtonImage.size.height / 2, l3ButtonImage.size.width, l3ButtonImage.size.height);
    _l3Button.contents = (id) l3ButtonImage.CGImage;
    _l3Button.cornerRadius = l3ButtonImage.size.width / 2;
    _l3Button.borderColor = [UIColor colorWithRed:15.f/255 green:160.f/255 blue:40.f/255 alpha:1.f].CGColor;
    [_view.layer addSublayer:_l3Button];
    
    UIImage* r3ButtonImage = [UIImage imageNamed:@"R3"];
    _r3Button.frame = CGRectMake(R3_X - r3ButtonImage.size.width / 2, R3_Y - r3ButtonImage.size.height / 2, r3ButtonImage.size.width, r3ButtonImage.size.height);
    _r3Button.contents = (id) r3ButtonImage.CGImage;
    _r3Button.cornerRadius = r3ButtonImage.size.width / 2;
    _r3Button.borderColor = [UIColor colorWithRed:15.f/255 green:160.f/255 blue:40.f/255 alpha:1.f].CGColor;
    [_view.layer addSublayer:_r3Button];
}

// GameParks v2.22: the Full layout's stick-press buttons. Same layers
// and tap-to-latch behaviour as drawL3R3 (which the Auto levels use
// with the stock 80pt artwork); these use GameParks' smaller 56pt set,
// labelled L3/R3 in the PS5 layout and LS/RS in the Xbox layout.
- (void) drawStickPressButtons {
    BOOL xboxLayout = (_controllerLayout == 1);
    UIImage* l3ButtonImage = [UIImage imageNamed:(xboxLayout ? @"GpLS" : @"GpL3")];
    _l3Button.frame = CGRectMake(L3_X - l3ButtonImage.size.width / 2, L3_Y - l3ButtonImage.size.height / 2, l3ButtonImage.size.width, l3ButtonImage.size.height);
    _l3Button.contents = (id) l3ButtonImage.CGImage;
    _l3Button.cornerRadius = l3ButtonImage.size.width / 2;
    _l3Button.borderColor = [UIColor colorWithRed:15.f/255 green:160.f/255 blue:40.f/255 alpha:1.f].CGColor;
    [_view.layer addSublayer:_l3Button];
    
    UIImage* r3ButtonImage = [UIImage imageNamed:(xboxLayout ? @"GpRS" : @"GpR3")];
    _r3Button.frame = CGRectMake(R3_X - r3ButtonImage.size.width / 2, R3_Y - r3ButtonImage.size.height / 2, r3ButtonImage.size.width, r3ButtonImage.size.height);
    _r3Button.contents = (id) r3ButtonImage.CGImage;
    _r3Button.cornerRadius = r3ButtonImage.size.width / 2;
    _r3Button.borderColor = [UIColor colorWithRed:15.f/255 green:160.f/255 blue:40.f/255 alpha:1.f].CGColor;
    [_view.layer addSublayer:_r3Button];
}

- (void) hideButtons {
    [_frostDpadBg removeFromSuperlayer];
    [_frostAbxyBg removeFromSuperlayer];
    [_aButton removeFromSuperlayer];
    [_bButton removeFromSuperlayer];
    [_xButton removeFromSuperlayer];
    [_yButton removeFromSuperlayer];
    [_upButton removeFromSuperlayer];
    [_downButton removeFromSuperlayer];
    [_leftButton removeFromSuperlayer];
    [_rightButton removeFromSuperlayer];
}

- (void) hideStartSelect {
    [_frostGuide removeFromSuperlayer];
    [_startButton removeFromSuperlayer];
    [_selectButton removeFromSuperlayer];
}

- (void) hideBumpers {
    [_l1Button removeFromSuperlayer];
    [_r1Button removeFromSuperlayer];
}

- (void) hideTriggers {
    [_l2Button removeFromSuperlayer];
    [_r2Button removeFromSuperlayer];
}

- (void) hideSticks {
    [_leftStickBackground removeFromSuperlayer];
    [_rightStickBackground removeFromSuperlayer];
    [_leftStick removeFromSuperlayer];
    [_rightStick removeFromSuperlayer];
}

- (void) hideL3R3 {
    [_l3Button removeFromSuperlayer];
    [_r3Button removeFromSuperlayer];
}

// v2.28: frosted pressed feedback — dim while held.
- (void) gpSetPressed:(CALayer*)layer pressed:(BOOL)pressed {
    if ([self gpFrosted]) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.opacity = [self gpBaseOpacity] * (pressed ? 0.55f : 1.0f);
        [CATransaction commit];
    }
}

// v2.28: stick-centre quick tap = momentary LS/RS press with a
// visual sink (green ring, LS/RS label) while it pulses.
- (void)gpRecomputeButtonFlags {
    int aggregate = _gpPulseFlags;
    for (NSNumber *flag in [_gpTouchFlags allValues]) {
        aggregate |= [flag intValue];
    }
    if (l3Set) aggregate |= LS_CLK_FLAG;
    if (r3Set) aggregate |= RS_CLK_FLAG;
    [_controllerSupport clearButtonFlag:_controller
        flags:A_FLAG | B_FLAG | X_FLAG | Y_FLAG | UP_FLAG | DOWN_FLAG
            | LEFT_FLAG | RIGHT_FLAG | LB_FLAG | RB_FLAG | PLAY_FLAG
            | BACK_FLAG | LS_CLK_FLAG | RS_CLK_FLAG];
    if (aggregate != 0) {
        [_controllerSupport setButtonFlag:_controller flags:aggregate];
    }
    // Audit IN-14: per-touch trigger values (side*256+value);
    // binary mode stores 255 exactly as shipped, analog mode
    // stores the slide-derived value. Max wins per side.
    int leftValue = 0, rightValue = 0;
    for (NSNumber *encoded in [_gpTouchTriggers allValues]) {
        int side = [encoded intValue] / 256;
        int value = [encoded intValue] % 256;
        if (side == 0) leftValue = MAX(leftValue, value);
        else rightValue = MAX(rightValue, value);
    }
    BOOL leftTrigger = leftValue > 0, rightTrigger = rightValue > 0;
    [_controllerSupport updateTriggers:_controller
                                  left:(unsigned char)leftValue
                                 right:(unsigned char)rightValue];
    // Review-20 A4: dimming derives from the same aggregate
    // as the flags. Per-touch gpSetPressed: undimmed a
    // button when one of two holding fingers lifted (the
    // other still held it down on the host), and a parked
    // finger's lift never recomputed opacity at all. Every
    // flag/trigger/clear path funnels through here, so the
    // layers now always match the sent state.
    if ([self gpFrosted]) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _aButton.opacity = [self gpBaseOpacity] * (((aggregate & A_FLAG)) ? 0.55f : 1.0f);
        _bButton.opacity = [self gpBaseOpacity] * (((aggregate & B_FLAG)) ? 0.55f : 1.0f);
        _xButton.opacity = [self gpBaseOpacity] * (((aggregate & X_FLAG)) ? 0.55f : 1.0f);
        _yButton.opacity = [self gpBaseOpacity] * (((aggregate & Y_FLAG)) ? 0.55f : 1.0f);
        _upButton.opacity = [self gpBaseOpacity] * (((aggregate & UP_FLAG)) ? 0.55f : 1.0f);
        _downButton.opacity = [self gpBaseOpacity] * (((aggregate & DOWN_FLAG)) ? 0.55f : 1.0f);
        _leftButton.opacity = [self gpBaseOpacity] * (((aggregate & LEFT_FLAG)) ? 0.55f : 1.0f);
        _rightButton.opacity = [self gpBaseOpacity] * (((aggregate & RIGHT_FLAG)) ? 0.55f : 1.0f);
        _startButton.opacity = [self gpBaseOpacity] * (((aggregate & PLAY_FLAG)) ? 0.55f : 1.0f);
        _selectButton.opacity = [self gpBaseOpacity] * (((aggregate & BACK_FLAG)) ? 0.55f : 1.0f);
        _l1Button.opacity = [self gpBaseOpacity] * (((aggregate & LB_FLAG)) ? 0.55f : 1.0f);
        _r1Button.opacity = [self gpBaseOpacity] * (((aggregate & RB_FLAG)) ? 0.55f : 1.0f);
        _l2Button.opacity = [self gpBaseOpacity] * ((leftTrigger) ? 0.55f : 1.0f);
        _r2Button.opacity = [self gpBaseOpacity] * ((rightTrigger) ? 0.55f : 1.0f);
        [CATransaction commit];
    }
}
- (void)gpTouchFlag:(UITouch *)touch flag:(int)flag {
    NSValue *key = [NSValue valueWithPointer:(__bridge const void *)touch];
    if (flag != 0) {
        _gpTouchFlags[key] = @(flag);
    } else {
        [_gpTouchFlags removeObjectForKey:key];
    }
    [self gpRecomputeButtonFlags];
}
- (void)gpClearTouch:(UITouch *)touch {
    NSValue *key = [NSValue valueWithPointer:(__bridge const void *)touch];
    [_gpTouchFlags removeObjectForKey:key];
    [_gpTouchTriggers removeObjectForKey:key];
    [self gpRecomputeButtonFlags];
}
- (void)gpTouchTrigger:(UITouch *)touch side:(int)side {
    [self gpTouchTrigger:touch side:side value:0xFF];
}
// Audit IN-14: analog trigger value for one touch.
- (void)gpTouchTrigger:(UITouch *)touch side:(int)side value:(int)value {
    NSValue *key = [NSValue valueWithPointer:(__bridge const void *)touch];
    _gpTouchTriggers[key] = @(side * 256 + MIN(MAX(value, 0), 255));
    [self gpRecomputeButtonFlags];
}
- (void)gpClearTouchTrigger:(UITouch *)touch {
    NSValue *key = [NSValue valueWithPointer:(__bridge const void *)touch];
    [_gpTouchTriggers removeObjectForKey:key];
    [self gpRecomputeButtonFlags];
}
// Audit IN-14: analog value from finger height on the trigger:
// centre of the pill is mid-travel, sliding up presses harder,
// down eases off. Only used when GPAnalogTriggers is on;
// otherwise triggers stay binary 0/255 exactly as shipped.
- (int)gpAnalogTriggerValueForTouch:(UITouch *)touch layer:(CALayer *)layer {
    if (![[NSUserDefaults standardUserDefaults] boolForKey:@"GPAnalogTriggers"]) {
        return 0xFF;
    }
    CGPoint loc = [touch locationInView:_view];
    float centreY = CGRectGetMidY(layer.frame);
    float travel = MAX(layer.frame.size.height, 40.0f);
    float fraction = 0.5f + (centreY - loc.y) / travel;
    return (int)lroundf(MIN(MAX(fraction, 0.15f), 1.0f) * 255.0f);
}

- (void) gpPulseStickClick:(BOOL)left {
    // Review-25: a superseded stream's OSC must not pulse
    // into the new session (see the timer guard below).
    if (![GPInputGate gpIsOwner:_controllerSupport]
        || [GPInputGate gpIsInputSuspended] // Review-31: lift behind panel
        || [GPInputGate gpIsTeardownSuppressed]) {
        return;
    }
    CALayer* stick = left ? _leftStick : _rightStick;
    int flag = left ? LS_CLK_FLAG : RS_CLK_FLAG;
    _gpPulseFlags |= flag;
    [self gpRecomputeButtonFlags];
    [_controllerSupport updateFinished:_controller];
    stick.contents = (id) [UIImage imageNamed:(left ? @"GpFrostStickLS" : @"GpFrostStickRS")].CGImage;
    stick.borderColor = [UIColor colorWithRed:60.f/255 green:220.f/255 blue:90.f/255 alpha:1.f].CGColor;
    stick.borderWidth = 3.0f;
    float gpPulseScale = [self gpEffectiveSizeScale] * 0.92f;
    stick.transform = CATransform3DMakeScale(gpPulseScale, gpPulseScale, 1.0f);
    _gpPulseVisualFlags |= flag; // Review-32
    [self gpApplyOpacity]; // v2.59: twin follows LS/RS artwork
    NSUInteger generation = left ? ++_gpPulseGenerationL : ++_gpPulseGenerationR;
    ControllerSupport* support = _controllerSupport;
    Controller* controller = _controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // Review-3 A5: a stale timer no-ops entirely. Clearing here
        // could clear a newer latch/pulse set after the layout
        // change that superseded this pulse; updateControls (A3)
        // already sent the cleared state for that change.
        if (generation != (left ? _gpPulseGenerationL : _gpPulseGenerationR)) {
            return;
        }
        self->_gpPulseFlags &= ~flag;
        [self gpRecomputeButtonFlags];
        // Review-25: superseded during the pulse gap —
        // clear locally (above, and the visual restore
        // below) but send nothing into the new session;
        // updateFinished: would re-report this stale
        // controller's arrival/state to the new host.
        if ([GPInputGate gpIsOwner:support]) {
            [support updateFinished:controller];
        }
        [self gpRestorePulseVisual:left]; // Review-32
    });
}

// v2.28: frosted clusters hit-test by nearest centre inside the
// background circle — no diagonal overlap ambiguity, no dead
// hole in the middle.
- (CALayer*) gpNearestLayer:(NSArray*)layers point:(CGPoint)point {
    CALayer* best = nil;
    float bestDist = FLT_MAX;
    for (CALayer* layer in layers) {
        CGPoint gpCentre = [self gpVisualCenterOfLayer:layer];
        float d = hypotf(point.x - gpCentre.x,
                         point.y - gpCentre.y);
        if (d < bestDist) {
            bestDist = d;
            best = layer;
        }
    }
    return best;
}

// Review-4 A-M5: claiming a slot a previous finger still holds
// parks that finger in _deadTouches, so it stays claimed until
// it lifts instead of leaking into mouse handling (a phantom
// click) when it does.
- (void)gpClaimSlot:(UITouch* __strong *)slot touch:(UITouch*)touch {
    if (*slot != nil && *slot != touch
        && ![_deadTouches containsObject:*slot]) {
        [_deadTouches addObject:*slot];
    }
    *slot = touch;
}

// Review-32: ABXY slot claim — the displaced finger is
// parked but keeps slide-transfer eligibility (see
// _gpParkedAbxyTouches), including slide off/back on.
- (void)gpClaimAbxySlot:(UITouch* __strong *)slot touch:(UITouch*)touch {
    if (*slot != nil && *slot != touch) {
        [_gpParkedAbxyTouches addObject:*slot];
    }
    [_gpParkedAbxyTouches removeObject:touch];
    [self gpClaimSlot:slot touch:touch];
}

// Review-32: ABXY flag at a location, shared by the
// live and parked slide-transfer paths so they can
// never disagree about the cluster geometry.
- (int)gpAbxyFlagAtLocation:(CGPoint)loc {
    if ([self gpFrosted]) {
        if (_frostAbxyBg.superlayer != nil
            && hypotf(loc.x - BUTTON_CENTER_X,
                      loc.y - BUTTON_CENTER_Y) < 76 * [self gpEffectiveSizeScale]) {
            CALayer* layer = [self gpNearestLayer:
                @[_aButton, _bButton, _xButton, _yButton]
                point:loc];
            return (layer == _aButton) ? A_FLAG
                : (layer == _bButton) ? B_FLAG
                : (layer == _xButton) ? X_FLAG : Y_FLAG;
        }
        return 0;
    }
    if (_aButton.superlayer != nil
        && [self gpLayer:_aButton containsPoint:loc]) {
        return A_FLAG;
    } else if (_bButton.superlayer != nil
               && [self gpLayer:_bButton containsPoint:loc]) {
        return B_FLAG;
    } else if (_xButton.superlayer != nil
               && [self gpLayer:_xButton containsPoint:loc]) {
        return X_FLAG;
    } else if (_yButton.superlayer != nil
               && [self gpLayer:_yButton containsPoint:loc]) {
        return Y_FLAG;
    }
    return 0;
}

// Review-14 A-F5: d-pad takeover clears the previous finger's
// direction — UP from finger one plus DOWN from finger two was
// sent as both until a move/up happened to clear them.
- (void)gpClaimDpadSlot:(UITouch *)touch {
    if (_dpadTouch != nil && _dpadTouch != touch) {
        [self gpTouchFlag:_dpadTouch flag:0];
        // Review-25: park it for resume (see the stacks).
        if (![_gpParkedDpadTouches containsObject:_dpadTouch]) {
            [_gpParkedDpadTouches addObject:_dpadTouch];
        }
    }
    // Review-15 A1: claim the slot itself — this called
    // gpClaimDpadSlot: again, recursing until stack overflow
    // on every d-pad touch.
    [self gpClaimSlot:&_dpadTouch touch:touch];
}

// Review-25: park a stick finger displaced by a second
// finger on the same stick (gpClaimSlot: also dead-parks
// it; the stack is what lets it resume).
- (void)gpParkDisplacedStickTouch:(UITouch *)displaced
                            stack:(NSMutableArray *)stack {
    if (displaced != nil && ![stack containsObject:displaced]) {
        [stack addObject:displaced];
    }
}

// Review-25: pop the newest parked finger that is still
// down. Ended/cancelled entries (lifted while parked, or
// lifting in the same event as the displacing finger) are
// discarded. The resumed finger leaves _deadTouches — it
// is live again.
- (UITouch *)gpResumeParkedTouch:(NSMutableArray *)stack {
    while (stack.count > 0) {
        UITouch *candidate = [stack lastObject];
        [stack removeLastObject];
        if (candidate.phase == UITouchPhaseEnded
            || candidate.phase == UITouchPhaseCancelled) {
            continue;
        }
        [_deadTouches removeObject:candidate];
        return candidate;
    }
    return nil;
}

// Review-30: 8-way frosted d-pad. The nearest-centre test
// could only ever report one direction, so diagonals were
// impossible. Sector by component: a direction engages
// when its component exceeds ~0.38 of the radius (a
// ~45-degree sector each way, centre dead zone inside
// 12 pt). gpTouchFlags carries the combined flag.
- (int) gpFrostedDpadFlagsAtLocation:(CGPoint)loc {
    float dx = loc.x - D_PAD_CENTER_X;
    float dy = loc.y - D_PAD_CENTER_Y;
    float radius = hypotf(dx, dy);
    float gpScale = [self gpEffectiveSizeScale];
    if (radius < 12 * gpScale || radius >= 68 * gpScale) {
        return 0;
    }
    int flags = 0;
    if (dy < -0.38f * radius) flags |= UP_FLAG;
    if (dy > 0.38f * radius) flags |= DOWN_FLAG;
    if (dx < -0.38f * radius) flags |= LEFT_FLAG;
    if (dx > 0.38f * radius) flags |= RIGHT_FLAG;
    return flags;
}

- (BOOL) gpHandleFrostedClusterTouch:(UITouch*)touch location:(CGPoint)loc {
    if (!_visible) {
        return NO;
    }
    // Audit IN-37: the guide button now sends Special/Home
    // (it was decorative and swallowed the tap). It claims
    // no slot: flag rides this touch, lift clears it via
    // the dead-touch path below.
    if (_frostGuide.superlayer != nil
        && [self gpLayer:_frostGuide containsPoint:loc]) {
        [self gpTouchFlag:touch flag:SPECIAL_FLAG];
        if (![_deadTouches containsObject:touch]) {
            [_deadTouches addObject:touch];
        }
        return YES;
    }
    if (_frostAbxyBg.superlayer != nil &&
        hypotf(loc.x - BUTTON_CENTER_X, loc.y - BUTTON_CENTER_Y) < 76 * [self gpEffectiveSizeScale]) {
        CALayer* layer = [self gpNearestLayer:@[_aButton, _bButton, _xButton, _yButton] point:loc];
        int flag = (layer == _aButton) ? A_FLAG : (layer == _bButton) ? B_FLAG :
                   (layer == _xButton) ? X_FLAG : Y_FLAG;
        [self gpTouchFlag:touch flag:flag];
        [self gpSetPressed:layer pressed:YES];
        if (layer == _aButton) [self gpClaimAbxySlot:&_aTouch touch:touch];
        else if (layer == _bButton) [self gpClaimAbxySlot:&_bTouch touch:touch];
        else if (layer == _xButton) [self gpClaimAbxySlot:&_xTouch touch:touch];
        else [self gpClaimAbxySlot:&_yTouch touch:touch];
        return YES;
    }
    if (_frostDpadBg.superlayer != nil &&
        hypotf(loc.x - D_PAD_CENTER_X, loc.y - D_PAD_CENTER_Y) < 68 * [self gpEffectiveSizeScale]) {
        [self gpClaimDpadSlot:touch];
        [self gpTouchFlag:touch
                     flag:[self gpFrostedDpadFlagsAtLocation:loc]];
        return YES;
    }
    return NO;
}

- (BOOL) handleTouchMovedEvent:touches {
    if (_gpEditingPositions) return NO; // v2.60: editor drags send no game input
    [GPInputGate gpRefreshModalSuspension]; // Review-31: modal lag
    BOOL updated = false;
    BOOL buttonTouch = false;
    float rsMaxX = RS_CENTER_X + STICK_OUTER_SIZE / 2;
    float rsMaxY = RS_CENTER_Y + STICK_OUTER_SIZE / 2;
    float rsMinX = RS_CENTER_X - STICK_OUTER_SIZE / 2;
    float rsMinY = RS_CENTER_Y - STICK_OUTER_SIZE / 2;
    float lsMaxX = LS_CENTER_X + STICK_OUTER_SIZE / 2;
    float lsMaxY = LS_CENTER_Y + STICK_OUTER_SIZE / 2;
    float lsMinX = LS_CENTER_X - STICK_OUTER_SIZE / 2;
    float lsMinY = LS_CENTER_Y - STICK_OUTER_SIZE / 2;
    // Safe-B: dead zone + sensitivity, read live so the
    // Settings / stream-menu sliders apply without a
    // restart. Unset keys are the shipped behaviour
    // exactly: STICK_DEAD_ZONE per axis, sensitivity 1.
    // Sensitivity scales after the dead zone and before
    // the unit clamp, so >100% reaches full deflection
    // sooner without ever passing a real stick's gate.
    NSUserDefaults* gpStickDefaults = [NSUserDefaults standardUserDefaults];
    float gpDeadZone = STICK_DEAD_ZONE;
    if ([gpStickDefaults objectForKey:@"GPControllerDeadZone"] != nil) {
        double gpDzPercent = [gpStickDefaults doubleForKey:@"GPControllerDeadZone"];
        if (isfinite(gpDzPercent)) {
            gpDeadZone = (float)(MIN(MAX(gpDzPercent, 0.0), 30.0) / 100.0);
        }
    }
    float gpSensitivity = 1.0f;
    if ([gpStickDefaults objectForKey:@"GPControllerSensitivity"] != nil) {
        double gpSensPercent = [gpStickDefaults doubleForKey:@"GPControllerSensitivity"];
        if (isfinite(gpSensPercent)) {
            gpSensitivity = (float)(MIN(MAX(gpSensPercent, 50.0), 150.0) / 100.0);
        }
    }
    // Audit IN-04: response curve (0 linear shipped, 1 soft
    // centre, 2 aggressive) + invert-Y, both opt-in.
    // (R-09's tuned-only rescale is subsumed by IN-12's
    // radial rescale below.)
    NSInteger gpCurve = MIN(MAX([gpStickDefaults integerForKey:@"GPStickCurve"], 0), 2);
    float gpCurveExponent = gpCurve == 1 ? 1.35f : (gpCurve == 2 ? 0.75f : 1.0f);
    BOOL gpInvertY = [gpStickDefaults boolForKey:@"GPInvertStickY"];

    for (UITouch* touch in touches) {
        CGPoint touchLocation = [touch locationInView:_view];
        float xLoc = touchLocation.x;
        float yLoc = touchLocation.y;
        if (touch == _lsTouch) {
            if (hypotf(xLoc - _lsTapStartPoint.x, yLoc - _lsTapStartPoint.y) > 12) {
                _lsTapDragged = YES;
            }
            if (xLoc > lsMaxX) xLoc = lsMaxX;
            if (xLoc < lsMinX) xLoc = lsMinX;
            if (yLoc > lsMaxY) yLoc = lsMaxY;
            if (yLoc < lsMinY) yLoc = lsMinY;
            
            _leftStick.position = CGPointMake(xLoc, yLoc); // v2.62: position, not frame-under-transform
            
            float xStickVal = (xLoc - LS_CENTER_X) / (lsMaxX - LS_CENTER_X);
            float yStickVal = (yLoc - LS_CENTER_Y) / (lsMaxY - LS_CENTER_Y);
            
            // Audit R-09/IN-12: radial dead zone with
            // rescaling — output continuous at the edge,
            // no 0 -> dead-zone jump, diagonals keep
            // their angle; curve/invert (IN-04) apply.
            float lsRawMagnitude = hypotf(xStickVal, yStickVal);
            if (lsRawMagnitude < gpDeadZone || lsRawMagnitude == 0) {
                xStickVal = 0; yStickVal = 0;
            } else {
                float scaled = (lsRawMagnitude - gpDeadZone)
                    / MAX(1.0f - gpDeadZone, 0.01f);
                scaled = powf(MIN(scaled, 1.0f), gpCurveExponent)
                    * gpSensitivity;
                xStickVal = xStickVal / lsRawMagnitude * scaled;
                yStickVal = yStickVal / lsRawMagnitude * scaled;
            }
            if (gpInvertY) yStickVal = -yStickVal;
            // Review-27: unit clamp — the box clamp above
            // lets a corner reach magnitude sqrt(2), past a
            // real stick's gate; scale the vector to 1.
            float lsMagnitude = hypotf(xStickVal, yStickVal);
            if (lsMagnitude > 1.0f) {
                xStickVal /= lsMagnitude;
                yStickVal /= lsMagnitude;
            }

            [_controllerSupport updateLeftStick:_controller x:0x7FFE * xStickVal y:0x7FFE * -yStickVal];
            
            updated = true;
        } else if (touch == _rsTouch) {
            if (hypotf(xLoc - _rsTapStartPoint.x, yLoc - _rsTapStartPoint.y) > 12) {
                _rsTapDragged = YES;
            }
            if (xLoc > rsMaxX) xLoc = rsMaxX;
            if (xLoc < rsMinX) xLoc = rsMinX;
            if (yLoc > rsMaxY) yLoc = rsMaxY;
            if (yLoc < rsMinY) yLoc = rsMinY;
            
            _rightStick.position = CGPointMake(xLoc, yLoc); // v2.62: position, not frame-under-transform
            
            float xStickVal = (xLoc - RS_CENTER_X) / (rsMaxX - RS_CENTER_X);
            float yStickVal = (yLoc - RS_CENTER_Y) / (rsMaxY - RS_CENTER_Y);
            
            // Audit R-09/IN-12: radial dead zone with
            // rescaling — output continuous at the edge,
            // no 0 -> dead-zone jump, diagonals keep
            // their angle; curve/invert (IN-04) apply.
            float rsRawMagnitude = hypotf(xStickVal, yStickVal);
            if (rsRawMagnitude < gpDeadZone || rsRawMagnitude == 0) {
                xStickVal = 0; yStickVal = 0;
            } else {
                float scaled = (rsRawMagnitude - gpDeadZone)
                    / MAX(1.0f - gpDeadZone, 0.01f);
                scaled = powf(MIN(scaled, 1.0f), gpCurveExponent)
                    * gpSensitivity;
                xStickVal = xStickVal / rsRawMagnitude * scaled;
                yStickVal = yStickVal / rsRawMagnitude * scaled;
            }
            if (gpInvertY) yStickVal = -yStickVal;
            float rsMagnitude = hypotf(xStickVal, yStickVal); // Review-27: see left stick
            if (rsMagnitude > 1.0f) {
                xStickVal /= rsMagnitude;
                yStickVal /= rsMagnitude;
            }

            [_controllerSupport updateRightStick:_controller x:0x7FFE * xStickVal y:0x7FFE * -yStickVal];
            
            updated = true;
        } else if (touch == _dpadTouch) {
            [self gpTouchFlag:touch flag:0]; // Review-14 A-F5/F7
            updated = true;
            
            // Allow the user to slide their finger to another d-pad button
            [self gpSetPressed:_upButton pressed:NO];
            [self gpSetPressed:_downButton pressed:NO];
            [self gpSetPressed:_leftButton pressed:NO];
            [self gpSetPressed:_rightButton pressed:NO];
            CALayer* dpadLayer = nil;
            if ([self gpFrosted]) {
                // Review-30: diagonal flags (see helper);
                // dimming derives from the aggregate in
                // gpRecomputeButtonFlags.
                [self gpTouchFlag:touch
                    flag:[self gpFrostedDpadFlagsAtLocation:touchLocation]];
                buttonTouch = true;
                continue;
            }
            if (dpadLayer == _upButton || (![self gpFrosted] && [self gpLayer:_upButton containsPoint:touchLocation])) {
                [self gpSetPressed:_upButton pressed:YES];
                [self gpTouchFlag:touch flag:UP_FLAG];
                updated = true;
            } else if (dpadLayer == _downButton || (![self gpFrosted] && [self gpLayer:_downButton containsPoint:touchLocation])) {
                [self gpSetPressed:_downButton pressed:YES];
                [self gpTouchFlag:touch flag:DOWN_FLAG];
                updated = true;
            } else if (dpadLayer == _leftButton || (![self gpFrosted] && [self gpLayer:_leftButton containsPoint:touchLocation])) {
                [self gpSetPressed:_leftButton pressed:YES];
                [self gpTouchFlag:touch flag:LEFT_FLAG];
                updated = true;
            } else if (dpadLayer == _rightButton || (![self gpFrosted] && [self gpLayer:_rightButton containsPoint:touchLocation])) {
                [self gpSetPressed:_rightButton pressed:YES];
                [self gpTouchFlag:touch flag:RIGHT_FLAG];
                updated = true;
            }
            
            buttonTouch = true;
        } else if (touch == _aTouch || touch == _bTouch
                   || touch == _xTouch || touch == _yTouch) {
            // Review-30: ABXY slide-transfer. A finger that
            // slides from one face button to another now
            // transfers its flag (the slot pointer stays —
            // flags aggregate per touch, and lift clears
            // whatever flag the touch currently carries).
            // Sliding off the cluster clears the flag;
            // sliding back on re-engages.
            int gpFlag = [self gpAbxyFlagAtLocation:touchLocation];
            [self gpTouchFlag:touch flag:gpFlag];
            updated = true;
            buttonTouch = true;
        } else if (touch == _startTouch || touch == _selectTouch
                   || touch == _l1Touch || touch == _r1Touch) {
            // Audit IN-06: sliding off releases, sliding back
            // re-engages — same rule ABXY/D-pad already had.
            // A slipped finger no longer leaves sprint/aim held.
            CALayer* layer = touch == _startTouch ? _startButton
                : touch == _selectTouch ? _selectButton
                : touch == _l1Touch ? _l1Button : _r1Button;
            int flag = touch == _startTouch ? PLAY_FLAG
                : touch == _selectTouch ? BACK_FLAG
                : touch == _l1Touch ? LB_FLAG : RB_FLAG;
            BOOL on = layer.superlayer != nil
                && [self gpLayer:layer containsPoint:touchLocation];
            [self gpTouchFlag:touch flag:on ? flag : 0];
            [self gpSetPressed:layer pressed:on];
            updated = true;
            buttonTouch = true;
        } else if (touch == _l2Touch || touch == _r2Touch) {
            CALayer* layer = touch == _l2Touch ? _l2Button : _r2Button;
            BOOL on = layer.superlayer != nil
                && [self gpLayer:layer containsPoint:touchLocation];
            if (on) {
                [self gpTouchTrigger:touch
                                side:touch == _l2Touch ? 0 : 1
                               value:[self gpAnalogTriggerValueForTouch:touch
                                                                  layer:layer]];
            } else {
                [self gpClearTouchTrigger:touch];
            }
            [self gpSetPressed:layer pressed:on];
            updated = true;
            buttonTouch = true;
        } else if (touch == _l3Touch) {
            buttonTouch = true;
        } else if (touch == _r3Touch) {
            buttonTouch = true;
        }
        else if ([_deadTouches containsObject:touch]) {
            // Review-31/32: a finger parked by an ABXY
            // slot takeover re-evaluates its slide-transfer
            // like a live ABXY finger — including sliding
            // off the cluster (flag clears) and back on
            // (re-engages). Eligibility is the parked set,
            // not the current flag: sliding off removes
            // the flag entry, and keying off it made
            // slide-off permanent until lift. Other parked
            // flags are held buttons and stay until
            // lift/resume.
            NSValue *gpKey = [NSValue valueWithPointer:
                (__bridge const void *)touch];
            int gpParkedFlag = [_gpTouchFlags[gpKey] intValue];
            if ([_gpParkedAbxyTouches containsObject:touch]
                || (gpParkedFlag & (A_FLAG | B_FLAG | X_FLAG | Y_FLAG))) {
                [_gpParkedAbxyTouches addObject:touch];
                [self gpTouchFlag:touch
                    flag:[self gpAbxyFlagAtLocation:touchLocation]];
            }
            updated = true;
        }
    }
    if (updated) {
        [_controllerSupport updateFinished:_controller];
    }
    return updated || buttonTouch;
}

- (BOOL)handleTouchDownEvent:touches {
    if (_gpEditingPositions) return NO; // v2.60: editor drags send no game input
    [GPInputGate gpRefreshModalSuspension]; // Review-31: modal lag
    BOOL updated = false;
    BOOL stickTouch = false;
    for (UITouch* touch in touches) {
        // Review-3 A8: handled-ness is per touch. The aggregate
        // flags made every later touch in the set skip the
        // dead-zone test once an earlier touch was handled.
        BOOL touchUpdated = false;
        BOOL touchStick = false;
        CGPoint touchLocation = [touch locationInView:_view];
        
        if ([self gpFrosted] && [self gpHandleFrostedClusterTouch:touch location:touchLocation]) {
            touchUpdated = true;
        } else if (_aButton.superlayer != nil && [self gpLayer:_aButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:A_FLAG];
            [self gpSetPressed:_aButton pressed:YES];
            [self gpClaimAbxySlot:&_aTouch touch:touch];
            touchUpdated = true;
        } else if (_bButton.superlayer != nil && [self gpLayer:_bButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:B_FLAG];
            [self gpSetPressed:_bButton pressed:YES];
            [self gpClaimAbxySlot:&_bTouch touch:touch];
            touchUpdated = true;
        } else if (_xButton.superlayer != nil && [self gpLayer:_xButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:X_FLAG];
            [self gpSetPressed:_xButton pressed:YES];
            [self gpClaimAbxySlot:&_xTouch touch:touch];
            touchUpdated = true;
        } else if (_yButton.superlayer != nil && [self gpLayer:_yButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:Y_FLAG];
            [self gpSetPressed:_yButton pressed:YES];
            [self gpClaimAbxySlot:&_yTouch touch:touch];
            touchUpdated = true;
        } else if (_upButton.superlayer != nil && [self gpLayer:_upButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:UP_FLAG];
            [self gpSetPressed:_upButton pressed:YES];
            [self gpClaimDpadSlot:touch];
            touchUpdated = true;
        } else if (_downButton.superlayer != nil && [self gpLayer:_downButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:DOWN_FLAG];
            [self gpSetPressed:_downButton pressed:YES];
            [self gpClaimDpadSlot:touch];
            touchUpdated = true;
        } else if (_leftButton.superlayer != nil && [self gpLayer:_leftButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:LEFT_FLAG];
            [self gpSetPressed:_leftButton pressed:YES];
            [self gpClaimDpadSlot:touch];
            touchUpdated = true;
        } else if (_rightButton.superlayer != nil && [self gpLayer:_rightButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:RIGHT_FLAG];
            [self gpSetPressed:_rightButton pressed:YES];
            [self gpClaimDpadSlot:touch];
            touchUpdated = true;
        } else if (_startButton.superlayer != nil && [self gpLayer:_startButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:PLAY_FLAG];
            [self gpSetPressed:_startButton pressed:YES];
            [self gpClaimSlot:&_startTouch touch:touch];
            touchUpdated = true;
        } else if (_selectButton.superlayer != nil && [self gpLayer:_selectButton containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:BACK_FLAG];
            [self gpSetPressed:_selectButton pressed:YES];
            [self gpClaimSlot:&_selectTouch touch:touch];
            touchUpdated = true;
        } else if (_l1Button.superlayer != nil && [self gpLayer:_l1Button containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:LB_FLAG];
            [self gpSetPressed:_l1Button pressed:YES];
            [self gpClaimSlot:&_l1Touch touch:touch];
            touchUpdated = true;
        } else if (_r1Button.superlayer != nil && [self gpLayer:_r1Button containsPoint:touchLocation]) {
            [self gpTouchFlag:touch flag:RB_FLAG];
            [self gpSetPressed:_r1Button pressed:YES];
            [self gpClaimSlot:&_r1Touch touch:touch];
            touchUpdated = true;
        } else if (_l2Button.superlayer != nil && [self gpLayer:_l2Button containsPoint:touchLocation]) {
            [self gpTouchTrigger:touch side:0
                           value:[self gpAnalogTriggerValueForTouch:touch layer:_l2Button]];
            [self gpSetPressed:_l2Button pressed:YES];
            [self gpClaimSlot:&_l2Touch touch:touch];
            touchUpdated = true;
        } else if (_r2Button.superlayer != nil && [self gpLayer:_r2Button containsPoint:touchLocation]) {
            [self gpTouchTrigger:touch side:1
                           value:[self gpAnalogTriggerValueForTouch:touch layer:_r2Button]];
            [self gpSetPressed:_r2Button pressed:YES];
            [self gpClaimSlot:&_r2Touch touch:touch];
            touchUpdated = true;
        } else if (_l3Button.superlayer != nil && [self gpLayer:_l3Button containsPoint:touchLocation]) {
            // Audit IN-07: hold mode (GPStickClickMode=1) makes
            // L3/R3 momentary press-and-hold; default keeps
            // the shipped tap-to-latch.
            if ([[NSUserDefaults standardUserDefaults] integerForKey:@"GPStickClickMode"] == 1) {
                [self gpTouchFlag:touch flag:LS_CLK_FLAG];
                _l3Button.borderWidth = 2.0f;
            } else {
                l3Set = !l3Set;
                _l3Button.borderWidth = l3Set ? 2.0f : 0.0f;
                [self gpRecomputeButtonFlags];
            }
            [self gpClaimSlot:&_l3Touch touch:touch];
            touchUpdated = true;
        } else if (_r3Button.superlayer != nil && [self gpLayer:_r3Button containsPoint:touchLocation]) {
            if ([[NSUserDefaults standardUserDefaults] integerForKey:@"GPStickClickMode"] == 1) {
                [self gpTouchFlag:touch flag:RS_CLK_FLAG];
                _r3Button.borderWidth = 2.0f;
            } else {
                r3Set = !r3Set;
                _r3Button.borderWidth = r3Set ? 2.0f : 0.0f;
                [self gpRecomputeButtonFlags];
            }
            [self gpClaimSlot:&_r3Touch touch:touch];
            touchUpdated = true;
        } else if (_leftStick.superlayer != nil && ([self gpLayer:_leftStick containsPoint:touchLocation] ||
                   hypotf(touchLocation.x - LS_CENTER_X, touchLocation.y - LS_CENTER_Y) < STICK_OUTER_SIZE / 2)) {
            // Audit IN-05: outer ring grabbable in every layout
            _lsTapStartPoint = touchLocation;
            _lsTapStartDate = [NSDate date];
            _lsTapDragged = NO;
            // Audit IN-07 hold mode: centre press holds LS
            // until lift (dragging off centre releases it in
            // the moved handler via _lsTapDragged check there
            // is not needed — the flag rides this touch and
            // clears on lift; stick movement still works).
            if ([self gpFrosted]
                && [[NSUserDefaults standardUserDefaults] integerForKey:@"GPStickClickMode"] == 1
                && hypotf(touchLocation.x - LS_CENTER_X,
                          touchLocation.y - LS_CENTER_Y)
                    < STICK_INNER_SIZE * 0.45f * [self gpEffectiveSizeScale]) {
                [self gpTouchFlag:touch flag:LS_CLK_FLAG];
                touchUpdated = true;
            }
            if (l3TouchStart != nil && ![self gpFrosted]) {
                // Find elapsed time and convert to milliseconds
                // Use (-) modifier to conversion since receiver is earlier than now
                double l3TouchTime = [l3TouchStart timeIntervalSinceNow] * -1000.0;
                if (l3TouchTime < STICK_CLICK_RATE) {
                    [self gpTouchFlag:touch flag:LS_CLK_FLAG];
                    touchUpdated = true;
                }
            }
            // Review-25: park the displaced finger for resume.
            if (_lsTouch != touch) {
                [self gpParkDisplacedStickTouch:_lsTouch
                                          stack:_gpParkedLsTouches];
            }
            [self gpClaimSlot:&_lsTouch touch:touch];
            touchStick = true;
            // Review-3 A9: send the initial deflection now (same
            // computation as the moved path) so grabbing the stick
            // ring registers without waiting for a move.
            [self handleTouchMovedEvent:[NSSet setWithObject:touch]];
        } else if (_rightStick.superlayer != nil && ([self gpLayer:_rightStick containsPoint:touchLocation] ||
                   hypotf(touchLocation.x - RS_CENTER_X, touchLocation.y - RS_CENTER_Y) < STICK_OUTER_SIZE / 2)) {
            _rsTapStartPoint = touchLocation;
            _rsTapStartDate = [NSDate date];
            _rsTapDragged = NO;
            if ([self gpFrosted]
                && [[NSUserDefaults standardUserDefaults] integerForKey:@"GPStickClickMode"] == 1
                && hypotf(touchLocation.x - RS_CENTER_X,
                          touchLocation.y - RS_CENTER_Y)
                    < STICK_INNER_SIZE * 0.45f * [self gpEffectiveSizeScale]) {
                [self gpTouchFlag:touch flag:RS_CLK_FLAG];
                touchUpdated = true;
            }
            if (r3TouchStart != nil && ![self gpFrosted]) {
                // Find elapsed time and convert to milliseconds
                // Use (-) modifier to conversion since receiver is earlier than now
                double r3TouchTime = [r3TouchStart timeIntervalSinceNow] * -1000.0;
                if (r3TouchTime < STICK_CLICK_RATE) {
                    [self gpTouchFlag:touch flag:RS_CLK_FLAG];
                    touchUpdated = true;
                }
            }
            // Review-25: park the displaced finger for resume.
            if (_rsTouch != touch) {
                [self gpParkDisplacedStickTouch:_rsTouch
                                          stack:_gpParkedRsTouches];
            }
            [self gpClaimSlot:&_rsTouch touch:touch];
            touchStick = true;
            [self handleTouchMovedEvent:[NSSet setWithObject:touch]];
        }
        if (!touchUpdated && !touchStick && [self isInDeadZone:touch]) {
            [_deadTouches addObject:touch];
            touchUpdated = true;
        }
        updated = updated || touchUpdated;
        stickTouch = stickTouch || touchStick;
    }
    if (updated) {
        [_controllerSupport updateFinished:_controller];
    }
    // Review-31: an OSC press is live input — it cancels
    // an in-flight paste. Resume-finger re-hit-tests
    // during suspension are excluded (paste already
    // cancelled by the suspension itself).
    if ((updated || stickTouch)
        && ![GPInputGate gpIsInputSuspended]
        && [GPInputGate gpIsOwner:_controllerSupport]) {
        [GPInputGate gpNoteLiveInput];
    }
    return updated || stickTouch;
}

- (BOOL)handleTouchUpEvent:touches {
    return [self handleTouchUpEvent:touches cancelled:NO];
}

- (BOOL)handleTouchUpEvent:(NSSet*)touches cancelled:(BOOL)cancelled {
    [GPInputGate gpRefreshModalSuspension]; // Review-31: modal lag
    BOOL updated = false;
    BOOL touched = false;
    for (UITouch* touch in touches) {
        if (touch == _aTouch) {
            [self gpSetPressed:_aButton pressed:NO];
            [self gpClearTouch:touch];
            _aTouch = nil;
            updated = true;
        } else if (touch == _bTouch) {
            [self gpSetPressed:_bButton pressed:NO];
            [self gpClearTouch:touch];
            _bTouch = nil;
            updated = true;
        } else if (touch == _xTouch) {
            [self gpSetPressed:_xButton pressed:NO];
            [self gpClearTouch:touch];
            _xTouch = nil;
            updated = true;
        } else if (touch == _yTouch) {
            [self gpSetPressed:_yButton pressed:NO];
            [self gpClearTouch:touch];
            _yTouch = nil;
            updated = true;
        } else if (touch == _dpadTouch) {
            [self gpSetPressed:_upButton pressed:NO];
            [self gpSetPressed:_downButton pressed:NO];
            [self gpSetPressed:_leftButton pressed:NO];
            [self gpSetPressed:_rightButton pressed:NO];
            [self gpClearTouch:touch];
            _dpadTouch = nil;
            // Review-25: a parked finger still down resumes
            // the d-pad from its current position (the moved
            // path recomputes its direction/flag).
            UITouch *gpResumed = [self gpResumeParkedTouch:_gpParkedDpadTouches];
            if (gpResumed != nil) {
                _dpadTouch = gpResumed;
                [self handleTouchMovedEvent:[NSSet setWithObject:gpResumed]];
            }
            updated = true;
        } else if (touch == _startTouch) {
            [self gpSetPressed:_startButton pressed:NO];
            [self gpClearTouch:touch];
            _startTouch = nil;
            updated = true;
        } else if (touch == _selectTouch) {
            [self gpSetPressed:_selectButton pressed:NO];
            [self gpClearTouch:touch];
            _selectTouch = nil;
            updated = true;
        } else if (touch == _l1Touch) {
            [self gpSetPressed:_l1Button pressed:NO];
            [self gpClearTouch:touch];
            _l1Touch = nil;
            updated = true;
        } else if (touch == _r1Touch) {
            [self gpSetPressed:_r1Button pressed:NO];
            [self gpClearTouch:touch];
            _r1Touch = nil;
            updated = true;
        } else if (touch == _l2Touch) {
            [self gpSetPressed:_l2Button pressed:NO];
            [self gpClearTouch:touch];
            _l2Touch = nil;
            updated = true;
        } else if (touch == _r2Touch) {
            [self gpSetPressed:_r2Button pressed:NO];
            [self gpClearTouch:touch];
            _r2Touch = nil;
            updated = true;
        } else if (touch == _lsTouch) {
            _leftStick.position = CGPointMake(LS_CENTER_X, LS_CENTER_Y); // v2.62
            [_controllerSupport updateLeftStick:_controller x:0 y:0];
            // Review-3 A6: a latched LS (l3Set) survives stick-up.
            [self gpClearTouch:touch]; // Review-14 A-F7 (latch survives via recompute)
            // Review-3 A7: a cancelled touch neither arms the
            // double-tap window nor pulses.
            // Audit IN-13: double-tap window arms only after
            // a short, small-movement tap — a fast re-grab
            // after a drag no longer clicks LS.
            BOOL gpWasTap = !cancelled && !_lsTapDragged
                && _lsTapStartDate != nil
                && [_lsTapStartDate timeIntervalSinceNow] * -1000.0 < 250;
            l3TouchStart = gpWasTap ? [NSDate date] : nil;
            BOOL gpPulse = !cancelled && [self gpFrosted] && !_lsTapDragged && _lsTapStartDate != nil
                && [[NSUserDefaults standardUserDefaults] integerForKey:@"GPStickClickMode"] != 1 &&
                [_lsTapStartDate timeIntervalSinceNow] * -1000.0 < 250 &&
                hypotf(_lsTapStartPoint.x - LS_CENTER_X, _lsTapStartPoint.y - LS_CENTER_Y) < STICK_INNER_SIZE * 0.45f * [self gpEffectiveSizeScale];
            _lsTapStartDate = nil;
            _lsTouch = nil;
            // Review-25: a parked finger still down resumes
            // the stick from its current position instead of
            // the stick staying zeroed under it. No tap date
            // and dragged=YES: its eventual lift is not a
            // centre tap and must not pulse.
            UITouch *gpResumed = [self gpResumeParkedTouch:_gpParkedLsTouches];
            if (gpResumed != nil) {
                _lsTouch = gpResumed;
                _lsTapStartPoint = [gpResumed locationInView:_view];
                _lsTapStartDate = nil;
                _lsTapDragged = YES;
                [self handleTouchMovedEvent:[NSSet setWithObject:gpResumed]];
            }
            if (gpPulse) {
                [self gpPulseStickClick:YES];
            }
            updated = true;
        } else if (touch == _rsTouch) {
            _rightStick.position = CGPointMake(RS_CENTER_X, RS_CENTER_Y); // v2.62
            [_controllerSupport updateRightStick:_controller x:0 y:0];
            [self gpClearTouch:touch];
            BOOL gpWasTap = !cancelled && !_rsTapDragged
                && _rsTapStartDate != nil
                && [_rsTapStartDate timeIntervalSinceNow] * -1000.0 < 250;
            r3TouchStart = gpWasTap ? [NSDate date] : nil;
            BOOL gpPulse = !cancelled && [self gpFrosted] && !_rsTapDragged && _rsTapStartDate != nil
                && [[NSUserDefaults standardUserDefaults] integerForKey:@"GPStickClickMode"] != 1 &&
                [_rsTapStartDate timeIntervalSinceNow] * -1000.0 < 250 &&
                hypotf(_rsTapStartPoint.x - RS_CENTER_X, _rsTapStartPoint.y - RS_CENTER_Y) < STICK_INNER_SIZE * 0.45f * [self gpEffectiveSizeScale];
            _rsTapStartDate = nil;
            _rsTouch = nil;
            // Review-25: parked-finger resume, as for LS.
            UITouch *gpResumed = [self gpResumeParkedTouch:_gpParkedRsTouches];
            if (gpResumed != nil) {
                _rsTouch = gpResumed;
                _rsTapStartPoint = [gpResumed locationInView:_view];
                _rsTapStartDate = nil;
                _rsTapDragged = YES;
                [self handleTouchMovedEvent:[NSSet setWithObject:gpResumed]];
            }
            if (gpPulse) {
                [self gpPulseStickClick:NO];
            }
            updated = true;
        }
        else if (touch == _l3Touch) {
            _l3Touch = nil;
            if ([[NSUserDefaults standardUserDefaults] integerForKey:@"GPStickClickMode"] == 1) {
                [self gpClearTouch:touch];
                _l3Button.borderWidth = l3Set ? 2.0f : 0.0f;
                updated = true;
            }
            touched = true;
        }
        else if (touch == _r3Touch) {
            _r3Touch = nil;
            if ([[NSUserDefaults standardUserDefaults] integerForKey:@"GPStickClickMode"] == 1) {
                [self gpClearTouch:touch];
                _r3Button.borderWidth = r3Set ? 2.0f : 0.0f;
                updated = true;
            }
            touched = true;
        }
        if ([_deadTouches containsObject:touch]) {
            [_deadTouches removeObject:touch];
            // Review-25: a parked finger lifting while parked
            // leaves its resume stack too.
            [_gpParkedLsTouches removeObject:touch];
            [_gpParkedRsTouches removeObject:touch];
            [_gpParkedDpadTouches removeObject:touch];
            [_gpParkedAbxyTouches removeObject:touch]; // Review-32
            [self gpClearTouch:touch]; // Review-14 A-F7 parked finger
            updated = true;
        }
    }
    if (updated) {
        [_controllerSupport updateFinished:_controller];
    }
    
    return updated || touched;
}

- (BOOL)handleTouchCancelledEvent:(NSSet*)touches {
    // Review-3 A7: only the cancelled stick's tap date is cleared
    // (inside the shared path, per matching touch) — cancelling
    // one stick must not disarm the other stick's tap.
    return [self handleTouchUpEvent:touches cancelled:YES];
}

// Review-3 A11: the touches in the set this object has NOT claimed
// (no button/stick slot, not a dead-zone touch). StreamView uses
// it to forward ended/cancelled mouse touches that arrive in the
// same set as OSC touches.
- (NSSet*)gpClaimedTouches {
    NSMutableSet* claimed = [NSMutableSet setWithArray:_deadTouches];
    for (UITouch* touch in @[_aTouch ?: [NSNull null], _bTouch ?: [NSNull null],
                             _xTouch ?: [NSNull null], _yTouch ?: [NSNull null],
                             _dpadTouch ?: [NSNull null], _lsTouch ?: [NSNull null],
                             _rsTouch ?: [NSNull null], _startTouch ?: [NSNull null],
                             _selectTouch ?: [NSNull null], _r1Touch ?: [NSNull null],
                             _r2Touch ?: [NSNull null], _r3Touch ?: [NSNull null],
                             _l1Touch ?: [NSNull null], _l2Touch ?: [NSNull null],
                             _l3Touch ?: [NSNull null]]) {
        if (touch != (id)[NSNull null]) {
            [claimed addObject:touch];
        }
    }
    return claimed;
}

- (NSSet*)gpUnclaimedTouches:(NSSet*)touches {
    NSMutableSet* unclaimed = [touches mutableCopy];
    [unclaimed minusSet:[self gpClaimedTouches]];
    return unclaimed;
}

// GameParks v2.60: controller position editor (see header).
// Groups are the draggable units: the ABXY and D-pad clusters
// move as one, sticks carry their background + inner cap,
// shoulders/back/start/L3/R3 move singly. Offsets shift the
// centre globals AND the layer frames together — every draw,
// hit-test, dead-zone, stick-tracking and cluster-radius
// path in this file reads one or the other, so input follows
// the artwork exactly. Opacity twins are sublayers (follow
// for free); size transforms are recomputed from the shifted
// centres by gpApplyOpacity at the end of updateControls and
// after each editor drag.
- (NSString*) gpPositionBucketKey {
    NSString* level = nil;
    if (_level == OnScreenControlsLevelFull) level = @"full";
    else if (_level == OnScreenControlsLevelSimple) level = @"simple";
    else return nil; // Off/Auto keep their shipped geometry
    return [NSString stringWithFormat:@"%@.%@", level,
            _controllerLayout == 1 ? @"xbox" : @"ps5"];
}

- (void) gpSetPositionsAppKey:(NSString*)appKey {
    _gpPositionsAppKey = [appKey copy];
}

// Safe-B: which positions a bucket shows. The per-game
// sheet's editor names its game explicitly; in-stream,
// the launch-published per-game positions win per
// bucket; every other case (including the standalone
// Settings preview, which has no controller support
// and must never show a stale stream's positions) is
// the global bucket exactly as shipped.
//
// Audit R-02: a per-game bucket is SPARSE — it holds
// only the groups that differ from the global bucket
// (an explicit [0,0] pins a group to its shipped spot
// against a moved global). Display therefore merges
// the per-game bucket OVER the global bucket per
// group, so groups the game never moved keep following
// the global positions instead of being frozen by a
// whole-bucket copy taken at first save.
- (NSDictionary*) gpGlobalOffsetsForBucket:(NSString*)bucket {
    id stored = [[NSUserDefaults standardUserDefaults]
        dictionaryForKey:[@"GPControllerPositions.v1."
            stringByAppendingString:bucket]];
    return [stored isKindOfClass:[NSDictionary class]] ? stored : @{};
}

- (NSDictionary*) gpMergedOffsets:(NSDictionary*)perGame
                       overGlobal:(NSDictionary*)global {
    NSMutableDictionary* merged = [global mutableCopy];
    for (NSString* group in perGame) {
        id pair = perGame[group];
        // Only a well-formed pair overrides the global
        // group; a mistyped entry must not block it.
        if ([pair isKindOfClass:[NSArray class]]
            && [pair count] == 2
            && [pair[0] isKindOfClass:[NSNumber class]]
            && [pair[1] isKindOfClass:[NSNumber class]]) {
            merged[group] = pair;
        }
    }
    return merged;
}

- (NSDictionary*) gpPersistedOffsetsForBucket:(NSString*)bucket {
    NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary* global = [self gpGlobalOffsetsForBucket:bucket];
    if (_gpPositionsAppKey.length > 0) {
        NSDictionary* all =
            [defaults dictionaryForKey:@"GPPerGameTouchPositionsV1"];
        id game = [all isKindOfClass:[NSDictionary class]]
            ? all[_gpPositionsAppKey] : nil;
        id stored = [game isKindOfClass:[NSDictionary class]]
            ? ((NSDictionary*)game)[bucket] : nil;
        if ([stored isKindOfClass:[NSDictionary class]]) {
            return [self gpMergedOffsets:stored overGlobal:global];
        }
        // This game never moved this bucket: it follows
        // the global bucket, so the editor starts from
        // what the game shows.
        return global;
    } else if (_controllerSupport != nil) {
        NSDictionary* active =
            [defaults dictionaryForKey:@"GPActiveStreamPositions"];
        id stored = [active isKindOfClass:[NSDictionary class]]
            ? active[bucket] : nil;
        if ([stored isKindOfClass:[NSDictionary class]]) {
            return [self gpMergedOffsets:stored overGlobal:global];
        }
    }
    return global;
}

// The offsets updateControls applies right now: the editor's
// working copy while editing (loaded per bucket on first
// visit, so switching PS5/Xbox or Full/Simple mid-edit keeps
// each bucket's unsaved drags), the persisted copy otherwise.
- (NSDictionary*) gpCurrentPositionOffsets {
    NSString* bucket = [self gpPositionBucketKey];
    if (bucket == nil) return @{};
    if (!_gpEditingPositions) {
        return [self gpPersistedOffsetsForBucket:bucket];
    }
    NSMutableDictionary* working = _gpEditOffsets[bucket];
    if (working == nil) {
        working = [NSMutableDictionary dictionary];
        NSDictionary* persisted = [self gpPersistedOffsetsForBucket:bucket];
        for (NSString* group in persisted) {
            id pair = persisted[group];
            // Element types too: the drag/save paths send
            // floatValue to both entries, and the store is
            // user defaults, not a trusted source.
            if ([pair isKindOfClass:[NSArray class]]
                && [pair count] == 2
                && [pair[0] isKindOfClass:[NSNumber class]]
                && [pair[1] isKindOfClass:[NSNumber class]]) {
                working[group] = [pair mutableCopy];
            }
        }
        _gpEditOffsets[bucket] = working;
    }
    return working;
}

- (NSArray<CALayer*>*) gpLayersForPositionGroup:(NSString*)group {
    if ([group isEqualToString:@"abxy"]) {
        return @[_frostAbxyBg, _aButton, _bButton, _xButton, _yButton];
    } else if ([group isEqualToString:@"dpad"]) {
        return @[_frostDpadBg, _upButton, _downButton, _leftButton, _rightButton];
    } else if ([group isEqualToString:@"ls"]) {
        return @[_leftStickBackground, _leftStick];
    } else if ([group isEqualToString:@"rs"]) {
        return @[_rightStickBackground, _rightStick];
    } else if ([group isEqualToString:@"lb"]) {
        return @[_l1Button];
    } else if ([group isEqualToString:@"lt"]) {
        return @[_l2Button];
    } else if ([group isEqualToString:@"rb"]) {
        return @[_r1Button];
    } else if ([group isEqualToString:@"rt"]) {
        return @[_r2Button];
    } else if ([group isEqualToString:@"back"]) {
        return @[_selectButton];
    } else if ([group isEqualToString:@"start"]) {
        return @[_startButton];
    } else if ([group isEqualToString:@"l3"]) {
        return @[_l3Button];
    } else if ([group isEqualToString:@"r3"]) {
        return @[_r3Button];
    }
    return @[];
}

- (CGPoint) gpPositionGroupCenter:(NSString*)group {
    if ([group isEqualToString:@"abxy"]) return CGPointMake(BUTTON_CENTER_X, BUTTON_CENTER_Y);
    if ([group isEqualToString:@"dpad"]) return CGPointMake(D_PAD_CENTER_X, D_PAD_CENTER_Y);
    if ([group isEqualToString:@"ls"]) return CGPointMake(LS_CENTER_X, LS_CENTER_Y);
    if ([group isEqualToString:@"rs"]) return CGPointMake(RS_CENTER_X, RS_CENTER_Y);
    if ([group isEqualToString:@"lb"]) return CGPointMake(L1_X, L1_Y);
    if ([group isEqualToString:@"lt"]) return CGPointMake(L2_X, L2_Y);
    if ([group isEqualToString:@"rb"]) return CGPointMake(R1_X, R1_Y);
    if ([group isEqualToString:@"rt"]) return CGPointMake(R2_X, R2_Y);
    if ([group isEqualToString:@"back"]) return CGPointMake(SELECT_X, SELECT_Y);
    if ([group isEqualToString:@"start"]) return CGPointMake(START_X, START_Y);
    if ([group isEqualToString:@"l3"]) return CGPointMake(L3_X, L3_Y);
    if ([group isEqualToString:@"r3"]) return CGPointMake(R3_X, R3_Y);
    return CGPointZero;
}

// Half-extent of a group's artwork (scaled), so clamping
// keeps the whole control on screen — a fixed 28pt centre
// margin clipped wide LB/LT pills at the left edge.
- (CGSize) gpPositionGroupHalfExtent:(NSString*)group {
    float scale = [self gpEffectiveSizeScale];
    float halfW = 28.0f, halfH = 28.0f;
    CGPoint centre = [self gpPositionGroupCenter:group];
    for (CALayer* layer in [self gpLayersForPositionGroup:group]) {
        if (layer.bounds.size.width <= 0) continue;
        float dx = fabsf((float)layer.position.x - (float)centre.x)
            + (float)layer.bounds.size.width * scale / 2.0f;
        float dy = fabsf((float)layer.position.y - (float)centre.y)
            + (float)layer.bounds.size.height * scale / 2.0f;
        halfW = MAX(halfW, dx);
        halfH = MAX(halfH, dy);
    }
    return CGSizeMake(halfW, halfH);
}

- (BOOL) gpPositionGroupVisible:(NSString*)group {
    for (CALayer* layer in [self gpLayersForPositionGroup:group]) {
        if (layer.superlayer != nil) return YES;
    }
    return NO;
}

// Shift one group's centre globals and its on-screen layer
// frames by the same delta. Hidden layers are skipped: their
// frames are rewritten from the globals when next drawn, and
// shifting a stale frame would accumulate across rebuilds.
- (void) gpShiftPositionGroup:(NSString*)group dx:(float)dx dy:(float)dy {
    if (dx == 0 && dy == 0) return;
    if ([group isEqualToString:@"abxy"]) { BUTTON_CENTER_X += dx; BUTTON_CENTER_Y += dy; }
    else if ([group isEqualToString:@"dpad"]) { D_PAD_CENTER_X += dx; D_PAD_CENTER_Y += dy; }
    else if ([group isEqualToString:@"ls"]) { LS_CENTER_X += dx; LS_CENTER_Y += dy; }
    else if ([group isEqualToString:@"rs"]) { RS_CENTER_X += dx; RS_CENTER_Y += dy; }
    else if ([group isEqualToString:@"lb"]) { L1_X += dx; L1_Y += dy; }
    else if ([group isEqualToString:@"lt"]) { L2_X += dx; L2_Y += dy; }
    else if ([group isEqualToString:@"rb"]) { R1_X += dx; R1_Y += dy; }
    else if ([group isEqualToString:@"rt"]) { R2_X += dx; R2_Y += dy; }
    else if ([group isEqualToString:@"back"]) { SELECT_X += dx; SELECT_Y += dy; }
    else if ([group isEqualToString:@"start"]) { START_X += dx; START_Y += dy; }
    else if ([group isEqualToString:@"l3"]) { L3_X += dx; L3_Y += dy; }
    else if ([group isEqualToString:@"r3"]) { R3_X += dx; R3_Y += dy; }
    else return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer* layer in [self gpLayersForPositionGroup:group]) {
        if (layer.superlayer != nil) {
            // v2.62: shift position, never frame — the size
            // transform may be live while editing, and frame
            // writes under it corrupt bounds.
            layer.position = CGPointMake(layer.position.x + dx,
                                         layer.position.y + dy);
        }
    }
    // The frosted guide is decorative and sits between BACK
    // and START; keep it at their midpoint when either moves.
    if (([group isEqualToString:@"back"] || [group isEqualToString:@"start"])
        && _frostGuide.superlayer != nil) {
        _frostGuide.position = CGPointMake((SELECT_X + START_X) / 2,
                                           (SELECT_Y + START_Y) / 2 - 4); // Audit IN-22: midpoint Y
    }
    [CATransaction commit];
}

- (void) gpApplyPositionOffsets {
    NSDictionary* offsets = [self gpCurrentPositionOffsets];
    if (offsets.count == 0
        || _controlArea.size.width <= 0 || _controlArea.size.height <= 0) {
        return;
    }
    // Audit D-18: only known groups apply (whitelist,
    // capped), and offsets saved at a different aspect
    // are rescaled so a control keeps its place as a
    // fraction of the width instead of drifting with
    // the height fraction alone.
    static NSSet<NSString*>* gpKnownGroups = nil;
    static dispatch_once_t gpKnownOnce;
    dispatch_once(&gpKnownOnce, ^{
        gpKnownGroups = [NSSet setWithArray:@[
            @"abxy", @"dpad", @"ls", @"rs", @"lb", @"lt",
            @"rb", @"rt", @"back", @"start", @"l3", @"r3"]];
    });
    float gpAspectScale = 1.0f;
    NSString* gpBucket = [self gpPositionBucketKey];
    if (gpBucket != nil && !_gpEditingPositions) {
        double savedAspect = [[NSUserDefaults standardUserDefaults]
            doubleForKey:[@"GPControllerPositionsAspect.v1."
                stringByAppendingString:gpBucket]];
        double currentAspect = _controlArea.size.width
            / _controlArea.size.height;
        if (savedAspect > 0.2 && savedAspect < 5.0
            && currentAspect > 0) {
            gpAspectScale = (float)MIN(MAX(
                currentAspect / savedAspect, 0.5), 2.0);
        }
    }
    NSUInteger gpApplied = 0;
    for (NSString* group in offsets) {
        if (![gpKnownGroups containsObject:group]
            || gpApplied >= 12) {
            continue;
        }
        gpApplied++;
        id pair = offsets[group];
        if (![pair isKindOfClass:[NSArray class]] || [pair count] != 2
            || ![pair[0] isKindOfClass:[NSNumber class]]
            || ![pair[1] isKindOfClass:[NSNumber class]]) {
            continue;
        }
        float fx = [pair[0] floatValue];
        float fy = [pair[1] floatValue];
        if (!isfinite(fx) || !isfinite(fy)) continue;
        fx = MIN(MAX(fx, -0.6f), 0.6f);
        fy = MIN(MAX(fy * gpAspectScale, -0.6f), 0.6f);
        float dx = fx * _controlArea.size.width;
        float dy = fy * _controlArea.size.height;
        // Audit IN-02: the fraction clamp alone can still land
        // a centre off-screen when the saved bucket is
        // reapplied at a different size/orientation (or on
        // iPad, where the control area is the bottom half),
        // leaving the cluster unreachable. Clamp the applied
        // centre on-screen with the same 28 pt rule the drag
        // editor uses (gpMovePositionGroup:byDelta:).
        CGPoint centre = [self gpPositionGroupCenter:group];
        CGSize bounds = _view.bounds.size;
        CGSize half = [self gpPositionGroupHalfExtent:group];
        if (bounds.width > half.width * 2) {
            dx = MIN(MAX(dx, (float)half.width - centre.x),
                     bounds.width - (float)half.width - centre.x);
        }
        if (bounds.height > half.height * 2) {
            dy = MIN(MAX(dy, (float)half.height - centre.y),
                     bounds.height - (float)half.height - centre.y);
        }
        [self gpShiftPositionGroup:group dx:dx dy:dy];
    }
}

// v2.67: keep every visible group's whole artwork inside
// the control area, defaults included. The IN-02 clamp
// only ran for saved position offsets, so the default
// LB/LT centres (7% width) left the wide 118pt frosted
// pills clipped at the left edge (RB/RT mirrored), worse
// at size >100%. Shift centre globals + layers together
// (gpShiftPositionGroup), so hit-testing follows artwork.
// Skipped while editing positions: the editor owns drags
// and its own on-screen clamp.
- (void) gpClampGroupsToControlArea {
    if (_gpEditingPositions
        || _controlArea.size.width <= 0
        || _controlArea.size.height <= 0) {
        return;
    }
    float margin = 2.0f;
    float minX = (float)_controlArea.origin.x + margin;
    float maxX = (float)(_controlArea.origin.x
        + _controlArea.size.width) - margin;
    float minY = (float)_controlArea.origin.y + margin;
    float maxY = (float)(_controlArea.origin.y
        + _controlArea.size.height) - margin;
    for (NSString* group in @[@"abxy", @"dpad", @"ls", @"rs",
                              @"lb", @"lt", @"rb", @"rt",
                              @"back", @"start", @"l3", @"r3"]) {
        if (![self gpPositionGroupVisible:group]) continue;
        CGPoint centre = [self gpPositionGroupCenter:group];
        CGSize half = [self gpPositionGroupHalfExtent:group];
        float dx = 0, dy = 0;
        if (half.width * 2 < maxX - minX) {
            if (centre.x - half.width < minX) {
                dx = minX - ((float)centre.x - (float)half.width);
            } else if (centre.x + half.width > maxX) {
                dx = maxX - ((float)centre.x + (float)half.width);
            }
        }
        if (half.height * 2 < maxY - minY) {
            if (centre.y - half.height < minY) {
                dy = minY - ((float)centre.y - (float)half.height);
            } else if (centre.y + half.height > maxY) {
                dy = maxY - ((float)centre.y + (float)half.height);
            }
        }
        [self gpShiftPositionGroup:group dx:dx dy:dy];
    }
}

+ (instancetype) gpPreviewControlsWithView:(UIView*)view swapABXY:(BOOL)swapABXY {
    // Settings-side preview: no ControllerSupport, so nothing
    // here can claim the input gate or send to a host; every
    // send path messages the nil support/controller. The
    // editor never forwards touches to the touch handlers.
    OnScreenControls* controls = [[self alloc] initWithView:view
                                             controllerSup:nil
                                              streamConfig:nil];
    controls->_swapABXY = swapABXY;
    return controls;
}

- (void) gpSetLevelRaw:(NSInteger)level {
    [self setLevel:(OnScreenControlsLevel)level];
}

- (NSInteger) gpLevelRaw {
    return (NSInteger)_level;
}

- (void) gpBeginPositionEditing {
    _gpEditOffsets = [NSMutableDictionary dictionary];
    _gpEditingPositions = YES;
    [self gpCurrentPositionOffsets]; // load the current bucket
    // Rebuild once: clears any held input so nothing stays
    // pressed on the host while dragging, and applies the
    // working offsets (== persisted, so no visual jump).
    if (_visible) {
        [self updateControls];
    }
}

- (void) gpEndPositionEditingSave:(BOOL)save {
    if (save && _gpEditingPositions) {
        NSUserDefaults* defaults = [NSUserDefaults standardUserDefaults];
        // Safe-B: where this Save lands. The per-game
        // sheet's editor names its game; in-stream, a
        // running per-game override absorbs the positions
        // (the layout precedent) so the globals every
        // other game uses stay untouched. The standalone
        // Settings preview (no controller support, no
        // game named) writes the globals as shipped —
        // a stale active-stream key must never redirect it.
        NSString* gpAppKey = _gpPositionsAppKey;
        if (gpAppKey.length == 0 && _controllerSupport != nil) {
            gpAppKey = [defaults stringForKey:@"GPActiveStreamAppKey"];
        }
        NSMutableDictionary* gpGamePositions = nil;
        NSMutableDictionary* gpAllPositions = nil;
        if (gpAppKey.length > 0) {
            id storedAll = [defaults
                objectForKey:@"GPPerGameTouchPositionsV1"];
            if (storedAll != nil
                && ![storedAll isKindOfClass:[NSDictionary class]]) {
                // D-04: quarantine a mistyped top-level
                // store instead of overwriting it blind.
                NSString* backupKey =
                    @"GPPerGameTouchPositionsV1.malformedBackup";
                if ([defaults objectForKey:backupKey] == nil) {
                    [defaults setObject:storedAll forKey:backupKey];
                }
                storedAll = nil;
            }
            gpAllPositions = [storedAll isKindOfClass:[NSDictionary class]]
                ? [storedAll mutableCopy]
                : [NSMutableDictionary dictionary];
            id storedGame = gpAllPositions[gpAppKey];
            gpGamePositions = [storedGame isKindOfClass:[NSDictionary class]]
                ? [storedGame mutableCopy]
                : [NSMutableDictionary dictionary];
        }
        for (NSString* bucket in _gpEditOffsets) {
            NSDictionary* working = _gpEditOffsets[bucket];
            NSMutableDictionary* cleaned = [NSMutableDictionary dictionary];
            if (gpGamePositions != nil) {
                // Audit R-02: store only the sparse diff
                // from the global bucket. The working copy
                // started as global merged with this game's
                // sparse bucket; writing it whole copied
                // every global position into the game, so
                // later global changes stopped applying to
                // groups the user never dragged here. A
                // group equal to global is dropped (it
                // follows global again); a group dragged
                // to [0,0] against a moved global differs
                // and is kept as an explicit pin. Saving
                // with no drags therefore creates no
                // per-game positions at all.
                NSDictionary* global =
                    [self gpGlobalOffsetsForBucket:bucket];
                for (NSString* group in working) {
                    NSArray* pair = working[group];
                    if ([pair count] != 2) continue;
                    float fx = [pair[0] floatValue];
                    float fy = [pair[1] floatValue];
                    if (!isfinite(fx) || !isfinite(fy)) continue;
                    float gx = 0, gy = 0;
                    id globalPair = global[group];
                    if ([globalPair isKindOfClass:[NSArray class]]
                        && [globalPair count] == 2
                        && [globalPair[0] isKindOfClass:[NSNumber class]]
                        && [globalPair[1] isKindOfClass:[NSNumber class]]) {
                        gx = [globalPair[0] floatValue];
                        gy = [globalPair[1] floatValue];
                        if (!isfinite(gx)) gx = 0;
                        if (!isfinite(gy)) gy = 0;
                    }
                    if (fabsf(fx - gx) > 0.0005f
                        || fabsf(fy - gy) > 0.0005f) {
                        cleaned[group] = pair;
                    }
                }
                // Merge per bucket: buckets this edit never
                // visited keep the game's saved positions;
                // an emptied bucket drops back to global.
                if (cleaned.count == 0) {
                    [gpGamePositions removeObjectForKey:bucket];
                } else {
                    gpGamePositions[bucket] = cleaned;
                }
            } else {
                for (NSString* group in working) {
                    NSArray* pair = working[group];
                    if ([pair count] == 2
                        && (fabsf([pair[0] floatValue]) > 0.0005f
                            || fabsf([pair[1] floatValue]) > 0.0005f)) {
                        cleaned[group] = pair;
                    }
                }
                NSString* key = [@"GPControllerPositions.v1."
                    stringByAppendingString:bucket];
                if (cleaned.count == 0) {
                    [defaults removeObjectForKey:key];
                } else {
                    [defaults setObject:cleaned forKey:key];
                }
                // Audit D-18: remember the aspect these
                // fractions were saved at.
                if (_controlArea.size.height > 0) {
                    [defaults setDouble:
                        _controlArea.size.width
                            / _controlArea.size.height
                        forKey:[@"GPControllerPositionsAspect.v1."
                            stringByAppendingString:bucket]];
                }
            }
        }
        if (gpGamePositions != nil) {
            if (gpGamePositions.count == 0) {
                [gpAllPositions removeObjectForKey:gpAppKey];
            } else {
                gpAllPositions[gpAppKey] = gpGamePositions;
            }
            [defaults setObject:gpAllPositions
                         forKey:@"GPPerGameTouchPositionsV1"];
            if (_controllerSupport != nil) {
                // The rebuild after the editor reads the
                // transient key; keep it describing the
                // positions just saved for this stream.
                if (gpGamePositions.count == 0) {
                    [defaults removeObjectForKey:@"GPActiveStreamPositions"];
                } else {
                    [defaults setObject:gpGamePositions
                                 forKey:@"GPActiveStreamPositions"];
                }
            }
        }
    }
    _gpEditingPositions = NO;
    _gpEditOffsets = nil;
}

- (void) gpResetPositionEditing {
    NSString* bucket = [self gpPositionBucketKey];
    if (bucket == nil || !_gpEditingPositions) return;
    _gpEditOffsets[bucket] = [NSMutableDictionary dictionary];
    if (_visible) {
        [self updateControls];
    }
}

- (void) gpReloadPositions {
    if (_visible) {
        [self updateControls];
    }
}

- (NSString*) gpPositionGroupAtPoint:(CGPoint)point {
    // Small singles first, clusters next, sticks last (their
    // backgrounds are the largest targets and overlap least
    // when checked after everything they might cover).
    NSArray<NSString*>* order = @[@"lb", @"lt", @"rb", @"rt",
                                  @"back", @"start", @"l3", @"r3",
                                  @"abxy", @"dpad", @"ls", @"rs"];
    for (NSString* group in order) {
        for (CALayer* layer in [self gpLayersForPositionGroup:group]) {
            if (layer.superlayer != nil
                && [self gpLayer:layer containsPoint:point]) {
                return group;
            }
        }
    }
    // Near miss: nearest visible centre within a finger's
    // reach, so the small BACK/START pills are grabbable.
    NSString* best = nil;
    float bestDist = 72.0f;
    for (NSString* group in order) {
        if (![self gpPositionGroupVisible:group]) continue;
        CGPoint centre = [self gpPositionGroupCenter:group];
        float dist = hypotf(point.x - centre.x, point.y - centre.y);
        if (dist < bestDist) {
            bestDist = dist;
            best = group;
        }
    }
    return best;
}

- (CGPoint) gpMovePositionGroup:(NSString*)group byDelta:(CGPoint)delta {
    if (!_gpEditingPositions || group == nil
        || [self gpPositionBucketKey] == nil
        || _controlArea.size.width <= 0 || _controlArea.size.height <= 0) {
        return [self gpPositionGroupCenter:group];
    }
    // Keep the centre reachable on screen whatever the size
    // slider does to the artwork around it.
    CGPoint centre = [self gpPositionGroupCenter:group];
    CGSize bounds = _view.bounds.size;
    CGSize half = [self gpPositionGroupHalfExtent:group];
    float dx = (float)delta.x;
    float dy = (float)delta.y;
    if (bounds.width > half.width * 2) {
        dx = MIN(MAX(dx, (float)half.width - centre.x),
                 bounds.width - (float)half.width - centre.x);
    }
    if (bounds.height > half.height * 2) {
        dy = MIN(MAX(dy, (float)half.height - centre.y),
                 bounds.height - (float)half.height - centre.y);
    }
    [self gpShiftPositionGroup:group dx:dx dy:dy];
    NSMutableDictionary* working =
        (NSMutableDictionary*)[self gpCurrentPositionOffsets];
    NSArray* pair = working[group] ?: @[@0, @0];
    working[group] = @[@([pair[0] floatValue] + dx / _controlArea.size.width),
                       @([pair[1] floatValue] + dy / _controlArea.size.height)];
    // Re-apply size transforms after the drag; spread is
    // geometry-derived (R-05), so this only re-asserts the
    // scale on the moved layers, never drifts them.
    [self gpApplySizeTransforms];
    return [self gpPositionGroupCenter:group];
}

- (BOOL) isInDeadZone:(UITouch*) touch {
    if ([self gpFrosted]) {
        // v2.28: dead zones hug the drawn clusters only, so
        // empty screen area still reaches mouse/touch handling.
        CGPoint loc = [touch locationInView:_view];
        for (CALayer* layer in @[_frostDpadBg, _frostAbxyBg, _frostGuide,
                                 _leftStickBackground, _rightStickBackground,
                                 _l1Button, _l2Button, _r1Button, _r2Button,
                                 _selectButton, _startButton]) {
            if (layer.superlayer != nil &&
                // v2.62: layer.frame already includes the size
                // transform; the old extra (scale-1)*size/2
                // term double-counted it and dead zones
                // swallowed most of the screen at 130%.
                CGRectContainsPoint(CGRectInset(layer.frame,
                    -(DEAD_ZONE_PADDING * [self gpEffectiveSizeScale]),
                    -(DEAD_ZONE_PADDING * [self gpEffectiveSizeScale])), loc)) {
                return true;
            }
        }
        return false;
    }
    // Audit IN-05: non-frosted dead zones hug the drawn
    // controls (frame + padding, like frosted) instead of
    // rectangles extending to the screen edges/bottom, which
    // swallowed mouse touches over huge empty areas. The
    // stick backgrounds are included, and their outer ring
    // is grabbable now, so no dead-but-ungrabbable ring.
    CGPoint loc = [touch locationInView:_view];
    float gpPad = DEAD_ZONE_PADDING * [self gpEffectiveSizeScale];
    for (CALayer* layer in [self gpAllControlLayers]) {
        if (layer.superlayer != nil
            && CGRectContainsPoint(CGRectInset(layer.frame, -gpPad, -gpPad), loc)) {
            return true;
        }
    }
    return false;
}

- (BOOL) isDpadDeadZone:(UITouch*) touch {
    return [self isDeadZone:touch
                     startX:_view.frame.origin.x
                     startY:_upButton.frame.origin.y
                       endX:_rightButton.frame.origin.x + _rightButton.frame.size.width
                       endY:_view.frame.origin.y + _view.frame.size.height];
}

- (BOOL) isAbxyDeadZone:(UITouch*) touch {
    return [self isDeadZone:touch
                     startX:_xButton.frame.origin.x
                     startY:_yButton.frame.origin.y
                       endX:_view.frame.origin.x + _view.frame.size.width
                       endY:_view.frame.origin.y + _view.frame.size.height];
}

- (BOOL) isBumperDeadZone:(UITouch*) touch {
    return [self isDeadZone:touch
                     startX:_view.frame.origin.x
                     startY:_l2Button.frame.origin.y + _l2Button.frame.size.height
                       endX:_l1Button.frame.origin.x + _l1Button.frame.size.width
                       endY:_upButton.frame.origin.y]
    || [self isDeadZone:touch
                 startX:_r2Button.frame.origin.x
                 startY:_r2Button.frame.origin.y + _r2Button.frame.size.height
                   endX:_view.frame.origin.x + _view.frame.size.width
                   endY:_yButton.frame.origin.y];
}

- (BOOL) isTriggerDeadZone:(UITouch*) touch {
    return [self isDeadZone:touch
                     startX:_view.frame.origin.x
                     startY:_l2Button.frame.origin.y
                       endX:_l2Button.frame.origin.x + _l2Button.frame.size.width
                       endY:_view.frame.origin.y + _view.frame.size.height]
    || [self isDeadZone:touch
                 startX:_r2Button.frame.origin.x
                 startY:_r2Button.frame.origin.y
                   endX:_view.frame.origin.x + _view.frame.size.width
                   endY:_view.frame.origin.y + _view.frame.size.height];
}

- (BOOL) isL3R3DeadZone:(UITouch*) touch {
    // Review-9 A-L7: the L3 strip ended at the view's left
    // edge (zero width, padding only); mirror the Select
    // strip and end at the button's right edge.
    return [self isDeadZone:touch
                     startX:_view.frame.origin.x
                     startY:_l3Button.frame.origin.y
                       endX:_l3Button.frame.origin.x + _l3Button.frame.size.width
                       endY:_view.frame.origin.y + _view.frame.size.height]
    || [self isDeadZone:touch
                 startX:_r3Button.frame.origin.x
                 startY:_r3Button.frame.origin.y
                   endX:_view.frame.origin.x + _view.frame.size.width
                   endY:_view.frame.origin.y + _view.frame.size.height];
}

- (BOOL) isStartSelectDeadZone:(UITouch*) touch {
    return [self isDeadZone:touch
                     startX:_startButton.frame.origin.x
                     startY:_startButton.frame.origin.y
                       endX:_view.frame.origin.x + _view.frame.size.width
                       endY:_view.frame.origin.y + _view.frame.size.height]
    || [self isDeadZone:touch
                 startX:_view.frame.origin.x
                 startY:_selectButton.frame.origin.y
                   endX:_selectButton.frame.origin.x + _selectButton.frame.size.width
                   endY:_view.frame.origin.y + _view.frame.size.height];
}

- (BOOL) isStickDeadZone:(UITouch*) touch {
    return [self isDeadZone:touch
                     startX:_leftStickBackground.frame.origin.x - 15
                     startY:_leftStickBackground.frame.origin.y - 15
                       endX:_leftStickBackground.frame.origin.x + _leftStickBackground.frame.size.width + 15
                       endY:_view.frame.origin.y + _view.frame.size.height]
    || [self isDeadZone:touch
                 startX:_rightStickBackground.frame.origin.x - 15
                 startY:_rightStickBackground.frame.origin.y - 15
                   endX:_rightStickBackground.frame.origin.x + _rightStickBackground.frame.size.width + 15
                   endY:_view.frame.origin.y + _view.frame.size.height];
}

- (BOOL) isDeadZone:(UITouch*) touch startX:(float)deadZoneStartX startY:(float)deadZoneStartY endX:(float)deadZoneEndX endY:(float)deadZoneEndY {
    float gpPad = DEAD_ZONE_PADDING * [self gpEffectiveSizeScale];
    deadZoneStartX -= gpPad;
    deadZoneStartY -= gpPad;
    deadZoneEndX += gpPad;
    deadZoneEndY += gpPad;
    
    CGPoint touchLocation = [touch locationInView:_view];
    return (touchLocation.x > deadZoneStartX && touchLocation.x < deadZoneEndX
            && touchLocation.y > deadZoneStartY && touchLocation.y < deadZoneEndY);
    
}

@end
