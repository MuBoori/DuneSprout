/* Standalone white-box qualification of the actual native key path. Unused
   OCaml entry points are removed by the linker. No instrumentation is shipped. */
#include <openssl/evp.h>

static int inject_negative, import_failures;

/* A NULL destination elicits the same documented EVP -1 as failure to
   allocate an empty destination. Substitute only in this test executable. */
static int checked_fromdata(EVP_PKEY_CTX *ctx, EVP_PKEY **key, int selection, OSSL_PARAM params[])
{
    return EVP_PKEY_fromdata(ctx, inject_negative ? NULL : key, selection, params);
}
#define EVP_PKEY_fromdata checked_fromdata
#include "../lib/crypto/pq_stubs.c"
#undef EVP_PKEY_fromdata
#include <stdio.h>

#define REQUIRE(expr) do { if (!(expr)) { fprintf(stderr, "Handle check failed at line %d\n", __LINE__); exit(1); } } while (0)

static void check_keys(fw_context *owner, enum profile profile)
{
    fw_guard guard = {0};
    REQUIRE(fw_guard_acquire(&guard, owner));
    pq_operation *op = OPENSSL_zalloc(sizeof(*op));
    REQUIRE(op != NULL);
    op->libctx = fw_context_libctx(owner);
    guard.extension = op;
    guard.clear_extension = clear_operation;
    op->private_handle = create_handle(owner, profile, true);
    op->public_handle = create_handle(owner, profile, false);
    REQUIRE(op->private_handle && op->public_handle && generate(op, profile, false));
    inject_negative = 1;
    enum status imported = import_public(op, profile);
    inject_negative = 0;
    if (imported != PROVIDER_FAILURE) {
        fprintf(stderr, "%s negative fromdata classified as %d, expected PROVIDER_FAILURE (%d)\n",
                algorithm(profile), imported, PROVIDER_FAILURE);
        import_failures++;
    }
    unsigned char buf[4032];
    size_t n = 0;
    REQUIRE(EVP_PKEY_get_octet_string_param(op->private_handle->pkey, OSSL_PKEY_PARAM_PRIV_KEY, buf, sizeof(buf), &n));
    OPENSSL_cleanse(buf, sizeof(buf));
    REQUIRE(!EVP_PKEY_get_octet_string_param(op->public_handle->pkey, OSSL_PKEY_PARAM_PRIV_KEY, buf, sizeof(buf), &n));
    REQUIRE(!EVP_PKEY_get_octet_string_param(op->public_handle->pkey, seed_param(profile), buf, sizeof(buf), &n));

    REQUIRE(retain(op, op->private_handle, owner, profile, true) == SUCCESS);
    destroy_handle(op->private_handle);
    destroy_handle(op->private_handle);
    REQUIRE(retain(op, op->private_handle, owner, profile, true) == CLOSED_HANDLE);
    REQUIRE(export_exact(op->retained, seed_param(profile), buf, seed_size(profile)));
    REQUIRE(export_exact(op->public_handle->pkey, OSSL_PKEY_PARAM_PUB_KEY, buf, public_size(profile)));
    OPENSSL_cleanse(buf, sizeof(buf));
    fw_guard_clear(&guard);
}

int main(void)
{
    fw_context *owner = fw_context_new();
    REQUIRE(owner != NULL && fw_context_initialize(owner));
    check_keys(owner, KEM);
    check_keys(owner, DSA);
    fw_context_stop_thread(owner);
    fw_context_free_wrapper(owner);
    REQUIRE(import_failures == 0);
    puts("Passed native public-only material, retained-reference and negative import checks.");
    return 0;
}
