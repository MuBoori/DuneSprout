#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#include "native_support.h"

#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum phase { waiting, active, released, timed_out };

struct gate {
    atomic_int phase;
    fw_guard operation;
};

#define POINTER(type, wrapper) (*((type **)Data_custom_val(wrapper)))

static void free_gate(value wrapper)
{
    struct gate *gate = POINTER(struct gate, wrapper);
    if (gate != NULL) {
        fw_guard_clear(&gate->operation);
        free(gate);
    }
}

static struct custom_operations gate_ops = {
    .identifier = "framework.crypto.test.gate",
    .finalize = free_gate,
};

CAMLprim value framework_crypto_test_gate_create(value unit)
{
    CAMLparam1(unit);
    CAMLlocal1(wrapper);
    wrapper = caml_alloc_custom_mem(&gate_ops, sizeof(struct gate *), sizeof(struct gate));
    POINTER(struct gate, wrapper) = NULL;
    struct gate *gate = calloc(1, sizeof(*gate));
    if (gate == NULL)
        caml_raise_out_of_memory();
    atomic_init(&gate->phase, waiting);
    POINTER(struct gate, wrapper) = gate;
    CAMLreturn(wrapper);
}

CAMLprim value framework_crypto_test_gate_active(value wrapper)
{
    return Val_bool(atomic_load(&POINTER(struct gate, wrapper)->phase) == active);
}

CAMLprim value framework_crypto_test_gate_release(value wrapper)
{
    atomic_store(&POINTER(struct gate, wrapper)->phase, released);
    return Val_unit;
}

static bool wait_for_owner(struct gate *gate)
{
    struct timespec deadline, now;
    if (clock_gettime(CLOCK_MONOTONIC, &deadline) != 0)
        return false;
    deadline.tv_sec += 5;
    int expected = waiting;
    if (!atomic_compare_exchange_strong(&gate->phase, &expected, active))
        return false;
    const struct timespec interval = { .tv_nsec = 1000000 };
    while (atomic_load(&gate->phase) == active) {
        if (clock_gettime(CLOCK_MONOTONIC, &now) != 0 ||
            now.tv_sec > deadline.tv_sec ||
            (now.tv_sec == deadline.tv_sec && now.tv_nsec >= deadline.tv_nsec)) {
            atomic_store(&gate->phase, timed_out);
            return false;
        }
        nanosleep(&interval, NULL);
    }
    return atomic_load(&gate->phase) == released;
}

CAMLprim value framework_crypto_test_digest(value gate_wrapper, value context, value secret)
{
    CAMLparam3(gate_wrapper, context, secret);
    struct gate *gate = POINTER(struct gate, gate_wrapper);
    fw_guard *guard = &gate->operation;
    static const char purpose[] = "runtime.test";
    if (!fw_guard_read_token(guard, POINTER(fw_context, context), POINTER(fw_secret, secret))) {
        fw_guard_clear(guard);
        CAMLreturn(Val_false);
    }
    memcpy(guard->purpose, purpose, sizeof(purpose) - 1);
    caml_release_runtime_system();
    /* Keep the real initialized EVP digest live, with the OCaml lock
       released, while the owner runs I/O and requests runtime shutdown. */
    bool ok = fw_digest_token_begin(guard, sizeof(purpose) - 1) &&
              wait_for_owner(gate) &&
              fw_digest_token_finish(guard);
    fw_guard_clear(guard);
    caml_acquire_runtime_system();
    CAMLreturn(Val_bool(ok));
}
