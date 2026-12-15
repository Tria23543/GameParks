//
//  DiscoveryWorker.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "TemporaryHost.h"

@interface DiscoveryWorker : NSOperation

// Review-9 B-M2: optional extra abort check for workers run
// outside the operation queue (the mDNS updateHost: poll),
// which queue cancellation cannot reach. Checked wherever
// cancellation is, before populate/save.
@property (nonatomic, copy) BOOL (^gpShouldContinue)(void);

- (id) initWithHost:(TemporaryHost*)host uniqueId:(NSString*)uniqueId;
- (void) discoverHost;
- (TemporaryHost*) getHost;

@end
