/* Standalone provider KAT. Only this test process imports expanded test keys
   and sets ACVP per-operation entropy. The driver supplies public vectors. */
#include <openssl/core_names.h>
#include <openssl/evp.h>
#include <openssl/provider.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define REQUIRE(expr) do { if (!(expr)) { fprintf(stderr, "KAT failed at line %d\n", __LINE__); exit(1); } } while (0)
#define PROP "provider=default"

typedef struct { unsigned char data[8192]; size_t size; } field;
static field read_field(void)
{
    field f;
    unsigned char length[2];
    REQUIRE(fread(length, 1, 2, stdin) == 2);
    f.size = (size_t)length[0] * 256 + length[1];
    REQUIRE(f.size <= sizeof(f.data) && fread(f.data, 1, f.size, stdin) == f.size);
    return f;
}

static void compare(const unsigned char *out, size_t n)
{
    field expect = read_field();
    REQUIRE(n == expect.size && memcmp(out, expect.data, n) == 0);
}

static EVP_PKEY *read_key(OSSL_LIB_CTX *ctx, const char *alg, int selection)
{
    field raw = read_field();
    const char *name = selection == EVP_PKEY_PUBLIC_KEY ? OSSL_PKEY_PARAM_PUB_KEY : OSSL_PKEY_PARAM_PRIV_KEY;
    OSSL_PARAM params[] = { OSSL_PARAM_octet_string(name, raw.data, raw.size), OSSL_PARAM_END };
    EVP_PKEY *key = NULL;
    EVP_PKEY_CTX *import = EVP_PKEY_CTX_new_from_name(ctx, alg, PROP);
    REQUIRE(import && EVP_PKEY_fromdata_init(import) == 1 && EVP_PKEY_fromdata(import, &key, selection, params) == 1);
    EVP_PKEY_CTX_free(import);
    return key;
}

static void keygen(OSSL_LIB_CTX *ctx, const char *alg, const char *seed_name)
{
    field seed = read_field();
    OSSL_PARAM params[] = { OSSL_PARAM_octet_string(seed_name, seed.data, seed.size), OSSL_PARAM_END };
    EVP_PKEY_CTX *gen = EVP_PKEY_CTX_new_from_name(ctx, alg, PROP);
    EVP_PKEY *key = NULL;
    REQUIRE(gen && EVP_PKEY_keygen_init(gen) == 1 && EVP_PKEY_CTX_set_params(gen, params) == 1
            && EVP_PKEY_generate(gen, &key) == 1);
    unsigned char out[4032];
    size_t n;
    REQUIRE(EVP_PKEY_get_octet_string_param(key, OSSL_PKEY_PARAM_PUB_KEY, out, sizeof(out), &n) == 1);
    compare(out, n);
    REQUIRE(EVP_PKEY_get_octet_string_param(key, OSSL_PKEY_PARAM_PRIV_KEY, out, sizeof(out), &n) == 1);
    compare(out, n);
    EVP_PKEY_free(key);
    EVP_PKEY_CTX_free(gen);
}

static void kem(OSSL_LIB_CTX *ctx, int encap)
{
    EVP_PKEY *key = read_key(ctx, "ML-KEM-768", encap ? EVP_PKEY_PUBLIC_KEY : EVP_PKEY_KEYPAIR);
    EVP_PKEY_CTX *op = EVP_PKEY_CTX_new_from_pkey(ctx, key, PROP);
    unsigned char ciphertext[1088], secret[32];
    size_t n = sizeof(secret), m = sizeof(ciphertext);
    field input = read_field();
    REQUIRE(op);
    if (encap) {
        OSSL_PARAM params[] = { OSSL_PARAM_octet_string(OSSL_KEM_PARAM_IKME, input.data, input.size), OSSL_PARAM_END };
        REQUIRE(EVP_PKEY_encapsulate_init(op, params) == 1
                && EVP_PKEY_encapsulate(op, ciphertext, &m, secret, &n) == 1);
        compare(ciphertext, m);
    } else {
        REQUIRE(EVP_PKEY_decapsulate_init(op, NULL) == 1
                && EVP_PKEY_decapsulate(op, secret, &n, input.data, input.size) == 1);
    }
    compare(secret, n);
    EVP_PKEY_CTX_free(op);
    EVP_PKEY_free(key);
}

static void dsa(OSSL_LIB_CTX *ctx, int sign, int valid)
{
    EVP_PKEY *key = read_key(ctx, "ML-DSA-65", sign ? EVP_PKEY_KEYPAIR : EVP_PKEY_PUBLIC_KEY);
    EVP_PKEY_CTX *op = EVP_PKEY_CTX_new_from_pkey(ctx, key, PROP);
    EVP_SIGNATURE *alg = EVP_SIGNATURE_fetch(ctx, "ML-DSA-65", PROP);
    field msg = read_field(), context = read_field(), extra = read_field();
    OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_SIGNATURE_PARAM_CONTEXT_STRING, context.data, context.size),
        OSSL_PARAM_END, OSSL_PARAM_END
    };
    REQUIRE(op && alg);
    if (sign) {
        unsigned char sig[3309];
        size_t n = sizeof(sig);
        params[1] = OSSL_PARAM_construct_octet_string(OSSL_SIGNATURE_PARAM_TEST_ENTROPY, extra.data, extra.size);
        REQUIRE(EVP_PKEY_sign_message_init(op, alg, params) == 1 && EVP_PKEY_sign(op, sig, &n, msg.data, msg.size) == 1);
        compare(sig, n);
    } else {
        REQUIRE(EVP_PKEY_verify_message_init(op, alg, params) == 1);
        REQUIRE((EVP_PKEY_verify(op, extra.data, extra.size, msg.data, msg.size) == 1) == valid);
    }
    EVP_SIGNATURE_free(alg);
    EVP_PKEY_CTX_free(op);
    EVP_PKEY_free(key);
}

int main(int argc, char **argv)
{
    REQUIRE(argc == 2);
    OSSL_LIB_CTX *ctx = OSSL_LIB_CTX_new();
    REQUIRE(ctx);
    OSSL_PROVIDER *provider = OSSL_PROVIDER_load(ctx, "default");
    REQUIRE(provider);
    if (!strcmp(argv[1], "kem-keygen")) keygen(ctx, "ML-KEM-768", OSSL_PKEY_PARAM_ML_KEM_SEED);
    else if (!strcmp(argv[1], "dsa-keygen")) keygen(ctx, "ML-DSA-65", OSSL_PKEY_PARAM_ML_DSA_SEED);
    else if (!strcmp(argv[1], "encap")) kem(ctx, 1);
    else if (!strcmp(argv[1], "decap")) kem(ctx, 0);
    else if (!strcmp(argv[1], "sign")) dsa(ctx, 1, 1);
    else if (!strcmp(argv[1], "verify-valid")) dsa(ctx, 0, 1);
    else if (!strcmp(argv[1], "verify-invalid")) dsa(ctx, 0, 0);
    else return 2;
    REQUIRE(getchar() == EOF);
    OSSL_PROVIDER_unload(provider);
    OSSL_LIB_CTX_free(ctx);
    return 0;
}
