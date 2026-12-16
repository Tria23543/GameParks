//
//  DataManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 10/28/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "AppDelegate.h"
#import "TemporaryHost.h"
#import "TemporaryApp.h"
#import "TemporarySettings.h"

@interface DataManager : NSObject

// Review-14 B-F7: BOOL success
- (BOOL) saveSettingsWithBitrate:(NSInteger)bitrate
                       framerate:(NSInteger)framerate
                          height:(NSInteger)height
                           width:(NSInteger)width
                audioConfig:(NSInteger)audioConfig
                onscreenControls:(NSInteger)onscreenControls
                   optimizeGames:(BOOL)optimizeGames
                 multiController:(BOOL)multiController
                 swapABXYButtons:(BOOL)swapABXYButtons
                       audioOnPC:(BOOL)audioOnPC
                  preferredCodec:(uint32_t)preferredCodec
                  useFramePacing:(BOOL)useFramePacing
                       enableHdr:(BOOL)enableHdr
                  btMouseSupport:(BOOL)btMouseSupport
               absoluteTouchMode:(BOOL)absoluteTouchMode
                    statsOverlay:(BOOL)statsOverlay;

// Audit D-06: nil means the fetch FAILED (unknown), an
// empty array means no hosts are stored — callers must
// not read a failure as a fresh install.
- (NSArray* _Nullable) getHosts;
// Audit D-06: every write reports success. NO means
// nothing was persisted (fetch failure, no store, or a
// failed save); removals of records that are already
// absent report YES (the goal state holds).
- (BOOL) updateHost:(TemporaryHost*)host;
- (BOOL) updateAppsForExistingHost:(TemporaryHost *)host;
- (BOOL) removeHost:(TemporaryHost*)host;
- (BOOL) removeApp:(TemporaryApp*)app;

- (TemporarySettings*) getSettings;

- (BOOL) updateUniqueId:(NSString*)uniqueId; // Review-16 L1: save success
- (NSString*) getUniqueId;

@end
