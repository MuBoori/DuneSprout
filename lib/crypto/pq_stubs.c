#include "native_support.h"

#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define CONTROL(type, block) (*(type **)Data_custom_val(block))
#define PROP "provider=default"
enum { KEM_PUBLIC = 1184, DSA_PUBLIC = 1952, CIPHERTEXT = 1088, SIGNATURE = 3309,
       SHARED = 32, MESSAGE_LIMIT = 1048576 };
/* Matches Native.profile and the private Native.pq error codes respectively. */
enum profile { KEM, DSA };
enum status { CLOSED_HANDLE, BAD_ENCODING, PROVIDER_FAILURE, SUCCESS };

static value error(enum status failure)
{
    return caml_alloc_1(1, Val_int(failure));
}

static const char *algorithm(enum profile profile)
{
    return profile == KEM ? "ML-KEM-768" : "ML-DSA-65";
}
static size_t public_size(enum profile profile) { return profile == KEM ? KEM_PUBLIC : DSA_PUBLIC; }
static size_t seed_size(enum profile profile) { return profile == KEM ? 64 : 32; }
static const char *seed_param(enum profile profile)
{
    return profile == KEM ? OSSL_PKEY_PARAM_ML_KEM_SEED : OSSL_PKEY_PARAM_ML_DSA_SEED;
}

typedef struct {
    pthread_mutex_t lock;
    fw_context *owner;
    EVP_PKEY *pkey;
    enum profile profile;
    bool private_key;
} key_handle;

static key_handle *create_handle(fw_context *owner, enum profile profile, bool private_key)
{
    key_handle *handle = calloc(1, sizeof(*handle));
    if (handle == NULL)
        return NULL;
    if (pthread_mutex_init(&handle->lock, NULL) != 0) {
        free(handle);
        return NULL;
    }
    if (!fw_context_acquire(owner)) {
        pthread_mutex_destroy(&handle->lock);
        free(handle);
        return NULL;
    }
    handle->owner = owner;
    handle->profile = profile;
    handle->private_key = private_key;
    return handle;
}

static void destroy_handle(key_handle *handle)
{
    pthread_mutex_lock(&handle->lock);
    EVP_PKEY *key = handle->pkey;
    fw_context *owner = handle->owner;
    handle->pkey = NULL;
    handle->owner = NULL;
    pthread_mutex_unlock(&handle->lock);
    EVP_PKEY_free(key);
    if (owner != NULL)
        fw_context_release(owner);
}

static void free_handle(key_handle *handle)
{
    if (handle != NULL) {
        destroy_handle(handle);
        pthread_mutex_destroy(&handle->lock);
        free(handle);
    }
}

static void finalize_key(value wrapper) { free_handle(CONTROL(key_handle, wrapper)); }
static void finalize_shared(value wrapper)
{
    fw_secret *secret = CONTROL(fw_secret, wrapper);
    if (secret != NULL)
        fw_secret_free_wrapper(secret);
}

static struct custom_operations key_ops = {
    .identifier = "framework.crypto.pq-key.v1",
    .finalize = finalize_key,
};
static struct custom_operations shared_ops = {
    .identifier = "framework.crypto.kem-secret.v1",
    .finalize = finalize_shared,
};

static value key_wrapper(void)
{
    value wrapper = caml_alloc_custom_mem(&key_ops, sizeof(key_handle *), sizeof(key_handle) + 8192);
    CONTROL(key_handle, wrapper) = NULL;
    return wrapper;
}

static value shared_wrapper(void)
{
    value wrapper = caml_alloc_custom_mem(&shared_ops, sizeof(fw_secret *), SHARED);
    CONTROL(fw_secret, wrapper) = NULL;
    return wrapper;
}

CAMLprim value framework_crypto_key_destroy(value wrapper)
{
    destroy_handle(CONTROL(key_handle, wrapper));
    return Val_unit;
}

CAMLprim value framework_crypto_key_owned(value context, value wrapper)
{
    key_handle *handle = CONTROL(key_handle, wrapper);
    pthread_mutex_lock(&handle->lock);
    bool owned = handle->owner == CONTROL(fw_context, context);
    pthread_mutex_unlock(&handle->lock);
    return Val_bool(owned);
}

/* Attached to the rooted worker guard before acquiring any resources.
   All buffers survive either runtime-lock transition and managed allocations.
   Local EVP operation contexts exist solely inside the uninterrupted C section. */
typedef struct {
    OSSL_LIB_CTX *libctx;
    key_handle *private_handle, *public_handle;
    EVP_PKEY *retained;
    unsigned char public_bytes[DSA_PUBLIC], seed[64], ciphertext[CIPHERTEXT], signature[SIGNATURE];
    unsigned char label[sizeof("framework/sign/v1/") - 1 + FW_PURPOSE_BYTES];
    unsigned char *message;
    size_t message_size, label_size;
} pq_operation;

static void clear_operation(void *extension)
{
    pq_operation *op = extension;
    OPENSSL_clear_free(op->message, op->message_size);
    EVP_PKEY_free(op->retained);
    free_handle(op->private_handle);
    free_handle(op->public_handle);
    OPENSSL_clear_free(op, sizeof(*op));
}

static pq_operation *begin(fw_guard *guard, fw_context *context)
{
    if (!fw_guard_acquire(guard, context))
        return NULL;
    pq_operation *op = OPENSSL_zalloc(sizeof(*op));
    if (op == NULL)
        caml_raise_out_of_memory();
    guard->extension = op;
    guard->clear_extension = clear_operation;
    op->libctx = fw_context_libctx(context);
    return op;
}

/* Retain under the same mutex as destroy. The guard independently holds the
   provider lease until after it releases this reference on the worker. */
static enum status retain(pq_operation *op, key_handle *handle, fw_context *context,
                          enum profile profile, bool private_key)
{
    if (op == NULL)
        return CLOSED_HANDLE;
    enum status status = CLOSED_HANDLE;
    pthread_mutex_lock(&handle->lock);
    if (handle->owner == context) {
        status = PROVIDER_FAILURE;
        if (handle->profile == profile && handle->private_key == private_key
            && EVP_PKEY_up_ref(handle->pkey) == 1) {
            op->retained = handle->pkey;
            status = SUCCESS;
        }
    }
    pthread_mutex_unlock(&handle->lock);
    return status;
}

static bool export_exact(EVP_PKEY *key, const char *param, unsigned char *out, size_t size)
{
    size_t actual = 0;
    return EVP_PKEY_get_octet_string_param(key, param, out, size, &actual) == 1 && actual == size;
}

static enum status import_public(pq_operation *op, enum profile profile)
{
    OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_PKEY_PARAM_PUB_KEY, op->public_bytes, public_size(profile)),
        OSSL_PARAM_END
    };
    EVP_PKEY_CTX *import = EVP_PKEY_CTX_new_from_name(op->libctx, algorithm(profile), PROP);
    EVP_PKEY_CTX *check = NULL;
    enum status status = PROVIDER_FAILURE;
    if (import != NULL && EVP_PKEY_fromdata_init(import) == 1) {
        int imported = EVP_PKEY_fromdata(import, &op->public_handle->pkey, EVP_PKEY_PUBLIC_KEY, params);
        if (imported == 0) {
            status = BAD_ENCODING;
        } else if (imported == 1) {
            check = EVP_PKEY_CTX_new_from_pkey(op->libctx, op->public_handle->pkey, PROP);
            if (check != NULL) {
                int valid = EVP_PKEY_public_check(check);
                status = valid == 1 ? SUCCESS : (valid == 0 ? BAD_ENCODING : PROVIDER_FAILURE);
            }
        }
    }
    EVP_PKEY_CTX_free(check);
    EVP_PKEY_CTX_free(import);
    return status;
}

static bool generate(pq_operation *op, enum profile profile, bool seeded)
{
    EVP_PKEY_CTX *gen = EVP_PKEY_CTX_new_from_name(op->libctx, algorithm(profile), PROP);
    OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(seed_param(profile), op->seed, seed_size(profile)), OSSL_PARAM_END
    };
    bool ok = gen != NULL && EVP_PKEY_keygen_init(gen) == 1
        && (!seeded || EVP_PKEY_CTX_set_params(gen, params) == 1)
        && EVP_PKEY_generate(gen, &op->private_handle->pkey) == 1
        && export_exact(op->private_handle->pkey, OSSL_PKEY_PARAM_PUB_KEY,
                        op->public_bytes, public_size(profile))
        && import_public(op, profile) == SUCCESS;
    EVP_PKEY_CTX_free(gen);
    return ok;
}

CAMLprim value framework_crypto_pq_keygen(value gw, value cw, value profile_v, value seed)
{
    CAMLparam4(gw, cw, profile_v, seed);
    CAMLlocal4(priv, pub, pair, result);
    enum profile profile = Int_val(profile_v);
    bool seeded = Is_some(seed);
    if ((profile != KEM && profile != DSA)
        || (seeded && caml_string_length(Some_val(seed)) != seed_size(profile)))
        CAMLreturn(error(BAD_ENCODING));
    priv = key_wrapper();
    pub = key_wrapper();
    pair = caml_alloc_2(0, priv, pub);
    result = caml_alloc_1(0, pair);
    fw_context *context = CONTROL(fw_context, cw);
    pq_operation *op = begin(CONTROL(fw_guard, gw), context);
    if (op == NULL)
        CAMLreturn(error(CLOSED_HANDLE));
    op->private_handle = create_handle(context, profile, true);
    op->public_handle = create_handle(context, profile, false);
    if (op->private_handle == NULL || op->public_handle == NULL)
        CAMLreturn(error(PROVIDER_FAILURE));
    if (seeded)
        memcpy(op->seed, String_val(Some_val(seed)), seed_size(profile));
    caml_release_runtime_system();
    bool ok = generate(op, profile, seeded);
    caml_acquire_runtime_system();
    if (!ok)
        CAMLreturn(error(PROVIDER_FAILURE));
    CONTROL(key_handle, priv) = op->private_handle;
    CONTROL(key_handle, pub) = op->public_handle;
    op->private_handle = op->public_handle = NULL;
    CAMLreturn(result);
}

CAMLprim value framework_crypto_pq_import(value gw, value cw, value profile_v, value wire)
{
    CAMLparam4(gw, cw, profile_v, wire);
    CAMLlocal2(pub, result);
    enum profile profile = Int_val(profile_v);
    if ((profile != KEM && profile != DSA) || caml_string_length(wire) != public_size(profile))
        CAMLreturn(error(BAD_ENCODING));
    pub = key_wrapper();
    result = caml_alloc_1(0, pub);
    fw_context *context = CONTROL(fw_context, cw);
    pq_operation *op = begin(CONTROL(fw_guard, gw), context);
    if (op == NULL)
        CAMLreturn(error(CLOSED_HANDLE));
    op->public_handle = create_handle(context, profile, false);
    if (op->public_handle == NULL)
        CAMLreturn(error(PROVIDER_FAILURE));
    memcpy(op->public_bytes, String_val(wire), public_size(profile));
    caml_release_runtime_system();
    enum status status = import_public(op, profile);
    caml_acquire_runtime_system();
    if (status != SUCCESS)
        CAMLreturn(error(status));
    CONTROL(key_handle, pub) = op->public_handle;
    op->public_handle = NULL;
    CAMLreturn(result);
}

static value export_key(value gw, value cw, value kw, bool seed)
{
    CAMLparam3(gw, cw, kw);
    CAMLlocal2(output, result);
    fw_context *context = CONTROL(fw_context, cw);
    key_handle *key = CONTROL(key_handle, kw);
    enum profile profile = key->profile; /* immutable */
    pq_operation *op = begin(CONTROL(fw_guard, gw), context);
    enum status status = retain(op, key, context, profile, seed);
    if (status != SUCCESS)
        CAMLreturn(error(status));
    unsigned char *buf = seed ? op->seed : op->public_bytes;
    size_t n = seed ? seed_size(profile) : public_size(profile);
    caml_release_runtime_system();
    bool ok = export_exact(op->retained, seed ? seed_param(profile) : OSSL_PKEY_PARAM_PUB_KEY, buf, n);
    caml_acquire_runtime_system();
    if (!ok)
        CAMLreturn(error(PROVIDER_FAILURE));
    result = caml_alloc_1(0, Val_unit);
    output = caml_alloc_initialized_string(n, (char *)buf);
    Store_field(result, 0, output);
    CAMLreturn(result);
}

CAMLprim value framework_crypto_pq_public(value gw, value cw, value kw) { return export_key(gw, cw, kw, false); }
CAMLprim value framework_crypto_pq_seed(value gw, value cw, value kw) { return export_key(gw, cw, kw, true); }

static value exchange(value gw, value cw, value kw, value ciphertext)
{
    CAMLparam4(gw, cw, kw, ciphertext);
    CAMLlocal4(shared, wire, pair, result);
    bool decap = ciphertext != Val_unit;
    if (decap && caml_string_length(ciphertext) != CIPHERTEXT)
        CAMLreturn(error(BAD_ENCODING));
    shared = shared_wrapper();
    if (decap) {
        result = caml_alloc_1(0, shared);
    } else {
        pair = caml_alloc_2(0, Val_unit, shared);
        result = caml_alloc_1(0, pair);
    }
    fw_context *context = CONTROL(fw_context, cw);
    fw_guard *guard = CONTROL(fw_guard, gw);
    pq_operation *op = begin(guard, context);
    enum status status = retain(op, CONTROL(key_handle, kw), context, KEM, decap);
    if (status != SUCCESS)
        CAMLreturn(error(status));
    guard->pending_secret = fw_secret_new(context);
    if (guard->pending_secret == NULL)
        CAMLreturn(error(PROVIDER_FAILURE));
    if (decap)
        memcpy(op->ciphertext, String_val(ciphertext), CIPHERTEXT);
    caml_release_runtime_system();
    EVP_PKEY_CTX *kctx = EVP_PKEY_CTX_new_from_pkey(op->libctx, op->retained, PROP);
    size_t n = SHARED, m = CIPHERTEXT;
    bool ok;
    if (decap)
        ok = kctx != NULL && EVP_PKEY_decapsulate_init(kctx, NULL) == 1
            && EVP_PKEY_decapsulate(kctx, guard->token, &n, op->ciphertext, m) == 1;
    else
        ok = kctx != NULL && EVP_PKEY_encapsulate_init(kctx, NULL) == 1
            && EVP_PKEY_encapsulate(kctx, op->ciphertext, &m, guard->token, &n) == 1;
    ok = ok && n == SHARED && m == CIPHERTEXT;
    if (ok)
        fw_secret_initialize(guard->pending_secret, guard->token);
    EVP_PKEY_CTX_free(kctx);
    caml_acquire_runtime_system();
    if (!ok)
        CAMLreturn(error(PROVIDER_FAILURE));
    if (!decap) {
        wire = caml_alloc_initialized_string(CIPHERTEXT, (char *)op->ciphertext);
        Store_field(pair, 0, wire);
    }
    CONTROL(fw_secret, shared) = guard->pending_secret;
    guard->pending_secret = NULL;
    CAMLreturn(result);
}

CAMLprim value framework_crypto_pq_encap(value gw, value cw, value kw) { return exchange(gw, cw, kw, Val_unit); }
CAMLprim value framework_crypto_pq_decap(value gw, value cw, value kw, value wire) { return exchange(gw, cw, kw, wire); }

CAMLprim value framework_crypto_pq_equal(value gw, value cw, value a, value b)
{
    CAMLparam4(gw, cw, a, b);
    fw_context *context = CONTROL(fw_context, cw);
    fw_guard *guard = CONTROL(fw_guard, gw);
    bool equal;
    if (!fw_compare_secrets(guard, context, CONTROL(fw_secret, a), CONTROL(fw_secret, b), &equal))
        CAMLreturn(error(CLOSED_HANDLE));
    CAMLreturn(caml_alloc_1(0, Val_bool(equal)));
}

static enum status signature_operation(pq_operation *op, bool verify, bool *valid)
{
    OSSL_PARAM params[] = {
        OSSL_PARAM_octet_string(OSSL_SIGNATURE_PARAM_CONTEXT_STRING, op->label, op->label_size),
        OSSL_PARAM_END
    };
    EVP_PKEY_CTX *sctx = EVP_PKEY_CTX_new_from_pkey(op->libctx, op->retained, PROP);
    EVP_SIGNATURE *alg = EVP_SIGNATURE_fetch(op->libctx, "ML-DSA-65", PROP);
    enum status status = PROVIDER_FAILURE;
    if (sctx != NULL && alg != NULL) {
        if (verify && EVP_PKEY_verify_message_init(sctx, alg, params) == 1) {
            *valid = EVP_PKEY_verify(sctx, op->signature, SIGNATURE, op->message, op->message_size) == 1;
            status = SUCCESS;
        } else if (!verify && EVP_PKEY_sign_message_init(sctx, alg, params) == 1) {
            size_t n = SIGNATURE;
            if (EVP_PKEY_sign(sctx, op->signature, &n, op->message, op->message_size) == 1 && n == SIGNATURE)
                status = SUCCESS;
        }
    }
    EVP_SIGNATURE_free(alg);
    EVP_PKEY_CTX_free(sctx);
    return status;
}

static value signed_message(value gw, value cw, value kw, value label, value message, value signature)
{
    CAMLparam5(gw, cw, kw, label, message);
    CAMLxparam1(signature);
    CAMLlocal1(output);
    static const char prefix[] = "framework/sign/v1/";
    bool verify = signature != Val_unit;
    size_t n = caml_string_length(message), label_len = caml_string_length(label);
    if (n > MESSAGE_LIMIT || label_len == 0 || label_len > FW_PURPOSE_BYTES
        || (verify && caml_string_length(signature) != SIGNATURE))
        CAMLreturn(error(BAD_ENCODING));
    fw_context *context = CONTROL(fw_context, cw);
    pq_operation *op = begin(CONTROL(fw_guard, gw), context);
    enum status status = retain(op, CONTROL(key_handle, kw), context, DSA, !verify);
    if (status != SUCCESS)
        CAMLreturn(error(status));
    op->message_size = n;
    op->message = OPENSSL_malloc(n == 0 ? 1 : n);
    if (op->message == NULL)
        CAMLreturn(error(PROVIDER_FAILURE));
    memcpy(op->message, String_val(message), n);
    memcpy(op->label, prefix, sizeof(prefix) - 1);
    memcpy(op->label + sizeof(prefix) - 1, String_val(label), label_len);
    op->label_size = sizeof(prefix) - 1 + label_len;
    if (verify)
        memcpy(op->signature, String_val(signature), SIGNATURE);
    caml_release_runtime_system();
    bool valid = false;
    status = signature_operation(op, verify, &valid);
    caml_acquire_runtime_system();
    if (status != SUCCESS)
        CAMLreturn(error(status));
    output = verify ? Val_bool(valid) : caml_alloc_initialized_string(SIGNATURE, (char *)op->signature);
    CAMLreturn(caml_alloc_1(0, output));
}

CAMLprim value framework_crypto_pq_sign(value gw, value cw, value kw, value label, value msg)
{
    return signed_message(gw, cw, kw, label, msg, Val_unit);
}

CAMLprim value framework_crypto_pq_verify(value gw, value cw, value kw, value label, value msg, value sig)
{
    return signed_message(gw, cw, kw, label, msg, sig);
}

CAMLprim value framework_crypto_pq_verify_bytecode(value *argv, int argc)
{
    (void)argc;
    return framework_crypto_pq_verify(argv[0], argv[1], argv[2], argv[3], argv[4], argv[5]);
}
