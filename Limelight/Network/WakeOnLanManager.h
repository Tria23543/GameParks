//
//  WakeOnLanManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "TemporaryHost.h"

@interface WakeOnLanManager : NSObject

/// Review-11 B-L5: a usable MAC is exactly 12 hex digits
/// (separators optional) and not all zero. Anything else
/// produced a malformed magic packet while the UI still
/// reported "Wake-up sent".
+ (BOOL) isValidMacAddress:(NSString*)mac;
/// Returns NO (sending nothing) when the MAC is unusable.
+ (BOOL) wakeHost:(TemporaryHost*)host;

@end
