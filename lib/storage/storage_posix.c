#define _GNU_SOURCE
#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>
#include <caml/unixsupport.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <sys/random.h>
#include <unistd.h>
#if defined(__linux__)
#include <linux/fs.h>
#include <sys/syscall.h>
/* The C library's function where it has one. The reference is weak, so that an older library still links. */
extern int renameat2(int, const char *, int, const char *, unsigned int) __attribute__((weak));
#endif

/* Copy single components to the C stack before releasing the runtime lock. */
static void copy_segment(char out[256], value name)
{
    const char *path = String_val(name);
    mlsize_t len = caml_string_length(name);
    if (len == 0 || len > 255 || memchr(path, '\0', len) ||
        memchr(path, '/', len) || !strcmp(path, ".") || !strcmp(path, ".."))
        caml_invalid_argument("storage path component");
    memcpy(out, path, len + 1);
}

/* A signal can interrupt an open or a synchronization, and it is tried again. Should an interrupted open have made the
   staging file, then the second try finds it: the write is refused, and the file stays like one that a crash left. */
static int open_at(int directory, const char *path, int flags)
{
    int fd;
    do { fd = openat(directory, path, flags, 0600); } while (fd == -1 && errno == EINTR);
    return fd;
}

static value open_component(value directory, value name, int flags, const char *operation)
{
    int dir = Int_val(directory);
    char path[256];
    copy_segment(path, name);
    caml_enter_blocking_section();
    int fd = open_at(dir, path, flags);
    int error = errno;
    caml_leave_blocking_section();
    if (fd == -1) caml_unix_error(error, operation, Nothing);
    return Val_int(fd);
}

CAMLprim value framework_storage_open_directory(value directory, value name)
{
    return open_component(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC,
                          "storage directory");
}

/* The look only keeps other kinds from being opened. The name can stand for something else by the time of the opening,
   and nothing is compared: what counts is what inspect_object finds on the descriptor. */
static int open_regular(int dir, const char *path)
{
    struct stat named;
    if (fstatat(dir, path, &named, AT_SYMLINK_NOFOLLOW) == -1) return -1;
    if (!S_ISREG(named.st_mode)) {
        errno = EACCES;
        return -1;
    }
    /* O_NONBLOCK prevents an intervening FIFO substitution from waiting. */
    int fd = open_at(dir, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);
    if (fd == -1 && errno == EOPNOTSUPP) errno = EACCES;  /* macOS: an intervening socket. Linux gives ENXIO. */
    return fd;
}

CAMLprim value framework_storage_open_reader(value directory, value name)
{
    int dir = Int_val(directory);
    char path[256];
    copy_segment(path, name);
    caml_enter_blocking_section();
    int fd = open_regular(dir, path);
    int error = errno;
    caml_leave_blocking_section();
    if (fd == -1) caml_unix_error(error, "storage reader", Nothing);
    return Val_int(fd);
}

/* The type [seen] of storage_engine.ml, for an object that may be read; anything else is EACCES. An error of fstat is EIO
   whatever its number, because the object is open and the error says nothing about its name. No link is left when the
   object was replaced or removed after it was opened. The time of the last status change is not reported, because
   replace, move and remove change it. */
CAMLprim value framework_storage_inspect_object(value descriptor)
{
    CAMLparam0();
    CAMLlocal3(seen, bytes, seconds);
    int fd = Int_val(descriptor);
    struct stat object;
    caml_enter_blocking_section();
    int result = fstat(fd, &object);
    int error = EIO;
    uid_t owner = geteuid();
    caml_leave_blocking_section();
    if (result == 0 && (!S_ISREG(object.st_mode) || object.st_nlink > 1 || object.st_uid != owner ||
                        (object.st_mode & 0077) || !(object.st_mode & S_IRUSR))) {
        result = -1;
        error = EACCES;
    }
    if (result == -1) caml_unix_error(error, "storage object", Nothing);
#if defined(__APPLE__)
    struct timespec modified = object.st_mtimespec;
#else
    struct timespec modified = object.st_mtim;
#endif
    bytes = caml_copy_int64(object.st_size);
    seconds = caml_copy_int64(modified.tv_sec);
    seen = caml_alloc_tuple(3);
    Store_field(seen, 0, bytes);
    Store_field(seen, 1, seconds);
    Store_field(seen, 2, Val_long(modified.tv_nsec));
    CAMLreturn(seen);
}

CAMLprim value framework_storage_open_temporary(value directory, value name)
{
    return open_component(directory, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC,
                          "storage staging");
}

/* 128 random bits, so that no name that a crash has left is met again. There is no weaker source. */
CAMLprim value framework_storage_staging_name(value unit)
{
    static const char prefix[] = ".fw-store-", digits[] = "0123456789abcdef";
    unsigned char bytes[16];
    char name[sizeof prefix + 2 * sizeof bytes];
    (void)unit;
    caml_enter_blocking_section();
    int result = getentropy(bytes, sizeof bytes);
    int error = errno;
    caml_leave_blocking_section();
    if (result == -1) caml_unix_error(error, "storage staging name", Nothing);
    memcpy(name, prefix, sizeof prefix);
    char *end = name + sizeof prefix - 1;
    for (size_t i = 0; i < sizeof bytes; i++) {
        *end++ = digits[bytes[i] >> 4];
        *end++ = digits[bytes[i] & 15];
    }
    *end = '\0';
    return caml_copy_string(name);
}

/* For files and directories. On macOS fsync leaves the bytes in the cache of the drive, and F_FULLFSYNC does not. Only
   an error that says that the file system does not support it leads to fsync; any other one is a failure. */
static int synchronize(int fd)
{
    int result;
#if defined(__APPLE__)
    do { result = fcntl(fd, F_FULLFSYNC); } while (result == -1 && errno == EINTR);
    if (result != -1 || (errno != ENOTSUP && errno != EOPNOTSUPP && errno != ENOTTY)) return result;
#endif
    do { result = fsync(fd); } while (result == -1 && errno == EINTR);
    return result;
}

CAMLprim value framework_storage_synchronize(value descriptor)
{
    int fd = Int_val(descriptor);
    caml_enter_blocking_section();
    int result = synchronize(fd);
    int error = errno;
    caml_leave_blocking_section();
    if (result == -1) caml_unix_error(error, "storage synchronization", Nothing);
    return Val_unit;
}

/* The one rule for each system call that makes or ends a name (rename, unlink). Such a call can report an error although
   it took place. These errors surely mean that nothing changed, and nothing else does. */
static int nothing_changed(int error)
{
    switch (error) {
    case EEXIST: case ENOENT: case ENOTDIR: case EISDIR: case ENOTEMPTY: case EXDEV: case EACCES: case EPERM:
    case EROFS: case ENOSPC: case EDQUOT: case EMLINK: case ENAMETOOLONG: case ELOOP: case EINVAL: case ENOSYS:
    case ENOTSUP: case EBUSY: case ENOMEM: case EBADF: case EFAULT:
#if EOPNOTSUPP != ENOTSUP
    case EOPNOTSUPP:
#endif
        return 1;
    default:
        return 0;
    }
}

/* The type [change] of storage_engine.ml. */
enum { CHANGED, UNCLEAR };

/* The end of an operation on a name. [reached] says whether [error] is that of the call that changes the name; an error
   of a step before it changed nothing. A refusal is an exception. */
static value change_of(int failed, int reached, int error, const char *operation)
{
    if (!failed) return Val_int(CHANGED);
    if (reached && !nothing_changed(error)) return Val_int(UNCLEAR);
    caml_unix_error(error, operation, Nothing);
}

CAMLprim value framework_storage_publish(value directory, value temporary, value destination)
{
    int dir = Int_val(directory);
    char source[256], target[256];
    copy_segment(source, temporary);
    copy_segment(target, destination);
    caml_enter_blocking_section();
#if defined(__APPLE__)
    int result = renameatx_np(dir, source, dir, target, RENAME_EXCL);
#elif defined(__linux__) && defined(SYS_renameat2)
    long result = renameat2 ? renameat2(dir, source, dir, target, RENAME_NOREPLACE)
                            : syscall(SYS_renameat2, dir, source, dir, target, RENAME_NOREPLACE);
#else
#error "framework-storage requires an exclusive atomic rename primitive"
#endif
    int error = errno;
    caml_leave_blocking_section();
    return change_of(result == -1, 1, error, "storage publication");
}

CAMLprim value framework_storage_unlink_temporary(value directory, value name)
{
    int dir = Int_val(directory);
    char path[256];
    copy_segment(path, name);
    caml_enter_blocking_section();
    int result = unlinkat(dir, path, 0);
    int error = errno;
    caml_leave_blocking_section();
    if (result == -1) caml_unix_error(error, "storage staging cleanup", Nothing);
    return Val_unit;
}

/* Each lock uses a fresh open-file description, including within one process.
   Framework writers publish exclusively. The lock serializes the only managed
   operation that can remove an occupied name, from validation through unlink. [reached] is set when it comes to the
   unlink. */
static int unlink_regular(int directory, const char *path, int *reached)
{
    int lock = open_at(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (lock == -1) return -1;
    int result = -1;
    struct stat parent, object;
    if (flock(lock, LOCK_EX | LOCK_NB) == 0 && fstat(lock, &parent) == 0 &&
        fstatat(lock, path, &object, AT_SYMLINK_NOFOLLOW) == 0) {
        uid_t owner = geteuid();
        if (parent.st_uid != owner || (parent.st_mode & 0077) ||
            !S_ISREG(object.st_mode) || object.st_nlink != 1 ||
            object.st_uid != owner || (object.st_mode & 0077)) {
            errno = EACCES;
        } else {
            *reached = 1;
            result = unlinkat(lock, path, 0);
        }
    }
    int error = errno;
    close(lock);
    errno = error;
    return result;
}

CAMLprim value framework_storage_unlink_object(value directory, value name)
{
    int dir = Int_val(directory);
    char path[256];
    copy_segment(path, name);
    caml_enter_blocking_section();
    int reached = 0;
    int result = unlink_regular(dir, path, &reached);
    int error = errno;
    caml_leave_blocking_section();
    return change_of(result == -1, reached, error, "storage deletion");
}
