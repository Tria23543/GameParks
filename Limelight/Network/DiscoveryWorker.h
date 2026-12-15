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
// Review-10 B-L6: the manager's host-queue lock object. The
// populate+save runs under it, mutually exclusive with host
// removal (which cancels this worker / bumps the removal
// generation under the same lock), so a save that passed its
// abort check cannot resurrect a host removed right after.
@property (nonatomic, strong) id gpRemovalLock;

- (id) initWithHost:(TemporaryHost*)host uniqueId:(NSString*)uniqueId;
- (void) discoverHost;
- (TemporaryHost*) getHost;

@end
