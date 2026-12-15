
#include "mkcert.h"

#include <stdio.h>
#include <stdlib.h>

#include <openssl/evp.h>
#include <openssl/pem.h>
#include <OpenSSL/provider.h>
#include <OpenSSL/rsa.h>
#include <openssl/x509.h>
#include <OpenSSL/rand.h>

static const int NUM_BITS = 2048;
static const int SERIAL = 0;
static const int NUM_YEARS = 20;

void mkcert(X509 **x509p, EVP_PKEY **pkeyp, int bits, int serial, int years) {
    // Review-12 B-L15: every allocation/result checked before
    // use — a NULL cert/ctx/key fed straight into the X509_*
    // setters and signer crashed instead of failing cleanly.
    *x509p = NULL;
    *pkeyp = NULL;

    X509* cert = X509_new();
    if (cert == NULL) {
        return;
    }

    EVP_PKEY_CTX* ctx = EVP_PKEY_CTX_new_id(EVP_PKEY_RSA, NULL);
    if (ctx == NULL) {
        X509_free(cert);
        return;
    }

    EVP_PKEY* pk = NULL;
    if (EVP_PKEY_keygen_init(ctx) <= 0
        || EVP_PKEY_CTX_set_rsa_keygen_bits(ctx, bits) <= 0
        || EVP_PKEY_keygen(ctx, &pk) <= 0
        || pk == NULL) {
        EVP_PKEY_CTX_free(ctx);
        EVP_PKEY_free(pk);
        X509_free(cert);
        return;
    }
    EVP_PKEY_CTX_free(ctx);

    X509_set_version(cert, 2);
    ASN1_INTEGER_set(X509_get_serialNumber(cert), serial);
#if OPENSSL_VERSION_NUMBER < 0x10100000L
    X509_gmtime_adj(X509_get_notBefore(cert), 0);
    X509_gmtime_adj(X509_get_notAfter(cert), 60 * 60 * 24 * 365 * years);
#else
    ASN1_TIME* before = ASN1_STRING_dup(X509_get0_notBefore(cert));
    ASN1_TIME* after = ASN1_STRING_dup(X509_get0_notAfter(cert));
    if (before == NULL || after == NULL) {
        ASN1_STRING_free(before);
        ASN1_STRING_free(after);
        EVP_PKEY_free(pk);
        X509_free(cert);
        return;
    }

    X509_gmtime_adj(before, 0);
    X509_gmtime_adj(after, 60 * 60 * 24 * 365 * years);

    X509_set1_notBefore(cert, before);
    X509_set1_notAfter(cert, after);

    ASN1_STRING_free(before);
    ASN1_STRING_free(after);
#endif

    X509_NAME* name = X509_get_subject_name(cert);
    if (name == NULL
        || X509_set_pubkey(cert, pk) == 0
        || X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC,
                                      (const unsigned char*)"NVIDIA GameStream Client",
                                      -1, -1, 0) == 0
        || X509_set_issuer_name(cert, name) == 0
        || X509_sign(cert, pk, EVP_sha256()) == 0) {
        EVP_PKEY_free(pk);
        X509_free(cert);
        return;
    }

    *x509p = cert;
    *pkeyp = pk;
}

struct CertKeyPair generateCertKeyPair(void) {
    X509 *x509 = NULL;
    EVP_PKEY *pkey = NULL;
    PKCS12 *p12 = NULL;
    
    mkcert(&x509, &pkey, NUM_BITS, SERIAL, NUM_YEARS);
    if (x509 == NULL || pkey == NULL) {
        // Review-12 B-L15: no identity — callers treat empty
        // parts as generation failure and retry.
        X509_free(x509);
        EVP_PKEY_free(pkey);
        return (CertKeyPair){NULL, NULL, NULL};
    }

    char* pass = "limelight";
    p12 = PKCS12_create(pass,
                        "GameStream",
                        pkey,
                        x509,
                        NULL,
                        NID_pbe_WithSHA1And3_Key_TripleDES_CBC,
                        -1, // disable certificate encryption
                        2048,
                        -1, // disable the automatic MAC
                        0);
    // MAC it ourselves with SHA1 since iOS refuses to load anything else.
    PKCS12_set_mac(p12, pass, -1, NULL, 0, 1, EVP_sha1());
    
    if (p12 == NULL) {
        printf("Error generating a valid PKCS12 certificate.\n");
    }
    
    return (CertKeyPair){x509, pkey, p12};
}

void freeCertKeyPair(struct CertKeyPair certKeyPair) {
    X509_free(certKeyPair.x509);
    EVP_PKEY_free(certKeyPair.pkey);
    PKCS12_free(certKeyPair.p12);
}
