#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <time.h>
#include <sys/socket.h>
#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/mlvalues.h>

/* Use the same POSIX clock and epoch as the separately executed relay. */
CAMLprim value fw_wal_owner_monotonic_ns(value unit)
{
    const int64_t billion = INT64_C(1000000000);
    struct timespec now;
    (void)unit;
    if (clock_gettime(CLOCK_MONOTONIC, &now) || now.tv_sec < 0 ||
        (uint64_t)now.tv_sec >= (uint64_t)(INT64_MAX / billion))
        caml_failwith("physical WAL clock unavailable");
    return caml_copy_int64((int64_t)now.tv_sec * billion + now.tv_nsec);
}

CAMLprim value fw_wal_owner_is_stream(value descriptor)
{
    int type = 0;
    socklen_t length = sizeof(type);
    return Val_bool(getsockopt(Int_val(descriptor), SOL_SOCKET, SO_TYPE, &type, &length) == 0
                    && length == sizeof(type) && type == SOCK_STREAM);
}

/* The installed executable accepts only descriptors 0, 1 and 2 from its
 * caller. Eio does not close unrelated descriptors inherited without CLOEXEC. */
CAMLprim value fw_wal_owner_seal_ambient(value unit)
{
    (void)unit;
#ifdef __linux__
    const char *path = "/proc/self/fd";
#else
    const char *path = "/dev/fd";
#endif
    DIR *directory = opendir(path);
    if (!directory) return Val_false;
    int ok = 1;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(directory);
        if (!entry) {
            ok = errno == 0;
            break;
        }
        if (entry->d_name[0] < '0' || entry->d_name[0] > '9') continue;
        char *end;
        long fd = strtol(entry->d_name, &end, 10);
        if (*end || fd < 3 || fd > INT_MAX || fd == dirfd(directory)) continue;
        int flags = fcntl((int)fd, F_GETFD);
        if (flags < 0 || fcntl((int)fd, F_SETFD, flags | FD_CLOEXEC) < 0) {
            ok = 0;
            break;
        }
    }
    if (closedir(directory) != 0) ok = 0;
    return Val_bool(ok);
}
