//
//  AppListResponse.h
//  Moonlight
//
//  Created by Diego Waxemberg on 2/1/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "HttpResponse.h"

@interface AppListResponse : NSObject <Response>

- (void)populateWithData:(NSData *)data;
- (NSSet*) getAppList;
- (BOOL) isStatusOk;
// Audit D-01: NO when the parsed list may be partial —
// parse failure, the app/node caps cut entries off, or
// an App element was dropped as invalid. A partial list
// must never delete stored apps that are absent from it.
@property (nonatomic, readonly) BOOL appListComplete;

@end
