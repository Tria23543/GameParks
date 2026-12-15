//
//  StreamManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamConfiguration.h"
#import "Connection.h"

@interface StreamManager : NSOperation

- (id) initWithConfig:(StreamConfiguration*)config renderView:(UIView*)view connectionCallbacks:(id<ConnectionCallbacks>)callback;

- (void) stopStream;

/// Review-11 B-L10: deliberate End Stream while the launch/
/// resume HTTP is still in flight. stopStream alone left the
/// game running on the host: the delayed end-session quit
/// fired before the launch landed (host still idle), then
/// the launch succeeded into a stopped manager and nothing
/// ever quit it. This variant remembers to quit the app if
/// the in-flight launch/resume then succeeds.
/// gpQuitGuardBlock (set by the caller at End Stream time)
/// must still return YES at quit time — it captures the
/// launch generation, so a relaunch in between suppresses
/// the quit.
- (void) stopStreamAndQuitApp;
@property (nonatomic, copy, nullable) BOOL (^gpQuitGuardBlock)(void);

- (NSString*) getStatsOverlayText;

/// GameParks v2.60 session history: the same engine figures
/// the stats overlay shows, as numbers for GPStats' per-
/// session averages. Returns YES when at least one figure
/// is available; an unavailable figure is set to -1.
- (BOOL) gpGetStreamSampleRttMs:(double*)rttMs fps:(double*)fps;

@end
