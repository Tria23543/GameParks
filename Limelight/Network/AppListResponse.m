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

@implementation AppListResponse {
    NSMutableSet* _appList;
    // Review-11 B-L9: ids already seen in this response.
    NSMutableSet* _seenAppIds;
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
    [self parseData];
}

- (void) parseData {
    // Review-12 B-L11: entity-safe parse (see HttpResponse).
    xmlDocPtr docPtr = self.data.length > 0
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
    self.statusMessage = statusMsg;
    
    node = node->children;
    
    while (node != NULL) {
        //Log(LOG_D, @"node: %s", node->name);
        if (!xmlStrcmp(node->name, (xmlChar*)TAG_APP)) {
            xmlNodePtr appInfoNode = node->xmlChildrenNode;
            NSString* appName = @"";
            NSString* appId = nil;
            NSString* hdrSupported = @"0";
            NSString* appInstallPath = nil;
            while (appInfoNode != NULL) {
                if (!xmlStrcmp(appInfoNode->name, (xmlChar*)TAG_APP_TITLE)) {
                    xmlChar* nodeVal = xmlNodeListGetString(docPtr, appInfoNode->xmlChildrenNode, 1);
                    if (nodeVal != NULL) {
                        // Review-12 B-L6: invalid UTF-8 yields nil, which
                        // then overwrote the known name.
                        appName = [[NSString alloc] initWithCString:(const char*)nodeVal encoding:NSUTF8StringEncoding] ?: @"";
                        xmlFree(nodeVal);
                    }
                } else if (!xmlStrcmp(appInfoNode->name, (xmlChar*)TAG_APP_ID)) {
                    xmlChar* nodeVal = xmlNodeListGetString(docPtr, appInfoNode->xmlChildrenNode, 1);
                    if (nodeVal != NULL) {
                        appId = [[NSString alloc] initWithCString:(const char*)nodeVal encoding:NSUTF8StringEncoding];
                        xmlFree(nodeVal);
                    }
                } else if (!xmlStrcmp(appInfoNode->name, (xmlChar*)TAG_HDR_SUPPORTED)) {
                    xmlChar* nodeVal = xmlNodeListGetString(docPtr, appInfoNode->xmlChildrenNode, 1);
                    if (nodeVal != NULL) {
                        hdrSupported = [[NSString alloc] initWithCString:(const char*)nodeVal encoding:NSUTF8StringEncoding];
                        xmlFree(nodeVal);
                    }
                } else if (!xmlStrcmp(appInfoNode->name, (xmlChar*)TAG_APP_INSTALL_PATH)) {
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
            if (idOk && ![_seenAppIds containsObject:appId]) {
                [_seenAppIds addObject:appId];
                NSString *cleanName = [[appName componentsSeparatedByCharactersInSet:
                    [NSCharacterSet controlCharacterSet]] componentsJoinedByString:@" "];
                cleanName = [cleanName stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (cleanName.length > 256) {
                    cleanName = [cleanName substringToIndex:256];
                }
                TemporaryApp* app = [[TemporaryApp alloc] init];
                app.name = cleanName;
                app.id = appId;
                app.hdrSupported = [hdrSupported isEqualToString:@"1"];
                app.installPath = appInstallPath.length > 1024
                    ? [appInstallPath substringToIndex:1024] : appInstallPath;
                [_appList addObject:app];
            }
        }
        node = node->next;
    }
    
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
