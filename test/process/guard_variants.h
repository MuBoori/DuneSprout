/* Forced into the test builds of guard.c with -include. Never installed.
 * The first line is the one guard.c starts with. */
#if defined(__linux__)
#define _GNU_SOURCE
#else
#define _DARWIN_C_SOURCE
#endif
#include <errno.h>
#include <signal.h>
#include <sys/select.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#if defined(FW_GUARD_UNKILLABLE)
/* A tree that SIGKILL does not end, like one in uninterruptible sleep. */
static int fw_kill(pid_t pid, int number) { return number == SIGKILL ? 0 : kill(pid, number); }
#define kill fw_kill
#elif defined(FW_GUARD_LATE)
/* The child is slow right after the fork, before its parent-death signal. */
static pid_t fw_fork(void)
{
    const struct timespec late = {1, 0};
    pid_t pid = fork();
    if (pid == 0) (void)nanosleep(&late, NULL);
    return pid;
}
#define fork fw_fork
#elif defined(FW_GUARD_UNWATCHED)
/* waitid fails for "any child" from the second time on: while the program
 * runs, the guard can no longer watch its children. */
static int fw_waitid(idtype_t type, id_t id, siginfo_t *info, int options)
{
    static int calls;
    if (type == P_ALL && ++calls > 1) {
        errno = EINVAL;
        return -1;
    }
    return waitid(type, id, info, options);
}
#define waitid fw_waitid
#elif defined(FW_GUARD_DROWSY)
/* Slow where the order of the cleanup's steps matters: after it has signalled
 * a group, whose members have then ended, and before it looks at the first
 * process that is not the program, so that this process of a fork chain has
 * ended since it was listed. Once only: a chain leaves some hundred dead
 * processes behind in that time. */
static int fw_waitid(idtype_t type, id_t id, siginfo_t *info, int options)
{
    const struct timespec time = {0, 5000000};
    static id_t program;
    static int dozed;
    if (type == P_PID && !program) program = id;
    if (type == P_PID && id != program && !dozed++) (void)nanosleep(&time, NULL);
    return waitid(type, id, info, options);
}
static int fw_kill(pid_t pid, int number)
{
    const struct timespec time = {0, 50000000};
    int result = kill(pid, number);
    if (pid < 0 && number == SIGKILL) (void)nanosleep(&time, NULL);
    return result;
}
#define waitid fw_waitid
#define kill fw_kill
#elif defined(FW_GUARD_SLEEPY)
/* Slow just before it sleeps. */
static int fw_pselect(int count, fd_set *readable, fd_set *writable, fd_set *failed, const struct timespec *time,
                      const sigset_t *mask)
{
    const struct timespec before = {0, 300000000};
    (void)nanosleep(&before, NULL);
    return pselect(count, readable, writable, failed, time, mask);
}
#define pselect fw_pselect
#elif defined(FW_GUARD_HALTING)
/* Stands still for 3 s in the cleanup's first look at the other children, the
 * second time after the program has ended: the first is [others_left]. */
static void fw_halt(void)
{
    const struct timespec time = {3, 0};
    static int looks;
    if (++looks == 2) (void)nanosleep(&time, NULL);
}
#if defined(__linux__)
static int fw_waitid(idtype_t type, id_t id, siginfo_t *info, int options)
{
    static id_t program;
    if (type == P_PID && !program) program = id;
    if (type == P_PID && id != program) fw_halt();
    return waitid(type, id, info, options);
}
#define waitid fw_waitid
#else
static int fw_kill(pid_t pid, int number)
{
    if (pid < 0 && number == 0) fw_halt();
    return kill(pid, number);
}
#define kill fw_kill
#endif
#elif defined(FW_GUARD_RESTING)
/* Stands still for 3 s right after the cleanup's first signal to the program's
 * group. Every cleanup sends it, on both systems and whether or not there are
 * other children. */
static int fw_kill(pid_t pid, int number)
{
    const struct timespec time = {3, 0};
    static int rested;
    int result = kill(pid, number);
    if (pid < 0 && number == SIGKILL && !rested++) (void)nanosleep(&time, NULL);
    return result;
}
#define kill fw_kill
#elif defined(FW_GUARD_UNADOPTED) || defined(FW_GUARD_UNLISTED)
/* A kernel without child subreapers, and one without lists of children. Linux
 * only: elsewhere these are the guard itself. The headers come first, because
 * the macros would change their declarations. */
#if defined(__linux__)
#include <fcntl.h>
#include <sys/prctl.h>
#if defined(FW_GUARD_UNADOPTED)
#define prctl(option, ...) ((option) == PR_SET_CHILD_SUBREAPER ? -1 : prctl(option, __VA_ARGS__))
#else
/* The guard opens nothing but that list. */
static int fw_open(const char *path, int flags)
{
    (void)path;
    (void)flags;
    errno = ENOENT;
    return -1;
}
#define open fw_open
#endif
#endif
#else
#error "choose a variant"
#endif
