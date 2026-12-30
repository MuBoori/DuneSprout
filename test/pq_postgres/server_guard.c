/* Disposable PostgreSQL 19.0 server extension. Only cert login is accepted
 * on TCP. The separately provisioned client anchor is immutable until restart. */
#include "postgres.h"
#include <string.h>
#include "fmgr.h"
#include "miscadmin.h"
#include "libpq/libpq.h"
#include "libpq/libpq-be.h"
#include "libpq/auth.h"
#include "libpq/hba.h"
#include "cert_policy.h"
#include "identity.h"
#ifdef FWPQ_WAL_FIXTURE
#include "replication/walsender.h"
#include "utils/acl.h"
#endif
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
PG_MODULE_MAGIC;
static openssl_tls_init_hook_typ previous_init;
static ClientAuthentication_hook_type previous_auth;
static int store_index, ssl_index;
static char checked_mark;
static X509 *client_anchor;
struct verify_link { X509_STORE_CTX_verify_fn original; };

static void free_link(void *parent, void *ptr, CRYPTO_EX_DATA *data, int idx, long l, void *p)
{
    (void)parent; (void)data; (void)idx; (void)l; (void)p;
    OPENSSL_free(ptr);
}

static int checked_verify(X509_STORE_CTX *ctx)
{
    X509_STORE *store = X509_STORE_CTX_get0_store(ctx);
    struct verify_link *link = X509_STORE_get_ex_data(store, store_index);
    SSL *ssl = X509_STORE_CTX_get_ex_data(ctx, SSL_get_ex_data_X509_STORE_CTX_idx());
    STACK_OF(X509) *chain = X509_STORE_CTX_get0_chain(ctx);
    X509 *leaf = X509_STORE_CTX_get0_cert(ctx);
    if (!ssl || !link || !profile_cert(leaf) || X509_get_extended_key_usage(leaf) != XKU_SSL_CLIENT
        || !profile_chain(X509_STORE_CTX_get0_untrusted(ctx)) || !profile_chain(chain)
        || X509_cmp(sk_X509_value(chain, sk_X509_num(chain) - 1), client_anchor) != 0) {
        X509_STORE_CTX_set_error(ctx, X509_V_ERR_APPLICATION_VERIFICATION);
        ereport(LOG, (errmsg("FWPQ client certificate profile refused")));
        return 0;
    }
    if (link->original(ctx) != 1)
        return 0;
    if (SSL_set_ex_data(ssl, ssl_index, &checked_mark) != 1) {
        X509_STORE_CTX_set_error(ctx, X509_V_ERR_APPLICATION_VERIFICATION);
        return 0;
    }
    ereport(LOG, (errmsg("FWPQ client certificate path checked")));
    return 1;
}

static void init_store(SSL_CTX *context, bool startup)
{
    X509_STORE *store;
    struct verify_link *link;
    X509_STORE_CTX *temp;
    previous_init(context, startup);
    store = SSL_CTX_get_cert_store(context);
    temp = X509_STORE_CTX_new();
    link = OPENSSL_zalloc(sizeof(*link));
    if (!store || !temp || !link || !X509_STORE_CTX_init(temp, store, NULL, NULL)
        || !(link->original = X509_STORE_CTX_get_verify(temp))
        || link->original == checked_verify
        || !X509_STORE_set_flags(store, X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE)
        || !X509_STORE_set_ex_data(store, store_index, link))
        ereport(FATAL, (errmsg("FWPQ cannot initialize client verification")));
    X509_STORE_CTX_free(temp);
    X509_STORE_set_verify(store, checked_verify);
    ereport(LOG, (errmsg("FWPQ client trust store initialized")));
}

static bool expected_session(Port *port)
{
    if (!port->database_name)
        return false;
#ifdef FWPQ_WAL_FIXTURE
    if (!am_walsender || am_db_walsender || port->database_name[0] ||
        list_length(port->hba->databases) != 1)
        return false;
    const AuthToken *database = linitial(port->hba->databases);
    Oid role = get_role_oid(PROFILE_LOGIN, true);
    return !database->quoted && !strcmp(database->string, "replication") &&
        OidIsValid(role) && has_rolreplication(role) && !superuser_arg(role);
#else
    return !strcmp(port->database_name, PROFILE_DATABASE);
#endif
}

static void check_login(Port *port, int status)
{
    if (previous_auth) previous_auth(port, status);
    if (status != STATUS_OK)
        return;
#ifdef FWPQ_WAL_FIXTURE
    if (port->raddr.addr.ss_family == AF_UNIX && !am_walsender &&
        port->user_name && strcmp(port->user_name, PROFILE_LOGIN))
        return;
#else
    if (port->raddr.addr.ss_family == AF_UNIX)
        return;
#endif
    if (port->hba->conntype != ctHostSSL || port->hba->auth_method != uaCert
        || port->hba->clientcert != clientCertFull || port->hba->clientcertname != clientCertDN
        || !port->hba->usermap || strcmp(port->hba->usermap, "fw_pq")
        || !port->peer_dn || strcmp(port->peer_dn, "CN=" PROFILE_CLIENT_CN)
        || !port->user_name || strcmp(port->user_name, PROFILE_LOGIN)
        || !expected_session(port)
        || !port->peer_cert_valid || !port->ssl
        || SSL_get_ex_data(port->ssl, ssl_index) != &checked_mark || !negotiated_profile_for(port->ssl, FW_ALPN_POSTGRESQL))
        ereport(FATAL, (errcode(ERRCODE_INVALID_AUTHORIZATION_SPECIFICATION),
                        errmsg("FWPQ login profile refused")));
#ifdef FWPQ_WAL_FIXTURE
    ereport(LOG, (errmsg("FWPQ physical replication principal authorized")));
#else
    ereport(LOG, (errmsg("FWPQ certificate role authorized")));
#endif
}

void _PG_init(void);
void _PG_init(void)
{
    unsigned char data[32769];
    const unsigned char *cursor = data;
    struct stat st;
    ssize_t count;
    int fd;
    if (!process_shared_preload_libraries_in_progress || ssl_sni || OPENSSL_version_major() != 3 || OPENSSL_version_minor() != 5 || OPENSSL_version_patch() != 10
        || strcmp(OpenSSL_version(OPENSSL_FULL_VERSION_STRING), "3.5.10+ds.1") != 0)
        ereport(FATAL, (errmsg("FWPQ incompatible server configuration")));
    fd = open("fw-pq-client-anchor.der", O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()
        || (st.st_mode & 077) || st.st_nlink != 1 || st.st_size <= 0 || st.st_size >= (off_t)sizeof(data)
        || (count = read(fd, data, sizeof(data))) != st.st_size)
        ereport(FATAL, (errmsg("FWPQ cannot read client anchor")));
    close(fd);
    client_anchor = d2i_X509(NULL, &cursor, count);
    if (!client_anchor || cursor != data + count || !profile_cert(client_anchor)
        || X509_check_ca(client_anchor) != 1 || X509_self_signed(client_anchor, 1) != 1)
        ereport(FATAL, (errmsg("FWPQ client anchor refused")));
    store_index = X509_STORE_get_ex_new_index(0, NULL, NULL, NULL, free_link);
    ssl_index = SSL_get_ex_new_index(0, NULL, NULL, NULL, NULL);
    if (store_index < 0 || ssl_index < 0)
        ereport(FATAL, (errmsg("FWPQ cannot initialize verification state")));
    previous_init = openssl_tls_init_hook; openssl_tls_init_hook = init_store;
    previous_auth = ClientAuthentication_hook; ClientAuthentication_hook = check_login;
}
