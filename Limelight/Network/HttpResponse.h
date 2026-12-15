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

// Review-14 B-F17: only an optional XML declaration may
// precede the root element. A DOCTYPE (internal entities),
// comment or processing instruction in the prolog is rejected
// outright — libxml2 options alone still parse internal
// entities. The scan covers the PROLOG ONLY: a DOCTYPE can
// legally appear nowhere else, so "<!DOCTYPE" inside CDATA, a
// comment or an attribute value in the body is character
// data, not a declaration — the old whole-body scan rejected
// valid documents carrying that text (e.g. in an app name),
// while a DOCTYPE after the root is malformed XML libxml2
// rejects and can define no entities. UTF-16 bodies are
// recognised (BOM, or the NUL pattern of a leading '<') and
// scanned in their own encoding instead of being rejected
// for their NUL bytes; HttpManager also transcodes them to
// UTF-8 before parsing, so this is the second line of defence
// for any body that reaches a response object directly.
static inline int GPXmlPrologChar(const unsigned char *bytes,
                                  NSUInteger len,
                                  NSUInteger byteIndex,
                                  NSUInteger unitSize,
                                  BOOL bigEndian) {
    if (byteIndex + unitSize > len) return -1;
    if (unitSize == 1) return bytes[byteIndex];
    return bigEndian
        ? (bytes[byteIndex] << 8) | bytes[byteIndex + 1]
        : bytes[byteIndex] | (bytes[byteIndex + 1] << 8);
}

static inline BOOL GPXmlPrologOnlyOk(NSData *data) {
    if (data.length == 0 || data.length > INT_MAX) return NO;
    const unsigned char *bytes = [data bytes];
    NSUInteger len = data.length;
    NSUInteger unitSize = 1;
    BOOL bigEndian = NO;
    NSUInteger i = 0; // byte offset of the current character
    if (len >= 4 && bytes[0] == 0xFF && bytes[1] == 0xFE
        && bytes[2] == 0x00 && bytes[3] == 0x00) return NO; // UTF-32LE
    if (len >= 4 && bytes[0] == 0x00 && bytes[1] == 0x00
        && bytes[2] == 0xFE && bytes[3] == 0xFF) return NO; // UTF-32BE
    if (len >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
        unitSize = 2; i = 2; // UTF-16LE BOM
    } else if (len >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
        unitSize = 2; bigEndian = YES; i = 2; // UTF-16BE BOM
    } else if (len >= 4 && bytes[0] == '<' && bytes[1] == 0x00
               && bytes[2] != 0x00 && bytes[3] == 0x00) {
        unitSize = 2; // UTF-16LE, no BOM
    } else if (len >= 4 && bytes[0] == 0x00 && bytes[1] == '<'
               && bytes[2] == 0x00 && bytes[3] != 0x00) {
        unitSize = 2; bigEndian = YES; // UTF-16BE, no BOM
    } else if (len >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB
               && bytes[2] == 0xBF) {
        i = 3; // UTF-8 BOM
    }
#define GP_CHAR_AT(offset) GPXmlPrologChar(bytes, len, (offset), unitSize, bigEndian)
#define GP_IS_WS(c) ((c) == ' ' || (c) == '\t' || (c) == '\r' || (c) == '\n')
    while (GP_IS_WS(GP_CHAR_AT(i))) i += unitSize;
    // Optional XML declaration: "<?xml" + whitespace or '?'.
    // (Review-15 B4: every read is bounds-checked by
    // GPXmlPrologChar returning -1 past the end.)
    if (GP_CHAR_AT(i) == '<' && GP_CHAR_AT(i + unitSize) == '?'
        && GP_CHAR_AT(i + 2 * unitSize) == 'x'
        && GP_CHAR_AT(i + 3 * unitSize) == 'm'
        && GP_CHAR_AT(i + 4 * unitSize) == 'l'
        && (GP_IS_WS(GP_CHAR_AT(i + 5 * unitSize))
            || GP_CHAR_AT(i + 5 * unitSize) == '?')) {
        NSUInteger j = i + 5 * unitSize;
        BOOL closed = NO;
        while (GP_CHAR_AT(j) != -1) {
            if (GP_CHAR_AT(j) == '?'
                && GP_CHAR_AT(j + unitSize) == '>') {
                closed = YES;
                j += 2 * unitSize;
                break;
            }
            j += unitSize;
        }
        if (!closed) return NO;
        i = j;
        while (GP_IS_WS(GP_CHAR_AT(i))) i += unitSize;
    }
    // Root must be a plain element start, never <! or <?.
    // This is also the DOCTYPE rejection: a prolog DOCTYPE,
    // comment or PI all begin with one of those two.
    int rootFirst = GP_CHAR_AT(i);
    int rootSecond = GP_CHAR_AT(i + unitSize);
    if (rootFirst != '<' || rootSecond == -1
        || rootSecond == '!' || rootSecond == '?') return NO;
    return YES;
#undef GP_IS_WS
#undef GP_CHAR_AT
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
