/* Uninstalled test peer. One inherited loopback socket, one fixed public
 * route, fresh material on stdin. No DNS resolution, redirects or fallback. */
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#include "cert_policy.h"
#include <arpa/inet.h>
#include <limits.h>
#include <openssl/decoder.h>
#include <openssl/provider.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

#define HOST "http.fixture.test"
#define PIN "3.5.10+ds.1"
_Static_assert(__builtin_strcmp(OPENSSL_FULL_VERSION_STR, PIN) == 0, "wrong OpenSSL pin");
enum { max_material = 32768, max_response = 8192, max_tls = 131072 };
struct peer {
    X509 *leaf;
    X509 *root;
    int checked;
};

static size_t frame(unsigned char *bytes)
{
    uint32_t size;
    if (fread(&size, sizeof(size), 1, stdin) != 1) return 0;
    size = ntohl(size);
    return size && size <= max_material && fread(bytes, 1, size, stdin) == size ? size : 0;
}

static X509 *certificate(OSSL_LIB_CTX *lib)
{
    unsigned char bytes[max_material];
    const unsigned char *cursor = bytes;
    size_t n = frame(bytes);
    X509 *x = X509_new_ex(lib, "provider=default");
    if (!n || !x || !d2i_X509(&x, &cursor, (long)n) || cursor != bytes+n || !profile_cert(x)) {
        X509_free(x);
        return NULL;
    }
    return x;
}

static EVP_PKEY *private_key(OSSL_LIB_CTX *lib)
{
    unsigned char bytes[max_material];
    const unsigned char *cursor = bytes;
    size_t n = frame(bytes);
    EVP_PKEY *key = NULL;
    OSSL_DECODER_CTX *decoder = OSSL_DECODER_CTX_new_for_pkey(&key, "DER", "PrivateKeyInfo", "ML-DSA-65",
        OSSL_KEYMGMT_SELECT_KEYPAIR, lib, "provider=default");
    if (!n || !decoder || OSSL_DECODER_from_data(decoder, &cursor, &n) != 1 ||
            n || !key || !EVP_PKEY_is_a(key, "ML-DSA-65")) {
        EVP_PKEY_free(key);
        key = NULL;
    }
    OSSL_DECODER_CTX_free(decoder);
    OPENSSL_cleanse(bytes, sizeof(bytes));
    return key;
}

static int pinned(const struct peer *peer, const STACK_OF(X509) *chain)
{
    return sk_X509_num(chain) == 2 && profile_chain(chain) &&
        !X509_cmp(sk_X509_value(chain, 0), peer->leaf) && !X509_cmp(sk_X509_value(chain, 1), peer->root);
}

static int presented(const struct peer *peer, const STACK_OF(X509) *wire)
{
    return (sk_X509_num(wire) == 1 && !X509_cmp(sk_X509_value(wire, 0), peer->leaf)) ||
        pinned(peer, wire);
}

static int enrolled(OSSL_LIB_CTX *lib, const struct peer *peer, int server)
{
    X509 *leaf = peer->leaf, *root = peer->root;
    if (!leaf || !root || X509_check_ca(leaf) != 0 || X509_check_ca(root) != 1 ||
        X509_self_signed(root, 1) != 1 ||
        X509_get_extended_key_usage(leaf) != (server ? XKU_SSL_SERVER : XKU_SSL_CLIENT)) return 0;
    if (server) {
        GENERAL_NAMES *names = X509_get_ext_d2i(leaf, NID_subject_alt_name, NULL, NULL);
        const GENERAL_NAME *name = sk_GENERAL_NAME_num(names) == 1 ? sk_GENERAL_NAME_value(names, 0) : NULL;
        int exact = name && name->type == GEN_DNS && ASN1_STRING_length(name->d.dNSName) == (int)strlen(HOST)
            && !memcmp(ASN1_STRING_get0_data(name->d.dNSName), HOST, strlen(HOST));
        GENERAL_NAMES_free(names);
        if (!exact) return 0;
    }
    X509_STORE *roots = X509_STORE_new();
    X509_STORE_CTX *ctx = X509_STORE_CTX_new_ex(lib, "provider=default");
    int ok = roots && ctx && X509_STORE_add_cert(roots, root) == 1 &&
        X509_STORE_set_flags(roots, X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE) == 1 &&
        X509_STORE_CTX_init(ctx, roots, leaf, NULL) == 1 &&
        X509_STORE_CTX_set_purpose(ctx, server ? X509_PURPOSE_SSL_SERVER : X509_PURPOSE_SSL_CLIENT) == 1 &&
        X509_verify_cert(ctx) == 1 && pinned(peer, X509_STORE_CTX_get0_chain(ctx));
    X509_STORE_CTX_free(ctx);
    X509_STORE_free(roots);
    return ok;
}

/* Check every certificate offered, even those that PKIX path building
 * ignores. The verified chain must independently end at the enrolled root. */
static int verify(X509_STORE_CTX *ctx, void *arg)
{
    struct peer *peer = arg;
    const STACK_OF(X509) *wire = X509_STORE_CTX_get0_untrusted(ctx);
    X509 *leaf = X509_STORE_CTX_get0_cert(ctx);
    peer->checked = -1;
    if (!leaf || X509_cmp(leaf, peer->leaf) || !presented(peer, wire) ||
        X509_verify_cert(ctx) != 1 || !pinned(peer, X509_STORE_CTX_get0_chain(ctx))) {
        X509_STORE_CTX_set_error(ctx, X509_V_ERR_APPLICATION_VERIFICATION);
        return 0;
    }
    peer->checked = 1;
    return 1;
}

static int configure(SSL_CTX *ctx, struct peer *server, X509 *client, EVP_PKEY *key)
{
    static const unsigned char alpn[] = "\x08" FW_ALPN_HTTP_1_1;
    X509_STORE *roots = SSL_CTX_get_cert_store(ctx);
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    SSL_CTX_set_cert_verify_callback(ctx, verify, server);
    SSL_CTX_set_verify_depth(ctx, 0);
    SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_options(ctx, SSL_OP_NO_TICKET);
    SSL_CTX_set_max_cert_list(ctx, 65536);
    return roots && X509_STORE_add_cert(roots, server->root) == 1 &&
        X509_STORE_set_flags(roots, X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE) == 1 &&
        SSL_CTX_use_certificate(ctx, client) == 1 && SSL_CTX_use_PrivateKey(ctx, key) == 1 &&
        SSL_CTX_check_private_key(ctx) == 1 && SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION) == 1 &&
        SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) == 1 &&
        SSL_CTX_set1_groups_list(ctx, "MLKEM768") == 1 && SSL_CTX_set1_sigalgs_list(ctx, "mldsa65") == 1 &&
        SSL_CTX_set_ciphersuites(ctx, "TLS_AES_256_GCM_SHA384") == 1 &&
        SSL_CTX_set_max_early_data(ctx, 0) == 1 && SSL_CTX_set_recv_max_early_data(ctx, 0) == 1 &&
        SSL_CTX_set_alpn_protos(ctx, alpn, sizeof(alpn)-1) == 0;
}

static int within_budget(SSL *ssl)
{
    return BIO_number_read(SSL_get_rbio(ssl)) <= max_tls && BIO_number_written(SSL_get_wbio(ssl)) <= max_tls;
}

static const char *exchange(SSL *ssl, struct peer *server, unsigned port)
{
    int local = NID_undef;
    if (SSL_connect(ssl) != 1) return server->checked < 0 ? "PEER_REFUSED" : "TLS_REFUSED";
    const STACK_OF(X509) *wire = SSL_get_peer_cert_chain(ssl);
    if (server->checked != 1 || !pinned(server, SSL_get0_verified_chain(ssl)) ||
        !presented(server, wire) ||
        !within_budget(ssl) || !negotiated_profile_for(ssl, FW_ALPN_HTTP_1_1) ||
        SSL_get_signature_type_nid(ssl, &local) != 1 || local != NID_ML_DSA_65) return "PROFILE_REFUSED";
    char request[128];
    int n = snprintf(request, sizeof(request), "GET /reading/41 HTTP/1.1\r\nHost: " HOST ":%u\r\n\r\n", port);
    size_t sent = 0;
    if (n <= 0 || (size_t)n >= sizeof(request) || SSL_write_ex(ssl, request, (size_t)n, &sent) != 1 ||
        sent != (size_t)n) return "HTTP_REFUSED";
    unsigned char response[max_response+1];
    size_t used = 0;
    while (used <= max_response) {
        size_t got = 0;
        int rc = SSL_read_ex(ssl, response+used, sizeof(response)-used, &got);
        if (rc != 1) {
            if (SSL_get_error(ssl, rc) != SSL_ERROR_ZERO_RETURN || !used || !within_budget(ssl))
                return "HTTP_REFUSED";
            (void)SSL_shutdown(ssl);
            return fwrite(response, 1, used, stdout) == used ? NULL : "HTTP_REFUSED";
        }
        if (!got || !within_budget(ssl)) return "HTTP_REFUSED";
        used += got;
    }
    return "HTTP_REFUSED";
}

int main(int argc, char **argv)
{
    const char *env = getenv("FRAMEWORK_ENV");
    if (argc != 2 || !env || strcmp(env, "test")) return 2;
    char *end;
    long socket_fd = strtol(argv[1], &end, 10);
    struct sockaddr_in remote = {0};
    socklen_t len = sizeof(remote);
    if (*end || socket_fd < 3 || socket_fd > INT_MAX ||
        getpeername((int)socket_fd, (struct sockaddr *)&remote, &len) || len != sizeof(remote) ||
        remote.sin_family != AF_INET || ntohl(remote.sin_addr.s_addr) != INADDR_LOOPBACK || !remote.sin_port) return 2;
    if (signal(SIGPIPE, SIG_IGN) == SIG_ERR || signal(SIGALRM, SIG_DFL) == SIG_ERR) return 2;
    alarm(4);
    if (OPENSSL_init_ssl(OPENSSL_INIT_NO_LOAD_CONFIG, NULL) != 1 ||
        strcmp(OpenSSL_version(OPENSSL_FULL_VERSION_STRING), PIN)) return 2;
    OSSL_LIB_CTX *lib = OSSL_LIB_CTX_new();
    OSSL_PROVIDER *provider = lib ? OSSL_PROVIDER_load(lib, "default") : NULL;
    if (!provider) { OSSL_LIB_CTX_free(lib); return 2; }
    struct peer server = {0}, client = {0};
    server.leaf = certificate(lib);
    server.root = certificate(lib);
    client.leaf = certificate(lib);
    client.root = certificate(lib);
    EVP_PKEY *key = private_key(lib);
    SSL_CTX *ctx = NULL;
    SSL *ssl = NULL;
    const char *failure = "MATERIAL_REFUSED";
    if (key && fgetc(stdin) == EOF && !ferror(stdin) &&
        enrolled(lib, &server, 1) && enrolled(lib, &client, 0) &&
        EVP_PKEY_eq(X509_get0_pubkey(server.root), X509_get0_pubkey(client.root)) == 0 &&
        X509_check_private_key(client.leaf, key) == 1) {
        failure = "PROFILE_REFUSED";
        ctx = SSL_CTX_new_ex(lib, "provider=default", TLS_client_method());
        if (ctx && configure(ctx, &server, client.leaf, key) && (ssl = SSL_new(ctx))) {
            SSL_set_hostflags(ssl, X509_CHECK_FLAG_NEVER_CHECK_SUBJECT | X509_CHECK_FLAG_NO_WILDCARDS);
            if (SSL_set1_host(ssl, HOST) == 1 && SSL_set_tlsext_host_name(ssl, HOST) == 1 &&
                SSL_set_fd(ssl, (int)socket_fd) == 1) failure = exchange(ssl, &server, ntohs(remote.sin_port));
        }
    }
    SSL_free(ssl);
    SSL_CTX_free(ctx);
    EVP_PKEY_free(key);
    X509_free(client.root);
    X509_free(client.leaf);
    X509_free(server.root);
    X509_free(server.leaf);
    OSSL_PROVIDER_unload(provider);
    OSSL_LIB_CTX_free(lib);
    if (failure) fprintf(stderr, "%s\n", failure);
    return failure != NULL;
}
