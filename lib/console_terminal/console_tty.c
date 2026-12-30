#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

/* Accept one device entry below /dev, or one numeric devpts entry. */
static int device_name(const char *name) {
    if (strncmp(name, "/dev/", 5) != 0) return 0;
    name += 5;
    if (strncmp(name, "pts/", 4) == 0) {
        name += 4;
        return *name != '\0' && name[strspn(name, "0123456789")] == '\0';
    }
    return *name != '\0' &&
        name[strspn(name, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")] == '\0';
}

CAMLprim value framework_console_reopen_tty(value source) {
    CAMLparam1(source);
    CAMLlocal1(some);
    char name[256];
    if (ttyname_r(Int_val(source), name, sizeof(name)) != 0 || !device_name(name))
        CAMLreturn(Val_none);

    /* Allocate first so allocation failure cannot leave an owned fd behind. */
    some = caml_alloc_small(1, 0);
    Field(some, 0) = Val_unit;
    int fd = open(name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY | O_NOFOLLOW);
    if (fd < 0) CAMLreturn(Val_none);
    Field(some, 0) = Val_int(fd);
    CAMLreturn(some);
}
