/* Compile the production static helpers into this standalone vector harness.
   Only the executable accepts chosen inputs; it is never installed. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <openssl/provider.h>
#include "../lib/crypto/encryption_stubs.c"

static void read_bytes(unsigned char *target, size_t size)
{
    assert(fread(target, 1, size, stdin) == size);
}

/* Observe the actual provider allocator after OPENSSL_clear_free cleanses
   each tracked buffer. Other OpenSSL allocations use the normal allocator. */
static struct { void *ptr; size_t len; } tracked[3];

static void *allocate(size_t size, const char *file, int line)
{
    (void)file; (void)line;
    return malloc(size);
}

static void *resize(void *ptr, size_t size, const char *file, int line)
{
    (void)file; (void)line;
    return realloc(ptr, size);
}

static void release(void *ptr, const char *file, int line)
{
    (void)file; (void)line;
    for (size_t i = 0; ptr != NULL && i < 3; i++) {
        if (tracked[i].ptr != ptr)
            continue;
        const unsigned char *bytes = ptr;
        for (size_t j = 0; j < tracked[i].len; j++)
            assert(bytes[j] == 0);
        tracked[i].ptr = NULL;
    }
    free(ptr);
}

static void check_operation(fw_context *owner)
{
    unsigned char master[KEY_BYTES], expected[22];
    read_bytes(master, sizeof(master));
    fw_secret *handle = fw_secret_new(owner);
    assert(handle != NULL);
    fw_secret_initialize(handle, master);
    fw_guard guard = {0};
    assert(fw_guard_read_token(&guard, owner, handle));
    fw_secret_destroy(handle);
    assert(!fw_secret_owned(handle, owner));
    fw_secret_free_wrapper(handle);

    envelope_operation *op = OPENSSL_zalloc(sizeof(*op));
    assert(op != NULL);
    guard.extension = op;
    guard.clear_extension = clear_envelope;
    op->header_len = 61; op->plain_len = sizeof(expected); op->wire_len = 99;
    op->info_len = 50; op->aad_len = 338;
    op->plain = OPENSSL_malloc(op->plain_len);
    op->wire = OPENSSL_malloc(op->wire_len);
    assert(op->wire != NULL && op->plain != NULL);
    read_bytes(op->info, op->info_len);
    read_bytes(op->aad, op->aad_len);
    read_bytes(op->wire, op->wire_len);
    read_bytes(expected, sizeof(expected));
    assert(process_envelope(&guard, op, false) == ENV_OK);
    assert(memcmp(op->plain, expected, sizeof(expected)) == 0);
    assert(process_envelope(&guard, op, true) == ENV_OK);
    memset(op->plain, 0, op->plain_len);
    assert(process_envelope(&guard, op, false) == ENV_OK);
    assert(memcmp(op->plain, expected, sizeof(expected)) == 0);
    op->wire[op->wire_len - 1] ^= 1;
    assert(process_envelope(&guard, op, false) == ENV_AUTH);

    /* Ensure each check detects a missing cleanse even if OpenSSL already
       erased rejected plaintext internally. The OCaml wrapper returns an
       error on ENV_AUTH and calls the same guard cleanup before delivery. */
    memset(op->plain, 0xa5, op->plain_len);
    tracked[0].ptr = op->plain; tracked[0].len = op->plain_len;
    tracked[1].ptr = op->wire; tracked[1].len = op->wire_len;
    tracked[2].ptr = op; tracked[2].len = sizeof(*op);
    fw_guard_clear(&guard);
    for (size_t i = 0; i < 3; i++) assert(tracked[i].ptr == NULL);
    for (size_t i = 0; i < sizeof(guard); i++) assert(((unsigned char *)&guard)[i] == 0);
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    assert(CRYPTO_set_mem_functions(allocate, resize, release) == 1);
    fw_context *owner = fw_context_new();
    assert(owner != NULL && fw_context_initialize(owner));
    OSSL_LIB_CTX *ctx = fw_context_libctx(owner);
    if (strcmp(argv[1], "hkdf") == 0) {
        unsigned char ikm[22], salt[13], info[10], expected[42], output[42];
        read_bytes(ikm, sizeof(ikm));
        read_bytes(salt, sizeof(salt));
        read_bytes(info, sizeof(info));
        read_bytes(expected, sizeof(expected));
        assert(derive(ctx, ikm, sizeof(ikm), salt, sizeof(salt), info, sizeof(info), output, sizeof(output)));
        assert(memcmp(output, expected, sizeof(output)) == 0);
    } else if (strcmp(argv[1], "envelope") == 0) {
        check_operation(owner);
    } else {
        bool valid = strcmp(argv[1], "valid") == 0;
        unsigned char key[32], nonce[12], aad[16], ct[16], tag[16], plain[16], output[32], computed_tag[16];
        read_bytes(key, sizeof(key)); read_bytes(nonce, sizeof(nonce)); read_bytes(aad, sizeof(aad));
        read_bytes(ct, sizeof(ct)); read_bytes(tag, sizeof(tag));
        int result = gcm(ctx, false, key, nonce, aad, sizeof(aad), ct, sizeof(ct), output, tag);
        if (valid) {
            read_bytes(plain, sizeof(plain));
            assert(result == ENV_OK && memcmp(output, plain, sizeof(plain)) == 0);
            assert(gcm(ctx, true, key, nonce, aad, sizeof(aad), plain, sizeof(plain), output, computed_tag) == ENV_OK);
            assert(memcmp(output, ct, sizeof(ct)) == 0 && memcmp(computed_tag, tag, sizeof(tag)) == 0);
        } else {
            assert(strcmp(argv[1], "invalid") == 0 && result == ENV_AUTH);
            OSSL_LIB_CTX *empty = OSSL_LIB_CTX_new();
            assert(empty != NULL);
            OSSL_PROVIDER *null_provider = OSSL_PROVIDER_load(empty, "null");
            assert(null_provider != NULL);
            assert(gcm(empty, false, key, nonce, aad, sizeof(aad), ct, sizeof(ct), output, tag) == ENV_CRYPTO);
            assert(!derive(empty, key, sizeof(key), nonce, sizeof(nonce), aad, sizeof(aad), output, sizeof(output)));
            OPENSSL_thread_stop_ex(empty);
            OSSL_PROVIDER_unload(null_provider);
            OSSL_LIB_CTX_free(empty);
        }
    }
    assert(fgetc(stdin) == EOF);
    fw_context_stop_thread(owner);
    fw_context_free_wrapper(owner);
    return 0;
}
