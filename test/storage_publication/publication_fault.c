/* Test-only interposer. FW_TEST_PUBLICATION_MODE names the one fault, and FW_TEST_PUBLICATION_LOG gets a line for each
   call that it sees. FW_TEST_PUBLICATION_ERROR is the error of the fault (EIO). FW_TEST_PUBLICATION_DIRECTORY is the
   directory of the object. It acts only on directories and regular files. */
#define _GNU_SOURCE
#undef _FILE_OFFSET_BITS  /* The hooks need open and open64 to be two names. */
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__APPLE__)
/* dyld leaves the original symbols callable from the interposing image. */
#define REAL(name) name
#else
#include <linux/fs.h>
#include <sys/syscall.h>
static void *next(const char *name)
{
    void *found = dlsym(RTLD_NEXT, name);
    if (!found) _exit(125);
    return found;
}
#define REAL(name) ((__typeof__(&name))next(#name))
#endif

static atomic_int armed = 1;

static int mode_is(const char *name)
{
    const char *mode = getenv("FW_TEST_PUBLICATION_MODE");
    return mode && strcmp(mode, name) == 0;
}

static int once(const char *name)
{
    return mode_is(name) && atomic_exchange(&armed, 0);
}

static int fails(void)
{
    const char *number = getenv("FW_TEST_PUBLICATION_ERROR");
    errno = number ? atoi(number) : EIO;
    return -1;
}

static atomic_int writing;  /* Writes that follow each other give one line. */

static void note(const char *what, const char *which)
{
    int saved = errno;
    atomic_store(&writing, 0);
    char line[64];
    const char *path = getenv("FW_TEST_PUBLICATION_LOG");
    if (!path) return;
    int log = REAL(open)(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    int length = snprintf(line, sizeof line, "%s %s\n", what, which);
    if (log == -1 || REAL(write)(log, line, (size_t)length) != length) _exit(125);
    close(log);
    errno = saved;
}

/* In mode "interrupt" each of these calls fails with EINTR the first time and is made the second time. */
enum { OPENING, READING, WRITING, SYNCHRONIZING, KINDS };
static atomic_uint calls[KINDS];

static int interrupted(int kind)
{
    static const char *const names[KINDS] = {"open", "read", "write", "synchronize"};
    if (!mode_is("interrupt") || atomic_fetch_add(&calls[kind], 1) % 2) return 0;
    note("interrupted", names[kind]);
    errno = EINTR;
    return 1;
}

static void rendezvous(void)
{
    const char *ready_path = getenv("FW_TEST_PUBLICATION_READY");
    const char *release_path = getenv("FW_TEST_PUBLICATION_RELEASE");
    if (!ready_path || !release_path) _exit(125);
    int ready = REAL(open)(ready_path, O_WRONLY | O_CLOEXEC);
    int release = REAL(open)(release_path, O_RDONLY | O_CLOEXEC);
    char message = 'r';
    ssize_t count;
    if (ready == -1 || release == -1) _exit(125);
    do { count = REAL(write)(ready, &message, 1); } while (count == -1 && errno == EINTR);
    if (count != 1) _exit(125);
    do { count = REAL(read)(release, &message, 1); } while (count == -1 && errno == EINTR);
    if (count != 1 || message != 'g') _exit(125);
    close(release);
    close(ready);
}

static int matches_directory(int fd)
{
    struct stat directory, opened;
    const char *path = getenv("FW_TEST_PUBLICATION_DIRECTORY");
    return path && fstat(fd, &opened) == 0 && S_ISDIR(opened.st_mode) &&
        stat(path, &directory) == 0 && opened.st_dev == directory.st_dev &&
        opened.st_ino == directory.st_ino;
}

static mode_t kind(int fd)
{
    struct stat opened;
    int saved = errno;
    mode_t result = fstat(fd, &opened) == 0 ? opened.st_mode & S_IFMT : 0;
    errno = saved;
    return result;
}

static int regular(int fd)
{
    return kind(fd) == S_IFREG;
}

/* In mode "partial" a read or a write moves at most five bytes. */
static size_t part(size_t size)
{
    return mode_is("partial") && size > 5 ? 5 : size;
}

/* [how] is "full" for F_FULLFSYNC and "plain" for fsync. Returns 0 when the real call is to be made. Where
   FW_TEST_PUBLICATION_FULLFSYNC is set, F_FULLFSYNC always gives that error. */
static int synchronizing(int fd, const char *how)
{
    int directory = matches_directory(fd);
    const char *unsupported = getenv("FW_TEST_PUBLICATION_FULLFSYNC");
    if (!regular(fd) && kind(fd) != S_IFDIR) return 0;
    if (interrupted(SYNCHRONIZING)) return -1;
    note(how, directory ? "directory" : regular(fd) ? "file" : "another directory");
    if (unsupported && strcmp(how, "full") == 0) {
        errno = atoi(unsupported);
        return -1;
    }
    if (directory ? once("fail-sync") : regular(fd) && once("fail-file-sync")) return fails();
    if (directory && once("pause-sync")) rendezvous();
    return 0;
}

static int controlled_fsync(int fd)
{
    return synchronizing(fd, "plain") ? -1 : REAL(fsync)(fd);
}

static ssize_t controlled_read(int fd, void *bytes, size_t size)
{
    if (!regular(fd)) return REAL(read)(fd, bytes, size);
    return interrupted(READING) ? -1 : REAL(read)(fd, bytes, part(size));
}

static ssize_t controlled_write(int fd, const void *bytes, size_t size)
{
    if (!regular(fd)) return REAL(write)(fd, bytes, size);
    if (interrupted(WRITING)) return -1;
    if (!atomic_load(&writing)) note("write", "file");
    if (once("fail-write")) return fails();
    atomic_store(&writing, 1);
    return REAL(write)(fd, bytes, part(size));
}

static int controlled_open(const char *path, int flags, int mode)
{
    return strcmp(path, "/") == 0 && interrupted(OPENING) ? -1 : REAL(open)(path, flags, mode);
}

static int controlled_openat(int directory, const char *path, int flags, int mode)
{
    if (strcmp(path, ".") == 0 && once("fail-lock-open")) return fails();
    return interrupted(OPENING) ? -1 : REAL(openat)(directory, path, flags, mode);
}

static int controlled_flock(int fd, int operation)
{
    return once("fail-lock") ? fails() : REAL(flock)(fd, operation);
}

static int controlled_fstatat(int directory, const char *path, struct stat *found, int flags)
{
    return once("fail-look") ? fails() : REAL(fstatat)(directory, path, found, flags);
}

static const char staging[] = ".fw-store-";
static char expected[sizeof staging + 32];  /* The staging name with the 128 random bits that were given last. */

static int controlled_getentropy(void *bytes, size_t size)
{
    if (size == 16 && once("no-entropy")) return fails();
    int result = REAL(getentropy)(bytes, size);
    if (size == 16 && result == 0) {
        strcpy(expected, staging);
        for (int i = 0; i < 16; i++)
            snprintf(expected + strlen(expected), 3, "%02x", ((unsigned char *)bytes)[i]);
    }
    return result;
}

/* A mode "lost-..." makes the change and then reports an error, "failed-..." does not make it. */
static int controlled_unlinkat(int directory, const char *path, int flags)
{
    if (strncmp(path, staging, sizeof staging - 1) == 0) return REAL(unlinkat)(directory, path, flags);
    note("unlink", "object");
    if (once("failed-unlink")) return fails();
    int result = REAL(unlinkat)(directory, path, flags);
    return result == 0 && once("lost-unlink") ? fails() : result;
}

static int before_rename(int fromfd, const char *from, int tofd)
{
    note("exclusive", strcmp(from, expected) == 0 ? "rename" : "rename of a name that is not random");
    if (once("failed-rename")) return fails();
    if (fromfd == tofd && matches_directory(tofd) && once("pause-rename")) rendezvous();
    return 0;
}

static int after_rename(int result)
{
    return result == 0 && once("lost-rename") ? fails() : result;
}

#if defined(__APPLE__)
static int variadic_open(const char *path, int flags, ...)
{
    va_list rest;
    va_start(rest, flags);
    int mode = flags & O_CREAT ? va_arg(rest, int) : 0;
    va_end(rest);
    return controlled_open(path, flags, mode);
}

static int variadic_openat(int directory, const char *path, int flags, ...)
{
    va_list rest;
    va_start(rest, flags);
    int mode = flags & O_CREAT ? va_arg(rest, int) : 0;
    va_end(rest);
    return controlled_openat(directory, path, flags, mode);
}

static int controlled_fcntl(int fd, int command, ...)
{
    va_list rest;
    va_start(rest, command);
    void *argument = va_arg(rest, void *);
    va_end(rest);
    if (command == F_FULLFSYNC && synchronizing(fd, "full")) return -1;
    return fcntl(fd, command, argument);
}

static int controlled_rename(int fromfd, const char *from, int tofd, const char *to, unsigned int flags)
{
    if (flags != RENAME_EXCL) return renameatx_np(fromfd, from, tofd, to, flags);
    return before_rename(fromfd, from, tofd) ? -1 : after_rename(renameatx_np(fromfd, from, tofd, to, flags));
}

__attribute__((used)) static const struct {
    const void *replacement;
    const void *original;
} hooks[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void *)&controlled_fsync, (const void *)&fsync},
    {(const void *)&controlled_fcntl, (const void *)&fcntl},
    {(const void *)&controlled_read, (const void *)&read},
    {(const void *)&controlled_write, (const void *)&write},
    {(const void *)&variadic_open, (const void *)&open},
    {(const void *)&variadic_openat, (const void *)&openat},
    {(const void *)&controlled_flock, (const void *)&flock},
    {(const void *)&controlled_fstatat, (const void *)&fstatat},
    {(const void *)&controlled_unlinkat, (const void *)&unlinkat},
    {(const void *)&controlled_getentropy, (const void *)&getentropy},
    {(const void *)&controlled_rename, (const void *)&renameatx_np}
};
#else
int fsync(int fd) { return controlled_fsync(fd); }
ssize_t read(int fd, void *bytes, size_t size) { return controlled_read(fd, bytes, size); }
ssize_t write(int fd, const void *bytes, size_t size) { return controlled_write(fd, bytes, size); }
int flock(int fd, int operation) { return controlled_flock(fd, operation); }
int fstatat(int directory, const char *path, struct stat *found, int flags)
{
    return controlled_fstatat(directory, path, found, flags);
}
int unlinkat(int directory, const char *path, int flags) { return controlled_unlinkat(directory, path, flags); }
int getentropy(void *bytes, size_t size) { return controlled_getentropy(bytes, size); }

#define MODE(flags) \
    va_list rest; \
    va_start(rest, flags); \
    int mode = flags & O_CREAT ? va_arg(rest, int) : 0; \
    va_end(rest)
int open(const char *path, int flags, ...) { MODE(flags); return controlled_open(path, flags, mode); }
int openat(int directory, const char *path, int flags, ...)
{
    MODE(flags);
    return controlled_openat(directory, path, flags, mode);
}
#if defined(__GLIBC__)
/* The names that _FILE_OFFSET_BITS=64 and _FORTIFY_SOURCE give to the same calls. On 64-bit systems both kinds of
   struct stat are equal. */
int fstatat64(int directory, const char *path, struct stat64 *found, int flags)
{
    _Static_assert(sizeof(struct stat64) == sizeof(struct stat), "struct stat");
    return controlled_fstatat(directory, path, (struct stat *)found, flags);
}
ssize_t __read_chk(int fd, void *bytes, size_t size, size_t room);
ssize_t __read_chk(int fd, void *bytes, size_t size, size_t room)
{
    if (size > room) abort();
    return controlled_read(fd, bytes, size);
}
int open64(const char *path, int flags, ...) { MODE(flags); return controlled_open(path, flags, mode); }
int openat64(int directory, const char *path, int flags, ...)
{
    MODE(flags);
    return controlled_openat(directory, path, flags, mode);
}
#endif

/* Through the system call, so that it also works where the C library has no such function: the weak reference of the
   store finds this one. */
int renameat2(int fromfd, const char *from, int tofd, const char *to, unsigned int flags)
{
    if (flags == RENAME_NOREPLACE && before_rename(fromfd, from, tofd)) return -1;
    int result = (int)syscall(SYS_renameat2, fromfd, from, tofd, to, flags);
    return flags == RENAME_NOREPLACE ? after_rename(result) : result;
}
#endif
