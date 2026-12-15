//
//  HttpResponse.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/30/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "HttpResponse.h"
#import "TemporaryApp.h"
#import <libxml2/libxml/xmlreader.h>

@implementation HttpResponse {
    NSMutableDictionary* _elements;
}
@synthesize data, statusCode, statusMessage;

- (void) populateWithData:(NSData*)xml {
    self.data = xml;
    [self parseData];
}

- (NSString*) getStringTag:(NSString*)tag {
    return [_elements objectForKey:tag];
}

- (BOOL) getIntTag:(NSString *)tag value:(NSInteger*)value {
    NSString* stringVal = [[self getStringTag:tag]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (stringVal.length == 0) {
        return false;
    }
    // Review-12 B-L11: strict whole-string parse — "47984junk"
    // and "abc" used to read as 47984 and 0, overwriting known
    // ports/pair state with garbage-derived values.
    NSScanner *scanner = [NSScanner scannerWithString:stringVal];
    NSInteger parsed = 0;
    if (![scanner scanInteger:&parsed] || ![scanner isAtEnd]) {
        return false;
    }
    *value = parsed;
    return true;
}

- (BOOL) isStatusOk {
    return self.statusCode == 200;
}

- (void) parseData {
    _elements = [[NSMutableDictionary alloc] init];
    // Review-12 B-L11: entity-safe parse — no network access,
    // no external entity expansion (XXE / billion-laughs), and
    // libxml2's default size/depth limits stay on (no HUGE).
    xmlDocPtr docPtr = GPXmlPrologOnlyOk(self.data)
        ? xmlReadMemory([self.data bytes], (int)[self.data length],
                        NULL, NULL,
                        XML_PARSE_NONET | XML_PARSE_NOERROR | XML_PARSE_NOWARNING)
        : NULL;
    if (docPtr == NULL) {
        Log(LOG_W, @"An error occured trying to parse xml.");
        return;
    }
    
    xmlNodePtr node = xmlDocGetRootElement(docPtr);
    if (node == NULL) {
        Log(LOG_W, @"No root XML element.");
        xmlFreeDoc(docPtr);
        return;
    }

    xmlChar* statusStr = xmlGetProp(node, (const xmlChar*)[TAG_STATUS_CODE UTF8String]);
    if (statusStr != NULL) {
        // Review-12 B-L11: strict status parse; junk/invalid
        // UTF-8 leaves the failure default, not 0.
        NSString *statusString = [NSString stringWithUTF8String:(const char*)statusStr];
        NSScanner *scanner = [NSScanner scannerWithString:statusString ?: @""];
        NSInteger status = 0;
        // Review-13 B-L14: status must be a plausible code —
        // 0 / 99999 / huge values truncated into nonsense
        // states. Known negatives (-1) stay allowed.
        if ([scanner scanInteger:&status] && [scanner isAtEnd]
            && ((status >= 100 && status <= 599) || status == -1)) {
            self.statusCode = (int)status;
        }
        xmlFree(statusStr);
    }
    
    xmlChar* statusMsgXml = xmlGetProp(node, (const xmlChar*)[TAG_STATUS_MESSAGE UTF8String]);
    if (statusMsgXml != NULL) {
        // Review-13 B-L14: server text shown in UI — strip
        // control characters and cap the length.
        NSString *raw = [NSString stringWithUTF8String:(const char*)statusMsgXml] ?: @"";
        raw = [[raw componentsSeparatedByCharactersInSet:
            [NSCharacterSet controlCharacterSet]] componentsJoinedByString:@" "];
        // Review-15 B8: cap on a composed-character boundary —
        // substringToIndex: could split a surrogate pair.
        self.statusMessage = raw.length > 256
            ? [raw substringWithRange:
                [raw rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 256)]]
            : raw;
        xmlFree(statusMsgXml);
    }
    else {
        self.statusMessage = @"Server Error";
    }
    
    if (self.statusCode == -1 && [self.statusMessage isEqualToString:@"Invalid"]) {
        // Special case handling an audio capture error which GFE doesn't
        // provide any useful status message for.
        self.statusCode = 418;
        self.statusMessage = @"Missing audio capture device. Reinstalling GeForce Experience should resolve this error.";
    }

    node = node->children;

    // Node cap: a 16 MB body can carry millions of tiny
    // elements; scanning/stringifying all of them (even
    // duplicates that are then dropped) is unbounded work
    // for a response with ~30 known tags. Examine at most
    // 256 child nodes, keep at most 128 keys. EVERY node
    // counts toward the cap, not just elements: counting
    // elements only let millions of text/comment/PI
    // nodes be walked for free before the cap tripped.
    NSUInteger examinedNodes = 0;
    while (node != NULL) {
        if (examinedNodes >= 256 || _elements.count >= 128) {
            break;
        }
        examinedNodes++;
        // Review-13 B-L14: element nodes only (text/comment
        // nodes became junk keys), first duplicate wins (a
        // repeated tag overwrote the real value), values capped.
        if (node->type != XML_ELEMENT_NODE) {
            node = node->next;
            continue;
        }
        xmlChar* nodeVal = xmlNodeListGetString(docPtr, node->xmlChildrenNode, 1);
        
        NSString* value;
        if (nodeVal == NULL) {
            value = @"";
        } else {
            value = [[NSString alloc] initWithCString:(const char*)nodeVal encoding:NSUTF8StringEncoding];
        }
        NSString* key = [[NSString alloc] initWithCString:(const char*)node->name encoding:NSUTF8StringEncoding];
        // Review-7: invalid UTF-8 from the server makes
        // initWithCString:encoding: return nil, and
        // setObject:nil (or a nil key) raises. Skip the element
        // instead — callers already treat a missing tag as absent.
        if (value != nil && key != nil
            && [_elements objectForKey:key] == nil) {
            // plaincert is the hex-encoded PEM server
            // certificate: a 4096-bit or extension-heavy cert
            // legitimately exceeds 8192 hex characters, and
            // truncating it made pairing fail on a valid cert.
            // It gets a larger, still sane bound (64K hex =
            // 32 KB of PEM); every other tag keeps 8192.
            NSUInteger cap = [key isEqualToString:@"plaincert"]
                ? 65536 : 8192;
            if (value.length > cap) {
                // Review-15 B8: composed boundary, as above.
                value = [value substringWithRange:
                    [value rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, cap)]];
            }
            [_elements setObject:value forKey:key];
        }
        xmlFree(nodeVal);
        node = node->next;
    }
    
    xmlFreeDoc(docPtr);
    
    // Review-12 B-L9: elements can carry pairing material.
}

@end
