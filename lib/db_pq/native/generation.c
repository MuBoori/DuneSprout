#define _DARWIN_C_SOURCE 1
#define _POSIX_C_SOURCE 200809L
#include "generation.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <openssl/evp.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

struct cursor { const unsigned char *p; size_t n; };

static int field(struct cursor *c, struct material *field, size_t max)
{
    if (c->n < 4) return 0;
    uint32_t network;
    memcpy(&network, c->p, 4);
    size_t n = ntohl(network);
    if (!n || n > max || n > c->n - 4) return 0;
    field->bytes = c->p + 4;
    field->size = n;
    c->p += 4 + n;
    c->n -= 4 + n;
    return 1;
}

static int string_field(struct cursor *c, char *s, size_t size)
{
    struct material value;
    if (!field(c, &value, size - 1) || memchr(value.bytes, 0, value.size)) return 0;
    memcpy(s, value.bytes, value.size);
    s[value.size] = 0;
    return 1;
}

static int lower(char c) { return c >= 'a' && c <= 'z'; }
static int digit(char c) { return c >= '0' && c <= '9'; }
static int identifier(const char *s, int cn)
{
    if (!lower(*s)) return 0;
    for (; *s; ++s)
        if (!lower(*s) && !digit(*s) && *s != '_' && !(cn && *s == '-')) return 0;
    return 1;
}

static int hostname(const char *s)
{
    size_t label = 0;
    int dots = 0;
    for (const char *p = s; *p; ++p) {
        if (*p == '.') {
            if (!label || p[-1] == '-') return 0;
            label = 0;
            ++dots;
        } else {
            if ((!lower(*p) && !digit(*p) && *p != '-') || (!label && *p == '-') || ++label > 63)
                return 0;
        }
    }
    struct in_addr ip;
    return label && dots && s[strlen(s) - 1] != '-' && inet_pton(AF_INET, s, &ip) == 0;
}

static int approved(const unsigned char *p, size_t n, const char *hex)
{
    if (strlen(hex) != 96) return 0;
    unsigned char digest[48];
    size_t size = 0;
    if (!EVP_Q_digest(NULL, "SHA384", "provider=default", p, n, digest, &size) || size != sizeof(digest)) return 0;
    static const char chars[] = "0123456789abcdef";
    for (size_t i = 0; i < size; ++i)
        if (hex[2*i] != chars[digest[i] >> 4] || hex[2*i+1] != chars[digest[i] & 15]) return 0;
    return 1;
}

int generation_private_file(const char *path, unsigned char *bytes, size_t capacity, size_t *size)
{
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return 0;
    struct stat st;
    size_t n = 0;
    int ok = !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == geteuid()
        && (st.st_mode & 07777) == 0600 && st.st_nlink == 1 && st.st_size > 0
        && (uintmax_t)st.st_size <= capacity;
    while (ok && n < (size_t)st.st_size) {
        ssize_t got = read(fd, bytes+n, (size_t)st.st_size-n);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) ok = 0;
        else n += (size_t)got;
    }
    unsigned char tail;
    ok = ok && read(fd, &tail, 1) == 0;
    close(fd);
    if (ok) *size = n;
    return ok;
}

static int decode(struct generation *g, size_t n, const char *sequence,
                  const char *login, const char *database, const char *magic)
{
    if (n < 18 || n > sizeof(g->data) || memcmp(g->data, magic, 8)) return 0;
    g->number = 0;
    for (size_t i = 8; i < 16; ++i) g->number = (g->number << 8) | g->data[i];
    if (!g->number || g->number > INT64_MAX || !*sequence || *sequence == '0') return 0;
    uint64_t expected = 0;
    for (; *sequence; ++sequence) {
        if (!digit(*sequence) || expected > ((uint64_t)INT64_MAX - (*sequence - '0')) / 10) return 0;
        expected = expected * 10 + (*sequence - '0');
    }
    if (expected != g->number) return 0;
    g->destination.sin_family = AF_INET;
    memcpy(&g->destination.sin_port, g->data + 16, 2);
    struct cursor c = {g->data + 18, n - 18};
    char address[INET_ADDRSTRLEN], canonical[INET_ADDRSTRLEN];
    if (!g->destination.sin_port || !string_field(&c, address, sizeof(address))
        || inet_pton(AF_INET, address, &g->destination.sin_addr) != 1
        || !inet_ntop(AF_INET, &g->destination.sin_addr, canonical, sizeof(canonical)) || strcmp(address, canonical))
        return 0;
    uint32_t ipv4 = ntohl(g->destination.sin_addr.s_addr);
    if (!(ipv4 >> 24) || (ipv4 >> 24) >= 224) return 0;
    return string_field(&c, g->dns, sizeof(g->dns)) && hostname(g->dns)
        && string_field(&c, g->login, sizeof(g->login)) && identifier(g->login, 0) && !strcmp(login, g->login)
        && string_field(&c, g->database, sizeof(g->database)) && identifier(g->database, 0) && !strcmp(database, g->database)
        && string_field(&c, g->client_cn, sizeof(g->client_cn)) && identifier(g->client_cn, 1)
        && field(&c, &g->server_ca, generation_material_limit) && field(&c, &g->client_ca, generation_material_limit)
        && field(&c, &g->client, generation_material_limit) && field(&c, &g->key, generation_material_limit)
        && !c.n;
}

int generation_decode(struct generation *g, size_t n, const char *sequence,
                      const char *login, const char *database)
{
    return decode(g, n, sequence, login, database, "FWPQG001");
}

int generation_decode_standby(struct generation *g, size_t n, const char *sequence,
                              const char *login, const char *database)
{
    return strcmp(database, "replication") && decode(g, n, sequence, login, database, "FWPQR001");
}

int generation_decode_physical(struct generation *g, size_t n, const char *sequence, const char *login)
{
    return decode(g, n, sequence, login, "replication", "FWPQW001");
}

int generation_read(struct generation *g, const char *path, const char *hash, const char *sequence,
                    const char *login, const char *database)
{
    size_t n;
    return generation_private_file(path, g->data, sizeof(g->data), &n)
        && approved(g->data, n, hash) && generation_decode(g, n, sequence, login, database);
}

int generation_read_physical(struct generation *g, const char *path, const char *hash,
                             const char *sequence, const char *login)
{
    size_t n;
    return generation_private_file(path, g->data, sizeof(g->data), &n)
        && approved(g->data, n, hash) && generation_decode_physical(g, n, sequence, login);
}

int generation_read_standby(struct generation *g, const char *path, const char *hash, const char *sequence,
                            const char *login, const char *database)
{
    size_t n;
    return generation_private_file(path, g->data, sizeof(g->data), &n)
        && approved(g->data, n, hash) && generation_decode_standby(g, n, sequence, login, database);
}
