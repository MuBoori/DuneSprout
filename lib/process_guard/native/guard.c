/* The process guard (outbound-02): starts one reviewed program, and ends and
 * reaps everything that program started. One guard serves one run and never
 * handles program data. Linux and macOS only; libc only; one thread.
 *
 *   framework-process-guard --run
 *   framework-process-guard --probe
 *
 * Descriptors. 0 to 2: the program's streams. 3: control, read. 4: report,
 * written. 5: the open program file (--run only). Every other one is closed.
 * The working directory must be the caller's own directory with mode 0500.
 *
 * --run
 *   1. The guard isolates itself and writes the ready byte 'R' to 4.
 *   2. It reads one frame from 3. Integers are unsigned, 32 bits, big-endian:
 *        "FWPG", version (1), length of the whole frame (at most 96 KiB),
 *        total deadline in ms, CPU seconds, largest written file in bytes,
 *        open files, address space in MiB (0 on macOS), argc, envc,
 *        then the path, each argv element and each environment entry, every
 *        one as its length and its bytes.
 *      The limits are in [parse]. No text is empty or holds a NUL, so a stop
 *      byte (0) sent in place of the rest of a frame never completes it.
 *   3. It starts the program. From here any byte or the end of 3 is a stop.
 *   4. It ends the tree and writes one line of at most 64 bytes to 4:
 *        v1 <exited N|signaled N|exec_failed> <alone|children>
 *           <ended|stopped|deadline> <tree_clean|group_clean|unconfirmed>
 *      exec_failed: the program never ran, because a limit or another part of
 *      its state could not be set or the execution failed.
 *      children: another process of the tree was seen alive after the program
 *      had ended, or a new one arrived while the guard looked. One that
 *      outlived the program only until the guard looked, and started nothing,
 *      is not told from one that ended before, and does not count. More than
 *      4096 children count without a look at each. After "stopped" or
 *      "deadline" all this depends on timing. A program that is only stopped by
 *      a signal has not ended.
 *
 * --probe starts a small built-in tree, executes nothing, ends the tree in the
 * same way and writes "v1 probe tree_clean", "v1 probe group_clean" or
 * "v1 probe refused" as one line. It writes no ready byte and reads nothing.
 * The caller judges by the exit status: only 0 together with the clean line it
 * expects on its system is a success. The line of a refusal is a courtesy. It
 * is missing after 10, 11 and 19, and after 13 when the guard could not become
 * non-dumpable, since then descriptor 4 is not known to be good.
 *
 * Exit status: 0 only after a complete record (--run) or a clean probe.
 * Otherwise the [exit_*] values below. Statuses 10 to 17 mean that no program
 * was started; 18 and 19 say nothing about the program.
 *
 * A guard that is itself ended by SIGKILL cleans nothing and gives no record.
 * On Linux the kernel then ends the program, unless it cleared its
 * parent-death signal, and only the program: whatever it had started lives on.
 * On macOS the program lives on too.
 *
 * Lost on macOS, a development platform here:
 *   - no child subreaper and no list of children: a process that leaves the
 *     program's group is neither found nor ended, so the best result is
 *     group_clean. A member that changed to another user cannot be signalled
 *     and is not seen either;
 *   - no execveat: the path is compared with descriptor 5 and then executed,
 *     and a file replaced between the two is not noticed. Its kernel also runs
 *     the interpreter of a "#!" file, which only the startup refuses;
 *   - no parent-death signal (see above);
 *   - no no_new_privs, no non-dumpable state, no address space limit;
 *   - the CPU limit is one SIGXCPU, which a program can ignore. */
#if defined(__linux__)
#define _GNU_SOURCE
#elif defined(__APPLE__)
#define _DARWIN_C_SOURCE
#else
#error "The process guard supports Linux and macOS only"
#endif
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/prctl.h>
#include <sys/syscall.h>
#endif

enum { control = 3, report = 4, program_file = 5 };

enum {
    exit_reported = 0,
    exit_usage = 10,       /* arguments other than --run or --probe */
    exit_descriptors = 11, /* a descriptor is missing or wrong, or the others cannot be closed */
    exit_isolation = 12,   /* session, signals, core limit or working directory */
    exit_containment = 13, /* Linux: subreaper, no_new_privs, non-dumpable or list of children */
    exit_ready = 14,       /* the ready byte could not be written */
    exit_stopped = 15,     /* the control stream ended before a whole frame */
    exit_slow = 16,        /* no whole frame in time */
    exit_frame = 17,       /* malformed frame */
    exit_lost = 18,        /* the program's end could not be observed; its tree was ended as far as possible */
    exit_record = 19,      /* the record could not be written */
    exit_unproved = 20     /* --probe: the built-in tree was not proved clean */
};

enum {
    frame_limit = 96 * 1024,
    header_size = 40,
    argv_limit = 64,
    argv_bytes = 64 * 1024,
    environment_limit = 32,
    environment_bytes = 16 * 1024
};

/* Milliseconds. The application kills the guard [application_wait_ms] after a
 * stop. The two longest ways from a stop to the end are the rest of a frame,
 * and the cleanup followed by the record. The sums of these limits leave half
 * a second or more for the work between them. The cleanup is long because on a
 * busy machine processes already signalled still wait for a CPU to end on. */
enum { first_byte_ms = 30000, frame_ms = 3000, cleanup_ms = 5000, report_ms = 1000, probe_ms = 2000 };
enum { application_wait_ms = 7000, spare_ms = 500 };
_Static_assert(frame_ms + spare_ms <= application_wait_ms, "a stop inside a frame ends in time");
_Static_assert(cleanup_ms + report_ms + spare_ms <= application_wait_ms, "a stop of a program ends in time");

struct frame {
    uint32_t deadline_ms, cpu_seconds, file_bytes, open_files, address_mib;
    char *path;
    char *argv[argv_limit + 1];
    char *environment[environment_limit + 1];
};

/* The program is the leader of the tree. It is reaped last, so until then its
 * number names it and its process group and nothing else. */
struct tree {
    pid_t leader;
    int reaped, status, others;
};

/* A clock that cannot be read gives a time after every deadline. */
static int64_t now_ms(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) return INT64_MAX / 2;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/* Sleep until the descriptor may be ready, a child ended or the time came.
 * The caller checks which. SIGCHLD is blocked except in here, so an end that
 * comes just before the sleep still ends it. Descriptors are small, because
 * the guard has closed all it was not given. */
static void sleep_until(int fd, int writing, int64_t until)
{
    int64_t left = until - now_ms();
    if (left <= 0) return;
    struct timespec time = {(time_t)(left / 1000), (long)(left % 1000) * 1000000};
    sigset_t none;
    fd_set set;
    FD_ZERO(&set);
    FD_SET(fd, &set);
    if (sigemptyset(&none)) return;
    (void)pselect(fd + 1, writing ? NULL : &set, writing ? &set : NULL, NULL, &time, &none);
}

/* One line or byte in one write: a pipe takes so few bytes whole or not at all. */
static int tell(const char *line, size_t size)
{
    int64_t until = now_ms() + report_ms;
    do {
        ssize_t n = write(report, line, size);
        if (n >= 0) return (size_t)n == size;
        if (errno != EAGAIN && errno != EINTR) return 0;
        sleep_until(report, 1, until);
    } while (now_ms() < until);
    return 0;
}

/* --- Isolation, before the ready byte --- */

static int nonblocking(int fd)
{
    int flags = fcntl(fd, F_GETFL);
    return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

static int close_on_exec(int fd) { return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0; }

/* Close every descriptor above [last]. The list comes from the kernel, so one
 * above the current limit is closed too. Closing while listing may skip an
 * entry: passes repeat until one finds nothing. 0 when the list cannot be
 * read, is not this process's own or never becomes clean. */
static int close_others(int last)
{
#if defined(__linux__)
    static const char open_descriptors[] = "/proc/self/fd";
#else
    static const char open_descriptors[] = "/dev/fd";
#endif
    for (int pass = 0; pass < 16; ++pass) {
        DIR *list = opendir(open_descriptors);
        if (!list) return 0;
        int self = dirfd(list), good = 1, own = 0, found = 0;
        for (;;) {
            errno = 0;
            const struct dirent *entry = readdir(list);
            if (!entry) { good = good && errno == 0; break; }
            const char *name = entry->d_name;
            if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
            size_t digits = strspn(name, "0123456789");
            if (!digits || digits > 9 || name[digits]) { good = 0; continue; }
            int fd = 0;
            for (size_t i = 0; i < digits; ++i) fd = fd * 10 + (name[i] - '0');
            if (fd == self) own = 1;
            else if (fd > last) { found = 1; (void)close(fd); }
        }
        if (closedir(list) || !good || !own) return 0;
        if (!found) return 1;
    }
    return 0;
}

static int descriptors(int last)
{
    for (int fd = 0; fd <= last; ++fd)
        if (fcntl(fd, F_GETFD) < 0) return 0;
    struct stat file;
    if (last >= program_file
        && (fstat(program_file, &file) || !S_ISREG(file.st_mode) || !close_on_exec(program_file))) return 0;
    return close_others(last) && close_on_exec(control) && close_on_exec(report) && nonblocking(control)
        && nonblocking(report);
}

static int limit(int resource, rlim_t value)
{
    struct rlimit both = {value, value};
    return setrlimit(resource, &both) == 0;
}

static int handle(int signal_number, void (*handler)(int))
{
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = handler;
    return sigemptyset(&action.sa_mask) == 0 && sigaction(signal_number, &action, NULL) == 0;
}

/* Only interrupts [sleep_until]. An ignored SIGCHLD, which a parent can leave
 * behind, would also make the kernel reap the program before its status is read. */
static void child_ended(int signal_number) { (void)signal_number; }

static int isolate(void)
{
    static const int ignored[] = {SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGPIPE};
    sigset_t blocked;
    if (setsid() < 0) return 0;
    for (size_t i = 0; i < sizeof(ignored) / sizeof(*ignored); ++i)
        if (!handle(ignored[i], SIG_IGN)) return 0;
    if (!handle(SIGCHLD, child_ended) || sigemptyset(&blocked) || sigaddset(&blocked, SIGCHLD)
        || sigprocmask(SIG_SETMASK, &blocked, NULL)) return 0;
    /* 1, not 0: a Linux core handler that reads from a pipe still runs with 0.
     * The frame is in this process too, so the limit is set here and inherited. */
    return limit(RLIMIT_CORE, 1);
}

/* Another owner is possible only for a guard with more rights than an
 * ordinary user, since no other can enter such a directory. */
static int working_directory(void)
{
    struct stat here;
    return stat(".", &here) == 0 && S_ISDIR(here.st_mode) && here.st_uid == geteuid()
        && (here.st_mode & 07777) == 0500;
}

#if defined(__linux__)
/* The kernel's list of this process's children. It stays open, so that a
 * program that uses up the system's open files cannot stop the cleanup. */
static int children = -1;

/* The first thing [main] does: a dumpable guard's descriptors can be opened
 * through /proc by any process of the same user. The kernel makes a new
 * program dumpable, so there is a short time between the guard's own start and
 * this call in which that is possible. */
static int undumpable(void)
{
    return prctl(PR_SET_DUMPABLE, 0UL, 0UL, 0UL, 0UL) == 0 && prctl(PR_GET_DUMPABLE, 0UL, 0UL, 0UL, 0UL) == 0;
}

static int contain(void)
{
    int subreaper = 0;
    char path[48], first;
    int n = snprintf(path, sizeof(path), "/proc/self/task/%ld/children", (long)getpid());
    if (n <= 0 || (size_t)n >= sizeof(path)) return 0;
    if (prctl(PR_SET_CHILD_SUBREAPER, 1UL, 0UL, 0UL, 0UL)
        || prctl(PR_GET_CHILD_SUBREAPER, &subreaper, 0UL, 0UL, 0UL)
        || subreaper != 1 || prctl(PR_SET_NO_NEW_PRIVS, 1UL, 0UL, 0UL, 0UL)
        || prctl(PR_GET_NO_NEW_PRIVS, 0UL, 0UL, 0UL, 0UL) != 1) return 0;
    children = open(path, O_RDONLY | O_CLOEXEC);
    /* No child yet, so the list is readable and empty. */
    return children >= 0 && read(children, &first, 1) == 0;
}
#else
static int undumpable(void) { return 1; }
static int contain(void) { return 1; }
#endif

/* --- The frame --- */

/* 0, or the exit status. */
static int read_control(unsigned char *bytes, size_t size, int64_t until)
{
    while (size) {
        if (now_ms() >= until) return exit_slow;
        ssize_t n = read(control, bytes, size);
        if (n > 0) {
            bytes += n;
            size -= (size_t)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EINTR)) {
            sleep_until(control, 0, until);
        } else {
            return exit_stopped;
        }
    }
    return 0;
}

struct cursor {
    unsigned char *at;
    size_t left;
};

static int number(struct cursor *c, uint32_t low, uint32_t high, uint32_t *out)
{
    if (c->left < 4) return 0;
    uint32_t value = (uint32_t)c->at[0] << 24 | (uint32_t)c->at[1] << 16 | (uint32_t)c->at[2] << 8 | c->at[3];
    c->at += 4;
    c->left -= 4;
    if (value < low || value > high) return 0;
    *out = value;
    return 1;
}

/* Ends the text with a NUL in place: it moves down by one byte, over the
 * length that was just read. [room] is what its kind may still use. */
static int text(struct cursor *c, size_t *room, char **out)
{
    uint32_t size;
    if (!number(c, 1, frame_limit, &size) || size > *room || size > c->left || memchr(c->at, 0, size)) return 0;
    *out = (char *)c->at - 1;
    memmove(*out, c->at, size);
    (*out)[size] = 0;
    c->at += size;
    c->left -= size;
    *room -= size;
    return 1;
}

/* NAME=value, never a setting of the dynamic loader. */
static int environment_entry(const char *entry)
{
    size_t name = strspn(entry, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_");
    return name && entry[name] == '=' && !(entry[0] >= '0' && entry[0] <= '9') && strncmp(entry, "LD_", 3)
        && strncmp(entry, "DYLD_", 5);
}

/* The ranges of the declaration (spec 2.1, 2.2 and N8), checked again here. */
static int parse(struct cursor *c, struct frame *f)
{
#if defined(__linux__)
    const uint32_t address_low = 64, address_high = 8192;
#else
    const uint32_t address_low = 0, address_high = 0;
#endif
    uint32_t argc, envc;
    size_t path_room = PATH_MAX - 1, argv_room = argv_bytes, environment_room = environment_bytes;
    if (!number(c, 50, 600000, &f->deadline_ms) || !number(c, 1, 300, &f->cpu_seconds)
        || !number(c, 0, 1024 * 1024 * 1024, &f->file_bytes) || !number(c, 8, 256, &f->open_files)
        || !number(c, address_low, address_high, &f->address_mib) || !number(c, 1, argv_limit, &argc)
        || !number(c, 0, environment_limit, &envc) || !text(c, &path_room, &f->path) || f->path[0] != '/') return 0;
    for (uint32_t i = 0; i < argc; ++i)
        if (!text(c, &argv_room, &f->argv[i])) return 0;
    for (uint32_t i = 0; i < envc; ++i)
        if (!text(c, &environment_room, &f->environment[i]) || !environment_entry(f->environment[i])) return 0;
    f->argv[argc] = NULL;
    f->environment[envc] = NULL;
    return c->left == 0;
}

/* 0, or the exit status. [f] points into the buffer in here. */
static int read_frame(struct frame *f)
{
    static unsigned char bytes[frame_limit];
    enum { prefix = 12 };
    uint32_t version, size;
    int status = read_control(bytes, 1, now_ms() + first_byte_ms);
    int64_t until = now_ms() + frame_ms;
    if (!status) status = read_control(bytes + 1, prefix - 1, until);
    if (status) return status;
    struct cursor c = {bytes + 4, prefix - 4};
    if (memcmp(bytes, "FWPG", 4) || !number(&c, 1, 1, &version) || !number(&c, header_size, frame_limit, &size))
        return exit_frame;
    status = read_control(bytes + prefix, size - prefix, until);
    if (status) return status;
    c.left = size - prefix;
    return parse(&c, f) ? 0 : exit_frame;
}

/* --- The program, between fork and exec: only async-signal-safe calls --- */

static int default_signals(void)
{
    sigset_t none;
    for (int i = 1; i < NSIG; ++i)
        /* EINVAL: the C library keeps the signal for itself. */
        if (i != SIGKILL && i != SIGSTOP && !handle(i, SIG_DFL) && errno != EINVAL) return 0;
    return sigemptyset(&none) == 0 && sigprocmask(SIG_SETMASK, &none, NULL) == 0;
}

static int program_state(const struct frame *f, pid_t guard)
{
#if defined(__linux__)
    /* The guard may have ended before the signal was set; then its number is
     * no longer this process's parent. */
    if (prctl(PR_SET_PDEATHSIG, (unsigned long)SIGKILL, 0UL, 0UL, 0UL) || getppid() != guard) return 0;
#else
    (void)guard;
#endif
    /* A new session is also a new group, without a terminal. */
    if (setsid() < 0) return 0;
    (void)umask(077);
    if (!limit(RLIMIT_CPU, f->cpu_seconds) || !limit(RLIMIT_FSIZE, f->file_bytes)
        || !limit(RLIMIT_NOFILE, f->open_files)) return 0;
#if defined(__linux__)
    if (!limit(RLIMIT_AS, (rlim_t)f->address_mib * 1024 * 1024)) return 0;
#endif
    return default_signals();
}

static void execute(const struct frame *f)
{
#if defined(__linux__)
    /* The checked file itself. By number, because older C libraries have no wrapper. */
    (void)syscall(SYS_execveat, program_file, "", f->argv, f->environment, AT_EMPTY_PATH);
#else
    struct stat held, named;
    if (fstat(program_file, &held) || lstat(f->path, &named) || held.st_dev != named.st_dev
        || held.st_ino != named.st_ino) return;
    (void)execve(f->path, f->argv, f->environment);
#endif
}

static _Noreturn void become_program(const struct frame *f, pid_t guard, int failure)
{
    if (program_state(f, guard)) execute(f);
    /* The execution closes this pipe, so a byte in it is never the program's. */
    _exit(write(failure, "x", 1) == 1 ? 126 : 127);
}

/* --- The end of the tree --- */

enum sight { alive, dead, not_ours };

/* macOS also reports a child that is only stopped, whatever was asked for. */
static int has_ended(const siginfo_t *info)
{
    return info->si_code == CLD_EXITED || info->si_code == CLD_KILLED || info->si_code == CLD_DUMPED;
}

/* Never reaps and never waits. */
static enum sight look(pid_t pid)
{
    siginfo_t info;
    memset(&info, 0, sizeof(info));
    if (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT | WNOHANG)) return not_ours;
    return info.si_pid == pid && has_ended(&info) ? dead : alive;
}

static int reap_leader(struct tree *t)
{
    if (waitpid(t->leader, &t->status, WNOHANG) != t->leader) return 0;
    t->reaped = 1;
    return 1;
}

#if defined(__linux__)
/* One child other than the leader. Only this process reaps its children, so
 * the number cannot have passed to another process. */
static void end_child(pid_t pid)
{
    enum sight sight = look(pid);
    if (sight == alive) (void)kill(pid, SIGKILL);
    if (sight == dead) (void)waitpid(pid, NULL, WNOHANG);
}

/* One pass over the list of children, the program left out. */
struct listing {
    char chunk[4096];
    ssize_t size, at;
    int reads;
    pid_t leader;
};

static int first_child(struct listing *l, pid_t leader)
{
    l->size = l->at = 0;
    l->reads = 0;
    l->leader = leader;
    return lseek(children, 0, SEEK_SET) == 0;
}

/* The next child, 0 at the end, -1 when the list cannot be read or is longer
 * than 256 KiB. Each number is followed by a space. */
static pid_t next_child(struct listing *l)
{
    long pid = 0;
    for (;;) {
        if (l->at == l->size) {
            if (l->reads++ == 64) return -1;
            l->at = 0;
            l->size = read(children, l->chunk, sizeof(l->chunk));
            if (l->size > 0) continue;
            int whole = l->size == 0 && pid == 0;
            l->size = 0;
            return whole ? 0 : -1;
        }
        char c = l->chunk[l->at++];
        if (c >= '0' && c <= '9') {
            if (pid > INT_MAX / 10 - 1) return -1;
            pid = pid * 10 + (c - '0');
        } else if (pid) {
            if (pid != l->leader) return (pid_t)pid;
            pid = 0;
        }
    }
}

static int count_children(pid_t leader)
{
    struct listing l;
    pid_t pid;
    int count = 0;
    if (!first_child(&l, leader)) return -1;
    while ((pid = next_child(&l)) > 0) ++count;
    return pid < 0 ? -1 : count;
}

/* Whether another process of the tree was alive after the program had ended.
 * Called once, when the program is first seen dead and before that round
 * signals or reaps anything; after a stop or a deadline, earlier rounds already
 * have. A process passes its children on before it can be seen dead, so
 * all that had lost their parents are in the list by now, and while nothing is
 * reaped the list only grows. A child seen alive is the simple case. A child
 * that arrives between the two counts had a parent that was alive after the
 * program: a chain that hands over from a dead process to a new one at each
 * look is found by that. What is dead and has no successor counts as ended
 * before the program: programs leave such children, and nothing tells them
 * from one that ended since, before this look. A list that cannot be read
 * counts as children, and so does one with more than [look_limit]: looking at
 * each would take time from the cleanup. */
enum { look_limit = 4096 };

static int others_left(pid_t leader)
{
    struct listing l;
    int before = count_children(leader);
    if (before < 0 || before > look_limit || !first_child(&l, leader)) return 1;
    for (int i = 0; i < before; ++i) {
        pid_t pid = next_child(&l);
        if (pid <= 0 || look(pid) != dead) return 1;
    }
    return count_children(leader) != before;
}

/* Ends the living children and reaps the dead. [found]: there was one other
 * than the leader. 0 when the list cannot be read. The kernel may leave out a
 * child while others are reaped, so an empty pass is not yet a proof. */
static int end_children(pid_t leader, int *found)
{
    struct listing l;
    pid_t pid;
    *found = 0;
    if (!first_child(&l, leader)) return 0;
    while ((pid = next_child(&l)) > 0) {
        *found = 1;
        end_child(pid);
    }
    return pid == 0;
}

/* Whether no child at all is left, the leader included. */
static int none_left(void) { return waitpid(-1, NULL, WNOHANG) < 0 && errno == ECHILD; }
static const char clean_word[] = "tree_clean";
#else
/* The group is all that macOS can show: with only the dead and unreaped leader
 * left in it, the signal is refused. */
static int others_left(pid_t leader) { return kill(-leader, 0) == 0; }

static int end_children(pid_t leader, int *found)
{
    *found = others_left(leader);
    return 1;
}

static int none_left(void) { return 1; }
static const char clean_word[] = "group_clean";
#endif

/* Ends the program and all it left. In each round the leader is looked at
 * first, so that its orphans have already arrived when the others are looked
 * at. The group is signalled once [others_left] has seen what was alive, and
 * before the other children are gone through one by one: that can take long,
 * and the application may kill this guard before it is done.
 * 1 when nothing is left, 0 when the time is up. */
static int end_tree(struct tree *t)
{
    const struct timespec between = {0, 200000};
    int64_t until = now_ms() + cleanup_ms;
    int ended = 0;
    for (;;) {
        int found = 1;
        if (!ended && look(t->leader) == dead) {
            ended = 1;
            t->others = others_left(t->leader);
        }
        /* Refused while the leader has not made its group yet: a later round
         * finds it. A session leader cannot leave its group again. */
        if (!t->reaped) (void)kill(-t->leader, SIGKILL);
        int listed = end_children(t->leader, &found);
        if (ended && listed && !found && (t->reaped || reap_leader(t)) && none_left()) return 1;
        if (now_ms() >= until) break;
        (void)nanosleep(&between, NULL);
    }
    if (!t->reaped) (void)reap_leader(t);
    return 0;
}

/* --- A run --- */

enum ending { ended, stopped, deadline, lost };

/* Waits for the end of the program, a stop or the deadline. An end counts even
 * if a stop is waiting. The program is looked at by its own number, so that no
 * other child can hide it. Orphans that end meanwhile are reaped, a bounded
 * number between two looks at the clock; for one that is only stopped there is
 * nothing to do but sleep. */
static enum ending watch(const struct tree *t, int64_t until)
{
    for (;;) {
        int busy = 1;
        for (int i = 0; busy && i < 256; ++i) {
            enum sight leader = look(t->leader);
            if (leader != alive) return leader == dead ? ended : lost;
            siginfo_t info;
            memset(&info, 0, sizeof(info));
            if (waitid(P_ALL, 0, &info, WEXITED | WNOWAIT | WNOHANG)) return lost;
            if (info.si_pid == 0 || !has_ended(&info)) busy = 0;
            else if (info.si_pid == t->leader) return ended;
            else if (waitpid(info.si_pid, NULL, WNOHANG) != info.si_pid) return lost;
        }
        char byte;
        if (read(control, &byte, 1) >= 0 || (errno != EAGAIN && errno != EINTR)) return stopped;
        if (now_ms() >= until) return deadline;
        if (!busy) sleep_until(control, 0, until);
    }
}

static int write_record(const struct tree *t, int executed, enum ending ending, int clean)
{
    static const char *const endings[] = {"ended", "stopped", "deadline"};
    char what[24], line[65];
    int n;
    if (!executed) n = snprintf(what, sizeof(what), "exec_failed");
    else if (WIFEXITED(t->status)) n = snprintf(what, sizeof(what), "exited %d", WEXITSTATUS(t->status));
    else if (WIFSIGNALED(t->status)) n = snprintf(what, sizeof(what), "signaled %d", WTERMSIG(t->status));
    else return exit_lost;
    if (n <= 0 || (size_t)n >= sizeof(what)) return exit_record;
    n = snprintf(line, sizeof(line), "v1 %s %s %s %s\n", what, t->others ? "children" : "alone", endings[ending],
                 clean ? clean_word : "unconfirmed");
    return n > 0 && (size_t)n < sizeof(line) && tell(line, (size_t)n) ? exit_reported : exit_record;
}

static int run(void)
{
    static struct frame frame;
    struct tree tree = {0, 0, 0, 0};
    int failure[2];
    pid_t guard = getpid();
    if (!tell("R", 1)) return exit_ready;
    int status = read_frame(&frame);
    if (status) return status;
    int64_t until = now_ms() + frame.deadline_ms;
    /* Nothing runs yet: a start that the system refuses is an ordinary record. */
    if (pipe(failure)) return write_record(&tree, 0, ended, 1);
    if (!close_on_exec(failure[0]) || !close_on_exec(failure[1])) return write_record(&tree, 0, ended, 1);
    tree.leader = fork();
    if (tree.leader < 0) return write_record(&tree, 0, ended, 1);
    if (tree.leader == 0) become_program(&frame, guard, failure[1]);
    /* The program's streams must end when the tree does, and this end of the
     * pipe when the program is executed. */
    for (int fd = 0; fd <= STDERR_FILENO; ++fd) (void)close(fd);
    (void)close(failure[1]);
    (void)close(program_file);
    /* From the fork on, every way out of here goes through [end_tree]. */
    enum ending ending = watch(&tree, until);
    int clean = end_tree(&tree);
    if (ending == lost || !tree.reaped) return exit_lost;
    /* Every copy of the other end is closed: this read never waits. */
    char byte;
    ssize_t failed = read(failure[0], &byte, 1);
    if (failed < 0) return exit_lost;
    return write_record(&tree, failed == 0, ending, clean);
}

/* --- The probe --- */

/* Holds [held] open until it is killed, or for ten seconds. */
static _Noreturn void linger(int held)
{
    if (!handle(SIGALRM, SIG_DFL)) _exit(1);
    (void)alarm(10);
    if (write(held, "r", 1) != 1) _exit(1);
    for (;;) (void)pause();
}

static _Noreturn void probe_leader(int held)
{
    if (setsid() < 0) _exit(1);
    pid_t member = fork();
    if (member == 0) linger(held);
#if defined(__linux__)
    /* One that left the group and lost its parent. */
    if (prctl(PR_GET_NO_NEW_PRIVS, 0UL, 0UL, 0UL, 0UL) != 1) _exit(1);
    pid_t middle = member < 0 ? -1 : fork();
    if (middle == 0) {
        if (setsid() < 0) _exit(1);
        pid_t detached = fork();
        if (detached == 0) linger(held);
        _exit(detached < 0);
    }
    if (middle < 0) _exit(1);
#endif
    _exit(member < 0);
}

static int probe(void)
{
#if defined(__linux__)
    const int expected = 2;
#else
    const int expected = 1;
#endif
    struct tree tree = {0, 0, 0, 0};
    int held[2], ready = 0;
    int64_t until = now_ms() + probe_ms;
    char byte;
    if (pipe(held) || !nonblocking(held[0])) return exit_unproved;
    tree.leader = fork();
    if (tree.leader < 0) return exit_unproved;
    if (tree.leader == 0) probe_leader(held[1]);
    (void)close(held[1]);
    while (now_ms() < until && (ready < expected || look(tree.leader) == alive)) {
        ssize_t n = read(held[0], &byte, 1);
        if (n > 0) ++ready;
        else if (n == 0) break;
        else sleep_until(held[0], 0, until);
    }
    int clean = end_tree(&tree);
    if (!clean || ready != expected || !tree.others || !WIFEXITED(tree.status) || WEXITSTATUS(tree.status))
        return exit_unproved;
    /* The end of the pipe is a second proof: each member held it open. On macOS
     * a process can leave the group's count a little before its files close. */
    until = now_ms() + report_ms;
    ssize_t end;
    while ((end = read(held[0], &byte, 1)) < 0 && now_ms() < until) sleep_until(held[0], 0, until);
    if (end != 0) return exit_unproved;
    char line[32];
    int n = snprintf(line, sizeof(line), "v1 probe %s\n", clean_word);
    return n > 0 && (size_t)n < sizeof(line) && tell(line, (size_t)n) ? exit_reported : exit_record;
}

int main(int argc, char **argv)
{
    static const char refused[] = "v1 probe refused\n";
    int probing = argc == 2 && !strcmp(argv[1], "--probe"), status = exit_reported;
    if (!undumpable()) return exit_containment;
    if (!probing && (argc != 2 || strcmp(argv[1], "--run"))) return exit_usage;
    if (!descriptors(probing ? report : program_file)) return exit_descriptors;
    if (!isolate() || (!probing && !working_directory())) status = exit_isolation;
    else if (!contain()) status = exit_containment;
    else status = probing ? probe() : run();
    if (probing && status != exit_reported && status != exit_record) (void)tell(refused, sizeof(refused) - 1);
    return status;
}
