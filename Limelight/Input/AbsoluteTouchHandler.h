//
//  AbsoluteTouchHandler.h
//  Moonlight
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "StreamView.h"

NS_ASSUME_NONNULL_BEGIN

@interface AbsoluteTouchHandler : UIResponder

-(id)initWithView:(StreamView*)view;
// Review-13 A6: invalidate the long-press timer + release buttons.
-(void)gpInvalidateTimers;

@end

NS_ASSUME_NONNULL_END
