#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <argon2.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>
#include <openssl/crypto.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { EXPECTED_WORKSPACE = 67108864 };
enum gate_state { IDLE, ARMED, ACTIVE, RELEASED, EXPIRED };
static atomic_int workspace_gate;
static atomic_int live_workspaces;
static atomic_int peak_workspaces;

static _Thread_local struct {
    bool observed;
    bool fail_workspace;
    bool workspace_cleared;
    bool password_cleared;
    unsigned allocations;
    unsigned frees;
    int result;
    void *workspace;
    void *password;
    size_t password_length;
    deallocate_fptr release;
} audit;

static bool all_bytes(const void *memory, size_t size, unsigned char byte)
{
    const unsigned char *bytes = memory;
    for (size_t index = 0; index < size; index++)
        if (bytes[index] != byte)
            return false;
    return true;
}

static void *probe_malloc(size_t size)
{
    if (size != EXPECTED_WORKSPACE)
        return malloc(size);
    if (audit.observed) {
        audit.allocations++;
        if (audit.fail_workspace)
            return NULL;
    }
    void *memory = malloc(size);
    audit.workspace = memory;
    if (memory != NULL) {
        int live = atomic_fetch_add(&live_workspaces, 1) + 1;
        int peak = atomic_load(&peak_workspaces);
        while (live > peak && !atomic_compare_exchange_weak(&peak_workspaces, &peak, live)) {}
    }
    int armed = ARMED;
    if (memory != NULL && (atomic_compare_exchange_strong(&workspace_gate, &armed, ACTIVE)
                           || armed == ACTIVE)) {
        const struct timespec tick = {.tv_nsec = 1000000};
        for (int i = 0; i < 5000 && atomic_load(&workspace_gate) == ACTIVE; i++)
            nanosleep(&tick, NULL);
        int active = ACTIVE;
        atomic_compare_exchange_strong(&workspace_gate, &active, EXPIRED);
    }
    return memory;
}

static void probe_free(void *memory)
{
    bool workspace = memory != NULL && memory == audit.workspace;
    if (workspace) {
        if (audit.observed) {
            audit.frees++;
            audit.workspace_cleared = all_bytes(memory, EXPECTED_WORKSPACE, 0);
        }
        audit.workspace = NULL;
    }
    if (audit.observed && memory == audit.password) {
        audit.password_cleared = all_bytes(memory, audit.password_length, 0);
        audit.password = NULL;
    }
    free(memory);
    if (workspace)
        atomic_fetch_sub(&live_workspaces, 1);
}

static void poison_before_release(uint8_t *memory, size_t size)
{
    /* Dirty memory again to isolate the wrapper's cleanse from upstream's. */
    memset(memory, 0xa5, size);
    audit.release(memory, size);
}

static int probe_argon2(argon2_context *context, argon2_type type)
{
    if (audit.observed) {
        audit.release = context->free_cbk;
        context->free_cbk = poison_before_release;
    }
    int result = argon2_ctx(context, type);
    audit.result = result;
    return result;
}

/* Test the same callbacks and native wrapper without exposing any hooks in
   the compiled library or changing the selected Argon2 provider. */
#define malloc probe_malloc
#define free probe_free
#define argon2_ctx probe_argon2
#define framework_crypto_loaded_argon2_artifact framework_crypto_test_argon2_artifact
#define framework_crypto_password_hash framework_crypto_test_password_hash
#define framework_crypto_password_verify framework_crypto_test_password_verify
#define framework_crypto_password_candidate_hash framework_crypto_test_password_candidate_hash
#define framework_crypto_password_candidate_verify framework_crypto_test_password_candidate_verify
#include "../lib/crypto/password_stubs.c"
#undef argon2_ctx
#undef free
#undef malloc

#ifndef FRAMEWORK_PASSWORD_STANDALONE
CAMLprim value framework_crypto_test_password_arm(value unit)
{
    (void)unit;
    atomic_store(&peak_workspaces, 0);
    atomic_store(&workspace_gate, ARMED);
    return Val_unit;
}

CAMLprim value framework_crypto_test_password_active(value unit)
{
    (void)unit;
    return Val_bool(atomic_load(&workspace_gate) == ACTIVE);
}

CAMLprim value framework_crypto_test_password_peak(value unit)
{
    (void)unit;
    return Val_int(atomic_load(&peak_workspaces));
}

CAMLprim value framework_crypto_test_password_release(value unit)
{
    (void)unit;
    atomic_store(&workspace_gate, RELEASED);
    return Val_unit;
}
#else
static void expect(bool condition, const char *reason)
{
    if (!condition) {
        fprintf(stderr, "FAIL %s\n", reason);
        exit(EXIT_FAILURE);
    }
}

static void read_bytes(void *destination, size_t size)
{
    expect(fread(destination, 1, size, stdin) == size, "complete vector input");
}

static void rfc_vector(void)
{
    uint8_t password[32], salt[16], secret[8], ad[12], tag[32], expected[32];
    read_bytes(password, sizeof(password));
    read_bytes(salt, sizeof(salt));
    read_bytes(secret, sizeof(secret));
    read_bytes(ad, sizeof(ad));
    read_bytes(expected, sizeof(expected));
    argon2_context context = {
        .out = tag, .outlen = sizeof(tag),
        .pwd = password, .pwdlen = sizeof(password),
        .salt = salt, .saltlen = sizeof(salt),
        .secret = secret, .secretlen = sizeof(secret),
        .ad = ad, .adlen = sizeof(ad),
        .m_cost = 32, .t_cost = 3, .lanes = 4, .threads = 1,
        .version = ARGON2_VERSION_13,
        .flags = ARGON2_FLAG_CLEAR_PASSWORD | ARGON2_FLAG_CLEAR_SECRET,
    };
    expect(argon2_ctx(&context, Argon2_id) == ARGON2_OK, "RFC 9106 provider result");
    expect(memcmp(tag, expected, sizeof(tag)) == 0, "RFC 9106 §5.3 expected tag");
    expect(all_bytes(password, sizeof(password), 0) && all_bytes(secret, sizeof(secret), 0),
           "RFC vector input and secret cleared");
    puts("PASS RFC 9106 §5.3 Argon2id tag");
}

static password_operation *new_operation(fw_guard *guard, const uint8_t password[32],
                                         const uint8_t salt[16])
{
    password_operation *operation = OPENSSL_zalloc(sizeof(*operation));
    expect(operation != NULL, "password state allocated");
    guard->extension = operation;
    guard->clear_extension = clear_password_operation;
    operation->password_capacity = 32;
    operation->password = malloc(operation->password_capacity);
    expect(operation->password != NULL, "native password allocated");
    memcpy(operation->password, password, operation->password_capacity);
    memcpy(operation->salt, salt, sizeof(operation->salt));
    audit.observed = true;
    audit.password = operation->password;
    audit.password_length = operation->password_capacity;
    return operation;
}

static void fixed_profile(uint32_t passes)
{
    uint8_t password[32], salt[16], expected[32];
    read_bytes(password, sizeof(password));
    read_bytes(salt, sizeof(salt));
    read_bytes(expected, sizeof(expected));
    fw_guard guard = {0};
    password_operation *operation = new_operation(&guard, password, salt);
    struct timespec begin, end;
    expect(clock_gettime(CLOCK_MONOTONIC, &begin) == 0, "profile start time");
    expect(derive_password(operation, passes), "fixed wrapper profile succeeded");
    expect(clock_gettime(CLOCK_MONOTONIC, &end) == 0, "profile end time");
    expect(memcmp(operation->tag, expected, sizeof(expected)) == 0, "independent fixed-profile tag");
    expect(audit.allocations == 1 && audit.frees == 1 && audit.workspace_cleared,
           "wrapper wiped its entire 64 MiB workspace before freeing it");
    expect(all_bytes(operation->password, sizeof(password), 0), "upstream early password wipe");
    memset(operation->password, 0xa5, sizeof(password));
    fw_guard_clear(&guard);
    expect(audit.password_cleared, "wrapper wiped original password capacity after upstream reset");
    double milliseconds = (end.tv_sec - begin.tv_sec) * 1000.0
        + (end.tv_nsec - begin.tv_nsec) / 1000000.0;
    printf("PASS fixed-profile tag, workspace and original-capacity wipe (%.1f ms with audit instrumentation)\n",
           milliseconds);
}

static void allocation_failure(void)
{
    uint8_t password[32], salt[16], marker;
    memset(password, 1, sizeof(password));
    memset(salt, 2, sizeof(salt));
    uint8_t *memory = &marker;
    expect(allocate_workspace(&memory, EXPECTED_WORKSPACE - 1) != 0 && memory == NULL,
           "unexpected workspace size returns a null pointer");

    fw_guard guard = {0};
    password_operation *operation = new_operation(&guard, password, salt);
    audit.fail_workspace = true;
    memory = &marker;
    expect(allocate_workspace(&memory, EXPECTED_WORKSPACE) != 0 && memory == NULL,
           "failed workspace allocation returns a null pointer");
    audit.allocations = 0;
    memset(operation->tag, 0xa5, sizeof(operation->tag));
    expect(!derive_password(operation, CURRENT_PASSES) && audit.result == ARGON2_MEMORY_ALLOCATION_ERROR,
           "Argon2 propagates forced workspace failure");
    expect(audit.allocations == 1 && audit.frees == 0, "one allocator refusal and no workspace free");
    expect(all_bytes(operation->password, sizeof(password), 1)
           && all_bytes(operation->tag, sizeof(operation->tag), 0xa5),
           "upstream failure left input and output unchanged");
    fw_guard_clear(&guard);
    expect(audit.password_cleared, "wrapper wiped the original password on allocator failure");
    puts("PASS wrapper cleanup after Argon2 allocator failure (-22)");
}

int main(int argc, char **argv)
{
    expect(argc == 2, "test case argument");
    if (strcmp(argv[1], "rfc") == 0)
        rfc_vector();
    else if (strcmp(argv[1], "fixed") == 0)
        fixed_profile(CURRENT_PASSES);
    else if (strcmp(argv[1], "candidate") == 0)
        fixed_profile(CANDIDATE_PASSES);
    else if (strcmp(argv[1], "failure") == 0)
        allocation_failure();
    else
        expect(false, "unknown test case");
    return EXIT_SUCCESS;
}
#endif
