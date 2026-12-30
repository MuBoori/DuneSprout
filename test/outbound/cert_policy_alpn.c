#define _POSIX_C_SOURCE 200809L
#include "cert_policy.h"
#include <openssl/err.h>
#include <openssl/pem.h>
#include <stdio.h>
#include <string.h>

static const char *selected;

static int select_alpn(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                       const unsigned char *in, unsigned int inlen, void *argument)
{
    (void)ssl; (void)argument;
    if (selected == NULL) return SSL_TLSEXT_ERR_NOACK;
    size_t length = strlen(selected);
    for (unsigned int i = 0; i < inlen && i + 1u + in[i] <= inlen; i += 1u + in[i])
        if (in[i] == length && memcmp(in + i + 1, selected, length) == 0) {
            *out = in + i + 1;
            *outlen = (unsigned char)length;
            return SSL_TLSEXT_ERR_OK;
        }
    return SSL_TLSEXT_ERR_NOACK;
}

static X509 *load_cert(const char *dir, const char *name)
{
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    BIO *bio = BIO_new_file(path, "r");
    X509 *cert = bio ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
    BIO_free(bio);
    return cert;
}

static int profile(SSL_CTX *ctx)
{
    return SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION) == 1
        && SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) == 1
        && SSL_CTX_set_ciphersuites(ctx, "TLS_AES_256_GCM_SHA384") == 1
        && SSL_CTX_set1_groups_list(ctx, "MLKEM768") == 1
        && SSL_CTX_set1_sigalgs_list(ctx, "mldsa65") == 1;
}

static int run_case(const char *dir, const char *label, const char *server_choice)
{
    /* The two real protocols, then values that are a prefix of or extend one of
     * them, so the server can select them and exact-length matching is pinned. */
    static const unsigned char offer[] = {
        10,'p','o','s','t','g','r','e','s','q','l', 8,'h','t','t','p','/','1','.','1',
        8,'p','o','s','t','g','r','e','s', 11,'p','o','s','t','g','r','e','s','q','l','x',
        6,'h','t','t','p','/','1', 9,'h','t','t','p','/','1','.','1','0'};
    char key_path[1024], chain_path[1024];
    snprintf(key_path, sizeof(key_path), "%s/server.key", dir);
    snprintf(chain_path, sizeof(chain_path), "%s/server.pem", dir);
    SSL_CTX *client_ctx = SSL_CTX_new(TLS_client_method()), *server_ctx = SSL_CTX_new(TLS_server_method());
    X509 *root = load_cert(dir, "root.pem");
    int ok = client_ctx && server_ctx && root && profile(client_ctx) && profile(server_ctx)
        && SSL_CTX_set_alpn_protos(client_ctx, offer, sizeof(offer)) == 0
        && X509_STORE_add_cert(SSL_CTX_get_cert_store(client_ctx), root) == 1
        && SSL_CTX_use_certificate_chain_file(server_ctx, chain_path) == 1
        && SSL_CTX_use_PrivateKey_file(server_ctx, key_path, SSL_FILETYPE_PEM) == 1
        && SSL_CTX_set_num_tickets(server_ctx, 0) == 1;
    SSL *client = NULL, *server = NULL;
    BIO *client_bio = NULL, *server_bio = NULL;
    if (ok) {
        SSL_CTX_set_verify(client_ctx, SSL_VERIFY_PEER, NULL);
        SSL_CTX_set_alpn_select_cb(server_ctx, select_alpn, NULL);
        selected = server_choice;
        client = SSL_new(client_ctx);
        server = SSL_new(server_ctx);
        ok = client && server && BIO_new_bio_pair(&client_bio, 0, &server_bio, 0) == 1
            && SSL_set1_host(client, "db.test") == 1 && SSL_set_tlsext_host_name(client, "db.test") == 1;
    }
    if (ok) {
        SSL_set_bio(client, client_bio, client_bio);
        SSL_set_bio(server, server_bio, server_bio);
        SSL_set_connect_state(client);
        SSL_set_accept_state(server);
        int client_done = 0, server_done = 0;
        for (int step = 0; step < 64 && !(client_done && server_done); ++step) {
            if (!client_done) client_done = SSL_do_handshake(client) == 1;
            if (!server_done) server_done = SSL_do_handshake(server) == 1;
        }
        ok = client_done && server_done;
    }
    printf("%s handshake=%d parameters_pg=%d parameters_http=%d profile_pg=%d profile_http=%d\n", label, ok,
           ok && negotiated_parameters_for(client, FW_ALPN_POSTGRESQL),
           ok && negotiated_parameters_for(client, FW_ALPN_HTTP_1_1),
           ok && negotiated_profile_for(client, FW_ALPN_POSTGRESQL),
           ok && negotiated_profile_for(client, FW_ALPN_HTTP_1_1));
    SSL_free(client); SSL_free(server); SSL_CTX_free(client_ctx); SSL_CTX_free(server_ctx); X509_free(root);
    return ok;
}

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    int ok = run_case(argv[1], "postgresql", "postgresql");
    ok &= run_case(argv[1], "http", "http/1.1");
    ok &= run_case(argv[1], "none", NULL);
    ok &= run_case(argv[1], "postgres", "postgres");
    ok &= run_case(argv[1], "postgresqlx", "postgresqlx");
    ok &= run_case(argv[1], "http/1", "http/1");
    ok &= run_case(argv[1], "http/1.10", "http/1.10");
    return ok ? 0 : 1;
}
