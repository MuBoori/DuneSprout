#ifndef FRAMEWORK_TEST_PQ_CERT_POLICY_H
#define FRAMEWORK_TEST_PQ_CERT_POLICY_H
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <string.h>

static inline int exact_algorithm(const X509_ALGOR *algorithm)
{
    const ASN1_OBJECT *oid = NULL;
    int parameter = V_ASN1_UNDEF;
    if (algorithm == NULL)
        return 0;
    X509_ALGOR_get0(&oid, &parameter, NULL, algorithm);
    return oid != NULL && OBJ_obj2nid(oid) == NID_ML_DSA_65 && parameter == V_ASN1_UNDEF;
}

static inline int profile_cert(X509 *cert)
{
    const X509_ALGOR *outer = NULL;
    X509_ALGOR *spki = NULL;
    if (cert == NULL)
        return 0;
    int length = i2d_X509(cert, NULL);
    X509_get0_signature(NULL, &outer, cert);
    return length > 0 && length <= 32768
        && X509_PUBKEY_get0_param(NULL, NULL, NULL, &spki, X509_get_X509_PUBKEY(cert)) == 1
        && exact_algorithm(spki) && exact_algorithm(outer)
        && exact_algorithm(X509_get0_tbs_sigalg(cert));
}

static inline int profile_chain(const STACK_OF(X509) *chain)
{
    int count = sk_X509_num(chain);
    if (count < 1 || count > 5)
        return 0;
    for (int i = 0; i < count; ++i)
        if (!profile_cert(sk_X509_value(chain, i)))
            return 0;
    return 1;
}

#define FW_ALPN_POSTGRESQL "postgresql"
#define FW_ALPN_HTTP_1_1 "http/1.1"

/* The client can first inspect these after server CertificateVerify. The
 * caller names the one ALPN protocol its transport requires. */
static inline int negotiated_parameters_for(SSL *ssl, const char *alpn)
{
    const unsigned char *protocol = NULL;
    unsigned int length = 0;
    int signature = NID_undef;
    size_t expected = alpn == NULL ? 0 : strlen(alpn);
    const char *group = SSL_get0_group_name(ssl);
    SSL_get0_alpn_selected(ssl, &protocol, &length);
    return expected > 0 && expected < 256 && SSL_get_verify_result(ssl) == X509_V_OK
        && SSL_version(ssl) == TLS1_3_VERSION
        && SSL_get_current_cipher(ssl) != NULL
        && SSL_CIPHER_get_protocol_id(SSL_get_current_cipher(ssl)) == 0x1302
        && group != NULL && strcmp(group, "MLKEM768") == 0
        && SSL_get_peer_signature_type_nid(ssl, &signature) == 1 && signature == NID_ML_DSA_65
        && !SSL_session_reused(ssl) && SSL_get_early_data_status(ssl) == SSL_EARLY_DATA_NOT_SENT
        && protocol != NULL && length == expected && memcmp(protocol, alpn, length) == 0;
}
static inline int negotiated_profile_for(SSL *ssl, const char *alpn)
{
    unsigned char finished[EVP_MAX_MD_SIZE];
    return SSL_is_init_finished(ssl) && SSL_get_peer_finished(ssl, finished, sizeof(finished)) > 0
        && negotiated_parameters_for(ssl, alpn);
}
#endif
