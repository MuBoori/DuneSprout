#define _GNU_SOURCE
#define _DARWIN_C_SOURCE 1
#include "mutual.h"
#include "profile_internal.h"
#include "identity.h"
#include "generation.h"
#include <openssl/err.h>
#include <arpa/inet.h>
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include "ipc_peer.h"
#ifdef FWPQ_OPERATOR
#include "private_generation.h"
#endif

enum { workers = 2, chunk = 16384, first_limit = 1024, life_seconds = 60 };
static const char socket_name[] = ".s.PGSQL.5432";

static int read_exact(int fd, unsigned char *data, size_t n)
{
    while (n) {
        ssize_t got = recv(fd, data, n, 0);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return 0;
        data += got; n -= (size_t)got;
    }
    return 1;
}

#ifdef FWPQ_OPERATOR
static int read_control(unsigned char *data, size_t n)
{
    while (n) {
        ssize_t got = read(STDIN_FILENO, data, n);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return 0;
        data += got;
        n -= (size_t)got;
    }
    return 1;
}

static int standby_policy(const struct generation *generation, struct sockaddr_in *source)
{
    unsigned char length[2];
    unsigned char descriptor[769];
    if (!read_control(length, sizeof(length))) return 0;
    size_t n = (size_t)length[0] * 256 + length[1];
    if (!n || n >= sizeof(descriptor) || !read_control(descriptor, n) || memchr(descriptor, 0, n))
        return 0;
    descriptor[n] = 0;
    return approved_private_generation((char *)descriptor, "FWPQ-STANDBY-READER-1", generation, source);
}
#endif

static uint32_t number(const unsigned char *bytes)
{
    uint32_t n;
    memcpy(&n, bytes, 4);
    return ntohl(n);
}

/* Accept only the fixed startup the framework's libpq can request. An independent
 * CancelRequest, SSLRequest or GSS request ends here, before opening a remote fd. */
static int local_startup(int fd, const char *login, const char *database)
{
    unsigned char data[first_limit];
    if (!read_exact(fd, data, 8)) return 0;
    uint32_t n = number(data);
    if (n < 9 || n > sizeof(data) || number(data + 4) != 196608 || !read_exact(fd, data + 8, n - 8))
        return 0;
    unsigned int fields = 0;
    size_t at = 8;
    while (at < n && data[at] != 0) {
        const char *key = (const char *)data + at;
        size_t k = strnlen(key, n - at);
        if (k == n - at) return 0;
        at += k + 1;
        const char *value = (const char *)data + at;
        size_t v = strnlen(value, n - at);
        if (v == n - at) return 0;
        at += v + 1;
        unsigned int bit = 0;
        if (!strcmp(key, "user") && !strcmp(value, login)) bit = 1;
        if (!strcmp(key, "database") && !strcmp(value, database)) bit = 2;
        if (!strcmp(key, "application_name") && !strcmp(value, "framework_runtime")) bit = 4;
        if (!strcmp(key, "client_encoding") && !strcmp(value, "UTF8")) bit = 8;
        if (!bit || (fields & bit)) return 0;
        fields |= bit;
    }
    return at + 1 == n && (fields & 3) == 3;
}
static short want(SSL *, int);
static int nonblock(int);
static int login_io(SSL *ssl, int remote, int local, int lifetime, unsigned char *data, size_t n, int writing)
{
    if (!mutual_wait(remote, POLLOUT, local, lifetime)) return 0;
    while (n) {
        size_t done;
        ERR_clear_error();
        int rc = writing ? SSL_write_ex(ssl, data, n, &done) : SSL_read_ex(ssl, data, n, &done);
        if (rc == 1) {
            if (done == 0 || done > n) return 0;
            data += done; n -= done;
        } else {
            short events = want(ssl, rc);
            if (!events || !mutual_wait(remote, events, local, lifetime)) return 0;
        }
    }
    return 1;
}

static int remote_login(struct profile_stream *s, int remote, int local, int lifetime,
                        const char *login, const char *database)
{
    const char *fields[] = {"user",login,"database",database,"application_name","framework_runtime","client_encoding","UTF8"};
    unsigned char startup[first_limit], auth[9];
    size_t used = 8;
    for (size_t i = 0; i < sizeof(fields)/sizeof(*fields); ++i) {
        size_t n = strlen(fields[i]) + 1;
        if (n >= sizeof(startup) - used) return 0;
        memcpy(startup + used, fields[i], n);
        used += n;
    }
    startup[used++] = 0;
    uint32_t n = htonl((uint32_t)used), version = htonl(196608);
    memcpy(startup, &n, 4); memcpy(startup + 4, &version, 4);
    return nonblock(remote) && login_io(s->ssl, remote, local, lifetime, startup, used, 1)
        && login_io(s->ssl, remote, local, lifetime, auth, sizeof(auth), 0)
        && !memcmp(auth, "R\0\0\0\10\0\0\0\0", 9);
}

struct buffer { unsigned char data[chunk]; size_t at, length; };
struct frame { unsigned char header[5]; unsigned int have; uint32_t remain; };

/* Consume frame boundaries without accumulating payloads. Only the initial
 * AuthOk is accepted. The application-facing stream cannot send any password. */
static int check_frames(struct frame *f, const unsigned char *data, size_t n, int front)
{
    while (n) {
        if (f->remain) {
            size_t k = n < f->remain ? n : f->remain;
            data += k; n -= k; f->remain -= (uint32_t)k;
        } else {
            size_t k = n < 5 - f->have ? n : 5 - f->have;
            memcpy(f->header + f->have, data, k);
            f->have += (unsigned int)k; data += k; n -= k;
            if (f->header[0] == 0 || (front ? !strchr("PBDECSHQX", f->header[0]) : f->header[0] == 'R'))
                return 0;
            if (f->have == 5) {
                uint32_t length = number(f->header + 1);
                if (length < 4 || length > 1024 * 1024) return 0;
                f->remain = length - 4;
                f->have = 0;
            }
        }
    }
    return 1;
}

static int socket_budget(int fd)
{
    const int options[] = {SO_RCVBUF, SO_SNDBUF};
    for (unsigned int i = 0; i < 2; ++i) {
        int bytes = 32768;
        socklen_t n = sizeof(bytes);
        if (setsockopt(fd, SOL_SOCKET, options[i], &bytes, n) != 0
            || getsockopt(fd, SOL_SOCKET, options[i], &bytes, &n) != 0 || n != sizeof(bytes)
            || bytes <= 0 || bytes > 65536) return 0;
    }
    return 1;
}

static int nonblock(int fd)
{
    int flags = fcntl(fd, F_GETFL);
    return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}
static short want(SSL *ssl, int rc)
{
    int e = SSL_get_error(ssl, rc);
    return e == SSL_ERROR_WANT_READ ? POLLIN : e == SSL_ERROR_WANT_WRITE ? POLLOUT : 0;
}
static int temporary_error(void)
{
    return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR;
}

static void relay(int local, int remote, int lifetime, struct profile_stream *s)
{
    struct buffer up = {0}, down = {.data={'R',0,0,0,8,0,0,0,0}, .length=9};
    struct frame front = {0}, back = {0};
    short want_read = POLLIN, want_write = POLLOUT;
    if (!nonblock(local) || !nonblock(remote)) return;
    for (;;) {
        struct pollfd io[] = {{local, (up.length ? 0 : POLLIN) | (down.length ? POLLOUT : 0), 0},
                              {remote, (down.length ? 0 : want_read) | (up.length ? want_write : 0), 0},
                              {lifetime, POLLIN, 0}};
        int buffered = !down.length && SSL_pending(s->ssl) > 0;
        int n = poll(io, 3, buffered ? 0 : -1);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 || io[2].revents || ((io[0].revents | io[1].revents) & (POLLHUP | POLLERR | POLLNVAL)))
            return;
        if (!up.length && (io[0].revents & POLLIN)) {
            ssize_t count = recv(local, up.data, sizeof(up.data), 0);
            if (count == 0 || (count < 0 && !temporary_error())) return;
            if (count > 0) {
                if (!check_frames(&front, up.data, (size_t)count, 1)) return;
                up.at = 0; up.length = (size_t)count;
            }
        }
        if (down.length && (io[0].revents & POLLOUT)) {
            ssize_t sent = send(local, down.data + down.at, down.length, 0);
            if (sent == 0 || (sent < 0 && !temporary_error())) return;
            if (sent > 0) { down.at += (size_t)sent; down.length -= (size_t)sent; }
        }
        if (up.length && (io[1].revents & want_write)) {
            size_t count;
            ERR_clear_error();
            int rc = SSL_write_ex(s->ssl, up.data + up.at, up.length, &count);
            if (rc == 1) {
                if (!count || count > up.length) return;
                up.at += count; up.length -= count; want_write = POLLOUT;
            } else if (!(want_write = want(s->ssl, rc))) return;
        }
        if (!down.length && (buffered || (io[1].revents & want_read))) {
            size_t count;
            ERR_clear_error();
            int rc = SSL_read_ex(s->ssl, down.data, sizeof(down.data), &count);
            if (rc == 1) {
                if (!count || !check_frames(&back, down.data, count, 0)) return;
                down.at = 0; down.length = count; want_read = POLLIN;
            } else if (!(want_read = want(s->ssl, rc))) return;
        }
    }
}

static int source_matches(int remote, const struct sockaddr_in *source)
{
    struct sockaddr_in bound;
    socklen_t length = sizeof(bound);
    return !getsockname(remote, (struct sockaddr *)&bound, &length)
        && length == sizeof(bound) && bound.sin_family == AF_INET
        && bound.sin_addr.s_addr == source->sin_addr.s_addr && bound.sin_port;
}

static void connection(int local, int directory, unsigned int port, int lifetime, const struct generation *g,
                       const struct sockaddr_in *source)
{
    alarm(5);
    const char *login = g ? g->login : PROFILE_LOGIN, *database = g ? g->database : PROFILE_DATABASE;
    if (!socket_budget(local) || !local_startup(local, login, database)) return;
    struct sockaddr_in addr = {.sin_family=AF_INET, .sin_port=htons((uint16_t)port),
                               .sin_addr={.s_addr=htonl(INADDR_LOOPBACK)}};
    if (g) addr = g->destination;
    int remote = socket(AF_INET, SOCK_STREAM, 0);
    int on = 1;
    if (remote < 0 || !socket_budget(remote) || setsockopt(remote, IPPROTO_TCP, TCP_NODELAY, &on, sizeof(on)) != 0
        || (source && bind(remote, (const struct sockaddr *)source, sizeof(*source)))
        || connect(remote, (struct sockaddr *)&addr, sizeof(addr)) != 0
        || (source && !source_matches(remote, source))) return;
    struct mutual_evidence evidence;
    struct profile_stream *s = g ? mutual_open_generation(remote, g, &evidence, local, lifetime)
        : mutual_open_for_client(remote, directory, PROFILE_SERVER_DNS, &evidence, local, lifetime);
    if (s && remote_login(s, remote, local, lifetime, login, database)) {
        alarm(life_seconds);
        relay(local, remote, lifetime, s);
    }
    profile_free(s);
    close(remote);
}

static int private_directory(const char *path)
{
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    struct stat st;
    if (fd >= 0 && fstat(fd, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == geteuid() && !(st.st_mode & 077))
        return fd;
    if (fd >= 0) close(fd);
    return -1;
}

static int wake_write = -1;
static void child_exit(int sig)
{
    int saved = errno;
    (void)sig;
    unsigned char notice = 1;
    if (wake_write >= 0) {
        /* Best effort: a full pipe is already readable. Even a lost wakeup
         * is bounded by the owner's 250 ms poll and unconditional waitpid. */
        ssize_t sent = write(wake_write, &notice, 1);
        (void)sent;
    }
    errno = saved;
}

static int close_extraneous(void)
{
#ifdef __APPLE__
    DIR *fds = opendir("/dev/fd");
#else
    DIR *fds = opendir("/proc/self/fd");
#endif
    if (!fds) return 0;
    int scanner = dirfd(fds);
    struct dirent *item;
    while ((item = readdir(fds)) != NULL) {
        char *end;
        long n = strtol(item->d_name, &end, 10);
        if (*end == 0 && n >= 3 && n <= INT_MAX && n != scanner) close((int)n);
    }
    return closedir(fds) == 0;
}

static int socket_identity(int directory, struct stat *st)
{
    int rc;
    do { rc = fstatat(directory, socket_name, st, AT_SYMLINK_NOFOLLOW); } while (rc && errno == EINTR);
    return rc == 0 && S_ISSOCK(st->st_mode) && st->st_uid == geteuid();
}

static int remove_bound(int directory, const struct stat *bound)
{
    struct stat current;
    if (!socket_identity(directory, &current)) return 0;
    if (current.st_dev != bound->st_dev || current.st_ino != bound->st_ino) return 0;
    int rc;
    do { rc = unlinkat(directory, socket_name, 0); } while (rc && errno == EINTR);
    return rc == 0;
}

int main(int argc, char **argv)
{
    /* stdin is a parent-owned lifetime pipe, stdout is a one-byte readiness pipe. */
    const struct generation *generation = NULL;
    const struct sockaddr_in *source = NULL;
#ifdef FWPQ_OPERATOR
    const int standby = argc == 8 && !strcmp(argv[7], "standby-reader");
    if (argc != 7 && !standby) return 2;
    long port = 0;
#else
    char *end;
    if (argc != 4) return 2;
    long port = strtol(argv[3], &end, 10);
    if (*end || port < 1 || port > 65535) return 2;
#endif
    pid_t owner = getppid();
    struct stat input, output;
    if (owner <= 1 || fstat(0, &input) || fstat(1, &output)
        || !S_ISFIFO(input.st_mode) || !S_ISFIFO(output.st_mode) || !close_extraneous()) return 2;
    struct rlimit limit = {32,32}, core = {0,0};
    if (setrlimit(RLIMIT_NOFILE, &limit) || setrlimit(RLIMIT_CORE, &core)) return 2;
    sigset_t empty;
    sigemptyset(&empty);
    if (sigprocmask(SIG_SETMASK, &empty, NULL) || signal(SIGALRM, SIG_DFL) == SIG_ERR
        || signal(SIGPIPE, SIG_IGN) == SIG_ERR) return 2;
    int root = private_directory(argv[1]);
#ifdef FWPQ_OPERATOR
    static struct generation frozen;
    struct sockaddr_in approved_source = {0};
    int loaded = standby ? generation_read_standby(&frozen, argv[2], argv[3], argv[4], argv[5], argv[6])
        : generation_read(&frozen, argv[2], argv[3], argv[4], argv[5], argv[6]);
    if (!loaded || !mutual_validate_generation(&frozen)) return 2;
    if (standby) {
        if (!standby_policy(&frozen, &approved_source)) return 2;
        source = &approved_source;
    }
    generation = &frozen;
    int credentials = -1;
#else
    int credentials = private_directory(argv[2]);
    if (credentials < 0) return 2;
#endif
    struct sockaddr_un addr = {.sun_family=AF_UNIX};
    memcpy(addr.sun_path, socket_name, sizeof(socket_name));
    int listener = socket(AF_UNIX, SOCK_STREAM, 0), lifespan[2];
    umask(077);
    int wake[2];
    if (root < 0 || listener < 0 || fchdir(root) || pipe(lifespan)
        || pipe(wake) || !nonblock(wake[0]) || !nonblock(wake[1])) return 2;
    wake_write = wake[1];
    struct sigaction action = {.sa_handler=child_exit, .sa_flags=SA_NOCLDSTOP};
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGCHLD, &action, NULL)) return 2;
    pid_t children[workers] = {0};
    struct stat bound;
    if (bind(listener, (struct sockaddr *)&addr, sizeof(addr)) || !socket_identity(root, &bound)) return 2;
    if (listen(listener, workers) || write(1, "R", 1) != 1) {
        close(listener);
        (void)remove_bound(root, &bound);
        return 2;
    }
    for (;;) {
        for (int i = 0; i < workers; ++i)
            if (children[i] > 0 && waitpid(children[i], NULL, WNOHANG) == children[i]) children[i] = 0;
        int slot = 0;
        while (slot < workers && children[slot] != 0) ++slot;
        /* At capacity, leave new clients in the bounded kernel accept backlog.
         * A worker exit immediately wakes this owner to reclaim its exact slot. */
        struct pollfd io[] = {{0, POLLIN, 0},{listener, slot < workers ? POLLIN : 0, 0},{wake[0], POLLIN, 0}};
        int rc = poll(io, 3, 250);
        if (rc < 0 && errno == EINTR) continue;
        if (rc < 0 || io[0].revents || getppid() != owner) break;
        if (io[2].revents) {
            unsigned char notices[32];
            while (read(wake[0], notices, sizeof(notices)) > 0) {}
        }
        if (!(io[1].revents & POLLIN) || slot == workers) continue;
        int local = accept(listener, NULL, NULL);
        if (local < 0) continue;
        if (designated_peer(local, owner)) {
            pid_t pid = fork();
            if (pid == 0) {
                close(wake[0]); close(wake[1]); wake_write = -1;
                close(listener); close(root); close(lifespan[1]); close(0); close(1);
                connection(local, credentials, (unsigned int)port, lifespan[0], generation, source);
                _exit(0);
            }
            if (pid > 0) children[slot] = pid;
        }
        close(local);
    }
    close(listener); close(lifespan[1]);
    for (int i = 0; i < workers; ++i) if (children[i] > 0) {
        kill(children[i], SIGKILL);
        while (waitpid(children[i], NULL, 0) < 0 && errno == EINTR) {}
    }
    return remove_bound(root, &bound) ? 0 : 2;
}
