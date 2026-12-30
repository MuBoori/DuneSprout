/* Test-only (outbound-01 E6/E7, Task 5 review M-5 and re-review m-5): the
 * shipped helper source with its main renamed, so its own library(),
 * algorithms(), context() and material() run under a hostile OPENSSL_CONF.
 * material() parses and verifies a real ML-DSA-65 root and CRL in the helper's
 * private library context. The same CRL is also parsed and verified in the
 * default library context, the one a loaded configuration changes: that works
 * only while no configuration was loaded. The "control" mode loads the
 * configuration first and proves the hostile file really breaks the default
 * context (default_ctx=0, default_crl=0). The "no-descriptor-list" mode lowers
 * the descriptor limit so that the list of open descriptors cannot be opened,
 * then runs the helper's real main with the remaining arguments (E9): it must
 * refuse. (The limit is lowered here, in the process, because the system
 * loader itself needs a descriptor.) Never installed.
 *
 * client.c comes before every system header: it defines the feature macros,
 * which glibc reads only once, at the first header. */
#define main framework_outbound_helper_main
#include "client.c"
#undef main
#include <sys/resource.h>

static unsigned char *slurp(const char *path, size_t *size)
{
    FILE *file = fopen(path, "rb");
    unsigned char *bytes = file ? malloc(material_limit) : NULL;
    *size = bytes ? fread(bytes, 1, material_limit, file) : 0;
    if (file) fclose(file);
    return bytes;
}

int main(int argc, char **argv)
{
    if (argc >= 2 && !strcmp(argv[1], "no-descriptor-list")) {
        struct rlimit limit;
        if (getrlimit(RLIMIT_NOFILE, &limit) != 0) return 2;
        limit.rlim_cur = 3;
        if (setrlimit(RLIMIT_NOFILE, &limit) != 0) return 2;
        return framework_outbound_helper_main(argc - 1, argv + 1);
    }
    if (argc != 5 || (strcmp(argv[1], "helper") && strcmp(argv[1], "control"))) return 2;
    if (setenv("OPENSSL_CONF", argv[2], 1) != 0) return 2;
    if (!strcmp(argv[1], "control")) (void)OPENSSL_init_crypto(OPENSSL_INIT_LOAD_CONFIG, NULL);
    size_t root_len = 0, crl_len = 0;
    unsigned char *root = slurp(argv[3], &root_len), *crl = slurp(argv[4], &crl_len);
    if (!root || !crl || !root_len || !crl_len) return 2;
    struct client c = {.fd = -1};
    int lib = library(&c);
    int ctx = lib && algorithms(&c) && context(&c);
    const char *bad = lib ? material(&c, root, root_len, crl, crl_len) : "library";
    SSL_CTX *fallback = SSL_CTX_new(TLS_client_method());
    const unsigned char *root_cursor = root, *crl_cursor = crl;
    X509 *default_root = d2i_X509(NULL, &root_cursor, (long)root_len);
    X509_CRL *default_crl = d2i_X509_CRL(NULL, &crl_cursor, (long)crl_len);
    int default_verified = default_root && default_crl
        && X509_CRL_verify(default_crl, X509_get0_pubkey(default_root)) == 1;
    printf("library=%d context=%d material=%s default_ctx=%d default_crl=%d\n", lib, ctx, bad ? bad : "ok",
           fallback != NULL, default_verified);
    X509_CRL_free(default_crl);
    X509_free(default_root);
    SSL_CTX_free(fallback);
    SSL_CTX_free(c.context);
    X509_free(c.root);
    X509_CRL_free(c.crl);
    if (c.provider) OSSL_PROVIDER_unload(c.provider);
    OSSL_LIB_CTX_free(c.library);
    free(root);
    free(crl);
    return 0;
}
