#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int psk_offered, tickets_made;

static int hello(SSL *ssl, int *alert, void *argument)
{
    const unsigned char *bytes;
    size_t length;
    (void)alert; (void)argument;
    psk_offered = SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_psk, &bytes, &length);
    return SSL_CLIENT_HELLO_SUCCESS;
}

/* Called once for each session ticket the server puts in a message. */
static int ticket_made(SSL *ssl, void *argument)
{
    (void)ssl; (void)argument;
    ++tickets_made;
    return 1;
}

static int select_alpn(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                       const unsigned char *in, unsigned int inlen, void *argument)
{
    (void)ssl; (void)argument;
    for (unsigned int i = 0; i < inlen && i + 1u + in[i] <= inlen; i += 1u + in[i])
        if (in[i] == 8 && memcmp(in + i + 1, "http/1.1", 8) == 0) {
            *out = in + i + 1; *outlen = 8; return SSL_TLSEXT_ERR_OK;
        }
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

static SSL_CTX *context(const char *dir, int tickets, int alpn)
{
    char chain[2048], key[2048];
    snprintf(chain, sizeof(chain), "%s/server-chain.pem", dir);
    snprintf(key, sizeof(key), "%s/server.key", dir);
    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    if (!ctx || SSL_CTX_use_certificate_chain_file(ctx, chain) != 1
        || SSL_CTX_use_PrivateKey_file(ctx, key, SSL_FILETYPE_PEM) != 1 || SSL_CTX_check_private_key(ctx) != 1
        || SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION) != 1 || SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) != 1
        || SSL_CTX_set1_groups_list(ctx, "MLKEM768") != 1 || SSL_CTX_set1_sigalgs_list(ctx, "mldsa65") != 1
        || SSL_CTX_set_ciphersuites(ctx, "TLS_AES_256_GCM_SHA384") != 1
        || SSL_CTX_set_num_tickets(ctx, tickets ? 2 : 0) != 1 || SSL_CTX_set_max_early_data(ctx, 0) != 1) {
        SSL_CTX_free(ctx);
        return NULL;
    }
    SSL_CTX_set_session_cache_mode(ctx, tickets ? SSL_SESS_CACHE_SERVER : SSL_SESS_CACHE_OFF);
    if (!tickets) SSL_CTX_set_options(ctx, SSL_OP_NO_TICKET);
    else if (SSL_CTX_set_session_ticket_cb(ctx, ticket_made, NULL, NULL) != 1) { SSL_CTX_free(ctx); return NULL; }
    SSL_CTX_set_client_hello_cb(ctx, hello, NULL);
    if (alpn) SSL_CTX_set_alpn_select_cb(ctx, select_alpn, NULL);
    return ctx;
}

static char *find(char *haystack, size_t length, const char *needle)
{
    size_t n = strlen(needle);
    for (size_t i = 0; i + n <= length; ++i)
        if (strncasecmp(haystack + i, needle, n) == 0) return haystack + i;
    return NULL;
}

/* Read one request (head plus Content-Length body) and echo it to stdout. */
static int request(SSL *ssl)
{
    static char buffer[1 << 20];
    size_t total = 0;
    char *end = NULL;
    while (!(end = find(buffer, total, "\r\n\r\n"))) {
        size_t got = 0;
        if (total == sizeof(buffer) || SSL_read_ex(ssl, buffer + total, sizeof(buffer) - total, &got) != 1) return 0;
        total += got;
    }
    size_t head = (size_t)(end - buffer) + 4, body = 0;
    char *length = find(buffer, head, "\r\ncontent-length:");
    if (length) body = strtoul(length + 17, NULL, 10);
    while (total < head + body) {
        size_t got = 0;
        if (total == sizeof(buffer) || SSL_read_ex(ssl, buffer + total, sizeof(buffer) - total, &got) != 1) return 0;
        total += got;
    }
    printf("REQUEST %zu\n", total);
    fwrite(buffer, 1, total, stdout);
    fflush(stdout);
    return 1;
}

/* SEND <bytes> <pieces> <delay_ms> <close|hold|drop> followed by the bytes. */
static void respond(SSL *ssl, int fd)
{
    char command[128], mode[8];
    size_t bytes = 0, pieces = 1;
    unsigned delay = 0;
    if (!fgets(command, sizeof(command), stdin) ||
        sscanf(command, "SEND %zu %zu %u %7s", &bytes, &pieces, &delay, mode) != 4 || !pieces) return;
    char *data = malloc(bytes ? bytes : 1);
    if (!data || fread(data, 1, bytes, stdin) != bytes) { free(data); return; }
    for (size_t sent = 0, piece = 0; piece < pieces; ++piece) {
        size_t next = bytes * (piece + 1) / pieces, wrote = 0;
        if (next > sent && SSL_write_ex(ssl, data + sent, next - sent, &wrote) != 1) break;
        sent = next;
        struct timespec pause = {delay / 1000, (long)(delay % 1000) * 1000000L};
        if (delay) nanosleep(&pause, NULL);
    }
    free(data);
    if (!strcmp(mode, "hold") && fgets(command, sizeof(command), stdin)) { /* until CLOSE */ }
    if (strcmp(mode, "drop")) SSL_shutdown(ssl);
    close(fd);
}

/* parallel: a process per connection answers with a fixed response and prints
 * nothing, so that concurrent clients do not wait for each other (measure.py). */
static void answer(SSL_CTX *ctx, int listener, int fd)
{
    static const char response[] = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    if (fork() != 0) { close(fd); return; }
    close(listener);
    size_t wrote = 0;
    SSL *ssl = SSL_new(ctx);
    if (!freopen("/dev/null", "w", stdout)) _exit(1);
    if (ssl && SSL_set_fd(ssl, fd) == 1 && SSL_accept(ssl) == 1 && request(ssl)
        && SSL_write_ex(ssl, response, sizeof(response) - 1, &wrote) == 1) SSL_shutdown(ssl);
    _exit(0);
}

/* A listener on 127.0.0.1 and an ephemeral port. For dual, *other listens on
 * the same port of ::1; it stays -1 on a host without an IPv6 loopback. */
static int listen_local(int dual, int *other, struct sockaddr_in *local)
{
    for (int attempt = 0; attempt < 50; ++attempt) {
        socklen_t size = sizeof(*local);
        int listener = socket(AF_INET, SOCK_STREAM, 0), only = 1;
        *local = (struct sockaddr_in){.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        if (listener < 0 || bind(listener, (struct sockaddr *)local, size) || listen(listener, 128)
            || getsockname(listener, (struct sockaddr *)local, &size)) return -1;
        if (!dual) return listener;
        struct sockaddr_in6 six = {.sin6_family = AF_INET6, .sin6_addr = IN6ADDR_LOOPBACK_INIT,
                                   .sin6_port = local->sin_port};
        if ((*other = socket(AF_INET6, SOCK_STREAM, 0)) < 0) return listener;
        if (setsockopt(*other, IPPROTO_IPV6, IPV6_V6ONLY, &only, sizeof(only)) == 0
            && bind(*other, (struct sockaddr *)&six, sizeof(six)) == 0 && listen(*other, 16) == 0) return listener;
        int taken = errno == EADDRINUSE;
        close(*other);
        *other = -1;
        if (!taken) return listener;
        close(listener);
    }
    return -1;
}

int main(int argc, char **argv)
{
    if (argc != 4) return 2;
    signal(SIGPIPE, SIG_IGN);
    int tickets = !strcmp(argv[2], "tickets"), stall = !strcmp(argv[2], "stall");
    /* noalpn: a peer that negotiates no ALPN protocol at all. */
    int alpn = strcmp(argv[2], "noalpn") != 0;
    int connections = atoi(argv[3]), parallel = !strcmp(argv[2], "parallel");
    if (parallel) signal(SIGCHLD, SIG_IGN); /* children are not waited for */
    SSL_CTX *ctx = stall ? NULL : context(argv[1], tickets, alpn);
    /* dual: 127.0.0.1 and ::1 on one port; PEER names the family of each connection. */
    int dual = !strcmp(argv[2], "dual"), other = -1;
    struct sockaddr_in local;
    int listener = listen_local(dual, &other, &local);
    if ((!stall && !ctx) || listener < 0) { puts("FIXTURE_FAILED"); return 1; }
    printf("READY %u\n", ntohs(local.sin_port));
    fflush(stdout);
    for (int i = 0; i < connections; ++i) {
        struct pollfd ready[2] = {{listener, POLLIN, 0}, {other, POLLIN, 0}};
        if (dual && poll(ready, 2, -1) < 1) break;
        int six = dual && (ready[1].revents & POLLIN);
        int fd = accept(six ? other : listener, NULL, NULL);
        if (fd < 0) break;
        if (parallel) { answer(ctx, listener, fd); continue; }
        if (dual) printf("PEER %s\n", six ? "::1" : "127.0.0.1");
        if (stall) { char line[16]; if (!fgets(line, sizeof(line), stdin)) {} close(fd); continue; }
        SSL *ssl = SSL_new(ctx);
        psk_offered = 0;
        tickets_made = 0;
        if (!ssl || SSL_set_fd(ssl, fd) != 1 || SSL_accept(ssl) != 1) {
            printf("TLS_FAILED psk=%d\n", psk_offered);
        } else {
            printf("HANDSHAKE psk=%d resumed=%d", psk_offered, SSL_session_reused(ssl));
            if (tickets) printf(" tickets=%d", tickets_made);
            putchar('\n');
            fflush(stdout);
            if (request(ssl)) respond(ssl, fd); else close(fd);
            fd = -1;
        }
        fflush(stdout);
        SSL_free(ssl);
        if (fd >= 0) close(fd);
    }
    SSL_CTX_free(ctx);
    close(listener);
    if (other >= 0) close(other);
    return 0;
}
