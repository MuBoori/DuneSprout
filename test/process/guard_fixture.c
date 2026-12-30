/* The programs that the tests of the process guard and of the run engine start
 * (outbound-02 Tasks 3 and 5).
 * Test-only, never installed. argv: MODE TAG [PARAMETER...]; TAG is unique to
 * one run, so that a sweep over all processes finds every survivor of it.
 *
 * Whatever the guard does, each process here ends by itself: it has an alarm
 * for a deadline that the whole tree shares, and a tree starts at most
 * [process_limit] processes. The exceptions are the modes that stop
 * themselves: an alarm does not end a stopped process, so test_guard.py does. */
#if defined(__linux__)
#define _GNU_SOURCE
#else
#define _DARWIN_C_SOURCE
#endif
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/prctl.h>
#else
#include <libproc.h>
#endif

enum { lifetime = 12, process_limit = 20000 };

struct shared {
    time_t deadline;
    int processes, limit, refused;
};
static struct shared *shared;

static _Noreturn void die(const char *what)
{
    fprintf(stderr, "fixture: %s: %s\n", what, strerror(errno));
    _exit(120);
}

static time_t seconds(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) die("clock");
    return now.tv_sec;
}

/* An alarm is not inherited by a child. */
static void arm(void)
{
    time_t left = shared->deadline - seconds();
    if (left <= 0) _exit(121);
    if (signal(SIGALRM, SIG_DFL) == SIG_ERR) _exit(121);
    sigset_t set;
    if (sigemptyset(&set) || sigaddset(&set, SIGALRM) || sigprocmask(SIG_UNBLOCK, &set, NULL)) _exit(121);
    (void)alarm((unsigned)left);
}

/* fork with the process bound; the child is armed. */
static pid_t start(void)
{
    if (__atomic_add_fetch(&shared->processes, 1, __ATOMIC_SEQ_CST) > shared->limit) return -1;
    pid_t pid = fork();
    if (pid == 0) arm();
    if (pid < 0) __atomic_add_fetch(&shared->refused, 1, __ATOMIC_SEQ_CST);
    return pid;
}

static void own_start(char *out, size_t size)
{
#if defined(__linux__)
    char stat[1024];
    FILE *file = fopen("/proc/self/stat", "r");
    if (!file || !fgets(stat, sizeof(stat), file)) die("stat");
    fclose(file);
    /* Field 22, counted after the name, which may hold spaces. */
    char *at = strrchr(stat, ')');
    for (int field = 2; at && field < 22; ++field) at = strchr(at + 1, ' ');
    if (!at) die("stat");
    snprintf(out, size, "%llu", strtoull(at + 1, NULL, 10));
#else
    struct proc_bsdinfo info;
    if (proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) die("proc_pidinfo");
    snprintf(out, size, "%llu.%llu", (unsigned long long)info.pbi_start_tvsec, (unsigned long long)info.pbi_start_tvusec);
#endif
}

/* One line on standard error: this process's identity. */
static void mark(const char *role)
{
    char started[64], line[160];
    own_start(started, sizeof(started));
    int n = snprintf(line, sizeof(line), "mark %s %ld %s\n", role, (long)getpid(), started);
    if (write(STDERR_FILENO, line, (size_t)n) != n) die("mark");
}

static _Noreturn void wait_for_end(void)
{
    for (;;) (void)pause();
}

static _Noreturn void linger(const char *role)
{
    mark(role);
    wait_for_end();
}

/* --- What the program sees --- */

static int echo(int argc, char **argv)
{
    for (int i = 0; i < argc; ++i) {
        uint32_t size = (uint32_t)strlen(argv[i]);
        unsigned char prefix[4] = {(unsigned char)(size >> 24), (unsigned char)(size >> 16),
                                   (unsigned char)(size >> 8), (unsigned char)size};
        fwrite(prefix, 1, 4, stdout);
        fwrite(argv[i], 1, size, stdout);
    }
    return fflush(stdout) ? 120 : 0;
}

/* When this program began, in milliseconds of the wall clock. */
static int began(const struct timespec *at)
{
    printf("%lld.%06ld", (long long)at->tv_sec * 1000 + at->tv_nsec / 1000000, at->tv_nsec % 1000000);
    return fflush(stdout) ? 120 : 0;
}

static int environment(char **entries)
{
    for (; *entries; ++entries) fwrite(*entries, 1, strlen(*entries) + 1, stdout);
    return fflush(stdout) ? 120 : 0;
}

/* By number, not from a directory, so that the guard's own way of listing is
 * not trusted twice. */
static int open_descriptors(void)
{
    char out[4096];
    size_t used = 0;
    for (int fd = 0; fd < 70000 && used < sizeof(out) - 16; ++fd)
        if (fcntl(fd, F_GETFD) >= 0) used += (size_t)snprintf(out + used, sizeof(out) - used, "%d ", fd);
    return write(STDOUT_FILENO, out, used) == (ssize_t)used ? 0 : 120;
}

static void show_limit(const char *name, int resource)
{
    struct rlimit value;
    if (getrlimit(resource, &value)) die(name);
    printf("%s %llu %llu\n", name, (unsigned long long)value.rlim_cur, (unsigned long long)value.rlim_max);
}

static int state(void)
{
    char here[4096];
    struct stat info;
    sigset_t blocked;
    if (sigprocmask(SIG_BLOCK, NULL, &blocked)) die("mask");
    printf("blocked");
    for (int i = 1; i < NSIG; ++i)
        if (i != SIGALRM && sigismember(&blocked, i) == 1) printf(" %d", i);
    printf("\nhandled");
    for (int i = 1; i < NSIG; ++i) {
        struct sigaction action;
        if (sigaction(i, NULL, &action) == 0 && action.sa_handler != SIG_DFL) printf(" %d", i);
    }
    printf("\nsession %d\ngroup %d\n", getsid(0) == getpid(), getpgrp() == getpid());
    int terminal = open("/dev/tty", O_RDWR);
    printf("terminal %d\n", terminal >= 0);
    mode_t mask = umask(0);
    if (!getcwd(here, sizeof(here)) || stat(".", &info)) die("directory");
    printf("umask %o\ndirectory %s\nmode %o\n", (unsigned)mask, here, (unsigned)info.st_mode & 07777);
    show_limit("cpu", RLIMIT_CPU);
    show_limit("file", RLIMIT_FSIZE);
    show_limit("files", RLIMIT_NOFILE);
    show_limit("core", RLIMIT_CORE);
#if defined(__linux__)
    int parent_death = 0;
    show_limit("address", RLIMIT_AS);
    if (prctl(PR_GET_PDEATHSIG, &parent_death, 0UL, 0UL, 0UL)) die("pdeathsig");
    printf("no_new_privs %d\nparent_death %d\n", prctl(PR_GET_NO_NEW_PRIVS, 0UL, 0UL, 0UL, 0UL), parent_death);
#endif
    return fflush(stdout) ? 120 : 0;
}

/* --- Limits --- */

static _Noreturn void use_cpu(void)
{
    volatile unsigned long counter = 0;
    for (;;) ++counter;
}

/* Writes to a file until refused; the signal of the limit ends the program. */
static int use_file(const char *path)
{
    char block[1024];
    memset(block, 'x', sizeof(block));
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) die("open");
    for (int i = 0; i < 4096; ++i)
        if (write(fd, block, sizeof(block)) < 0) die("write");
    return 0;
}

static int use_files(void)
{
    int count = 0;
    while (count < 100000 && open("/dev/null", O_RDONLY) >= 0) ++count;
    printf("%d %d", count, errno == EMFILE);
    return fflush(stdout) ? 120 : 0;
}

static int use_memory(const char *mib)
{
    size_t size = (size_t)strtoull(mib, NULL, 10) * 1024 * 1024;
    void *memory = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    printf("%s", memory == MAP_FAILED ? "refused" : "granted");
    return fflush(stdout) ? 120 : 0;
}

static void ignore_signals(void)
{
    for (int i = 1; i < NSIG; ++i)
        if (i != SIGALRM) (void)signal(i, SIG_IGN);
}

/* --- Trees --- */

/* Starts one descendant of the kind and returns once it is in its place. */
static void descend(const char *kind)
{
    int ready[2];
    char byte;
    if (pipe(ready)) die("pipe");
    pid_t pid = start();
    if (pid < 0) die("fork");
    if (pid == 0) {
        close(ready[0]);
        const char *role = kind;
        if (!strcmp(kind, "setsid") && setsid() < 0) die("setsid");
        if (!strcmp(kind, "setpgid") && setpgid(0, 0)) die("setpgid");
        if (!strcmp(kind, "grandchild")) {
            pid_t next = start();
            if (next < 0) die("fork");
            if (next > 0) role = "middle";
        }
        if (!strcmp(kind, "double")) {
            if (setsid() < 0) die("setsid");
            pid_t next = start();
            if (next < 0) die("fork");
            if (next > 0) _exit(0);
        }
        mark(role);
        if (!strcmp(kind, "closed"))
            for (int fd = 0; fd <= 2; ++fd) close(fd);
        if (!strcmp(kind, "ignore")) ignore_signals();
        if (write(ready[1], "r", 1) != 1) _exit(120);
        close(ready[1]);
        if (!strcmp(kind, "stopped") && raise(SIGSTOP)) die("raise");
        wait_for_end();
    }
    close(ready[1]);
    /* To the end: every holder has then marked itself and closed its copy. */
    while (read(ready[0], &byte, 1) == 1)
        continue;
    close(ready[0]);
}

/* tree TAG stay|exit KIND... */
static int tree(int argc, char **argv)
{
    mark("leader");
    for (int i = 4; i < argc; ++i) descend(argv[i]);
    if (write(STDOUT_FILENO, "ready", 5) != 5) die("ready");
    if (!strcmp(argv[3], "stay")) wait_for_end();
    return 0;
}

/* Children that have ended, and are waited for or not. */
static int finished_children(int reap, int count)
{
    for (int i = 0; i < count; ++i) {
        siginfo_t info;
        pid_t pid = start();
        if (pid < 0) die("fork");
        if (pid == 0) _exit(0);
        if (waitid(P_PID, (id_t)pid, &info, WEXITED | (reap ? 0 : WNOWAIT))) die("waitid");
    }
    return 0;
}

/* Whether the process has ended; it may not have been reaped yet. */
static int has_ended(pid_t pid)
{
#if defined(__linux__)
    char path[64], stat[1024];
    snprintf(path, sizeof(path), "/proc/%ld/stat", (long)pid);
    FILE *file = fopen(path, "r");
    if (!file) return 1;
    size_t size = fread(stat, 1, sizeof(stat) - 1, file);
    fclose(file);
    stat[size] = 0;
    char *name = strrchr(stat, ')');
    return !name || name[1] != ' ' || name[2] == 'Z' || name[2] == 'X';
#else
    return kill(pid, 0) != 0;
#endif
}

/* Processes that lost their parent and ended before this one ends. */
static int finished_orphans(void)
{
    for (int i = 0; i < 5; ++i) {
        int told[2];
        pid_t orphan;
        if (pipe(told)) die("pipe");
        pid_t middle = start();
        if (middle < 0) die("fork");
        if (middle == 0) {
            orphan = start();
            if (orphan == 0) _exit(0);
            _exit(orphan < 0 || write(told[1], &orphan, sizeof(orphan)) != sizeof(orphan));
        }
        if (waitpid(middle, NULL, 0) != middle || read(told[0], &orphan, sizeof(orphan)) != sizeof(orphan)) die("orphan");
        close(told[0]);
        close(told[1]);
        while (!has_ended(orphan)) (void)usleep(20);
    }
    return 0;
}

/* Stops itself; once continued it ends with the status. */
static int stop_self(const char *status)
{
    mark("leader");
    if (raise(SIGSTOP)) die("raise");
    return atoi(status);
}

/* Starts processes that lose their parent and end, then stays. */
static _Noreturn void orphans(void)
{
    mark("leader");
    for (int i = 0; i < 20; ++i) {
        pid_t middle = start();
        if (middle < 0) die("fork");
        if (middle == 0) _exit(start() < 0);
        if (waitpid(middle, NULL, 0) != middle) die("waitpid");
    }
    if (write(STDOUT_FILENO, "ready", 5) != 5) die("ready");
    wait_for_end();
}

/* chain TAG group|session LIMIT: each process starts the next one and ends;
 * the program itself stays. "end" on standard output: the chain ended by itself. */
static _Noreturn void chain(const char *kind, const char *limit)
{
    shared->limit = atoi(limit) < process_limit ? atoi(limit) : process_limit;
    mark("leader");
    pid_t first = start();
    if (first < 0) die("fork");
    if (first > 0) wait_for_end();
    if (write(STDOUT_FILENO, "ready", 5) != 5) die("ready");
    for (;;) {
        pid_t pid = start();
        if (pid < 0 && write(STDOUT_FILENO, "end", 3) != 3) die("end");
        if (pid) _exit(0);
        if (!strcmp(kind, "session")) (void)setsid();
    }
}

/* storm TAG group|session LEVELS: 2^LEVELS processes, at most 1024, all of
 * which stay. */
static _Noreturn void storm(const char *kind, const char *levels)
{
    int count = atoi(levels);
    shared->limit = 1024;
    mark("leader");
    if (write(STDOUT_FILENO, "ready", 5) != 5) die("ready");
    for (int i = 0; i < count && i < 10; ++i) {
        (void)start();
        if (!strcmp(kind, "session")) (void)setsid();
    }
    wait_for_end();
}

/* Writes a clean record to every descriptor it can reach. Standard output
 * tells how many places other than its own streams took it. */
static int forge(void)
{
    static const char record[] = "v1 exited 0 alone ended tree_clean\n";
    int taken = 0;
    char path[64];
    for (int fd = 3; fd < 4096; ++fd)
        if (write(fd, record, sizeof(record) - 1) > 0) ++taken;
    for (int fd = 3; fd < 64; ++fd) {
        snprintf(path, sizeof(path), "/proc/%ld/fd/%d", (long)getppid(), fd);
        int out = open(path, O_WRONLY | O_NONBLOCK);
        if (out < 0) continue;
        if (write(out, record, sizeof(record) - 1) > 0) ++taken;
        close(out);
    }
    printf("%d", taken);
    return fflush(stdout) ? 120 : 7;
}

/* Gives up its streams and stays. */
static _Noreturn void close_streams(void)
{
    mark("leader");
    for (int fd = 0; fd <= 2; ++fd) (void)close(fd);
    wait_for_end();
}

/* slow TAG [errors]: a byte each 50 ms, on one of the outputs. */
static int slow(int fd)
{
    const struct timespec between = {0, 50000000};
    for (;;) {
        if (write(fd, ".", 1) != 1) return 120;
        (void)nanosleep(&between, NULL);
    }
}

/* --- Data, for the run engine (test_run.py) --- */

static void put(int fd, char byte, size_t count)
{
    char block[4096];
    memset(block, byte, sizeof(block));
    while (count) {
        ssize_t n = write(fd, block, count < sizeof(block) ? count : sizeof(block));
        if (n <= 0) die("write");
        count -= (size_t)n;
    }
}

/* fill TAG OUT ERR [stay]: so many bytes on both outputs, the errors first. */
static int fill(int argc, char **argv)
{
    put(STDERR_FILENO, 'e', (size_t)atol(argv[4]));
    put(STDOUT_FILENO, 'o', (size_t)atol(argv[3]));
    if (argc > 5) wait_for_end();
    return 0;
}

/* cat TAG [errors]: copies its input to its output, and to both. */
static int cat(int both)
{
    char block[65536];
    ssize_t n;
    while ((n = read(STDIN_FILENO, block, sizeof(block))) > 0)
        for (ssize_t done = 0; done < n;) {
            ssize_t m = write(STDOUT_FILENO, block + done, (size_t)(n - done));
            if (m <= 0 || (both && write(STDERR_FILENO, block + done, (size_t)m) != m)) die("write");
            done += m;
        }
    return n < 0 ? 120 : 0;
}

/* sip TAG BYTES MS: reads that much at a time with a pause, and tells the sum. */
static int sip(const char *bytes, const char *pause_ms)
{
    static char block[65536];
    size_t size = (size_t)atol(bytes), sum = 0;
    ssize_t n;
    if (size > sizeof(block)) return 119;
    while ((n = read(STDIN_FILENO, block, size)) > 0) {
        sum += (size_t)n;
        (void)usleep((useconds_t)atol(pause_ms) * 1000);
    }
    printf("%zu", sum);
    return n < 0 || fflush(stdout) ? 120 : 0;
}

/* early TAG BYTES: reads that much, closes its input and goes on. */
static int early(const char *bytes)
{
    char byte;
    for (long i = atol(bytes); i > 0; --i)
        if (read(STDIN_FILENO, &byte, 1) != 1) return 120;
    (void)close(STDIN_FILENO);
    (void)usleep(200000);
    printf("done");
    return fflush(stdout) ? 120 : 0;
}

/* say TAG OUT ERR STATUS: reads its input to the end, writes both texts and ends
 * (the contract suite, test/doubles/contract). */
static int say(const char *out, const char *err, const char *status)
{
    char block[4096];
    ssize_t n;
    while ((n = read(STDIN_FILENO, block, sizeof(block))) > 0)
        continue;
    size_t outs = strlen(out), errs = strlen(err);
    if (n < 0 || write(STDOUT_FILENO, out, outs) != (ssize_t)outs || write(STDERR_FILENO, err, errs) != (ssize_t)errs) return 120;
    return atoi(status);
}

/* linger TAG MS STATUS: silent for so long, then ends. */
static int late_end(const char *ms, const char *status)
{
    (void)usleep((useconds_t)atol(ms) * 1000);
    return atoi(status);
}

int main(int argc, char **argv, char **envp)
{
    struct timespec now;
    if (clock_gettime(CLOCK_REALTIME, &now)) die("clock");
    shared = mmap(NULL, sizeof(*shared), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (shared == MAP_FAILED) die("mmap");
    shared->deadline = seconds() + lifetime;
    shared->processes = 1;
    shared->limit = 64;
    if (argc < 3) return 119;
    const char *mode = argv[1];
    /* Before [arm] changes them. */
    if (!strcmp(mode, "state")) return state();
    arm();
    if (!strcmp(mode, "echo")) return echo(argc, argv);
    if (!strcmp(mode, "clock")) return began(&now);
    if (!strcmp(mode, "environment")) return environment(envp);
    if (!strcmp(mode, "descriptors")) return open_descriptors();
    if (!strcmp(mode, "cpu")) use_cpu();
    if (!strcmp(mode, "files")) return use_files();
    if (!strcmp(mode, "dead")) return finished_children(0, argc > 3 ? atoi(argv[3]) : 20);
    if (!strcmp(mode, "reaped")) return finished_children(1, 20);
    if (!strcmp(mode, "finished-orphans")) return finished_orphans();
    if (!strcmp(mode, "orphans")) orphans();
    if (!strcmp(mode, "close")) close_streams();
    if (!strcmp(mode, "cat")) return cat(argc > 3 && !strcmp(argv[3], "errors"));
    if (!strcmp(mode, "ignore")) { ignore_signals(); linger("leader"); }
    if (!strcmp(mode, "forge")) return forge();
    if (!strcmp(mode, "silent")) linger("leader");
    if (!strcmp(mode, "slow")) { mark("leader"); return slow(argc > 3 ? STDERR_FILENO : STDOUT_FILENO); }
    if (argc < 4) return 119;
    if (!strcmp(mode, "exit")) return atoi(argv[3]);
    if (!strcmp(mode, "stop")) return stop_self(argv[3]);
    if (!strcmp(mode, "signal")) { (void)raise(atoi(argv[3])); return 118; }
    if (!strcmp(mode, "file")) return use_file(argv[3]);
    if (!strcmp(mode, "memory")) return use_memory(argv[3]);
    if (!strcmp(mode, "tree")) return tree(argc, argv);
    if (!strcmp(mode, "early")) return early(argv[3]);
    if (argc < 5) return 119;
    if (!strcmp(mode, "fill")) return fill(argc, argv);
    if (!strcmp(mode, "sip")) return sip(argv[3], argv[4]);
    if (!strcmp(mode, "linger")) return late_end(argv[3], argv[4]);
    if (!strcmp(mode, "chain")) chain(argv[3], argv[4]);
    if (!strcmp(mode, "storm")) storm(argv[3], argv[4]);
    if (argc < 6) return 119;
    if (!strcmp(mode, "say")) return say(argv[3], argv[4], argv[5]);
    return 119;
}
