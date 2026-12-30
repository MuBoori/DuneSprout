#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "native_support.h"

#include <argon2.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>
#include <dlfcn.h>
#include <openssl/crypto.h>
#include <openssl/rand.h>
#include <stdlib.h>
#include <string.h>

#define CONTROL(type, block) (*(type **)Data_custom_val(block))

enum {
    PASSWORD_LIMIT = 1024,
    SALT_BYTES = 16,
    TAG_BYTES = 32,
    MEMORY_KIB = 65536,
    WORKSPACE_BYTES = MEMORY_KIB * 1024,
    CURRENT_PASSES = 3,
    CANDIDATE_PASSES = 4
};
/* Error codes shared with the private Native boundary. */
enum password_error { CLOSED_RUNTIME, BAD_INPUT, CRYPTO_FAILED };

typedef struct {
    unsigned char *password;
    size_t password_capacity;
    unsigned char salt[SALT_BYTES];
    unsigned char tag[TAG_BYTES];
    unsigned char expected[TAG_BYTES];
} password_operation;

static void clear_password_operation(void *extension)
{
    password_operation *operation = extension;
    if (operation->password != NULL) {
        OPENSSL_cleanse(operation->password, operation->password_capacity);
        free(operation->password);
    }
    OPENSSL_clear_free(operation, sizeof(*operation));
}

static int allocate_workspace(uint8_t **memory, size_t size)
{
    /* The reference allocator ignores the callback's return value. */
    *memory = NULL;
    if (size != WORKSPACE_BYTES)
        return -1;
    *memory = malloc(WORKSPACE_BYTES);
    return *memory == NULL ? -1 : 0;
}

static void release_workspace(uint8_t *memory, size_t size)
{
    /* Only the fixed-size allocation above can reach this callback. */
    (void)size;
    OPENSSL_cleanse(memory, WORKSPACE_BYTES);
    free(memory);
}

static bool derive_password(password_operation *operation, uint32_t passes)
{
    argon2_context context = {
        .out = operation->tag,
        .outlen = TAG_BYTES,
        .pwd = operation->password,
        .pwdlen = (uint32_t)operation->password_capacity,
        .salt = operation->salt,
        .saltlen = SALT_BYTES,
        .t_cost = passes,
        .m_cost = MEMORY_KIB,
        .lanes = 4,
        .threads = 1,
        .version = ARGON2_VERSION_13,
        .allocate_cbk = allocate_workspace,
        .free_cbk = release_workspace,
        .flags = ARGON2_FLAG_CLEAR_PASSWORD
    };
    /* The pinned one-thread path allocates once and releases it before
       returning. CLEAR_PASSWORD can reset context.pwdlen, never our capacity. */
    int status = argon2_ctx(&context, Argon2_id);
    OPENSSL_cleanse(&context, sizeof(context));
    return status == ARGON2_OK;
}

static value error(enum password_error failure)
{
    return caml_alloc_1(1, Val_int(failure));
}

CAMLprim value framework_crypto_loaded_argon2_artifact(value unit)
{
    CAMLparam1(unit);
    CAMLlocal1(path);
    Dl_info image;
    if (!dladdr((const void *)argon2_ctx, &image) || image.dli_fname == NULL)
        CAMLreturn(Val_none);
    path = caml_copy_string(image.dli_fname);
    CAMLreturn(caml_alloc_some(path));
}

static value password(value guard_wrapper, value context_wrapper, value input,
                      value salt, value expected, uint32_t passes)
{
    CAMLparam5(guard_wrapper, context_wrapper, input, salt, expected);
    CAMLlocal3(output, salt_out, tag_out);
    size_t length = caml_string_length(input);
    bool verify = salt != Val_unit;
    if (length == 0 || length > PASSWORD_LIMIT ||
        (verify && (caml_string_length(salt) != SALT_BYTES ||
                    caml_string_length(expected) != TAG_BYTES)))
        CAMLreturn(error(BAD_INPUT));

    fw_guard *guard = CONTROL(fw_guard, guard_wrapper);
    if (!fw_guard_acquire(guard, CONTROL(fw_context, context_wrapper)))
        CAMLreturn(error(CLOSED_RUNTIME));

    password_operation *operation = OPENSSL_zalloc(sizeof(*operation));
    if (operation == NULL)
        CAMLreturn(error(CRYPTO_FAILED));
    guard->extension = operation;
    guard->clear_extension = clear_password_operation;

    operation->password_capacity = length;
    operation->password = malloc(length);
    if (operation->password == NULL)
        CAMLreturn(error(CRYPTO_FAILED));
    memcpy(operation->password, String_val(input), length);
    if (verify) {
        memcpy(operation->salt, String_val(salt), SALT_BYTES);
        memcpy(operation->expected, String_val(expected), TAG_BYTES);
    }

    OSSL_LIB_CTX *libctx = fw_context_libctx(guard->context);
    caml_release_runtime_system();
    bool ok = (verify || RAND_priv_bytes_ex(libctx, operation->salt, SALT_BYTES, 256) == 1)
        && derive_password(operation, passes);
    bool equal = ok && verify && CRYPTO_memcmp(operation->tag, operation->expected, TAG_BYTES) == 0;
    caml_acquire_runtime_system();
    if (!ok)
        CAMLreturn(error(CRYPTO_FAILED));
    if (verify)
        CAMLreturn(caml_alloc_1(0, Val_bool(equal)));

    salt_out = caml_alloc_initialized_string(SALT_BYTES, (const char *)operation->salt);
    tag_out = caml_alloc_initialized_string(TAG_BYTES, (const char *)operation->tag);
    output = caml_alloc_2(0, salt_out, tag_out);
    CAMLreturn(caml_alloc_1(0, output));
}

CAMLprim value framework_crypto_password_hash(value guard, value context, value input)
{
    return password(guard, context, input, Val_unit, Val_unit, CURRENT_PASSES);
}

CAMLprim value framework_crypto_password_verify(value guard, value context, value input,
                                                value salt, value expected)
{
    return password(guard, context, input, salt, expected, CURRENT_PASSES);
}

CAMLprim value framework_crypto_password_candidate_hash(value guard, value context, value input)
{
    return password(guard, context, input, Val_unit, Val_unit, CANDIDATE_PASSES);
}

CAMLprim value framework_crypto_password_candidate_verify(value guard, value context, value input,
                                                          value salt, value expected)
{
    return password(guard, context, input, salt, expected, CANDIDATE_PASSES);
}
