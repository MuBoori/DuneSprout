#define _POSIX_C_SOURCE 200809L
#include "profile.h"
#include "cert_policy.h"
#include "profile_internal.h"
#include <arpa/inet.h>
#include <openssl/err.h>
#include <openssl/provider.h>
#include <openssl/ssl.h>
#include <openssl/tls1.h>
#include <openssl/x509v3.h>
#include <stdlib.h>
#include <string.h>

#if OPENSSL_VERSION_MAJOR != 3 || OPENSSL_VERSION_MINOR != 5 || OPENSSL_VERSION_PATCH != 10
#error "This PostgreSQL profile is qualified only with OpenSSL 3.5.10+ds.1"
#endif
_Static_assert(__builtin_strcmp(OPENSSL_FULL_VERSION_STR, "3.5.10+ds.1") == 0,
               "missing OpenSSL backports");

#if defined(FWPQ_OPERATOR) && (!defined(OPENSSL_NO_DEPRECATED) || !defined(OPENSSL_NO_ENGINE))
#error "The operator client requires the qualified no-deprecated no-engine OpenSSL configuration"
#endif

enum { max_chain = 5, max_cert = 32768, max_list = 65536 };



/* OpenSSL passes the entire untrusted wire chain here before ordinary PKIX
 * verification. The selected verified path can differ from the wire list. */
static int verify(X509_STORE_CTX *store, void *argument)
{
    struct profile_stream *stream = argument;
    if (!profile_cert(X509_STORE_CTX_get0_cert(store))
            || !profile_chain(X509_STORE_CTX_get0_untrusted(store)))
        goto reject;
    if (X509_verify_cert(store) != 1) {
        stream->failure = PROFILE_PKIX;
        return 0;
    }
    STACK_OF(X509) *selected = X509_STORE_CTX_get0_chain(store);
    if (profile_chain(selected)
            && X509_cmp(sk_X509_value(selected, sk_X509_num(selected) - 1), stream->root) == 0) {
        stream->verified_path = 1;
        return 1;
    }
reject:
    stream->failure = PROFILE_CERTIFICATE;
    X509_STORE_CTX_set_error(store, X509_V_ERR_APPLICATION_VERIFICATION);
    return 0;
}

static int set_identity(SSL *ssl, enum profile_identity kind, const char *identity)
{
    if (identity == NULL || *identity == '\0' || strnlen(identity, 254) > 253)
        return 0;
    X509_VERIFY_PARAM *params = SSL_get0_param(ssl);
    unsigned char address[16];
    int is_ip = inet_pton(AF_INET, identity, address) == 1
        || inet_pton(AF_INET6, identity, address) == 1;
    if (kind == PROFILE_IP)
        return is_ip && X509_VERIFY_PARAM_set1_ip_asc(params, identity) == 1;
    if (kind != PROFILE_DNS || is_ip)
        return 0;
    size_t label = 0;
    for (const char *at = identity; ; ++at) {
        char c = *at;
        if (c == '.' || c == '\0') {
            if (label == 0 || at[-1] == '-')
                return 0;
            if (c == '\0')
                break;
            label = 0;
        } else {
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
                || (c >= '0' && c <= '9') || (c == '-' && label > 0)) || ++label > 63)
                return 0;
        }
    }
    SSL_set_hostflags(ssl, X509_CHECK_FLAG_NEVER_CHECK_SUBJECT | X509_CHECK_FLAG_NO_WILDCARDS);
    return SSL_set1_host(ssl, identity) == 1 && SSL_set_tlsext_host_name(ssl, identity) == 1;
}

void profile_free(struct profile_stream *stream)
{
    if (stream == NULL)
        return;
    SSL_free(stream->ssl);
    SSL_CTX_free(stream->context);
    X509_free(stream->root);
    if (stream->provider != NULL)
        OSSL_PROVIDER_unload(stream->provider);
    OSSL_LIB_CTX_free(stream->library);
    free(stream);
    ERR_clear_error();
}

struct profile_stream *profile_create(const unsigned char *der, size_t len,
                                    enum profile_identity kind, const char *identity, enum profile_error *error)
{
    static const unsigned char alpn[] = {10,'p','o','s','t','g','r','e','s','q','l'};
    if (error == NULL)
        return NULL;
    *error = PROFILE_ANCHOR;
    if (der == NULL || len == 0 || len > max_cert)
        return NULL;
    *error = PROFILE_SETUP;
    if (OPENSSL_version_major() != 3 || OPENSSL_version_minor() != 5 || OPENSSL_version_patch() != 10
        || strcmp(OpenSSL_version(OPENSSL_FULL_VERSION_STRING), "3.5.10+ds.1") != 0)
        return NULL;
    struct profile_stream *s = calloc(1, sizeof(*s));
    if (s == NULL)
        return NULL;
    s->library = OSSL_LIB_CTX_new();
    if (s->library == NULL || !(s->provider = OSSL_PROVIDER_load(s->library, "default")))
        goto fail;
    s->root = X509_new_ex(s->library, "provider=default");
    const unsigned char *cursor = der;
    s->failure = PROFILE_ANCHOR;
    if (s->root == NULL || d2i_X509(&s->root, &cursor, (long)len) == NULL
        || cursor != der + len || !profile_cert(s->root) || X509_check_ca(s->root) != 1
        || X509_self_signed(s->root, 1) != 1)
        goto fail;
    s->failure = PROFILE_SETUP;
    s->context = SSL_CTX_new_ex(s->library, "provider=default", TLS_client_method());
    if (s->context == NULL
        || SSL_CTX_set_min_proto_version(s->context, TLS1_3_VERSION) != 1
        || SSL_CTX_set_max_proto_version(s->context, TLS1_3_VERSION) != 1
        || SSL_CTX_set_ciphersuites(s->context, "TLS_AES_256_GCM_SHA384") != 1
        || SSL_CTX_set1_groups_list(s->context, "MLKEM768") != 1
        || SSL_CTX_set1_sigalgs_list(s->context, "mldsa65") != 1
        || SSL_CTX_set_max_early_data(s->context, 0) != 1
        || SSL_CTX_set_alpn_protos(s->context, alpn, sizeof(alpn)) != 0)
        goto fail;
    X509_STORE *store = X509_STORE_new();
    if (store == NULL)
        goto fail;
    SSL_CTX_set_cert_store(s->context, store);
    if (X509_STORE_add_cert(store, s->root) != 1
        || X509_STORE_set_flags(store, X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE) != 1)
        goto fail;
    SSL_CTX_set_verify(s->context, SSL_VERIFY_PEER, NULL);
    SSL_CTX_set_cert_verify_callback(s->context, verify, s);
    SSL_CTX_set_verify_depth(s->context, max_chain - 2);
    SSL_CTX_set_max_cert_list(s->context, max_list);
    SSL_CTX_set_options(s->context, SSL_OP_NO_TICKET);
    SSL_CTX_set_session_cache_mode(s->context, SSL_SESS_CACHE_OFF);
    if (!(SSL_CTX_get_options(s->context) & SSL_OP_NO_TICKET)
        || SSL_CTX_get_session_cache_mode(s->context) != SSL_SESS_CACHE_OFF
        || SSL_CTX_get_max_cert_list(s->context) != max_list)
        goto fail;
    s->ssl = SSL_new(s->context);
    if (s->ssl == NULL || !set_identity(s->ssl, kind, identity))
        goto fail;
    return s;
fail:
    *error = s->failure;
    profile_free(s);
    return NULL;
}

int profile_peer_verified(struct profile_stream *s)
{
    return s->verified_path && negotiated_profile_for(s->ssl, FW_ALPN_POSTGRESQL)
        && profile_chain(SSL_get0_verified_chain(s->ssl))
        && profile_chain(SSL_get_peer_cert_chain(s->ssl));
}

struct profile_stream *profile_open(int fd, const unsigned char *der, size_t len,
                                    enum profile_identity kind, const char *identity, enum profile_error *error)
{
    struct profile_stream *s = profile_create(der, len, kind, identity, error);
    if (s == NULL)
        return NULL;
    s->failure = PROFILE_HANDSHAKE;
    if (SSL_set_fd(s->ssl, fd) == 1 && SSL_connect(s->ssl) == 1) {
        s->failure = PROFILE_NEGOTIATED;
        if (profile_peer_verified(s))
            return s;
    }
    *error = s->failure;
    profile_free(s);
    return NULL;
}

int profile_send(struct profile_stream *s, const unsigned char *data, size_t size)
{
    size_t wrote = 0;
    return s != NULL && data != NULL && size <= max_list
        && SSL_write_ex(s->ssl, data, size, &wrote) == 1 && wrote == size;
}

int profile_receive(struct profile_stream *s, unsigned char *data, size_t size)
{
    if (s == NULL || data == NULL || size > max_list)
        return 0;
    while (size > 0) {
        size_t got = 0;
        if (SSL_read_ex(s->ssl, data, size, &got) != 1 || got == 0)
            return 0;
        data += got;
        size -= got;
    }
    return 1;
}
