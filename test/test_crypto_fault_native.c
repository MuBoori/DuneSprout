/* Only this executable links the instrumented copies of the production C
 * files. Function-like macros leave provenance function pointers unchanged. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "native_support.h"
#include <openssl/crypto.h>
#include <openssl/rand.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/signals.h>
#include <caml/threads.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum fault_case {
    none, openssl_context, openssl_seed, openssl_rng, wrapper_context,
    wrapper_secret, rng_zero, rng_negative, rng_drain, before_release, before_acquire
};

static atomic_int selected;
static atomic_int remaining;
static atomic_int injected, rng_calls, rng_return;
static atomic_int guard_clears, context_frees, secret_frees, wiped_secrets;
static atomic_int cleanup_wait; /* 0 = idle, 1 = inside the free, 2 = released */
static _Thread_local bool issued_wrapper_failure;
static _Thread_local void *watch_context_free;
static _Thread_local void *watch_secret_free;
static _Thread_local const unsigned char *watch_token_bytes;

/* The signal cases use one thread and guard directly, outside the Worker. */
static int releases, acquires, finalizers;
static bool pending_at_clear, lease_at_clear;
static fw_secret *abandoned_result;

static bool is_zero(const void *pointer, size_t size)
{
    const unsigned char *bytes = pointer;
    for (size_t i = 0; i < size; i++)
        if (bytes[i] != 0)
            return false;
    return true;
}

static bool ends_with(const char *input, const char *suffix)
{
    size_t length = strlen(input), tail = strlen(suffix);
    return length >= tail && strcmp(input + length - tail, suffix) == 0;
}

static void *upstream_malloc(size_t size, const char *file, int line)
{
    int fault = atomic_load(&selected);
    if (file != NULL && atomic_load(&remaining) > 0 &&
        ((fault == openssl_context && line == 446 && ends_with(file, "crypto/context.c")) ||
         ((fault == openssl_rng || fault == openssl_seed) && line == 350 &&
          ends_with(file, "crypto/evp/evp_rand.c"))) &&
        atomic_fetch_sub(&remaining, 1) == 1) {
        atomic_fetch_add(&injected, 1);
        return NULL;
    }
    return size ? malloc(size) : NULL;
}

static void *upstream_realloc(void *pointer, size_t size, const char *file, int line)
{
    (void)file;
    (void)line;
    if (size == 0) {
        free(pointer);
        return NULL;
    }
    return realloc(pointer, size);
}

static void upstream_free(void *pointer, const char *file, int line)
{
    (void)file;
    (void)line;
    free(pointer);
}

static void *wrapper_calloc(size_t count, size_t size)
{
    if (issued_wrapper_failure) {
        issued_wrapper_failure = false;
        atomic_fetch_add(&injected, 1);
        return NULL;
    }
    return calloc(count, size);
}

static void wrapper_free(void *pointer)
{
    if (pointer != NULL && pointer == watch_context_free) {
        atomic_fetch_add(&context_frees, 1);
        watch_context_free = NULL;
    }
    if (pointer != NULL && pointer == watch_secret_free) {
        atomic_fetch_add(&secret_frees, 1);
        if (is_zero(watch_token_bytes, FW_TOKEN_BYTES))
            atomic_fetch_add(&wiped_secrets, 1);
        watch_secret_free = NULL;
        watch_token_bytes = NULL;
    }
    free(pointer);
}

static int checked_rng(OSSL_LIB_CTX *context, unsigned char *output, size_t length, unsigned int strength)
{
    int fault = atomic_load(&selected);
    int result;
    if (fault == rng_zero || fault == rng_negative || fault == rng_drain) {
        memset(output, 0xa5, length);
        result = fault == rng_negative ? -1 : 0;
        atomic_fetch_add(&injected, 1);
    } else {
        result = RAND_priv_bytes_ex(context, output, length, strength);
    }
    atomic_store(&rng_return, result);
    atomic_fetch_add(&rng_calls, 1);
    return result;
}

#define calloc(...) wrapper_calloc(__VA_ARGS__)
#define free(...) wrapper_free(__VA_ARGS__)
#define RAND_priv_bytes_ex(...) checked_rng(__VA_ARGS__)
#include "../lib/crypto/native_support.c"
#undef RAND_priv_bytes_ex
#undef free
#undef calloc

static fw_context *checked_context_new(void)
{
    int fault = atomic_load(&selected);
    issued_wrapper_failure = fault == wrapper_context;
    fw_context *context = fw_context_new();
    if (fault == openssl_context)
        watch_context_free = context;
    return context;
}

static fw_secret *checked_secret_new(fw_context *context)
{
    issued_wrapper_failure = atomic_load(&selected) == wrapper_secret;
    return fw_secret_new(context);
}

static bool checked_token(fw_guard *guard)
{
    int fault = atomic_load(&selected);
    if (fault == openssl_rng || fault == rng_zero || fault == rng_negative || fault == rng_drain) {
        watch_secret_free = guard->pending_secret;
        watch_token_bytes = guard->pending_secret->token;
    }
    if (fault == before_acquire)
        abandoned_result = guard->pending_secret;
    return fw_random_token(guard);
}

static size_t locked_lease_count(fw_context *context)
{
    pthread_mutex_lock(&context->lock);
    size_t leases = context->leases;
    pthread_mutex_unlock(&context->lock);
    return leases;
}

static void checked_guard_clear(fw_guard *guard)
{
    int fault = atomic_load(&selected);
    fw_context *owner = guard->context;
    if (fault == before_release || fault == before_acquire) {
        pending_at_clear = guard->pending_secret != NULL;
        lease_at_clear = owner != NULL;
    }
    if (fault == before_release && guard->pending_secret != NULL) {
        watch_secret_free = guard->pending_secret;
        watch_token_bytes = guard->pending_secret->token;
    }
    fw_guard_clear(guard);
    /* These jobs are alone in an open runtime with no other token handles. */
    if ((fault == openssl_rng || fault == wrapper_secret ||
         fault == rng_zero || fault == rng_negative || fault == rng_drain) && owner != NULL) {
        if (locked_lease_count(owner) != 0)
            abort();
    }
    if (fault != none && !is_zero(guard, sizeof(*guard)))
        abort();
    if (fault != none)
        atomic_fetch_add(&guard_clears, 1);
    if (fault == rng_drain) {
        /* Guard teardown is complete. The caller may trigger a collection
         * before releasing this test barrier. Park outside the runtime so
         * the collector does not need the waiting worker to make progress.
         * Only the standalone atomic is accessed while the lock is released. */
        caml_release_runtime_system();
        atomic_store(&cleanup_wait, 1);
        const struct timespec delay = { .tv_nsec = 1000000 };
        while (atomic_load(&cleanup_wait) == 1)
            nanosleep(&delay, NULL);
        caml_acquire_runtime_system();
    }
}

static void checked_secret_finalizer(fw_secret *secret)
{
    if (secret == abandoned_result) {
        abandoned_result = NULL;
        finalizers++;
    }
    fw_secret_free_wrapper(secret);
}

static void checked_release(void)
{
    int fault = atomic_load(&selected);
    if (fault == before_release && raise(SIGUSR1) != 0)
        abort();
    caml_enter_blocking_section();
    if (fault == before_release || fault == before_acquire)
        releases++;
}

static void checked_acquire(void)
{
    /* While unlocked only touch C-owned state and deliver a POSIX signal. */
    int fault = atomic_load(&selected);
    if (fault == before_acquire && raise(SIGUSR1) != 0)
        abort();
    caml_leave_blocking_section();
    if (fault == before_release || fault == before_acquire)
        acquires++;
}

#undef caml_release_runtime_system
#undef caml_acquire_runtime_system
#define caml_release_runtime_system() checked_release()
#define caml_acquire_runtime_system() checked_acquire()
#define fw_guard_clear(...) checked_guard_clear(__VA_ARGS__)
#define fw_context_new(...) checked_context_new(__VA_ARGS__)
#define fw_secret_new(...) checked_secret_new(__VA_ARGS__)
#define fw_random_token(...) checked_token(__VA_ARGS__)
#define fw_secret_free_wrapper(...) checked_secret_finalizer(__VA_ARGS__)
#include "../lib/crypto/native_stubs.c"
#undef fw_secret_free_wrapper
#undef fw_random_token
#undef fw_secret_new
#undef fw_context_new
#undef fw_guard_clear
#undef caml_acquire_runtime_system
#undef caml_release_runtime_system

CAMLprim value test_fault_install_allocator(value late)
{
    void *prior = Bool_val(late) ? OPENSSL_malloc(1) : NULL;
    if (Bool_val(late) && prior == NULL)
        abort();
    int installed = CRYPTO_set_mem_functions(upstream_malloc, upstream_realloc, upstream_free);
    OPENSSL_free(prior);
    return Val_bool(installed == 1);
}

CAMLprim value test_fault_arm(value chosen)
{
    int fault = Int_val(chosen);
    atomic_store(&selected, fault);
    atomic_store(&remaining, fault == openssl_rng ? 3 : 1);
    if (fault != none) {
        atomic_store(&injected, 0);
        atomic_store(&rng_calls, 0);
        atomic_store(&rng_return, -2);
        atomic_store(&guard_clears, 0);
        atomic_store(&context_frees, 0);
        atomic_store(&secret_frees, 0);
        atomic_store(&wiped_secrets, 0);
        atomic_store(&cleanup_wait, 0);
    }
    return Val_unit;
}

CAMLprim value test_fault_counts(value unit)
{
    CAMLparam1(unit);
    CAMLlocal1(report);
    report = caml_alloc_tuple(7);
    Store_field(report, 0, Val_int(atomic_load(&injected)));
    Store_field(report, 1, Val_int(atomic_load(&rng_calls)));
    Store_field(report, 2, Val_int(atomic_load(&rng_return)));
    Store_field(report, 3, Val_int(atomic_load(&guard_clears)));
    Store_field(report, 4, Val_int(atomic_load(&context_frees)));
    Store_field(report, 5, Val_int(atomic_load(&secret_frees)));
    Store_field(report, 6, Val_int(atomic_load(&wiped_secrets)));
    CAMLreturn(report);
}

CAMLprim value test_fault_cleanup_waiting(value unit)
{
    (void)unit;
    return Val_bool(atomic_load(&cleanup_wait) == 1);
}

CAMLprim value test_fault_finish_cleanup(value unit)
{
    (void)unit;
    atomic_store(&cleanup_wait, 2);
    return Val_unit;
}

CAMLprim value test_fault_transitions(value unit)
{
    CAMLparam1(unit);
    CAMLlocal1(report);
    report = caml_alloc_tuple(5);
    Store_field(report, 0, Val_int(releases));
    Store_field(report, 1, Val_int(acquires));
    Store_field(report, 2, Val_bool(pending_at_clear));
    Store_field(report, 3, Val_bool(lease_at_clear));
    Store_field(report, 4, Val_int(finalizers));
    CAMLreturn(report);
}

CAMLprim value test_fault_context_leases(value wrapper)
{
    /* The fixture keeps the open context rooted across both observations. */
    return Val_long(locked_lease_count(CONTROL(fw_context, wrapper)));
}

CAMLprim value test_fault_poll(value unit)
{
    CAMLparam1(unit);
    caml_process_pending_actions();
    CAMLreturn(Val_unit);
}
