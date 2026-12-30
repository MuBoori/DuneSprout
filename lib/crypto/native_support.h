#ifndef FRAMEWORK_CRYPTO_NATIVE_SUPPORT_H
#define FRAMEWORK_CRYPTO_NATIVE_SUPPORT_H

#include <stdbool.h>
#include <stddef.h>
#include <openssl/evp.h>

enum {
    FW_TOKEN_BYTES = 32,
    FW_TOKEN_WIRE_BYTES = 43,
    FW_DIGEST_BYTES = 32,
    FW_PURPOSE_BYTES = 64,
    FW_BASE64_BYTES = 45
};

typedef struct fw_context fw_context;
typedef struct fw_secret fw_secret;

typedef struct {
    fw_context *context;
    fw_context *pending_context;
    fw_secret *pending_secret;
    /* Optional operation-specific state, owned through OCaml exception points. */
    void *extension;
    void (*clear_extension)(void *);
    EVP_MD *digest;
    EVP_MD_CTX *digest_context;
    unsigned char token[FW_TOKEN_BYTES];
    unsigned char expected[FW_DIGEST_BYTES];
    unsigned char hash[FW_DIGEST_BYTES];
    unsigned char purpose[FW_PURPOSE_BYTES];
    unsigned char wire[FW_BASE64_BYTES];
} fw_guard;

/* Control blocks are allocated independently of the moving OCaml heap. */
const char *fw_linked_artifact_path(void);
fw_context *fw_context_new(void);
bool fw_context_initialize(fw_context *context);
bool fw_context_acquire(fw_context *context);
void fw_context_release(fw_context *context);
OSSL_LIB_CTX *fw_context_libctx(fw_context *leased_context);
void fw_context_close(fw_context *context);
void fw_context_free_wrapper(fw_context *context);
void fw_context_stop_thread(fw_context *context);

fw_secret *fw_secret_new(fw_context *owner);
void fw_secret_destroy(fw_secret *secret);
void fw_secret_free_wrapper(fw_secret *secret);
bool fw_secret_owned(fw_secret *secret, fw_context *owner);

bool fw_compare_secrets(fw_guard *guard, fw_context *context, fw_secret *a, fw_secret *b, bool *equal);
void fw_secret_initialize(fw_secret *unpublished, const unsigned char value[32]);

void fw_guard_clear(fw_guard *guard);
bool fw_guard_acquire(fw_guard *guard, fw_context *context);
bool fw_guard_read_token(fw_guard *guard, fw_context *context, fw_secret *secret);

bool fw_random_token(fw_guard *guard);
bool fw_parse_token(fw_guard *guard);
bool fw_digest_token_begin(fw_guard *guard, size_t purpose_length);
bool fw_digest_token_finish(fw_guard *guard);
bool fw_digest_token(fw_guard *guard, size_t purpose_length);
bool fw_matches_token(fw_guard *guard);
bool fw_export_token(fw_guard *guard);

#endif
