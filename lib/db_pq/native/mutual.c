#define _DARWIN_C_SOURCE 1
#define _POSIX_C_SOURCE 200809L
#include "mutual.h"
#include "profile_internal.h"
#include "cert_policy.h"
#include "identity.h"
#include "generation.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <openssl/decoder.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <unistd.h>

enum { file_limit = 32768, flight_limit = 65536 };
struct chooser {
    struct profile_stream *stream;
    struct mutual_evidence *evidence;
    int directory;
    const struct generation *generation;
    const char *requested_dns;
    unsigned int hellos;
};

static void track_flight(int writing, int version, int type, const void *data, size_t n,
                         SSL *ssl, void *argument)
{
    struct chooser *chooser = argument;
    const unsigned char *bytes = data;
    (void)version; (void)ssl;
    if (!writing || type != SSL3_RT_HANDSHAKE || n < 4) return;
    if (bytes[0] == SSL3_MT_CLIENT_HELLO) ++chooser->hellos;
    if (bytes[0] == SSL3_MT_CERTIFICATE_VERIFY) ++chooser->evidence->proof_built;
}

/* All names are literals in the test-owned credential directory. */
static int read_material(int directory, const char *name, unsigned char *buf, size_t *length)
{
    struct stat st;
    int fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0)
        return 0;
    size_t n = 0;
    int valid = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == geteuid()
        && (st.st_mode & 077) == 0 && st.st_nlink == 1 && st.st_size > 0 && st.st_size <= file_limit;
    while (valid && n < (size_t)st.st_size) {
        ssize_t got = read(fd, buf + n, (size_t)st.st_size - n);
        if (got < 0 && errno == EINTR)
            continue;
        if (got <= 0) valid = 0;
        else n += (size_t)got;
    }
    unsigned char tail;
    valid = valid && read(fd, &tail, 1) == 0;
    close(fd);
    *length = n;
    return valid;
}

static int material(struct chooser *c, const char *name, unsigned char *buf, size_t *length)
{
    const struct generation *g = c->generation;
    if (!g) return read_material(c->directory, name, buf, length);
    const struct material *f = !strcmp(name, "identity.der") ? &g->client
        : !strcmp(name, "authority.der") ? &g->client_ca : !strcmp(name, "identity.pk8") ? &g->key : NULL;
    if (!f || f->size > file_limit) return 0;
    memcpy(buf, f->bytes, f->size);
    *length = f->size;
    return 1;
}

static X509 *read_cert(struct chooser *c, const char *name)
{
    unsigned char bytes[file_limit];
    size_t length = 0;
    if (!material(c, name, bytes, &length))
        return NULL;
    const unsigned char *cursor = bytes;
    X509 *x = X509_new_ex(c->stream->library, "provider=default");
    if (!x || !d2i_X509(&x, &cursor, (long)length) || cursor != bytes + length || !profile_cert(x)) {
        X509_free(x);
        return NULL;
    }
    return x;
}

static int client_identity(SSL *ssl, struct chooser *c)
{
    X509 *leaf = read_cert(c, "identity.der");
    X509 *root = read_cert(c, "authority.der");
    X509_STORE *store = X509_STORE_new();
    X509_STORE_CTX *check = X509_STORE_CTX_new_ex(c->stream->library, "provider=default");
    X509_NAME *name = X509_NAME_new();
    EVP_PKEY *key = NULL;
    OSSL_DECODER_CTX *decoder = NULL;
    unsigned char bytes[file_limit];
    size_t length = 0;
    int ok = leaf && root && store && check && name && X509_check_ca(root) == 1
        && (!c->generation || EVP_PKEY_eq(X509_get0_pubkey(root), X509_get0_pubkey(c->stream->root)) == 0)
        && X509_self_signed(root, 1) == 1 && X509_get_extended_key_usage(leaf) == XKU_SSL_CLIENT
        && X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const unsigned char *)(c->generation ? c->generation->client_cn : PROFILE_CLIENT_CN), -1, -1, 0)
        && X509_NAME_cmp(name, X509_get_subject_name(leaf)) == 0
        && X509_STORE_add_cert(store, root) && X509_STORE_set_flags(store, X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE)
        && X509_STORE_CTX_init(check, store, leaf, NULL)
        && X509_STORE_CTX_set_purpose(check, X509_PURPOSE_SSL_CLIENT)
        && X509_verify_cert(check) == 1 && profile_chain(X509_STORE_CTX_get0_chain(check))
        && material(c, "identity.pk8", bytes, &length);
    if (ok) {
        const unsigned char *cursor = bytes;
        decoder = OSSL_DECODER_CTX_new_for_pkey(&key, "DER", "PrivateKeyInfo", "ML-DSA-65",
                OSSL_KEYMGMT_SELECT_KEYPAIR, c->stream->library, "provider=default");
        ok = decoder && OSSL_DECODER_from_data(decoder, &cursor, &length) == 1 && length == 0
            && EVP_PKEY_is_a(key, "ML-DSA-65") && X509_check_private_key(leaf, key)
            && SSL_use_cert_and_key(ssl, leaf, key, NULL, 1) == 1;
    }
    OPENSSL_cleanse(bytes, sizeof(bytes));
    OSSL_DECODER_CTX_free(decoder);
    EVP_PKEY_free(key);
    X509_NAME_free(name);
    X509_STORE_CTX_free(check);
    X509_STORE_free(store);
    X509_free(root);
    X509_free(leaf);
    return ok;
}

int mutual_validate_generation(const struct generation *g)
{
    enum profile_error error;
    struct profile_stream *s = profile_create(g->server_ca.bytes, g->server_ca.size, PROFILE_DNS, g->dns, &error);
    if (!s) return 0;
    if (X509_cmp_current_time(X509_get0_notBefore(s->root)) >= 0
        || X509_cmp_current_time(X509_get0_notAfter(s->root)) <= 0) {
        profile_free(s);
        return 0;
    }
    struct chooser c = {.stream=s, .generation=g};
    int ok = client_identity(s->ssl, &c);
    profile_free(s);
    return ok;
}

static int choose(SSL *ssl, void *argument)
{
    struct chooser *c = argument;
    if (strcmp(c->requested_dns, c->generation ? c->generation->dns : PROFILE_SERVER_DNS) || !c->stream->verified_path
        || c->evidence->key_selected || !negotiated_parameters_for(ssl, FW_ALPN_POSTGRESQL)
        || !profile_chain(SSL_get0_verified_chain(ssl)) || !profile_chain(SSL_get_peer_cert_chain(ssl)))
        return 0;
    c->evidence->key_selected = client_identity(ssl, c);
    return c->evidence->key_selected;
}

static int write_all(int fd, const unsigned char *bytes, size_t n)
{
    while (n) {
        ssize_t sent = send(fd, bytes, n, 0);
        if (sent < 0 && errno == EINTR) continue;
        if (sent <= 0) return 0;
        bytes += sent;
        n -= (size_t)sent;
    }
    return 1;
}

int mutual_wait(int remote, short events, int local, int lifetime)
{
    struct pollfd io[] = {{remote, events, 0}, {local, POLLIN, 0}, {lifetime, POLLIN, 0}};
    int n;
    do { n = poll(io, 3, -1); } while (n < 0 && errno == EINTR);
    return n > 0 && !io[1].revents && !io[2].revents && (io[0].revents & events)
        && !(io[0].revents & (POLLERR | POLLNVAL))
        && (events == POLLIN || !(io[0].revents & POLLHUP));
}

static struct profile_stream *open_peer(int fd, int directory, const char *dns,
                                       const struct generation *g, struct mutual_evidence *evidence,
                                       int local, int lifetime)
{
    enum profile_error error;
    *evidence = (struct mutual_evidence){0};
    struct sockaddr_in peer;
    socklen_t peer_len = sizeof(peer);
    if (getpeername(fd, (struct sockaddr *)&peer, &peer_len) != 0 || peer_len != sizeof(peer)
        || peer.sin_family != AF_INET) return NULL;
    unsigned char bytes_ca[file_limit];
    const unsigned char *ca = bytes_ca;
    size_t size = 0;
    if (g) {
        if (peer.sin_addr.s_addr != g->destination.sin_addr.s_addr || peer.sin_port != g->destination.sin_port)
            return NULL;
        ca = g->server_ca.bytes;
        size = g->server_ca.size;
    } else {
        struct stat st;
        if (fstat(directory, &st) || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 077)
            || ntohl(peer.sin_addr.s_addr) != INADDR_LOOPBACK
            || !read_material(directory, "endpoint.port", bytes_ca, &size) || size != sizeof(peer.sin_port)
            || memcmp(bytes_ca, &peer.sin_port, size) || !read_material(directory, "server-authority.der", bytes_ca, &size))
            return NULL;
    }
    struct profile_stream *s = profile_create(ca, size, PROFILE_DNS, dns, &error);
    if (!s) return NULL;
    BIO *inside = NULL, *outside = NULL;
    if (BIO_new_bio_pair(&inside, flight_limit, &outside, flight_limit) != 1)
        goto fail;
    SSL_set_bio(s->ssl, inside, inside);
    struct chooser chooser = {.stream=s, .evidence=evidence, .directory=directory, .generation=g, .requested_dns=dns};
    SSL_set_msg_callback(s->ssl, track_flight);
    SSL_set_msg_callback_arg(s->ssl, &chooser);
    SSL_set_cert_cb(s->ssl, choose, &chooser);
    SSL_set_connect_state(s->ssl);
    int rc = SSL_do_handshake(s->ssl);
    unsigned char bytes[flight_limit];
    if (rc >= 0 || SSL_get_error(s->ssl, rc) != SSL_ERROR_WANT_READ)
        goto fail;
    int initial = BIO_read(outside, bytes, sizeof(bytes));
    /* Exactly one complete plaintext TLS handshake record, containing exactly
     * one ClientHello. An HRR cannot authorize a second network write. */
    if (initial < 9 || bytes[0] != SSL3_RT_HANDSHAKE || bytes[5] != SSL3_MT_CLIENT_HELLO
        || ((bytes[3] << 8) | bytes[4]) != initial - 5
        || ((bytes[6] << 16) | (bytes[7] << 8) | bytes[8]) != initial - 9
        || BIO_ctrl_pending(outside) || evidence->key_selected || !mutual_wait(fd, POLLOUT, local, lifetime)
        || !write_all(fd, bytes, (size_t)initial))
        goto fail;
    size_t received = 0;
    for (;;) {
        if (!mutual_wait(fd, POLLIN, local, lifetime)) goto fail;
        ssize_t got = recv(fd, bytes, 16384, 0);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0 || (received += (size_t)got) > 131072 || BIO_write(outside, bytes, (int)got) != got)
            goto fail;
        rc = SSL_do_handshake(s->ssl);
        if (chooser.hellos != 1) goto fail;
        if (rc == 1) break;
        if (SSL_get_error(s->ssl, rc) != SSL_ERROR_WANT_READ)
            goto fail;
    }
    if (!profile_peer_verified(s) || !evidence->key_selected || evidence->proof_built != 1 || BIO_ctrl_pending(inside))
        goto fail;
    int final = BIO_read(outside, bytes, sizeof(bytes));
    if (final <= 0 || BIO_ctrl_pending(outside) || !mutual_wait(fd, POLLOUT, local, lifetime))
        goto fail;
    evidence->release_started = 1;
    if (!write_all(fd, bytes, (size_t)final) || SSL_set_fd(s->ssl, fd) != 1)
        goto fail;
    SSL_set_msg_callback(s->ssl, NULL);
    SSL_set_msg_callback_arg(s->ssl, NULL);
    SSL_set_cert_cb(s->ssl, NULL, NULL);
    BIO_free(outside);
    return s;
fail:
    BIO_free(outside);
    profile_free(s);
    return NULL;
}

struct profile_stream *mutual_open_generation(int fd, const struct generation *g,
        struct mutual_evidence *evidence, int local, int lifetime)
{
    return open_peer(fd, -1, g->dns, g, evidence, local, lifetime);
}

struct profile_stream *mutual_open_for_client(int fd, int directory, const char *dns,
        struct mutual_evidence *evidence, int local, int lifetime)
{
    return open_peer(fd, directory, dns, NULL, evidence, local, lifetime);
}

struct profile_stream *mutual_open(int fd, int directory, const char *dns, struct mutual_evidence *evidence)
{
    return mutual_open_for_client(fd, directory, dns, evidence, -1, -1);
}
