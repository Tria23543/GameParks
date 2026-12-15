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

    for (int i = 0; i < 5; i++) {
        NSString* address;
        struct addrinfo hints, *res, *curr;
        
        // try all ip addresses
        if (i == 0 && host.localAddress != nil) {
            address = host.localAddress;
        } else if (i == 1 && host.externalAddress != nil) {
            address = host.externalAddress;
        } else if (i == 2 && host.address != nil) {
            address = host.address;
        } else if (i == 3 && host.ipv6Address != nil) {
            address = host.ipv6Address;
        } else if (i == 4) {
            address = @"255.255.255.255";
        } else {
            // Requested address wasn't present
            continue;
        }
        
        // Get the raw address and base port from the address+port string
        NSString* rawAddress = [Utils addressPortStringToAddress:address];
        unsigned short basePort = [Utils addressPortStringToPort:address];
        
        memset(&hints, 0, sizeof(hints));
        hints.ai_family = AF_UNSPEC;
        hints.ai_flags = AI_ADDRCONFIG;
        if (getaddrinfo([rawAddress UTF8String], NULL, &hints, &res) != 0 || res == NULL) {
            // Failed to resolve address
            Log(LOG_E, @"Failed to resolve WOL address");
            continue;
        }
        
        // Try all addresses that this DNS name resolves to. We have
        // to create a new socket each time because the addresses
        // may be different address families.
        for (curr = res; curr != NULL; curr = curr->ai_next) {
            int wolSocket;
            int val;
            
            wolSocket = socket(curr->ai_family, SOCK_DGRAM, IPPROTO_UDP);
            if (wolSocket < 0) {
                Log(LOG_E, @"Failed to create WOL socket");
                continue;
            }
            
            val = 1;
            setsockopt(wolSocket, SOL_SOCKET, SO_BROADCAST, &val, sizeof(val));
            
            struct sockaddr_storage addr;
            memset(&addr, 0, sizeof(addr));
            memcpy(&addr, curr->ai_addr, curr->ai_addrlen);
            
            for (int j = 0; j < numStaticPorts; j++) {
                [WakeOnLanManager populateAddress:&addr withPort:staticPorts[j]];
                long err = sendto(wolSocket,
                                 [wolPayload bytes],
                                 [wolPayload length],
                                 0,
                                 (struct sockaddr*)&addr,
                                 curr->ai_addrlen);
                if (err == (long)[wolPayload length]) {
                    sentAny = YES;
                }
                Log(LOG_I, @"Sending WOL packet to port %u returned: %ld", staticPorts[j], err);
            }
            
            for (int j = 0; j < numDynamicPorts; j++) {
                // Offset the WoL dynamic ports by the base port.
                // Review-12 B-L5: clamp — a base port near either
                // end wrapped the unsigned short to a wrong port.
                int portValue = ((int)dynamicPorts[j] - 47989) + basePort;
                if (portValue < 1 || portValue > 65535) {
                    continue;
                }
                unsigned short port = (unsigned short)portValue;
                
                [WakeOnLanManager populateAddress:&addr withPort:port];
                long err = sendto(wolSocket,
                                 [wolPayload bytes],
                                 [wolPayload length],
                                 0,
                                 (struct sockaddr*)&addr,
                                 curr->ai_addrlen);
                if (err == (long)[wolPayload length]) {
                    sentAny = YES;
                }
                Log(LOG_I, @"Sending WOL packet to port %u returned: %ld", port, err);
            }
            
            close(wolSocket);
        }
        freeaddrinfo(res);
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
