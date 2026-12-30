#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "native_support.h"

#include <dlfcn.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/provider.h>
#include <openssl/rand.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#if OPENSSL_VERSION_MAJOR != 3 || OPENSSL_VERSION_MINOR != 5 || OPENSSL_VERSION_PATCH != 10
#error "framework-crypto requires qualified OpenSSL 3.5.10+ds.1"
#endif
_Static_assert(__builtin_strcmp(OPENSSL_FULL_VERSION_STR, "3.5.10+ds.1") == 0,
               "missing OpenSSL backports");
#if !defined(OPENSSL_NO_DEPRECATED) || !defined(OPENSSL_NO_ENGINE)
#error "framework-crypto requires OpenSSL built with no-deprecated no-engine no-legacy"
#endif

struct fw_context {
    pthread_mutex_t lock;
    size_t leases;
    bool open;
    bool wrapper_live;
    OSSL_LIB_CTX *libctx;
    OSSL_PROVIDER *provider;
};

struct fw_secret {
    pthread_mutex_t lock;
    fw_context *owner;
    unsigned char token[FW_TOKEN_BYTES];
};

const char *fw_linked_artifact_path(void)
{
    Dl_info image;
    return dladdr((const void *)OpenSSL_version_num, &image) ? image.dli_fname : NULL;
}

static bool qualified_runtime(void)
{
    Dl_info version_library, random_library, digest_library, context_library;
    if (OPENSSL_version_major() != OPENSSL_VERSION_MAJOR ||
        OPENSSL_version_minor() != OPENSSL_VERSION_MINOR ||
        OPENSSL_version_patch() != OPENSSL_VERSION_PATCH ||
        strcmp(OpenSSL_version(OPENSSL_FULL_VERSION_STRING), "3.5.10+ds.1") != 0 ||
        OpenSSL_version_num() != OPENSSL_VERSION_NUMBER)
        return false;
    if (!dladdr((const void *)OpenSSL_version_num, &version_library) ||
        !dladdr((const void *)RAND_priv_bytes_ex, &random_library) ||
        !dladdr((const void *)EVP_MD_fetch, &digest_library) ||
        !dladdr((const void *)OSSL_LIB_CTX_new, &context_library) ||
        version_library.dli_fbase != random_library.dli_fbase ||
        version_library.dli_fbase != digest_library.dli_fbase ||
        version_library.dli_fbase != context_library.dli_fbase)
        return false;
    void *library = dlopen(version_library.dli_fname, RTLD_LAZY | RTLD_NOLOAD | RTLD_LOCAL);
    if (library == NULL)
        return false;
    static const char *const legacy_symbols[] = {
        "RAND_set_rand_method", "RAND_get_rand_method", "RAND_set_rand_engine",
        "RAND_OpenSSL", "ENGINE_by_id",
    };
    bool restricted = true;
    for (size_t i = 0; i < sizeof(legacy_symbols) / sizeof(legacy_symbols[0]); i++) {
        if (dlsym(library, legacy_symbols[i]) != NULL || dlsym(RTLD_DEFAULT, legacy_symbols[i]) != NULL) {
            restricted = false;
            break;
        }
    }
    dlclose(library);
    return restricted;
}

fw_context *fw_context_new(void)
{
    fw_context *context = calloc(1, sizeof(*context));
    if (context == NULL)
        return NULL;
    if (pthread_mutex_init(&context->lock, NULL) != 0) {
        free(context);
        return NULL;
    }
    context->wrapper_live = true;
    return context;
}

bool fw_context_initialize(fw_context *context)
{
    if (!qualified_runtime())
        return false;
    context->libctx = OSSL_LIB_CTX_new();
    if (context->libctx == NULL)
        return false;
    context->provider = OSSL_PROVIDER_load(context->libctx, "default");
    if (context->provider == NULL ||
        RAND_set_seed_source_type(context->libctx, "SEED-SRC", "provider=default") != 1 ||
        RAND_set_DRBG_type(context->libctx, "CTR-DRBG", "provider=default", "AES-256-CTR", NULL) != 1)
        return false;
    context->open = true;
    return true;
}

void fw_context_stop_thread(fw_context *context)
{
    if (context->libctx != NULL)
        OPENSSL_thread_stop_ex(context->libctx);
    ERR_clear_error();
}

/* While locked, detach the provider only after the last job or handle lease.
   The wrapper itself keeps the control block address stable until finalization. */
static void context_unlock_and_reclaim(fw_context *context)
{
    OSSL_LIB_CTX *libctx = NULL;
    OSSL_PROVIDER *provider = NULL;
    bool free_control = false;

    if (!context->open && context->leases == 0) {
        libctx = context->libctx;
        provider = context->provider;
        context->libctx = NULL;
        context->provider = NULL;
        free_control = !context->wrapper_live;
    }
    pthread_mutex_unlock(&context->lock);
    if (provider != NULL)
        OSSL_PROVIDER_unload(provider);
    OSSL_LIB_CTX_free(libctx);
    if (free_control) {
        pthread_mutex_destroy(&context->lock);
        free(context);
    }
}

bool fw_context_acquire(fw_context *context)
{
    pthread_mutex_lock(&context->lock);
    bool acquired = context->open;
    if (acquired)
        context->leases++;
    pthread_mutex_unlock(&context->lock);
    return acquired;
}

void fw_context_release(fw_context *context)
{
    pthread_mutex_lock(&context->lock);
    context->leases--;
    context_unlock_and_reclaim(context);
}

OSSL_LIB_CTX *fw_context_libctx(fw_context *leased_context)
{
    return leased_context->libctx;
}

void fw_context_close(fw_context *context)
{
    pthread_mutex_lock(&context->lock);
    context->open = false;
    context_unlock_and_reclaim(context);
}

void fw_context_free_wrapper(fw_context *context)
{
    pthread_mutex_lock(&context->lock);
    context->open = false;
    context->wrapper_live = false;
    context_unlock_and_reclaim(context);
}

fw_secret *fw_secret_new(fw_context *owner)
{
    fw_secret *secret = calloc(1, sizeof(*secret));
    if (secret == NULL)
        return NULL;
    if (pthread_mutex_init(&secret->lock, NULL) != 0) {
        free(secret);
        return NULL;
    }
    if (!fw_context_acquire(owner)) {
        pthread_mutex_destroy(&secret->lock);
        free(secret);
        return NULL;
    }
    secret->owner = owner;
    return secret;
}

void fw_secret_destroy(fw_secret *secret)
{
    pthread_mutex_lock(&secret->lock);
    fw_context *owner = secret->owner;
    secret->owner = NULL;
    OPENSSL_cleanse(secret->token, sizeof(secret->token));
    pthread_mutex_unlock(&secret->lock);
    if (owner != NULL)
        fw_context_release(owner);
}

void fw_secret_free_wrapper(fw_secret *secret)
{
    fw_secret_destroy(secret);
    pthread_mutex_destroy(&secret->lock);
    free(secret);
}

bool fw_secret_owned(fw_secret *secret, fw_context *owner)
{
    pthread_mutex_lock(&secret->lock);
    bool owned = secret->owner == owner;
    pthread_mutex_unlock(&secret->lock);
    return owned;
}

bool fw_guard_acquire(fw_guard *guard, fw_context *context)
{
    if (!fw_context_acquire(context))
        return false;
    guard->context = context;
    return true;
}

static bool read_secret(fw_secret *secret, fw_context *owner, unsigned char out[32])
{
    pthread_mutex_lock(&secret->lock);
    bool owned = secret->owner == owner;
    if (owned)
        memcpy(out, secret->token, 32);
    pthread_mutex_unlock(&secret->lock);
    return owned;
}

bool fw_guard_read_token(fw_guard *guard, fw_context *context, fw_secret *secret)
{
    if (!fw_guard_acquire(guard, context))
        return false;
    return read_secret(secret, context, guard->token);
}

bool fw_compare_secrets(fw_guard *guard, fw_context *context, fw_secret *a, fw_secret *b, bool *equal)
{
    if (!fw_guard_read_token(guard, context, a) || !read_secret(b, context, guard->expected))
        return false;
    *equal = CRYPTO_memcmp(guard->token, guard->expected, sizeof(guard->token)) == 0;
    return true;
}

void fw_secret_initialize(fw_secret *unpublished, const unsigned char value[32])
{
    memcpy(unpublished->token, value, 32);
}

void fw_guard_clear(fw_guard *guard)
{
    if (guard->extension != NULL)
        guard->clear_extension(guard->extension);
    EVP_MD_CTX_free(guard->digest_context);
    EVP_MD_free(guard->digest);
    if (guard->pending_secret != NULL)
        fw_secret_free_wrapper(guard->pending_secret);
    if (guard->context != NULL) {
        fw_context_stop_thread(guard->context);
        fw_context_release(guard->context);
    }
    if (guard->pending_context != NULL) {
        fw_context_stop_thread(guard->pending_context);
        fw_context_free_wrapper(guard->pending_context);
    }
    OPENSSL_cleanse(guard, sizeof(*guard));
}

bool fw_random_token(fw_guard *guard)
{
    return RAND_priv_bytes_ex(guard->context->libctx, guard->pending_secret->token,
                              FW_TOKEN_BYTES, 256) == 1;
}

static bool unurl(unsigned char *byte)
{
    if (*byte == '-')
        *byte = '+';
    else if (*byte == '_')
        *byte = '/';
    else if (!((*byte >= 'A' && *byte <= 'Z') || (*byte >= 'a' && *byte <= 'z') ||
               (*byte >= '0' && *byte <= '9')))
        return false;
    return true;
}

bool fw_parse_token(fw_guard *guard)
{
    /* For a 32-byte value the final base64 sextet has two zero low bits. */
    if (guard->wire[42] == 0 || strchr("AEIMQUYcgkosw048", guard->wire[42]) == NULL)
        return false;
    for (size_t i = 0; i < FW_TOKEN_WIRE_BYTES; i++) {
        if (!unurl(&guard->wire[i]))
            return false;
    }
    guard->wire[FW_TOKEN_WIRE_BYTES] = '=';
    /* EVP_DecodeBlock also writes the byte implied by the single padding
       character. This fixed-size stack scratch is wiped on both paths. */
    unsigned char decoded[FW_TOKEN_BYTES + 1];
    bool ok = EVP_DecodeBlock(decoded, guard->wire, FW_TOKEN_WIRE_BYTES + 1) == (int)sizeof(decoded);
    if (ok)
        memcpy(guard->pending_secret->token, decoded, FW_TOKEN_BYTES);
    OPENSSL_cleanse(decoded, sizeof(decoded));
    return ok;
}

bool fw_digest_token_begin(fw_guard *guard, size_t purpose_length)
{
    static const unsigned char prefix[] = "framework/token/v1/";
    unsigned char length = (unsigned char)purpose_length;
    guard->digest = EVP_MD_fetch(guard->context->libctx, "SHA256", "provider=default");
    guard->digest_context = EVP_MD_CTX_new();
    return guard->digest != NULL && guard->digest_context != NULL &&
           EVP_DigestInit_ex2(guard->digest_context, guard->digest, NULL) == 1 &&
           EVP_DigestUpdate(guard->digest_context, prefix, sizeof(prefix) - 1) == 1 &&
           EVP_DigestUpdate(guard->digest_context, &length, sizeof(length)) == 1 &&
           EVP_DigestUpdate(guard->digest_context, guard->purpose, purpose_length) == 1 &&
           EVP_DigestUpdate(guard->digest_context, guard->token, sizeof(guard->token)) == 1;
}

bool fw_digest_token_finish(fw_guard *guard)
{
    unsigned int digest_length = 0;
    return EVP_DigestFinal_ex(guard->digest_context, guard->hash, &digest_length) == 1 &&
           digest_length == sizeof(guard->hash);
}

bool fw_digest_token(fw_guard *guard, size_t purpose_length)
{
    return fw_digest_token_begin(guard, purpose_length) && fw_digest_token_finish(guard);
}

bool fw_matches_token(fw_guard *guard)
{
    return CRYPTO_memcmp(guard->hash, guard->expected, FW_DIGEST_BYTES) == 0;
}

bool fw_export_token(fw_guard *guard)
{
    if (EVP_EncodeBlock(guard->wire, guard->token, FW_TOKEN_BYTES) != FW_TOKEN_WIRE_BYTES + 1)
        return false;
    for (size_t i = 0; i < FW_TOKEN_WIRE_BYTES; i++) {
        if (guard->wire[i] == '+')
            guard->wire[i] = '-';
        else if (guard->wire[i] == '/')
            guard->wire[i] = '_';
    }
    return true;
}
