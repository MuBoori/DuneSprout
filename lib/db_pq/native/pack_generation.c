#define _DARWIN_C_SOURCE 1
#define _POSIX_C_SOURCE 200809L
#include "generation.h"
#include "mutual.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/ssl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

enum option { ADDRESS, DNS, ROLE, DATABASE, CN, SERVER_CA, CLIENT_CA, CERT, KEY,
              SEQUENCE, PORT, OUTPUT, PURPOSE, OPTION_COUNT };
static const char *const names[] = {
    "--address", "--dns", "--role", "--database", "--client-cn", "--server-ca",
    "--client-ca", "--client-cert", "--client-key", "--sequence", "--port", "--output", "--purpose"
};

static int decimal(const char *text, uint64_t maximum, uint64_t *number)
{
    uint64_t value = 0;
    if (*text == '+') ++text;
    if (!*text) return 0;
    for (; *text; ++text) {
        if (*text < '0' || *text > '9') return 0;
        unsigned digit = (unsigned)(*text - '0');
        if (value > (maximum - digit) / 10) return 0;
        value = value * 10 + digit;
    }
    *number = value;
    return value != 0;
}

static int publish(char *path, const unsigned char *data, size_t size)
{
    char *slash = strrchr(path, '/');
    const char *name = slash ? slash + 1 : path;
    const char *parent = ".";
    if (slash) {
        *slash = 0;
        parent = *path ? path : "/";
    }
    int directory = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (directory < 0) return 0;
    struct stat st;
    int fd = -1, ok = 0;
    if (!fstat(directory, &st) && st.st_uid == geteuid() && !(st.st_mode & 077))
        fd = openat(directory, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd >= 0) {
        size_t offset = 0;
        int private_mode = fchmod(fd, 0600) == 0;
        while (private_mode && offset < size) {
            ssize_t n = write(fd, data + offset, size - offset);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            offset += (size_t)n;
        }
        ok = offset == size && !fsync(fd);
        if (close(fd)) ok = 0;
        if (ok) ok = !fsync(directory);
        if (!ok) (void)unlinkat(directory, name, 0);
    }
    close(directory);
    return ok;
}

enum result { INVALID_ARGUMENTS, REFUSED, PUBLISHED, DIGEST_OUTPUT_FAILED };

static enum result pack(int argc, char **argv, struct generation *g)
{
    char *values[OPTION_COUNT] = {0};
    for (int i = 1; i < argc; ++i) {
        char *value = strchr(argv[i], '=');
        if (value) *value++ = 0;
        const char *name = argv[i];
        if (!value && ++i < argc) value = argv[i];
        size_t option = 0;
        while (option < OPTION_COUNT && strcmp(names[option], name)) ++option;
        if (option == OPTION_COUNT || values[option] || !value) return INVALID_ARGUMENTS;
        values[option] = value;
    }
    for (int i = 0; i < PURPOSE; ++i)
        if (!values[i]) return INVALID_ARGUMENTS;
    int physical = values[PURPOSE] && !strcmp(values[PURPOSE], "wal-receiver");
    int standby = values[PURPOSE] && !strcmp(values[PURPOSE], "standby-reader");
    if ((values[PURPOSE] && !physical && !standby)
        || (physical && strcmp(values[DATABASE], "replication"))
        || (standby && !strcmp(values[DATABASE], "replication")))
        return INVALID_ARGUMENTS;
    uint64_t sequence, port;
    if (!decimal(values[SEQUENCE], INT64_MAX, &sequence) ||
        !decimal(values[PORT], UINT16_MAX, &port)) return REFUSED;
    char canonical_sequence[21];
    snprintf(canonical_sequence, sizeof(canonical_sequence), "%" PRIu64, sequence);
    memcpy(g->data, physical ? "FWPQW001" : standby ? "FWPQR001" : "FWPQG001", 8);
    for (int i = 15; i >= 8; --i) {
        g->data[i] = (unsigned char)sequence;
        sequence >>= 8;
    }
    uint16_t net_port = htons((uint16_t)port);
    memcpy(g->data + 16, &net_port, 2);
    size_t offset = 18;
    for (int i = ADDRESS; i <= KEY; ++i) {
        if (sizeof(g->data) - offset < 4) return REFUSED;
        unsigned char *dest = g->data + offset + 4;
        size_t capacity = sizeof(g->data) - offset - 4, size;
        if (i < SERVER_CA) {
            size = strlen(values[i]);
            if (!size || size > 253 || size > capacity) return REFUSED;
            memcpy(dest, values[i], size);
        } else {
            if (capacity > generation_material_limit) capacity = generation_material_limit;
            if (!generation_private_file(values[i], dest, capacity, &size)) return REFUSED;
        }
        uint32_t length = htonl((uint32_t)size);
        memcpy(g->data + offset, &length, 4);
        offset += 4 + size;
    }
    unsigned char digest[48];
    size_t len = 0;
    int decoded = physical ? generation_decode_physical(g, offset, canonical_sequence, values[ROLE])
        : standby ? generation_decode_standby(g, offset, canonical_sequence, values[ROLE], values[DATABASE])
        : generation_decode(g, offset, canonical_sequence, values[ROLE], values[DATABASE]);
    if (!decoded ||
        !mutual_validate_generation(g) ||
        !EVP_Q_digest(NULL, "SHA384", "provider=default", g->data, offset, digest, &len) ||
        len != sizeof(digest) || !publish(values[OUTPUT], g->data, offset)) return REFUSED;
    for (size_t i = 0; i < len; ++i) printf("%02x", (unsigned)digest[i]);
    if (puts("") < 0 || fflush(stdout)) return DIGEST_OUTPUT_FAILED;
    return PUBLISHED;
}

int main(int argc, char **argv)
{
    if (argc == 2 && (!strcmp(argv[1], "--help") || !strcmp(argv[1], "-h"))) {
        puts("Create a private PostgreSQL transport generation from qualified DER material.");
        for (size_t i = 0; i < PURPOSE; ++i) printf("  %s VALUE\n", names[i]);
        puts("  --purpose wal-receiver   (requires --database replication)");
        puts("  --purpose standby-reader (requires a named SQL database)");
        return 0;
    }
    struct rlimit core = {0, 0};
    static struct generation g;
    enum result result = REFUSED;
    if (!setrlimit(RLIMIT_CORE, &core) && signal(SIGPIPE, SIG_IGN) != SIG_ERR &&
        OPENSSL_init_ssl(OPENSSL_INIT_NO_LOAD_CONFIG, NULL))
        result = pack(argc, argv, &g);
    OPENSSL_cleanse(&g, sizeof(g));
    if (result == INVALID_ARGUMENTS) {
        fputs("Invalid arguments; use --help\n", stderr);
        return 2;
    }
    if (result == DIGEST_OUTPUT_FAILED) {
        fputs("Generation published; digest output failed\n", stderr);
        return 3;
    }
    if (result == REFUSED) fputs("Generation file refused\n", stderr);
    return result == PUBLISHED ? 0 : 1;
}
