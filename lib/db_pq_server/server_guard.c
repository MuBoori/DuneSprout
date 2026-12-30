/* Installed SQL and physical admission guard for the qualified PostgreSQL/OpenSSL ABI. */
#include "postgres.h"
#include "fmgr.h"
#include "access/genam.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "access/xlog.h"
#include "catalog/pg_authid.h"
#include "catalog/pg_auth_members.h"
#include "libpq/auth.h"
#include "libpq/hba.h"
#include "libpq/libpq.h"
#include "libpq/libpq-be.h"
#include "miscadmin.h"
#include "postmaster/postmaster.h"
#include "replication/walsender.h"
#include "utils/acl.h"
#include "utils/guc.h"
#include "utils/fmgroids.h"
#include "utils/relcache.h"
#include "utils/syscache.h"
#include "cert_policy.h"
#include "private_pair.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <openssl/pem.h>
#include <openssl/sha.h>
#include <sys/stat.h>
#include <unistd.h>

#if PG_VERSION_NUM != 190000
#error "PostgreSQL 19.0 headers required"
#endif
#if OPENSSL_VERSION_MAJOR != 3 || OPENSSL_VERSION_MINOR != 5 || OPENSSL_VERSION_PATCH != 10
#error "OpenSSL 3.5.10+ds.1 headers required"
#endif
_Static_assert(__builtin_strcmp(OPENSSL_FULL_VERSION_STR, "3.5.10+ds.1") == 0,
               "missing OpenSSL backports");
PG_MODULE_MAGIC;

struct client_profile {
    char role[64], database[64], dn[67];
    const char *map;
    X509 *anchor;
};
static struct client_profile sql_profile, wal_profile;
static bool combined, private_active, standby_reader;
static uint64 standby_system;
static char *standby_system_setting;
static const char standby_system_name[] = "framework_pq.standby_system_identifier";
static struct private_pair_endpoint private_endpoints;
static X509 *private_server_leaf;
static openssl_tls_init_hook_typ previous_init;
static int store_index, ssl_index;
struct verify_link { X509_STORE_CTX_verify_fn original; };

static bool same_text(const char *actual, const char *expected)
{
    return actual && !strcmp(actual, expected);
}

static size_t read_private(const char *path, unsigned char *bytes, size_t capacity)
{
    struct stat expected, after;
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0 || fstat(fd, &expected) || !S_ISREG(expected.st_mode)
        || expected.st_uid != geteuid() || expected.st_nlink != 1 || (expected.st_mode & 077)
        || expected.st_size < 1 || (uintmax_t)expected.st_size >= capacity)
        ereport(FATAL, (errmsg("FWPQ SQL guard private input refused")));
    size_t count = 0;
    while (count < capacity) {
        ssize_t n = read(fd, bytes + count, capacity - count);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) break;
        if (n == 0 && count == (size_t)expected.st_size && !fstat(fd, &after)
            && after.st_size == expected.st_size && after.st_uid == expected.st_uid
            && after.st_nlink == 1 && !(after.st_mode & 077)) {
            close(fd);
            return count;
        }
        if (n == 0) break;
        count += (size_t)n;
    }
    close(fd);
    ereport(FATAL, (errmsg("FWPQ SQL guard private input refused")));
    return 0;
}

static bool lower(char c) { return c >= 'a' && c <= 'z'; }
static bool digit(char c) { return c >= '0' && c <= '9'; }

static char *value(char **cursor, const char *key)
{
    size_t length = strlen(key);
    if (strncmp(*cursor, key, length)) return NULL;
    char *start = *cursor + length, *end = strchr(start, '\n');
    if (!end || end == start) return NULL;
    *end = '\0';
    *cursor = end + 1;
    return start;
}

static bool identifier(const char *text, bool cn)
{
    if (!text || !lower(*text) || strlen(text) > 63) return false;
    for (; *text; ++text)
        if (!lower(*text) && !digit(*text) && *text != '_' && !(cn && *text == '-')) return false;
    return true;
}

static bool digest_ok(const char *text)
{
    if (!text || strlen(text) != 96) return false;
    for (; *text; ++text)
        if (!digit(*text) && !(*text >= 'a' && *text <= 'f')) return false;
    return true;
}

static bool sha384_matches(const unsigned char *bytes, size_t size, const char *digest)
{
    unsigned char hash[SHA384_DIGEST_LENGTH];
    if (!digest_ok(digest) || !EVP_Digest(bytes, size, hash, NULL, EVP_sha384(), NULL)) return false;
    const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < sizeof(hash); ++i)
        if (digest[2 * i] != hex[hash[i] >> 4] || digest[2 * i + 1] != hex[hash[i] & 15]) return false;
    return true;
}

static X509 *read_anchor(const char *filename, const char *digest, bool spki)
{
    unsigned char der[32769];
    size_t size = read_private(filename, der, sizeof(der));
    if (!spki && !sha384_matches(der, size, digest))
        ereport(FATAL, (errmsg("FWPQ SQL guard client anchor refused")));
    const unsigned char *cert = der;
    X509 *anchor = d2i_X509(NULL, &cert, (long)size);
    if (!anchor || cert != der + size || !profile_cert(anchor)
        || X509_check_ca(anchor) != 1 || X509_self_signed(anchor, 1) != 1)
        ereport(FATAL, (errmsg("FWPQ SQL guard client anchor refused")));
    if (spki) {
        unsigned char *encoded = NULL;
        int length = i2d_X509_PUBKEY(X509_get_X509_PUBKEY(anchor), &encoded);
        bool matched = length > 0 && sha384_matches(encoded, (size_t)length, digest);
        OPENSSL_free(encoded);
        if (!matched) ereport(FATAL, (errmsg("FWPQ private-pair staged anchor refused")));
    }
    return anchor;
}

static bool literal_hba_name(const char *text)
{
    return strcmp(text, "all") && strcmp(text, "sameuser") && strcmp(text, "samerole")
        && strcmp(text, "samegroup") && strcmp(text, "replication");
}

static bool private_pair_dns(const char *name)
{
    if (!name || strlen(name) > 253) return false;
    bool dotted = false, alpha = false;
    size_t label = 0;
    for (const char *p = name; *p; ++p) {
        if (*p == '.') {
            if (!label || p[-1] == '-') return false;
            dotted = true;
            alpha = false;
            label = 0;
        } else {
            if ((!lower(*p) && !digit(*p) && *p != '-') || (!label && *p == '-') || ++label > 63)
                return false;
            alpha |= lower(*p);
        }
    }
    return dotted && alpha && label && name[strlen(name) - 1] != '-';
}

static bool certificate_file(const struct stat *file)
{
    return S_ISREG(file->st_mode) && (file->st_uid == 0 || file->st_uid == geteuid())
        && !(file->st_mode & 022) && file->st_size > 0 && file->st_size <= 262144;
}

static size_t certificate_snapshot(char *bytes, size_t capacity)
{
    if (!ssl_cert_file) return 0;
    int fd = open(ssl_cert_file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return 0;
    struct stat before, after;
    size_t count = 0;
    bool complete = false;
    if (!fstat(fd, &before) && certificate_file(&before)) {
        while (count < capacity) {
            ssize_t n = read(fd, bytes + count, capacity - count);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0) break;
            if (!n) {
                complete = count == (size_t)before.st_size && !fstat(fd, &after)
                    && certificate_file(&after) && after.st_size == before.st_size
                    && after.st_uid == before.st_uid;
                break;
            }
            count += (size_t)n;
        }
    }
    close(fd);
    if (!complete || memchr(bytes, '\0', count)) return 0;
    bytes[count] = '\0';
    return count;
}

static const char *pem_space(const char *text)
{
    while (*text == ' ' || *text == '\t' || *text == '\r' || *text == '\n') ++text;
    return text;
}

static X509 *pem_certificate(const char **cursor)
{
    static const char begin[] = "-----BEGIN CERTIFICATE-----";
    static const char end[] = "-----END CERTIFICATE-----";
    const char *start = pem_space(*cursor);
    if (strncmp(start, begin, sizeof(begin) - 1)) return NULL;
    const char *body = start + sizeof(begin) - 1;
    if (*body == '\r') ++body;
    if (*body++ != '\n') return NULL;

    const char *last = strstr(body, end);
    if (!last || last == body || last[-1] != '\n') return NULL;
    for (const char *p = body; p < last; ++p)
        if (!lower(*p) && !digit(*p) && !(*p >= 'A' && *p <= 'Z')
            && *p != '+' && *p != '/' && *p != '=' && *p != '\r' && *p != '\n') return NULL;
    const char *next = last + sizeof(end) - 1;
    if (*next == '\r') ++next;
    if (*next == '\n') ++next;
    else if (*next) return NULL;

    BIO *input = BIO_new_mem_buf(start, (int)(next - start));
    unsigned char *der = NULL;
    long length = 0;
    X509 *certificate = NULL;
    if (input && PEM_bytes_read_bio(&der, &length, NULL, PEM_STRING_X509, input, NULL, NULL)
        && length > 0) {
        const unsigned char *decoded = der;
        certificate = d2i_X509(NULL, &decoded, length);
        if (decoded != der + length) {
            X509_free(certificate);
            certificate = NULL;
        }
    }
    OPENSSL_free(der);
    BIO_free(input);
    if (certificate) *cursor = pem_space(next);
    return certificate;
}

static X509 *private_pair_server_certificate(X509 *root, const char *dns)
{
    char *snapshot = OPENSSL_malloc(262145);
    if (!snapshot) return NULL;
    if (!certificate_snapshot(snapshot, 262145)) {
        OPENSSL_free(snapshot);
        return NULL;
    }
    const char *cursor = snapshot;
    X509 *leaf = pem_certificate(&cursor);
    X509 *included = leaf && *cursor ? pem_certificate(&cursor) : NULL;
    bool complete = leaf && !*cursor && (!included || !X509_cmp(included, root));
    OPENSSL_free(snapshot);

    X509_STORE *store = X509_STORE_new();
    X509_STORE_CTX *check = X509_STORE_CTX_new();
    bool valid = false;
    if (complete && store && check && profile_cert(leaf) && X509_check_ca(leaf) == 0
        && X509_get_extended_key_usage(leaf) == XKU_SSL_SERVER
        && X509_check_host(leaf, dns, 0, X509_CHECK_FLAG_NEVER_CHECK_SUBJECT | X509_CHECK_FLAG_NO_WILDCARDS, NULL) == 1
        && X509_STORE_add_cert(store, root) == 1
        && X509_STORE_set_flags(store, X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE) == 1
        && X509_STORE_CTX_init(check, store, leaf, NULL) == 1
        && X509_STORE_CTX_set_purpose(check, X509_PURPOSE_SSL_SERVER) == 1
        && X509_verify_cert(check) == 1) {
        STACK_OF(X509) *verified = X509_STORE_CTX_get0_chain(check);
        valid = sk_X509_num(verified) == 2 && !X509_cmp(sk_X509_value(verified, 1), root);
    }
    X509_STORE_CTX_free(check);
    X509_STORE_free(store);
    X509_free(included);
    if (valid) return leaf;
    X509_free(leaf);
    return NULL;
}

static void read_private_pair(char *cursor, bool active)
{
    char *expected = value(&cursor, "private_pair_sha384=");
    char *approved = value(&cursor, "enrollment_sha384=");
    if (*cursor || !digest_ok(expected) || !digest_ok(approved))
        ereport(FATAL, (errmsg("FWPQ private-pair authorization refused")));
    unsigned char text[1537];
    size_t size = read_private("fw-pq-private-pair.conf", text, sizeof(text));
    if (memchr(text, '\0', size) || !sha384_matches(text, size, expected))
        ereport(FATAL, (errmsg("FWPQ private-pair authorization refused")));
    text[size] = '\0';
    cursor = (char *)text;
    char *version = value(&cursor, "version=");
    char *enrollment = value(&cursor, "enrollment_sha384=");
    char *primary = value(&cursor, "primary_address=");
    char *port = value(&cursor, "primary_port=");
    char *standby = value(&cursor, "standby_address=");
    char *dns = value(&cursor, "server_dns=");
    char *server = value(&cursor, "server_ca_spki=");
    char *role = value(&cursor, "sql_role=");
    char *database = value(&cursor, "sql_database=");
    char *cn = value(&cursor, "sql_client_cn=");
    char *sql = value(&cursor, "sql_client_ca_spki=");
    char *wal_role = value(&cursor, "wal_role=");
    char *wal_cn = value(&cursor, "wal_client_cn=");
    char *wal = value(&cursor, "wal_client_ca_spki=");
    struct private_pair_endpoint endpoints;
    if (*cursor || !same_text(version, "3") || !same_text(enrollment, approved)
        || !private_pair_endpoint(primary, standby, port, &endpoints)
        || !same_text(GetConfigOption("port", false, false), port) || !private_pair_dns(dns)
        || !identifier(role, false) || !literal_hba_name(role) || !identifier(database, false)
        || !literal_hba_name(database) || !identifier(cn, true) || !identifier(wal_role, false)
        || !literal_hba_name(wal_role) || !identifier(wal_cn, true) || !strcmp(role, wal_role)
        || !strcmp(cn, wal_cn) || !digest_ok(server) || !digest_ok(sql) || !digest_ok(wal)
        || !strcmp(server, sql) || !strcmp(server, wal) || !strcmp(sql, wal))
        ereport(FATAL, (errmsg("FWPQ private-pair staged policy refused")));
    X509 *server_root = read_anchor("fw-pq-server-anchor.der", server, true);
    X509 *sql_root = read_anchor("fw-pq-client-anchor.der", sql, true);
    X509 *wal_root = read_anchor("fw-pq-wal-client-anchor.der", wal, true);
    if (!X509_NAME_cmp(X509_get_subject_name(sql_root), X509_get_subject_name(wal_root)))
        ereport(FATAL, (errmsg("FWPQ combined guard authorities overlap")));
    X509 *server_leaf = private_pair_server_certificate(server_root, dns);
    if (!server_leaf)
        ereport(FATAL, (errmsg("FWPQ private-pair staged server identity refused")));
    X509_free(server_root);
    if (!active) {
        X509_free(sql_root);
        X509_free(wal_root);
        X509_free(server_leaf);
        ereport(FATAL, (errmsg("FWPQ private-pair staged policy verified; listening disabled")));
    }
    if (!same_text(GetConfigOption("listen_addresses", false, false), primary))
        ereport(FATAL, (errmsg("FWPQ private-pair active listener refused")));
    strcpy(sql_profile.role, role);
    strcpy(sql_profile.database, database);
    snprintf(sql_profile.dn, sizeof(sql_profile.dn), "CN=%s", cn);
    sql_profile.map = "fw_pq_sql";
    sql_profile.anchor = sql_root;
    strcpy(wal_profile.role, wal_role);
    snprintf(wal_profile.dn, sizeof(wal_profile.dn), "CN=%s", wal_cn);
    wal_profile.map = "fw_pq_wal";
    wal_profile.anchor = wal_root;
    private_endpoints = endpoints;
    private_server_leaf = server_leaf;
    combined = true;
    private_active = true;
}

static bool system_pin(const char *text, uint64 *pin)
{
    if (!text || !*text || *text == '0' || strlen(text) > 20) return false;
    for (const char *at = text; *at; ++at) if (!digit(*at)) return false;
    errno = 0;
    unsigned long long number = strtoull(text, NULL, 10);
    if (errno || !number || number > UINT64_MAX) return false;
    *pin = (uint64)number;
    return true;
}

static void read_standby_reader(char *cursor)
{
    char *expected = value(&cursor, "standby_reader_sha384=");
    char *approved = value(&cursor, "enrollment_sha384=");
    if (*cursor || !digest_ok(expected) || !digest_ok(approved))
        ereport(FATAL, (errmsg("FWPQ standby reader authorization refused")));
    unsigned char text[1537];
    size_t size = read_private("fw-pq-standby-reader.conf", text, sizeof(text));
    if (memchr(text, '\0', size) || !sha384_matches(text, size, expected))
        ereport(FATAL, (errmsg("FWPQ standby reader authorization refused")));
    text[size] = '\0';
    cursor = (char *)text;
    char *version = value(&cursor, "version=");
    char *enrollment = value(&cursor, "enrollment_sha384=");
    char *listener = value(&cursor, "standby_address=");
    char *app = value(&cursor, "app_address=");
    char *port = value(&cursor, "standby_port=");
    char *system = value(&cursor, "system_identifier=");
    char *dns = value(&cursor, "server_dns=");
    char *server = value(&cursor, "server_ca_spki=");
    char *role = value(&cursor, "reader_role=");
    char *database = value(&cursor, "reader_database=");
    char *cn = value(&cursor, "reader_cn=");
    char *reader = value(&cursor, "reader_ca_spki=");
    if (*cursor || !same_text(version, "5") || !same_text(enrollment, approved)
        || !private_pair_endpoint(listener, app, port, &private_endpoints) || !system_pin(system, &standby_system)
        || !private_pair_dns(dns) || !identifier(role, false) || !literal_hba_name(role)
        || !identifier(database, false) || !literal_hba_name(database) || !identifier(cn, true)
        || !digest_ok(server) || !digest_ok(reader) || !strcmp(server, reader))
        ereport(FATAL, (errmsg("FWPQ standby reader policy refused")));
    if (!same_text(GetConfigOption("listen_addresses", false, false), listener)
        || !same_text(GetConfigOption("port", false, false), port))
        ereport(FATAL, (errmsg("FWPQ standby reader listener refused")));
    X509 *server_root = read_anchor("fw-pq-server-anchor.der", server, true);
    private_server_leaf = private_pair_server_certificate(server_root, dns);
    X509_free(server_root);
    if (!private_server_leaf)
        ereport(FATAL, (errmsg("FWPQ standby reader server identity refused")));
    sql_profile.anchor = read_anchor("fw-pq-client-anchor.der", reader, true);
    strcpy(sql_profile.role, role);
    strcpy(sql_profile.database, database);
    snprintf(sql_profile.dn, sizeof(sql_profile.dn), "CN=%s", cn);
    sql_profile.map = "fw_pq_standby";
    private_active = true;
    standby_reader = true;
}

static void read_policy(void)
{
    unsigned char text[1025];
    size_t size = read_private("fw-pq-sql-policy.conf", text, sizeof(text));
    if (memchr(text, '\0', size))
        ereport(FATAL, (errmsg("FWPQ SQL guard policy refused")));
    text[size] = '\0';
    char *cursor = (char *)text;
    char *version = value(&cursor, "version=");
    if (same_text(version, "3") || same_text(version, "4")) {
        read_private_pair(cursor, same_text(version, "4"));
        return;
    }
    if (same_text(version, "5")) {
        read_standby_reader(cursor);
        return;
    }
    char *role = value(&cursor, "role=");
    char *database = value(&cursor, "database=");
    char *cn = value(&cursor, "client_cn=");
    char *digest = value(&cursor, "client_anchor_sha384=");
    combined = same_text(version, "2");
    if ((!same_text(version, "1") && !combined) || !identifier(role, false)
        || !identifier(database, false) || !identifier(cn, true) || !digest_ok(digest))
        ereport(FATAL, (errmsg("FWPQ SQL guard policy refused")));
    strcpy(sql_profile.role, role);
    strcpy(sql_profile.database, database);
    snprintf(sql_profile.dn, sizeof(sql_profile.dn), "CN=%s", cn);
    sql_profile.map = combined ? "fw_pq_sql" : "fw_pq";

    if (!combined) {
        if (*cursor) ereport(FATAL, (errmsg("FWPQ SQL guard policy refused")));
        sql_profile.anchor = read_anchor("fw-pq-client-anchor.der", digest, false);
        return;
    }

    char *wal_role = value(&cursor, "wal_role=");
    char *wal_cn = value(&cursor, "wal_client_cn=");
    char *wal_digest = value(&cursor, "wal_client_anchor_sha384=");
    if (*cursor || !identifier(wal_role, false) || !identifier(wal_cn, true)
        || !digest_ok(wal_digest) || !literal_hba_name(role) || !literal_hba_name(database)
        || !literal_hba_name(wal_role) || !strcmp(role, wal_role) || !strcmp(cn, wal_cn)
        || !same_text(GetConfigOption("listen_addresses", false, false), "127.0.0.1"))
        ereport(FATAL, (errmsg("FWPQ combined guard policy refused")));
    strcpy(wal_profile.role, wal_role);
    snprintf(wal_profile.dn, sizeof(wal_profile.dn), "CN=%s", wal_cn);
    wal_profile.map = "fw_pq_wal";

    sql_profile.anchor = read_anchor("fw-pq-client-anchor.der", digest, false);
    wal_profile.anchor = read_anchor("fw-pq-wal-client-anchor.der", wal_digest, false);
    if (EVP_PKEY_eq(X509_get0_pubkey(sql_profile.anchor), X509_get0_pubkey(wal_profile.anchor)) != 0
        || !X509_NAME_cmp(X509_get_subject_name(sql_profile.anchor), X509_get_subject_name(wal_profile.anchor)))
        ereport(FATAL, (errmsg("FWPQ combined guard authorities overlap")));
}

static void free_link(void *parent, void *ptr, CRYPTO_EX_DATA *data, int idx, long arg, void *extra)
{
    (void)parent; (void)data; (void)idx; (void)arg; (void)extra;
    OPENSSL_free(ptr);
}

static struct client_profile *verified_profile(X509_STORE_CTX *context, X509 *leaf)
{
    STACK_OF(X509) *chain = X509_STORE_CTX_get0_chain(context);
    if (!profile_chain(chain)) return NULL;
    X509 *anchor = sk_X509_value(chain, sk_X509_num(chain) - 1);
    struct client_profile *profile = !X509_cmp(anchor, sql_profile.anchor) ? &sql_profile
        : combined && !X509_cmp(anchor, wal_profile.anchor) ? &wal_profile : NULL;
    if (!profile || (!combined && !standby_reader)) return profile;

    /* Combined trust is direct issuance. A shared or delegated intermediate
     * must never make the two independently pinned profiles interchangeable. */
    if (sk_X509_num(chain) != 2 || X509_cmp(sk_X509_value(chain, 0), leaf)
        || X509_check_ca(leaf) != 0) return NULL;
    STACK_OF(X509) *presented = X509_STORE_CTX_get0_untrusted(context);
    if (sk_X509_num(presented) > 2) return NULL;
    for (int i = 0; i < sk_X509_num(presented); ++i) {
        X509 *cert = sk_X509_value(presented, i);
        if (X509_cmp(cert, leaf) && X509_cmp(cert, anchor)) return NULL;
    }
    return profile;
}

static int verify_client(X509_STORE_CTX *context)
{
    X509_STORE *store = X509_STORE_CTX_get0_store(context);
    struct verify_link *link = store ? X509_STORE_get_ex_data(store, store_index) : NULL;
    SSL *connection = X509_STORE_CTX_get_ex_data(context, SSL_get_ex_data_X509_STORE_CTX_idx());
    X509 *leaf = X509_STORE_CTX_get0_cert(context);
    if (!connection || !link || !profile_cert(leaf) || X509_get_extended_key_usage(leaf) != XKU_SSL_CLIENT
        || !profile_chain(X509_STORE_CTX_get0_untrusted(context))
        || !profile_chain(X509_STORE_CTX_get0_chain(context))) {
        X509_STORE_CTX_set_error(context, X509_V_ERR_APPLICATION_VERIFICATION);
        return 0;
    }
    if (link->original(context) != 1) return 0;
    struct client_profile *profile = verified_profile(context, leaf);
    if (!profile || SSL_set_ex_data(connection, ssl_index, profile) != 1) {
        X509_STORE_CTX_set_error(context, X509_V_ERR_APPLICATION_VERIFICATION);
        return 0;
    }
    return 1;
}

static bool tls_config(void)
{
    return EnableSSL && !ssl_sni && ssl_min_protocol_version == PG_TLS1_3_VERSION
        && ssl_max_protocol_version == PG_TLS1_3_VERSION && same_text(SSLECDHCurve, "MLKEM768")
        && same_text(SSLCipherSuites, "TLS_AES_256_GCM_SHA384") && ssl_ca_file && *ssl_ca_file;
}

static bool server_certificate(X509 *leaf, STACK_OF(X509) *chain)
{
    return profile_cert(leaf) && X509_get_extended_key_usage(leaf) == XKU_SSL_SERVER
        && (!private_active || !X509_cmp(leaf, private_server_leaf))
        && (sk_X509_num(chain) <= 0 || profile_chain(chain));
}

static void configure_tls(SSL_CTX *context, bool startup)
{
    if (!tls_config()) ereport(FATAL, (errmsg("FWPQ SQL guard TLS configuration refused")));
    previous_init(context, startup);
    /* PostgreSQL calls this hook before loading its configured certificate.
     * Parse the same trusted file to refuse a non-PQ certificate at startup. */
    struct stat file;
    if (!ssl_cert_file || stat(ssl_cert_file, &file) || !S_ISREG(file.st_mode)
        || file.st_size < 1 || file.st_size > 262144
        || SSL_CTX_use_certificate_chain_file(context, ssl_cert_file) != 1)
        ereport(FATAL, (errmsg("FWPQ SQL guard server certificate refused")));
    STACK_OF(X509) *chain = NULL;
    SSL_CTX_get0_chain_certs(context, &chain);
    if (!server_certificate(SSL_CTX_get0_certificate(context), chain)
        || !SSL_CTX_set_num_tickets(context, 0) || !SSL_CTX_set_max_early_data(context, 0))
        ereport(FATAL, (errmsg("FWPQ SQL guard server certificate refused")));
    X509_STORE *store = SSL_CTX_get_cert_store(context);
    X509_STORE_CTX *temporary = X509_STORE_CTX_new();
    struct verify_link *link = OPENSSL_zalloc(sizeof(*link));
    if (!store || !temporary || !link || !X509_STORE_CTX_init(temporary, store, NULL, NULL)
        || !(link->original = X509_STORE_CTX_get_verify(temporary)) || link->original == verify_client
        || !X509_STORE_set_flags(store, X509_V_FLAG_X509_STRICT | X509_V_FLAG_CHECK_SS_SIGNATURE)
        || !X509_STORE_set_ex_data(store, store_index, link))
        ereport(FATAL, (errmsg("FWPQ SQL guard TLS verification unavailable")));
    X509_STORE_CTX_free(temporary);
    X509_STORE_set_verify(store, verify_client);
    if (standby_reader) ereport(LOG, (errmsg("FWPQ installed standby reader guard active")));
    else if (private_active) ereport(LOG, (errmsg("FWPQ installed private-pair guard active")));
    else if (combined) ereport(LOG, (errmsg("FWPQ installed combined guard active")));
    else ereport(LOG, (errmsg("FWPQ installed SQL guard active")));
}

static bool single_hba_name(List *tokens, const char *name)
{
    if (list_length(tokens) != 1) return false;
    const AuthToken *token = linitial(tokens);
    return !token->quoted && same_text(token->string, name);
}

static bool exact_loopback_peer(const Port *port)
{
    const HbaLine *rule = port->hba;
    if (port->raddr.addr.ss_family != AF_INET || rule->ip_cmp_method != ipCmpMask
        || rule->hostname || rule->addr.ss_family != AF_INET || rule->mask.ss_family != AF_INET
        || rule->addrlen != sizeof(struct sockaddr_in) || rule->masklen != sizeof(struct sockaddr_in))
        return false;
    const struct sockaddr_in *peer = (const struct sockaddr_in *)&port->raddr.addr;
    const struct sockaddr_in *address = (const struct sockaddr_in *)&rule->addr;
    const struct sockaddr_in *mask = (const struct sockaddr_in *)&rule->mask;
    return ntohl(peer->sin_addr.s_addr) == INADDR_LOOPBACK
        && address->sin_addr.s_addr == peer->sin_addr.s_addr && mask->sin_addr.s_addr == UINT32_MAX;
}

static bool role_attributes_allowed(Oid role, bool replication, bool require_login)
{
    HeapTuple tuple = SearchSysCache1(AUTHOID, ObjectIdGetDatum(role));
    if (!HeapTupleIsValid(tuple)) return false;
    Form_pg_authid attributes = (Form_pg_authid)GETSTRUCT(tuple);
    bool allowed = (!require_login || attributes->rolcanlogin)
        && !attributes->rolsuper && attributes->rolreplication == replication
        && !attributes->rolcreatedb && !attributes->rolcreaterole && !attributes->rolbypassrls;
    ReleaseSysCache(tuple);
    return allowed;
}

/* Authentication runs before the backend selects a database. As in PG19's
 * AUTHMEMMEMROLE catcache, use the shared heap until the backend has loaded
 * its critical shared index descriptors. */
static bool dedicated_role(Oid role, bool replication)
{
    if (!role_attributes_allowed(role, replication, true)) return false;

    /* Every indirect role starts with a direct membership. Stop at the first
     * matching entry, irrespective of its SET, INHERIT or ADMIN options. */
    Relation relation = table_open(AuthMemRelationId, AccessShareLock);
    ScanKeyData key;
    ScanKeyInit(&key, Anum_pg_auth_members_member, BTEqualStrategyNumber,
                F_OIDEQ, ObjectIdGetDatum(role));
    SysScanDesc scan = systable_beginscan(relation, AuthMemMemRoleIndexId, criticalSharedRelcachesBuilt, NULL, 1, &key);
    bool standalone = !HeapTupleIsValid(systable_getnext(scan));
    systable_endscan(scan);
    table_close(relation, AccessShareLock);
    return standalone;
}

/* Bound admission work for the configured SQL login. A role with multiple
 * paths is scanned once, but any all-SET path can make it assumable. */
enum { SQL_ROLE_LIMIT = 32, SQL_MEMBERSHIP_LIMIT = 128 };
struct sql_membership {
    size_t member, target;
    bool allow_set;
};

static bool sql_role_allowed(Oid login, Oid physical)
{
    if (!role_attributes_allowed(login, false, true)) return false;

    Oid roles[SQL_ROLE_LIMIT] = {login};
    struct sql_membership memberships[SQL_MEMBERSHIP_LIMIT];
    size_t role_count = 1, membership_count = 0;
    bool allowed = true;
    Relation relation = table_open(AuthMemRelationId, AccessShareLock);
    for (size_t member = 0; allowed && member < role_count; ++member) {
        ScanKeyData key;
        ScanKeyInit(&key, Anum_pg_auth_members_member, BTEqualStrategyNumber,
                    F_OIDEQ, ObjectIdGetDatum(roles[member]));
        SysScanDesc scan = systable_beginscan(relation, AuthMemMemRoleIndexId, criticalSharedRelcachesBuilt, NULL, 1, &key);
        HeapTuple tuple;
        while (HeapTupleIsValid(tuple = systable_getnext(scan))) {
            Form_pg_auth_members grant = (Form_pg_auth_members)GETSTRUCT(tuple);
            if (grant->admin_option || grant->roleid == physical || membership_count == SQL_MEMBERSHIP_LIMIT) {
                allowed = false;
                break;
            }
            size_t target = 0;
            while (target < role_count && roles[target] != grant->roleid) ++target;
            if (target == role_count) {
                if (role_count == SQL_ROLE_LIMIT) {
                    allowed = false;
                    break;
                }
                roles[role_count++] = grant->roleid;
            }
            memberships[membership_count++] = (struct sql_membership){ member, target, grant->set_option };
        }
        systable_endscan(scan);
    }
    table_close(relation, AccessShareLock);
    if (!allowed) return false;

    bool settable[SQL_ROLE_LIMIT] = {true};
    for (size_t step = 0; step < role_count; ++step) {
        bool added = false;
        for (size_t index = 0; index < membership_count; ++index) {
            const struct sql_membership *grant = &memberships[index];
            if (grant->allow_set && settable[grant->member] && !settable[grant->target]) {
                settable[grant->target] = true;
                added = true;
            }
        }
        if (!added) break;
    }
    for (size_t index = 1; index < role_count; ++index)
        if (settable[index] && !role_attributes_allowed(roles[index], false, false)) return false;
    return true;
}

static bool exact_login(const Port *port, const struct client_profile *profile)
{
    if (!profile || !same_text(port->user_name, profile->role) || !port->hba
        || port->hba->conntype != ctHostSSL || port->hba->auth_method != uaCert
        || port->hba->clientcert != clientCertFull || port->hba->clientcertname != clientCertDN
        || !same_text(port->hba->usermap, profile->map) || !same_text(port->peer_dn, profile->dn)
        || !port->peer_cert_valid || !negotiated_profile_for(port->ssl, FW_ALPN_POSTGRESQL)) return false;
    if ((combined || standby_reader) && !single_hba_name(port->hba->roles, profile->role)) return false;
    if (private_active) {
        const HbaLine *rule = port->hba;
        if (rule->ip_cmp_method != ipCmpMask || rule->hostname
            || !private_pair_peer(&private_endpoints, &port->laddr.addr, port->laddr.salen,
                                  &port->raddr.addr, port->raddr.salen,
                                  &rule->addr, rule->addrlen, &rule->mask, rule->masklen))
            return false;
    } else if (combined && !exact_loopback_peer(port)) return false;

    Oid role = get_role_oid(profile->role, true);
    if (!OidIsValid(role)) return false;
    if (profile == &wal_profile)
        return am_walsender && !am_db_walsender && same_text(port->database_name, "")
            && single_hba_name(port->hba->databases, "replication") && dedicated_role(role, true);
    if (standby_reader)
        return !am_walsender && !am_db_walsender && same_text(port->database_name, profile->database)
            && single_hba_name(port->hba->databases, profile->database)
            && RecoveryInProgress() && GetSystemIdentifier() == standby_system && dedicated_role(role, false);
    Oid physical = combined ? get_role_oid(wal_profile.role, true) : InvalidOid;
    return !am_walsender && !am_db_walsender && same_text(port->database_name, profile->database)
        && (!combined || single_hba_name(port->hba->databases, profile->database))
        && sql_role_allowed(role, physical);
}

static void check_login(Port *port, int status)
{
    if (status != STATUS_OK) return;
    if (port->raddr.addr.ss_family == AF_UNIX
        && !same_text(port->user_name, sql_profile.role)
        && !(combined && same_text(port->user_name, wal_profile.role))) return;
    const struct client_profile *profile = port->ssl ? SSL_get_ex_data(port->ssl, ssl_index) : NULL;
    if (port->raddr.addr.ss_family == AF_UNIX || !exact_login(port, profile))
        ereport(FATAL, (errcode(ERRCODE_INVALID_AUTHORIZATION_SPECIFICATION),
                        errmsg("%s", standby_reader ? "FWPQ standby reader login refused"
                               : combined ? "FWPQ login profile refused" : "FWPQ SQL guard login refused")));
    STACK_OF(X509) *chain = NULL;
    SSL_get0_chain_certs(port->ssl, &chain);
    if (!server_certificate(SSL_get_certificate(port->ssl), chain))
        ereport(FATAL, (errmsg("FWPQ SQL guard server certificate refused")));
    if (profile == &wal_profile) ereport(LOG, (errmsg("FWPQ installed physical WAL guard authorized")));
    else if (standby_reader) {
        char system[21];
        snprintf(system, sizeof(system), UINT64_FORMAT, GetSystemIdentifier());
        SetConfigOption(standby_system_name, system, PGC_INTERNAL, PGC_S_OVERRIDE);
        ereport(LOG, (errmsg("FWPQ installed standby reader guard authorized")));
    }
    else ereport(LOG, (errmsg("FWPQ installed SQL guard authorized")));
}

void _PG_init(void);
void _PG_init(void)
{
    if (!process_shared_preload_libraries_in_progress
        || !same_text(GetConfigOption("server_version_num", false, false), "190000")
        || OPENSSL_version_major() != 3 || OPENSSL_version_minor() != 5 || OPENSSL_version_patch() != 10
        || strcmp(OpenSSL_version(OPENSSL_FULL_VERSION_STRING), "3.5.10+ds.1") != 0
        || !openssl_tls_init_hook || ClientAuthentication_hook)
        ereport(FATAL, (errmsg("FWPQ SQL guard server ABI refused")));
    if (!tls_config()) ereport(FATAL, (errmsg("FWPQ SQL guard TLS configuration refused")));
    read_policy();
    if (standby_reader)
        DefineCustomStringVariable(standby_system_name, "Verified standby system identifier.",
                                   NULL, &standby_system_setting, "", PGC_INTERNAL,
                                   GUC_DISALLOW_IN_FILE | GUC_NOT_IN_SAMPLE, NULL, NULL, NULL);
    store_index = X509_STORE_get_ex_new_index(0, NULL, NULL, NULL, free_link);
    ssl_index = SSL_get_ex_new_index(0, NULL, NULL, NULL, NULL);
    if (store_index < 0 || ssl_index < 0)
        ereport(FATAL, (errmsg("FWPQ SQL guard TLS verification unavailable")));
    previous_init = openssl_tls_init_hook;
    openssl_tls_init_hook = configure_tls;
    ClientAuthentication_hook = check_login;
}
