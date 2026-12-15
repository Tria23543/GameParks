//
//  TemporarySettings.m
//  Moonlight
//
//  Created by Cameron Gutman on 12/1/15.
//  Copyright © 2015 Moonlight Stream. All rights reserved.
//

#import "TemporarySettings.h"
#import "OnScreenControls.h"

@implementation TemporarySettings

- (id) initFromSettings:(Settings*)settings {
    // Review-12 B-M1: no settings record must stay nil. Wrapping
    // nil produced a fake all-zero TemporarySettings that every
    // caller's nil guard (seed/migrate/stream/settings) then
    // treated as a real record.
    if (settings == nil) {
        return nil;
    }
    self = [self init];

    self.parent = settings;
    
#if TARGET_OS_TV
    // Apply default values from our Root.plist
    NSString* settingsBundle = [[NSBundle mainBundle] pathForResource:@"Settings" ofType:@"bundle"];
    NSDictionary* settingsData = [NSDictionary dictionaryWithContentsOfFile:[settingsBundle stringByAppendingPathComponent:@"Root.plist"]];
    NSArray* preferences = [settingsData objectForKey:@"PreferenceSpecifiers"];
    NSMutableDictionary* defaultsToRegister = [[NSMutableDictionary alloc] initWithCapacity:[preferences count]];
    for (NSDictionary* prefSpecification in preferences) {
        NSString* key = [prefSpecification objectForKey:@"Key"];
        if (key != nil) {
            [defaultsToRegister setObject:[prefSpecification objectForKey:@"DefaultValue"] forKey:key];
        }
    }
    [[NSUserDefaults standardUserDefaults] registerDefaults:defaultsToRegister];
    
    // Review-13 B-L9: clamp, never assert/abort on a stored
    // value (asserts are compiled out in Release anyway).
    NSInteger gpBitrate = [[NSUserDefaults standardUserDefaults] integerForKey:@"bitrate"];
    self.bitrate = @(gpBitrate <= 0 ? 20000 : MIN(MAX(gpBitrate, 1000), 200000));
    NSInteger gpFps = [[NSUserDefaults standardUserDefaults] integerForKey:@"framerate"];
    self.framerate = @(gpFps <= 0 ? 60 : MIN(MAX(gpFps, 1), 240));
    NSInteger gpAudio = [[NSUserDefaults standardUserDefaults] integerForKey:@"audioConfig"];
    self.audioConfig = @(gpAudio >= 8 ? 8 : (gpAudio >= 6 ? 6 : 2));
    NSInteger gpCodec = [[NSUserDefaults standardUserDefaults] integerForKey:@"preferredCodec"];
    self.preferredCodec = (typeof(self.preferredCodec))
        ((gpCodec < 0 || gpCodec > CODEC_PREF_AV1) ? CODEC_PREF_AUTO : gpCodec);
    self.useFramePacing = [[NSUserDefaults standardUserDefaults] integerForKey:@"useFramePacing"] != 0;
    self.playAudioOnPC = [[NSUserDefaults standardUserDefaults] boolForKey:@"audioOnPC"];
    self.enableHdr = [[NSUserDefaults standardUserDefaults] boolForKey:@"enableHdr"];
    self.optimizeGames = [[NSUserDefaults standardUserDefaults] boolForKey:@"optimizeGames"];
    self.multiController = [[NSUserDefaults standardUserDefaults] boolForKey:@"multipleControllers"];
    self.swapABXYButtons = [[NSUserDefaults standardUserDefaults] boolForKey:@"swapABXYButtons"];
    self.btMouseSupport = [[NSUserDefaults standardUserDefaults] boolForKey:@"btMouseSupport"];
    self.statsOverlay = [[NSUserDefaults standardUserDefaults] boolForKey:@"statsOverlay"];
    
    NSInteger _screenSize = [[NSUserDefaults standardUserDefaults] integerForKey:@"streamResolution"];
    switch (_screenSize) {
        case 0:
            self.height = [NSNumber numberWithInteger:720];
            self.width = [NSNumber numberWithInteger:1280];
            break;
        case 1:
            self.height = [NSNumber numberWithInteger:1080];
            self.width = [NSNumber numberWithInteger:1920];
            break;
        case 2:
            self.height = [NSNumber numberWithInteger:2160];
            self.width = [NSNumber numberWithInteger:3840];
            break;
        case 3:
            self.height = [NSNumber numberWithInteger:1440];
            self.width = [NSNumber numberWithInteger:2560];
            break;
        default:
            self.height = [NSNumber numberWithInteger:1080];
            self.width = [NSNumber numberWithInteger:1920];
            break;
    }
    self.onscreenControls = [NSNumber numberWithInteger:OnScreenControlsLevelOff];
#else
    // Review-13 B-L9: clamp every exotic stored value on
    // read. Only the OSC level was clamped; a corrupt/exotic
    // bitrate, fps, size, channel count or codec flowed into
    // the stream config and the settings UI (which then
    // appended it as its own segment) unchecked.
    NSInteger gpBitrate = [settings.bitrate integerValue];
    self.bitrate = @(gpBitrate <= 0 ? 20000 : MIN(MAX(gpBitrate, 1000), 200000));
    NSInteger gpFps = [settings.framerate integerValue];
    self.framerate = @(gpFps <= 0 ? 60 : MIN(MAX(gpFps, 1), 240));
    NSInteger gpWidth = [settings.width integerValue];
    NSInteger gpHeight = [settings.height integerValue];
    if (gpWidth < 320 || gpWidth > 7680 || gpHeight < 240 || gpHeight > 4320) {
        gpWidth = 1920;
        gpHeight = 1080;
    }
    self.width = @(gpWidth);
    self.height = @(gpHeight);
    NSInteger gpAudio = [settings.audioConfig integerValue];
    self.audioConfig = @(gpAudio >= 8 ? 8 : (gpAudio >= 6 ? 6 : 2));
    self.preferredCodec = settings.preferredCodec > CODEC_PREF_AV1
        ? CODEC_PREF_AUTO : settings.preferredCodec;
    self.useFramePacing = settings.useFramePacing;
    self.playAudioOnPC = settings.playAudioOnPC;
    self.enableHdr = settings.enableHdr;
    self.optimizeGames = settings.optimizeGames;
    self.multiController = settings.multiController;
    self.swapABXYButtons = settings.swapABXYButtons;
    // Review-5: clamp an exotic stored level on read. Anything
    // outside the stored range (Off..Full; the Auto-with-gamepad
    // variants are internal and never persisted) used to draw
    // no controls while still announcing the OSC gamepad.
    NSInteger gpOscLevel = [settings.onscreenControls integerValue];
    if (gpOscLevel < OnScreenControlsLevelOff || gpOscLevel > OnScreenControlsLevelFull) {
        gpOscLevel = OnScreenControlsLevelAuto;
    }
    self.onscreenControls = [NSNumber numberWithInteger:gpOscLevel];
    self.btMouseSupport = settings.btMouseSupport;
    self.absoluteTouchMode = settings.absoluteTouchMode;
    self.statsOverlay = settings.statsOverlay;
#endif
    self.uniqueId = settings.uniqueId;
    
    return self;
}

@end
