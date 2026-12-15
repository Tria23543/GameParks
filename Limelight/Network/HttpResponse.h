//
//  HttpResponse.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/30/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

static NSString* TAG_STATUS_CODE = @"status_code";
static NSString* TAG_STATUS_MESSAGE = @"status_message";

// Review-14 B-F3: one cleaning rule for server identity text,
// shared by the store path (ServerInfoResponse) and the compare
// path (DiscoveryWorker) — cleaning only on store made a
// whitespace/control UUID never match its raw response again.
static inline NSString *GPCleanServerString(NSString *raw, NSUInteger cap) {
    if (raw == nil) return nil;
    NSString *clean = [[raw componentsSeparatedByCharactersInSet:
        [NSCharacterSet controlCharacterSet]] componentsJoinedByString:@" "];
    clean = [clean stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (clean.length > cap) {
        clean = [clean substringWithRange:
            [clean rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, cap)]];
    }
    return clean;
}

// Review-14 B-F17: only an optional XML prolog may precede the
// root element. DOCTYPE (internal entities), comments and
// processing instructions before the root are rejected outright
// — libxml2 options alone still parse internal entities.
static inline BOOL GPXmlPrologOnlyOk(NSData *data) {
    if (data.length == 0 || data.length > INT_MAX) return NO;
    const unsigned char *bytes = [data bytes];
    NSUInteger i = 0, len = data.length;
    if (len >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) i = 3;
    while (i < len && (bytes[i] == ' ' || bytes[i] == '\t' || bytes[i] == '\r' || bytes[i] == '\n')) i++;
    // Review-15 B4: i + 5 < len — at i + 5 == len the byte
    // after "<?xml" was read out of bounds. A newline after
    // <?xml is legal prolog whitespace and was rejected.
    if (i + 5 < len && memcmp(bytes + i, "<?xml", 5) == 0
        && (bytes[i + 5] == ' ' || bytes[i + 5] == '\t'
            || bytes[i + 5] == '\r' || bytes[i + 5] == '\n'
            || bytes[i + 5] == '?')) {
        // Skip to the closing ?> of the prolog.
        NSUInteger j = i + 5;
        BOOL closed = NO;
        while (j + 1 < len) {
            if (bytes[j] == '?' && bytes[j + 1] == '>') { closed = YES; j += 2; break; }
            j++;
        }
        if (!closed) return NO;
        i = j;
        while (i < len && (bytes[i] == ' ' || bytes[i] == '\t' || bytes[i] == '\r' || bytes[i] == '\n')) i++;
    }
    // Root must be a plain element start, never <! or <?.
    if (i + 1 >= len || bytes[i] != '<' || bytes[i + 1] == '!' || bytes[i + 1] == '?') return NO;
    // No DOCTYPE anywhere (entity smuggling after the root too).
    for (NSUInteger k = 0; k + 9 <= len; k++) {
        if (memcmp(bytes + k, "<!DOCTYPE", 9) == 0) return NO;
    }
    return YES;
}

@protocol Response <NSObject>

- (void) populateWithData:(NSData*)data;

@property (nonatomic) NSInteger statusCode;
@property (nonatomic) NSString* statusMessage;
@property (nonatomic) NSData* data;

@end

@interface HttpResponse : NSObject <Response>

- (void) populateWithData:(NSData*)data;
- (void) parseData;
- (NSString*) getStringTag:(NSString*)tag;
- (BOOL) getIntTag:(NSString *)tag value:(NSInteger*)value;
- (BOOL) isStatusOk;

@end
