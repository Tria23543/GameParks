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
/// YES means a magic packet was sent to a unicast local
/// candidate or a derived directed subnet broadcast; the
/// limited broadcast (255.255.255.255) is also tried but a
/// send to it alone does not count as success.
+ (BOOL) wakeHost:(TemporaryHost*)host;

@end
