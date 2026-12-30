#ifndef FRAMEWORK_TEST_PROFILE_INTERNAL_H
#define FRAMEWORK_TEST_PROFILE_INTERNAL_H
#include "profile.h"
#include <openssl/provider.h>
#include <openssl/ssl.h>
struct profile_stream {
    OSSL_LIB_CTX *library;
    OSSL_PROVIDER *provider;
    SSL_CTX *context;
    SSL *ssl;
    X509 *root;
    enum profile_error failure;
    int verified_path;
};
struct profile_stream *profile_create(const unsigned char *, size_t, enum profile_identity,
                                      const char *, enum profile_error *);
int profile_peer_verified(struct profile_stream *);
#endif
