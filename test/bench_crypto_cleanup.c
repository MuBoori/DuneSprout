#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include "native_support.h"

#include <caml/custom.h>
#include <caml/mlvalues.h>
#include <stdint.h>
#include <time.h>

/* Sample the actual OpenSSL boundary after a successful real private RAND
 * call on the crypto worker. This probe neither exports the token nor
 * instruments the timed public API operations. */
CAMLprim value bench_crypto_token_thread_stop_ns(value wrapper)
{
    fw_guard guard = {0};
    fw_context *context = *(fw_context **)Data_custom_val(wrapper);
    struct timespec before, after;
    int64_t ns = -1;

    if (fw_guard_acquire(&guard, context)) {
        OSSL_LIB_CTX *library_context = fw_context_libctx(context);
        guard.pending_secret = fw_secret_new(context);
        if (guard.pending_secret != NULL && fw_random_token(&guard) &&
            clock_gettime(CLOCK_MONOTONIC, &before) == 0) {
            OPENSSL_thread_stop_ex(library_context);
            if (clock_gettime(CLOCK_MONOTONIC, &after) == 0)
                ns = (int64_t)(after.tv_sec - before.tv_sec) * 1000000000
                   + after.tv_nsec - before.tv_nsec;
        }
    }
    /* Dispose of the token and lease outside the timed interval. */
    fw_guard_clear(&guard);
    return Val_long(ns);
}
