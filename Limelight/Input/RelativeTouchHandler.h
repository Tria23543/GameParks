//
//  RelativeTouchHandler.h
//  Moonlight
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "StreamView.h"

NS_ASSUME_NONNULL_BEGIN

@interface RelativeTouchHandler : UIResponder
- (void)gpSetStreamWidth:(int)width height:(int)height; // Audit IN-10

-(id)initWithView:(StreamView*)view;
// Review-13 A6: invalidate the drag timer + release a live drag.
-(void)gpInvalidateTimers;
// Review-30: cancel the current gesture without retiring
// the handler (three-finger keyboard gesture / modal):
// release any drag/button, forget active touches, so the
// consumed fingers' lift cannot click/scroll.
-(void)gpCancelCurrentGesture;

@end

NS_ASSUME_NONNULL_END
