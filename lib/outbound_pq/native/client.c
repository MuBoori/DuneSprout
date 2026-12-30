#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#include "cert_policy.h"
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/provider.h>
#include <openssl/tls1.h>
#include <openssl/x509v3.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#if OPENSSL_VERSION_MAJOR != 3 || OPENSSL_VERSION_MINOR != 5 || OPENSSL_VERSION_PATCH != 10
#error "The PQ outbound client requires OpenSSL 3.5.10+ds.1"
#endif
_Static_assert(__builtin_strcmp(OPENSSL_FULL_VERSION_STR, "3.5.10+ds.1") == 0,
               "missing OpenSSL backports");

extern char **environ;

/* stdout's file status flags before connection mode made it non-blocking
 * (E7); restored before exit. -1 while unchanged. */
static int stdout_flags = -1;

enum { material_limit = 32768, peer_list_limit = 65536, max_chain = 5, relay_chunk = 16384 };
/* Exit status after PROFILE_OK (E6). Only exit_complete means the peer ended
 * with close_notify after the whole request was sent; exit_unclean (EOF
 * without close_notify, a TLS error or a peer close during the request) and
 * exit_deadline (the total deadline expired) are never success. Before
 * PROFILE_OK every failure exits with exit_failed. */
enum { exit_complete = 0, exit_failed = 1, exit_unclean = 2, exit_deadline = 3 };
static const unsigned long request_limit = 16UL * 1024 * 1024 + 65536;
static const unsigned long response_limit = 64UL * 1024 * 1024 + 1024 * 1024;
static const unsigned char alpn_wire[] = {8, 'h', 't', 't', 'p', '/', '1', '.', '1'};

struct client {
    OSSL_LIB_CTX *library;
    OSSL_PROVIDER *provider;
    SSL_CTX *context;
    SSL *ssl;
    X509 *root;
    X509_CRL *crl;
    const char *reason;
    int verified_path;
    int fd;
};

static int64_t now_ms(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) return -1;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static int write_all(int fd, const void *data, size_t size)
{
    const unsigned char *bytes = data;
    while (size) {
        ssize_t n = write(fd, bytes, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return 0;
        bytes += n;
        size -= (size_t)n;
    }
    return 1;
}

static int wait_fd(int fd, short events, int64_t deadline);

/* The whole frame, or 0 on end of input, an error or the deadline (E7). */
static int read_all(int fd, void *data, size_t size, int64_t deadline)
{
    unsigned char *bytes = data;
    while (size) {
        if (wait_fd(fd, POLLIN, deadline) != 1) return 0;
        ssize_t n = read(fd, bytes, size);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return 0;
        bytes += n;
        size -= (size_t)n;
    }
    return 1;
}

static void status(const char *line) { (void)write_all(STDOUT_FILENO, line, strlen(line)); }

static void refuse(const char *reason)
{
    char line[64];
    int n = snprintf(line, sizeof(line), "REFUSED %s\n", reason);
    if (n > 0 && (size_t)n < sizeof(line)) status(line);
}

/* Only the fixed allow-list reaches the helper; proxy variables and any
 * other setting are refused before OpenSSL starts (spec S6). */
static int fixed_environment(void)
{
    for (char **entry = environ; entry && *entry; ++entry)
        if (strcmp(*entry, "LC_ALL=C") && strcmp(*entry, "OPENSSL_CONF=/dev/null")) return 0;
    return 1;
}

/* Exactly the numeric IPv4 or IPv6 text OCaml checked: hex digits, dots and
 * colons only (no zone index, no name), accepted by inet_pton (E6), and in its
 * one canonical form, the text inet_ntop gives back for those bytes (E7): no
 * leading zeros, lower case, RFC 5952 compression and ::ffff:a.b.c.d. This is
 * the form Address.to_text produces. */
static int numeric_address(const char *text)
{
    unsigned char raw[sizeof(struct in6_addr)];
    char canonical[INET6_ADDRSTRLEN];
    int family = AF_INET;
    if (!*text || text[strspn(text, "0123456789abcdefABCDEF:.")]) return 0;
    if (inet_pton(AF_INET, text, raw) != 1) {
        family = AF_INET6;
        if (inet_pton(AF_INET6, text, raw) != 1) return 0;
    }
    return inet_ntop(family, raw, canonical, sizeof(canonical)) != NULL && strcmp(canonical, text) == 0;
}

static int number(const char *text, unsigned long low, unsigned long high, unsigned long *out)
{
    size_t n = strlen(text);
    unsigned long value = 0;
    if (!n || n > 9 || (n > 1 && text[0] == '0')) return 0;
    for (size_t i = 0; i < n; ++i) {
        if (text[i] < '0' || text[i] > '9') return 0;
        value = value * 10 + (unsigned long)(text[i] - '0');
    }
    if (value < low || value > high) return 0;
    *out = value;
    return 1;
}

/* The kernel's list of this process's open descriptors. */
#if defined(__linux__)
static const char descriptor_list[] = "/proc/self/fd";
#else
static const char descriptor_list[] = "/dev/fd";
#endif

/* Close every descriptor above 2 that the parent left open across exec (E9):
 * only stdin, stdout and stderr are the helper's. The list is read from the
 * kernel, so a descriptor above the current soft limit is closed too. Closing
 * while listing may skip an entry, so passes repeat until one finds nothing.
 * 1 when nothing else is open; 0 (the helper must refuse to run) when the
 * list cannot be read, is not this process's own (it lacks the descriptor
 * that reads it), or never becomes clean. */
static int close_inherited(void)
{
    for (int pass = 0; pass < 16; ++pass) {
        DIR *list = opendir(descriptor_list);
        if (!list) return 0;
        int self = dirfd(list), good = 1, own = 0, found = 0;
        for (;;) {
            unsigned long fd = 0;
            errno = 0;
            const struct dirent *entry = readdir(list);
            if (!entry) { good = good && errno == 0; break; }
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
            if (!number(entry->d_name, 0, INT_MAX, &fd)) good = 0;
            else if ((int)fd == self) own = 1;
            else if (fd > STDERR_FILENO) { found = 1; (void)close((int)fd); }
        }
        if (closedir(list) != 0 || !good || !own) return 0;
        if (!found) return 1;
    }
    return 0;
}

/* The same rule as canonical_dns in lib/http_pq/native/server.c. */
static int canonical_dns(const char *name)
{
    size_t length = strlen(name), label = 0;
    int letter = 0;
    if (!length || length > 253) return 0;
    for (size_t i = 0; i < length; ++i) {
        char c = name[i];
        if (c == '.') {
            if (!label || name[i - 1] == '-') return 0;
            label = 0;
        } else {
            int alpha = c >= 'a' && c <= 'z';
            if ((!alpha && !(c >= '0' && c <= '9') && c != '-') || (!label && c == '-') || ++label > 63) return 0;
            letter |= alpha;
        }
    }
    return letter && label && name[length - 1] != '-';
}

static unsigned char *framed(size_t *length, int64_t deadline)
{
    unsigned char prefix[4];
    if (!read_all(STDIN_FILENO, prefix, sizeof(prefix), deadline)) return NULL;
    size_t n = ((size_t)prefix[0] << 24) | ((size_t)prefix[1] << 16) | ((size_t)prefix[2] << 8) | prefix[3];
    if (n > material_limit) return NULL;
    unsigned char *bytes = malloc(n ? n : 1);
    if (!bytes || (n && !read_all(STDIN_FILENO, bytes, n, deadline))) { free(bytes); return NULL; }
    *length = n;
    return bytes;
}

/* The first OpenSSL call: no configuration file is ever read, whatever the
 * environment holds or the static build's OPENSSLDIR names. */
static int library(struct client *c)
{
    if (OPENSSL_init_ssl(OPENSSL_INIT_NO_LOAD_CONFIG, NULL) != 1) return 0;
    if (OPENSSL_version_major() != 3 || OPENSSL_version_minor() != 5 || OPENSSL_version_patch() != 10
        || strcmp(OpenSSL_version(OPENSSL_FULL_VERSION_STRING), "3.5.10+ds.1") != 0) return 0;
    c->library = OSSL_LIB_CTX_new();
    return c->library && (c->provider = OSSL_PROVIDER_load(c->library, "default")) != NULL;
}

static int algorithms(struct client *c)
{
#if defined(FRAMEWORK_OUTBOUND_TEST_PROVIDER_WITHOUT_MLKEM)
    const char *kem_name = "ML-KEM-768-UNAVAILABLE";
#else
    const char *kem_name = "ML-KEM-768";
#endif
    EVP_PKEY_CTX *sig = EVP_PKEY_CTX_new_from_name(c->library, "ML-DSA-65", "provider=default");
    EVP_PKEY_CTX *kem = EVP_PKEY_CTX_new_from_name(c->library, kem_name, "provider=default");
    int good = sig != NULL && kem != NULL;
    EVP_PKEY_CTX_free(sig);
    EVP_PKEY_CTX_free(kem);
    return good;
}

/* The same profile values as the PostgreSQL client profile (profile_create),
 * with ALPN http/1.1. */
static int context(struct client *c)
{
    c->context = SSL_CTX_new_ex(c->library, "provider=default", TLS_client_method());
    if (!c->context
        || SSL_CTX_set_min_proto_version(c->context, TLS1_3_VERSION) != 1
        || SSL_CTX_set_max_proto_version(c->context, TLS1_3_VERSION) != 1
        || SSL_CTX_set_ciphersuites(c->context, "TLS_AES_256_GCM_SHA384") != 1
        || SSL_CTX_set1_groups_list(c->context, "MLKEM768") != 1
        || SSL_CTX_set1_sigalgs_list(c->context, "mldsa65") != 1
        || SSL_CTX_set_max_early_data(c->context, 0) != 1
        || SSL_CTX_set_alpn_protos(c->context, alpn_wire, sizeof(alpn_wire)) != 0) return 0;
    SSL_CTX_set_options(c->context, SSL_OP_NO_TICKET);
    SSL_CTX_set_session_cache_mode(c->context, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_max_cert_list(c->context, peer_list_limit);
    SSL_CTX_set_verify_depth(c->context, max_chain - 2);
    return (SSL_CTX_get_options(c->context) & SSL_OP_NO_TICKET)
        && SSL_CTX_get_session_cache_mode(c->context) == SSL_SESS_CACHE_OFF
        && SSL_CTX_get_max_cert_list(c->context) == peer_list_limit;
}

static const char *material(struct client *c, const unsigned char *root, size_t root_len,
                            const unsigned char *crl, size_t crl_len)
{
    const unsigned char *cursor = root;
    c->root = X509_new_ex(c->library, "provider=default");
    if (!root_len || !c->root || !d2i_X509(&c->root, &cursor, (long)root_len) || cursor != root + root_len)
        return "malformed";
    if (!profile_cert(c->root)) return "root_algorithm";
    if (X509_check_ca(c->root) != 1) return "root_not_ca";
    if (X509_self_signed(c->root, 1) != 1) return "root_self_signature";
    /* A root outside its validity period could never verify a chain (E6). */
    const ASN1_TIME *not_before = X509_get0_notBefore(c->root), *not_after = X509_get0_notAfter(c->root);
    if (!not_before || !not_after || X509_cmp_current_time(not_before) >= 0 || X509_cmp_current_time(not_after) <= 0)
        return "root_validity";
    if (!crl_len) return NULL;
    /* Parsed in the helper's own library context, like the root, so the CRL
     * never touches the default context (E7). */
    cursor = crl;
    c->crl = X509_CRL_new_ex(c->library, "provider=default");
    if (!c->crl || !d2i_X509_CRL(&c->crl, &cursor, (long)crl_len) || cursor != crl + crl_len) return "crl_malformed";
    const X509_ALGOR *algorithm = NULL;
    X509_CRL_get0_signature(c->crl, NULL, &algorithm);
    if (!exact_algorithm(algorithm)) return "crl_algorithm";
    if (X509_NAME_cmp(X509_CRL_get_issuer(c->crl), X509_get_subject_name(c->root)) != 0
        || X509_CRL_verify(c->crl, X509_get0_pubkey(c->root)) != 1) return "crl_signature";
    const ASN1_TIME *last = X509_CRL_get0_lastUpdate(c->crl), *next = X509_CRL_get0_nextUpdate(c->crl);
    if (!last || !next || X509_cmp_current_time(last) >= 0 || X509_cmp_current_time(next) <= 0) return "crl_stale";
    return NULL;
}

static int classical_algorithm(const X509_ALGOR *algorithm)
{
    const ASN1_OBJECT *oid = NULL;
    if (algorithm == NULL) return 0;
    X509_ALGOR_get0(&oid, NULL, NULL, algorithm);
    int nid = oid ? OBJ_obj2nid(oid) : NID_undef, key = NID_undef;
    if (nid != NID_undef && OBJ_find_sigid_algs(nid, NULL, &key) && key != NID_undef) nid = key;
    return nid == NID_rsaEncryption || nid == NID_rsassaPss || nid == NID_X9_62_id_ecPublicKey
        || nid == NID_ED25519 || nid == NID_ED448 || nid == NID_dsa;
}

static const char *certificate_reason(X509 *cert)
{
    X509_ALGOR *spki = NULL;
    const X509_ALGOR *outer = NULL;
    if (cert == NULL) return "untrusted_root";
    if (profile_cert(cert)) return NULL;
    if (X509_PUBKEY_get0_param(NULL, NULL, NULL, &spki, X509_get_X509_PUBKEY(cert)) != 1) return "rsa_or_classical";
    X509_get0_signature(NULL, &outer, cert);
    return classical_algorithm(spki) || classical_algorithm(outer) ? "rsa_or_classical" : "issuer_algorithm";
}

static int verify(X509_STORE_CTX *store, void *argument)
{
    struct client *c = argument;
    const STACK_OF(X509) *untrusted = X509_STORE_CTX_get0_untrusted(store);
    const char *reason = certificate_reason(X509_STORE_CTX_get0_cert(store));
    if (!reason && sk_X509_num(untrusted) > max_chain) reason = "untrusted_root";
    for (int i = 0; !reason && i < sk_X509_num(untrusted); ++i)
        reason = certificate_reason(sk_X509_value(untrusted, i));
    if (reason) goto reject;
    if (X509_verify_cert(store) != 1) {
        int error = X509_STORE_CTX_get_error(store);
        c->reason = error == X509_V_ERR_HOSTNAME_MISMATCH ? "wrong_name"
                  : error == X509_V_ERR_CERT_REVOKED ? "revoked" : "untrusted_root";
        return 0;
    }
    STACK_OF(X509) *selected = X509_STORE_CTX_get0_chain(store);
    if (!profile_chain(selected)) { reason = "issuer_algorithm"; goto reject; }
    /* The one CRL is the root's, so with a CRL the leaf must be issued directly
     * by the root (E6): OpenSSL would otherwise accept the root's CRL for a leaf
     * under a same-subject intermediate and never check that intermediate. */
    if (c->crl && sk_X509_num(selected) != 2) { reason = "untrusted_root"; goto reject; }
    if (X509_cmp(sk_X509_value(selected, sk_X509_num(selected) - 1), c->root) != 0) { reason = "untrusted_root"; goto reject; }
    c->verified_path = 1;
    return 1;
reject:
    c->reason = reason;
    X509_STORE_CTX_set_error(store, X509_V_ERR_APPLICATION_VERIFICATION);
    return 0;
}

static int trust(struct client *c)
{
    X509_STORE *store = X509_STORE_new();
    if (store == NULL) return 0;
    SSL_CTX_set_cert_store(c->context, store);
    unsigned long flags = X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE
                        | (c->crl ? X509_V_FLAG_CRL_CHECK | X509_V_FLAG_CRL_CHECK_ALL : 0);
    if (X509_STORE_add_cert(store, c->root) != 1 || (c->crl && X509_STORE_add_crl(store, c->crl) != 1)
        || X509_STORE_set_flags(store, flags) != 1) return 0;
    SSL_CTX_set_verify(c->context, SSL_VERIFY_PEER, NULL);
    SSL_CTX_set_cert_verify_callback(c->context, verify, c);
    return 1;
}

static int identity(struct client *c, const char *host)
{
    SSL_set_hostflags(c->ssl, X509_CHECK_FLAG_NEVER_CHECK_SUBJECT | X509_CHECK_FLAG_NO_WILDCARDS);
    return SSL_set1_host(c->ssl, host) == 1 && SSL_set_tlsext_host_name(c->ssl, host) == 1;
}

/* 1 ready, 0 deadline, -1 error. */
static int wait_fd(int fd, short events, int64_t deadline)
{
    for (;;) {
        int64_t now = now_ms();
        if (now < 0 || now >= deadline) return 0;
        struct pollfd p = {fd, events, 0};
        int n = poll(&p, 1, deadline - now > INT_MAX ? INT_MAX : (int)(deadline - now));
        if (n > 0) return 1;
        if (n == 0) return 0;
        if (errno != EINTR) return -1;
    }
}

/* NULL on success; "connect_timeout" or "connect_failed" otherwise. */
static const char *open_socket(struct client *c, const char *text, unsigned long port, int64_t deadline)
{
    struct sockaddr_storage address;
    socklen_t size = 0;
    memset(&address, 0, sizeof(address));
    struct sockaddr_in *v4 = (struct sockaddr_in *)&address;
    struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&address;
    if (inet_pton(AF_INET, text, &v4->sin_addr) == 1) {
        v4->sin_family = AF_INET; v4->sin_port = htons((uint16_t)port); size = sizeof(*v4);
    } else if (inet_pton(AF_INET6, text, &v6->sin6_addr) == 1) {
        v6->sin6_family = AF_INET6; v6->sin6_port = htons((uint16_t)port); size = sizeof(*v6);
    } else return "connect_failed";
    c->fd = socket(address.ss_family, SOCK_STREAM, 0);
    int flags = c->fd < 0 ? -1 : fcntl(c->fd, F_GETFL, 0);
    if (flags < 0 || fcntl(c->fd, F_SETFL, flags | O_NONBLOCK) != 0) return "connect_failed";
    /* The request follows the client's Finished at once: without this it waits
     * for the peer's delayed acknowledgement (40 ms on Linux). */
    int on = 1;
    if (setsockopt(c->fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof(on)) != 0) return "connect_failed";
    if (connect(c->fd, (struct sockaddr *)&address, size) == 0) return NULL;
    if (errno != EINPROGRESS) return "connect_failed";
    int ready = wait_fd(c->fd, POLLOUT, deadline), error = 0;
    socklen_t length = sizeof(error);
    if (ready == 0) return "connect_timeout";
    if (ready < 0 || getsockopt(c->fd, SOL_SOCKET, SO_ERROR, &error, &length) != 0 || error != 0) return "connect_failed";
    return NULL;
}

static const char *handshake_reason(struct client *c)
{
    unsigned long error = ERR_peek_last_error();
    if (c->reason) return c->reason;
    if (ERR_GET_LIB(error) != ERR_LIB_SSL) return "helper_failed";
    switch (ERR_GET_REASON(error)) {
    case SSL_R_UNSUPPORTED_PROTOCOL: case SSL_R_WRONG_SSL_VERSION: case SSL_R_TLSV1_ALERT_PROTOCOL_VERSION:
        return "version";
    case SSL_R_WRONG_CIPHER_RETURNED: return "cipher";
    case SSL_R_WRONG_CURVE: case SSL_R_BAD_KEY_SHARE: return "group";
    case SSL_R_BAD_PSK: case SSL_R_BAD_PSK_IDENTITY: return "resumption";
    case SSL_R_SSLV3_ALERT_HANDSHAKE_FAILURE: return "peer_aborted";
    default: return "helper_failed";
    }
}

/* NULL when complete; *timed_out on deadline. */
static const char *handshake(struct client *c, int64_t deadline, int *timed_out)
{
    for (;;) {
        ERR_clear_error();
        int rc = SSL_connect(c->ssl);
        if (rc == 1) return NULL;
        int error = SSL_get_error(c->ssl, rc);
        short events = error == SSL_ERROR_WANT_READ ? POLLIN : error == SSL_ERROR_WANT_WRITE ? POLLOUT : 0;
        if (!events) return handshake_reason(c);
        int ready = wait_fd(c->fd, events, deadline);
        if (ready == 0) { *timed_out = 1; return NULL; }
        if (ready < 0) return "helper_failed";
    }
}

static const char *negotiated_reason(struct client *c)
{
    SSL *ssl = c->ssl;
    const SSL_CIPHER *cipher = SSL_get_current_cipher(ssl);
    const char *group = SSL_get0_group_name(ssl);
    int signature = NID_undef;
    const unsigned char *protocol = NULL;
    unsigned int length = 0;
    SSL_get0_alpn_selected(ssl, &protocol, &length);
    if (SSL_version(ssl) != TLS1_3_VERSION) return "version";
    if (!cipher || SSL_CIPHER_get_protocol_id(cipher) != 0x1302) return "cipher";
    if (!group || strcmp(group, "MLKEM768")) return "group";
    if (SSL_get_peer_signature_type_nid(ssl, &signature) != 1 || signature != NID_ML_DSA_65) return "rsa_or_classical";
    if (SSL_session_reused(ssl)) return "resumption";
    if (SSL_get_early_data_status(ssl) != SSL_EARLY_DATA_NOT_SENT) return "early_data";
    if (length != sizeof(alpn_wire) - 1) return "alpn";
    if (!c->verified_path || !profile_chain(SSL_get0_verified_chain(ssl)) || !profile_chain(SSL_get_peer_cert_chain(ssl)))
        return "issuer_algorithm";
    if (!negotiated_profile_for(ssl, FW_ALPN_HTTP_1_1)) return "helper_failed";
    return NULL;
}

/* 1 done, 0 close_notify, -1 TLS error or end without close_notify,
 * -2 deadline, -3 local poll failure. */
static int ssl_io(struct client *c, int writing, void *bytes, size_t size, size_t *done, int64_t deadline)
{
    for (;;) {
        /* Checked on every step, not only while waiting (E7): a peer that keeps
         * data ready, or a stalled helper, never runs past the deadline. */
        int64_t now = now_ms();
        if (now < 0 || now >= deadline) return -2;
        ERR_clear_error();
        int rc = writing ? SSL_write_ex(c->ssl, bytes, size, done) : SSL_read_ex(c->ssl, bytes, size, done);
        if (rc == 1) return 1;
        int error = SSL_get_error(c->ssl, rc);
        if (error == SSL_ERROR_ZERO_RETURN) return 0;
        short events = error == SSL_ERROR_WANT_READ ? POLLIN : error == SSL_ERROR_WANT_WRITE ? POLLOUT : 0;
        if (!events) return -1;
        int ready = wait_fd(c->fd, events, deadline);
        if (ready != 1) return ready == 0 ? -2 : -3;
    }
}

/* Connection mode writes stdout without blocking (E7): 1 written, 0 deadline,
 * -1 error. A consumer that stops reading cannot hold the helper past the
 * total deadline. */
static int write_out(const void *data, size_t size, int64_t deadline)
{
    const unsigned char *bytes = data;
    while (size) {
        int64_t now = now_ms();
        if (now < 0 || now >= deadline) return 0;
        ssize_t n = write(STDOUT_FILENO, bytes, size);
        if (n > 0) {
            bytes += n;
            size -= (size_t)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int ready = wait_fd(STDOUT_FILENO, POLLOUT, deadline);
            if (ready != 1) return ready;
        } else if (n == 0 || errno != EINTR) return -1;
    }
    return 1;
}

static int nonblocking_stdout(void)
{
    int flags = fcntl(STDOUT_FILENO, F_GETFL, 0);
    if (flags < 0 || fcntl(STDOUT_FILENO, F_SETFL, flags | O_NONBLOCK) != 0) return 0;
    stdout_flags = flags;
    return 1;
}

/* The exit status for an ssl_io result other than 1 or a clean read end. */
static int ending(int io)
{
    return io == -2 ? exit_deadline : io == -3 ? exit_failed : exit_unclean;
}

/* The whole request arrives first (OCaml writes it after PROFILE_OK and
 * closes the pipe); then the response is relayed until the peer ends. OCaml
 * judges the framing; no peer byte is ever written to stderr. Returns the
 * exit status (exit_complete only after close_notify). */
static int relay(struct client *c, int64_t deadline, size_t request_cap, size_t response_cap)
{
    unsigned char *request = malloc(request_cap + 1), buffer[relay_chunk];
    size_t length = 0, sent = 0, received = 0;
    int code = request != NULL ? exit_complete : exit_failed, reading = request != NULL;
    while (reading) {
        int ready = wait_fd(STDIN_FILENO, POLLIN, deadline);
        if (ready != 1) { code = ready == 0 ? exit_deadline : exit_failed; break; }
        ssize_t n = read(STDIN_FILENO, request + length, request_cap + 1 - length);
        if (n < 0 && errno == EINTR) continue;
        if (n == 0) reading = 0;
        else if (n < 0 || (length += (size_t)n) > request_cap) { code = exit_failed; break; }
    }
    while (code == exit_complete && sent < length) {
        size_t done = 0;
        int io = ssl_io(c, 1, request + sent, length - sent, &done, deadline);
        if (io == 1) sent += done;
        else code = ending(io);
    }
    free(request);
    while (code == exit_complete) {
        size_t done = 0;
        int io = ssl_io(c, 0, buffer, sizeof(buffer), &done, deadline);
        if (io == 0) break;
        if (io != 1) code = ending(io);
        else if ((received += done) > response_cap) code = exit_failed;
        else {
            int written = write_out(buffer, done, deadline);
            if (written != 1) code = written == 0 ? exit_deadline : exit_failed;
        }
    }
    return code;
}

int main(int argc, char **argv)
{
    struct client c = {.fd = -1};
    unsigned char *root = NULL, *crl = NULL;
    size_t root_len = 0, crl_len = 0;
    unsigned long port = 0, connect_ms = 0, handshake_ms = 0, total_ms = 0, request_cap = 0, response_cap = 0;
    int code = exit_failed;
    /* Before anything else, and so before any input is read (E9). */
    if (!close_inherited()) { refuse("helper_failed"); return exit_failed; }
    if (signal(SIGPIPE, SIG_IGN) == SIG_ERR || !fixed_environment()) { status("REFUSED environment\n"); return 1; }
    if (argc == 2 && !strcmp(argv[1], "--self-check")) {
        code = library(&c) && algorithms(&c) && context(&c) ? 0 : 1;
        status(code ? "PROFILE_UNAVAILABLE\n" : "PROFILE_READY\n");
        goto done;
    }
    int check = argc == 2 && !strcmp(argv[1], "--check-material");
    if (!check && !(argc == 10 && numeric_address(argv[1]) && number(argv[2], 1, 65535, &port) && canonical_dns(argv[3])
                    && !strcmp(argv[4], "http/1.1") && number(argv[5], 1, 600000, &connect_ms)
                    && number(argv[6], 1, 600000, &handshake_ms) && number(argv[7], 1, 600000, &total_ms)
                    && number(argv[8], 1, request_limit, &request_cap)
                    && number(argv[9], 1, response_limit, &response_cap))) {
        status("REFUSED arguments\n");
        return 1;
    }
    int64_t started = now_ms(), total_deadline = started + (int64_t)total_ms;
    /* The material frames arrive within the total deadline too (E7). */
    int64_t material_deadline = check ? INT64_MAX : total_deadline;
    root = framed(&root_len, material_deadline);
    crl = root ? framed(&crl_len, material_deadline) : NULL;
    if (started < 0 || !root || !crl || !library(&c)) { refuse("helper_failed"); goto done; }
    const char *bad = material(&c, root, root_len, crl, crl_len);
    if (check) {
        char line[64];
        int n = bad ? snprintf(line, sizeof(line), "MATERIAL_REFUSED %s\n", bad) : snprintf(line, sizeof(line), "MATERIAL_OK\n");
        if (n > 0 && (size_t)n < sizeof(line)) status(line);
        code = bad ? 1 : 0;
        goto done;
    }
    /* Startup already validated these exact bytes, so any other refusal now is
     * tampering; only the clock can move a root out of its validity period or
     * make its CRL stale (E8). */
    if (bad) {
        refuse(!strcmp(bad, "root_validity") ? "root_validity" : !strcmp(bad, "crl_stale") ? "crl_stale"
               : "untrusted_root");
        goto done;
    }
    if (!context(&c) || !trust(&c) || !(c.ssl = SSL_new(c.context)) || !identity(&c, argv[3])) {
        refuse("helper_failed");
        goto done;
    }
    /* The connect deadline never outlives the total deadline (E7). */
    int64_t connect_deadline = started + (int64_t)connect_ms;
    if (connect_deadline > total_deadline) connect_deadline = total_deadline;
    const char *failure = open_socket(&c, argv[1], port, connect_deadline);
    if (failure) { status(!strcmp(failure, "connect_timeout") ? "TIMEOUT connect\n" : "FAILED connect\n"); goto done; }
    if (SSL_set_fd(c.ssl, c.fd) != 1) { refuse("helper_failed"); goto done; }
    int64_t handshake_start = now_ms();
    int64_t handshake_deadline = handshake_start + (int64_t)handshake_ms;
    /* The handshake never outlives the total deadline (E6). */
    if (handshake_deadline > total_deadline) handshake_deadline = total_deadline;
    int timed_out = 0;
    failure = handshake(&c, handshake_deadline, &timed_out);
    if (timed_out) { status("TIMEOUT handshake\n"); goto done; }
    if (!failure) failure = negotiated_reason(&c);
    if (failure) { refuse(failure); goto done; }
    char line[192];
    int n = snprintf(line, sizeof(line),
        "PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 %" PRId64 " %" PRIu64 " %" PRIu64 "\n",
        now_ms() - handshake_start, BIO_number_written(SSL_get_wbio(c.ssl)), BIO_number_read(SSL_get_rbio(c.ssl)));
    if (n <= 0 || (size_t)n >= sizeof(line) || !nonblocking_stdout()) { refuse("helper_failed"); goto done; }
    /* A status line that cannot be written in time is a failure before
     * PROFILE_OK (exit 1). */
    if (write_out(line, (size_t)n, total_deadline) != 1) goto done;
    code = relay(&c, total_deadline, request_cap, response_cap);
done:
    if (stdout_flags >= 0) (void)fcntl(STDOUT_FILENO, F_SETFL, stdout_flags);
    SSL_free(c.ssl);
    SSL_CTX_free(c.context);
    X509_free(c.root);
    X509_CRL_free(c.crl);
    if (c.provider) OSSL_PROVIDER_unload(c.provider);
    OSSL_LIB_CTX_free(c.library);
    if (c.fd >= 0) close(c.fd);
    free(root);
    free(crl);
    return code;
}
