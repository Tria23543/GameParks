//
//  Utils.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/20/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "Utils.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netdb.h>

@implementation Utils
NSString *const deviceName = @"roth";

+ (NSData*) randomBytes:(NSInteger)length {
    char* bytes = malloc(length);
    arc4random_buf(bytes, length);
    NSData* randomData = [NSData dataWithBytes:bytes length:length];
    free(bytes);
    return randomData;
}

+ (NSData*) hexToBytes:(NSString*) hex {
    unsigned long len = [hex length];
    NSMutableData* data = [NSMutableData dataWithCapacity:len / 2];
    char byteChars[3] = {'\0','\0','\0'};
    unsigned long wholeByte;
    
    const char *chars = [hex UTF8String];
    int i = 0;
    // Review-7: an odd-length hex string (server-controlled in
    // pairing) read one byte past the end of the buffer. Ignore
    // a trailing unpaired nibble.
    while (i + 1 < (int)len) {
        byteChars[0] = chars[i++];
        byteChars[1] = chars[i++];
        wholeByte = strtoul(byteChars, NULL, 16);
        [data appendBytes:&wholeByte length:1];
    }
    
    return data;
}

+ (NSString*) bytesToHex:(NSData*)data {
    const unsigned char* bytes = [data bytes];
    NSMutableString *hex = [[NSMutableString alloc] init];
    for (int i = 0; i < [data length]; i++) {
        [hex appendFormat:@"%02X" , bytes[i]];
    }
    return hex;
}

+ (BOOL)isActiveNetworkVPN {
    NSDictionary *dict = CFBridgingRelease(CFNetworkCopySystemProxySettings());
    NSArray *keys = [dict[@"__SCOPED__"] allKeys];
    for (NSString *key in keys) {
        if ([key containsString:@"tap"] ||
            [key containsString:@"tun"] ||
            [key containsString:@"ppp"] ||
            [key containsString:@"ipsec"]) {
            return YES;
        }
    }
    return NO;
}

#if !TARGET_OS_TV
+ (void) launchUrl:(NSString*)urlString {
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:urlString] options:@{} completionHandler:nil];
}
#endif

+ (void) addHelpOptionToDialog:(UIAlertController*)dialog {
#if !TARGET_OS_TV
    // tvOS doesn't have a browser
    [dialog addAction:[UIAlertAction actionWithTitle:@"Help" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
        [Utils launchUrl:@"https://github.com/moonlight-stream/moonlight-docs/wiki/Troubleshooting"];
    }]];
#endif
}

+ (BOOL) parseAddressPortString:(NSString*)addressPort address:(NSRange*)address port:(NSRange*)port {
    // Review-12 B-L7: validate the whole string. The old parse
    // accepted spaces, schemes, paths, junk after a bracket and
    // unbracketed IPv6 (cut at the first colon, so
    // "2001:db8::1" became host "2001"), and callers then built
    // URLs like "http://(null):47989" or polled a wrong host.
    if (addressPort.length == 0) {
        return FALSE;
    }
    // Review-15 B2: NULL out-params are tolerated (Connection
    // passed port:NULL and the writes below crashed). Ranges
    // land in locals when the caller does not want them.
    NSRange localAddress, localPort;
    if (address == NULL) address = &localAddress;
    if (port == NULL) port = &localPort;
    *address = NSMakeRange(NSNotFound, 0);
    *port = NSMakeRange(NSNotFound, 0);
    NSCharacterSet *forbidden = [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n/?#@\\"];
    if ([addressPort rangeOfCharacterFromSet:forbidden].location != NSNotFound
        || [addressPort rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
        return FALSE;
    }

    if ([addressPort hasPrefix:@"["]) {
        // Bracketed IPv6, optionally with :port after the bracket.
        NSUInteger closing = [addressPort rangeOfString:@"]"].location;
        if (closing == NSNotFound || closing < 3) {
            return FALSE;
        }
        NSString *inside = [addressPort substringWithRange:NSMakeRange(1, closing - 1)];
        if (![inside containsString:@":"] || ![self gpIsValidIPv6String:inside]) {
            return FALSE; // Review-13 B-L14
        }
        *address = NSMakeRange(1, closing - 1);
        NSString *rest = [addressPort substringFromIndex:closing + 1];
        if (rest.length == 0) {
            *port = NSMakeRange(NSNotFound, 0);
            return TRUE;
        }
        if (![rest hasPrefix:@":"] || rest.length < 2) {
            return FALSE;
        }
        *port = NSMakeRange(closing + 2, rest.length - 1);
        return [self gpIsValidPortString:[addressPort substringWithRange:*port]];
    }
    if ([addressPort containsString:@"["] || [addressPort containsString:@"]"]) {
        return FALSE;
    }

    NSUInteger colons = [[addressPort componentsSeparatedByString:@":"] count] - 1;
    if (colons == 0) {
        if (![self gpIsValidHostString:addressPort]) {
            return FALSE;
        }
        *address = NSMakeRange(0, [addressPort length]);
        *port = NSMakeRange(NSNotFound, 0);
        return TRUE;
    }
    if (colons > 1) {
        // Unbracketed IPv6 literal with no port.
        if (![self gpIsValidIPv6String:addressPort]) {
            return FALSE; // Review-13 B-L14
        }
        *address = NSMakeRange(0, [addressPort length]);
        *port = NSMakeRange(NSNotFound, 0);
        return TRUE;
    }
    NSUInteger separator = [addressPort rangeOfString:@":"].location;
    NSString *host = [addressPort substringToIndex:separator];
    NSString *portString = [addressPort substringFromIndex:separator + 1];
    if (![self gpIsValidHostString:host] || ![self gpIsValidPortString:portString]) {
        return FALSE;
    }
    *address = NSMakeRange(0, separator);
    *port = NSMakeRange(separator + 1, portString.length);
    return TRUE;
}

+ (BOOL) gpIsValidHostString:(NSString*)host {
    // Review-13 B-L14: real label/IP rules. "..", "-x-",
    // "a..b", 64-char labels and "999.999.999.999" all passed
    // the old charset check and were stored/polled forever.
    if (host.length == 0 || host.length > 253) {
        return FALSE;
    }
    if ([host rangeOfCharacterFromSet:
        [[NSCharacterSet characterSetWithCharactersInString:
            @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._"] invertedSet]].location != NSNotFound) {
        return FALSE;
    }
    // IP-looking (digits and dots only) must really parse.
    if ([host rangeOfCharacterFromSet:
        [[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet]].location == NSNotFound) {
        struct in_addr addr;
        return inet_pton(AF_INET, [host UTF8String], &addr) == 1;
    }
    for (NSString *label in [host componentsSeparatedByString:@"."]) {
        if (label.length == 0 || label.length > 63
            || [label hasPrefix:@"-"] || [label hasSuffix:@"-"]
            || [label hasPrefix:@"_"] || [label hasSuffix:@"_"]) {
            return FALSE;
        }
    }
    return TRUE;
}

+ (BOOL) gpIsValidIPv6String:(NSString*)host {
    // Review-13 B-L14: ":::", "1::2::3", "%zone junk" passed
    // the charset check; inet_pton is the authority. A zone
    // suffix (%en0 / %12) is stripped before parsing.
    NSString *literal = host;
    NSRange zone = [literal rangeOfString:@"%"];
    if (zone.location != NSNotFound) {
        NSString *zoneName = [literal substringFromIndex:zone.location + 1];
        if (zoneName.length == 0 || zoneName.length > 16
            || [zoneName rangeOfCharacterFromSet:
                [[NSCharacterSet characterSetWithCharactersInString:
                    @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"] invertedSet]].location != NSNotFound) {
            return FALSE;
        }
        literal = [literal substringToIndex:zone.location];
    }
    struct in6_addr addr;
    return inet_pton(AF_INET6, [literal UTF8String], &addr) == 1;
}

+ (BOOL) gpIsValidPortString:(NSString*)portString {
    if (portString.length == 0 || portString.length > 5) {
        return FALSE;
    }
    NSScanner *scanner = [NSScanner scannerWithString:portString];
    NSInteger port = 0;
    return [scanner scanInteger:&port] && [scanner isAtEnd]
        && port >= 1 && port <= 65535;
}

+ (NSString*) addressPortStringToAddress:(NSString*)addressPort {
    NSRange addressRange, portRange;
    if (![self parseAddressPortString:addressPort address:&addressRange port:&portRange]) {
        return nil;
    }
    
    return [addressPort substringWithRange:addressRange];
}

+ (unsigned short) addressPortStringToPort:(NSString*)addressPort {
    NSRange addressRange, portRange;
    if (![self parseAddressPortString:addressPort address:&addressRange port:&portRange] || portRange.location == NSNotFound) {
        return 47989;
    }

    // Review-11 B-L8: validate the whole port string and its
    // range — "99999" truncated to a wrong port, "0"/"-1"/
    // "abc" became 0/65535, all silently polled forever.
    NSString *portString = [addressPort substringWithRange:portRange];
    NSScanner *scanner = [NSScanner scannerWithString:portString];
    NSInteger port = 0;
    if (![scanner scanInteger:&port] || ![scanner isAtEnd]
        || port < 1 || port > 65535) {
        return 47989;
    }
    return (unsigned short)port;
}

+ (NSString*) addressAndPortToAddressPortString:(NSString*)address port:(unsigned short)port {
    // Review-11 B-L4: no address, no string — formatting nil
    // produced the literal "(null):47989".
    if (address.length == 0) {
        return nil;
    }
    // Review-11 B-L8: port 0 is never a real host port.
    if (port == 0) {
        port = 47989;
    }
    // Review-12 B-L7: an address that does not parse back is
    // not stored (no "(null):port", no scheme/path junk).
    if ([address hasPrefix:@"["] && [address hasSuffix:@"]"]) {
        address = [address substringWithRange:NSMakeRange(1, address.length - 2)];
    }
    NSString *probe = [address containsString:@":"]
        ? [NSString stringWithFormat:@"[%@]:%u", address, port]
        : [NSString stringWithFormat:@"%@:%u", address, port];
    if ([self addressPortStringToAddress:probe] == nil) {
        return nil;
    }
    return probe;
}

@end

@implementation NSString (NSStringWithTrim)

- (NSString *)trim {
    return [self stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

@end
