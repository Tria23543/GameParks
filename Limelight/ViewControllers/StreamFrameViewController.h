//
//  StreamFrameViewController.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/18/14.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "Connection.h"
#import "StreamConfiguration.h"
#import "StreamView.h"

#import <UIKit/UIKit.h>

// Review-30: stream-menu modal hooks for the input layer —
// posted (object: the stream screen) when the in-stream
// menu is about to cover the stream and when this screen
// dismisses it, so touch/key handling can gate itself
// while the modal is up instead of guessing from
// presentedViewController. Dismissals initiated inside
// the panel itself are not posted from here.
extern NSNotificationName const GPStreamMenuWillPresentNotification;
extern NSNotificationName const GPStreamMenuDidDismissNotification;

#if TARGET_OS_TV
@import GameController;

@interface StreamFrameViewController : GCEventViewController <ConnectionCallbacks, ControllerSupportDelegate, UserInteractionDelegate, UIScrollViewDelegate>
#else
@interface StreamFrameViewController : UIViewController <ConnectionCallbacks, ControllerSupportDelegate, UserInteractionDelegate, UIScrollViewDelegate>
#endif
@property (nonatomic) StreamConfiguration* streamConfig;
// Audit M4: bounded auto-reconnect attempt carried across
// the restart-swap screens (0 = fresh launch).
@property (nonatomic) NSInteger gpReconnectAttempt;

-(void)updatePreferredDisplayMode:(BOOL)streamActive;

@end
