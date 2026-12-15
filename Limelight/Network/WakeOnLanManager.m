//
//  WakeOnLanManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/2/15.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "WakeOnLanManager.h"
#import "Utils.h"
#import <CoreFoundation/CoreFoundation.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <netdb.h>

@implementation WakeOnLanManager

static const int numStaticPorts = 2;
static const int staticPorts[numStaticPorts] = {
    9, // Standard WOL port (privileged port)
    47009, // Port opened by Moonlight Internet Hosting Tool for WoL (non-privileged port)
};
static const int numDynamicPorts = 5;
static const int dynamicPorts[numDynamicPorts] = {
    47998, 47999, 48000, 48002, 48010, // Ports opened by GFE/Sunshine
};

+ (void) populateAddress:(struct sockaddr_storage*)addr withPort:(unsigned short)port {
    if (addr->ss_family == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in*)addr;
        sin->sin_port = htons(port);
    }
    else if (addr->ss_family == AF_INET6) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6*)addr;
        sin6->sin6_port = htons(port);
    }
}

+ (BOOL) isValidMacAddress:(NSString*)mac {
    NSString *hex = [[mac stringByReplacingOccurrencesOfString:@":" withString:@""]
                     stringByReplacingOccurrencesOfString:@"-" withString:@""];
    hex = [hex stringByReplacingOccurrencesOfString:@"." withString:@""];
    if (hex.length != 12) {
        return NO;
    }
    NSCharacterSet *nonHex = [[NSCharacterSet characterSetWithCharactersInString:
        @"0123456789abcdefABCDEF"] invertedSet];
    if ([hex rangeOfCharacterFromSet:nonHex].location != NSNotFound) {
        return NO;
    }
    // All-zero is "no MAC reported", not an address.
    if ([hex rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"123456789abcdefABCDEF"]].location == NSNotFound) {
        return NO;
    }
    // Review-12 B-L5: broadcast (ff:ff:…) and multicast (low
    // bit of the first octet set) are not a PC's MAC — a wake
    // packet addressed to them wakes nothing in particular.
    unsigned int firstOctet = 0;
    [[NSScanner scannerWithString:[hex substringToIndex:2]] scanHexInt:&firstOctet];
    return (firstOctet & 0x01) == 0;
}

+ (BOOL) wakeHost:(TemporaryHost*)host {
    // Review-11 B-L5: validate first; success is only
    // reported for a packet that could actually wake.
    if (![WakeOnLanManager isValidMacAddress:host.mac]) {
        Log(LOG_W, @"WOL: unusable MAC address: %@", host.mac);
        return NO;
    }
    NSData* wolPayload = [WakeOnLanManager createPayload:host];
    if (wolPayload.length != 102) {
        return NO;
    }
    // Review-12 B-L5: success means a packet actually went out.
    BOOL sentAny = NO;

    // Review-13 B-L13: literal IPs only, parsed with
    // inet_pton. getaddrinfo ran synchronously per address
    // on the caller's thread — the Wake button and
    // Connecting's wake step are on the UI thread, and a
    // hostname lookup for a sleeping PC could hang the
    // interface for seconds (and would not resolve anyway).
    NSArray<NSString*> *candidates = @[
        host.localAddress ?: @"", host.externalAddress ?: @"",
        host.address ?: @"", host.ipv6Address ?: @"",
        host.activeAddress ?: @"", @"255.255.255.255"];
    for (NSString* address in candidates) {
        if (address.length == 0) {
            continue;
        }
        NSString* rawAddress = [Utils addressPortStringToAddress:address];
        unsigned short basePort = [Utils addressPortStringToPort:address];
        NSString *literal = [rawAddress stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSRange zone = [literal rangeOfString:@"%"];
        if (zone.location != NSNotFound) {
            literal = [literal substringToIndex:zone.location];
        }
        struct sockaddr_storage addr;
        memset(&addr, 0, sizeof(addr));
        socklen_t addrLen = 0;
        struct sockaddr_in *v4 = (struct sockaddr_in *)&addr;
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&addr;
        if (inet_pton(AF_INET, [literal UTF8String], &v4->sin_addr) == 1) {
            v4->sin_family = AF_INET;
            addrLen = sizeof(struct sockaddr_in);
        } else if (inet_pton(AF_INET6, [literal UTF8String], &v6->sin6_addr) == 1) {
            v6->sin6_family = AF_INET6;
            addrLen = sizeof(struct sockaddr_in6);
        } else {
            continue; // hostname or junk: skip, never resolve
        }
        int wolSocket = socket(addr.ss_family, SOCK_DGRAM, IPPROTO_UDP);
        if (wolSocket < 0) {
            continue;
        }
        int val = 1;
        setsockopt(wolSocket, SOL_SOCKET, SO_BROADCAST, &val, sizeof(val));
        for (int j = 0; j < numStaticPorts; j++) {
            [WakeOnLanManager populateAddress:&addr withPort:staticPorts[j]];
            long err = sendto(wolSocket, [wolPayload bytes],
                              [wolPayload length], 0,
                              (struct sockaddr*)&addr, addrLen);
            if (err == (long)[wolPayload length]) {
                sentAny = YES;
            }
        }
        for (int j = 0; j < numDynamicPorts; j++) {
            int portValue = ((int)dynamicPorts[j] - 47989) + basePort;
            if (portValue < 1 || portValue > 65535) {
                continue;
            }
            [WakeOnLanManager populateAddress:&addr
                                     withPort:(unsigned short)portValue];
            long err = sendto(wolSocket, [wolPayload bytes],
                              [wolPayload length], 0,
                              (struct sockaddr*)&addr, addrLen);
            if (err == (long)[wolPayload length]) {
                sentAny = YES;
            }
        }
        close(wolSocket);
    }
    return sentAny; // Review-12 B-L5
}

+ (NSData*) createPayload:(TemporaryHost*)host {
    NSMutableData* payload = [[NSMutableData alloc] initWithCapacity:102];
    
    // 6 bytes of FF
    UInt8 header = 0xFF;
    for (int i = 0; i < 6; i++) {
        [payload appendBytes:&header length:1];
    }
    
    // 16 repitiions of MAC address
    NSData* macAddress = [self macStringToBytes:host.mac];
    for (int j = 0; j < 16; j++) {
        [payload appendData:macAddress];
    }
    
    return payload;
}

+ (NSData*) macStringToBytes:(NSString*)mac {
    // Review-11 B-L5: strip every separator the validator
    // accepts, so the payload bytes match the validated MAC.
    NSString* macString = [[mac stringByReplacingOccurrencesOfString:@":" withString:@""]
                           stringByReplacingOccurrencesOfString:@"-" withString:@""];
    macString = [macString stringByReplacingOccurrencesOfString:@"." withString:@""];
    Log(LOG_D, @"MAC: %@", macString);
    return [Utils hexToBytes:macString];
}

@end
