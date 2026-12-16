//
//  AppListResponse.m
//  Moonlight
//
//  Created by Diego Waxemberg on 2/1/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "AppListResponse.h"
#import "TemporaryApp.h"
#import "DataManager.h"
#import <libxml2/libxml/xmlreader.h>

// Review-14 B-F2: control-strip + trim + cap on a composed
// character boundary (substringToIndex could split a surrogate
// pair / combining sequence into invalid text).
static NSString *GPCleanCapped(NSString *raw, NSUInteger cap) {
    if (raw == nil) return nil;
    NSString *clean = [[raw componentsSeparatedByCharactersInSet:
        [NSCharacterSet controlCharacterSet]] componentsJoinedByString:@" "];
    clean = [clean stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (clean.length > cap) {
        NSRange range = [clean rangeOfComposedCharacterSequencesForRange:
            NSMakeRange(0, cap)];
        clean = [clean substringWithRange:range];
    }
    return clean;
}

@implementation AppListResponse {
    NSMutableSet* _appList;
    // Review-11 B-L9: ids already seen in this response.
    NSMutableSet* _seenAppIds;
    BOOL _appListComplete;
}

- (BOOL)appListComplete {
    return _appListComplete;
}
@synthesize data, statusCode, statusMessage;

static const char* TAG_APP = "App";
static const char* TAG_APP_TITLE = "AppTitle";
static const char* TAG_APP_ID = "ID";
static const char* TAG_HDR_SUPPORTED = "IsHdrSupported";
static const char* TAG_APP_INSTALL_PATH = "AppInstallPath";

- (void)populateWithData:(NSData *)xml {
    self.data = xml;
    _appList = [[NSMutableSet alloc] init];
    _seenAppIds = [[NSMutableSet alloc] init]; // Review-11 B-L9
    _appListComplete = NO; // D-01: proven complete below
    [self parseData];
}

- (void) parseData {
    // Review-12 B-L11: entity-safe parse (see HttpResponse).
    xmlDocPtr docPtr = GPXmlPrologOnlyOk(self.data)
        ? xmlReadMemory([self.data bytes], (int)[self.data length],
                        NULL, NULL,
                        XML_PARSE_NONET | XML_PARSE_NOERROR | XML_PARSE_NOWARNING)
        : NULL;
    if (docPtr == NULL) {
        Log(LOG_W, @"An error occured trying to parse xml.");
        return; // appListComplete stays NO
    }
    
    xmlNodePtr node = xmlDocGetRootElement(docPtr);
    if (node == NULL || node->type != XML_ELEMENT_NODE) { // Review-14 B-F2
        Log(LOG_W, @"No root XML element.");
        xmlFreeDoc(docPtr);
        return;
    }
    
    xmlChar* statusStr = xmlGetProp(node, (const xmlChar*)[TAG_STATUS_CODE UTF8String]);
    if (statusStr != NULL) {
        // Review-12 B-L11: strict status parse (see HttpResponse).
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
    NSString* statusMsg;
    if (statusMsgXml != NULL) {
        statusMsg = [NSString stringWithUTF8String:(const char*)statusMsgXml];
        xmlFree(statusMsgXml);
    }
    else {
        statusMsg = @"Server Error";
    }
    self.statusMessage = GPCleanCapped(statusMsg, 256) ?: @"Server Error"; // Review-14 B-F2
    
    node = node->children;

    // Node caps: the 1000-app cap alone still scanned an
    // unbounded number of junk root children (and, per App,
    // unbounded child elements) in a 16 MB body. Examine at
    // most 4096 root nodes and 64 children per App.
    NSUInteger examinedNodes = 0;
    BOOL complete = YES;
    while (node != NULL) {
        if (_appList.count >= 1000 || examinedNodes >= 4096) {
            // D-01: caps reached — the list is partial if
            // any App element remains unexamined.
            for (xmlNodePtr rest = node; rest != NULL; rest = rest->next) {
                if (rest->type == XML_ELEMENT_NODE
                    && !xmlStrcmp(rest->name, (xmlChar*)TAG_APP)) {
                    complete = NO;
                    break;
                }
            }
            break;
        }
        examinedNodes++;
        if (node->type == XML_ELEMENT_NODE
            && !xmlStrcmp(node->name, (xmlChar*)TAG_APP)) {
            xmlNodePtr appInfoNode = node->xmlChildrenNode;
            NSString* appName = @"";
            NSString* appId = nil;
            NSString* hdrSupported = @"0";
            NSString* appInstallPath = nil;
            // Review-15 B7: first duplicate wins, locked by
            // seen flags — the old sentinel tests (empty name,
            // HDR @"0", nil id/path) let a second element
            // overwrite a first that was legitimately empty/0
            // or invalid UTF-8.
            BOOL seenTitle = NO, seenId = NO, seenHdr = NO, seenPath = NO;
            NSUInteger examinedAppNodes = 0;
            while (appInfoNode != NULL) {
                if (examinedAppNodes >= 64) {
                    // D-01: unexamined children may carry
                    // the id/title — treat as partial.
                    complete = NO;
                    break;
                }
                examinedAppNodes++;
                if (appInfoNode->type != XML_ELEMENT_NODE) {
                    appInfoNode = appInfoNode->next;
                    continue;
                }
                if (!xmlStrcmp(appInfoNode->name, (xmlChar*)TAG_APP_TITLE) && !seenTitle) {
                    seenTitle = YES;
                    xmlChar* nodeVal = xmlNodeListGetString(docPtr, appInfoNode->xmlChildrenNode, 1);
                    if (nodeVal != NULL) {
                        // Review-12 B-L6: invalid UTF-8 yields nil, which
                        // then overwrote the known name.
                        appName = [[NSString alloc] initWithCString:(const char*)nodeVal encoding:NSUTF8StringEncoding] ?: @"";
                        xmlFree(nodeVal);
                    }
                } else if (!xmlStrcmp(appInfoNode->name, (xmlChar*)TAG_APP_ID) && !seenId) {
                    seenId = YES;
                    xmlChar* nodeVal = xmlNodeListGetString(docPtr, appInfoNode->xmlChildrenNode, 1);
                    if (nodeVal != NULL) {
                        appId = [[NSString alloc] initWithCString:(const char*)nodeVal encoding:NSUTF8StringEncoding];
                        xmlFree(nodeVal);
                    }
                } else if (!xmlStrcmp(appInfoNode->name, (xmlChar*)TAG_HDR_SUPPORTED) && !seenHdr) {
                    seenHdr = YES;
                    xmlChar* nodeVal = xmlNodeListGetString(docPtr, appInfoNode->xmlChildrenNode, 1);
                    if (nodeVal != NULL) {
                        hdrSupported = [[NSString alloc] initWithCString:(const char*)nodeVal encoding:NSUTF8StringEncoding];
                        xmlFree(nodeVal);
                    }
                } else if (!xmlStrcmp(appInfoNode->name, (xmlChar*)TAG_APP_INSTALL_PATH) && !seenPath) {
                    seenPath = YES;
                    xmlChar* nodeVal = xmlNodeListGetString(docPtr, appInfoNode->xmlChildrenNode, 1);
                    if (nodeVal != NULL) {
                        appInstallPath = [[NSString alloc] initWithCString:(const char*)nodeVal encoding:NSUTF8StringEncoding];
                        xmlFree(nodeVal);
                    }
                }

                appInfoNode = appInfoNode->next;
            }
            // Review-11 B-L9: dedupe by id (first wins). The
            // set could not: TemporaryApp equality keys on
            // host UUID + id and host is unset here, so
            // duplicate ids from the server both landed and
            // showed as two entries for one game.
            // Review-13 B-L14: id must be a positive integer,
            // name/path trimmed, control-stripped and capped,
            // HDR strictly 0/1 — junk ids/names reached the
            // library, favourites keys and launch requests.
            appId = [appId stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSScanner *idScanner = [NSScanner scannerWithString:appId ?: @""];
            NSInteger parsedId = 0;
            BOOL idOk = [idScanner scanInteger:&parsedId] && [idScanner isAtEnd]
                && parsedId >= 1 && parsedId <= INT_MAX;
            // Review-14 B-F2: canonical numeric id ("001" == "1"),
            // empty cleaned name rejected, HDR trimmed before the
            // strict check, install path cleaned/capped safely.
            NSString *canonicalId = idOk ? [@(parsedId) stringValue] : nil;
            NSString *cleanName = GPCleanCapped(appName, 256);
            if (!(idOk && cleanName.length > 0)) {
                // D-01: an App element dropped as invalid
                // may be a stored app (e.g. blank title) —
                // the list must not delete it by absence.
                // (A duplicate id is not partial: the id
                // is present via the first entry.)
                complete = NO;
            }
            if (idOk && cleanName.length > 0
                && ![_seenAppIds containsObject:canonicalId]) {
                [_seenAppIds addObject:canonicalId];
                TemporaryApp* app = [[TemporaryApp alloc] init];
                app.name = cleanName;
                app.id = canonicalId;
                NSString *hdr = [hdrSupported stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                app.hdrSupported = [hdr isEqualToString:@"1"];
                app.installPath = GPCleanCapped(appInstallPath, 1024);
                [_appList addObject:app];
            }
        }
        node = node->next;
    }
    _appListComplete = complete;

    xmlFreeDoc(docPtr);
    
#ifdef ENABLE_APP_STORE_RESTRICTIONS
    // APP STORE REVIEW COMPLIANCE
    //
    // Remove default Steam entry from the app list to comply with Apple App Store Guideline 4.2.7d:
    //
    // The UI appearing on the client does not resemble an iOS or App Store view, does not provide a store-like interface,
    // or include the ability to browse, select, or purchase software not already owned or licensed by the user.
    //
    // However, if the user manually adds Steam themselves, then we will display it.
    TemporaryApp* officialSteamApp = nil;
    TemporaryApp* manuallyAddedSteamApp = nil;
    for (TemporaryApp* app in _appList) {
        if (app.installPath != nil && [[app.installPath lowercaseString] hasSuffix:@"\\steam\\"]) {
            // The official Steam app is marked as HDR supported, while manually added ones are not.
            if ([app.name isEqualToString:@"Steam"] && app.hdrSupported) {
                officialSteamApp = app;
            }
            else {
                manuallyAddedSteamApp = app;
            }
        }
    }
    
    // To be safe, don't do anything if we didn't find an HDR-enabled Steam app.
    if (officialSteamApp != nil) {
        // If we didn't find a manually added Steam app, remove the official one to
        // comply with the App Store guidelines.
        if (manuallyAddedSteamApp == nil) {
            [_appList removeObject:officialSteamApp];
        }
        else {
            [_appList removeObject:manuallyAddedSteamApp];
        }
    }
#endif
}

- (NSSet*) getAppList {
    return _appList;
}

- (BOOL) isStatusOk {
    return self.statusCode == 200;
}

@end
