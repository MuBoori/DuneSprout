#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#include "cert_policy.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <openssl/decoder.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/provider.h>
#include <openssl/tls1.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#if OPENSSL_VERSION_MAJOR != 3 || OPENSSL_VERSION_MINOR != 5 || OPENSSL_VERSION_PATCH != 10
#error "The PQ HTTP transport requires OpenSSL 3.5.10+ds.1"
#endif
_Static_assert(__builtin_strcmp(OPENSSL_FULL_VERSION_STR, "3.5.10+ds.1") == 0,
               "missing OpenSSL backports");

static const unsigned char protocol[] = "http/1.1";
enum {
    material_limit = 32768, bio_limit = 65536, wire_limit = 131072,
    head_limit = 4096, response_limit = 8192,
    deadline_ms = 2500, max_steps = 2048,
    peer_fd = 3, digest_size = 32, identity_size = digest_size * 2
};

struct profile {
    const char *authority;
    unsigned port;
    int dispatch;
    OSSL_LIB_CTX *library;
    OSSL_PROVIDER *provider;
    SSL_CTX *context;
    X509 *client;
    X509 *client_root;
    int verified;
};

static size_t private_material(int directory, const char *name, unsigned char *bytes)
{
    int fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return 0;
    struct stat st;
    size_t length = 0;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
            !(st.st_mode & 077) && st.st_nlink == 1 && st.st_size > 0 && st.st_size <= material_limit) {
        while (length < (size_t)st.st_size) {
            ssize_t got = read(fd, bytes + length, (size_t)st.st_size - length);
            if (got <= 0) break;
            length += (size_t)got;
        }
        unsigned char trailing;
        if (length != (size_t)st.st_size || read(fd, &trailing, 1) != 0) length = 0;
    }
    close(fd);
    return length;
}

static X509 *certificate(struct profile *profile, int directory, const char *name)
{
    unsigned char bytes[material_limit];
    size_t length = private_material(directory, name, bytes);
    X509 *cert = X509_new_ex(profile->library, "provider=default");
    const unsigned char *cursor = bytes;
    if (!length || !cert || !d2i_X509(&cert, &cursor, (long)length) || cursor != bytes + length || !profile_cert(cert)) {
        X509_free(cert);
        return NULL;
    }
    return cert;
}

static EVP_PKEY *server_key(struct profile *profile, int directory)
{
    unsigned char bytes[material_limit];
    size_t length = private_material(directory, "server.pk8", bytes);
    const unsigned char *cursor = bytes;
    EVP_PKEY *key = NULL;
    OSSL_DECODER_CTX *decoder = OSSL_DECODER_CTX_new_for_pkey(&key, "DER", "PrivateKeyInfo", "ML-DSA-65",
            OSSL_KEYMGMT_SELECT_KEYPAIR, profile->library, "provider=default");
    if (!length || !decoder || OSSL_DECODER_from_data(decoder, &cursor, &length) != 1 || length != 0 ||
            !EVP_PKEY_is_a(key, "ML-DSA-65")) {
        EVP_PKEY_free(key);
        key = NULL;
    }
    OSSL_DECODER_CTX_free(decoder);
    OPENSSL_cleanse(bytes, sizeof(bytes));
    return key;
}

static int exact_dns_san(X509 *cert, const char *authority)
{
    GENERAL_NAMES *names = X509_get_ext_d2i(cert, NID_subject_alt_name, NULL, NULL);
    const GENERAL_NAME *name = sk_GENERAL_NAME_num(names) == 1 ? sk_GENERAL_NAME_value(names, 0) : NULL;
    size_t length = strlen(authority);
    int good = name && name->type == GEN_DNS &&
        ASN1_STRING_length(name->d.dNSName) == (int)length &&
        !memcmp(ASN1_STRING_get0_data(name->d.dNSName), authority, length);
    GENERAL_NAMES_free(names);
    return good;
}

static int anchored(const STACK_OF(X509) *chain, X509 *leaf, X509 *root)
{
    return sk_X509_num(chain) == 2 && profile_chain(chain) &&
        !X509_cmp(sk_X509_value(chain, 0), leaf) && !X509_cmp(sk_X509_value(chain, 1), root);
}

static int verify_enrollment(struct profile *profile, X509 *leaf, X509 *root, int purpose, uint32_t usage)
{
    X509_STORE_CTX *check = X509_STORE_CTX_new_ex(profile->library, "provider=default");
    X509_STORE *store = X509_STORE_new();
    int good = 0;
    if (check && store && leaf && root && X509_check_ca(root) == 1 && X509_self_signed(root, 1) == 1 &&
            X509_check_ca(leaf) == 0 && X509_get_extended_key_usage(leaf) == usage &&
            X509_STORE_add_cert(store, root) == 1 && X509_STORE_CTX_init(check, store, leaf, NULL) == 1) {
        X509_STORE_CTX_set_flags(check, X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE);
        good = X509_STORE_CTX_set_purpose(check, purpose) == 1 && X509_verify_cert(check) == 1 &&
            anchored(X509_STORE_CTX_get0_chain(check), leaf, root);
    }
    X509_STORE_CTX_free(check);
    X509_STORE_free(store);
    return good;
}

static int enrolled_wire_chain(const STACK_OF(X509) *chain, const struct profile *profile)
{
    int count = sk_X509_num(chain);
    int leaf_seen = 0, root_seen = 0;
    if (count > 2) return 0;
    for (int i = 0; i < count; ++i) {
        X509 *cert = sk_X509_value(chain, i);
        if (!profile_cert(cert)) return 0;
        if (!X509_cmp(cert, profile->client) && !leaf_seen) leaf_seen = 1;
        else if (!X509_cmp(cert, profile->client_root) && !root_seen) root_seen = 1;
        else return 0;
    }
    return 1;
}

static int verify_client(X509_STORE_CTX *store, void *argument)
{
    struct profile *profile = argument;
    X509 *leaf = X509_STORE_CTX_get0_cert(store);
    if (!profile_cert(leaf) || X509_cmp(leaf, profile->client) ||
            !enrolled_wire_chain(X509_STORE_CTX_get0_untrusted(store), profile)) {
        X509_STORE_CTX_set_error(store, X509_V_ERR_APPLICATION_VERIFICATION);
        return 0;
    }
    if (X509_verify_cert(store) != 1) return 0;
    if (!anchored(X509_STORE_CTX_get0_chain(store), leaf, profile->client_root)) {
        X509_STORE_CTX_set_error(store, X509_V_ERR_APPLICATION_VERIFICATION);
        return 0;
    }
    profile->verified = 1;
    return 1;
}

static unsigned u16(const unsigned char *bytes) { return (unsigned)bytes[0] * 256 + bytes[1]; }

static int offered_u16(const unsigned char *bytes, size_t length, unsigned value)
{
    if (length % 2) return 0;
    for (size_t i = 0; i < length; i += 2)
        if (u16(bytes + i) == value) return 1;
    return 0;
}

static int offered_extension(SSL *ssl, unsigned type, unsigned prefix, unsigned value)
{
    const unsigned char *bytes;
    size_t length;
    return SSL_client_hello_get0_ext(ssl, type, &bytes, &length) && length >= prefix &&
        (prefix == 1 ? bytes[0] : u16(bytes)) == length - prefix &&
        offered_u16(bytes + prefix, length - prefix, value);
}

static int offered_http(const unsigned char *bytes, size_t length)
{
    int found = 0;
    while (length) {
        size_t name = *bytes++;
        --length;
        if (!name || name > length) return 0;
        if (name == sizeof(protocol) - 1 && !memcmp(bytes, protocol, name)) found = 1;
        bytes += name;
        length -= name;
    }
    return found;
}

static int select_alpn(SSL *ssl, const unsigned char **out, unsigned char *outlen,
        const unsigned char *offer, unsigned int length, void *argument)
{
    (void)ssl;
    (void)argument;
    if (!offered_http(offer, length)) return SSL_TLSEXT_ERR_ALERT_FATAL;
    *out = protocol;
    *outlen = sizeof(protocol) - 1;
    return SSL_TLSEXT_ERR_OK;
}

static int hello(SSL *ssl, int *alert, void *argument)
{
    const struct profile *profile = argument;
    const char *authority = profile->authority;
    size_t name_length = strlen(authority);
    const unsigned char *bytes;
    size_t length = SSL_client_hello_get0_ciphers(ssl, &bytes);
    if (offered_u16(bytes, length, 0x1302) &&
        offered_extension(ssl, TLSEXT_TYPE_supported_versions, 1, TLS1_3_VERSION) &&
        offered_extension(ssl, TLSEXT_TYPE_supported_groups, 2, 513) &&
        offered_extension(ssl, TLSEXT_TYPE_signature_algorithms, 2, 0x0905) &&
        (!SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_signature_algorithms_cert, &bytes, &length) ||
         offered_extension(ssl, TLSEXT_TYPE_signature_algorithms_cert, 2, 0x0905)) &&
        !SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_psk, &bytes, &length) &&
        !SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_early_data, &bytes, &length) &&
        SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_server_name, &bytes, &length) &&
        length == name_length + 5 && u16(bytes) == length - 2 &&
        bytes[2] == TLSEXT_NAMETYPE_host_name && u16(bytes + 3) == name_length &&
        !memcmp(bytes + 5, authority, name_length) &&
        SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_application_layer_protocol_negotiation, &bytes, &length) &&
        length > 2 && u16(bytes) == length - 2 && offered_http(bytes + 2, length - 2))
        return SSL_CLIENT_HELLO_SUCCESS;
    *alert = SSL_AD_HANDSHAKE_FAILURE;
    return SSL_CLIENT_HELLO_ERROR;
}

static void digest_hex(const unsigned char digest[digest_size], char identity[identity_size + 1])
{
    static const char digits[] = "0123456789abcdef";
    for (size_t i = 0; i < digest_size; ++i) {
        identity[2 * i] = digits[digest[i] >> 4];
        identity[2 * i + 1] = digits[digest[i] & 15];
    }
    identity[identity_size] = '\0';
}

static int enrollment_identity(struct profile *profile, X509 *server, X509 *server_root, char *identity)
{
    X509 *certificates[] = {server, server_root, profile->client, profile->client_root};
    unsigned char components[4][digest_size], digest[digest_size];
    EVP_MD *sha256 = EVP_MD_fetch(profile->library, "SHA256", "provider=default");
    int good = sha256 != NULL;
    for (size_t i = 0; good && i < sizeof(certificates) / sizeof(*certificates); ++i) {
        unsigned int length = 0;
        good = X509_digest(certificates[i], sha256, components[i], &length) && length == digest_size;
    }
    unsigned int length = 0;
    if (good)
        good = EVP_Digest(components, sizeof(components), digest, &length, sha256, NULL) &&
            length == digest_size;
    EVP_MD_free(sha256);
    if (!good) return 0;
    digest_hex(digest, identity);
    return 1;
}

static int client_key_identity(struct profile *profile, char *identity)
{
    unsigned char *der = NULL;
    int length = i2d_X509_PUBKEY(X509_get_X509_PUBKEY(profile->client), &der);
    unsigned char digest[digest_size];
    size_t size = 0;
    int good = length > 0 && length <= material_limit && der &&
        EVP_Q_digest(profile->library, "SHA256", "provider=default", der,
                     (size_t)length, digest, &size) && size == digest_size;
    OPENSSL_free(der);
    if (good) digest_hex(digest, identity);
    return good;
}

static int configure(struct profile *profile, const char *path, char *identity, char *client_key)
{
    if (OPENSSL_version_major() != 3 || OPENSSL_version_minor() != 5 || OPENSSL_version_patch() != 10
        || strcmp(OpenSSL_version(OPENSSL_FULL_VERSION_STRING), "3.5.10+ds.1") != 0) return 0;
    int directory = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (directory < 0) return 0;
    struct stat st;
    int good = 0;
    X509 *leaf = NULL, *root = NULL;
    EVP_PKEY *key = NULL;
    if (fstat(directory, &st) || !S_ISDIR(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & 077)) goto done;
    profile->library = OSSL_LIB_CTX_new();
    if (!profile->library || !(profile->provider = OSSL_PROVIDER_load(profile->library, "default"))) goto done;
    leaf = certificate(profile, directory, "server.der");
    root = certificate(profile, directory, "server-root.der");
    profile->client = certificate(profile, directory, "client.der");
    profile->client_root = certificate(profile, directory, "client-root.der");
    if (!verify_enrollment(profile, leaf, root, X509_PURPOSE_SSL_SERVER, XKU_SSL_SERVER) || !exact_dns_san(leaf, profile->authority) ||
        !verify_enrollment(profile, profile->client, profile->client_root, X509_PURPOSE_SSL_CLIENT, XKU_SSL_CLIENT) ||
        EVP_PKEY_eq(X509_get0_pubkey(root), X509_get0_pubkey(profile->client_root)) != 0) goto done;
    key = server_key(profile, directory);
    if (!key || X509_check_private_key(leaf, key) != 1) goto done;
    SSL_CTX *ctx = profile->context = SSL_CTX_new_ex(profile->library, "provider=default", TLS_server_method());
    if (!ctx || SSL_CTX_use_certificate(ctx, leaf) != 1 || SSL_CTX_use_PrivateKey(ctx, key) != 1 ||
        SSL_CTX_check_private_key(ctx) != 1 || SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION) != 1 ||
        SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) != 1 || SSL_CTX_set1_groups_list(ctx, "MLKEM768") != 1 ||
        SSL_CTX_set1_sigalgs_list(ctx, "mldsa65") != 1 || SSL_CTX_set_ciphersuites(ctx, "TLS_AES_256_GCM_SHA384") != 1 ||
        SSL_CTX_set_num_tickets(ctx, 0) != 1 || SSL_CTX_set_max_early_data(ctx, 0) != 1 ||
        SSL_CTX_set_recv_max_early_data(ctx, 0) != 1) goto done;
    X509_STORE *store = SSL_CTX_get_cert_store(ctx);
    if (!store || X509_STORE_add_cert(store, profile->client_root) != 1 ||
        X509_STORE_set_flags(store, X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE) != 1) goto done;
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, NULL);
    SSL_CTX_set_cert_verify_callback(ctx, verify_client, profile);
    SSL_CTX_set_verify_depth(ctx, 0);
    SSL_CTX_set_max_cert_list(ctx, bio_limit);
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_options(ctx, SSL_OP_NO_TICKET);
    SSL_CTX_set_client_hello_cb(ctx, hello, profile);
    SSL_CTX_set_alpn_select_cb(ctx, select_alpn, NULL);
    good = SSL_CTX_get_max_cert_list(ctx) == bio_limit && SSL_CTX_get_num_tickets(ctx) == 0 &&
        SSL_CTX_get_max_early_data(ctx) == 0 && SSL_CTX_get_recv_max_early_data(ctx) == 0 &&
        SSL_CTX_get_session_cache_mode(ctx) == SSL_SESS_CACHE_OFF && (SSL_CTX_get_options(ctx) & SSL_OP_NO_TICKET);
    if (good && identity) good = enrollment_identity(profile, leaf, root, identity);
    if (good && client_key) good = client_key_identity(profile, client_key);
done:
    EVP_PKEY_free(key);
    X509_free(root);
    X509_free(leaf);
    close(directory);
    return good;
}

static int negotiated(const struct profile *profile, SSL *ssl)
{
    const unsigned char *alpn = NULL;
    unsigned int length = 0;
    unsigned char finished[EVP_MAX_MD_SIZE];
    int local = NID_undef, peer = NID_undef;
    const SSL_CIPHER *cipher = SSL_get_current_cipher(ssl);
    const char *group = SSL_get0_group_name(ssl);
    const char *sni = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
    X509 *leaf = SSL_get0_peer_certificate(ssl);
    SSL_get0_alpn_selected(ssl, &alpn, &length);
    return profile->verified && leaf && !X509_cmp(leaf, profile->client) &&
        SSL_get_verify_result(ssl) == X509_V_OK && SSL_is_init_finished(ssl) &&
        SSL_get_peer_finished(ssl, finished, sizeof(finished)) > 0 &&
        anchored(SSL_get0_verified_chain(ssl), leaf, profile->client_root) &&
        enrolled_wire_chain(SSL_get_peer_cert_chain(ssl), profile) &&
        SSL_version(ssl) == TLS1_3_VERSION && cipher && SSL_CIPHER_get_protocol_id(cipher) == 0x1302 &&
        group && !strcmp(group, "MLKEM768") && sni && !strcmp(sni, profile->authority) &&
        SSL_get_signature_type_nid(ssl, &local) == 1 && local == NID_ML_DSA_65 &&
        SSL_get_peer_signature_type_nid(ssl, &peer) == 1 && peer == NID_ML_DSA_65 &&
        !SSL_session_reused(ssl) && SSL_get_early_data_status(ssl) == SSL_EARLY_DATA_NOT_SENT &&
        length == sizeof(protocol) - 1 && !memcmp(alpn, protocol, length);
}

struct channel {
    int fd;
    BIO *wire;
    int64_t expires;
    size_t sent, received;
    int timed_out;
};

static int64_t now_ms(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) return -1;
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static int remaining(struct channel *channel)
{
    int64_t now = now_ms();
    if (now < 0) return 0;
    if (now < channel->expires) return (int)(channel->expires - now);
    channel->timed_out = 1;
    return 0;
}

static int ready_fd(struct channel *channel, int fd, short events)
{
    struct pollfd poll_fd = {fd, events, 0};
    int left = remaining(channel);
    while (left) {
        int count = poll(&poll_fd, 1, left);
        if (count == 0) {
            channel->timed_out = 1;
            return 0;
        }
        if (count > 0) return (poll_fd.revents & events) && remaining(channel);
        if (errno != EINTR) return 0;
        left = remaining(channel);
    }
    return 0;
}

static int ready(struct channel *channel, short events)
{
    return ready_fd(channel, channel->fd, events);
}

static int flush(struct channel *channel)
{
    while (BIO_ctrl_pending(channel->wire) > 0) {
        char *bytes;
        int count = BIO_nread0(channel->wire, &bytes);
        if (!remaining(channel) || count <= 0 || (size_t)count > wire_limit - channel->sent) return 0;
        ssize_t wrote = send(channel->fd, bytes, (size_t)count, 0);
        if (wrote > 0) {
            if (BIO_nread(channel->wire, &bytes, (int)wrote) != wrote) return 0;
            channel->sent += (size_t)wrote;
        } else if (wrote < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (!ready(channel, POLLOUT)) return 0;
        } else if (wrote == 0 || errno != EINTR) return 0;
    }
    return 1;
}

static int feed(struct channel *channel)
{
    char *bytes;
    int room = BIO_nwrite0(channel->wire, &bytes);
    size_t left = wire_limit - channel->received;
    if (room <= 0 || !left) return 0;
    size_t want = (size_t)room < left ? (size_t)room : left;
    while (ready(channel, POLLIN)) {
        ssize_t got = recv(channel->fd, bytes, want, 0);
        if (got > 0) {
            if (BIO_nwrite(channel->wire, &bytes, (int)got) != got) return 0;
            channel->received += (size_t)got;
            return 1;
        }
        if (got == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) break;
    }
    return 0;
}

enum operation { Handshake, Read, Write, Close };

static int drive(struct channel *channel, SSL *ssl, enum operation operation, void *bytes,
        size_t size, size_t *done)
{
    for (int attempt = 0; attempt < max_steps && remaining(channel); ++attempt) {
        ERR_clear_error();
        int rc;
        switch (operation) {
        case Handshake: rc = SSL_accept(ssl); break;
        case Read: rc = SSL_read_ex(ssl, bytes, size, done); break;
        case Write: rc = SSL_write_ex(ssl, bytes, size, done); break;
        case Close: rc = SSL_shutdown(ssl); break;
        default: return 0;
        }
        int error = rc <= 0 && !(operation == Close && rc == 0) ? SSL_get_error(ssl, rc) : SSL_ERROR_NONE;
        size_t prior = channel->sent;
        if (!flush(channel)) return 0;
        if (rc == 1 || (operation == Close && rc == 0)) return 1;
        if (error == SSL_ERROR_WANT_READ) {
            if (!feed(channel)) return 0;
        } else if (error != SSL_ERROR_WANT_WRITE || channel->sent == prior) return 0;
    }
    return 0;
}

static int relay(struct channel *channel, int fd, char *buffer, size_t length, short event)
{
    while (length && ready_fd(channel, fd, event)) {
        ssize_t count = event == POLLIN ? read(fd, buffer, length) : write(fd, buffer, length);
        if (count > 0) {
            buffer += count;
            length -= (size_t)count;
        } else if (!count || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
            return 0;
        }
    }
    return !length;
}

static size_t request_head(struct channel *channel, SSL *ssl, char *frame)
{
    size_t total = 0;
    while (total < head_limit) {
        size_t got = 0;
        if (!drive(channel, ssl, Read, frame + total, head_limit - total, &got) || !got) return 0;
        size_t scan = total > 3 ? total - 3 : 0;
        total += got;
        for (; scan + 4 <= total; ++scan) {
            if (!memcmp(frame + scan, "\r\n\r\n", 4))
                return scan + 4 == total && !SSL_pending(ssl) ? total : 0;
        }
    }
    return 0;
}

static const char *send_response(struct channel *channel, SSL *ssl, char *reply, size_t length)
{
    size_t sent = 0;
    if (!drive(channel, ssl, Write, reply, length, &sent) || sent != length ||
        !drive(channel, ssl, Close, NULL, 0, NULL)) return "OUTPUT_REFUSED";
    return "ADMITTED";
}

static const char *dispatch_http(struct channel *channel, SSL *ssl)
{
    char frame[head_limit], reply[response_limit], control[64], size[4];
    size_t length = request_head(channel, ssl, frame);
    if (!length) return "HTTP_REFUSED";

    /* Only the fixture supervisor owns these inherited endpoints. The
       metadata and bounded plaintext frame are never network-addressable. */
    struct sockaddr_in peer = {0};
    socklen_t peer_size = sizeof(peer);
    if (getpeername(channel->fd, (struct sockaddr *)&peer, &peer_size) != 0 ||
        peer_size != sizeof(peer) || peer.sin_family != AF_INET || !peer.sin_port)
        return "CONTROL_REFUSED";
    char endpoint[6];
    memcpy(endpoint, &peer.sin_addr.s_addr, 4);
    memcpy(endpoint + 4, &peer.sin_port, 2);
    int left = remaining(channel);
    int count = snprintf(control, sizeof(control), "PEER_FRAME %d %zu\n", left, length);
    if (!left || count <= 0 || (size_t)count >= sizeof(control) ||
        !relay(channel, STDOUT_FILENO, control, (size_t)count, POLLOUT) ||
        !relay(channel, STDOUT_FILENO, endpoint, sizeof(endpoint), POLLOUT) ||
        !relay(channel, STDOUT_FILENO, frame, length, POLLOUT) ||
        !relay(channel, STDIN_FILENO, size, sizeof(size), POLLIN)) return "CONTROL_REFUSED";
    uint32_t reply_size = 0;
    for (size_t i = 0; i < sizeof(size); ++i)
        reply_size = (reply_size << 8) | (unsigned char)size[i];
    if (!reply_size) return "HTTP_REFUSED";
    if (reply_size > sizeof(reply) ||
        !relay(channel, STDIN_FILENO, reply, reply_size, POLLIN)) return "CONTROL_REFUSED";
    return send_response(channel, ssl, reply, reply_size);
}

#if defined(FRAMEWORK_HTTP_PQ_FIXED_TEST)
static const char *fixed_http(struct channel *channel, SSL *ssl, const char *authority, unsigned port)
{
    char expected[256], frame[256];
    int length = snprintf(expected, sizeof(expected),
            "GET /health HTTP/1.1\r\nHost: %s:%u\r\nConnection: close\r\n\r\n", authority, port);
    if (length <= 0 || (size_t)length >= sizeof(expected)) return "HTTP_REFUSED";
    size_t total = 0;
    while (total < (size_t)length) {
        size_t got = 0;
        if (!drive(channel, ssl, Read, frame + total, sizeof(frame) - total, &got) || !got)
            return "HTTP_REFUSED";
        total += got;
        if (total > (size_t)length || memcmp(frame, expected, total)) return "HTTP_REFUSED";
    }
    char reply[] = "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: 2\r\n"
        "cache-control: no-store\r\nconnection: close\r\n\r\nok";
    return send_response(channel, ssl, reply, sizeof(reply) - 1);
}
#endif

static const char *exchange(struct profile *profile, int peer, int64_t expires)
{
    SSL *ssl = SSL_new(profile->context);
    BIO *inside = NULL;
    struct channel channel = {.fd = peer, .expires = expires};
    const char *outcome = "TLS_REFUSED";
    if (expires < 0 || !ssl || BIO_new_bio_pair(&inside, bio_limit, &channel.wire, bio_limit) != 1) goto done;
    SSL_set_bio(ssl, inside, inside);
    if (!drive(&channel, ssl, Handshake, NULL, 0, NULL) || !negotiated(profile, ssl)) goto done;
#if defined(FRAMEWORK_HTTP_PQ_FIXED_TEST)
    if (!profile->dispatch)
        outcome = fixed_http(&channel, ssl, profile->authority, profile->port);
    else
#endif
        outcome = dispatch_http(&channel, ssl);
done:
    SSL_free(ssl);
    BIO_free(channel.wire);
    return channel.timed_out ? "TIMED_OUT" : outcome;
}

static int nonblocking(int fd)
{
    int flags = fcntl(fd, F_GETFL, 0);
    return flags >= 0 && !fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static const char *listen_once(struct profile *profile)
{
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) return "BIND_REFUSED";
    struct sockaddr_in local = {.sin_family = AF_INET, .sin_port = htons(profile->port),
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof(local);
    const char *result = "BIND_REFUSED";
    if (!nonblocking(listener) || bind(listener, (struct sockaddr *)&local, size) || listen(listener, 1) ||
        getsockname(listener, (struct sockaddr *)&local, &size)) goto done;
    profile->port = ntohs(local.sin_port);
    if (printf("READY %u\n", profile->port) < 0 || fflush(stdout)) goto done;
    result = "ACCEPT_REFUSED";
    int64_t now = now_ms();
    struct channel inbound = {.fd = listener, .expires = now + deadline_ms};
    if (now >= 0 && ready(&inbound, POLLIN)) {
        int peer = accept(listener, NULL, NULL);
        if (peer >= 0) {
            int64_t accepted = now_ms();
            if (accepted >= 0 && nonblocking(peer)) result = exchange(profile, peer, accepted + deadline_ms);
            close(peer);
        }
    }
done:
    close(listener);
    return result;
}

enum server_mode { Listen_once, Check_enrollment, Serve_connected };

static int connected_peer(int peer, unsigned port)
{
    struct sockaddr_in local, remote;
    socklen_t size = sizeof(local);
    int type;
    socklen_t type_size = sizeof(type);
    if (getsockopt(peer, SOL_SOCKET, SO_TYPE, &type, &type_size) ||
        type_size != sizeof(type) || type != SOCK_STREAM ||
        getsockname(peer, (struct sockaddr *)&local, &size) || size != sizeof(local) ||
        local.sin_family != AF_INET || local.sin_addr.s_addr != htonl(INADDR_LOOPBACK) ||
        ntohs(local.sin_port) != port) return 0;
    size = sizeof(remote);
    return !getpeername(peer, (struct sockaddr *)&remote, &size) && size == sizeof(remote) &&
        remote.sin_family == AF_INET && remote.sin_addr.s_addr == htonl(INADDR_LOOPBACK) &&
        remote.sin_port != 0;
}

#if !defined(FRAMEWORK_HTTP_PQ_FIXED_TEST)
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
            if ((!alpha && !(c >= '0' && c <= '9') && c != '-') ||
                (!label && c == '-') || ++label > 63) return 0;
            letter |= alpha;
        }
    }
    return letter && label && name[length - 1] != '-';
}

static int port_number(const char *text, unsigned *port)
{
    size_t length = strlen(text);
    if (!length || length > 5 || (length > 1 && text[0] == '0')) return 0;
    unsigned value = 0;
    for (size_t i = 0; i < length; ++i) {
        if (text[i] < '0' || text[i] > '9') return 0;
        value = value * 10 + (unsigned)(text[i] - '0');
    }
    if (value > 65535) return 0;
    *port = value;
    return 1;
}

static int supervisor_pipe(int fd, int direction)
{
    struct stat st;
    int flags = fcntl(fd, F_GETFL, 0);
    return flags >= 0 && (flags & O_ACCMODE) == direction && !fstat(fd, &st) && S_ISFIFO(st.st_mode);
}

static int canonical_identity(const char *value)
{
    if (strlen(value) != identity_size) return 0;
    for (size_t i = 0; i < identity_size; ++i)
        if (!((value[i] >= '0' && value[i] <= '9') || (value[i] >= 'a' && value[i] <= 'f'))) return 0;
    return 1;
}

static int installed_arguments(struct profile *profile, int argc, char **argv, enum server_mode *mode)
{
    const char *environment = getenv("FRAMEWORK_ENV");
    if (!environment || (strcmp(environment, "development") && strcmp(environment, "test")) ||
        argc < 4 || argc > 6 || !canonical_dns(argv[2]) || !port_number(argv[3], &profile->port) ||
        !supervisor_pipe(STDIN_FILENO, O_RDONLY) || !supervisor_pipe(STDOUT_FILENO, O_WRONLY)) return 0;
    if (argc == 5 && !strcmp(argv[4], "--check-enrollment"))
        *mode = Check_enrollment;
    else if (argc == 6 && !strcmp(argv[4], "--connected") && profile->port && canonical_identity(argv[5]))
        *mode = Serve_connected;
    else if (argc != 4)
        return 0;
    profile->authority = argv[2];
    profile->dispatch = 1;
    return 1;
}
#endif

int main(int argc, char **argv)
{
    struct profile profile = {0};
    enum server_mode mode = Listen_once;
    const char *result = "CONFIG_REFUSED";
    char identity[identity_size + 1], client_key[identity_size + 1];
#if defined(FRAMEWORK_HTTP_PQ_FIXED_TEST)
    profile.authority = "http.fixture.test";
    profile.dispatch = argc == 3 && !strcmp(argv[2], "--dispatch");
    int arguments = argc == 2 || profile.dispatch;
#else
    int arguments = installed_arguments(&profile, argc, argv, &mode);
#endif
    int64_t started = now_ms();
    if (mode == Serve_connected &&
        (started < 0 || !connected_peer(peer_fd, profile.port) || !nonblocking(peer_fd))) {
        arguments = 0;
        result = "CONTROL_REFUSED";
    }
    if (arguments && signal(SIGPIPE, SIG_IGN) != SIG_ERR &&
        (!profile.dispatch || (nonblocking(STDIN_FILENO) && nonblocking(STDOUT_FILENO))) &&
        configure(&profile, argv[1], mode == Listen_once ? NULL : identity,
                  mode == Check_enrollment ? client_key : NULL)) {
        switch (mode) {
        case Listen_once: result = listen_once(&profile); break;
        case Check_enrollment: result = "PROFILE"; break;
        case Serve_connected:
            if (!strcmp(identity, argv[5])) result = exchange(&profile, peer_fd, started + deadline_ms);
            close(peer_fd);
            break;
        }
    }
    SSL_CTX_free(profile.context);
    X509_free(profile.client);
    X509_free(profile.client_root);
    if (profile.provider) OSSL_PROVIDER_unload(profile.provider);
    OSSL_LIB_CTX_free(profile.library);
    if (!strcmp(result, "PROFILE")) {
        printf("PROFILE %s %s\n", identity, client_key);
        return 0;
    }
    puts(result);
    return strcmp(result, "ADMITTED") != 0;
}
