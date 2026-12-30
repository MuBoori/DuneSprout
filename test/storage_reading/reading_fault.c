/* Test-only interposer for one read of the object "object". It writes "look" and "open" to FW_TEST_READING_LOG for each
   look at that name and each opening of it, and gives its bytes five at a time. The opening must not
   leave the descriptor to a child or take a terminal. FW_TEST_READING_MOMENT says when it does
   FW_TEST_READING_ACTION, once, in FW_TEST_READING_DIRECTORY: after the "look", after the "open", after the first
   "read", or at the "end", after the read that found no more bytes. So a change falls into each gap every time, and
   the log gets a line with the action when it is done. Four other moments are faults: the first "inspection" of the open
   object or each read is a "failure" with the error in the action, the reads end "early" after the first
   one, or the process has another "user" once the object is open. */
#define _GNU_SOURCE
#undef _FILE_OFFSET_BITS  /* The hooks need openat and openat64 to be two names. */
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__APPLE__)
/* dyld leaves the original symbols callable from the interposing image. */
#define REAL(name) name
#define MODIFIED st_mtimespec
#else
#define MODIFIED st_mtim
static void *next(const char *name)
{
    void *found = dlsym(RTLD_NEXT, name);
    if (!found) _exit(125);
    return found;
}
#define REAL(name) ((__typeof__(&name))next(#name))
#endif

#define CHECK(condition) do { if (!(condition)) { perror("reading_fault: " #condition); _exit(125); } } while (0)

static const char *setting(const char *name)
{
    const char *value = getenv(name);
    CHECK(value);
    return value;
}

static void note(const char *line)
{
    int log = REAL(open)(setting("FW_TEST_READING_LOG"), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600);
    CHECK(log != -1 && REAL(write)(log, line, strlen(line)) == (ssize_t)strlen(line));
    close(log);
}

/* Changes the object in place, and then sets its modification time to the old one and [seconds] and [nanoseconds]. */
static void in_place(int dir, const char *action, long seconds, long nanoseconds)
{
    struct stat old;
    int fd = REAL(openat)(dir, "object", O_WRONLY | O_CLOEXEC);
    CHECK(fd != -1 && REAL(fstat)(fd, &old) == 0);
    if (strcmp(action, "grow") == 0) CHECK(pwrite(fd, "+", 1, old.st_size) == 1);
    else if (strcmp(action, "truncate") == 0) CHECK(ftruncate(fd, old.st_size - 1) == 0);
    else CHECK(pwrite(fd, "X", 1, old.st_size - 1) == 1);
    struct timespec times[2] = {old.MODIFIED, old.MODIFIED};
    times[1].tv_sec += seconds;
    times[1].tv_nsec += nanoseconds;
    CHECK(futimens(fd, times) == 0);
    close(fd);
}

static void act(const char *action)
{
    int dir = REAL(open)(setting("FW_TEST_READING_DIRECTORY"), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    CHECK(dir != -1);
    if (strcmp(action, "replace") == 0) {
        struct stat spare;
        CHECK(REAL(fstatat)(dir, "spare", &spare, AT_SYMLINK_NOFOLLOW) == 0);
        if (S_ISDIR(spare.st_mode)) CHECK(unlinkat(dir, "object", 0) == 0);
        CHECK(renameat(dir, "spare", dir, "object") == 0);
    } else if (strcmp(action, "move") == 0) CHECK(renameat(dir, "object", dir, "moved") == 0);
    else if (strcmp(action, "remove") == 0) CHECK(unlinkat(dir, "object", 0) == 0);
    else if (strcmp(action, "link") == 0) CHECK(linkat(dir, "object", dir, "second", 0) == 0);
    else if (strcmp(action, "share") == 0) CHECK(fchmodat(dir, "object", 0640, 0) == 0);
    else if (strcmp(action, "bar") == 0) CHECK(fchmodat(dir, "object", 0200, 0) == 0);
    else if (strcmp(action, "rewrite") == 0) in_place(dir, action, 0, 1);
    else if (strcmp(action, "rewrite-later") == 0) in_place(dir, action, 1, 0);
    else in_place(dir, action, 0, 0);  /* grow, truncate: only the size tells it */
    close(dir);
    note(action);
    note("\n");
}

static int object = -1, done;

static void reached(const char *moment)
{
    if (done || strcmp(setting("FW_TEST_READING_MOMENT"), moment) != 0) return;
    done = 1;
    int saved = errno;
    act(setting("FW_TEST_READING_ACTION"));
    errno = saved;
}

static int controlled_fstatat(int directory, const char *path, struct stat *found, int flags)
{
    int result = REAL(fstatat)(directory, path, found, flags);
    if (strcmp(path, "object") == 0) {
        note("look\n");
        reached("look");
    }
    return result;
}

static int controlled_openat(int directory, const char *path, int flags, int mode)
{
    if (strcmp(path, "object") == 0) CHECK((flags & O_CLOEXEC) && (flags & O_NOCTTY));
    int fd = REAL(openat)(directory, path, flags, mode);
    if (strcmp(path, "object") == 0) {
        int saved = errno;
        note("open\n");
        errno = saved;
        object = fd;
        reached("open");
    }
    return fd;
}

static int controlled_fstat(int fd, struct stat *found)
{
    if (object != -1 && fd == object && !done && strcmp(setting("FW_TEST_READING_MOMENT"), "inspection") == 0) {
        done = 1;
        errno = atoi(setting("FW_TEST_READING_ACTION"));
        return -1;
    }
    return REAL(fstat)(fd, found);
}

static ssize_t controlled_read(int fd, void *bytes, size_t size)
{
    if (object == -1 || fd != object) return REAL(read)(fd, bytes, size);
    const char *moment = setting("FW_TEST_READING_MOMENT");
    if (strcmp(moment, "failure") == 0) {
        errno = atoi(setting("FW_TEST_READING_ACTION"));
        return -1;
    }
    if (strcmp(moment, "early") == 0) {
        if (done) return 0;
        done = 1;
    }
    ssize_t count = REAL(read)(fd, bytes, size > 5 ? 5 : size);
    reached(count == 0 ? "end" : "read");
    return count;
}

static uid_t controlled_geteuid(void)
{
    uid_t user = REAL(geteuid)();
    return object != -1 && strcmp(setting("FW_TEST_READING_MOMENT"), "user") == 0 ? user + 1 : user;
}

#if defined(__APPLE__)
static int variadic_openat(int directory, const char *path, int flags, ...)
{
    va_list rest;
    va_start(rest, flags);
    int mode = flags & O_CREAT ? va_arg(rest, int) : 0;
    va_end(rest);
    return controlled_openat(directory, path, flags, mode);
}

__attribute__((used)) static const struct {
    const void *replacement;
    const void *original;
} hooks[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void *)&controlled_fstatat, (const void *)&fstatat},
    {(const void *)&controlled_fstat, (const void *)&fstat},
    {(const void *)&variadic_openat, (const void *)&openat},
    {(const void *)&controlled_read, (const void *)&read},
    {(const void *)&controlled_geteuid, (const void *)&geteuid}
};
#else
ssize_t read(int fd, void *bytes, size_t size) { return controlled_read(fd, bytes, size); }
uid_t geteuid(void) { return controlled_geteuid(); }
int fstat(int fd, struct stat *found) { return controlled_fstat(fd, found); }
int fstatat(int directory, const char *path, struct stat *found, int flags)
{
    return controlled_fstatat(directory, path, found, flags);
}

#define MODE(flags) \
    va_list rest; \
    va_start(rest, flags); \
    int mode = flags & O_CREAT ? va_arg(rest, int) : 0; \
    va_end(rest)
int openat(int directory, const char *path, int flags, ...)
{
    MODE(flags);
    return controlled_openat(directory, path, flags, mode);
}
#if defined(__GLIBC__)
/* The names that _FILE_OFFSET_BITS=64 and _FORTIFY_SOURCE give to the same calls. */
int fstatat64(int directory, const char *path, struct stat64 *found, int flags)
{
    _Static_assert(sizeof(struct stat64) == sizeof(struct stat), "struct stat");
    return controlled_fstatat(directory, path, (struct stat *)found, flags);
}
int fstat64(int fd, struct stat64 *found) { return controlled_fstat(fd, (struct stat *)found); }
ssize_t __read_chk(int fd, void *bytes, size_t size, size_t room);
ssize_t __read_chk(int fd, void *bytes, size_t size, size_t room)
{
    if (size > room) abort();
    return controlled_read(fd, bytes, size);
}
int openat64(int directory, const char *path, int flags, ...)
{
    MODE(flags);
    return controlled_openat(directory, path, flags, mode);
}
#endif
#endif
