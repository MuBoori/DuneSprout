#include <caml/mlvalues.h>
#include <openssl/core_dispatch.h>
#include <openssl/crypto.h>
#include <openssl/provider.h>

/* This fixture owns the provider and keeps it live until all domain exit
   observations are complete. Each registration belongs to the current thread. */
static OSSL_LIB_CTX *probe_context;
static OSSL_PROVIDER *probe_provider;
static const OSSL_CORE_HANDLE *probe_handle;
static OSSL_FUNC_core_thread_start_fn *probe_thread_start;
static _Thread_local int stops;

static void record_stop(void *arg)
{
    (void)arg;
    stops++;
}

static int probe_init(const OSSL_CORE_HANDLE *handle, const OSSL_DISPATCH *core,
                      const OSSL_DISPATCH **out, void **provider_context)
{
    static const OSSL_DISPATCH dispatch[] = { { 0, NULL } };
    for (; core->function_id != 0; core++) {
        if (core->function_id == OSSL_FUNC_CORE_THREAD_START) {
            probe_thread_start = OSSL_FUNC_core_thread_start(core);
            probe_handle = handle;
            *out = dispatch;
            *provider_context = NULL;
            return 1;
        }
    }
    return 0;
}

CAMLprim value framework_test_crypto_domain_probe_create(value unit)
{
    (void)unit;
    probe_context = OSSL_LIB_CTX_new();
    if (probe_context == NULL)
        return Val_false;
    if (OSSL_PROVIDER_add_builtin(probe_context, "framework-exit-probe", probe_init))
        probe_provider = OSSL_PROVIDER_load(probe_context, "framework-exit-probe");
    return Val_bool(probe_provider != NULL);
}

CAMLprim value framework_test_crypto_domain_probe_arm(value unit)
{
    (void)unit;
    stops = 0;
    return Val_bool(probe_thread_start(probe_handle, record_stop, NULL));
}

CAMLprim value framework_test_crypto_domain_probe_add_handler(value unit)
{
    (void)unit;
    return Val_bool(probe_thread_start(probe_handle, record_stop, NULL));
}

CAMLprim value framework_test_crypto_domain_probe_stops(value unit)
{
    (void)unit;
    return Val_int(stops);
}

CAMLprim value framework_test_crypto_domain_probe_stop_thread(value unit)
{
    (void)unit;
    /* Keep the failing regression safe too. The caller has already sampled
       the thread-local stop count before this test-owned cleanup. */
    OPENSSL_thread_stop();
    return Val_unit;
}

CAMLprim value framework_test_crypto_domain_probe_destroy(value unit)
{
    (void)unit;
    if (probe_context != NULL)
        OPENSSL_thread_stop_ex(probe_context);
    OSSL_PROVIDER_unload(probe_provider);
    OSSL_LIB_CTX_free(probe_context);
    probe_provider = NULL;
    probe_context = NULL;
    return Val_unit;
}
