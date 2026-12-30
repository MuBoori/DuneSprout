#include "native_support.h"

#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/kdf.h>
#include <openssl/params.h>
#include <openssl/rand.h>
#include <string.h>

#define CONTROL(type, block) (*(type **)Data_custom_val(block))

enum {
    KEY_BYTES = 32, NONCE_BYTES = 12, SALT_BYTES = 32, TAG_BYTES = 16,
    ID_LIMIT = 32, PURPOSE_LIMIT = 64, CONTEXT_LIMIT = 4096, PLAINTEXT_LIMIT = 1048576,
    HEADER_LIMIT = 5 + ID_LIMIT + SALT_BYTES + NONCE_BYTES
};
enum envelope_status { ENV_OK = -1, ENV_CLOSED = 0, ENV_INVALID, ENV_CRYPTO, ENV_AUTH };
static const unsigned char info_prefix[] = "framework/encryption/v1";

static bool derive(OSSL_LIB_CTX *ctx, unsigned char *master, size_t master_len,
                   unsigned char *salt, size_t salt_len, unsigned char *info, size_t info_len,
                   unsigned char *out, size_t out_len)
{
    EVP_KDF *kdf = EVP_KDF_fetch(ctx, "HKDF", "provider=default");
    EVP_KDF_CTX *derivation = kdf == NULL ? NULL : EVP_KDF_CTX_new(kdf);
    OSSL_PARAM params[] = {
        OSSL_PARAM_construct_utf8_string(OSSL_KDF_PARAM_DIGEST, "SHA256", 0),
        OSSL_PARAM_construct_utf8_string(OSSL_KDF_PARAM_PROPERTIES, "provider=default", 0),
        OSSL_PARAM_construct_utf8_string(OSSL_KDF_PARAM_MODE, "EXTRACT_AND_EXPAND", 0),
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_KEY, master, master_len),
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_SALT, salt, salt_len),
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_INFO, info, info_len),
        OSSL_PARAM_construct_end()
    };
    bool ok = derivation != NULL && EVP_KDF_derive(derivation, out, out_len, params) == 1;
    EVP_KDF_CTX_free(derivation);
    EVP_KDF_free(kdf);
    return ok;
}

/* Only a failed decryption final is treated as an authentication failure.
   The output buffer remains native and private until this function succeeds. */
static enum envelope_status gcm(OSSL_LIB_CTX *ctx, bool encrypt, const unsigned char key[KEY_BYTES],
                                const unsigned char nonce[NONCE_BYTES], const unsigned char *aad,
                                int aad_len, const unsigned char *input, int length,
                                unsigned char *output, unsigned char tag[TAG_BYTES])
{
    EVP_CIPHER *cipher = EVP_CIPHER_fetch(ctx, "AES-256-GCM", "provider=default");
    EVP_CIPHER_CTX *op = EVP_CIPHER_CTX_new();
    int written = 0;
    unsigned char final[EVP_MAX_BLOCK_LENGTH];
    enum envelope_status status = ENV_CRYPTO;
    OSSL_PARAM tag_params[] = {
        OSSL_PARAM_construct_octet_string(OSSL_CIPHER_PARAM_AEAD_TAG, tag, TAG_BYTES),
        OSSL_PARAM_construct_end()
    };

    if (cipher == NULL || op == NULL || EVP_CIPHER_get_iv_length(cipher) != NONCE_BYTES ||
        EVP_CipherInit_ex2(op, cipher, key, nonce, encrypt, NULL) != 1 ||
        (!encrypt && EVP_CIPHER_CTX_set_params(op, tag_params) != 1) ||
        EVP_CipherUpdate(op, NULL, &written, aad, aad_len) != 1 ||
        EVP_CipherUpdate(op, output, &written, input, length) != 1 || written != length)
        goto done;
    if (EVP_CipherFinal_ex(op, final, &written) != 1) {
        if (!encrypt)
            status = ENV_AUTH;
        goto done;
    }
    if (written == 0 && (!encrypt || EVP_CIPHER_CTX_get_params(op, tag_params) == 1))
        status = ENV_OK;
done:
    OPENSSL_cleanse(final, sizeof(final));
    EVP_CIPHER_CTX_free(op);
    EVP_CIPHER_free(cipher);
    return status;
}

typedef struct {
    unsigned char info[sizeof(info_prefix) - 1 + 1 + ID_LIMIT + 1 + PURPOSE_LIMIT];
    unsigned char aad[HEADER_LIMIT + 1 + PURPOSE_LIMIT + 4 + CONTEXT_LIMIT];
    unsigned char *wire, *plain;
    size_t wire_len, plain_len, header_len, info_len, aad_len;
} envelope_operation;

static void clear_envelope(void *extension)
{
    envelope_operation *op = extension;
    OPENSSL_clear_free(op->plain, op->plain_len == 0 ? 1 : op->plain_len);
    OPENSSL_clear_free(op->wire, op->wire_len);
    OPENSSL_clear_free(op, sizeof(*op));
}

static enum envelope_status process_envelope(fw_guard *guard, envelope_operation *op, bool seal)
{
    OSSL_LIB_CTX *ctx = fw_context_libctx(guard->context);
    unsigned char *ciphertext = op->wire + op->header_len;
    unsigned char *nonce = ciphertext - NONCE_BYTES;
    unsigned char *salt = nonce - SALT_BYTES;
    unsigned char *tag = ciphertext + op->plain_len;
    if (seal && (RAND_priv_bytes_ex(ctx, salt, SALT_BYTES, 256) != 1 ||
                 RAND_priv_bytes_ex(ctx, nonce, NONCE_BYTES, 256) != 1))
        return ENV_CRYPTO;

    memcpy(op->aad, op->wire, op->header_len);
    unsigned char key[KEY_BYTES];
    enum envelope_status status = ENV_CRYPTO;
    if (derive(ctx, guard->token, KEY_BYTES, salt, SALT_BYTES, op->info, op->info_len, key, KEY_BYTES))
        status = gcm(ctx, seal, key, nonce, op->aad, (int)op->aad_len,
                     seal ? op->plain : ciphertext, (int)op->plain_len,
                     seal ? ciphertext : op->plain, tag);
    OPENSSL_cleanse(key, sizeof(key));
    return status;
}

/* meta contains the selected key's ID, canonical purpose and caller context.
   Every length is bounded before native allocation or taking a wire slice. */
static value envelope(value guard_wrapper, value owner, value master, value meta, value input, bool seal)
{
    CAMLparam5(guard_wrapper, owner, master, meta, input);
    CAMLlocal2(out, result);
    size_t id_len = caml_string_length(Field(meta, 0));
    size_t purpose_len = caml_string_length(Field(meta, 1));
    size_t context_len = caml_string_length(Field(meta, 2));
    size_t input_len = caml_string_length(input);
    if (id_len == 0 || id_len > ID_LIMIT || purpose_len == 0 || purpose_len > PURPOSE_LIMIT ||
        context_len > CONTEXT_LIMIT)
        CAMLreturn(caml_alloc_1(1, Val_int(seal ? ENV_INVALID : ENV_AUTH)));

    size_t header_len = 5 + id_len + SALT_BYTES + NONCE_BYTES;
    size_t overhead = header_len + TAG_BYTES;
    if (seal && input_len > PLAINTEXT_LIMIT)
        CAMLreturn(caml_alloc_1(1, Val_int(ENV_INVALID)));
    if (!seal && (input_len < overhead || input_len - overhead > PLAINTEXT_LIMIT ||
                  memcmp(String_val(input), "FWC\001", 4) != 0 || Bytes_val(input)[4] != id_len ||
                  memcmp(String_val(input) + 5, String_val(Field(meta, 0)), id_len) != 0))
        CAMLreturn(caml_alloc_1(1, Val_int(ENV_AUTH)));

    fw_guard *guard = CONTROL(fw_guard, guard_wrapper);
    if (!fw_guard_read_token(guard, CONTROL(fw_context, owner), CONTROL(fw_secret, master)))
        CAMLreturn(caml_alloc_1(1, Val_int(ENV_CLOSED)));

    envelope_operation *op = OPENSSL_zalloc(sizeof(*op));
    if (op == NULL)
        CAMLreturn(caml_alloc_1(1, Val_int(ENV_CRYPTO)));
    guard->extension = op;
    guard->clear_extension = clear_envelope;
    op->plain_len = seal ? input_len : input_len - overhead;
    op->wire_len = op->plain_len + overhead;
    op->header_len = header_len;
    op->wire = OPENSSL_malloc(op->wire_len);
    op->plain = OPENSSL_malloc(op->plain_len == 0 ? 1 : op->plain_len);
    if (op->wire == NULL || op->plain == NULL)
        CAMLreturn(caml_alloc_1(1, Val_int(ENV_CRYPTO)));

    if (seal) {
        memcpy(op->plain, String_val(input), input_len);
        memcpy(op->wire, "FWC\001", 4);
        op->wire[4] = (unsigned char)id_len;
        memcpy(op->wire + 5, String_val(Field(meta, 0)), id_len);
    } else {
        memcpy(op->wire, String_val(input), input_len);
    }
    unsigned char *purpose_field = op->aad + header_len;
    purpose_field[0] = (unsigned char)purpose_len;
    memcpy(purpose_field + 1, String_val(Field(meta, 1)), purpose_len);
    unsigned char *length_field = purpose_field + 1 + purpose_len;
    for (size_t i = 0; i < 4; i++)
        length_field[i] = (unsigned char)(context_len >> (8 * (3 - i)));
    memcpy(length_field + 4, String_val(Field(meta, 2)), context_len);
    op->aad_len = header_len + 1 + purpose_len + 4 + context_len;

    size_t prefix_len = sizeof(info_prefix) - 1;
    memcpy(op->info, info_prefix, prefix_len);
    memcpy(op->info + prefix_len, op->wire + 4, 1 + id_len);
    memcpy(op->info + prefix_len + 1 + id_len, purpose_field, 1 + purpose_len);
    op->info_len = prefix_len + 1 + id_len + 1 + purpose_len;

    caml_release_runtime_system();
    enum envelope_status status = process_envelope(guard, op, seal);
    caml_acquire_runtime_system();
    if (status != ENV_OK)
        CAMLreturn(caml_alloc_1(1, Val_int(status)));
    result = caml_alloc_1(0, Val_unit);
    out = caml_alloc_initialized_string(seal ? op->wire_len : op->plain_len,
                                        (const char *)(seal ? op->wire : op->plain));
    Store_field(result, 0, out);
    CAMLreturn(result);
}

CAMLprim value framework_crypto_envelope_seal(value guard, value ctx, value master, value meta, value plaintext)
{
    return envelope(guard, ctx, master, meta, plaintext, true);
}

CAMLprim value framework_crypto_envelope_open(value guard, value ctx, value master, value meta, value wire)
{
    return envelope(guard, ctx, master, meta, wire, false);
}
