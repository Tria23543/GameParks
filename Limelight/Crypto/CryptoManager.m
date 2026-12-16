//
//  CryptoManager.m
//  Moonlight
//
//  Created by Diego Waxemberg on 10/14/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "CryptoManager.h"
#import "mkcert.h"
#import <Security/Security.h> // audit-net V7 tvOS Keychain
#include <time.h>

#include <openssl/sha.h>
#include <openssl/x509.h>
#include <openssl/pem.h>
#include <openssl/evp.h>
#include <openssl/pkcs12.h>

// Review-14 B-F10: one guarded mem-BIO constructor — empty or
// >INT_MAX data and allocation failure return NULL, and every
// PEM read below checks before use (BIO_new_mem_buf(NULL,0)
// results fed straight into PEM_read_bio_* crashed).
static BIO *GPMemBIO(NSData *data) {
    if (data.length == 0 || data.length > INT_MAX) return NULL;
    // Review-15 B1: this returned GPMemBIO(data) — infinite
    // recursion on every cert/key parse.
    return BIO_new_mem_buf([data bytes], (int)data.length);
}

@implementation CryptoManager
static const int SHA1_HASH_LENGTH = 20;
static const int SHA256_HASH_LENGTH = 32;
static NSData* key = nil;
static NSData* cert = nil;
static NSData* p12 = nil;

// The three caches above are one identity set and are only
// ever touched under @synchronized ([CryptoManager class])
// — the same lock generateKeyPairUsingSSL already held.
// Readers used to check-then-set them unsynchronised, so a
// reader racing a regeneration could cache/return a torn
// set (new cert with the old key/p12), and two racing
// readers could interleave loads. @synchronized is
// recursive, so the generate path (which holds the lock
// and assigns the set directly) composes with the locked
// readers/writer below.
// Keep a cache entry in step with a part that just landed
// in the store, so no reader serves the previous
// generation until the next generate call. Caller holds
// the class lock.
static void GPUpdateCryptoCache(NSString *item, NSData *data) {
    if ([item isEqualToString:@"client.crt"]) cert = data;
    else if ([item isEqualToString:@"client.p12"]) p12 = data;
    else if ([item isEqualToString:@"client.key"]) key = data;
}

- (NSData*) createAESKeyFromSaltSHA1:(NSData*)saltedPIN {
    return [[self SHA1HashData:saltedPIN] subdataWithRange:NSMakeRange(0, 16)];
}

- (NSData*) createAESKeyFromSaltSHA256:(NSData*)saltedPIN {
    return [[self SHA256HashData:saltedPIN] subdataWithRange:NSMakeRange(0, 16)];
}

- (NSData*) SHA1HashData:(NSData*)data {
    unsigned char sha1[SHA1_HASH_LENGTH];
    SHA1([data bytes], [data length], sha1);
    NSData* bytes = [NSData dataWithBytes:sha1 length:sizeof(sha1)];
    return bytes;
}

- (NSData*) SHA256HashData:(NSData*)data {
    unsigned char sha256[SHA256_HASH_LENGTH];
    SHA256([data bytes], [data length], sha256);
    NSData* bytes = [NSData dataWithBytes:sha256 length:sizeof(sha256)];
    return bytes;
}

- (NSData*) aesEncrypt:(NSData*)data withKey:(NSData*)key {
    // Review-13 B-L7: NULL ctx / failed init / wrong key or
    // data length fed straight into Update (assert-only check,
    // compiled out in Release) produced garbage pairing data.
    if (key.length != 16 || data.length == 0 || data.length % 16 != 0
        || data.length > INT_MAX) {
        return nil;
    }
    EVP_CIPHER_CTX* cipher = EVP_CIPHER_CTX_new();
    if (cipher == NULL) {
        return nil;
    }
    NSMutableData* ciphertext = [NSMutableData dataWithLength:[data length]];
    int ciphertextLen = 0;
    BOOL ok = EVP_EncryptInit(cipher, EVP_aes_128_ecb(), [key bytes], NULL) == 1
        && EVP_CIPHER_CTX_set_padding(cipher, 0) == 1
        && EVP_EncryptUpdate(cipher, [ciphertext mutableBytes], &ciphertextLen,
                             [data bytes], (int)[data length]) == 1
        && ciphertextLen == (int)[ciphertext length];
    EVP_CIPHER_CTX_free(cipher);
    return ok ? ciphertext : nil;
}

- (NSData*) aesDecrypt:(NSData*)data withKey:(NSData*)key {
    if (key.length != 16 || data.length == 0 || data.length % 16 != 0
        || data.length > INT_MAX) {
        return nil; // Review-13 B-L7: see aesEncrypt
    }
    EVP_CIPHER_CTX* cipher = EVP_CIPHER_CTX_new();
    if (cipher == NULL) {
        return nil;
    }
    NSMutableData* plaintext = [NSMutableData dataWithLength:[data length]];
    int plaintextLen = 0;
    BOOL ok = EVP_DecryptInit(cipher, EVP_aes_128_ecb(), [key bytes], NULL) == 1
        && EVP_CIPHER_CTX_set_padding(cipher, 0) == 1
        && EVP_DecryptUpdate(cipher, [plaintext mutableBytes], &plaintextLen,
                             [data bytes], (int)[data length]) == 1
        && plaintextLen == (int)[plaintext length];
    EVP_CIPHER_CTX_free(cipher);
    return ok ? plaintext : nil;
}

+ (NSData*) pemToDer:(NSData*)pemCertBytes {
    X509* x509;
    
    if (pemCertBytes.length == 0 || pemCertBytes.length > INT_MAX) {
        return nil; // Review-13 B-L7
    }
    BIO* bio = GPMemBIO(pemCertBytes);
    if (bio == NULL) {
        return nil;
    }
    x509 = bio != NULL ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
    BIO_free(bio);

    // Review-8: plaincert is server-controlled; a malformed cert
    // parses to NULL and must fail pairing, not feed NULL into
    // i2d_X509_bio / pin a nil cert for the TLS challenge.
    if (!x509) {
        Log(LOG_E, @"Unable to parse certificate in memory");
        return nil;
    }

    bio = BIO_new(BIO_s_mem());
    if (bio == NULL || i2d_X509_bio(bio, x509) <= 0) {
        BIO_free(bio);
        X509_free(x509);
        return nil; // Review-13 B-L7
    }
    X509_free(x509);

    BUF_MEM* mem = NULL;
    BIO_get_mem_ptr(bio, &mem);
    if (mem == NULL || mem->data == NULL || mem->length == 0) {
        BIO_free(bio);
        return nil;
    }
    NSData* ret = [[NSData alloc] initWithBytes:mem->data length:mem->length];
    BIO_free(bio);
    
    return ret;
}

+ (BOOL) gpServerCertIsAcceptable:(NSData*)pemCertBytes {
    BIO* bio = GPMemBIO(pemCertBytes);
    X509* x509 = bio != NULL ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
    BIO_free(bio);
    if (x509 == NULL) {
        return NO;
    }
    BOOL ok = NO;
    EVP_PKEY* pubKey = X509_get_pubkey(x509);
    if (pubKey != NULL) {
        int baseId = EVP_PKEY_base_id(pubKey);
        if (baseId == EVP_PKEY_RSA || baseId == EVP_PKEY_RSA_PSS) {
            ok = EVP_PKEY_bits(pubKey) >= 2048;
        } else if (baseId == EVP_PKEY_EC) {
            ok = EVP_PKEY_bits(pubKey) >= 256;
        } else if (baseId == EVP_PKEY_ED25519) {
            ok = YES;
        }
        EVP_PKEY_free(pubKey);
    }
    if (ok) {
        // Validity sanity with 30 days of clock-skew slack.
        // X509_cmp_time(ctm, &t): -1 ctm<t, 0 equal, 1 ctm>t,
        // -2 error.
        const ASN1_TIME *notBefore = X509_get0_notBefore(x509);
        const ASN1_TIME *notAfter = X509_get0_notAfter(x509);
        if (notBefore == NULL || notAfter == NULL) {
            ok = NO;
        } else {
            time_t skew = 30 * 24 * 60 * 60;
            time_t now = time(NULL);
            time_t beforeLimit = now + skew;
            time_t afterLimit = now - skew;
            int beforeCmp = X509_cmp_time(notBefore, &beforeLimit);
            int afterCmp = X509_cmp_time(notAfter, &afterLimit);
            if (beforeCmp > 0 || beforeCmp == -2 || afterCmp < 0) {
                ok = NO;
            }
        }
    }
    X509_free(x509);
    return ok;
}

- (bool) verifySignature:(NSData *)data withSignature:(NSData*)signature andCert:(NSData*)cert {
    X509* x509;
    BIO* bio = GPMemBIO(cert);
    x509 = bio != NULL ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
    
    BIO_free(bio);
    
    if (!x509) {
        Log(LOG_E, @"Unable to parse certificate in memory");
        return NULL;
    }
    
    EVP_PKEY* pubKey = X509_get_pubkey(x509);
    EVP_MD_CTX *mdctx = EVP_MD_CTX_create();
    // Review-13 B-L7: NULL pubkey/ctx and failed init/update
    // must fail verification, not crash or pass by accident.
    int result = 0;
    if (pubKey != NULL && mdctx != NULL && data.length > 0 && signature.length > 0
        && EVP_DigestVerifyInit(mdctx, NULL, EVP_sha256(), NULL, pubKey) == 1
        && EVP_DigestVerifyUpdate(mdctx, [data bytes], [data length]) == 1) {
        result = EVP_DigestVerifyFinal(mdctx, (unsigned char*)[signature bytes], [signature length]);
    }
    
    X509_free(x509);
    EVP_PKEY_free(pubKey);
    EVP_MD_CTX_destroy(mdctx);
    
    return result > 0;
}

- (NSData *)signData:(NSData *)data withKey:(NSData *)key {
    BIO* bio = GPMemBIO(key);
    
    EVP_PKEY* pkey;
    pkey = bio != NULL ? PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL) : NULL;
    
    BIO_free(bio);
    
    if (!pkey) {
        Log(LOG_E, @"Unable to parse private key in memory!");
        return NULL;
    }
    
    EVP_MD_CTX *mdctx = EVP_MD_CTX_create();
    // Review-13 B-L7: checked init/update/length/malloc — an
    // uninitialised slen sized the malloc on failure.
    size_t slen = 0;
    unsigned char* signature = NULL;
    int result = 0;
    if (mdctx != NULL && data.length > 0
        && EVP_DigestSignInit(mdctx, NULL, EVP_sha256(), NULL, pkey) == 1
        && EVP_DigestSignUpdate(mdctx, [data bytes], [data length]) == 1
        && EVP_DigestSignFinal(mdctx, NULL, &slen) == 1 && slen > 0) {
        signature = malloc(slen);
        if (signature != NULL) {
            result = EVP_DigestSignFinal(mdctx, signature, &slen);
        }
    }
    
    EVP_PKEY_free(pkey);
    EVP_MD_CTX_destroy(mdctx);
    
    if (result <= 0) {
        free(signature);
        return NULL;
    }
    
    NSData* signedData = [NSData dataWithBytes:signature length:slen];
    free(signature);
    
    return signedData;
}

// Audit-net V7/V16: identity storage. iOS files move
// from Documents to Application Support (not user-visible,
// backup-excluded + file-protected as before), migrating
// existing installs in place. tvOS moves from
// NSUserDefaults to the Keychain (this-device-only,
// after-first-unlock), migrating and deleting the
// defaults copy; defaults remain only as a fallback if
// the Keychain is unavailable. The plaintext client.key
// is never persisted any more: the key is derived from
// the P12 in memory (readKeyFromFile) and any legacy
// stored copy is deleted once the P12 proves itself.
+ (NSString*) gpIdentityDirectory {
#if TARGET_OS_TV
    return nil;
#else
    NSArray *paths = NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES);
    if (paths.count == 0) return nil;
    NSString *dir = [[paths objectAtIndex:0]
        stringByAppendingPathComponent:@"GameParksIdentity"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    // Migrate legacy Documents copies.
    NSArray *docPaths = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES);
    if (docPaths.count > 0) {
        NSString *docs = [docPaths objectAtIndex:0];
        for (NSString *item in @[@"client.crt", @"client.p12"]) {
            NSString *legacy = [docs stringByAppendingPathComponent:item];
            NSString *dest = [dir stringByAppendingPathComponent:item];
            if ([[NSFileManager defaultManager] fileExistsAtPath:legacy]
                && ![[NSFileManager defaultManager] fileExistsAtPath:dest]) {
                if ([[NSFileManager defaultManager] copyItemAtPath:legacy
                                                             toPath:dest
                                                              error:nil]) {
                    [[NSFileManager defaultManager] removeItemAtPath:legacy error:nil];
                }
            }
        }
        // Legacy plaintext key: deleted once the P12-derived
        // key validates (keyPairExists/generate); until then
        // it stays protected in place as the fallback.
    }
    return dir;
#endif
}
+ (NSData*) gpKeychainRead:(NSString*)item {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.gameparks.identity",
        (__bridge id)kSecAttrAccount: item,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status != errSecSuccess || result == NULL) {
        return nil;
    }
    return (__bridge_transfer NSData*)result;
}
+ (BOOL) gpKeychainWrite:(NSString*)item data:(NSData*)data {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.gameparks.identity",
        (__bridge id)kSecAttrAccount: item,
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
    NSMutableDictionary *attrs = [query mutableCopy];
    attrs[(__bridge id)kSecValueData] = data;
    attrs[(__bridge id)kSecAttrAccessible] =
        (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    return SecItemAdd((__bridge CFDictionaryRef)attrs, NULL) == errSecSuccess;
}
+ (void) gpDeleteStoredCryptoObject:(NSString*)item {
#if TARGET_OS_TV
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.gameparks.identity",
        (__bridge id)kSecAttrAccount: item,
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:item];
#else
    NSString *dir = [CryptoManager gpIdentityDirectory];
    if (dir != nil) {
        [[NSFileManager defaultManager]
            removeItemAtPath:[dir stringByAppendingPathComponent:item] error:nil];
    }
    NSArray *docPaths = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES);
    if (docPaths.count > 0) {
        [[NSFileManager defaultManager] removeItemAtPath:
            [[docPaths objectAtIndex:0] stringByAppendingPathComponent:item]
                                                   error:nil];
    }
#endif
}
// Derive the private-key PEM from the stored P12 in
// memory only. Nil when the P12 is missing/corrupt.
+ (NSData*) gpDerivedKeyFromP12 {
    NSData *p12Data = [CryptoManager readP12FromFile];
    if (p12Data.length == 0) return nil;
    const unsigned char *bytes = [p12Data bytes];
    PKCS12 *p12 = d2i_PKCS12(NULL, &bytes, (long)[p12Data length]);
    if (p12 == NULL) return nil;
    EVP_PKEY *pkey = NULL;
    X509 *cert = NULL;
    STACK_OF(X509) *ca = NULL;
    NSData *result = nil;
    if (PKCS12_parse(p12, "limelight", &pkey, &cert, &ca) == 1
        && pkey != NULL) {
        BIO *bio = BIO_new(BIO_s_mem());
        if (bio != NULL
            && PEM_write_bio_PrivateKey_traditional(bio, pkey, NULL, NULL, 0, NULL, NULL) > 0) {
            BUF_MEM *mem = NULL;
            BIO_get_mem_ptr(bio, &mem);
            if (mem != NULL && mem->data != NULL && mem->length > 0) {
                result = [NSData dataWithBytes:mem->data length:mem->length];
            }
        }
        BIO_free(bio);
    }
    EVP_PKEY_free(pkey);
    X509_free(cert);
    sk_X509_pop_free(ca, X509_free);
    PKCS12_free(p12);
    return result;
}

+ (NSData*) readCryptoObject:(NSString*)item {
#if TARGET_OS_TV
    NSData *keychain = [CryptoManager gpKeychainRead:item];
    if (keychain.length > 0) {
        return keychain;
    }
    NSData *legacy = [[NSUserDefaults standardUserDefaults] dataForKey:item];
    if (legacy.length > 0
        && [CryptoManager gpKeychainWrite:item data:legacy]) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:item];
    }
    return legacy;
#else
    NSString *dir = [CryptoManager gpIdentityDirectory];
    if (dir == nil) return nil;
    return [NSData dataWithContentsOfFile:
        [dir stringByAppendingPathComponent:item]];
#endif
}

// Review-23 B4: the identity files (client.key and the
// client.p12 that contains it) sat in Documents with
// default protection and were included in device backups
// — the pairing private key left the phone in every
// iCloud/Finder backup. Protect them
// (complete-until-first-unlock, so background discovery
// after first unlock still reads them), 0600, and
// exclude them from backup. Applied on every write
// (atomic write replaces the file, dropping attributes)
// and to pre-existing files when the identity validates,
// so existing installs are migrated without regenerating
// (pairing preserved).
+ (BOOL) gpProtectIdentityFile:(NSString*)file {
#if TARGET_OS_TV
    return YES; // defaults store: nothing to protect
#else
    NSURL *url = [NSURL fileURLWithPath:file];
    NSError *error = nil;
    BOOL excluded = [url setResourceValue:@YES
                                   forKey:NSURLIsExcludedFromBackupKey
                                    error:&error];
    if (!excluded) {
        Log(LOG_W, @"CryptoManager: backup exclusion failed for %@: %@",
            file.lastPathComponent, error);
    }
    error = nil;
    BOOL protected = [[NSFileManager defaultManager]
            setAttributes:@{
                NSFileProtectionKey:
                    NSFileProtectionCompleteUntilFirstUserAuthentication,
                NSFilePosixPermissions: @(0600),
            }
            ofItemAtPath:file error:&error];
    if (!protected) {
        Log(LOG_W, @"CryptoManager: file protection failed for %@: %@",
            file.lastPathComponent, error);
    }
    // Report failure: callers must not latch "validated"
    // over an unprotected identity — the next call retries
    // protection instead of never applying it this process.
    return excluded && protected;
#endif
}

// Protect every existing identity file; YES only if all
// present files are protected+excluded. Missing files are
// not a protection failure (generation creates them).
+ (BOOL) gpProtectExistingIdentityFiles {
#if TARGET_OS_TV
    return YES;
#else
    NSString *documentsDirectory = [CryptoManager gpIdentityDirectory];
    if (documentsDirectory == nil) return NO;
    BOOL ok = YES;
    for (NSString *item in @[@"client.crt", @"client.p12"]) {
        NSString *file = [documentsDirectory
            stringByAppendingPathComponent:item];
        if ([[NSFileManager defaultManager] fileExistsAtPath:file]) {
            ok = [CryptoManager gpProtectIdentityFile:file] && ok;
        }
    }
    return ok;
#endif
}

+ (BOOL) writeCryptoObject:(NSString*)item data:(NSData*)data {
    if (data.length == 0) {
        return NO; // Review-9 B-L5: never persist an empty identity part
    }
    @synchronized ([CryptoManager class]) {
    if ([item isEqualToString:@"client.key"]) {
        // Audit-net V7: plaintext key is memory-only now.
        GPUpdateCryptoCache(item, data);
        [CryptoManager gpDeleteStoredCryptoObject:item];
        return YES;
    }
#if TARGET_OS_TV
    if ([CryptoManager gpKeychainWrite:item data:data]) {
        GPUpdateCryptoCache(item, data);
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:item];
        return [[CryptoManager gpKeychainRead:item] isEqualToData:data];
    }
    // Keychain unavailable: defaults fallback (documented).
    [[NSUserDefaults standardUserDefaults] setObject:data forKey:item];
    // The defaults store now holds this part in memory even
    // if the synchronize/read-back below reports failure;
    // the cache must not keep serving the old generation.
    GPUpdateCryptoCache(item, data);
    // Review-10 B-L1: report failure instead of ignoring it.
    return [[NSUserDefaults standardUserDefaults] synchronize]
        && [[[NSUserDefaults standardUserDefaults] dataForKey:item] isEqualToData:data];
#else
    NSString *documentsDirectory = [CryptoManager gpIdentityDirectory];
    if (documentsDirectory == nil) return NO;
    NSString *file = [documentsDirectory stringByAppendingPathComponent:item];
    // Pre-protect the file being replaced: if the write
    // fails, the old identity part must not sit unprotected
    // / in backups in the meantime. Its result does not
    // gate the write — replacing the file with a protected
    // one is still the better outcome, and a failed write
    // already reports failure below (protection of the old
    // file is retried by the next generate call).
    if ([[NSFileManager defaultManager] fileExistsAtPath:file]) {
        [CryptoManager gpProtectIdentityFile:file];
    }
    // Review-9 B-L5: atomic — a kill mid-write used to leave a
    // truncated identity file that wedged pairing/TLS forever.
    // Review-10 B-L1: the write result was ignored, so a failed
    // part left a mismatched identity set on disk.
    // Review-23 B4: written file-protected, then excluded
    // from backup (the atomic replace drops both).
    BOOL wrote = [data writeToURL:[NSURL fileURLWithPath:file]
                          options:NSDataWritingAtomic
                                  | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication
                            error:nil];
    // A write whose protection/backup-exclusion then
    // failed is not a successful identity write: the
    // private key would sit in backups (or world-readable
    // by POSIX mode) while the caller latched the set as
    // persisted. Report the failure so generation retries
    // the whole set once; if protection keeps failing the
    // identity stays usable from the in-memory/disk set
    // and gpProtectExistingIdentityFiles retries on every
    // later generate call (the latch stays unset).
    // A landed write syncs the cache even when protection
    // then fails (the store holds the new part; serving
    // the cached old one would tear the set). A failed
    // atomic write leaves the old file — and cache — as
    // the current generation.
    if (wrote) {
        GPUpdateCryptoCache(item, data);
    }
    return wrote && [CryptoManager gpProtectIdentityFile:file];
#endif
    }
}

+ (NSData*) readCertFromFile {
    @synchronized ([CryptoManager class]) {
        if (cert == nil) {
            cert = [CryptoManager readCryptoObject:@"client.crt"];
        }
        return cert;
    }
}

+ (NSData*) readP12FromFile {
    @synchronized ([CryptoManager class]) {
        if (p12 == nil) {
            p12 = [CryptoManager readCryptoObject:@"client.p12"];
        }
        return p12;
    }
}

+ (NSData*) readKeyFromFile {
    @synchronized ([CryptoManager class]) {
        if (key == nil) {
            // Audit-net V7: derive from the P12; only a
            // legacy install whose P12 cannot be read
            // falls back to a stored plaintext key.
            key = [CryptoManager gpDerivedKeyFromP12];
            if (key.length > 0) {
                [CryptoManager gpDeleteStoredCryptoObject:@"client.key"];
            } else {
                key = [CryptoManager readCryptoObject:@"client.key"];
            }
        }
        return key;
    }
}

+ (bool) keyPairExists {
    NSData* p12Data = [CryptoManager readCryptoObject:@"client.p12"];
    NSData* certData = [CryptoManager readCryptoObject:@"client.crt"];
    // Audit-net V7: the key comes from the P12 (legacy
    // stored key only as fallback during migration).
    NSData* keyData = [CryptoManager gpDerivedKeyFromP12];
    if (keyData.length == 0) {
        keyData = [CryptoManager readCryptoObject:@"client.key"];
    }
    if (keyData.length == 0 || p12Data.length == 0 || certData.length == 0) {
        return false;
    }

    // Review-9 B-L5: existence is not enough — a corrupt or
    // truncated part (or a mismatched set from a partial
    // write) wedged pairing and the TLS client-cert challenge
    // permanently, because generation was skipped. Validate
    // that the cert and key parse and belong together, and
    // that the p12 opens with its password; anything else
    // regenerates the whole set.
    BOOL valid = NO;
    BIO* certBio = GPMemBIO(certData);
    X509* x509 = certBio != NULL ? PEM_read_bio_X509(certBio, NULL, NULL, NULL) : NULL;
    BIO_free(certBio);
    BIO* keyBio = GPMemBIO(keyData);
    EVP_PKEY* pkey = keyBio != NULL ? PEM_read_bio_PrivateKey(keyBio, NULL, NULL, NULL) : NULL;
    BIO_free(keyBio);
    // The validity window must NOT gate regeneration. The
    // identity cert is minted for 20 years (mkcert NUM_YEARS),
    // so "expired / not yet valid" in practice means the
    // PHONE'S CLOCK is wrong — and regenerating on that alone
    // silently replaced the identity every paired PC had
    // pinned, invalidating all pairings, for a fault that
    // fixing the clock would have cured. A cert/key/p12 set
    // that parses and matches is kept whatever the window
    // says; only mismatch/corruption (below) regenerates.
    // Warn, so a genuinely out-of-window cert is diagnosable
    // as a clock problem instead of a pairing mystery.
    if (x509 != NULL
        && (X509_cmp_current_time(X509_get0_notBefore(x509)) > 0
            || X509_cmp_current_time(X509_get0_notAfter(x509)) < 0)) {
        Log(LOG_W, @"CryptoManager: identity certificate is outside "
            @"its validity window at the current device time; "
            @"keeping the existing identity (check the device "
            @"clock) instead of regenerating and invalidating "
            @"pairings");
    }
    if (x509 != NULL && pkey != NULL
        && X509_check_private_key(x509, pkey) == 1) {
        const unsigned char* p12Bytes = [p12Data bytes];
        PKCS12* p12 = d2i_PKCS12(NULL, &p12Bytes, (long)[p12Data length]);
        if (p12 != NULL) {
            EVP_PKEY* p12Key = NULL;
            X509* p12Cert = NULL;
            STACK_OF(X509)* ca = NULL;
            // Review-10 B-L1: the p12 must hold THIS cert and
            // its key — a p12 from a different generation opens
            // fine but TLS then presents a cert pairing never
            // pinned, and the set was never regenerated.
            if (PKCS12_parse(p12, "limelight", &p12Key, &p12Cert, &ca) == 1
                && p12Key != NULL && p12Cert != NULL
                && X509_cmp(p12Cert, x509) == 0
                && X509_check_private_key(p12Cert, p12Key) == 1
                && X509_check_private_key(x509, p12Key) == 1) {
                valid = YES;
            }
            EVP_PKEY_free(p12Key);
            X509_free(p12Cert);
            sk_X509_pop_free(ca, X509_free);
            PKCS12_free(p12);
        }
    }
    X509_free(x509);
    EVP_PKEY_free(pkey);
    if (valid) {
        // P12 proved itself: no plaintext key copy remains.
        [CryptoManager gpDeleteStoredCryptoObject:@"client.key"];
    }
    return valid;
}

+ (NSData *)getSignatureFromCert:(NSData *)cert {
    BIO* bio = GPMemBIO(cert);
    X509* x509 = bio != NULL ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
    BIO_free(bio);
    
    if (!x509) {
        Log(LOG_E, @"Unable to parse certificate in memory!");
        return NULL;
    }
    
#if (OPENSSL_VERSION_NUMBER < 0x10002000L)
    ASN1_BIT_STRING *asnSignature = x509->signature;
#elif (OPENSSL_VERSION_NUMBER < 0x10100000L)
    ASN1_BIT_STRING *asnSignature;
    X509_get0_signature(&asnSignature, NULL, x509);
#else
    const ASN1_BIT_STRING *asnSignature;
    X509_get0_signature(&asnSignature, NULL, x509);
#endif
    
    if (asnSignature == NULL || asnSignature->data == NULL
        || asnSignature->length <= 0) {
        X509_free(x509);
        return nil; // Review-13 B-L7
    }
    NSData* sig = [NSData dataWithBytes:asnSignature->data length:asnSignature->length];
    
    X509_free(x509);
    
    return sig;
}

+ (NSData*)getKeyFromCertKeyPair:(CertKeyPair*)certKeyPair {
    if (certKeyPair == NULL || certKeyPair->pkey == NULL) {
        return nil; // Review-12 B-L15
    }
    BIO* bio = BIO_new(BIO_s_mem());
    // Review-13 B-L7: NULL BIO / failed write / empty mem
    // must yield nil, not a crash or empty identity part.
    if (bio == NULL || (PEM_write_bio_PrivateKey_traditional(bio, certKeyPair->pkey, NULL, NULL, 0, NULL, NULL)) <= 0) {
        BIO_free(bio);
        return nil;
    }
    BUF_MEM* mem = NULL;
    BIO_get_mem_ptr(bio, &mem);
    if (mem == NULL || mem->data == NULL || mem->length == 0) {
        BIO_free(bio);
        return nil;
    }
    NSData* data = [NSData dataWithBytes:mem->data length:mem->length];
    BIO_free(bio);
    return data;
}

+ (NSData*)getP12FromCertKeyPair:(CertKeyPair*)certKeyPair {
    if (certKeyPair == NULL || certKeyPair->p12 == NULL) {
        return nil; // Review-12 B-L15
    }
    BIO* bio = BIO_new(BIO_s_mem());
    // Review-13 B-L7: NULL BIO / failed write / empty mem
    // must yield nil, not a crash or empty identity part.
    if (bio == NULL || (i2d_PKCS12_bio(bio, certKeyPair->p12)) <= 0) {
        BIO_free(bio);
        return nil;
    }
    BUF_MEM* mem = NULL;
    BIO_get_mem_ptr(bio, &mem);
    if (mem == NULL || mem->data == NULL || mem->length == 0) {
        BIO_free(bio);
        return nil;
    }
    NSData* data = [NSData dataWithBytes:mem->data length:mem->length];
    BIO_free(bio);
    return data;
}

+ (NSData*)getCertFromCertKeyPair:(CertKeyPair*)certKeyPair {
    if (certKeyPair == NULL || certKeyPair->x509 == NULL) {
        return nil; // Review-12 B-L15
    }
    BIO* bio = BIO_new(BIO_s_mem());
    // Review-13 B-L7: NULL BIO / failed write / empty mem
    // must yield nil, not a crash or empty identity part.
    if (bio == NULL || (PEM_write_bio_X509(bio, certKeyPair->x509)) <= 0) {
        BIO_free(bio);
        return nil;
    }
    BUF_MEM* mem = NULL;
    BIO_get_mem_ptr(bio, &mem);
    if (mem == NULL || mem->data == NULL || mem->length == 0) {
        BIO_free(bio);
        return nil;
    }
    NSData* data = [NSData dataWithBytes:mem->data length:mem->length];
    BIO_free(bio);
    return data;
}

+ (void) generateKeyPairUsingSSL {
    // Review-13 B-L8: retryable, not dispatch_once. A failed
    // generation (disk full, transient write error) consumed
    // the once-token and the identity stayed broken for the
    // life of the process; every later call now re-checks
    // until a valid set exists, then latches.
    static BOOL gpIdentityValidated = NO;
    @synchronized ([CryptoManager class]) {
        if (gpIdentityValidated) {
            return;
        }
        // Pre-protect pre-existing identity files BEFORE
        // validation/generation: even a corrupt set being
        // replaced must not sit unprotected/in backups, and
        // a valid set is migrated without regenerating.
        BOOL protectedExisting =
            [CryptoManager gpProtectExistingIdentityFiles];
        if ([CryptoManager keyPairExists]) {
            // Refresh the caches from the validated set — a
            // corrupt part read earlier may still be cached.
            cert = [CryptoManager readCryptoObject:@"client.crt"];
            p12 = [CryptoManager readCryptoObject:@"client.p12"];
            key = [CryptoManager gpDerivedKeyFromP12]; // audit-net V7
            // Latch only once protection actually applied;
            // on failure the next call retries protection
            // (identity stays usable, pairing preserved).
            gpIdentityValidated = protectedExisting;
            return;
        }
        // Review-10 B-L1: check every write and verify the
        // persisted set reads back as one matching identity;
        // a failed/mismatched write regenerates the whole
        // set once instead of leaving mixed parts on disk.
        for (int attempt = 0; attempt < 2; attempt++) {
            Log(LOG_I, @"Generating Certificate... ");
            CertKeyPair certKeyPair = generateCertKeyPair();

            NSData* certData = [CryptoManager getCertFromCertKeyPair:&certKeyPair];
            NSData* p12Data = [CryptoManager getP12FromCertKeyPair:&certKeyPair];
            NSData* keyData = [CryptoManager getKeyFromCertKeyPair:&certKeyPair];

            freeCertKeyPair(certKeyPair);

            if (certData.length == 0 || p12Data.length == 0 || keyData.length == 0) {
                Log(LOG_E, @"Certificate generation produced no identity");
                continue;
            }
            BOOL wrote = [CryptoManager writeCryptoObject:@"client.crt" data:certData];
            wrote = [CryptoManager writeCryptoObject:@"client.p12" data:p12Data] && wrote;
            wrote = [CryptoManager writeCryptoObject:@"client.key" data:keyData] && wrote;
            // Review-9 B-L5: drop any cached corrupt parts so
            // readers see the regenerated identity immediately
            // (in memory it is one consistent set even if the
            // disk write failed and the retry also fails).
            cert = certData;
            p12 = p12Data;
            key = keyData;
            if (wrote && [CryptoManager keyPairExists]) {
                Log(LOG_I, @"Certificate created");
                // Same latch rule: unprotected files retry
                // protection next call, without regenerating
                // (the existing-set branch above handles it).
                gpIdentityValidated =
                    [CryptoManager gpProtectExistingIdentityFiles];
                return;
            }
            Log(LOG_E, @"Certificate identity did not persist as a matching set; regenerating");
        }
        // Not validated: the next caller retries (B-L8).
    }
}

@end
