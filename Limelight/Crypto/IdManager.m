//
//  IdManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/31/15.
//  Copyright © 2015 Moonlight Stream. All rights reserved.
//

#import "IdManager.h"
#import "DataManager.h"

@implementation IdManager

// Review-16 L1: a generated ID whose save failed is kept
// for the life of the process and its save retried on the
// next call. The old code ignored the save result, so a
// failed write meant a brand-new ID on every launch (and
// every caller in between could see a different one).
static NSString* gpPendingUniqueId = nil;
static BOOL gpUniqueIdPersisted = NO;

+ (NSString*) getUniqueId {
    // The class lock guards only the statics, never the
    // DataManager calls: those synchronously hop to the
    // main queue, and holding the lock across them would
    // deadlock against a main-thread caller.
    NSString* pending = nil;
    BOOL persisted = NO;
    @synchronized ([IdManager class]) {
        pending = gpPendingUniqueId;
        persisted = gpUniqueIdPersisted;
    }
    if (pending.length > 0 && persisted) {
        return pending;
    }

    DataManager* dataMan = [[DataManager alloc] init];
    NSString* uniqueId = [dataMan getUniqueId];
    if (uniqueId.length > 0) {
        @synchronized ([IdManager class]) {
            gpPendingUniqueId = uniqueId;
            gpUniqueIdPersisted = YES;
        }
        return uniqueId;
    }

    @synchronized ([IdManager class]) {
        if (gpPendingUniqueId.length == 0) {
            gpPendingUniqueId = [IdManager generateUniqueId];
            gpUniqueIdPersisted = NO;
            Log(LOG_I, @"No UUID found. Generated new UUID: %@", gpPendingUniqueId);
        }
        pending = gpPendingUniqueId;
        persisted = gpUniqueIdPersisted;
    }
    if (!persisted && [dataMan updateUniqueId:pending]) {
        @synchronized ([IdManager class]) {
            if ([gpPendingUniqueId isEqualToString:pending]) {
                gpUniqueIdPersisted = YES;
            }
        }
    }
    return pending;
}

+ (NSString*) generateUniqueId {
    UInt64 uuidLong = ((UInt64) arc4random() << 32) | arc4random();
    return [NSString stringWithFormat:@"%016llx", uuidLong];
}

@end
