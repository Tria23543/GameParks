//
//  WakeOnLanManager.h
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "TemporaryHost.h"

struct addrinfo;

// Review-32: bounded getaddrinfo, shared by the STUN
// resolver and the manual-add hostname checks. getaddrinfo
// has no timeout parameter and can block for tens of
// seconds on a broken resolver; it runs on a dedicated
// queue with a hard cap on in-flight resolutions
// (abandoned ones included — a timed-out waiter leaves
// its resolver thread occupied until getaddrinfo returns,
// and that occupation counts against the cap, so repeated
// timeouts fail fast instead of accumulating threads in
// the global pool). The waiter waits at most
// timeoutSeconds; on timeout the late result is freed by
// the resolver block and never used. On success
// *outAddrs is caller-owned (freeaddrinfo). Returns NO
// on resolution failure, timeout, or cap exhaustion.
BOOL GPBoundedGetAddrInfo(NSString *host, NSString *service,
                          int family, int socktype, int protocol,
                          NSTimeInterval timeoutSeconds,
                          struct addrinfo **outAddrs);

@interface WakeOnLanManager : NSObject

/// Review-11 B-L5: a usable MAC is exactly 12 hex digits
/// (separators optional) and not all zero. Anything else
/// produced a malformed magic packet while the UI still
/// reported "Wake-up sent".
+ (BOOL) isValidMacAddress:(NSString*)mac;
/// Returns NO (sending nothing) when the MAC is unusable.
/// YES means a magic packet was sent to a unicast local
/// candidate or a derived directed subnet broadcast; the
/// limited broadcast (255.255.255.255) is also tried but a
/// send to it alone does not count as success.
+ (BOOL) wakeHost:(TemporaryHost*)host;
/// v2.62: wake with an explicit MAC (manual Ethernet-MAC
/// override) instead of host.mac.
+ (BOOL) wakeHost:(TemporaryHost*)host withMacAddress:(NSString*)mac;

@end
