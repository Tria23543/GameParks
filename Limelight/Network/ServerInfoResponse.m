//
//  ServerInfoResponse.m
//  Moonlight
//
//  Created by Diego Waxemberg on 2/1/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "ServerInfoResponse.h"
#import "WakeOnLanManager.h"
#include <arpa/inet.h>

// Review-14 B-F11: reported-IP scope checks. Local: no
// unspecified/loopback/multicast/broadcast/reserved (private
// and CGNAT stay — a direct LAN can legitimately use them).
// External: additionally no private/link-local/CGNAT — a WAN
// address in those ranges is unreachable from outside and
// only poisons later connection attempts. Review-21 B3:
// special ranges (documentation/benchmarking/IETF/ORCHID/
// discard/mapped/NAT64) are rejected in both scopes, via the
// shared Utils validation STUN and mDNS also use.
static BOOL GPIsUsableReportedIP(NSString *raw, BOOL isExternal) {
    struct in_addr v4;
    struct in6_addr v6;
    if (raw.length == 0) return NO;
    if (inet_pton(AF_INET, [raw UTF8String], &v4) == 1) {
        // Review-21 B3: shared validation with STUN/mDNS.
        return [Utils gpIsUsableIPv4HostOrder:ntohl(v4.s_addr)
                                     external:isExternal];
    }
    if (inet_pton(AF_INET6, [raw UTF8String], &v6) == 1) {
        // A reported link-local address carries no scope the
        // phone can use (any zone would name the server's
        // interface, not ours) — undialable as a local
        // address, unlike a scoped mDNS candidate.
        if (IN6_IS_ADDR_LINKLOCAL(&v6)) return NO;
        return [Utils gpIsUsableIPv6Bytes:v6.s6_addr
                                 external:isExternal
                                 hasScope:NO];
    }
    return NO;
}
#import <libxml2/libxml/xmlreader.h>

// Review-22 B2 / Review-23 B2: prune stale local-address
// candidates — entries that no longer rank as usable
// local candidates (special-range rules tightened, junk)
// and canonical duplicates (same IP in another textual
// form/port/zone). Identity is canonical
// (gpCanonicalAddressKey...), not string equality. This
// runs whether or not the response carried a usable
// LocalIP: pruning only inside the usable-LocalIP branch
// left a stale list in place (burning a poll timeout per
// entry, and merging back over fresher sightings) for
// every host whose LocalIP was absent or unusable.
static NSMutableArray<NSString*> *GPPrunedLocalCandidates(
        TemporaryHost *host, NSMutableSet<NSString*> **seenKeysOut) {
    NSMutableArray<NSString*> *ranked = [NSMutableArray array];
    NSMutableSet<NSString*> *seenKeys = [NSMutableSet set];
    for (NSString *rawCandidate in host.gpLocalAddressCandidates) {
        NSString *candidate =
            [Utils gpAddressPortStringByStrippingNonLinkLocalZone:rawCandidate];
        if ([Utils gpLocalRankForAddressPortString:candidate] < 0) {
            continue; // stale/unusable
        }
        NSString *key =
            [Utils gpCanonicalAddressKeyForAddressPortString:candidate]
            ?: candidate;
        if ([seenKeys containsObject:key]) {
            continue; // canonical duplicate
        }
        [seenKeys addObject:key];
        [ranked addObject:candidate];
        if (ranked.count >= 8) {
            break;
        }
    }
    if (seenKeysOut != NULL) {
        *seenKeysOut = seenKeys;
    }
    return ranked;
}

@implementation ServerInfoResponse
@synthesize data, statusCode, statusMessage;

- (void) populateWithData:(NSData *)xml {
    self.data = xml;
    [super parseData];
}

- (BOOL) gpIsForHostUUID:(NSString*)hostUUID {
    // Cleaned-to-cleaned, like DiscoveryWorker's check.
    NSString *responseUUID =
        GPCleanServerString([self getStringTag:TAG_UNIQUE_ID], 128);
    NSString *knownUUID = GPCleanServerString(hostUUID, 128);
    return responseUUID.length > 0
        && (knownUUID.length == 0
            || [responseUUID isEqualToString:knownUUID]);
}

- (NSNumber*) gpApolloPermission {
    NSInteger permission;
    if (![self getIntTag:TAG_APOLLO_PERMISSION value:&permission]
        || permission < 0 || permission > 0xFFFFFFFFLL) {
        return nil;
    }
    return @(permission);
}

- (NSArray<NSString*>*) gpServerCommands {
    // Repeated element: parse the body directly with the
    // same entity-safe options HttpResponse uses, bounded
    // like its node scan (64 commands, names cleaned and
    // capped — they are shown in the Power menu).
    if (self.data.length == 0 || self.data.length > INT_MAX
        || !GPXmlPrologOnlyOk(self.data)) {
        return nil;
    }
    xmlDocPtr docPtr = xmlReadMemory(
        [self.data bytes], (int)[self.data length], NULL, NULL,
        XML_PARSE_NONET | XML_PARSE_NOERROR | XML_PARSE_NOWARNING);
    if (docPtr == NULL) {
        return nil;
    }
    NSMutableArray<NSString*> *commands = nil;
    xmlNodePtr root = xmlDocGetRootElement(docPtr);
    NSUInteger examined = 0;
    for (xmlNodePtr node = root != NULL ? root->children : NULL;
         node != NULL && examined < 256; node = node->next) {
        examined++;
        if (node->type != XML_ELEMENT_NODE
            || xmlStrcmp(node->name,
                         (const xmlChar*)[TAG_APOLLO_SERVER_COMMAND UTF8String]) != 0) {
            continue;
        }
        if (commands == nil) {
            commands = [NSMutableArray array];
        }
        if (commands.count >= 64) {
            break;
        }
        xmlChar* nodeVal = xmlNodeListGetString(
            docPtr, node->xmlChildrenNode, 1);
        NSString *raw = nodeVal != NULL
            ? [NSString stringWithUTF8String:(const char*)nodeVal] : nil;
        if (nodeVal != NULL) {
            xmlFree(nodeVal);
        }
        NSString *name = GPCleanServerString(raw, 128);
        // Keep index alignment with the host's list even
        // for a junk entry: the 0x3000 index addresses the
        // list as advertised, so a dropped entry would
        // shift every later command onto the wrong index.
        [commands addObject:name.length > 0 ? name : @""];
    }
    xmlFreeDoc(docPtr);
    return commands != nil ? [commands copy] : nil;
}

- (void) populateHost:(TemporaryHost*)host {
    // Audit-net V4/V3: provenance. A pinned-HTTPS answer
    // verifies the record (and records the authenticated
    // server major version for the pairing downgrade
    // guard); any other answer to a certless host is an
    // unverified sighting whose MAC/address sets must not
    // persist until pairing/pinned HTTPS confirms them
    // (TemporaryHost.propagateChangesToParent: enforces).
    if (self.gpFromPinnedHttps) {
        host.gpUnverifiedDiscovery = NO;
        NSString *appversion = [[self getStringTag:@"appversion"] trim];
        NSScanner *scanner = [NSScanner scannerWithString:appversion ?: @""];
        NSInteger major = 0;
        if ([scanner scanInteger:&major] && major > 0 && major <= 999) {
            host.gpKnownServerMajorVersion = major;
        }
    } else if (host.serverCert.length == 0) {
        host.gpUnverifiedDiscovery = YES;
    }
    // Review-7: a response missing these tags used to overwrite
    // known identity fields with nil (a nil UUID breaks host
    // identity/pairing matching). Keep the existing value when
    // the tag is absent or empty.
    NSString *name = GPCleanServerString([self getStringTag:TAG_HOSTNAME], 128);
    if (name.length > 0) {
        host.name = name;
    }
    NSString *uuid = GPCleanServerString([self getStringTag:TAG_UNIQUE_ID], 128);
    if (uuid.length > 0) {
        host.uuid = uuid;
    }
    NSString *mac = [[self getStringTag:TAG_MAC_ADDRESS] trim];
    // Review-13 B-L14: only a valid MAC overwrites the known
    // one (junk broke Wake-on-LAN silently).
    if (mac.length > 0 && [WakeOnLanManager isValidMacAddress:mac]) {
        host.mac = mac;
    }
    // Review-12 B-L11: preserve the known current game when
    // the tag is missing (nil overwrote it).
    NSString *currentGame = [[self getStringTag:TAG_CURRENT_GAME] trim];
    // Review-13 B-L14: digits only ("0" = none); junk/empty
    // preserves the known value instead of overwriting it.
    // ASCII digits only: decimalDigitCharacterSet also
    // matches e.g. Arabic-Indic/fullwidth digits, which
    // can never string-match a canonical app id. Store
    // the canonical form AppListResponse gives app.id
    // ("001" -> "1", at most INT_MAX) so the equality
    // checks against app.id can actually hit, and an
    // unmatchable huge digit string cannot overwrite a
    // known value.
    if (currentGame.length > 0 && currentGame.length <= 10
        && [currentGame rangeOfCharacterFromSet:
            [[NSCharacterSet characterSetWithCharactersInString:
                @"0123456789"] invertedSet]].location == NSNotFound) {
        long long parsedGame = [currentGame longLongValue];
        if (parsedGame >= 0 && parsedGame <= INT_MAX) {
            host.currentGame = [@(parsedGame) stringValue];
        }
    }
    
    NSInteger httpsPort;
    // Review-11 B-L8: a server-supplied port outside 1-65535
    // truncated into a wrong port (99999 -> 34463); fall back
    // to the default instead.
    if ([self getIntTag:TAG_HTTPS_PORT value:&httpsPort]
        && httpsPort >= 1 && httpsPort <= 65535) {
        host.httpsPort = (unsigned short)httpsPort;
    }
    else if (host.httpsPort == 0) {
        // Review-12 B-L11: default only when nothing is known —
        // a missing/junk tag must not overwrite a known
        // custom HTTPS port with 47984.
        host.httpsPort = 47984;
    }
    
    // We might get an IPv4 loopback address if we're using GS IPv6 Forwarder
    NSString *lanAddr = [[self getStringTag:TAG_LOCAL_IP] trim];
    // Review-23 B2: prune first, unconditionally (above).
    NSMutableSet<NSString*> *seenKeys = nil;
    NSMutableArray<NSString*> *ranked =
        GPPrunedLocalCandidates(host, &seenKeys);
    NSMutableSet<NSString*> *originalCandidateKeys = [NSMutableSet set];
    for (NSString *candidate in host.gpLocalAddressCandidates) {
        NSString *key =
            [Utils gpCanonicalAddressKeyForAddressPortString:candidate]
            ?: candidate;
        if (key.length > 0) {
            [originalCandidateKeys addObject:key];
        }
    }
    // Review-7: a missing/empty LocalIP fell into this branch
    // (nil hasPrefix: is NO) and stored "(null):47989" / ":47989"
    // as the local address, which every later poll then tried.
    if (lanAddr.length > 0 && GPIsUsableReportedIP(lanAddr, NO)) {
        unsigned short localPort;
        
        // If we reached this host through this port, store our port there
        if (host.activeAddress && [lanAddr isEqualToString:[Utils addressPortStringToAddress:host.activeAddress]]) {
            localPort = [Utils addressPortStringToPort:host.activeAddress];
        }
        else if (host.localAddress) {
            // If there's an existing local address, use the port from that
            localPort = [Utils addressPortStringToPort:host.localAddress];
        }
        else {
            // If all else fails, use 47989
            localPort = 47989;
        }
        
        NSString *reportedLocal =
            [Utils addressAndPortToAddressPortString:lanAddr port:localPort];
        // Review-21 B1: the reported LocalIP must not defeat
        // the mDNS ranking or a proven candidate. It used to
        // overwrite localAddress unconditionally: a host
        // reached through a lower-ranked candidate (the
        // ranked-first interface unreachable) had the failing
        // reported address restored as localAddress and
        // persisted, while the proven candidate — transient,
        // never persisted — was lost on the next launch and
        // every poll burned a timeout on the failing address
        // first. Now: a proven local address (the active
        // address this response arrived on, when it is the
        // known local address or a ranked candidate) stays
        // localAddress so the worker's save persists it, the
        // candidate list is re-pinned proven-first, and the
        // reported address joins the candidates in rank
        // order as a fallback. With no proven address, the
        // reported address is inserted into the ranked
        // candidates by rank instead of jumping the queue.
        // Candidates were pruned above (Review-22/23 B2);
        // an active address in any textual form proves
        // the canonical candidate it matches.
        NSString *activeKey = [Utils
            gpCanonicalAddressKeyForAddressPortString:host.activeAddress];
        NSString *localKey = [Utils
            gpCanonicalAddressKeyForAddressPortString:host.localAddress];
        NSString *reportedKey = [Utils
            gpCanonicalAddressKeyForAddressPortString:reportedLocal];
        NSString *provenCandidate = nil;
        for (NSString *candidate in ranked) {
            NSString *key = [Utils
                gpCanonicalAddressKeyForAddressPortString:candidate];
            if (activeKey != nil && [key isEqualToString:activeKey]) {
                provenCandidate = candidate;
                break;
            }
        }
        // The reported LocalIP itself is proven when this
        // response arrived on it — it then takes precedence
        // over any stale candidate list (previously only an
        // exact string match against localAddress/candidates
        // counted, so reaching the host by its reported
        // address still left a stale candidate first).
        BOOL provenReported = activeKey != nil
            && [activeKey isEqualToString:reportedKey];
        BOOL provenLocal = provenCandidate != nil
            || provenReported
            || (host.activeAddress.length > 0
                && ((activeKey != nil && [activeKey isEqualToString:localKey])
                    || [host.activeAddress isEqualToString:host.localAddress]));
        if (reportedLocal != nil && ranked.count > 0) {
            if (provenReported) {
                // Fresh reported form (and port) first; drop
                // any canonical duplicate of it.
                NSMutableArray<NSString*> *deduped = [NSMutableArray array];
                for (NSString *candidate in ranked) {
                    NSString *key = [Utils
                        gpCanonicalAddressKeyForAddressPortString:candidate];
                    if (![key isEqualToString:reportedKey]) {
                        [deduped addObject:candidate];
                    }
                }
                ranked = deduped;
                [ranked insertObject:reportedLocal atIndex:0];
            } else if (provenCandidate != nil) {
                [ranked removeObject:provenCandidate];
                [ranked insertObject:provenCandidate atIndex:0];
            }
            BOOL alreadyListed = provenReported
                || (reportedKey != nil && [seenKeys containsObject:reportedKey]);
            if (!alreadyListed) {
                NSInteger reportedRank =
                    [Utils gpLocalRankForAddressPortString:reportedLocal];
                if (reportedRank >= 0) {
                    NSUInteger insertAt = ranked.count;
                    for (NSUInteger i = (provenCandidate != nil || provenReported) ? 1 : 0;
                         i < ranked.count; i++) {
                        if ([Utils gpLocalRankForAddressPortString:ranked[i]]
                                > reportedRank) {
                            insertAt = i;
                            break;
                        }
                    }
                    [ranked insertObject:reportedLocal atIndex:insertAt];
                    if (ranked.count > 8) {
                        [ranked removeObjectsInRange:
                            NSMakeRange(8, ranked.count - 8)];
                    }
                }
            }
            if (ranked.count > 8) {
                [ranked removeObjectsInRange:
                    NSMakeRange(8, ranked.count - 8)];
            }
            host.gpLocalAddressCandidates = [ranked copy];
            // Review-22 B2: a proven localAddress that is not
            // itself a candidate stays localAddress — the
            // ranked list must not overwrite the address this
            // response actually arrived on.
            if (!(provenLocal && provenCandidate == nil
                  && !provenReported)) {
                host.localAddress = ranked.firstObject;
            }
        } else if (reportedLocal != nil && !provenLocal) {
            host.localAddress = reportedLocal;
            // Review-22 B2: no usable candidates remain after
            // pruning — clear the stale list instead of
            // leaving it to be merged back later.
            host.gpLocalAddressCandidates = nil;
        } else if (ranked.count == 0) {
            host.gpLocalAddressCandidates = nil; // Review-22 B2
        }
        // provenLocal with no candidates: keep the proven
        // localAddress (and its persistence) as-is.
    } else {
        // Review-23 B2: LocalIP absent or unusable — the
        // pruned candidate list still replaces the stale
        // one, and a localAddress that was itself a pruned
        // candidate (or was never set) falls through to
        // the best surviving candidate. A proven
        // localAddress (this response arrived on it) is
        // never overwritten.
        host.gpLocalAddressCandidates =
            ranked.count > 0 ? [ranked copy] : nil;
        NSString *activeKey = [Utils
            gpCanonicalAddressKeyForAddressPortString:host.activeAddress];
        NSString *localKey = [Utils
            gpCanonicalAddressKeyForAddressPortString:host.localAddress];
        BOOL provenLocal = host.activeAddress.length > 0
            && ((activeKey != nil && [activeKey isEqualToString:localKey])
                || [host.activeAddress isEqualToString:host.localAddress]);
        BOOL localWasPrunedCandidate = localKey != nil
            && [originalCandidateKeys containsObject:localKey]
            && ![seenKeys containsObject:localKey];
        // Junk local repair: a stored localAddress that does
        // not even parse, or parses to an unusable IP, was
        // kept forever when it was not itself a pruned
        // candidate. A parseable hostname is left alone.
        BOOL localIsJunk = host.localAddress.length > 0
            && ([Utils addressPortStringToAddress:host.localAddress] == nil
                || (localKey != nil
                    && [Utils gpLocalRankForAddressPortString:host.localAddress] < 0));
        if (!provenLocal && ranked.count > 0
            && (host.localAddress.length == 0
                || localWasPrunedCandidate || localIsJunk)) {
            host.localAddress = ranked.firstObject;
        } else if (!provenLocal && ranked.count == 0
                   && (localWasPrunedCandidate || localIsJunk)) {
            host.localAddress = nil;
            // Persist the clear: nil alone reads as unknown
            // to propagateChangesToParent: and the junk
            // resurrects from the store on next launch.
            NSMutableSet<NSString*> *cleared =
                [NSMutableSet setWithSet:host.gpClearedAddressFields ?: [NSSet set]];
            [cleared addObject:@"localAddress"];
            host.gpClearedAddressFields = [cleared copy];
        }
    }
    
    // This is a Sunshine extension for WAN port remapping
    NSInteger externalHttpPort;
    // Review-11 B-L8: validate before it truncates into the
    // unsigned-short port parameter below.
    if (![self getIntTag:TAG_EXTERNAL_PORT value:&externalHttpPort]
        || externalHttpPort < 1 || externalHttpPort > 65535) {
        // Review-12 B-L11: preserve a known external port on a
        // missing/junk tag before falling back.
        // Review-26: only an EXPLICIT port on the stored
        // external address is known. A bare STUN address
        // (older builds stored no port) read back as the
        // 47989 default and overwrote a custom-port host's
        // external address with WAN:47989; fall through to
        // the active address's port instead.
        NSRange externalPortRange = NSMakeRange(NSNotFound, 0);
        BOOL externalHasExplicitPort = host.externalAddress != nil
            && [Utils parseAddressPortString:host.externalAddress
                                     address:NULL
                                        port:&externalPortRange]
            && externalPortRange.location != NSNotFound;
        if (externalHasExplicitPort) {
            externalHttpPort = [Utils addressPortStringToPort:host.externalAddress];
        }
        else if (host.activeAddress) {
            externalHttpPort = [Utils addressPortStringToPort:host.activeAddress];
        }
        else {
            // Otherwise use the default
            externalHttpPort = 47989;
        }
    }
    
    // Modern GFE versions don't actually give us a WAN address anymore
    // so we leave the one that we populated from mDNS discovery via STUN.
    NSString *wanAddr = [[self getStringTag:TAG_EXTERNAL_IP] trim];
    if (wanAddr.length > 0 && GPIsUsableReportedIP(wanAddr, YES)) {
        host.externalAddress = [Utils addressAndPortToAddressPortString:wanAddr port:externalHttpPort];
    }
    else if (host.externalAddress) {
        // If we have an external address (via STUN) already, we still need to populate the port.
        // Scope is part of usable: a stored external
        // address that is junk OR a private/CGNAT/
        // link-local/ULA IP parses and rebuilt cleanly
        // before, so it was kept and polled forever as a
        // WAN address it can never be. Clear it and
        // persist the clear. (A reported WAN address in
        // those ranges is already rejected above and does
        // not clear a valid stored external address.)
        NSString *validatedExternal = [TemporaryHost
            gpValidatedAddress:host.externalAddress
                      forField:@"externalAddress"];
        if (validatedExternal == nil) {
            host.externalAddress = nil;
            NSMutableSet<NSString*> *cleared =
                [NSMutableSet setWithSet:host.gpClearedAddressFields ?: [NSSet set]];
            [cleared addObject:@"externalAddress"];
            host.gpClearedAddressFields = [cleared copy];
        } else {
            NSString *rebuilt = [Utils addressAndPortToAddressPortString:[Utils addressPortStringToAddress:validatedExternal] port:(unsigned short)externalHttpPort];
            if (rebuilt != nil) {
                host.externalAddress = rebuilt;
            }
        }
    }
    
    NSString *state = [[self getStringTag:TAG_STATE] trim];
    if (state.length > 0 && ![state hasSuffix:@"_SERVER_BUSY"]) {
        // GFE 2.8 started keeping currentgame set to the last game played. As a result, it no longer
        // has the semantics that its name would indicate. To contain the effects of this change as much
        // as possible, we'll force the current game to zero if the server isn't in a streaming session.
        host.currentGame = @"0";
    }
    
    // GFE uses the Mjolnir codename in their state enum values.
    // Review-12 B-L11: only overwrite when state was reported.
    if (state.length > 0) {
        host.isNvidiaServerSoftware = [state containsString:@"MJOLNIR"];
    }
    
    NSInteger pairStatus;
    if ([self getIntTag:TAG_PAIR_STATUS value:&pairStatus]
        && (pairStatus == 0 || pairStatus == 1)) {
        // Review-13 B-M1: the server saying "paired" is not
        // enough — without the pinned cert there is nothing to
        // verify TLS against, so this phone must pair again.
        host.pairState = (pairStatus && host.serverCert.length > 0)
            ? PairStatePaired : PairStateUnpaired;
    } else if (host.pairState == PairStateUnknown) {
        // Review-12 B-L11: missing/junk PairStatus preserves a
        // known pair state instead of resetting it to Unknown.
        host.pairState = PairStateUnknown;
    }
    
    NSInteger codecMode;
    if ([self getIntTag:@"ServerCodecModeSupport" value:&codecMode]
        && codecMode >= 0 && codecMode <= 0xFFFF) {
        host.serverCodecModeSupport = (int)codecMode;
    }

    // v2.60 group C: Apollo extensions. Only a paired-
    // HTTPS response carrying the tags updates them — an
    // unauthenticated HTTP answer must neither clear what
    // paired HTTPS reported nor plant its own permission
    // bitmask / command list (the indices would later run
    // against the real host), and stock Sunshine simply
    // never sets them.
    if (self.gpFromPinnedHttps) {
        NSNumber *apolloPermission = [self gpApolloPermission];
        if (apolloPermission != nil) {
            host.gpApolloPermission = apolloPermission;
        }
        NSArray<NSString*> *serverCommands = [self gpServerCommands];
        if (serverCommands != nil) {
            host.gpServerCommands = serverCommands;
        }
    }

    // This populate may have repopulated a field that was
    // cleared earlier (junk local pruned, then a usable
    // LocalIP/candidate arrived; junk external cleared,
    // then a usable WAN address arrived). Its cleared
    // marker is stale now: prune it, or it blocks
    // duplicate merge-back and can persist a clear over
    // the valid stored address once the value later
    // reads as unknown.
    [host gpPruneClearedAddressFieldsForRepopulatedFields];
}

@end
