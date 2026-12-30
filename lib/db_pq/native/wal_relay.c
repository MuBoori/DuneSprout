/* A bounded physical CopyBoth exchange after the approved startup and
 * IDENTIFY_SYSTEM. Separate qualification builds exercise the protocol gates. */
#if defined(FWPQ_WAL_INSTALLED) && \
    (!defined(FWPQ_WAL_BOUND_BUNDLE) || !defined(FWPQ_WAL_SUPERVISED) || !defined(FWPQ_WAL_STREAM))
#error "Installed WAL requires a purpose-bound bundle and both supervision grants"
#endif
#if defined(FWPQ_WAL_SUPERVISED) && !defined(FWPQ_WAL_STREAM)
#error "Supervised WAL requires the physical stream probe"
#endif
#define _GNU_SOURCE 1
#define _DARWIN_C_SOURCE 1
#define _POSIX_C_SOURCE 200809L
#include "identity.h"
#include "mutual.h"
#ifdef FWPQ_WAL_BOUND_BUNDLE
#include "generation.h"
#include <openssl/crypto.h>
#endif
#ifdef FWPQ_WAL_STREAM
#include "ipc_peer.h"
#include "profile_internal.h"
#include <inttypes.h>
#include <limits.h>
#include <poll.h>
#include <time.h>
#endif
#include <arpa/inet.h>
#include <errno.h>
#ifdef FWPQ_WAL_STREAM
#include <openssl/err.h>
#endif
#include <fcntl.h>
#include <inttypes.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

enum { startup_limit = 256, frame_limit = 8192, frame_count = 64 };
static const char application[] = "framework_wal_receiver";
#ifndef FWPQ_WAL_SERVER_CONTROL
static const char *physical_login = PROFILE_LOGIN;
#endif
#ifdef FWPQ_WAL_INSTALLED
enum { role_offset = 1 };
#else
enum { role_offset = 0 };
#endif
#ifdef FWPQ_WAL_SUPERVISED
static uint64_t supervision_deadline;

static int within_deadline(void)
{
    const uint64_t billion = 1000000000;
    struct timespec now;
    return supervision_deadline && !clock_gettime(CLOCK_MONOTONIC, &now) && now.tv_sec >= 0 &&
        ((uint64_t)now.tv_sec < supervision_deadline / billion ||
         ((uint64_t)now.tv_sec == supervision_deadline / billion &&
          (uint64_t)now.tv_nsec < supervision_deadline % billion));
}
#endif
#if defined(FWPQ_WAL_BOUND_BUNDLE) && defined(FWPQ_WAL_SUPERVISED)
enum { refused_tcp_exit = 5 };
static int identity_grant = -1;
static char verified_system[21], verified_timeline[11];

static int approve_identity(void)
{
    struct stat input, output;
    unsigned char grant;
    if (fstat(identity_grant, &input) || !S_ISFIFO(input.st_mode) ||
        fstat(STDOUT_FILENO, &output) || !S_ISFIFO(output.st_mode) ||
        printf("%s %s\n", verified_system, verified_timeline) < 0 || fflush(stdout)) return 0;
    ssize_t observed;
    do { observed = read(identity_grant, &grant, 1); } while (observed < 0 && errno == EINTR);
    close(identity_grant);
    return observed == 1 && grant == 1 && within_deadline();
}
#endif

static uint32_t number(const unsigned char *bytes)
{
    uint32_t value;
    memcpy(&value, bytes, sizeof(value));
    return ntohl(value);
}

#ifndef FWPQ_WAL_SERVER_CONTROL
static int read_exact(unsigned char *data, size_t size)
{
    while (size) {
        ssize_t n = read(STDIN_FILENO, data, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return 0;
        data += n;
        size -= (size_t)n;
    }
    return 1;
}

static int physical_startup(void)
{
    unsigned char data[startup_limit];
    if (!read_exact(data, 8)) return 0;
    size_t n = number(data);
    if (n < 9 || n > sizeof(data) || number(data + 4) != 196608 ||
        !read_exact(data + 8, n - 8)) return 0;
#ifndef FWPQ_WAL_STREAM
    unsigned char extra;
    if (read(STDIN_FILENO, &extra, 1) != 0) return 0;
#endif
    size_t offset = 8;
    unsigned seen = 0;
    while (offset < n && data[offset]) {
        const char *key = (const char *)data + offset;
        size_t k = strnlen(key, n - offset);
        if (k == n - offset) return 0;
        offset += k + 1;
        const char *value = (const char *)data + offset;
        size_t v = strnlen(value, n - offset);
        if (v == n - offset) return 0;
        offset += v + 1;
        unsigned field = 0;
        if (!strcmp(key, "user") && !strcmp(value, physical_login)) field = 1;
        if (!strcmp(key, "database") && !strcmp(value, "replication")) field = 2;
        if (!strcmp(key, "replication") && !strcmp(value, "true")) field = 4;
        if (!strcmp(key, "application_name") && !strcmp(value, application)) field = 8;
        if (!field || (seen & field)) return 0;
        seen |= field;
    }
    return offset + 1 == n && seen == 15;
}
#endif

static int remote_startup(struct profile_stream *stream)
{
#ifdef FWPQ_WAL_SERVER_CONTROL
    /* Separate fixed test binaries exercise rejection by the server hook. */
    const char *fields[] = {"user", PROFILE_LOGIN, "database", PROFILE_DATABASE,
#if FWPQ_WAL_SERVER_CONTROL == 2
                           "replication", "database",
#endif
                           "application_name", application};
#else
    const char *fields[] = {"user", physical_login, "database", "replication",
                           "replication", "true", "application_name", application};
#endif
    unsigned char packet[startup_limit];
    size_t used = 8;
    for (size_t i = 0; i < sizeof(fields)/sizeof(*fields); ++i) {
        size_t n = strlen(fields[i]) + 1;
        if (n >= sizeof(packet) - used) return 0;
        memcpy(packet + used, fields[i], n);
        used += n;
    }
    packet[used++] = 0;
    uint32_t n = htonl((uint32_t)used), version = htonl(196608);
    memcpy(packet, &n, 4);
    memcpy(packet + 4, &version, 4);
    return profile_send(stream, packet, used);
}

static int frame(struct profile_stream *stream, unsigned char *tag,
                 unsigned char body[frame_limit], size_t *size)
{
    unsigned char header[5];
    if (!profile_receive(stream, header, sizeof(header))) return 0;
    uint32_t n = number(header + 1);
    if (n < 4 || n - 4 > frame_limit) return 0;
    *tag = header[0];
    *size = n - 4;
    return profile_receive(stream, body, *size);
}

#ifdef FWPQ_WAL_SERVER_CONTROL
static int auth_refused(struct profile_stream *stream)
{
    unsigned char tag, body[frame_limit];
    size_t n;
    if (!frame(stream, &tag, body, &n) || tag != 'E') return 0;
    int state = 0, reason = 0;
    for (size_t p = 0; p < n;) {
        unsigned char key = body[p++];
        if (!key) return p == n && state && reason;
        size_t length = strnlen((const char *)body + p, n - p);
        if (length == n - p) return 0;
        if (key == 'C') state = length == 5 && !memcmp(body + p, "28000", 5);
        if (key == 'M') reason = !strcmp((const char *)body + p, "FWPQ login profile refused");
        p += length + 1;
    }
    return 0;
}
#else
#ifdef FWPQ_WAL_STREAM
#define WAL_TRANSCRIPT 32768
struct transcript { unsigned char bytes[WAL_TRANSCRIPT]; size_t size; };

static int write_exact(const unsigned char *data, size_t n)
{
    while (n) {
        ssize_t put = write(STDIN_FILENO, data, n);
        if (put < 0 && errno == EINTR) continue;
        if (put <= 0) return 0;
        data += put;
        n -= (size_t)put;
    }
    return 1;
}

static void header(unsigned char bytes[5], unsigned char tag, size_t n)
{
    bytes[0] = tag;
    uint32_t length = htonl((uint32_t)(n + 4));
    memcpy(bytes + 1, &length, 4);
}

static int append(struct transcript *saved, unsigned char tag, const unsigned char *body, size_t n)
{
    if (n + 5 > sizeof(saved->bytes) - saved->size) return 0;
    header(saved->bytes + saved->size, tag, n);
    memcpy(saved->bytes + saved->size + 5, body, n);
    saved->size += n + 5;
    return 1;
}
#endif

static int authenticated(struct profile_stream *stream
#ifdef FWPQ_WAL_STREAM
        , struct transcript *saved
#endif
        )
{
    int auth = 0;
    for (int attempt = 0; attempt < frame_count; ++attempt) {
        unsigned char tag, body[frame_limit];
        size_t n;
        if (!frame(stream, &tag, body, &n)) return 0;
#ifdef FWPQ_WAL_STREAM
        if (tag != 'K' && !append(saved, tag, body, n)) return 0;
#endif
        if (!auth) {
            if (tag != 'R' || n != 4 || number(body)) return 0;
            auth = 1;
        } else if (tag == 'Z') return n == 1 && body[0] == 'I';
        else if (tag != 'S' && tag != 'K') return 0;
    }
    return 0;
}

static int lsn(const unsigned char *bytes, size_t n, uint64_t *position)
{
    const unsigned char *split = memchr(bytes, '/', n);
    if (!split) return 0;
    size_t high = (size_t)(split - bytes);
    if (!high || high > 8 || n <= high + 1 || n - high - 1 > 8) return 0;
    uint64_t value = 0;
    uint64_t upper = 0;
    for (size_t i = 0; i < n; ++i) {
        unsigned char c = bytes[i];
        if (i == high) { upper = value; value = 0; }
        else if (c >= '0' && c <= '9') value = (value << 4) | (c - '0');
        else if (c >= 'A' && c <= 'F') value = (value << 4) | (c - 'A' + 10);
        else return 0;
    }
    *position = (upper << 32) | value;
    return 1;
}

static int identify_row(const unsigned char *body, size_t n, const char *system,
                        const char *timeline, uint64_t *flush)
{
    if (n < 2 || body[0] || body[1] != 4) return 0;
    size_t p = 2;
    for (int i = 0; i < 3; ++i) {
        if (n - p < 4) return 0;
        size_t size = number(body + p);
        p += 4;
        if (size > n - p) return 0;
        if (i < 2) {
            const char *expected = i == 0 ? system : timeline;
            if (size != strlen(expected) || memcmp(body + p, expected, size)) return 0;
#if defined(FWPQ_WAL_BOUND_BUNDLE) && defined(FWPQ_WAL_SUPERVISED)
            char *observed = i == 0 ? verified_system : verified_timeline;
            memcpy(observed, body + p, size);
            observed[size] = 0;
#endif
        } else if (!lsn(body + p, size, flush)) return 0;
        p += size;
    }
    /* This field must be NULL for a physical replication connection. */
    return n - p == 4 && number(body + p) == UINT32_MAX;
}

static int identify(struct profile_stream *stream, const char *system, const char *timeline
#ifdef FWPQ_WAL_STREAM
        , struct transcript *saved, uint64_t *verified_flush
#endif
        )
{
#ifdef FWPQ_WAL_STREAM
    uint64_t *flush = verified_flush;
#else
    uint64_t verified_flush;
    uint64_t *flush = &verified_flush;
#endif
    const unsigned char query[] = "Q\0\0\0\24IDENTIFY_SYSTEM";
    if (!profile_send(stream, query, sizeof(query))) return 0;
    const unsigned char expected[] = {'T', 'D', 'C', 'Z'};
    for (size_t i = 0; i < sizeof(expected); ++i) {
        unsigned char tag, body[frame_limit];
        size_t n;
        if (!frame(stream, &tag, body, &n) || tag != expected[i]) return 0;
#ifdef FWPQ_WAL_STREAM
        if (!append(saved, tag, body, n)) return 0;
#endif
        if (tag == 'T' && (n < 2 || body[0] || body[1] != 4)) return 0;
        if (tag == 'D' && !identify_row(body, n, system, timeline, flush)) return 0;
        if (tag == 'C' && (n != sizeof("IDENTIFY_SYSTEM") || memcmp(body, "IDENTIFY_SYSTEM", n))) return 0;
        if (tag == 'Z' && (n != 1 || body[0] != 'I')) return 0;
    }
    return 1;
}

static int decimal(const char *text, size_t maximum)
{
    size_t n = strlen(text);
    return n > 0 && n <= maximum && strspn(text, "0123456789") == n;
}
#endif

#ifdef FWPQ_WAL_STREAM
#include "wal_stream.h"
#endif

#ifndef FWPQ_WAL_BOUND_BUNDLE
static int approved_port(int directory, uint16_t port)
{
    int fd = openat(directory, "endpoint.port", O_NOFOLLOW | O_NONBLOCK | O_RDONLY);
    if (fd < 0) return 0;
    struct stat st;
    unsigned char value[3];
    uint16_t network = htons(port);
    int ok = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
        (st.st_mode & 077) == 0 && st.st_nlink == 1 && st.st_size == 2 &&
        read(fd, value, sizeof(value)) == 2 && !memcmp(value, &network, 2);
    close(fd);
    return ok;
}

#endif

#ifdef FWPQ_WAL_INSTALLED
#include "wal_private_stage.h"
#endif

int main(int argc, char **argv)
{
#ifdef FWPQ_WAL_SERVER_CONTROL
    if (argc != 3) return 2;
#elif defined(FWPQ_WAL_STREAM)
#ifdef FWPQ_WAL_SUPERVISED
#ifdef FWPQ_WAL_BOUND_BUNDLE
    int expected = 10 + role_offset;
#ifdef FWPQ_WAL_INSTALLED
    int stage_private = argc == expected + 1 && !strcmp(argv[expected], "stage-private");
    int live_private = argc == expected + 1 && !strcmp(argv[expected], "serve-private");
    if (stage_private || live_private) ++expected;
    else if (argc == expected + 2 && !strcmp(argv[expected], "rotate")) {
        const char *resume = argv[expected + 1];
        if (strcmp(resume, "-")) {
            if (strlen(resume) != 18 || (resume[0] != '=' && resume[0] != '>') ||
                !lsn((const unsigned char *)resume + 1, 17, &rotation_resume) ||
                !rotation_resume || rotation_resume % rotation_segment) return 2;
            rotation_exact = resume[0] == '=';
        }
        rotation_enabled = 1;
        expected += 2;
    }
#endif
    if (argc != expected || !decimal(argv[9 + role_offset], 10)) return 2;
    long proof_fd = strtol(argv[9 + role_offset], NULL, 10);
    if (proof_fd < 3 || proof_fd > INT_MAX) return 2;
    identity_grant = (int)proof_fd;
#else
    if (argc != 8) return 2;
#endif
    if (!decimal(argv[6 + role_offset], 10) || !decimal(argv[7 + role_offset], 20)) return 2;
#else
    if (argc != 6) return 2;
#endif
    if (!decimal(argv[3], 20) || !decimal(argv[4], 10) || !decimal(argv[5 + role_offset], 10)) return 2;
#ifdef FWPQ_WAL_INSTALLED
    physical_login = argv[5];
    if (strlen(physical_login) < 1 || strlen(physical_login) > 63) return 2;
#endif
    long peer = strtol(argv[5 + role_offset], NULL, 10);
    if (peer < 2 || peer > INT_MAX) return 2;
#ifndef FWPQ_WAL_SUPERVISED
    if (!designated_peer(STDIN_FILENO, (pid_t)peer)) return 2;
#endif
#else
#ifdef FWPQ_WAL_BOUND_BUNDLE
    if (argc != 6) return 2;
#else
    if (argc != 5) return 2;
#endif
    if (!decimal(argv[3], 20) || !decimal(argv[4], 10)) return 2;
#endif
    struct rlimit core = {0, 0};
    if (setrlimit(RLIMIT_CORE, &core) || signal(SIGPIPE, SIG_IGN) == SIG_ERR) return 2;
#ifdef FWPQ_WAL_INSTALLED
    if (rotation_enabled || live_private) {
        struct sigaction disposition = {0};
        sigset_t signals;
        disposition.sa_handler = SIG_DFL;
        if (sigemptyset(&disposition.sa_mask) || sigemptyset(&signals) || sigaddset(&signals, SIGALRM) ||
            sigaction(SIGALRM, &disposition, NULL) || sigprocmask(SIG_UNBLOCK, &signals, NULL)) return 2;
    }
#endif
    alarm(8);
#ifdef FWPQ_WAL_SUPERVISED
    /* A late process launch cannot authorize the socket or remote proof.
     * Only the supervising process owns the write end of this pipe. */
    long grant_fd = strtol(argv[6 + role_offset], NULL, 10);
    struct stat grant_info;
    unsigned char grant;
    ssize_t received;
    if (grant_fd < 3 || grant_fd > INT_MAX || fstat((int)grant_fd, &grant_info) ||
        !S_ISFIFO(grant_info.st_mode)) return 2;
    do { received = read((int)grant_fd, &grant, 1); } while (received < 0 && errno == EINTR);
    close((int)grant_fd);
    if (received != 1 || grant != 1) {
        fputs("supervision_grant_refused\n", stderr);
        return 2;
    }
    errno = 0;
    supervision_deadline = strtoull(argv[7 + role_offset], NULL, 10);
    if (errno || !within_deadline()) {
        fputs("supervision_deadline_refused\n", stderr);
        return 2;
    }
    if (!designated_peer(STDIN_FILENO, (pid_t)peer)) return 2;
#endif
#ifndef FWPQ_WAL_SERVER_CONTROL
    if (!physical_startup()) {
#ifdef FWPQ_WAL_STREAM
        fputs("physical_startup_refused\n", stderr);
#else
        puts("physical_startup_refused");
#endif
        return 2;
    }
#endif
#ifdef FWPQ_WAL_BOUND_BUNDLE
    static struct generation bundle;
    const char *sequence = argv[
#ifdef FWPQ_WAL_SUPERVISED
        8 + role_offset
#else
        5
#endif
    ];
    if (!generation_read_physical(&bundle, argv[1], argv[2], sequence, physical_login)
#ifdef FWPQ_WAL_INSTALLED
        || (!stage_private && !live_private && ntohl(bundle.destination.sin_addr.s_addr) != INADDR_LOOPBACK)
#else
        || ntohl(bundle.destination.sin_addr.s_addr) != INADDR_LOOPBACK
        || strcmp(bundle.dns, PROFILE_SERVER_DNS) || strcmp(bundle.client_cn, PROFILE_CLIENT_CN)
#endif
        || !mutual_validate_generation(&bundle)) {
        OPENSSL_cleanse(&bundle, sizeof(bundle));
#ifdef FWPQ_WAL_STREAM
        fputs("physical_bundle_refused\n", stderr);
#else
        puts("physical_bundle_refused");
#endif
        return 2;
    }
#ifdef FWPQ_WAL_INSTALLED
    struct sockaddr_in source = {0};
    if (stage_private || live_private) {
        int prepared = private_stage(5, &bundle, &source);
        if (stage_private || !prepared) {
            OPENSSL_cleanse(&bundle, sizeof(bundle));
            return prepared ? 7 : 2;
        }
    }
#endif
    struct sockaddr_in address = bundle.destination;
#else
    char *end;
    long port = strtol(argv[2], &end, 10);
    if (!argv[2][0] || *end || port < 1 || port > 65535) return 2;
    int credentials = open(argv[1], O_NOFOLLOW | O_DIRECTORY | O_RDONLY);
    struct stat st;
    if (credentials < 0 || fstat(credentials, &st) ||
        st.st_uid != geteuid() || (st.st_mode & 077)) return 2;
    if (!approved_port(credentials, (uint16_t)port)) {
#ifdef FWPQ_WAL_STREAM
        fputs("endpoint_refused\n", stderr);
#else
        puts("endpoint_refused");
#endif
        close(credentials);
        return 2;
    }
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port),
                                  .sin_addr = {.s_addr = htonl(INADDR_LOOPBACK)}};
#endif
    int fd = socket(AF_INET, SOCK_STREAM, 0);
#ifdef FWPQ_WAL_INSTALLED
    if (live_private && (fd < 0 || bind(fd, (const struct sockaddr *)&source, sizeof(source)))) {
        if (fd >= 0) close(fd);
        OPENSSL_cleanse(&bundle, sizeof(bundle));
        return 2;
    }
#endif
#ifdef FWPQ_WAL_SUPERVISED
    if (!within_deadline()) {
        if (fd >= 0) close(fd);
#ifdef FWPQ_WAL_BOUND_BUNDLE
        OPENSSL_cleanse(&bundle, sizeof(bundle));
#else
        close(credentials);
#endif
        fputs("supervision_deadline_refused\n", stderr);
        return 2;
    }
#endif
    if (fd < 0 || connect(fd, (struct sockaddr *)&address, sizeof(address))) {
#if defined(FWPQ_WAL_BOUND_BUNDLE) && defined(FWPQ_WAL_SUPERVISED)
        int refused = fd >= 0 && errno == ECONNREFUSED;
#endif
#ifdef FWPQ_WAL_BOUND_BUNDLE
        OPENSSL_cleanse(&bundle, sizeof(bundle));
#else
        close(credentials);
#endif
        if (fd >= 0) close(fd);
#if defined(FWPQ_WAL_BOUND_BUNDLE) && defined(FWPQ_WAL_SUPERVISED)
        if (refused) return refused_tcp_exit;
#endif
        return 2;
    }
#ifdef FWPQ_WAL_INSTALLED
    if (live_private) {
        struct sockaddr_in bound;
        socklen_t length = sizeof(bound);
        if (!within_deadline() || getsockname(fd, (struct sockaddr *)&bound, &length)
            || length != sizeof(bound) || bound.sin_family != AF_INET
            || bound.sin_addr.s_addr != source.sin_addr.s_addr || !bound.sin_port) {
            close(fd);
            OPENSSL_cleanse(&bundle, sizeof(bundle));
            return 2;
        }
    }
#endif
    struct mutual_evidence evidence = {0};
#ifdef FWPQ_WAL_BOUND_BUNDLE
#ifdef FWPQ_WAL_STREAM
    struct profile_stream *stream = mutual_open_generation(fd, &bundle, &evidence, STDIN_FILENO, -1);
#else
    struct profile_stream *stream = mutual_open_generation(fd, &bundle, &evidence, -1, -1);
#endif
    OPENSSL_cleanse(&bundle, sizeof(bundle));
#else
#ifdef FWPQ_WAL_STREAM
    struct profile_stream *stream = mutual_open_for_client(fd, credentials, PROFILE_SERVER_DNS,
                                                           &evidence, STDIN_FILENO, -1);
#else
    struct profile_stream *stream = mutual_open(fd, credentials, PROFILE_SERVER_DNS, &evidence);
#endif
    close(credentials);
#endif
    if (!stream) {
        const char *reason = !evidence.key_selected && !evidence.proof_built && !evidence.release_started ?
            "tls_refused_before_proof" : "tls_refused";
#ifdef FWPQ_WAL_STREAM
        fprintf(stderr, "%s\n", reason);
#else
        puts(reason);
#endif
        close(fd);
        return 3;
    }
    int accepted = remote_startup(stream);
#ifdef FWPQ_WAL_SERVER_CONTROL
    accepted = accepted && auth_refused(stream);
#elif defined(FWPQ_WAL_STREAM)
    if (accepted) accepted = stream_wal(stream, fd, argv[3], argv[4]);
#else
    accepted = accepted && authenticated(stream) && identify(stream, argv[3], argv[4]);
#endif
    profile_free(stream);
    close(fd);
    if (!accepted) return 4;
    if (accepted == 2) return 6;
#ifdef FWPQ_WAL_SERVER_CONTROL
    puts("server_refused_nonphysical_mode");
#elif !defined(FWPQ_WAL_STREAM)
    puts("physical_principal_identified");
#endif
    return 0;
}
