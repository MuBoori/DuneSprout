#include "native_support.h"

#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>
#include <openssl/crypto.h>
#include <stdlib.h>
#include <string.h>

/* Read or write only while holding the runtime lock. Native code runs on the
   separately allocated object, never on the custom block's interior. */
#define CONTROL(type, block) (*((type **)Data_custom_val(block)))

static void finalize_context(value wrapper)
{
    fw_context *context = CONTROL(fw_context, wrapper);
    if (context != NULL)
        fw_context_free_wrapper(context);
}

static void finalize_guard(value wrapper)
{
    fw_guard *guard = CONTROL(fw_guard, wrapper);
    if (guard != NULL) {
        CONTROL(fw_guard, wrapper) = NULL;
        fw_guard_clear(guard);
        free(guard);
    }
}

static void finalize_secret(value wrapper)
{
    fw_secret *secret = CONTROL(fw_secret, wrapper);
    if (secret != NULL)
        fw_secret_free_wrapper(secret);
}

#define PRIVATE_OPS(name)                                      \
    static struct custom_operations name##_ops = {             \
        .identifier = "framework.crypto." #name ".v1",         \
        .finalize = finalize_##name,                           \
        .compare = custom_compare_default,                     \
        .hash = custom_hash_default,                           \
        .serialize = custom_serialize_default,                 \
        .deserialize = custom_deserialize_default,             \
        .compare_ext = custom_compare_ext_default,             \
        .fixed_length = custom_fixed_length_default            \
    }

PRIVATE_OPS(context);
PRIVATE_OPS(guard);
PRIVATE_OPS(secret);

CAMLprim value framework_crypto_guard_create(value unit)
{
    CAMLparam1(unit);
    CAMLlocal1(wrapper);
    wrapper = caml_alloc_custom_mem(&guard_ops, sizeof(fw_guard *), sizeof(fw_guard));
    CONTROL(fw_guard, wrapper) = NULL;
    fw_guard *guard = calloc(1, sizeof(*guard));
    if (guard == NULL)
        caml_raise_out_of_memory();
    CONTROL(fw_guard, wrapper) = guard;
    CAMLreturn(wrapper);
}

CAMLprim value framework_crypto_guard_clear(value wrapper)
{
    CAMLparam1(wrapper);
    finalize_guard(wrapper);
    CAMLreturn(Val_unit);
}

CAMLprim value framework_crypto_loaded_artifact(value unit)
{
    CAMLparam1(unit);
    CAMLlocal1(path);
    const char *image = fw_linked_artifact_path();
    if (image == NULL)
        CAMLreturn(Val_none);
    path = caml_copy_string(image);
    CAMLreturn(caml_alloc_some(path));
}

CAMLprim value framework_crypto_worker_thread_stop(value unit)
{
    (void)unit;
    /* Only the retiring crypto executor thread owns this cleanup. A
       contextual stop leaves OpenSSL's thread-global registration behind. */
    OPENSSL_thread_stop();
    return Val_unit;
}

CAMLprim value framework_crypto_context_create(value guard_wrapper)
{
    CAMLparam1(guard_wrapper);
    CAMLlocal2(wrapper, result);
    fw_guard *guard = CONTROL(fw_guard, guard_wrapper);
    wrapper = caml_alloc_custom_mem(&context_ops, sizeof(fw_context *), 0);
    CONTROL(fw_context, wrapper) = NULL;
    result = caml_alloc_some(wrapper);
    fw_context *context = fw_context_new();
    if (context == NULL)
        CAMLreturn(Val_none);
    guard->pending_context = context;
    caml_release_runtime_system();
    bool ok = fw_context_initialize(context);
    fw_context_stop_thread(context);
    caml_acquire_runtime_system();
    if (!ok)
        CAMLreturn(Val_none);
    CONTROL(fw_context, wrapper) = context;
    guard->pending_context = NULL;
    CAMLreturn(result);
}

CAMLprim value framework_crypto_context_close(value wrapper)
{
    CAMLparam1(wrapper);
    fw_context_close(CONTROL(fw_context, wrapper));
    CAMLreturn(Val_unit);
}

CAMLprim value framework_crypto_secret_destroy(value wrapper)
{
    CAMLparam1(wrapper);
    fw_secret_destroy(CONTROL(fw_secret, wrapper));
    CAMLreturn(Val_unit);
}

CAMLprim value framework_crypto_secret_owned(value wrapper, value secret_wrapper)
{
    CAMLparam2(wrapper, secret_wrapper);
    bool owned = fw_secret_owned(CONTROL(fw_secret, secret_wrapper), CONTROL(fw_context, wrapper));
    CAMLreturn(Val_bool(owned));
}

static value new_token(value guard_wrapper, value context_wrapper, value wire)
{
    CAMLparam3(guard_wrapper, context_wrapper, wire);
    CAMLlocal2(wrapper, result);
    fw_guard *guard = CONTROL(fw_guard, guard_wrapper);
    fw_context *context = CONTROL(fw_context, context_wrapper);
    bool parse = wire != Val_unit;
    if (parse && caml_string_length(wire) != FW_TOKEN_WIRE_BYTES)
        CAMLreturn(Val_none);
    wrapper = caml_alloc_custom_mem(&secret_ops, sizeof(fw_secret *), FW_TOKEN_BYTES);
    CONTROL(fw_secret, wrapper) = NULL;
    result = caml_alloc_some(wrapper);
    if (!fw_guard_acquire(guard, context))
        CAMLreturn(Val_none);
    guard->pending_secret = fw_secret_new(context);
    if (guard->pending_secret == NULL)
        CAMLreturn(Val_none);
    if (parse)
        memcpy(guard->wire, String_val(wire), FW_TOKEN_WIRE_BYTES);
    caml_release_runtime_system();
    bool ok = parse ? fw_parse_token(guard) : fw_random_token(guard);
    caml_acquire_runtime_system();
    if (!ok)
        CAMLreturn(Val_none);
    CONTROL(fw_secret, wrapper) = guard->pending_secret;
    guard->pending_secret = NULL;
    CAMLreturn(result);
}

CAMLprim value framework_crypto_token_create(value guard, value context)
{
    return new_token(guard, context, Val_unit);
}

CAMLprim value framework_crypto_token_parse(value guard, value context, value wire)
{
    return new_token(guard, context, wire);
}

static value token_digest(value guard_wrapper, value context_wrapper, value secret_wrapper,
                          value purpose, value expected)
{
    CAMLparam5(guard_wrapper, context_wrapper, secret_wrapper, purpose, expected);
    CAMLlocal2(result, payload);
    fw_guard *guard = CONTROL(fw_guard, guard_wrapper);
    bool compare = expected != Val_unit;
    result = caml_alloc_some(Val_unit);
    size_t purpose_length = caml_string_length(purpose);
    if (purpose_length == 0 || purpose_length > FW_PURPOSE_BYTES ||
        (compare && caml_string_length(expected) != FW_DIGEST_BYTES) ||
        !fw_guard_read_token(guard, CONTROL(fw_context, context_wrapper),
                             CONTROL(fw_secret, secret_wrapper)))
        CAMLreturn(Val_none);
    memcpy(guard->purpose, String_val(purpose), purpose_length);
    if (compare)
        memcpy(guard->expected, String_val(expected), FW_DIGEST_BYTES);
    caml_release_runtime_system();
    bool ok = fw_digest_token(guard, purpose_length);
    bool equal = ok && compare && fw_matches_token(guard);
    caml_acquire_runtime_system();
    if (!ok)
        CAMLreturn(Val_none);
    if (compare)
        payload = Val_bool(equal);
    else
        payload = caml_alloc_initialized_string(FW_DIGEST_BYTES, (const char *)guard->hash);
    Store_field(result, 0, payload);
    CAMLreturn(result);
}

CAMLprim value framework_crypto_token_digest(value guard, value context, value secret, value purpose)
{
    return token_digest(guard, context, secret, purpose, Val_unit);
}

CAMLprim value framework_crypto_token_matches(value guard, value context, value secret,
                                             value purpose, value expected)
{
    return token_digest(guard, context, secret, purpose, expected);
}

CAMLprim value framework_crypto_token_export(value guard_wrapper, value context_wrapper, value secret_wrapper)
{
    CAMLparam3(guard_wrapper, context_wrapper, secret_wrapper);
    CAMLlocal2(result, wire);
    fw_guard *guard = CONTROL(fw_guard, guard_wrapper);
    result = caml_alloc_some(Val_unit);
    if (!fw_guard_read_token(guard, CONTROL(fw_context, context_wrapper),
                             CONTROL(fw_secret, secret_wrapper)))
        CAMLreturn(Val_none);
    caml_release_runtime_system();
    bool ok = fw_export_token(guard);
    caml_acquire_runtime_system();
    if (!ok)
        CAMLreturn(Val_none);
    wire = caml_alloc_initialized_string(FW_TOKEN_WIRE_BYTES, (const char *)guard->wire);
    Store_field(result, 0, wire);
    CAMLreturn(result);
}

/* Encryption master keys have a distinct OCaml type. The shared fixed-size
   secret control supplies the same mutex, owner lease and erasure protocol. */
CAMLprim value framework_crypto_master_create(value guard_wrapper, value context_wrapper, value snapshot)
{
    CAMLparam3(guard_wrapper, context_wrapper, snapshot);
    CAMLlocal2(wrapper, result);
    bool generate = snapshot == Val_none;
    if (!generate && caml_string_length(Field(snapshot, 0)) != 32)
        CAMLreturn(caml_alloc_1(1, Val_int(1)));
    fw_guard *guard = CONTROL(fw_guard, guard_wrapper);
    fw_context *owner = CONTROL(fw_context, context_wrapper);
    wrapper = caml_alloc_custom_mem(&secret_ops, sizeof(fw_secret *), 32);
    CONTROL(fw_secret, wrapper) = NULL;
    result = caml_alloc_1(0, wrapper);
    if (!fw_guard_acquire(guard, owner))
        CAMLreturn(caml_alloc_1(1, Val_int(0)));
    guard->pending_secret = fw_secret_new(owner);
    if (guard->pending_secret == NULL)
        CAMLreturn(caml_alloc_1(1, Val_int(2)));
    if (generate) {
        caml_release_runtime_system();
        bool ok = fw_random_token(guard);
        caml_acquire_runtime_system();
        if (!ok)
            CAMLreturn(caml_alloc_1(1, Val_int(2)));
    } else {
        fw_secret_initialize(guard->pending_secret, Bytes_val(Field(snapshot, 0)));
    }
    CONTROL(fw_secret, wrapper) = guard->pending_secret;
    guard->pending_secret = NULL;
    CAMLreturn(result);
}

CAMLprim value framework_crypto_master_export(value guard_wrapper, value context_wrapper, value key)
{
    CAMLparam3(guard_wrapper, context_wrapper, key);
    CAMLlocal2(bytes, result);
    fw_guard *guard = CONTROL(fw_guard, guard_wrapper);
    if (!fw_guard_read_token(guard, CONTROL(fw_context, context_wrapper), CONTROL(fw_secret, key)))
        CAMLreturn(caml_alloc_1(1, Val_int(0)));
    result = caml_alloc_1(0, Val_unit);
    bytes = caml_alloc_initialized_string(32, (const char *)guard->token);
    Store_field(result, 0, bytes);
    CAMLreturn(result);
}
